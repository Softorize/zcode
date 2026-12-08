#!/usr/bin/env python3
"""The interactive (TUI) parity benchmark runner.

Use ``bench/tui/run.sh`` rather than calling this directly.

For each (scenario, CLI) pair the runner:

  1. makes a private temp dir with ``home/``, ``work/`` and ``tmp/`` inside it;
  2. starts a ``bench/mockapi.py`` server on an ephemeral loopback port,
     scripted by the scenario's ``mock`` block;
  3. materialises the scenario's ``setup`` through the CLI's own config
     layout, so a neutral scenario lands in each CLI's locations;
  4. pre-answers that CLI's first-run gates (``bench/tui/clis.py``);
  5. forks a **pseudo-terminal**, runs the CLI inside it as a session leader,
     and drives the scenario's steps from the keyboard side while every byte
     of output goes through the VT screen model;
  6. evaluates the assertions against the final screen, the files on disk, the
     requests the mock received, the exit status and the terminal state;
  7. kills the whole process group and deletes the temp dir -- and with it the
     capture, which may contain the reference's request bodies and must never
     outlive the assertions.

Each scenario carries a hard wall-clock deadline.  When it expires a watchdog
SIGKILLs the process **group**, not the leader: a TUI spawns shells, hooks and
MCP servers, and one of those holding the pty open would hang the next read
forever.

Sequential by default.  ``--jobs N`` runs N scenarios at once; each gets its
own temp dir, home, port and pty, so there is no shared state -- but a pty is
a scarcer resource than a pipe, so keep N small.
"""

import argparse
import concurrent.futures
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import checks  # noqa: E402
import clis  # noqa: E402
import ptysession  # noqa: E402
import spec as spec_mod  # noqa: E402

import mockapi  # noqa: E402  (bench/, put on sys.path by clis)

SCENARIO_ROOT = os.path.join(HERE, "scenarios")
RESULTS_DIR = os.path.join(HERE, "results")
BASELINE_PATH = os.path.join(HERE, "baseline.json")
REFERENCE_STATUS_PATH = os.path.join(HERE, "reference_status.json")

PRINT_LOCK = threading.Lock()


def say(message):
    with PRINT_LOCK:
        sys.stdout.write(message + "\n")
        sys.stdout.flush()


class RunContext(object):
    def __init__(self, root):
        self.root = root
        self.home = os.path.join(root, "home")
        self.workdir = os.path.join(root, "work")
        self.tmpdir = os.path.join(root, "tmp")
        self.capture_path = os.path.join(root, "capture.jsonl")
        self.port = 0
        self.base_url = ""

    def make_dirs(self):
        for path in (self.home, self.workdir, self.tmpdir):
            os.makedirs(path, exist_ok=True)


# ------------------------------------------------------------------ setup

def write_file(path, value, scenario_dir):
    """Materialise one ``setup.files`` entry.

    Same vocabulary as the scripted tier: a bare string is written verbatim;
    ``{"json": ...}`` is serialised, ``{"text": ...}`` is the bare form,
    ``{"copy": "name"}`` copies a fixture from beside the scenario, and
    ``{"mode": "0755"}`` chmods afterwards.
    """
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    mode = None
    if isinstance(value, dict):
        mode = value.get("mode")
        if "copy" in value:
            shutil.copyfile(os.path.join(scenario_dir, value["copy"]), path)
        elif "json" in value:
            with open(path, "w") as handle:
                json.dump(value["json"], handle, indent=2)
                handle.write("\n")
        else:
            with open(path, "w") as handle:
                handle.write(value.get("text", ""))
    else:
        with open(path, "w") as handle:
            handle.write(value)
    if mode:
        os.chmod(path, int(mode, 8))


def apply_setup(ctx, scenario, layout, env):
    """Create the scenario's world; return {declared path -> contents}."""
    setup = scenario.setup
    digests = {}

    if setup.get("git_init"):
        subprocess.run(
            ["git", "init", "--quiet", "--initial-branch=main", ctx.workdir],
            env=env, capture_output=True, timeout=120,
        )

    project_settings = dict(setup.get("settings") or {})
    if setup.get("hooks"):
        project_settings["hooks"] = setup["hooks"]
    if project_settings:
        write_file(layout.project_settings, {"json": project_settings}, HERE)

    # Every scenario gets the shared user-scope defaults unless it declares
    # its own `user_settings` -- including an empty object, which is how a
    # scenario asks for the CLI's real defaults.
    if setup.get("user_settings") is None:
        user_settings = dict(clis.SHARED_USER_SETTINGS)
    else:
        user_settings = dict(setup["user_settings"])
    if user_settings:
        write_file(layout.user_settings, {"json": user_settings}, HERE)

    if setup.get("instructions") is not None:
        write_file(layout.instructions_file, setup["instructions"], HERE)

    if setup.get("mcp_servers"):
        write_file(layout.mcp_config, {"json": {"mcpServers": setup["mcp_servers"]}}, HERE)

    for declared, value in sorted((setup.get("files") or {}).items()):
        path = declared if os.path.isabs(declared) else os.path.join(ctx.workdir, declared)
        write_file(path, value, HERE)
        try:
            with open(path, "rb") as handle:
                digests[declared] = handle.read().decode("utf-8", "replace")
        except OSError:
            pass
    return digests


# -------------------------------------------------------------- the mock

def bind_mock(ctx, scenario):
    server = mockapi.serve(0, {"turns": []}, ctx.capture_path, scenario.model)
    ctx.port = server.server_address[1]
    ctx.base_url = "http://127.0.0.1:%d" % ctx.port
    return server


def read_capture(path):
    records = []
    if not os.path.exists(path):
        return records
    with open(path) as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                records.append(json.loads(line))
            except ValueError:
                pass
    records.sort(key=lambda r: r.get("seq", 0))
    return records


# --------------------------------------------------------------- driving

class StepError(Exception):
    """A step's own expectation failed: a scenario failure, not a crash."""

    def __init__(self, assertion, expected, actual):
        Exception.__init__(self, "%s: expected %r, got %r" % (assertion, expected, actual))
        self.failure = checks.Failure(assertion, expected, actual)


def wait_for_raw_mode(session, timeout):
    """Wait until the CLI has taken the terminal (line-discipline echo off).

    Until it does, the *kernel* echoes anything typed, so a probe token would
    appear on the screen whether or not the CLI is reading the keyboard.  That
    would make the readiness barrier below pass against a CLI still painting
    its splash screen.  Echo going off is the CLI's own doing and needs no
    knowledge of what it draws.
    """
    deadline = time.time() + timeout
    while time.time() < deadline:
        attrs = session.capture_termios()
        if attrs is not None and not attrs.get("echo"):
            return True
        session.pump(0.05)
    return False


def ready_barrier(session, timeout, expect_raw=True):
    """Wait until the CLI is at an input prompt, without naming its prompt.

    The barrier types a token the harness itself planted, waits for the CLI to
    echo it somewhere on the screen, and deletes it again.  A CLI sitting on a
    startup dialog does not put typed characters into an input line, so this
    is a behavioural check on "there is an input prompt here" rather than a
    match against either CLI's placeholder text or prompt glyph.
    """
    token = clis.READY_TOKEN
    if expect_raw and not wait_for_raw_mode(session, timeout):
        raise StepError("ready", "the CLI puts the terminal in raw mode",
                        "line-discipline echo was still on after %.0fs" % timeout)
    session.wait_quiet(0.5, min(timeout, 40.0))
    session.send(token)
    if not session.expect(token, timeout, where="screen"):
        raise StepError("ready", "an input prompt that echoes typed text",
                        "typed %r and it never appeared on screen" % token)
    for _ in range(len(token)):
        session.send_key("backspace")
    if not _expect_gone(session, token, 15.0):
        raise StepError("ready", "the probe token is deleted again",
                        "%r is still on screen after %d backspaces"
                        % (token, len(token)))
    session.wait_quiet(0.3, 10.0)


def _expect_gone(session, needle, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if needle not in session.screen_text():
            return True
        session.pump(0.05)
    return needle not in session.screen_text()


def send_answer(session, sequence, gap=0.2):
    """Send one of the adapter's answer sequences (see ``clis.py``).

    An entry is either a key name from ``ptysession.KEYS`` or ``type:<text>``
    for literal characters -- a numbered option list is answered with a digit
    and a yes/no question with a letter, and neither is a named key.
    """
    for entry in sequence:
        if entry.startswith("type:"):
            session.send(entry[len("type:"):])
        else:
            session.send_key(entry)
        session.pump(gap)


def _expect_file(session, workdir, declared, timeout, want):
    """Does `declared` exist (or not) on disk, pumping the pty while waiting.

    A file is the one oracle in this tier that is ordered in *time* rather
    than at the end of the run: "the backgrounded command had not finished yet
    when the next prompt was answered" is an assertion about a moment, and the
    end-of-run file checks cannot express it.
    """
    path = declared if os.path.isabs(declared) else os.path.join(workdir, declared)
    deadline = time.time() + max(0.0, timeout)
    while True:
        if os.path.exists(path) == want:
            return True
        if time.time() >= deadline:
            return os.path.exists(path) == want
        session.pump(0.05)


def _expect_termios(session, want, timeout):
    """Wait until the pty's line discipline matches `want`; describe it if not.

    This is the oracle `terminal_restored` applies after the child is gone,
    read *during* the run instead -- which is the only way to check that a
    suspended CLI handed the terminal back before it stopped.
    """
    deadline = time.time() + timeout
    attrs = None
    while True:
        attrs = session.capture_termios()
        if attrs is not None and all(attrs.get(k) == v for k, v in want.items()):
            return "ok"
        if time.time() >= deadline:
            break
        session.pump(0.05)
    if attrs is None:
        return "the pty's line discipline could not be read"
    return str({k: attrs.get(k) for k in sorted(want)})


def drive(session, scenario, cli_spec, deadline, step_log, workdir):
    for index, step in enumerate(scenario.steps):
        op = step["op"]
        label = "step %d (%s)" % (index + 1, op)
        remaining = deadline - time.time()
        if remaining <= 0:
            raise StepError(label, "the scenario finishes inside its timeout",
                            "the %ds budget ran out" % scenario.timeout_sec)
        budget = min(float(step.get("timeout_sec", 30)), remaining)

        if op == "ready":
            ready_barrier(session, budget, bool(step.get("raw", True)))
        elif op == "type":
            session.send(step["text"])
        elif op == "submit":
            session.send(step["text"])
            session.wait_quiet(float(step.get("settle", 0.3)), min(10.0, budget))
            session.send_key("enter")
        elif op == "key":
            session.send_key(step["name"])
        elif op == "keys":
            for name in step["names"]:
                session.send_key(name)
                session.pump(float(step.get("gap", 0.15)))
        elif op == "paste":
            session.paste(step["text"])
        elif op == "expect":
            if not session.expect(step["value"], budget, step.get("where", "any")):
                raise StepError(label, step["value"],
                                _screen_tail(session, step.get("where", "any")))
        elif op == "expect_absent":
            where = step.get("where", "screen")
            haystack = session.screen_text() if where == "screen" else session.all_text()
            if step["value"] in haystack:
                raise StepError(label, "absent: %r" % step["value"],
                                _screen_tail(session, where))
        elif op == "expect_gone":
            if not _expect_gone(session, step["value"], budget):
                raise StepError(label, "%r disappears" % step["value"],
                                _screen_tail(session, "screen"))
        elif op == "quiet":
            session.wait_quiet(float(step.get("seconds", 0.8)), budget)
        elif op == "sleep":
            end = time.time() + float(step["seconds"])
            while time.time() < end:
                session.pump(0.05)
        elif op == "resize":
            session.resize(int(step["cols"]), int(step["rows"]))
        elif op == "signal":
            session.signal_group(getattr(signal, step["name"]))
        elif op == "permission_allow":
            send_answer(session, cli_spec.permission_allow)
        elif op == "permission_deny":
            send_answer(session, cli_spec.permission_deny)
        elif op == "permission_allow_always":
            send_answer(session, cli_spec.permission_allow_always,
                        gap=float(step.get("gap", 0.3)))
        elif op == "rewind_restore_code":
            send_answer(session, cli_spec.rewind_restore_code,
                        gap=float(step.get("gap", 0.6)))
        elif op == "rewind_restore_conversation":
            send_answer(session, cli_spec.rewind_restore_conversation,
                        gap=float(step.get("gap", 0.6)))
        elif op == "directory_trust_allow":
            send_answer(session, cli_spec.directory_trust_allow,
                        gap=float(step.get("gap", 0.4)))
        elif op == "expect_file":
            if not _expect_file(session, workdir, step["path"], budget, want=True):
                raise StepError(label, "%s exists" % step["path"],
                                "it does not, after %.1fs" % budget)
        elif op == "expect_no_file":
            if not _expect_file(session, workdir, step["path"], 0.0, want=False):
                raise StepError(label, "%s does not exist yet" % step["path"],
                                "it already does")
        elif op == "expect_termios":
            want = {k: bool(v) for k, v in step.items()
                    if k in ("echo", "icanon", "isig", "opost", "icrnl")}
            got = _expect_termios(session, want, budget)
            if got != "ok":
                raise StepError(label, "line discipline %s" % want, got)
        elif op == "await_exit":
            if not session.wait_exit(budget):
                raise StepError(label, "the process exits",
                                "still running after %.1fs" % budget)
        elif op == "snapshot":
            pass
        else:  # pragma: no cover -- spec.validate rejects these first
            raise StepError(label, "a known step op", op)

        step_log.append({
            "step": index + 1,
            "op": op,
            "detail": {k: v for k, v in step.items() if k != "op"},
            "running": session.is_running(),
            "screen": session.screen_text()[-1200:],
        })


def _screen_tail(session, where):
    text = session.screen_text() if where == "screen" else session.all_text()
    return text[-900:]


# ------------------------------------------------------------------- run

def run_prior_session(cli_spec, ctx, scenario, prompt):
    """Hold one complete interactive session, then leave it behind.

    What ``--continue`` resumes is the *last session*, and a headless ``-p``
    run is not reliably one of those -- the reference answers "no conversation
    found to continue" after one.  So the earlier conversation is created the
    way a person would create it: a real pty session that reaches a prompt,
    asks one question, and leaves through /exit so the session is closed and
    flushed rather than killed mid-write.
    """
    session = ptysession.PtySession(
        cli_spec.argv, cli_spec.env, ctx.workdir,
        cols=scenario.cols, rows=scenario.rows,
    ).start()
    info = {"reached_prompt": False, "exited": False}
    try:
        ready_barrier(session, 75.0)
        info["reached_prompt"] = True
        session.send(prompt)
        session.wait_quiet(0.4, 15.0)
        session.send_key("enter")
        session.wait_quiet(2.5, 90.0)
        session.send("/exit")
        session.wait_quiet(0.4, 15.0)
        session.send_key("enter")
        info["exited"] = session.wait_exit(45.0)
    except StepError as err:
        info["error"] = str(err)
    finally:
        session.close()
    return info


def run_one(scenario, cli_name, keep=False, verbose=False):
    root = os.path.realpath(tempfile.mkdtemp(prefix="ztui-%s-%s-" % (cli_name, scenario.id)))
    result = {
        "id": scenario.id,
        "title": scenario.title,
        "scored": scenario.scored,
        "unscored_reason": scenario.unscored_reason,
        "cli": cli_name,
        "status": "error",
        "failures": [],
        "duration_sec": 0.0,
        "exit_code": None,
        "requests": {},
    }
    server = None
    serving = False
    session = None
    watchdog = None
    started = time.time()
    try:
        ctx = RunContext(root)
        ctx.make_dirs()
        server = bind_mock(ctx, scenario)

        cli_spec = clis.build(cli_name, ctx, scenario, scenario.cols, scenario.rows,
                              scenario.term_type)
        mapping = {
            "WORKDIR": ctx.workdir,
            "TMPDIR": ctx.tmpdir,
            "HOME": ctx.home,
            "PORT": str(ctx.port),
            "BASE_URL": ctx.base_url,
            "MODEL": scenario.model,
            "ID": scenario.id,
        }
        mapping.update(cli_spec.layout.placeholders())
        bound = scenario.bind(mapping)
        # Rebuild against the bound scenario so its env/args placeholders and
        # zcode_config entries are the expanded ones.
        cli_spec = clis.build(cli_name, ctx, bound, scenario.cols, scenario.rows,
                              scenario.term_type)

        server.script = mockapi.Script(bound.mock_script())
        threading.Thread(target=server.serve_forever, daemon=True).start()
        serving = True

        digests = apply_setup(ctx, bound, cli_spec.layout, cli_spec.env)
        clis.pregate(cli_name, ctx, bound, cli_spec)

        prior_session = bound.setup.get("prior_session_prompt")
        if prior_session:
            # The earlier session must NOT inherit the scenario's own flags:
            # a scenario about --continue would otherwise pass --continue to
            # the very session it is creating, which finds nothing to resume.
            plain = spec_mod.Scenario(
                dict(bound.raw, cli=dict(bound.cli, args=[], args_zcode=[],
                                         args_reference=[])),
                bound.path,
            )
            prior_spec = clis.build(cli_name, ctx, plain, scenario.cols, scenario.rows,
                                    scenario.term_type)
            result["prior_session"] = run_prior_session(
                prior_spec, ctx, scenario, prior_session,
            )

        prior = bound.setup.get("prior_prompt")
        if prior:
            done = subprocess.run(
                cli_spec.headless_argv + ["--", prior],
                env=cli_spec.env, cwd=ctx.workdir, capture_output=True,
                timeout=min(120, scenario.timeout_sec),
            )
            result["prior_run"] = {
                "exit_code": done.returncode,
                "stdout_tail": (done.stdout or b"").decode("utf-8", "replace")[-400:],
                "stderr_tail": (done.stderr or b"").decode("utf-8", "replace")[-400:],
            }

        result["command"] = cli_spec.argv[1:]
        session = ptysession.PtySession(
            cli_spec.argv, cli_spec.env, ctx.workdir,
            cols=scenario.cols, rows=scenario.rows,
            stdin_text=bound.setup.get("stdin"),
        ).start()

        deadline = time.time() + scenario.timeout_sec
        watchdog = threading.Timer(
            scenario.timeout_sec + 5,
            lambda: session.signal_group(signal.SIGKILL),
        )
        watchdog.daemon = True
        watchdog.start()

        step_log = []
        step_failure = None
        try:
            drive(session, bound, cli_spec, deadline, step_log, ctx.workdir)
        except StepError as err:
            step_failure = err.failure

        session.wait_quiet(0.4, 8.0)
        screen_text = session.screen_text()
        output_text = session.all_text()
        raw_bytes = bytes(session.raw)
        # Whether the CLI exited *on its own* has to be read before teardown.
        # It cannot be inferred from the status afterwards: a process that
        # handles SIGTERM and returns 143 looks, to waitpid, exactly like one
        # that chose to exit with 143.
        exited_on_its_own = session.reap(block=False)
        natural_exit_code = session.exit_code
        session.close()

        capture = read_capture(ctx.capture_path)
        result["requests"] = {
            "main": len([r for r in capture if r.get("kind") == "main"]),
            "side": len([r for r in capture if r.get("kind") == "side"]),
            "count_tokens": len([r for r in capture if r.get("kind") == "count_tokens"]),
            "unknown": len([r for r in capture if r.get("kind") == "unknown_path"]),
        }
        result["exit_code"] = natural_exit_code
        result["exited_on_its_own"] = exited_on_its_own
        result["signalled"] = session.signalled

        outcome = checks.Outcome(
            screen_text=screen_text,
            output_text=output_text,
            raw_bytes=raw_bytes,
            exit_code=natural_exit_code,
            exited=exited_on_its_own,
            workdir=ctx.workdir,
            capture=capture,
            placeholders=mapping,
            setup_digests=digests,
            screen=session.screen,
            termios_after_exit=session.termios_after_exit,
            step_log=step_log,
            timed_out=time.time() > deadline,
        )
        failures = [step_failure] if step_failure else []
        failures += checks.run(outcome, bound.assertions)
        result["assertions"] = len(bound.assertions)
        result["failures"] = [f.as_dict() for f in failures]
        result["status"] = "pass" if not failures else "fail"
        if verbose or failures:
            result["screen_tail"] = screen_text[-2500:]
            result["steps"] = [
                {"step": entry["step"], "op": entry["op"], "running": entry["running"]}
                for entry in step_log
            ]
    except Exception as err:
        result["status"] = "error"
        result["error"] = "%s: %s" % (type(err).__name__, err)
    finally:
        if watchdog is not None:
            watchdog.cancel()
        if session is not None:
            try:
                session.close()
            except Exception:
                pass
        result["duration_sec"] = round(time.time() - started, 3)
        if server is not None:
            if serving:
                server.shutdown()
            server.server_close()
        if keep:
            result["kept_dir"] = root
        else:
            shutil.rmtree(root, ignore_errors=True)
    return result


# ---------------------------------------------------------------- report

def summarise(results):
    counts = {"pass": 0, "fail": 0, "error": 0}
    for result in results:
        counts[result["status"]] = counts.get(result["status"], 0) + 1
    return {
        "total": len(results),
        "passed": counts["pass"],
        "failed": counts["fail"],
        "errored": counts["error"],
    }


def parity_score(zcode_results, reference_status):
    """zcode passes / the scenarios the reference passes -- **scored ones only**.

    Two kinds of scenario are excluded from the denominator, for opposite
    reasons.  One the reference fails is evidence the *scenario* is wrong.
    One the scenario itself declares ``scored: false`` is a scenario whose
    assertions cannot tell the behaviour under test from a CLI that does not
    implement it, so counting it would inflate the number with a check that
    discriminates nothing.  Both are reported rather than silently dropped.
    """
    reference_passes = {
        scenario_id for scenario_id, row in (reference_status.get("scenarios") or {}).items()
        if row.get("status") == "pass"
    }
    eligible = [r for r in zcode_results if r["id"] in reference_passes]
    unscored = [r for r in eligible if r.get("scored") is False]
    considered = [r for r in eligible if r.get("scored") is not False]
    passed = [r for r in considered if r["status"] == "pass"]
    return {
        "reference_passes": len(reference_passes),
        "considered": len(considered),
        "zcode_passes": len(passed),
        "score": (len(passed) / len(considered)) if considered else None,
        "unscored": sorted(r["id"] for r in unscored),
        "unscored_passes": sorted(r["id"] for r in unscored if r["status"] == "pass"),
        "missing_from_run": sorted(reference_passes - {r["id"] for r in zcode_results}),
    }


def report(cli_name, results):
    say("")
    say("%s: %s" % (cli_name, "-" * max(4, 60 - len(cli_name))))
    width = max([len(r["id"]) for r in results] + [10])
    for result in sorted(results, key=lambda r: r["id"]):
        mark = {"pass": "PASS", "fail": "FAIL", "error": "ERR "}[result["status"]]
        say("  %s  %-*s %6.1fs" % (mark, width, result["id"], result["duration_sec"]))
        if result.get("error"):
            say("        error: %s" % result["error"])
        for failure in result["failures"]:
            say("        %s" % failure["assertion"])
            say("          expected: %s" % json.dumps(failure["expected"])[:400])
            say("          actual:   %s" % json.dumps(failure["actual"])[:400])
    summary = summarise(results)
    say("  %d/%d passed (%d failed, %d errored)"
        % (summary["passed"], summary["total"], summary["failed"], summary["errored"]))


def load_json(path, default):
    if not os.path.exists(path):
        return default
    with open(path) as handle:
        try:
            return json.load(handle)
        except ValueError:
            return default


def write_results(cli_name, results, extra):
    os.makedirs(RESULTS_DIR, exist_ok=True)
    payload = {
        "cli": cli_name,
        "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "summary": summarise(results),
        "scenarios": sorted(results, key=lambda r: r["id"]),
    }
    payload.update(extra)
    path = os.path.join(RESULTS_DIR, "%s.json" % cli_name)
    with open(path, "w") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
        handle.write("\n")
    return path, payload


def write_reference_status(results, version):
    payload = {
        "_comment": (
            "Which interactive scenarios the reference CLI passes, so a zcode "
            "failure can be told apart from a broken scenario. Ids and "
            "pass/fail only -- no request bodies, no screen text, nothing "
            "model-facing."
        ),
        "reference_version": version,
        "updated_at": time.strftime("%Y-%m-%d", time.gmtime()),
        "scenarios": {
            r["id"]: {"status": r["status"]} for r in sorted(results, key=lambda r: r["id"])
        },
    }
    with open(REFERENCE_STATUS_PATH, "w") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
        handle.write("\n")
    return REFERENCE_STATUS_PATH


def write_baseline(results):
    payload = {
        "_comment": (
            "Interactive scenario ids zcode passes today. "
            "bench/tui/run.sh --check-baseline fails if any of them regresses. "
            "Add ids here as zcode starts passing them; never remove one "
            "without a reason in the commit message."
        ),
        "updated_at": time.strftime("%Y-%m-%d", time.gmtime()),
        "passing": sorted(r["id"] for r in results if r["status"] == "pass"),
    }
    with open(BASELINE_PATH, "w") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
        handle.write("\n")
    return BASELINE_PATH


def run_cli(cli_name, scenarios, jobs, keep, verbose, repeat):
    results = []
    items = []
    for _ in range(max(1, repeat)):
        items.extend(scenarios)
    if jobs <= 1:
        for item in items:
            result = run_one(item, cli_name, keep, verbose)
            results.append(result)
            say("  %s %s (%.1fs)" % (result["status"].upper(), item.id, result["duration_sec"]))
        return results
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = [pool.submit(run_one, item, cli_name, keep, verbose) for item in items]
        for future in concurrent.futures.as_completed(futures):
            result = future.result()
            results.append(result)
            say("  %s %s (%.1fs)" % (result["status"].upper(), result["id"],
                                     result["duration_sec"]))
    return results


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="bench/tui/run.sh",
        description="zcode interactive parity benchmark: a real pty, a scripted mock.",
    )
    parser.add_argument("--cli", default="zcode", choices=("zcode", "reference", "both"))
    parser.add_argument("--id", action="append", dest="ids",
                        help="only this scenario id (repeatable)")
    parser.add_argument("--jobs", type=int, default=1,
                        help="run N scenarios at once (default 1; keep it small)")
    parser.add_argument("--json", dest="json_out", help="also write the report here")
    parser.add_argument("--keep", action="store_true",
                        help="keep each scenario temp dir (debugging; captures survive)")
    parser.add_argument("--verbose", action="store_true")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--repeat", type=int, default=1,
                        help="run the selection N times (flake hunting)")
    parser.add_argument("--check-baseline", action="store_true")
    parser.add_argument("--write-baseline", action="store_true")
    parser.add_argument("--write-reference-status", action="store_true")
    args = parser.parse_args(argv)

    try:
        scenarios = spec_mod.discover(SCENARIO_ROOT, args.ids)
    except spec_mod.SpecError as err:
        sys.stderr.write("bench/tui: malformed scenario\n%s\n" % err)
        return 2

    if args.list:
        for item in scenarios:
            say("%-52s %s%s" % (item.id, "" if item.scored else "[unscored] ",
                                item.title))
        return 0
    if not scenarios:
        sys.stderr.write("bench/tui: no scenarios matched\n")
        return 2

    cli_names = ("zcode",) if args.check_baseline else (
        clis.ALL if args.cli == "both" else (args.cli,)
    )

    payloads = {}
    for cli_name in cli_names:
        described = clis.describe(cli_name)
        say("bench/tui: %s (%s%s) over %d scenario(s), jobs=%d"
            % (cli_name, described["binary"],
               " " + described["version"] if described.get("version") else "",
               len(scenarios), args.jobs))
        results = run_cli(cli_name, scenarios, args.jobs, args.keep, args.verbose,
                          args.repeat)
        report(cli_name, results)
        extra = {"binary": described["binary"], "version": described.get("version")}
        if cli_name == "zcode":
            extra["parity"] = parity_score(results, load_json(REFERENCE_STATUS_PATH, {}))
            score = extra["parity"]["score"]
            if score is not None:
                say("  parity score: %.0f%% (%d/%d of the SCORED scenarios the "
                    "reference passes)"
                    % (score * 100, extra["parity"]["zcode_passes"],
                       extra["parity"]["considered"]))
            unscored = extra["parity"]["unscored"]
            if unscored:
                say("  unscored (no oracle for the behaviour under test, %d of them "
                    "passing): %s"
                    % (len(extra["parity"]["unscored_passes"]), ", ".join(unscored)))
        path, payload = write_results(cli_name, results, extra)
        payloads[cli_name] = payload
        say("  wrote %s" % path)
        if cli_name == "reference" and args.write_reference_status:
            say("  wrote %s" % write_reference_status(results, described.get("version")))
        if cli_name == "zcode" and args.write_baseline:
            say("  wrote %s" % write_baseline(results))

    if args.json_out:
        with open(args.json_out, "w") as handle:
            json.dump(payloads if len(payloads) > 1 else list(payloads.values())[0],
                      handle, indent=2, sort_keys=True)
            handle.write("\n")
        say("bench/tui: wrote %s" % args.json_out)

    if args.check_baseline:
        baseline = set(load_json(BASELINE_PATH, {}).get("passing") or [])
        ran = {r["id"]: r for r in payloads["zcode"]["scenarios"]}
        regressed = sorted(i for i in baseline if i in ran and ran[i]["status"] != "pass")
        absent = sorted(i for i in baseline if i not in ran)
        if absent:
            say("bench/tui: baseline ids not covered by this run: %s" % ", ".join(absent))
        if regressed:
            say("bench/tui: BASELINE REGRESSION -- these passed before and now fail: %s"
                % ", ".join(regressed))
            return 1
        say("bench/tui: baseline holds (%d id(s))" % len(baseline))
        return 0

    worst = 0
    for payload in payloads.values():
        if payload["summary"]["failed"] or payload["summary"]["errored"]:
            worst = 1
    return worst


if __name__ == "__main__":
    sys.exit(main())
