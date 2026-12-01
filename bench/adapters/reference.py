"""Adapter for the reference CLI: the installed `claude` binary.

The reference exists only to calibrate the benchmark.  Its role is to answer
one question per scenario -- "is this scenario well-formed, i.e. does a CLI
that implements the documented behaviour pass it?" -- so that a zcode failure
can be read as a zcode gap rather than a broken expectation.

HOW IT IS RUN, AND WHY
----------------------
Non-interactive only (`claude -p ...`), under a complete env replacement:
  * HOME and CLAUDE_CONFIG_DIR both point inside the scenario temp dir, so
    the user's real ~/.claude, their login, their history and their
    MCP servers are untouched and unreadable.
  * ANTHROPIC_BASE_URL points at the loopback mock and ANTHROPIC_API_KEY is
    the string "bench-dummy", so there is no route to the real API and no
    spend.  ANTHROPIC_AUTH_TOKEN is set to the same dummy, since a leftover
    OAuth token would otherwise take precedence over the key.
  * The env is built from scratch (see adapters.base_env), never inherited,
    which is the `env -i` form: no CLAUDE*, CLAUDECODE* or ANTHROPIC*
    variable from the developer's shell survives into a run.
  * Telemetry, error reporting, auto-update and the non-essential traffic
    knobs are switched off, so the only thing the process talks to is the
    mock.  A request to anything else shows up in the capture and can be
    asserted against with `no_request_to`.
  * Every invocation gets a hard timeout from the runner.

WHAT IS NEVER KEPT
------------------
The reference's request bodies -- system prompt, tool descriptions, any
model-facing prose -- are written only to the capture file under the scenario
temp dir, read by the assertion layer, and deleted with the temp dir when the
scenario finishes.  Nothing from a reference request body is committed, and
bench/reference_status.json records only "scenario id -> pass/fail" plus the
reference's version string.  Assertions may look at structure (how many
requests, which tool *names* were advertised, whether a tool_result followed
a tool_use, whether the scenario's own marker string came back) and never at
prose.

FLAG SPELLING
-------------
  -p / --print                headless mode (zcode spells this --print only)
  --output-format text|json|stream-json
  --model, --settings, --permission-mode, --max-turns, --add-dir,
  --append-system-prompt      same spelling as zcode
  --verbose                   required alongside --output-format stream-json

CONFIG LAYOUT
-------------
  $CLAUDE_CONFIG_DIR/settings.json  user-scope settings
  <workdir>/.claude/settings.json   project-scope settings
  <workdir>/CLAUDE.md               project instructions
  <workdir>/.mcp.json               project MCP servers
  $CLAUDE_CONFIG_DIR/agents|skills|commands
"""

import os
import re
import subprocess

from . import Layout, base_env, resolve_binary

NAME = "reference"
BINARY_ENV = "BENCH_REFERENCE_BIN"
DEFAULT_BINARY = "claude"


def binary():
    return resolve_binary(BINARY_ENV, DEFAULT_BINARY)


def describe():
    version = None
    try:
        out = subprocess.run([binary(), "--version"], capture_output=True,
                             text=True, timeout=30)
        match = re.search(r"\d+\.\d+\.\d+", out.stdout or "")
        version = match.group(0) if match else (out.stdout or "").strip() or None
    except (OSError, subprocess.SubprocessError):
        version = None
    return {"name": NAME, "binary": binary(), "version": version}


def layout(ctx):
    config_dir = os.path.join(ctx.home, ".claude")
    return Layout(
        home=ctx.home,
        config_dir=config_dir,
        user_settings=os.path.join(config_dir, "settings.json"),
        project_settings=os.path.join(ctx.workdir, ".claude", "settings.json"),
        instructions_file=os.path.join(ctx.workdir, "CLAUDE.md"),
        hooks_dir=os.path.join(config_dir, "hooks"),
        agents_dir=os.path.join(config_dir, "agents"),
        skills_dir=os.path.join(config_dir, "skills"),
        commands_dir=os.path.join(config_dir, "commands"),
        mcp_config=os.path.join(ctx.workdir, ".mcp.json"),
    )


def prepare(ctx, scenario):
    """Create the throwaway config dir and mark onboarding as done.

    Without the onboarding marker the reference may stop to ask a first-run
    question, which in headless mode shows up as an unexplained non-zero exit.
    """
    config_dir = os.path.join(ctx.home, ".claude")
    os.makedirs(config_dir, exist_ok=True)
    marker = os.path.join(ctx.home, ".claude.json")
    if not os.path.exists(marker):
        with open(marker, "w") as handle:
            handle.write(
                '{"hasCompletedOnboarding": true, "bypassPermissionsModeAccepted": false}'
            )


def environment(ctx, scenario):
    env = base_env(ctx)
    env.update(
        {
            "CLAUDE_CONFIG_DIR": os.path.join(ctx.home, ".claude"),
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "DISABLE_TELEMETRY": "1",
            "DISABLE_ERROR_REPORTING": "1",
            "DISABLE_BUG_COMMAND": "1",
            "DISABLE_AUTOUPDATER": "1",
            "DISABLE_COST_WARNINGS": "1",
            "CLAUDE_CODE_DISABLE_TERMINAL_TITLE": "1",
            "IS_SANDBOX": "1",
        }
    )
    env.update(scenario.env_overrides(NAME))
    return env


MODES = {
    "print-text": ["-p", "--output-format", "text"],
    "print-json": ["-p", "--output-format", "json"],
    "print-stream-json": ["-p", "--output-format", "stream-json", "--verbose"],
}


def command(ctx, scenario):
    argv = [binary()]
    argv += MODES[scenario.mode]
    argv += ["--model", scenario.model]
    if scenario.permission_mode:
        argv += ["--permission-mode", scenario.permission_mode]
    if scenario.max_turns is not None:
        argv += ["--max-turns", str(scenario.max_turns)]
    argv += scenario.extra_args(NAME)
    if scenario.prompt is not None:
        argv += ["--", scenario.prompt]
    return argv
