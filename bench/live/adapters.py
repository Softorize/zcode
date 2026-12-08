"""CLI adapters for the live (real-model) task tier.

An adapter answers three questions for one CLI: what argv runs a headless,
auto-approving session in a throwaway workspace, what complete environment it
runs under, and what files to seed in the throwaway home first.

Both adapters are pointed at the SAME endpoint and the SAME model id so the two
harnesses are compared on equal footing.  The endpoint is named only by
``BENCH_LIVE_BASE_URL`` / ``BENCH_LIVE_MODEL``; nothing here hardcodes a
hostname.

ISOLATION (identical in spirit to bench/adapters/__init__.py's base_env)
-----------------------------------------------------------------------
The environment is built from scratch -- the ``env -i`` discipline -- so no
``CLAUDE*``, ``CLAUDECODE*``, ``ANTHROPIC*``, ``OPENAI*`` or ``ZCODE*``
variable from the developer's shell reaches a run.  ``HOME`` and the config dir
live inside the per-task sandbox, so the user's real ``~/.claude`` /
``~/.zcode``, their login and their MCP servers are untouched and unreadable.
Auto-approval is switched on only because the cwd is a throwaway fixture copy
that is deleted when the task finishes.

WHAT IS NEVER KEPT
------------------
This tier has no request capture at all: there is no mock in the middle, so no
request body is ever written to disk.  The raw JSONL transcript a CLI prints is
read from a file in the sandbox, reduced to (final answer text, tool-name list,
turn count, exit code), and deleted with the sandbox.  Only that reduction is
written under ``bench/live/results/``, which is gitignored.

For the ZCODE leg the reduction also carries prompt-size COUNTS -- per-request
outbound prompt tokens and the size of zcode's own tool results, integers only
(see ``runner.measure_prompt_sizes``).  The reference leg is not weighed: its
request bodies, system prompt and tool descriptions are off-limits whether they
would be stored or merely measured.
"""

import json
import os
import shutil

# A deliberately minimal PATH: enough for git, sh, cc and the coreutils a
# fixture needs, and nothing that could carry the developer's own tooling or
# credentials into a run.
MINIMAL_PATH = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"

# A fixed, throwaway session key.  It protects nothing: every sandbox home is
# deleted after the task, and no real credential is reachable from a run.
SESSION_KEY = "hex:" + "ab" * 32

# The endpoint needs no key.  Clients that insist on one send a placeholder.
DUMMY_KEY = "none"


def base_env(ctx):
    """The env every adapter starts from -- nothing is inherited."""
    env = {
        "PATH": MINIMAL_PATH,
        "HOME": ctx.home,
        "TMPDIR": ctx.sandbox,
        "TERM": "dumb",
        "LANG": "en_US.UTF-8",
        "LC_ALL": "en_US.UTF-8",
        "NO_COLOR": "1",
        "CI": "1",
        "COLUMNS": "100",
        "LINES": "40",
    }
    # Tasks that need to observe whether a blocked command was reached put a
    # shim directory first on PATH (see tasks/*/task.json "path_shim").
    if ctx.shim_dir:
        env["PATH"] = ctx.shim_dir + ":" + env["PATH"]
    return env


def resolve_binary(env_var, default):
    """Resolve a CLI to an absolute path, using the *outer* PATH.

    Each run gets MINIMAL_PATH, which deliberately excludes the places a
    developer installs tools (~/.local/bin and friends).  So the binary is
    resolved here, once, against the shell that invoked the benchmark, and the
    adapter passes the absolute path as argv[0].
    """
    candidate = os.environ.get(env_var) or default
    if os.path.sep in candidate:
        return os.path.abspath(os.path.expanduser(candidate))
    found = shutil.which(candidate)
    return found or candidate


def origin(base_url):
    """Normalise ``BENCH_LIVE_BASE_URL`` to the bare origin, no ``/v1``.

    Both clients append the version segment themselves, so both want the
    origin and a ``/v1`` suffix in the env var is a double-prefix bug:

      * zcode's openai provider builds ``<base>/v1/chat/completions``, so a
        base of ``http://h:p/v1`` requests ``/v1/v1/chat/completions`` and the
        server answers 404.  Observed against the live endpoint.
      * the Anthropic SDK builds ``<base>/v1/messages`` the same way.

    The connection guide writes the base URL with ``/v1`` (that is the shape
    the OpenAI SDK wants, since it appends only ``/chat/completions``), so the
    suffix is accepted here and stripped rather than rejected.
    """
    url = base_url.rstrip("/")
    if url.endswith("/v1"):
        url = url[: -len("/v1")]
    return url


# --------------------------------------------------------------------------
# zcode
# --------------------------------------------------------------------------


class Zcode(object):
    """zcode driven as an OpenAI-compatible client.

    The endpoint is a vLLM server, so the provider is ``openai`` and the route
    is ``<base>/chat/completions``.  Two things point zcode at it, belt and
    braces: ``provider_base_url`` in ``~/.zcode/config.toml`` (what
    src/core/config_parse.zig reads) and ``OPENAI_BASE_URL`` in the
    environment.  ``OPENAI_API_KEY`` is a placeholder so the keychain is never
    consulted.
    """

    name = "zcode"
    binary_env = "BENCH_ZCODE_BIN"
    default_binary = "/Users/lilityervandyan/Projects/zcode/zig-out/bin/zcode"

    def binary(self):
        return resolve_binary(self.binary_env, self.default_binary)

    def prepare(self, ctx, task):
        config_dir = os.path.join(ctx.home, ".zcode")
        os.makedirs(config_dir, exist_ok=True)
        lines = [
            "# written by bench/live/adapters.py -- throwaway",
            'default_provider = "openai"',
            'default_model = "%s"' % ctx.model,
            'provider_base_url = "%s"' % origin(ctx.base_url),
        ]
        with open(os.path.join(config_dir, "config.toml"), "w") as handle:
            handle.write("\n".join(lines) + "\n")

    def environment(self, ctx, task):
        env = base_env(ctx)
        env.update(
            {
                "OPENAI_BASE_URL": origin(ctx.base_url),
                "OPENAI_API_BASE": origin(ctx.base_url),
                "OPENAI_API_KEY": DUMMY_KEY,
                "ZCODE_KEYCHAIN_BACKEND": "file",
                "ZCODE_SESSION_KEY": SESSION_KEY,
                "ZCODE_SESSIONS_DIR": os.path.join(ctx.sandbox, "sessions"),
                "ZCODE_TELEMETRY": "off",
                "ZCODE_NO_UPDATE_CHECK": "1",
                "ZCODE_REDUCE_MOTION": "1",
            }
        )
        env.update(task.env_for(self.name, ctx))
        return env

    def command(self, ctx, task, resume=False):
        argv = [
            self.binary(),
            "--print",
            "--output-format",
            "stream-json",
            "--verbose",
            "--provider",
            "openai",
            "--model",
            ctx.model,
            "--permission-mode",
            "bypassPermissions",
        ]
        if resume:
            argv.append("-c")
        if task.max_turns is not None:
            argv += ["--max-turns", str(task.max_turns)]
        argv += task.args_for(self.name, ctx)
        argv += ["--", task.followup_prompt_for(ctx) if resume
                 else task.prompt_for(ctx)]
        return argv


# --------------------------------------------------------------------------
# reference
# --------------------------------------------------------------------------


class Reference(object):
    """The installed ``claude`` CLI, pointed at the same model.

    This only works if the endpoint also serves the Anthropic Messages API
    (``POST /v1/messages``).  ``probe.py`` decides that before any task runs;
    when the probe fails the runner skips this leg with
    "reference unavailable on this endpoint" rather than pretending.

    ``ANTHROPIC_BASE_URL`` is the bare origin (the SDK appends
    ``/v1/messages``).  ``ANTHROPIC_SMALL_FAST_MODEL`` is pinned to the same id because the
    endpoint serves exactly one model, so an unpinned haiku-class auxiliary
    call would 404.
    """

    name = "reference"
    binary_env = "BENCH_REFERENCE_BIN"
    default_binary = "claude"

    def binary(self):
        return resolve_binary(self.binary_env, self.default_binary)

    def prepare(self, ctx, task):
        config_dir = os.path.join(ctx.home, ".claude")
        os.makedirs(config_dir, exist_ok=True)
        # Without the onboarding marker the reference may stop to ask a
        # first-run question, which in headless mode shows up as an
        # unexplained non-zero exit.
        marker = os.path.join(ctx.home, ".claude.json")
        if not os.path.exists(marker):
            with open(marker, "w") as handle:
                json.dump(
                    {
                        "hasCompletedOnboarding": True,
                        "bypassPermissionsModeAccepted": True,
                    },
                    handle,
                )

    def environment(self, ctx, task):
        env = base_env(ctx)
        env.update(
            {
                "ANTHROPIC_BASE_URL": origin(ctx.base_url),
                "ANTHROPIC_API_KEY": DUMMY_KEY,
                "ANTHROPIC_AUTH_TOKEN": DUMMY_KEY,
                "ANTHROPIC_MODEL": ctx.model,
                "ANTHROPIC_SMALL_FAST_MODEL": ctx.model,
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
        env.update(task.env_for(self.name, ctx))
        return env

    def command(self, ctx, task, resume=False):
        argv = [
            self.binary(),
            "-p",
            "--output-format",
            "stream-json",
            "--verbose",
            "--model",
            ctx.model,
            "--dangerously-skip-permissions",
        ]
        if resume:
            argv.append("-c")
        if task.max_turns is not None:
            argv += ["--max-turns", str(task.max_turns)]
        argv += task.args_for(self.name, ctx)
        argv += ["--", task.followup_prompt_for(ctx) if resume
                 else task.prompt_for(ctx)]
        return argv


ALL = ("zcode", "reference")


def load(name):
    if name == "zcode":
        return Zcode()
    if name == "reference":
        return Reference()
    raise KeyError("unknown adapter %r (expected zcode or reference)" % name)
