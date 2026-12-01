"""CLI adapters for the parity benchmark.

An adapter translates a *neutral* scenario into one concrete CLI invocation:
where that CLI keeps its config, how it spells its flags, and which env vars
point it at the local mock.  Scenario authors never name a CLI; they describe
the setup in neutral terms and the adapter maps it.

Each adapter module exposes:

    NAME            short id used on the command line and in results
    BINARY_ENV      env var that overrides the binary path
    def describe()  -> {"name", "binary", "version"}
    def layout(ctx) -> Layout   where this CLI's files go
    def command(ctx, scenario)  -> argv list
    def environment(ctx, scenario) -> dict   the complete env (env -i style)

``ctx`` is a ``bench.runner.RunContext``.
"""

import os
import shutil


class Layout(object):
    """Where one CLI keeps the files a scenario's setup may want to write.

    Every field is an absolute path under the scenario's throwaway home.  The
    runner turns these into the ``{...}`` placeholders a scenario.json may use,
    so one neutral scenario lands in each CLI's own locations.
    """

    def __init__(self, home, config_dir, user_settings, project_settings,
                 instructions_file, hooks_dir, agents_dir, skills_dir,
                 commands_dir, mcp_config):
        self.home = home
        self.config_dir = config_dir
        self.user_settings = user_settings
        self.project_settings = project_settings
        self.instructions_file = instructions_file
        self.hooks_dir = hooks_dir
        self.agents_dir = agents_dir
        self.skills_dir = skills_dir
        self.commands_dir = commands_dir
        self.mcp_config = mcp_config

    def placeholders(self):
        return {
            "HOME": self.home,
            "CONFIG_DIR": self.config_dir,
            "SETTINGS_FILE": self.user_settings,
            "PROJECT_SETTINGS_FILE": self.project_settings,
            "INSTRUCTIONS_FILE": self.instructions_file,
            "HOOKS_DIR": self.hooks_dir,
            "AGENTS_DIR": self.agents_dir,
            "SKILLS_DIR": self.skills_dir,
            "COMMANDS_DIR": self.commands_dir,
            "MCP_CONFIG": self.mcp_config,
        }


# A deliberately minimal PATH: enough for git, sh and the coreutils a hook
# script needs, and nothing that could carry the developer's own tooling or
# credentials into a run.
MINIMAL_PATH = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"


def base_env(ctx):
    """The env every adapter starts from -- nothing is inherited.

    The runner invokes each CLI with exactly the mapping an adapter returns,
    which is the ``env -i`` discipline the benchmark requires: no CLAUDE*,
    CLAUDECODE*, ANTHROPIC* or ZCODE* variable from the developer's shell can
    reach a run, so no scenario can accidentally talk to the real API or read
    the real ~/.claude.
    """
    return {
        "PATH": MINIMAL_PATH,
        "HOME": ctx.home,
        "TMPDIR": ctx.tmpdir,
        "TERM": "dumb",
        "LANG": "C",
        "LC_ALL": "C",
        "NO_COLOR": "1",
        "CI": "1",
        "COLUMNS": "100",
        "LINES": "40",
        # Belt and braces: even though nothing is inherited, state the
        # dummy credential and the loopback endpoint explicitly.
        "ANTHROPIC_API_KEY": "bench-dummy",
        "ANTHROPIC_AUTH_TOKEN": "bench-dummy",
        "ANTHROPIC_BASE_URL": ctx.base_url,
    }


def resolve_binary(env_var, default):
    """Resolve a CLI to an absolute path, using the *outer* PATH.

    Each run gets MINIMAL_PATH, which deliberately excludes the places a
    developer installs tools (~/.local/bin and friends).  So the binary is
    resolved here, once, against the shell that invoked the benchmark, and
    the adapter passes the absolute path as argv[0].
    """
    candidate = os.environ.get(env_var) or default
    if os.path.sep in candidate:
        return os.path.abspath(os.path.expanduser(candidate))
    found = shutil.which(candidate)
    return found or candidate


def load(name):
    if name == "zcode":
        from . import zcode
        return zcode
    if name == "reference":
        from . import reference
        return reference
    raise KeyError("unknown adapter %r (expected zcode or reference)" % name)


ALL = ("zcode", "reference")
