#!/usr/bin/env python3
"""Interactive adapters: how to start each CLI's TUI, and how to answer it.

The scripted tier's adapters (``bench/adapters/``) know where each CLI keeps
its config and which env vars point it at the mock.  All of that is reused
verbatim here -- a throwaway HOME, a dummy credential, a loopback base URL,
and an env built from scratch rather than inherited.  This module adds only
what an *interactive* run needs:

  * a terminal-shaped environment (a real TERM, no ``CI``, no ``NO_COLOR``,
    ``COLUMNS``/``LINES`` matching the pty) instead of the scripted tier's
    deliberately dumb one;
  * the first-run gates each CLI puts in front of its prompt, pre-answered
    through its own documented mechanism, so a scenario starts at an input
    prompt rather than at a dialog;
  * the keystrokes that answer a permission prompt, which differ per CLI the
    same way flag spelling does.

NOTHING HERE IS AN ASSERTION.  A scenario never names a CLI, never names a
key sequence and never names a dialog's wording; it says "allow this call" and
the adapter spells it.  The oracle for whether the call ran is the file on
disk, the request the mock received or the process's exit code -- never the
dialog's text.

An answer sequence is a list of entries, each either a key name from
``ptysession.KEYS`` or ``"type:<text>"`` for literal characters, which is what
a numbered option list needs: the reference answers its rewind menu with the
digit of the action, and zcode answers a yes/no question with a letter.  The
*choice* each sequence makes is the documented one (restore the code, allow
the call); only its spelling lives here.

First-run gates
---------------
zcode gates an interactive session on its workspace-trust store, so the
harness runs the documented ``zcode trust allow <dir>`` once before the
session starts.  Without it every scenario would open on the trust dialog.

The reference asks three first-run questions: a theme, a custom-API-key
confirmation, and (per directory) a trust dialog.  The theme and the trust
dialog are pre-answered in its config; the key dialog is avoided by giving
the run only ``ANTHROPIC_AUTH_TOKEN`` and no ``ANTHROPIC_API_KEY``, which is
the documented auth precedence rather than a trick.  Both CLIs therefore open
on their prompt, which is what every scenario's readiness barrier requires.

Auto-memory
-----------
`SHARED_USER_SETTINGS` turns `autoMemoryEnabled` off for both CLIs by default.
Memory extraction is a model request of its own, carrying a full tool set, so
with it on a scenario cannot tell "the turn asked the model once" from "the
turn asked the model once and then wrote a memory", and a two-turn script has
its second turn eaten by the memory call.  A scenario that *is* about the
default says so with `"user_settings": {}` and asserts the request count
itself; every other scenario gets the deterministic world.
"""

import json
import os
import subprocess
import sys

BENCH_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Appended, never prepended: this tier has its own `runner.py` and the parent
# directory has one too, so putting `bench/` first would shadow the module the
# entry point is running out of.
if BENCH_DIR not in sys.path:
    sys.path.append(BENCH_DIR)

import adapters as scripted  # noqa: E402

ALL = ("zcode", "reference")

# Default user-scope settings every scenario gets unless it declares its own.
SHARED_USER_SETTINGS = {"autoMemoryEnabled": False}

# The token the readiness barrier types and deletes.  It is the harness's own
# planted marker, which is why a readiness check needs no knowledge of either
# CLI's prompt glyph or placeholder text.
READY_TOKEN = "rdy7f3a"


class Spec(object):
    """Everything the runner needs to drive one CLI interactively."""

    def __init__(self, name, binary, argv, env, layout, headless_argv,
                 permission_allow, permission_deny, rewind_restore_code,
                 directory_trust_allow, permission_allow_always,
                 rewind_restore_conversation, version=None):
        self.name = name
        self.binary = binary
        self.argv = argv
        self.env = env
        self.layout = layout
        self.headless_argv = headless_argv
        self.permission_allow = permission_allow
        self.permission_deny = permission_deny
        self.rewind_restore_code = rewind_restore_code
        self.directory_trust_allow = directory_trust_allow
        self.permission_allow_always = permission_allow_always
        self.rewind_restore_conversation = rewind_restore_conversation
        self.version = version


def terminal_env(ctx, cols, rows, term="xterm-256color"):
    """The scripted tier's isolated env, reshaped into a terminal.

    The scripted env advertises ``TERM=dumb``, ``NO_COLOR=1`` and ``CI=1``
    precisely so a headless run cannot emit escapes.  An interactive scenario
    needs the opposite, so those three are replaced here -- and a scenario
    that is *about* the dumb terminal sets them back through ``cli.env``.
    """
    env = scripted.base_env(ctx)
    env.pop("NO_COLOR", None)
    env.pop("CI", None)
    env.update({
        "TERM": term,
        "COLUMNS": str(cols),
        "LINES": str(rows),
        "LANG": "en_US.UTF-8",
        "COLORTERM": "truecolor",
    })
    env.pop("LC_ALL", None)
    return env


def describe(name):
    module = scripted.load(name)
    return module.describe()


# ---------------------------------------------------------------- zcode

def _zcode_spec(ctx, scenario, cols, rows, term):
    module = scripted.load("zcode")
    layout = module.layout(ctx)
    env = terminal_env(ctx, cols, rows, term)
    env.update({
        "ZCODE_KEYCHAIN_BACKEND": "file",
        "ZCODE_SESSION_KEY": module.SESSION_KEY,
        "ZCODE_SESSIONS_DIR": os.path.join(ctx.tmpdir, "sessions"),
        "ZCODE_TELEMETRY": "off",
        "ZCODE_NO_UPDATE_CHECK": "1",
        "ZCODE_UPDATE_MANIFEST_URL": ctx.base_url + "/bench-no-updates",
        "ZCODE_OVERRIDE_DATE": "2026-01-01",
    })
    env.update(scenario.env_for("zcode"))

    config_dir = os.path.join(ctx.home, ".zcode")
    os.makedirs(config_dir, exist_ok=True)
    lines = [
        "# written by bench/tui/clis.py -- throwaway",
        'default_provider = "anthropic"',
        'default_model = "%s"' % scenario.model,
        'provider_base_url = "%s"' % ctx.base_url,
    ]
    for key, value in sorted((scenario.setup.get("zcode_config") or {}).items()):
        lines.append("%s = %s" % (key, json.dumps(value)))
    with open(os.path.join(config_dir, "config.toml"), "w") as handle:
        handle.write("\n".join(lines) + "\n")

    binary = module.binary()
    argv = [binary, "--model", scenario.model]
    if scenario.permission_mode:
        argv += ["--permission-mode", scenario.permission_mode]
    argv += scenario.args_for("zcode")
    headless = [binary, "--print", "--output-format", "text", "--model", scenario.model]
    return Spec(
        name="zcode", binary=binary, argv=argv, env=env, layout=layout,
        headless_argv=headless,
        # zcode's permission overlay is a left/right choice list whose
        # affirmative entry is not first, so "allow" names the entry rather
        # than a position: Right then Enter.  Esc declines.
        permission_allow=["right", "enter"],
        permission_deny=["escape"],
        # zcode's rewind menu opens with the most recent prompt already
        # selected, and then asks about the working tree as a single-key
        # yes/no question.  No trailing Enter: a rewind restores the selected
        # prompt into the input box, and an extra Enter would resubmit it.
        rewind_restore_code=["enter", "type:y"],
        # zcode adds a directory without asking, so there is nothing to answer.
        directory_trust_allow=[],
        # zcode's approval overlay opens with "No" selected (its safety
        # default) and its arrows cycle a 3-row list, so a positional answer
        # would depend on that starting row.  It also binds a direct key per
        # outcome -- y / a / n -- and "a" names the always-approve entry
        # outright, which is the same kind of adapter knowledge as the
        # "right, enter" above.
        permission_allow_always=["type:a"],
        # zcode's rewind menu asks about the working tree as a single-key
        # yes/no question; declining it rewinds the conversation and leaves
        # the code where it is, which is the documented "Restore
        # conversation" choice.
        rewind_restore_conversation=["enter", "type:n"],
    )


def _zcode_pregate(ctx, scenario, spec):
    """Grant workspace trust the documented way, before the TUI starts."""
    subprocess.run(
        [spec.binary, "trust", "allow", ctx.workdir],
        env=spec.env, cwd=ctx.workdir, capture_output=True, timeout=120,
    )


# ------------------------------------------------------------ reference

def _reference_spec(ctx, scenario, cols, rows, term):
    module = scripted.load("reference")
    layout = module.layout(ctx)
    env = terminal_env(ctx, cols, rows, term)
    env.update({
        "CLAUDE_CONFIG_DIR": os.path.join(ctx.home, ".claude"),
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "DISABLE_TELEMETRY": "1",
        "DISABLE_ERROR_REPORTING": "1",
        "DISABLE_BUG_COMMAND": "1",
        "DISABLE_AUTOUPDATER": "1",
        "DISABLE_COST_WARNINGS": "1",
        "CLAUDE_CODE_DISABLE_TERMINAL_TITLE": "1",
        "IS_SANDBOX": "1",
    })
    # An interactive run with ANTHROPIC_API_KEY set stops on a "use this key?"
    # dialog.  The auth token alone is accepted without a question, and is the
    # documented higher-precedence credential, so the key is simply not set.
    env.pop("ANTHROPIC_API_KEY", None)
    env.update(scenario.env_for("reference"))

    binary = module.binary()
    argv = [binary, "--model", scenario.model]
    if scenario.permission_mode:
        argv += ["--permission-mode", scenario.permission_mode]
    argv += scenario.args_for("reference")
    headless = [binary, "-p", "--output-format", "text", "--model", scenario.model]
    return Spec(
        name="reference", binary=binary, argv=argv, env=env, layout=layout,
        headless_argv=headless,
        permission_allow=["enter"],
        permission_deny=["escape"],
        # The reference's rewind menu opens on a "(current)" row below the
        # prompt list, so the prompt is reached with Up; its action list is
        # numbered and the code-only restore is the third entry.
        rewind_restore_code=["up", "enter", "type:3"],
        # The reference asks twice: first whether the new directory is
        # trusted, with the declining option selected first, and then how long
        # to add it for, where the session-scoped answer is already selected.
        directory_trust_allow=["down", "enter", "enter"],
        # The reference's permission prompt lists "Yes" first and the
        # "Yes, and don't ask again for: <rule>" row second.
        permission_allow_always=["down", "enter"],
        # Its rewind action list is numbered and "Restore conversation" is
        # the second entry, below "Restore code and conversation".
        rewind_restore_conversation=["up", "enter", "type:2"],
    )


def _reference_pregate(ctx, scenario, spec):
    """Pre-answer the theme and per-directory trust questions in its config."""
    config_dir = os.path.join(ctx.home, ".claude")
    os.makedirs(config_dir, exist_ok=True)
    state = {
        "hasCompletedOnboarding": True,
        "bypassPermissionsModeAccepted": False,
        "theme": "dark",
        "numStartups": 5,
        "projects": {
            ctx.workdir: {
                "hasTrustDialogAccepted": True,
                "hasCompletedProjectOnboarding": True,
                "allowedTools": [],
                "history": [],
            }
        },
    }
    for path in (os.path.join(ctx.home, ".claude.json"),
                 os.path.join(config_dir, ".claude.json")):
        with open(path, "w") as handle:
            json.dump(state, handle)


# ------------------------------------------------------------------ api

_BUILDERS = {"zcode": (_zcode_spec, _zcode_pregate),
             "reference": (_reference_spec, _reference_pregate)}


def build(name, ctx, scenario, cols, rows, term):
    builder, _ = _BUILDERS[name]
    return builder(ctx, scenario, cols, rows, term)


def pregate(name, ctx, scenario, spec):
    _, gate = _BUILDERS[name]
    gate(ctx, scenario, spec)
