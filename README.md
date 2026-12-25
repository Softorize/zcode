# zcode

Enterprise-first coding agent CLI written in Zig.

`zcode` is a terminal-first coding agent for local development, CI, and repository automation. It is built around safe tool execution, strong session management, MCP interoperability, and a product surface that can be scripted as easily as it can be driven interactively.

- **Drop-in compatible with an existing `.claude` configuration.** zcode reads
  `~/.claude/settings.json`, `.claude/settings.json`,
  `.claude/settings.local.json`, `~/.claude/plugins`, `.claude/skills`,
  `.mcp.json`, `~/.claude.json` and `CLAUDE.md` in place -- nothing to import
  or convert. See
  [docs/guides/coming-from-claude-code.md](docs/guides/coming-from-claude-code.md).
- **Documentation:** [docs/README.md](docs/README.md) -
  [getting started](docs/getting-started.md),
  [CLI reference](docs/reference/cli.md),
  [slash commands](docs/reference/slash-commands.md),
  [configuration](docs/reference/configuration.md),
  [troubleshooting](docs/troubleshooting.md).

## Requirements

- **Zig 0.17.1** or newer. zcode uses `std.Io`, the redesigned I/O interface introduced in 0.16, and the 0.17 build system and `@splat`/`@backingInt` builtins, so neither 0.15 nor 0.16 will build the tree. See [`docs/MIGRATION_0.17.md`](docs/MIGRATION_0.17.md).

## Quick start

No release has been published yet, so install from source. You need Zig 0.17.1.

```bash
zig build -Doptimize=ReleaseSafe --prefix ~/.local   # 1. build and install
zcode keychain set anthropic <your-key>              # 2. provision a key
zcode run "summarize this repository"                # 3. one-shot prompt
zcode                                                # 4. interactive session
```

Keys live in the OS keychain, not in a config file. The resolution order is
environment variable (e.g. `ANTHROPIC_API_KEY`) > keychain entry > plaintext
config. Run `zcode keychain` for the provider list.

No key? Everything works against the deterministic mock provider:

```bash
zcode --provider mock --model mock-agent exec --json "check repo status"
```

Full walkthrough: [docs/getting-started.md](docs/getting-started.md).

## Current v1 foundation

- Hybrid interactive + CI command modes
- Provider adapters: OpenAI, OpenAI-compatible, DeepSeek, Anthropic, Gemini, Local (Ollama), Mock (for deterministic testing)
- Provider model discovery via provider APIs with fallback defaults
- Native HTTP transport for providers, MCP HTTP invoke, and control-plane audit sync
- Prompt orchestration pipeline with instruction discovery, context gathering, output styles, and task/subagent/verification playbooks
- Recursive instruction imports (`@path`) with cycle protection and depth controls
- Budget-aware context selection with git status + git diff + repo map + session memory
- Provider-aware token estimation for prompt budgeting
- Provider usage token parsing (OpenAI/DeepSeek/Anthropic/Gemini/Ollama payloads)
- Live token counters in fullscreen status line (last prompt/in/out + cumulative)
- Anthropic prompt cache directives (ephemeral cache blocks) when cache hints are present
- Markdown-aware terminal rendering (headings, emphasis, preserved paragraph spacing)
- Risk-tiered tool runtime (shell/file/git/MCP invoke) with approval + sandbox gates
- Session persistence with compaction snapshots
- Session export, checkpoint, checkpoint restore, share, import, undo alias, and fork commands for transcript/snapshot bundles
- Remote share daemon with web handoff URLs and URL-based session import
- MCP server registry commands
- MCP tool, resource, resource-template, prompt, completion, subscription, log-level, and notification flows (`zcode mcp tools|resources|templates|prompts|complete|subscribe|unsubscribe|log-level|notifications`)
- MCP stdio JSON-RPC, streamable HTTP, and custom WebSocket (`ws://` / `wss://`) transport support with persistent bidirectional sessions for long-lived stdio/WebSocket servers and dynamic MCP tool schemas in prompts
- MCP client capabilities for roots, server-initiated sampling, and elicitation, including nested `sampling/createMessage` and `elicitation/create` handling during tool/resource/prompt execution
- MCP auth lifecycle (`zcode mcp auth login|status|logout`) with refreshable auth persistence, HTTP header propagation, stdio env propagation, and automatic OAuth discovery/PKCE login for compatible HTTP-style MCP servers, including `ws://` / `wss://` transport probing via their HTTP equivalent
- Browser-assisted fallback MCP OAuth login via `zcode mcp auth login <server> oauth:<url>`
- Persistent custom agents from user and workspace scopes
- Builtin specialist agents for exploration, planning, verification, and review
- Session output styles from builtins or `~/.zcode` / workspace markdown files
- Session todo checklist tools for explicit multi-step tracking
- First-class review mode and `zcode review`
- Workspace/user hook lifecycle for pre/post tool execution
- Manifest-based plugin system from user/workspace scopes with lifecycle events
- Reusable prompt commands with CLI, REPL, and tool access
- Plugin and command marketplace catalogs with remote sources, SHA-256 verification, and install/update/uninstall flows into user scope
- Trusted-repo UX for gating workspace automation surfaces, plus interactive workspace-hook trust prompts
- JSON-lines stdio API surface for editor and automation integrations
- First-party VS Code extension with session picker, diff apply flow, and VSIX release packaging
- Session fork support for checkpoint-style branch workflows
- 174 interactive slash commands, grouped by topic -- `/help` in a session, or [docs/reference/slash-commands.md](docs/reference/slash-commands.md)
- Official GitHub Action wrapper plus PR review, issue triage, scheduled review, and `@zcode` mention workflow examples
- GitHub App onboarding/rendering helpers plus app-authenticated branch/PR automation scripts
- Policy and audit logging baseline
- Structured model output protocol (`assistant` + `tool_calls` + `control`)
- Runtime enforcement for verification-before-done and background-task polling
- Strict CI gate support (`--strict` returns non-zero on denied/blocked tool actions)
- Benchmark command (`zcode benchmark run`)
- Provider fallback routing (`default_provider` -> `fallback_provider`)
- Optional control-plane audit sync hooks
- Optional control-plane policy bundle sync with SHA-256 verification
- Configurable runtime + UI behavior (fullscreen, prompt label, spinner, transcript limits, streaming, retries/timeouts)
- Persistent fullscreen status line with agent state hints (running vs waiting for input), runtime profile, and build version

## Build

```bash
zig build
zig build test
```

## Install

Install a release-safe build into your user-local bin directory:

```bash
zig build -Doptimize=ReleaseSafe --prefix ~/.local
~/.local/bin/zcode version
```

If `~/.local/bin` is already on your `PATH`, the installed command is simply
`zcode version`.

**macOS:** when re-installing over an existing binary, `rm -f` the destination
first. Overwriting in place can invalidate the ad-hoc code signature and the
next run is SIGKILLed with no output at all (exit 137).

```bash
rm -f ~/.local/bin/zcode && cp zig-out/bin/zcode ~/.local/bin/zcode
```

### Binary install (not yet available)

`install.sh`, `zcode install [target]` and `zcode update` download from GitHub
release assets:

```bash
curl -fsSL https://raw.githubusercontent.com/Softorize/zcode/main/install.sh | sh
```

**No release has been published yet** -- the repository has no tags -- so that
command and the asset URLs in
[docs/RELEASES.md](docs/RELEASES.md), [docs/fleet/](docs/fleet/) and
[docs/security/VERIFY_RELEASE.md](docs/security/VERIFY_RELEASE.md) do not
resolve today. The packaging, checksum, Sigstore signature, provenance attestation and air-gap paths they
describe are implemented and will work from the first tag onwards. Until then,
build from source.

## Platform support

- CI builds and runs the full unit and integration suites on macOS and Linux
  (`ubuntu-latest`, `macos-latest`), plus the 211-check CLI smoke suite and a
  byte-for-byte reproducible `x86_64-linux` ReleaseSafe build. One test with a
  known Linux-only hang skips itself there by name.
- Windows is not supported: the codebase uses POSIX-only APIs (`tcgetattr`,
  signals, `poll`).
- The release workflow is set up to build macOS (`x86_64`, `aarch64`) and Linux
  (`x86_64`, `aarch64`) binaries, with Developer ID signing and notarization
  when Apple credentials are configured. No release has been published yet.

## Community

- Documentation index: [docs/README.md](docs/README.md)
- Contribution guide: [CONTRIBUTING.md](CONTRIBUTING.md)
- Governance: [GOVERNANCE.md](GOVERNANCE.md)
- Community support: [SUPPORT.md](SUPPORT.md)
- Security reporting: [SECURITY.md](SECURITY.md)
- Enterprise readiness: [docs/enterprise/READINESS.md](docs/enterprise/READINESS.md)
- Project conduct expectations: [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
- Release history: [CHANGELOG.md](CHANGELOG.md)
- Product quality roadmap: [docs/PARITY_ROADMAP_V2.md](docs/PARITY_ROADMAP_V2.md)
- License: [Apache-2.0](LICENSE)

`zcode` is now licensed under Apache-2.0.

> **Source provenance: not cleared.** The review described in
> [PROVENANCE.md](PROVENANCE.md) has not been completed. The presence of an
> Apache-2.0 license is not a substitute for clearing third-party source
> provenance.

zcode is an independent project. It is not affiliated with, endorsed by or
sponsored by Anthropic. Claude and Claude Code are trademarks of Anthropic, and
are named here only to describe compatibility.

## Run

The examples below use the installed `zcode` binary. From a source checkout
without installing, `zig build run -- <args>` passes arguments through.

```bash
# interactive, one-shot, machine-readable
zcode
zcode run "fix failing tests in src/core/context.zig"
zcode exec --json "summarize repository" | jq .

# headless / CI
zcode --print --output-format json "what changed on this branch?"
zcode --print --max-turns 8 --max-budget-usd 0.50 "fix the failing test"
zcode --strict exec --json "apply fix with hard policy gates"

# scope what the agent may do
zcode --sandbox no-network --approval-mode strict run "audit the repo"
zcode --tools "Read,Grep,Bash" --print "what changed?"           # narrow the tool set
zcode --allowedTools "Bash(git status:*)" --print "what changed?" # pre-approve, don't prompt
zcode --worktree=review --tmux run "review the branch"

# review, sessions, background sessions
zcode review working
zcode session list
zcode session checkpoint <session_id> "pre-release"
zcode ps
zcode attach <id>

# extensions
zcode skills list
zcode agents list
zcode hooks list
zcode plugins list
zcode mcp add figma https://mcp.figma.com/mcp
zcode mcp tools figma

# diagnostics
zcode doctor
zcode doctor enterprise --json
zcode config show
zcode prompt inspect --json
```

Every subcommand and flag: [docs/reference/cli.md](docs/reference/cli.md), or
`zcode --help`. Per-subcommand help is the subcommand with no arguments, e.g.
`zcode keychain`, `zcode config`, `zcode mcp`.

## Provider keys

Preferred: store keys in the OS keychain.

```bash
zcode keychain set anthropic <your-key>
zcode keychain list
zcode keychain delete anthropic
```

Providers: `openai`, `openai-compatible`, `anthropic`, `gemini`, `deepseek`,
`groq`, `openrouter`, `azure`.

Environment variables also work, and take precedence over the keychain:

```bash
export OPENAI_API_KEY=...
export OPENAI_COMPAT_API_KEY=...
export DEEPSEEK_API_KEY=...
export ANTHROPIC_API_KEY=...
export GEMINI_API_KEY=...
```

Optional custom endpoints:

```bash
export OPENAI_BASE_URL=https://api.openai.com
export OPENAI_COMPAT_BASE_URL=https://your-gateway.example.com
export DEEPSEEK_BASE_URL=https://api.deepseek.com
export ANTHROPIC_BASE_URL=https://api.anthropic.com
export GEMINI_BASE_URL=https://generativelanguage.googleapis.com/v1beta
export OLLAMA_BASE_URL=http://127.0.0.1:11434
```

Running your own OpenAI-compatible server (vLLM, llama.cpp, LM Studio) on your
network? `openai-compatible` needs no API key, takes the base URL with or
without a trailing `/v1`, and permits plain HTTP when the host resolves to
loopback or a private LAN address:

```bash
export OPENAI_COMPAT_BASE_URL=http://vllm.your-lan.local:8080/v1
zcode --provider openai-compatible --model your-model-id
```

A public address, or a name that resolves to one, is still refused. See
[docs/reference/providers.md](docs/reference/providers.md); `zcode doctor`
explains the verdict on your exact base URL.

`zcode --list-env` prints every environment variable zcode reads, with the
current value, secrets redacted.

For deterministic local testing without API keys:

```bash
zcode --provider mock --model mock-agent exec --json "check repo status"
```

## Versioning

- The base semantic version lives in `build.zig.zon`.
- `zcode version` prints the exact build version.
- Source builds format the version as `base+<git_short_hash>` and add `.dirty` when the workspace has uncommitted changes at build time.
- GitHub release binaries can report the plain base version without a git suffix when built outside a git checkout.
- The fullscreen REPL status line always shows this version so you can verify you are on the latest binary.

## Config files

Run `zcode config path` for the list this machine actually reads, in
precedence order, and `zcode config show` for the resolved result. Full
reference: [docs/reference/configuration.md](docs/reference/configuration.md).

zcode-native (`config.toml` layer):

- User config: `~/.zcode/config.toml`
- Workspace config: `.zcode/config.toml`
- Workspace agents: `.zcode/agents/*.json`
- Workspace hooks: `.zcode/hooks/*.sh`
- Workspace plugins: `.zcode/plugins/*/plugin.json`
- Workspace commands: `.zcode/commands/*.md`
- User output styles: `~/.zcode/output-styles/*.md`
- Workspace output styles: `.zcode/output-styles/*.md`
- Marketplace catalogs: `~/.zcode/marketplace.json`, `.zcode/marketplace.json`
- Marketplace source registry: `~/.zcode/marketplace/sources.json`
- Marketplace source cache: `~/.zcode/marketplace/cache/*.json`
- Policy: `~/.zcode/policy/policy.toml`
- Sessions: `~/.zcode/projects/<project>/<session_id>.jsonl`
- Checkpoints: `~/.zcode/checkpoints/<session_id>/*.json`
- Share bundles: `~/.zcode/shares/*.json`
- Remote daemon state: `~/.zcode/daemon/state.json`
- MCP auth store: `~/.zcode/mcp/auth.json`
- Trust store: `~/.zcode/trust/repos.json`
- Logs: `~/.zcode/logs/audit-*.jsonl`
- Managed (strict, highest precedence): `/Library/Application Support/zcode/managed.toml` and `managed.d/*.toml` on macOS, the platform equivalent elsewhere

`settings.json` layer (`permissions`, `hooks`, `env`, `availableModels`) -- read
from the Claude Code locations as well, so an existing setup works unchanged:

- User: `~/.zcode/settings.json` and `~/.claude/settings.json` (merged; `~/.zcode` wins a shared key)
- Project: `.claude/settings.json`
- Local: `.claude/settings.local.json`
- Flag: `--settings <file-or-json>`
- Policy: `~/.zcode/policy/settings.json` and the OS managed-settings file

Also read from the Claude Code locations: `~/.claude/skills`,
`.claude/skills`, `~/.claude/agents`, `~/.claude/commands`,
`~/.claude/plugins`, `~/.claude/output-styles`, `.mcp.json`, `~/.claude.json`.
See [docs/guides/coming-from-claude-code.md](docs/guides/coming-from-claude-code.md).

Instruction discovery follows a layered stack:
- Search `ZCODE.md`, `AGENTS.md`, `CLAUDE.md`, `GEMINI.md` from current directory up to repo root
- Optionally include home-level files for user-global defaults
- Resolve `@relative/or/absolute/path.md` imports recursively (configurable, depth-limited, cycle-safe)

## Examples

Workspace config (`.zcode/config.toml`):

```toml
default_provider = "openai"
default_model = "gpt-4.1"
available_models = "openai/gpt-4.1,openai/gpt-4.1-mini,deepseek/deepseek-chat,local/qwen2.5-coder:32768"
fallback_provider = "local"
fallback_model = "qwen2.5-coder"
provider_api_key = ""
provider_base_url = ""
local_base_url = "http://127.0.0.1:11434"
fallback_provider_api_key = ""
fallback_provider_base_url = ""
provider_timeout_ms = 60000
provider_retry_count = 2
profile = "default"
approval_mode = "default"
sandbox = "workspace-write"
interactive_streaming = true
intent_reprompt_enabled = true
ui_fullscreen = true
ui_alt_screen = true
ui_spinner = true
ui_thinking_summary = true
ui_prompt_label = ">"
ui_transcript_max_lines = 20000
ui_show_scroll_hint = true
ui_bottom_margin_rows = 2
ui_line_spacing = 1
ui_color_enabled = true
ui_highlight_links = true
ui_highlight_paths = true
ui_color_lists = true
ui_highlight_code_blocks = true
ui_status_show_workspace = true
ui_status_show_model = true
ui_status_show_safety = true
ui_status_show_tokens = true
ui_status_show_hint = true
session_encryption_enabled = true
model_context_window = 128000
reserved_output_tokens = 16384
reserved_reasoning_tokens = 2048
instruction_file_cap_bytes = 65536
instruction_total_cap_bytes = 262144
instruction_imports_enabled = true
instruction_import_max_depth = 6
prompt_cache_hints_enabled = true
feature_kill_switches = ""
append_system_prompt = ""
# 0 = no turn-count cap; the history window is driven by the token budget
max_history_turns = 0
max_tool_rounds = 12
tool_output_artifact_threshold_bytes = 65536
mcp_tool_bridge_enabled = true
browser_bridge_enabled = false
browser_bridge_port = 9333
control_plane_url = ""
control_plane_token = ""
control_plane_policy_sync = false
control_plane_policy_verify_hash = true
control_plane_managed_settings_sync = false
control_plane_managed_settings_verify_hash = true
cloud_telemetry_opt_in = false
egress_allowlist = ""
egress_allow_private_network_plaintext = false
api_oidc_issuer = ""
api_oidc_audience = ""
api_oidc_hs256_secret = ""
api_oidc_jwks_json = ""
api_oidc_jwks_file = ""
api_oidc_jwks_url = ""
api_oidc_jwks_cache_ttl_seconds = 3600
audit_retention_days = 90
preprocessor_enabled = false
preprocessor_provider = ""
preprocessor_model = ""
preprocessor_base_url = ""
preprocessor_max_output_tokens = 300
preprocessor_api_key = ""
```

### Session preprocessor selection

- Use `--preprocessor` to enable the preprocessor for a run when provider/model are already configured.
- Use `--preprocessor-model <provider/id>` to choose a preprocessor model directly for a one-shot or REPL startup.
- Use `--preprocessor-provider <name>` plus `--preprocessor-model <id>` for providers like `openrouter` where model IDs often contain `/`.
- In the REPL, use `/preprocessor`, `/preprocessor list [provider]`, `/preprocessor on`, `/preprocessor off`, or `/preprocessor <id|provider/id>`.

### Session encryption

- Session records, prompt history, title and first-prompt sidecars and checkpoints are encrypted at rest by default (AES-256-GCM). The key is created on first use and kept in the OS keychain as `zcode`/`__session_key__`; there is nothing to set up.
- `ZCODE_SESSION_KEY` supplies your own 32-byte key instead. An invalid value stops zcode.
- A missing or locked key while encrypted data exists is an error with instructions. zcode never replaces it with a new key on its own.
- `zcode session rotate-key --yes` makes a new key current and keeps the old ones, so existing sessions stay readable.
- Supported key formats:
  - raw hex (64 hex chars)
  - `hex:<64-hex-chars>`
  - base64 (44 chars for 32 bytes)
  - `base64:<value>`

If encryption is on and no usable key can be loaded or stored, zcode stops instead of writing plaintext session data.

### Update integrity checks

- `zcode update` requires a valid cosign/Sigstore signature by default, and refuses to replace the binary when `cosign` is missing or the release is unsigned (the message says which).
- Release binaries are also checked against the release checksum manifest; if checksum verification cannot be completed, update is blocked.
- The checksum alone is integrity, not authenticity: it is published from the same release as the binary, so only the signature attests where the binary came from.
- Override only for emergency/manual testing with `ZCODE_ALLOW_UNSIGNED_UPDATE=1`.
- A release fails unless its macOS binaries are Developer ID signed and notarized (the `APPLE_*` secrets). Pre-releases may ship unsigned, and their notes say so.

### Shell isolation

- The OS shell sandbox is **opt-in**: turn it on with `"sandbox": {"enabled": true}` in a `settings.json`, or by naming a profile yourself (`--sandbox <profile>`, or `sandbox = "..."` in `config.toml`). Inheriting the `workspace-write` default leaves it off, which is the documented Claude Code default. The permission rules and modes gate every Bash call either way.
- Once it is on, sandbox profiles require a real shell isolation backend for shell tool execution: `sandbox-exec` on macOS or `bwrap` on Linux.
- When the sandbox is on and no supported backend is available, shell execution in `read-only`, `workspace-write`, and `no-network` fails closed by default.
- `ZCODE_ALLOW_UNISOLATED_SHELL=1` enables the legacy unsafe fallback only for manual compatibility testing.
- The credential floor is independent of the sandbox: zcode's own provider keys, everything under `ZCODE_`, the dynamic-loader overrides and the well-known third-party tokens are withheld from every Bash child whether or not the wrapper is running.

### Trusted repos, plugins, and reusable commands

- Mark the current repo trusted with `zcode trust allow`.
- Inspect trust state with `zcode trust status`.
- Inspect workspace hook trust with `zcode trust hooks`.
- Trust or revoke a workspace hook fingerprint with `zcode trust hook-allow <path>` and `zcode trust hook-revoke <path>`.
- Inspect or modify marketplace source policy with `zcode trust marketplace`, `zcode trust marketplace-allow <prefix>`, `zcode trust marketplace-block <prefix>`, and `zcode trust marketplace-unblock <prefix>`.
- Workspace plugins are loaded from `.zcode/plugins/*/plugin.json`.
- Workspace reusable commands are loaded from `.zcode/commands/*.md`.
- See plugin manifest and event details in `docs/PLUGIN_API.md`.
- See the JSON-lines machine API in `docs/IDE_PROTOCOL.md`.
- See the VS Code extension in `extensions/vscode/README.md`.

Example plugin manifest:

```json
{
  "name": "review-plus",
  "version": "0.1.0",
  "description": "Extra review heuristics",
  "entrypoint": "plugin.sh",
  "compatibility": "zcode-plugin-api/v1",
  "isolation": "subprocess",
  "permissions": ["git", "read"],
  "events": ["pre-tool-use", "post-tool-use", "review-start"],
  "commands": [
    { "name": "review-plus.quick", "description": "Fast review template" }
  ]
}
```

Example reusable command:

```md
# Review Focus

Review these files with extra attention on `{{arg1}}`.

Context:
{{args}}
```

Run it with `zcode commands run review-focus src/main.zig regression-risk`.

### GitHub automation

- Composite action: `.github/actions/zcode/action.yml`
- PR review example: `.github/workflows/zcode-pr-review.yml`
- Issue triage example: `.github/workflows/zcode-issue-triage.yml`
- Scheduled review example: `.github/workflows/zcode-scheduled-review.yml`
- GitHub App bootstrap docs: `docs/GITHUB_APP.md`
- Release packaging docs: `docs/RELEASES.md`

These workflows expect the provider API key in repository secrets, for example `OPENAI_API_KEY`, and take the model from the `ZCODE_BOT_MODEL` repository variable. Each runs as two jobs: one runs the model without any token that can write, the other posts the result.

Policy (`~/.zcode/policy/policy.toml`):

```toml
default_approval_mode = "tiered-auto"
allow_network = true
block_destructive_shell = true
blocked_tool = "network"
blocked_shell_pattern = "curl | sh"
```

Policy parsing is strict: unknown keys, invalid booleans, empty blocks, and
control bytes fail closed with a targeted startup error.

### Structured tool-call protocol

By default zcode asks models to return strict JSON with this shape:

```json
{
  "assistant": "Short status message",
  "tool_calls": [
    { "name": "git_status", "args": {} },
    { "name": "shell", "args": { "command": "rg TODO src" } }
  ],
  "control": {
    "compact": false,
    "resume": false,
    "escalate": false
  }
}
```

Non-JSON model text is still supported and treated as plain assistant output.
