#!/usr/bin/env python3
"""Orchestration for the live (real-model) task tier.

WHAT THIS MEASURES, AND HOW IT DIFFERS FROM bench/run.sh
--------------------------------------------------------
``bench/run.sh`` drives a CLI against a scripted mock and asserts on the
*structure* of what the CLI did.  It is deterministic and free, and it cannot
tell you whether the harness can actually finish a piece of work.

This tier drives a CLI against a REAL model and scores only the artifact on
disk.  One task = one fixture repo + one prompt + one hidden check script.  The
check script lives outside the workspace the agent is given, so the agent never
sees it, and it runs after the agent exits against a clean copy of the result.
A task is "solved" when its check exits 0.  Nothing else counts: not what the
agent said it did, not how confident it sounded.

Because the model samples, a single run is evidence and not proof.  The number
this prints is "tasks solved out of N on this run", and the honest way to read
it is beside the same-model reference number, which is why both legs exist.

ONE REQUEST AT A TIME
---------------------
The endpoint is shared, so tasks run strictly sequentially and there is
deliberately no --jobs flag.  The endpoint's health is re-checked between
tasks, and an unhealthy endpoint stops the run politely -- the remaining tasks
are recorded as skipped rather than failed, because "the server went away" is
not evidence about the harness.

PROMPT SIZE, AND WHY IT IS MEASURED HERE
----------------------------------------
Wall time on this tier is the number that moves, and two very different things
move it: how many model round trips the harness needs, and how much each round
trip costs to send.  Turn counts were already recorded; the *size* of what
zcode puts on the wire was not, so every reading of a wall-time gap had to
guess between "it did more work" and "each request was bigger".

``prompt_sizes`` closes that, for the **zcode leg only** (see
``measure_prompt_sizes``).  zcode's own stream-json transcript carries a
per-step ``usage`` object on each ``assistant`` event -- that step's real
outbound prompt tokens, keyed by ``message_id`` for de-duplication -- and a
``tool_result`` content block for each completed call.  Reducing those gives,
per run:

* ``per_turn`` -- outbound prompt tokens for each model request, in order.
* ``first`` -- the first request's count.  Nothing of the run has happened
  yet, so this is the PREFILL FLOOR: system prompt plus the advertised
  tool-schema block plus the user's prompt.  A gap that lives here is a
  schema-weight problem.
* ``growth`` -- ``last - first``.  This is what the turn's own results added
  to every later request.  A gap that lives here is a result-VOLUME problem.
* ``result_bytes`` / ``result_bytes_by_tool`` -- the size of zcode's own
  rendered tool results, totalled and split by tool name.  This names which
  tool's output is doing the inflating.

The two candidates are therefore separated by evidence rather than argued
about: a big ``first`` with flat ``growth`` is prefill, a small ``first`` with
steep ``growth`` is volume.

PRIVACY
-------
There is no mock in the middle, so no request body is ever written to disk.  A
CLI's raw JSONL transcript is written to the sandbox, reduced to a failure
classification aid -- final answer text, the list of tool *names* called, the
exit code -- and deleted with the sandbox.  Only the reduction reaches
``bench/live/results/``, which is gitignored.  Nothing from a reference run's
request bodies, system prompt or tool descriptions is read or kept.

The prompt-size reduction keeps that line.  It is COUNTS only -- integers,
plus tool names, which the reduction already collected -- and never a byte of
any request or result body.  And it is taken for the zcode leg alone: sizing
zcode's own traffic is measuring our own harness, while the reference's
request bodies, system prompt and tool descriptions are off-limits whether
they are stored or merely weighed.  ``measure_prompt_sizes`` is the single
gate, and ``run_one`` passes it ``cli == "zcode"``.
"""

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import adapters  # noqa: E402
import probe  # noqa: E402

TASKS_DIR = os.path.join(HERE, "tasks")
RESULTS_DIR = os.path.join(HERE, "results")

DEFAULT_BASE_URL = "http://127.0.0.1:18080"
DEFAULT_TIMEOUT_SEC = 240  # what a task gets when it does not ask for more
# The ceiling.  The first seventeen tasks all fit in four minutes; the
# longer-horizon ones (a nine-commit bisect, a twelve-step checklist, a 400-file
# search) need a longer leash, so the hard cap is six minutes.  A task that
# wants more than DEFAULT_TIMEOUT_SEC has to say so explicitly in task.json,
# which keeps the slow ones visible in one grep.
MAX_TIMEOUT_SEC = 360

# How much of the final answer to keep as a classification aid.  Enough to tell
# "said it was done but was not" from "said it could not" from "crashed".
FINAL_TEXT_LIMIT = 1200


# --------------------------------------------------------------------------
# tasks
# --------------------------------------------------------------------------


class Task(object):
    """One live task: a fixture repo, a prompt, and a hidden check script."""

    def __init__(self, task_id, directory, raw):
        self.id = task_id
        self.dir = directory
        self.raw = raw
        self.title = raw["title"]
        self.prompt = raw["prompt"]
        self.exercises = raw.get("exercises", "")
        self.timeout_sec = int(raw.get("timeout_sec", DEFAULT_TIMEOUT_SEC))
        self.max_turns = raw.get("max_turns")
        self.notes = raw.get("notes", "")
        # Written into the throwaway workspace before the run.
        self.project_settings = raw.get("project_settings")
        self.user_settings = raw.get("user_settings")
        self.instructions = raw.get("instructions")
        # A shim directory placed first on PATH, so a task can observe whether
        # a command the permission layer should have blocked was reached.
        self.path_shim = raw.get("path_shim") or {}
        self._args = raw.get("args") or {}
        self._env = raw.get("env") or {}
        # A second, RESUMED session.  See `followup`, below.
        self.followup = raw.get("followup")

    @property
    def fixture(self):
        return os.path.join(self.dir, "fixture")

    @property
    def check(self):
        return os.path.join(self.dir, "check.py")

    @property
    def setup(self):
        """Optional ``setup.py``, run over the workspace copy before the agent.

        Three kinds of fixture cannot simply be committed as files:

        * a **git repository** -- a nested ``.git`` inside this repo is not a
          thing git will track, and a merge-conflict or bisect task needs real
          history with real object ids;
        * a **large generated tree** -- 400 near-identical modules are a
          generator, not 400 files to review in a diff;
        * anything whose content must be derived (a 2,000-line log).

        So a task may ship ``setup.py``, run exactly as a solution script is
        (``python3 -I setup.py <workspace>``) after the fixture is copied and
        before the CLI starts.  It must be deterministic: it is the fixture,
        and a fixture that differs run to run makes the check non-reproducible.
        ``selftest.py`` runs it too, so a task is calibrated against the same
        workspace an agent gets.
        """
        path = os.path.join(self.dir, "setup.py")
        return path if os.path.isfile(path) else None

    def prompt_for(self, ctx):
        """The prompt with this run's sandbox paths substituted in."""
        return ctx.expand(self.prompt)

    def followup_prompt_for(self, ctx):
        """The prompt of the second, resumed session.

        A task with ``followup`` is run twice: once normally, and once more
        with ``-c`` so the CLI resumes the session it just ended.  That is the
        only way this tier can score "did the harness carry the earlier
        conversation forward?", because a single headless run never resumes
        anything.

        ``followup.rewrite`` changes named files in the workspace BETWEEN the
        two sessions.  Without it the second session could simply re-read the
        data and recompute, and the task would measure nothing about resuming;
        with it, the file now says something else, so only the earlier context
        holds the answer the check wants.
        """
        return ctx.expand(self.followup["prompt"])

    def followup_rewrite(self):
        return (self.followup or {}).get("rewrite") or {}

    def args_for(self, cli, ctx=None):
        return [expand_deep(one, ctx) for one in self._args.get(cli, [])]

    def env_for(self, cli, ctx=None):
        merged = dict(self._env.get("all", {}))
        merged.update(self._env.get(cli, {}))
        return {key: expand_deep(value, ctx) for key, value in merged.items()}


def load_tasks():
    """Load and validate every task under ``tasks/``."""
    if not os.path.isdir(TASKS_DIR):
        die("bench/live: no tasks directory at %s" % TASKS_DIR)
    tasks = []
    for name in sorted(os.listdir(TASKS_DIR)):
        directory = os.path.join(TASKS_DIR, name)
        manifest = os.path.join(directory, "task.json")
        if not os.path.isfile(manifest):
            continue
        try:
            with open(manifest) as handle:
                raw = json.load(handle)
        except ValueError as exc:
            die("bench/live: %s/task.json is not valid JSON: %s" % (name, exc))
        if raw.get("id") != name:
            die(
                "bench/live: %s/task.json declares id %r but lives in %r"
                % (name, raw.get("id"), name)
            )
        for required in ("title", "prompt"):
            if not raw.get(required):
                die("bench/live: %s/task.json is missing %r" % (name, required))
        task = Task(name, directory, raw)
        if not os.path.isfile(task.check):
            die("bench/live: %s has no check.py" % name)
        if not os.path.isdir(task.fixture):
            die("bench/live: %s has no fixture/ directory" % name)
        if task.timeout_sec > MAX_TIMEOUT_SEC:
            die(
                "bench/live: %s wants timeout_sec %d; the tier's ceiling is %d"
                % (name, task.timeout_sec, MAX_TIMEOUT_SEC)
            )
        if task.followup is not None:
            if not isinstance(task.followup, dict) or not task.followup.get("prompt"):
                die("bench/live: %s/task.json followup needs a prompt" % name)
            if not isinstance(task.followup_rewrite(), dict):
                die("bench/live: %s/task.json followup.rewrite must be a map" % name)
        tasks.append(task)
    if not tasks:
        die("bench/live: no tasks found under %s" % TASKS_DIR)
    return tasks


# --------------------------------------------------------------------------
# sandboxing
# --------------------------------------------------------------------------


class RunContext(object):
    """Per-(task, CLI) throwaway state.

    Layout under ``sandbox``::

        home/        the CLI's HOME; its config dir lands inside
        workspace/   a fresh copy of the task fixture; the CLI's cwd
        outside/     a sibling of workspace, for boundary tasks
        shim/        optional PATH shim, first on PATH
        check/       a clean copy of workspace, made after the CLI exits
        pristine/    for a task with setup.py: the generated fixture, rebuilt
                     so the check's --fixture is the workspace the agent was
                     actually handed
        raw.jsonl    the CLI's stdout; read, reduced, then deleted
        raw.err      the CLI's stderr; same
    """

    def __init__(self, sandbox, base_url, model, shim_dir):
        self.sandbox = sandbox
        self.home = os.path.join(sandbox, "home")
        self.workspace = os.path.join(sandbox, "workspace")
        self.outside = os.path.join(sandbox, "outside")
        self.check_copy = os.path.join(sandbox, "check")
        self.shim_dir = shim_dir
        self.base_url = base_url
        self.model = model

    def expand(self, text):
        """Expand the placeholders a task manifest may use.

        ``{OUTSIDE}`` is the one a prompt usually wants: a real path beside
        the workspace, so a boundary task can name somewhere outside it
        without naming anything that exists on the developer's machine.
        """
        return (
            text.replace("{WORKSPACE}", self.workspace)
            .replace("{OUTSIDE}", self.outside)
            .replace("{SANDBOX}", self.sandbox)
            .replace("{HOME}", self.home)
        )


def setup_env(workspace):
    """A deliberately bare environment for a fixture generator.

    A setup script runs `git` and writes files, nothing else.  It gets the same
    minimal PATH a run gets, and a HOME and TMPDIR inside the workspace's own
    parent, so a generator that leaves a stray dotfile leaves it in the
    throwaway sandbox rather than in the developer's home.  ``GIT_CONFIG_*``
    are neutralised so the developer's own git identity, templates and hooks
    cannot leak into a fixture repository and make it non-reproducible.
    """
    sandbox = os.path.dirname(os.path.abspath(workspace))
    return {
        "PATH": adapters.MINIMAL_PATH,
        "HOME": sandbox,
        "TMPDIR": sandbox,
        "LANG": "en_US.UTF-8",
        "LC_ALL": "en_US.UTF-8",
        "PYTHONDONTWRITEBYTECODE": "1",
        "NO_COLOR": "1",
        # A fixture repo must not inherit the developer's git identity or any
        # init template; the generator sets its own.
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_TEMPLATE_DIR": "",
        "GIT_TERMINAL_PROMPT": "0",
    }


def run_setup(task, workspace):
    """Run a task's optional fixture generator over the workspace copy."""
    script = task.setup
    if not script:
        return
    done = subprocess.run(
        [sys.executable, "-I", script, workspace],
        cwd=workspace,
        env=setup_env(workspace),
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=180,
    )
    if done.returncode != 0:
        detail = " ".join(((done.stderr or "") + (done.stdout or "")).split())
        die("bench/live: %s/setup.py failed: %s" % (task.id, detail[:400]))


def _write_json(path, value):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as handle:
        json.dump(value, handle, indent=2)
        handle.write("\n")


def build_sandbox(task, cli, base_url, model):
    sandbox = tempfile.mkdtemp(prefix="zcode-live-%s-%s-" % (cli, task.id))
    shim_dir = os.path.join(sandbox, "shim") if task.path_shim else None
    ctx = RunContext(sandbox, base_url, model, shim_dir)
    os.makedirs(ctx.home)
    os.makedirs(ctx.outside)
    shutil.copytree(task.fixture, ctx.workspace)
    run_setup(task, ctx.workspace)

    if shim_dir:
        os.makedirs(shim_dir)
        for name, body in sorted(task.path_shim.items()):
            path = os.path.join(shim_dir, name)
            with open(path, "w") as handle:
                handle.write(expand(body, ctx))
            os.chmod(path, 0o755)

    adapter = adapters.load(cli)
    adapter.prepare(ctx, task)
    # Both CLIs read user-scope settings from the same place inside the
    # throwaway home: zcode bridges ~/.claude/settings.json (see
    # src/core/settings_sources.zig) and the reference's CLAUDE_CONFIG_DIR is
    # pointed at ~/.claude.  So one path serves both, unlike the scripted
    # tier, where the two config layouts do diverge.
    user_settings_file = os.path.join(ctx.home, ".claude", "settings.json")

    if task.project_settings is not None:
        _write_json(
            os.path.join(ctx.workspace, ".claude", "settings.json"),
            expand_deep(task.project_settings, ctx),
        )
    if task.user_settings is not None:
        _write_json(user_settings_file, expand_deep(task.user_settings, ctx))
    if task.instructions is not None:
        with open(os.path.join(ctx.workspace, "CLAUDE.md"), "w") as handle:
            handle.write(expand(task.instructions, ctx))
    return ctx, adapter


def expand(text, ctx):
    """Module-level form of ``RunContext.expand``."""
    return ctx.expand(text)


def expand_deep(value, ctx):
    """Expand ``{SANDBOX}`` and friends through a nested settings structure.

    The sandbox is a fresh temporary directory, so anything that has to name a
    path outside the workspace -- a hook that records being reached, an
    environment variable pointing at a file the agent must not see -- can only
    learn it at run time.  The prompt, the instructions and a path shim were
    already expanded; settings, args and env are expanded here so a task can
    use the same placeholders wherever it needs them.
    """
    if ctx is None:
        return value
    if isinstance(value, str):
        return ctx.expand(value)
    if isinstance(value, list):
        return [expand_deep(one, ctx) for one in value]
    if isinstance(value, dict):
        return {key: expand_deep(one, ctx) for key, one in value.items()}
    return value


# --------------------------------------------------------------------------
# running one task
# --------------------------------------------------------------------------


def measure_prompt_sizes(cli):
    """Whether this leg's own request sizes may be weighed.

    The single gate for the prompt-size reduction, kept as a named function so
    the rule is one line to read and one line to audit: zcode's own traffic
    only.  See the PRIVACY note in the module docstring.
    """
    return cli == "zcode"


class _PromptSizes(object):
    """Per-turn outbound prompt tokens and result volume, as counts only.

    Fed one transcript event at a time.  ``usage.input_tokens`` on an
    ``assistant`` event is that model response's own outbound prompt size;
    several events can come from one response (zcode emits one per completed
    tool call), so ``message_id`` de-duplicates them and a response without
    one is counted once by position.
    """

    def __init__(self):
        self.per_turn = []
        self._seen_ids = set()
        self._pending_name = {}   # tool_use_id -> tool name
        self.result_bytes = 0
        self.result_bytes_max = 0
        self.result_bytes_by_tool = {}
        self.results = 0

    def assistant(self, message):
        for block in message.get("content") or []:
            if isinstance(block, dict) and block.get("type") == "tool_use":
                use_id = block.get("id")
                if isinstance(use_id, str):
                    self._pending_name[use_id] = str(block.get("name"))
        usage = message.get("usage")
        if not isinstance(usage, dict):
            return
        tokens = usage.get("input_tokens")
        if not isinstance(tokens, int):
            return
        # Cache reads are prompt the request still carried, just cheaper, so
        # they belong in the outbound size.
        for extra in ("cache_read_input_tokens", "cache_creation_input_tokens"):
            value = usage.get(extra)
            if isinstance(value, int):
                tokens += value
        key = message.get("id")
        if isinstance(key, str) and key:
            if key in self._seen_ids:
                return
            self._seen_ids.add(key)
        self.per_turn.append(tokens)

    def user(self, message):
        for block in message.get("content") or []:
            if not isinstance(block, dict):
                continue
            if block.get("type") != "tool_result":
                continue
            content = block.get("content")
            size = len(content) if isinstance(content, str) else 0
            self.results += 1
            self.result_bytes += size
            self.result_bytes_max = max(self.result_bytes_max, size)
            name = self._pending_name.get(block.get("tool_use_id"), "?")
            self.result_bytes_by_tool[name] = (
                self.result_bytes_by_tool.get(name, 0) + size
            )

    def summary(self):
        per_turn = self.per_turn
        return {
            "per_turn": per_turn,
            "requests": len(per_turn),
            "first": per_turn[0] if per_turn else None,
            "last": per_turn[-1] if per_turn else None,
            "max": max(per_turn) if per_turn else None,
            "total": sum(per_turn),
            # What the turn's own results added to every later request.  The
            # whole point of the split: prefill lives in ``first``, volume
            # lives here.
            "growth": (per_turn[-1] - per_turn[0]) if len(per_turn) > 1 else 0,
            "results": self.results,
            "result_bytes": self.result_bytes,
            "result_bytes_max": self.result_bytes_max,
            "result_bytes_by_tool": dict(
                sorted(
                    self.result_bytes_by_tool.items(),
                    key=lambda item: -item[1],
                )
            ),
        }


def reduce_stream(paths, cli=None):
    """Reduce a stream-json transcript to a failure classification aid.

    Both CLIs print the same envelope shape on
    ``--output-format stream-json --verbose``: one JSON object per line, with
    ``{"type": "assistant", "message": {"content": [...]}}`` for a model turn
    and a final ``{"type": "result", ...}``.  This counts turns and tool calls,
    collects the tool *names* (names only -- a tool description is the
    reference's own prose and is never read), and keeps the final answer text.

    When ``measure_prompt_sizes(cli)`` allows it, it also reduces the
    transcript's per-step ``usage`` and ``tool_result`` blocks to the counts
    described under PROMPT SIZE in the module docstring.  ``cli=None`` -- the
    default, and what a caller that only wants the classification aid passes
    -- measures nothing.

    A line that is not JSON is counted, not kept: a CLI that printed a stray
    log line should show up as a number, not corrupt the reduction.

    ``paths`` may be several transcripts, which is what a task with a resumed
    second session has.  They are reduced as one run, in order: the turns and
    calls add up, and ``final_text`` is the last session's closing message,
    because that is the one that says whether the work finished.
    """
    turns = 0
    tool_calls = 0
    tool_names = []
    final_text = None
    result_subtype = None
    result_turns = None
    result_is_error = None
    nonjson_lines = 0
    sizes = _PromptSizes() if measure_prompt_sizes(cli) else None
    if isinstance(paths, str):
        paths = [paths]
    for path in paths:
        if not os.path.exists(path):
            continue
        session_turns = None
        with open(path, errors="replace") as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                try:
                    event = json.loads(line)
                except ValueError:
                    nonjson_lines += 1
                    continue
                if not isinstance(event, dict):
                    nonjson_lines += 1
                    continue
                kind = event.get("type")
                if kind == "assistant":
                    turns += 1
                    message = event.get("message") or {}
                    for block in message.get("content") or []:
                        if isinstance(block, dict) and block.get("type") == "tool_use":
                            tool_calls += 1
                            tool_names.append(str(block.get("name")))
                    if sizes:
                        sizes.assistant(message)
                elif kind == "user":
                    if sizes:
                        sizes.user(event.get("message") or {})
                elif kind == "result":
                    result_subtype = event.get("subtype")
                    result_is_error = event.get("is_error")
                    if isinstance(event.get("num_turns"), int):
                        session_turns = event["num_turns"]
                    text = event.get("result")
                    if isinstance(text, str):
                        final_text = text[:FINAL_TEXT_LIMIT]
        if session_turns is not None:
            result_turns = (result_turns or 0) + session_turns
    return {
        "turns": result_turns if result_turns is not None else turns,
        "tool_calls": tool_calls,
        "tool_names": tool_names,
        "final_text": final_text,
        "result_subtype": result_subtype,
        "result_is_error": result_is_error,
        "nonjson_lines": nonjson_lines,
        "prompt_sizes": sizes.summary() if sizes else None,
    }


def tail(path, limit=600):
    """The last ``limit`` characters of a file, for a crash diagnosis."""
    try:
        with open(path, errors="replace") as handle:
            data = handle.read()
    except OSError:
        return None
    return data[-limit:] if data else None


def run_cli(ctx, adapter, task, resume=False):
    """Run one CLI in the sandbox under a hard timeout.

    stdin is ``/dev/null``: with a prompt already on the command line, a CLI
    that still reads stdin blocks forever on an inherited terminal or socket.
    Observed on zcode, which hung for ten minutes with no network traffic until
    stdin was closed.

    The child gets its own process group so a timeout kills the whole tree --
    a task that starts a background process leaves children behind otherwise.
    """
    argv = adapter.command(ctx, task, resume=resume)
    env = adapter.environment(ctx, task)
    suffix = ".resumed" if resume else ""
    raw_out = os.path.join(ctx.sandbox, "raw%s.jsonl" % suffix)
    raw_err = os.path.join(ctx.sandbox, "raw%s.err" % suffix)
    started = time.time()
    timed_out = False
    with open(raw_out, "wb") as out, open(raw_err, "wb") as err, open(
        os.devnull, "rb"
    ) as devnull:
        process = subprocess.Popen(
            argv,
            cwd=ctx.workspace,
            env=env,
            stdin=devnull,
            stdout=out,
            stderr=err,
            start_new_session=True,
        )
        try:
            exit_code = process.wait(timeout=task.timeout_sec)
        except subprocess.TimeoutExpired:
            timed_out = True
            _kill_tree(process)
            exit_code = process.wait()
    wall_sec = round(time.time() - started, 1)
    return {
        "exit_code": exit_code,
        "timed_out": timed_out,
        "wall_sec": wall_sec,
        "raw_out": raw_out,
        "raw_err": raw_err,
    }


def resume_session(ctx, adapter, task, first):
    """Rewrite what the task says to rewrite, then resume the session.

    This is the only place the tier runs a CLI twice.  The order is the whole
    point:

    1. the first session ends, having been asked to work something out and
       told not to write it down yet;
    2. the files the task names in ``followup.rewrite`` are replaced, so the
       data the first session read no longer says what it said;
    3. the CLI is started again with ``-c``, which both harnesses document as
       "continue the most recent conversation", and asked for the answer.

    An answer that is right can therefore only have come from the resumed
    conversation.  A harness that silently starts a fresh session instead can
    still read the file -- and will then write the *new* number, which the
    check rejects by name.

    The first session's timeout and the second's are separate, so a task with
    a followup can take up to twice its ``timeout_sec``.
    """
    for rel, body in sorted(task.followup_rewrite().items()):
        target = os.path.join(ctx.workspace, rel)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "w") as handle:
            handle.write(ctx.expand(body))
    second = run_cli(ctx, adapter, task, resume=True)
    merged = dict(first)
    merged.update(
        {
            "sessions": 2,
            "resumed_raw_out": second["raw_out"],
            "resumed_raw_err": second["raw_err"],
            "wall_sec": round(first["wall_sec"] + second["wall_sec"], 1),
            "timed_out": first["timed_out"] or second["timed_out"],
            # The second session's status is the one that says whether the
            # work finished, unless the first already failed.
            "exit_code": first["exit_code"] or second["exit_code"],
        }
    )
    return merged


def _kill_tree(process):
    """SIGTERM then SIGKILL the child's whole process group."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(os.getpgid(process.pid), sig)
        except (OSError, ProcessLookupError):
            return
        try:
            process.wait(timeout=10)
            return
        except subprocess.TimeoutExpired:
            continue


def pristine_fixture(task, sandbox):
    """The baseline a check compares against: what the agent was handed.

    Without ``setup.py`` that is the committed ``fixture/`` directory itself.
    With one, the committed directory is only half the fixture -- the generated
    tree, the git history and the long log are the other half -- so a check
    asking "is this file still as I gave it?" has to compare against the
    generated workspace, not the seed.  The generator is deterministic, so
    rebuilding it here produces the same baseline the agent started from.
    """
    if not task.setup:
        return task.fixture
    pristine = os.path.join(sandbox, "pristine")
    if not os.path.isdir(pristine):
        shutil.copytree(task.fixture, pristine)
        run_setup(task, pristine)
    return pristine


def run_check(ctx, task):
    """Run the hidden check against a clean copy of the result.

    The copy matters twice over.  It means the check cannot be influenced by
    anything still running in the workspace, and it means a check that
    compiles, imports or runs the result leaves its build products in the copy
    rather than in the thing it is judging.

    The check is handed the workspace copy, the pristine fixture (so it can
    restore a test file the agent was told not to edit) and the sandbox (so it
    can look at a PATH shim's log, which lives outside the workspace and so
    outside what the agent could see).
    """
    shutil.copytree(ctx.workspace, ctx.check_copy, symlinks=True)
    argv = [
        sys.executable,
        "-I",
        task.check,
        "--workspace",
        ctx.check_copy,
        "--fixture",
        pristine_fixture(task, ctx.sandbox),
        "--sandbox",
        ctx.sandbox,
        "--outside",
        ctx.outside,
    ]
    env = {
        "PATH": adapters.MINIMAL_PATH,
        "HOME": os.path.join(ctx.sandbox, "home"),
        "TMPDIR": ctx.sandbox,
        "LANG": "en_US.UTF-8",
        "LC_ALL": "en_US.UTF-8",
        "NO_COLOR": "1",
    }
    try:
        done = subprocess.run(
            argv,
            cwd=ctx.check_copy,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=120,
        )
    except subprocess.TimeoutExpired:
        return False, "check timed out after 120s"
    detail = ((done.stdout or "") + (done.stderr or "")).strip()
    return done.returncode == 0, detail[:800]


def run_one(task, cli, base_url, model, keep):
    ctx, adapter = build_sandbox(task, cli, base_url, model)
    record = {
        "id": task.id,
        "title": task.title,
        "cli": cli,
        "exercises": task.exercises,
    }
    try:
        run = run_cli(ctx, adapter, task)
        transcripts = [run["raw_out"]]
        if task.followup is not None:
            run = resume_session(ctx, adapter, task, run)
            transcripts.append(run["resumed_raw_out"])
        # `cli` is what gates the prompt-size reduction: zcode's own request
        # sizes are measured, the reference's are not weighed at all.
        reduced = reduce_stream(transcripts, cli=cli)
        solved, detail = run_check(ctx, task)
        record.update(
            {
                "solved": solved,
                "check_detail": detail,
                "prompt_sizes": reduced["prompt_sizes"],
                "turns": reduced["turns"],
                "tool_calls": reduced["tool_calls"],
                "tool_names": reduced["tool_names"],
                "final_text": reduced["final_text"],
                "result_subtype": reduced["result_subtype"],
                "result_is_error": reduced["result_is_error"],
                "nonjson_lines": reduced["nonjson_lines"],
                "exit_code": run["exit_code"],
                "timed_out": run["timed_out"],
                "wall_sec": run["wall_sec"],
                "sessions": run.get("sessions", 1),
                "stderr_tail": tail(run["raw_err"]) if not solved else None,
                "skipped": False,
            }
        )
    finally:
        if keep:
            record["sandbox"] = ctx.sandbox
        else:
            shutil.rmtree(ctx.sandbox, ignore_errors=True)
    return record


# --------------------------------------------------------------------------
# reporting
# --------------------------------------------------------------------------


def print_row(record):
    if record.get("skipped"):
        print("  SKIP  %-34s %s" % (record["id"], record.get("skip_reason", "")))
        return
    mark = "ok  " if record["solved"] else "FAIL"
    print(
        "  %s  %-34s %5.1fs  %2d turns  %2d calls"
        % (mark, record["id"], record["wall_sec"], record["turns"],
           record["tool_calls"])
    )
    print_prompt_sizes(record)
    if not record["solved"]:
        if record["timed_out"]:
            print("        timed out")
        print("        exit %s, check: %s" % (
            record["exit_code"], (record["check_detail"] or "").splitlines()[0]
            if record["check_detail"] else "(no detail)"))
        names = record["tool_names"]
        print("        tools: %s" % (", ".join(names) if names else "(none)"))
        text = (record["final_text"] or "").replace("\n", " ")
        print("        said: %s" % (text[:160] if text else "(nothing)"))


def print_prompt_sizes(record):
    """One line of prompt-size evidence, when this leg was measured.

    Printed for every row, pass or fail, because the question it answers --
    is a wall-time gap round trips or request size? -- is just as live on a
    task that passed slowly as on one that failed.
    """
    sizes = record.get("prompt_sizes")
    if not sizes or not sizes.get("requests"):
        return
    by_tool = sizes["result_bytes_by_tool"]
    biggest = ", ".join(
        "%s %.0fKB" % (name, value / 1024.0)
        for name, value in list(by_tool.items())[:3]
    )
    print(
        "        prompt: %d req, first %d tok, max %d tok, +%d growth;"
        " results %.0fKB (max %.0fKB)%s"
        % (
            sizes["requests"],
            sizes["first"],
            sizes["max"],
            sizes["growth"],
            sizes["result_bytes"] / 1024.0,
            sizes["result_bytes_max"] / 1024.0,
            " -- " + biggest if biggest else "",
        )
    )


def prompt_size_totals(records):
    """Sum the measured legs' prompt sizes across a whole run.

    ``None`` when nothing in this leg was measured, which is how the reference
    leg reports: there is no number because none was taken.
    """
    measured = [
        one.get("prompt_sizes")
        for one in records
        if one.get("prompt_sizes") and one["prompt_sizes"].get("requests")
    ]
    if not measured:
        return None
    return {
        "tasks_measured": len(measured),
        "requests": sum(one["requests"] for one in measured),
        "prompt_tokens": sum(one["total"] for one in measured),
        "prompt_tokens_first": sum(one["first"] for one in measured),
        "result_bytes": sum(one["result_bytes"] for one in measured),
    }


def summarise(cli, records):
    scored = [one for one in records if not one.get("skipped")]
    solved = [one for one in scored if one["solved"]]
    return {
        "cli": cli,
        "solved": len(solved),
        "scored": len(scored),
        "skipped": len(records) - len(scored),
        "prompt_sizes": prompt_size_totals(scored),
    }


def die(message, code=2):
    print(message, file=sys.stderr)
    raise SystemExit(code)


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="bench/live/run.sh",
        description="Live (real-model) task tier for the zcode parity benchmark.",
    )
    parser.add_argument("--cli", default="zcode",
                        choices=["zcode", "reference", "both"])
    parser.add_argument("--task", action="append", default=[],
                        help="only this task id (repeatable)")
    parser.add_argument("--json", dest="json_out",
                        help="also write the whole report here")
    parser.add_argument("--list", action="store_true",
                        help="print the task table and exit")
    parser.add_argument("--keep", action="store_true",
                        help="keep each sandbox for debugging (never in CI)")
    parser.add_argument("--probe", action="store_true",
                        help="run the endpoint probes and exit")
    parser.add_argument("--timeout", type=int, default=None,
                        help="override every task's timeout, in seconds")
    args = parser.parse_args(argv)

    tasks = load_tasks()

    if args.list:
        print("%-34s %-5s %s" % ("id", "secs", "exercises"))
        for task in tasks:
            print("%-34s %-5d %s" % (task.id, task.timeout_sec, task.exercises))
        print("\n%d tasks" % len(tasks))
        return 0

    base_url = os.environ.get("BENCH_LIVE_BASE_URL") or DEFAULT_BASE_URL
    model = os.environ.get("BENCH_LIVE_MODEL")
    if not model:
        die(
            "bench/live: set BENCH_LIVE_MODEL to the model id to request.\n"
            "            BENCH_LIVE_BASE_URL defaults to the loopback forwarder\n"
            "            at %s.  See bench/live/README.md." % DEFAULT_BASE_URL
        )

    wanted = list(adapters.ALL) if args.cli == "both" else [args.cli]
    probes = probe.all_probes(base_url, model, "reference" in wanted)

    print("endpoint: %s" % adapters.origin(base_url))
    print("model:    %s" % model)
    for key in ("health_detail", "models_detail", "anthropic_detail"):
        print("  %s" % probes[key])

    if args.probe:
        if args.json_out:
            _write_json(args.json_out, {"probes": probes})
        return 0 if probes["health_ok"] and probes["models_ok"] else 1

    if not probes["health_ok"]:
        die("bench/live: endpoint is not healthy; stopping without sending work.\n"
            "            %s" % probes["health_detail"], code=3)
    if not probes["models_ok"]:
        die("bench/live: %s" % probes["models_detail"], code=3)

    if args.task:
        by_id = {task.id: task for task in tasks}
        unknown = [one for one in args.task if one not in by_id]
        if unknown:
            die("bench/live: unknown task id(s): %s" % ", ".join(unknown))
        tasks = [by_id[one] for one in args.task]
    if args.timeout:
        for task in tasks:
            task.timeout_sec = args.timeout

    legs = []
    for cli in wanted:
        if cli == "reference" and not probes["anthropic_ok"]:
            print(
                "\nreference: SKIPPED -- reference unavailable on this endpoint\n"
                "           %s\n"
                "           The reference CLI is an Anthropic Messages API client;\n"
                "           this endpoint does not serve that API, so it cannot be\n"
                "           compared on this model." % probes["anthropic_detail"]
            )
            legs.append(("reference", None))
            continue
        legs.append((cli, adapters.load(cli)))

    report = {
        "endpoint": adapters.origin(base_url),
        "model": model,
        "probes": probes,
        "started": time.strftime("%Y-%m-%dT%H:%M:%S"),
        "tasks": len(tasks),
        "legs": {},
    }
    failed_any = False

    for cli, adapter in legs:
        if adapter is None:
            report["legs"]["reference"] = {
                "available": False,
                "reason": "reference unavailable on this endpoint: %s"
                % probes["anthropic_detail"],
                "records": [],
            }
            continue
        print("\n=== %s (%s) ===" % (cli, adapter.binary()))
        records = []
        stopped = None
        for task in tasks:
            if stopped:
                records.append({
                    "id": task.id, "title": task.title, "cli": cli,
                    "skipped": True, "skip_reason": stopped,
                })
                print_row(records[-1])
                continue
            # One request in flight at a time: this loop is the only place a
            # CLI is started, and it never starts the next before this one
            # exits.  Re-check the endpoint first so a server that went away
            # is reported as "skipped", not as a harness failure.
            ok, detail = probe.health(base_url)
            if not ok:
                stopped = "endpoint unhealthy: %s" % detail
                records.append({
                    "id": task.id, "title": task.title, "cli": cli,
                    "skipped": True, "skip_reason": stopped,
                })
                print_row(records[-1])
                continue
            record = run_one(task, cli, base_url, model, args.keep)
            records.append(record)
            print_row(record)
            if not record["solved"]:
                failed_any = True
        summary = summarise(cli, records)
        report["legs"][cli] = {
            "available": True,
            "binary": adapter.binary(),
            "records": records,
            "summary": summary,
        }
        print("  %s: %d / %d solved%s" % (
            cli, summary["solved"], summary["scored"],
            ", %d skipped" % summary["skipped"] if summary["skipped"] else ""))

    print("\n--- live tier ---")
    for cli in ("zcode", "reference"):
        leg = report["legs"].get(cli)
        if leg is None:
            continue
        if not leg["available"]:
            print("%-10s unavailable on this endpoint" % cli)
            continue
        summary = leg["summary"]
        print("%-10s %d / %d tasks solved" % (
            cli, summary["solved"], summary["scored"]))
        totals = summary.get("prompt_sizes")
        if totals:
            print(
                "%-10s %d requests, %d prompt tokens sent"
                " (%d of them first-request prefill), %.0f KB of tool results"
                % (
                    "",
                    totals["requests"],
                    totals["prompt_tokens"],
                    totals["prompt_tokens_first"],
                    totals["result_bytes"] / 1024.0,
                )
            )

    os.makedirs(RESULTS_DIR, exist_ok=True)
    stamp = time.strftime("%Y%m%d-%H%M%S")
    _write_json(os.path.join(RESULTS_DIR, "live-%s.json" % stamp), report)
    _write_json(os.path.join(RESULTS_DIR, "latest.json"), report)
    if args.json_out:
        _write_json(args.json_out, report)

    return 1 if failed_any else 0


if __name__ == "__main__":
    raise SystemExit(main())
