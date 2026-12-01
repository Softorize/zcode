#!/usr/bin/env python3
"""The parity benchmark runner.

Drives every scenario against one or both CLIs and scores the result.  Use
bench/run.sh rather than calling this directly; the shell wrapper only picks
an interpreter and forwards arguments.

For each (scenario, cli) pair the runner:

  1. makes a private temp dir with ``home/``, ``work/`` and ``tmp/`` inside it;
  2. starts a mockapi.py server on an ephemeral loopback port, scripted by
     the scenario's ``mock`` block, capturing to ``capture.jsonl``;
  3. lets the adapter write its own config (provider base URL, dummy key)
     and materialises the scenario's ``setup`` through the adapter's layout,
     so ``{CONFIG_DIR}`` lands wherever that CLI keeps its config;
  4. runs the CLI with a *complete*, non-inherited env and a hard timeout;
  5. evaluates the scenario's assertions against the outcome;
  6. deletes the temp dir -- and with it the capture, which may contain the
     reference's request bodies and must never outlive the assertions.

Everything is per-scenario, so --jobs N is safe: unique port, unique temp dir,
unique home, no shared state.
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

import adapters  # noqa: E402
import asserts  # noqa: E402
import mockapi  # noqa: E402
import scenario as scenario_mod  # noqa: E402

SCENARIO_ROOT = os.path.join(HERE, "scenarios")
RESULTS_DIR = os.path.join(HERE, "results")
BASELINE_PATH = os.path.join(HERE, "baseline.json")
REFERENCE_STATUS_PATH = os.path.join(HERE, "reference_status.json")

PRINT_LOCK = threading.Lock()


class RunContext(object):
    """The per-(scenario, cli) sandbox: paths, port and base URL."""

    def __init__(self, root, port):
        self.root = root
        self.home = os.path.join(root, "home")
        self.workdir = os.path.join(root, "work")
        self.tmpdir = os.path.join(root, "tmp")
        self.capture_path = os.path.join(root, "capture.jsonl")
        self.port = port
        self.base_url = "http://127.0.0.1:%d" % port

    def make_dirs(self):
        for path in (self.home, self.workdir, self.tmpdir):
            os.makedirs(path, exist_ok=True)


def say(message):
    with PRINT_LOCK:
        sys.stdout.write(message + "\n")
        sys.stdout.flush()


# ------------------------------------------------------------------ setup

def write_file(path, value, scenario_dir):
    """Materialise one ``setup.files`` entry.

    A string value is written verbatim.  An object value may carry:
      {"json": {...}}    serialised with an indent
      {"text": "..."}    same as a bare string
      {"copy": "name"}   copied from the scenario directory
      {"mode": "0755"}   chmod after writing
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
    """Create the scenario's world; return {declared path -> contents} digests."""
    setup = scenario.setup()
    digests = {}

    if setup.get("git_init"):
        subprocess.run(
            ["git", "init", "--quiet", "--initial-branch=main", ctx.workdir],
            env=env, capture_output=True, timeout=60,
        )

    # settings.json, both scopes.  `hooks` folds into the project settings so
    # a scenario can declare a hook without knowing the file layout.
    project_settings = dict(setup.get("settings") or {})
    if setup.get("hooks"):
        project_settings["hooks"] = setup["hooks"]
    if project_settings:
        write_file(layout.project_settings, {"json": project_settings}, scenario.directory)
    if setup.get("user_settings"):
        write_file(layout.user_settings, {"json": setup["user_settings"]}, scenario.directory)

    if setup.get("instructions") is not None:
        write_file(layout.instructions_file, setup["instructions"], scenario.directory)

    if setup.get("mcp_servers"):
        write_file(layout.mcp_config, {"json": {"mcpServers": setup["mcp_servers"]}},
                   scenario.directory)

    for declared, value in sorted((setup.get("files") or {}).items()):
        path = declared if os.path.isabs(declared) else os.path.join(ctx.workdir, declared)
        write_file(path, value, scenario.directory)
        try:
            with open(path, "rb") as handle:
                digests[declared] = handle.read().decode("utf-8", "replace")
        except OSError:
            pass
    return digests


# -------------------------------------------------------------- execution

def bind_mock(ctx, scenario):
    """Bind the mock's socket so the port is known, before anything is scripted.

    The port has to exist before the scenario's placeholders can be expanded
    ({PORT}, {BASE_URL}), and the script has to be expanded before the server
    answers anything -- so binding and serving are two steps.
    """
    server = mockapi.serve(0, {"turns": []}, ctx.capture_path, scenario.model)
    ctx.port = server.server_address[1]
    ctx.base_url = "http://127.0.0.1:%d" % ctx.port
    return server


def start_mock(server, bound_scenario):
    server.script = mockapi.Script(bound_scenario.mock_script())
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return thread


def kill_tree(process):
    """Stop the CLI and anything it spawned, without waiting on a dead group."""
    try:
        os.killpg(os.getpgid(process.pid), signal.SIGKILL)
    except (OSError, ProcessLookupError):
        try:
            process.kill()
        except OSError:
            pass


def invoke(argv, env, cwd, stdin_text, timeout):
    started = time.time()
    try:
        process = subprocess.Popen(
            argv, cwd=cwd, env=env,
            stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            start_new_session=True,
        )
    except OSError as err:
        return {"exit_code": None, "stdout": "", "stderr": "cannot exec %s: %s" % (argv[0], err),
                "wall_sec": 0.0, "timed_out": False, "exec_error": str(err)}
    try:
        stdout, stderr = process.communicate(
            input=stdin_text.encode() if stdin_text is not None else None,
            timeout=timeout,
        )
        timed_out = False
    except subprocess.TimeoutExpired:
        kill_tree(process)
        try:
            stdout, stderr = process.communicate(timeout=15)
        except subprocess.TimeoutExpired:
            stdout, stderr = b"", b""
        timed_out = True
    return {
        "exit_code": process.returncode,
        "stdout": (stdout or b"").decode("utf-8", "replace"),
        "stderr": (stderr or b"").decode("utf-8", "replace"),
        "wall_sec": time.time() - started,
        "timed_out": timed_out,
        "exec_error": None,
    }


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


def run_one(scenario, cli_name, keep=False, verbose=False):
    """Run one scenario against one CLI and return its result dict."""
    adapter = adapters.load(cli_name)
    # realpath: on macOS $TMPDIR is a symlink into /private/var, and a CLI that
    # canonicalises its cwd would otherwise disagree with the paths a scenario
    # builds from {WORKDIR}.
    root = os.path.realpath(tempfile.mkdtemp(prefix="zbench-%s-%s-" % (cli_name, scenario.id)))
    result = {
        "id": scenario.id,
        "category": scenario.category,
        "title": scenario.title,
        "cli": cli_name,
        "status": "error",
        "failures": [],
        "duration_sec": 0.0,
        "exit_code": None,
        "requests": {},
    }
    server = None
    serving = False
    started = time.time()
    try:
        ctx = RunContext(root, 0)
        ctx.make_dirs()
        server = bind_mock(ctx, scenario)

        layout = adapter.layout(ctx)
        mapping = {
            "WORKDIR": ctx.workdir,
            "TMPDIR": ctx.tmpdir,
            "HOME": ctx.home,
            "PORT": str(ctx.port),
            "BASE_URL": ctx.base_url,
            "MODEL": scenario.model,
            "ID": scenario.id,
        }
        mapping.update(layout.placeholders())
        bound = scenario.bind(mapping)
        start_mock(server, bound)
        serving = True

        env = adapter.environment(ctx, bound)
        adapter.prepare(ctx, bound)
        digests = apply_setup(ctx, bound, layout, env)

        argv = adapter.command(ctx, bound)
        result["command"] = argv[1:]  # the binary path itself is not a result
        run = invoke(argv, env, ctx.workdir, bound.stdin, scenario.timeout_sec)
        result["exit_code"] = run["exit_code"]
        result["timed_out"] = run["timed_out"]
        if run["exec_error"]:
            result["status"] = "error"
            result["error"] = run["exec_error"]
            return result

        capture = read_capture(ctx.capture_path)
        result["requests"] = {
            "main": len([r for r in capture if r.get("kind") == "main"]),
            "side": len([r for r in capture if r.get("kind") == "side"]),
            "count_tokens": len([r for r in capture if r.get("kind") == "count_tokens"]),
            "unknown": len([r for r in capture if r.get("kind") == "unknown_path"]),
        }
        result["unknown_paths"] = sorted(
            {r.get("path") for r in capture if r.get("kind") == "unknown_path"}
        )

        outcome = asserts.Outcome(
            exit_code=run["exit_code"],
            stdout=run["stdout"],
            stderr=run["stderr"],
            wall_sec=run["wall_sec"],
            workdir=ctx.workdir,
            capture=capture,
            placeholders=mapping,
            setup_digests=digests,
            timed_out=run["timed_out"],
        )
        failures = asserts.run(outcome, bound.assertions)
        result["assertions"] = len(bound.assertions)
        result["failures"] = [f.as_dict() for f in failures]
        result["status"] = "pass" if not failures else "fail"
        if verbose or failures:
            # Truncated, for the human reading a failure.  Note this is the
            # CLI's *own* output, never a captured request body.
            result["stdout_tail"] = run["stdout"][-2000:]
            result["stderr_tail"] = run["stderr"][-2000:]
    except Exception as err:
        result["status"] = "error"
        result["error"] = "%s: %s" % (type(err).__name__, err)
    finally:
        result["duration_sec"] = round(time.time() - started, 3)
        if server is not None:
            # shutdown() waits on the serve_forever loop, so it must only be
            # called when that loop actually started.
            if serving:
                server.shutdown()
            server.server_close()
        if keep:
            result["kept_dir"] = root
        else:
            # The capture may hold the reference's request bodies; it dies here.
            shutil.rmtree(root, ignore_errors=True)
    return result


# ---------------------------------------------------------------- scoring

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
    """zcode passes / scenarios the reference passes, over their intersection."""
    reference_passes = {
        scenario_id for scenario_id, row in (reference_status.get("scenarios") or {}).items()
        if row.get("status") == "pass"
    }
    considered = [r for r in zcode_results if r["id"] in reference_passes]
    passed = [r for r in considered if r["status"] == "pass"]
    return {
        "reference_passes": len(reference_passes),
        "considered": len(considered),
        "zcode_passes": len(passed),
        "score": (len(passed) / len(considered)) if considered else None,
        "missing_from_run": sorted(reference_passes - {r["id"] for r in zcode_results}),
    }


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
        "scenarios": sorted(results, key=lambda r: (r["category"], r["id"])),
    }
    payload.update(extra)
    path = os.path.join(RESULTS_DIR, "%s.json" % cli_name)
    with open(path, "w") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
        handle.write("\n")
    return path, payload


def write_reference_status(results, version):
    """Commit-safe status file: ids and pass/fail only, never request text."""
    payload = {
        "_comment": (
            "Which scenarios the reference CLI passes, so a zcode failure can be "
            "told apart from a broken scenario. Ids and pass/fail only -- no "
            "request bodies, no prompts, nothing model-facing."
        ),
        "reference_version": version,
        "updated_at": time.strftime("%Y-%m-%d", time.gmtime()),
        "scenarios": {
            r["id"]: {"status": r["status"], "category": r["category"]}
            for r in sorted(results, key=lambda r: r["id"])
        },
    }
    with open(REFERENCE_STATUS_PATH, "w") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
        handle.write("\n")
    return REFERENCE_STATUS_PATH


def write_baseline(results):
    payload = {
        "_comment": (
            "Scenario ids zcode passes today. bench/run.sh --check-baseline fails "
            "if any of them regresses. Add ids here as zcode starts passing them; "
            "never remove one without a reason in the commit message."
        ),
        "updated_at": time.strftime("%Y-%m-%d", time.gmtime()),
        "passing": sorted(r["id"] for r in results if r["status"] == "pass"),
    }
    with open(BASELINE_PATH, "w") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
        handle.write("\n")
    return BASELINE_PATH


# ------------------------------------------------------------------- main

def report(cli_name, results):
    say("")
    say("%s: %s" % (cli_name, "-" * max(4, 60 - len(cli_name))))
    width = max([len(r["id"]) for r in results] + [10])
    for result in sorted(results, key=lambda r: (r["category"], r["id"])):
        mark = {"pass": "PASS", "fail": "FAIL", "error": "ERR "}[result["status"]]
        say("  %s  %-*s  %-10s %5.1fs" % (mark, width, result["id"],
                                          result["category"], result["duration_sec"]))
        if result.get("error"):
            say("        error: %s" % result["error"])
        for failure in result["failures"]:
            say("        %s" % failure["assertion"])
            say("          expected: %s" % json.dumps(failure["expected"])[:400])
            say("          actual:   %s" % json.dumps(failure["actual"])[:400])
    summary = summarise(results)
    say("  %d/%d passed (%d failed, %d errored)"
        % (summary["passed"], summary["total"], summary["failed"], summary["errored"]))


def run_cli(cli_name, scenarios, jobs, keep, verbose):
    results = []
    if jobs <= 1:
        for item in scenarios:
            results.append(run_one(item, cli_name, keep, verbose))
            say("  %s %s/%s" % (results[-1]["status"].upper(), item.category, item.id))
        return results
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = {pool.submit(run_one, item, cli_name, keep, verbose): item
                   for item in scenarios}
        for future in concurrent.futures.as_completed(futures):
            result = future.result()
            results.append(result)
            say("  %s %s/%s" % (result["status"].upper(), result["category"], result["id"]))
    return results


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="bench/run.sh",
        description="zcode parity benchmark: scripted-mock, black-box, deterministic.",
    )
    parser.add_argument("--cli", default="zcode", choices=("zcode", "reference", "both"))
    parser.add_argument("--category", help="only scenarios in this category")
    parser.add_argument("--id", action="append", dest="ids",
                        help="only this scenario id (repeatable)")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--json", dest="json_out", help="also write the report here")
    parser.add_argument("--keep", action="store_true",
                        help="keep each scenario temp dir (debugging; captures survive)")
    parser.add_argument("--verbose", action="store_true",
                        help="include stdout/stderr tails for passing runs too")
    parser.add_argument("--list", action="store_true", help="list scenarios and exit")
    parser.add_argument("--check-baseline", action="store_true",
                        help="run zcode and fail if any id in baseline.json regressed")
    parser.add_argument("--write-baseline", action="store_true",
                        help="rewrite baseline.json from this zcode run")
    parser.add_argument("--write-reference-status", action="store_true",
                        help="rewrite reference_status.json from this reference run")
    args = parser.parse_args(argv)

    try:
        scenarios = scenario_mod.discover(SCENARIO_ROOT, args.category, args.ids)
    except scenario_mod.ScenarioError as err:
        sys.stderr.write("bench: malformed scenario\n%s\n" % err)
        return 2

    if args.list:
        for item in scenarios:
            say("%-12s %-28s %s" % (item.category, item.id, item.title))
        return 0
    if not scenarios:
        sys.stderr.write("bench: no scenarios matched\n")
        return 2

    clis = ("zcode",) if args.check_baseline else (
        adapters.ALL if args.cli == "both" else (args.cli,)
    )

    payloads = {}
    for cli_name in clis:
        adapter = adapters.load(cli_name)
        described = adapter.describe()
        say("bench: %s (%s%s) over %d scenario(s), jobs=%d"
            % (cli_name, described["binary"],
               " " + described["version"] if described.get("version") else "",
               len(scenarios), args.jobs))
        results = run_cli(cli_name, scenarios, args.jobs, args.keep, args.verbose)
        report(cli_name, results)
        extra = {"binary": described["binary"], "version": described.get("version")}
        if cli_name == "zcode":
            extra["parity"] = parity_score(results, load_json(REFERENCE_STATUS_PATH, {}))
            score = extra["parity"]["score"]
            if score is not None:
                say("  parity score: %.0f%% (%d/%d of the scenarios the reference passes)"
                    % (score * 100, extra["parity"]["zcode_passes"],
                       extra["parity"]["considered"]))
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
        say("bench: wrote %s" % args.json_out)

    if args.check_baseline:
        baseline = set(load_json(BASELINE_PATH, {}).get("passing") or [])
        ran = {r["id"]: r for r in payloads["zcode"]["scenarios"]}
        regressed = sorted(
            scenario_id for scenario_id in baseline
            if scenario_id in ran and ran[scenario_id]["status"] != "pass"
        )
        absent = sorted(scenario_id for scenario_id in baseline if scenario_id not in ran)
        if absent:
            say("bench: baseline ids not covered by this run: %s" % ", ".join(absent))
        if regressed:
            say("bench: BASELINE REGRESSION -- these passed before and now fail: %s"
                % ", ".join(regressed))
            return 1
        say("bench: baseline holds (%d id(s))" % len(baseline))
        return 0

    worst = 0
    for payload in payloads.values():
        if payload["summary"]["failed"] or payload["summary"]["errored"]:
            worst = 1
    return worst


if __name__ == "__main__":
    sys.exit(main())
