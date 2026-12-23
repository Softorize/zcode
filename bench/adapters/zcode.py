"""Adapter for zcode, the CLI under test.

ZCODE KNOBS THIS ADAPTER NEEDS
------------------------------
Routing the provider at the mock:
  ~/.zcode/config.toml  provider_base_url = "http://127.0.0.1:<port>"
                        default_provider  = "anthropic"
                        default_model     = "<model>"
      The TOML keys are the reliable route.  ANTHROPIC_BASE_URL is set as
      well, but `provider_base_url` is what src/core/config_parse.zig reads
      into Config.provider_base_url, which src/providers/anthropic.zig uses
      to build "<base_url>/v1/messages".  Note the key is
      `default_provider`, not `provider` -- the latter warns and is ignored.
  ANTHROPIC_API_KEY=bench-dummy
      src/provider_cmds.zig maps the anthropic provider to this var, so the
      keychain is never consulted and no real credential is reachable.

Isolation:
  HOME=<scenario tmp>/home
      src/core/paths.zig resolves ~/.zcode from HOME, so a throwaway HOME
      moves config, sessions, logs, the MCP registry and keybindings wholesale.
      XDG_CONFIG_HOME is deliberately left unset: paths.zig prefers an
      existing ~/.zcode, which the setup creates, so the layout is fixed.
  ZCODE_KEYCHAIN_BACKEND=file
      src/core/keychain.zig otherwise probes the macOS keychain, which would
      prompt and could touch the user's real secrets.
  ZCODE_SESSION_KEY=hex:<64 hex>
      Session encryption needs a key; supplying a fixed throwaway one keeps
      runs deterministic and stops zcode falling back to the keychain.
  ZCODE_SESSIONS_DIR=<scenario tmp>/sessions
      Keeps the live-process registry per scenario, so parallel runs do not
      see each other in `zcode ps`.
  ZCODE_TELEMETRY=off, ZCODE_OVERRIDE_DATE
      No telemetry, and a frozen date so prompt content is stable.
  ZCODE_NO_UPDATE_CHECK / ZCODE_UPDATE_MANIFEST_URL=<mock>
      The updater must not reach the network; pointing the manifest URL at
      the mock makes any attempt visible in the capture instead.

Flags:
  --print                     zcode's headless mode.  There is NO `-p` alias:
                              in zcode `-p` is `--provider`, a documented
                              divergence, so the adapter always spells it out.
  --output-format text|json|stream-json
  --model <id>, --settings <file>, --permission-mode <mode>, --max-turns <n>
  --add-dir <dir>, --append-system-prompt <text>
  The prompt is a positional argument after the flags.

Config layout zcode accepts for a scenario's setup:
  ~/.zcode/config.toml              zcode-native config
  ~/.claude/settings.json           user-scope settings.json (bridged by
                                    src/core/settings_sources.zig)
  <workdir>/.claude/settings.json   project-scope settings.json
  <workdir>/CLAUDE.md               project instructions
  <workdir>/.mcp.json               project MCP servers
"""

import json
import os

from . import Layout, base_env, resolve_binary

NAME = "zcode"
BINARY_ENV = "BENCH_ZCODE_BIN"
# The tree this benchmark sits in, wherever it is checked out.
DEFAULT_BINARY = os.path.join(
    os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))),
    "zig-out", "bin", "zcode")

# A fixed, throwaway session key.  It protects nothing: every scenario home is
# deleted after the run, and the mock holds no secrets.
SESSION_KEY = "hex:" + "ab" * 32


def binary():
    return resolve_binary(BINARY_ENV, DEFAULT_BINARY)


def describe():
    return {"name": NAME, "binary": binary(), "version": None}


def layout(ctx):
    return Layout(
        home=ctx.home,
        config_dir=os.path.join(ctx.home, ".zcode"),
        user_settings=os.path.join(ctx.home, ".claude", "settings.json"),
        project_settings=os.path.join(ctx.workdir, ".claude", "settings.json"),
        instructions_file=os.path.join(ctx.workdir, "CLAUDE.md"),
        hooks_dir=os.path.join(ctx.home, ".zcode", "hooks"),
        agents_dir=os.path.join(ctx.home, ".zcode", "agents"),
        skills_dir=os.path.join(ctx.home, ".zcode", "skills"),
        commands_dir=os.path.join(ctx.home, ".zcode", "commands"),
        mcp_config=os.path.join(ctx.workdir, ".mcp.json"),
    )


def prepare(ctx, scenario):
    """Write the zcode-native config that points the provider at the mock."""
    config_dir = os.path.join(ctx.home, ".zcode")
    os.makedirs(config_dir, exist_ok=True)
    lines = [
        "# written by bench/adapters/zcode.py -- throwaway",
        'default_provider = "anthropic"',
        'default_model = "%s"' % scenario.model,
        'provider_base_url = "%s"' % ctx.base_url,
        "telemetry = false",
    ]
    extra = (scenario.raw.get("setup") or {}).get("zcode_config") or {}
    for key, value in sorted(extra.items()):
        lines.append("%s = %s" % (key, json.dumps(value)))
    with open(os.path.join(config_dir, "config.toml"), "w") as handle:
        handle.write("\n".join(lines) + "\n")


def environment(ctx, scenario):
    env = base_env(ctx)
    env.update(
        {
            "ZCODE_KEYCHAIN_BACKEND": "file",
            "ZCODE_SESSION_KEY": SESSION_KEY,
            "ZCODE_SESSIONS_DIR": os.path.join(ctx.tmpdir, "sessions"),
            "ZCODE_TELEMETRY": "off",
            "ZCODE_NO_UPDATE_CHECK": "1",
            "ZCODE_UPDATE_MANIFEST_URL": ctx.base_url + "/bench-no-updates",
            "ZCODE_OVERRIDE_DATE": "2026-01-01",
            "ZCODE_REDUCE_MOTION": "1",
        }
    )
    env.update(scenario.env_overrides(NAME))
    return env


# Scenario mode -> the flags that spell it in zcode.
MODES = {
    "print-text": ["--print", "--output-format", "text"],
    "print-json": ["--print", "--output-format", "json"],
    "print-stream-json": ["--print", "--output-format", "stream-json", "--verbose"],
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
