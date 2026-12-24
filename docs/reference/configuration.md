# Configuration

zcode has two parallel configuration layers and they coexist:

- **`config.toml`** - zcode's own settings. The source of truth for every
  zcode-native key. The complete accepted key list is
  [Accepted configuration keys](configuration-keys.md).
- **`settings.json`** - the `permissions` / `hooks` / `env` /
  `availableModels` layer. zcode reads it from five sources, including
  `.claude/settings.json`, so an existing Claude Code setup is honoured
  without conversion. See
  [Coming from Claude Code](../guides/coming-from-claude-code.md).

Run `zcode config path` to print every file this machine actually reads, in
precedence order, and `zcode config show` for the resolved result with secrets
redacted. Those two commands are authoritative; the tables below explain them.

## `config.toml` precedence

Lowest to highest. Each file is optional and a missing file is skipped
silently.

| Layer | Path |
| --- | --- |
| defaults | compiled in |
| user | `~/.zcode/config.toml`, or `$XDG_CONFIG_HOME/zcode/config.toml` when `~/.zcode` does not already exist |
| workspace | `.zcode/config.toml` |
| local | `.zcode/settings.local.toml` |
| CLI flags and environment | e.g. `--model`, `ANTHROPIC_API_KEY` |
| managed | `/Library/Application Support/zcode/managed.toml` (macOS) or the platform equivalent, then `managed.d/*.toml` sorted, later files winning |

The managed layer is strict and highest precedence: a key set there cannot be
overridden by a user, a workspace, a flag, or an environment variable, at
startup or later in the session. A flag that would widen a locked
`approval_mode` or `sandbox` (`-y`, `--approve-high`, `--allowedTools`,
`--add-dir`, a wider `--permission-mode` or `--sandbox`, a `--settings` value
with a widening key) exits with code 2 and names the key; `/config set`,
`/permissions`, `/yolo`, the `Config` tool and the SDK refuse the same change in
a session. A narrower value, such as `--permission-mode plan` under `strict`, is
allowed. That is
the mechanism behind "managed-lock the critical fleet controls" in
[enterprise readiness](../enterprise/READINESS.md).

`zcode --list-env` prints every environment variable zcode reads together with
its current value, secrets redacted.

## `settings.json` precedence

`settings.json` is loaded from five sources, later winning on a shared scalar
key:

| Source | Path |
| --- | --- |
| user | `~/.zcode/settings.json` **and** `~/.claude/settings.json` (merged, zcode's own file winning a shared key) |
| project | `./.claude/settings.json` |
| local | `./.claude/settings.local.json` |
| flag | the explicit `--settings <file-or-json>` path or inline JSON |
| policy | `~/.zcode/policy/settings.json` **and** the OS managed-settings file (the managed file wins a shared key) |

`--setting-sources user,project,local` restricts which layers load at all.

Permission *rules* are collected differently from scalar settings: every source
contributes rules, and a `deny` beats an `allow` at match time rather than by
list order. See [Permissions and sandboxing](../guides/permissions-and-sandbox.md).

Oversize (over 256 KiB) or unparseable `settings.json` files are ignored rather
than fatal, so one bad file cannot stop a session from starting. `zcode config
show` is how you confirm what actually took effect.

## Setting a key

Edit the TOML file for the layer you want, or set a key from inside a session
with `/config set <key> <value>`. There is no `zcode config set` subcommand;
`zcode config` is read-only (`show`, `path`, `schema`).

```bash
zcode config show                        # resolved config, secrets redacted
zcode config path                        # which files are read, in order
zcode config schema > zcode-config.schema.json   # for editor completion
```

Unknown keys are **not** an error: zcode prints
`config warning: unknown key '<name>' (ignored)` and continues. If a setting
appears to have no effect, check that warning first and then
`zcode config show`.

## Keys you are most likely to set

Defaults below are the compiled-in defaults (`Config.defaults()` in
`src/core/config.zig`). `zcode config show` prints the *resolved* values for
the machine you run it on, which is the right thing to check when a setting is
not taking effect.

| Key | Default | What it does |
| --- | --- | --- |
| `default_provider` | `anthropic` | Provider used when `--provider` is absent. |
| `default_model` | `claude-opus-4-6` | Model used when `--model` is absent. |
| `small_fast_model` | `claude-haiku-4-5` | Cheap secondary passes (e.g. WebFetch summarization). |
| `available_models` | empty | Comma-separated allow-list offered by `/models`. It also constrains every model *selection*: `--model`, `default_model`, settings.json's `model`, an agent definition's `model:` and the model Claude passes with an `Agent` call all fall back to the first listed entry when they name something outside the list. `/model <id>` outside the list is refused outright instead, so the typist is told. `availableModels` in settings.json is the same list — but because the first entry also *becomes* `default_model` and `small_fast_model`, and the list outranks `--model`, a repo-supplied file sets it only in a tree `zcode trust allow` covers (both the `.zcode/config.toml` key and the `settings.json` one). |
| `enforce_available_models` | `false` | Closes the paths `available_models` leaves open on its own: a model that reaches the pre-call gate outside the list is narrowed to a listed one instead of ending the call, and a `model_overrides` entry whose mapped id is not in the list is dropped at config load (the map is the one route applied *after* the gate). With it on, nothing outside the list is put on a request. Same trust rule as the list it belongs to. `enforceAvailableModels` in settings.json. |
| `fallback_provider`, `fallback_model` | empty | Where to route when the primary provider is overloaded. |
| `local_base_url` | `http://127.0.0.1:11434` | Ollama-compatible endpoint for the `local` provider. |
| `provider_timeout_ms` | `60000` | How long a provider connection may make **no progress** before the request is abandoned — an idle / time-to-first-byte budget, not a cap on how long a reply may take. A generation that keeps producing output runs as long as it needs to, under a separate absolute ceiling (10x this value, at least 30 minutes, at most 6 hours). Raise it for a slow local model that takes a long time to emit its first token. |
| `provider_retry_count` | `2` | Retries per request. |
| `approval_mode` | `default` | `default`, `tiered-auto`, `manual` or `strict` (plus the reference spellings `acceptEdits`, `plan`, `bypassPermissions`, `dontAsk`, `auto`). See the permissions guide. |
| `sandbox` | `workspace-write` | `read-only`, `workspace-write`, `no-network`, `danger-full-access`. |
| `model_context_window` | `200000` | Budget used for context selection. Written in a config file it is **kept as set**, in both directions, because an operator naming the window is usually naming a ceiling discovery cannot see. The `200000` default is not such a statement: it loses to a real window the provider reports for that exact model id (vLLM's `max_model_len`, llama.cpp's `context_length`), which is the window the model is actually served with. A provider adapter's own fallback window never overrides either, and nor does a reported window far larger than any server serves. `CLAUDE_CODE_MAX_CONTEXT_TOKENS` outranks all of them. See the providers guide. |
| `reserved_output_tokens` | `16384` | Headroom reserved for the reply. |
| `reserved_reasoning_tokens` | `2048` | Headroom reserved for reasoning. |
| `max_history_turns` | `0` (no cap) | Most conversation turns kept in the prompt. At `0` the token budget alone decides. |
| `max_tool_rounds` | `30` | Tool-call rounds allowed in one turn. |
| `ui_*` | see `zcode config show` | Fullscreen, spinner, theme, transcript limits, status-line contents. |

## Keys an enterprise deployment has to set

These are the keys [enterprise readiness](../enterprise/READINESS.md) requires,
with what each one does. Ship them in the managed layer and managed-lock them,
or a user can override them.

| Key | Default | What it does |
| --- | --- | --- |
| `approval_mode` | `default` | Lock to `strict` for high-risk fleets: anything above the read-only tier needs approval, which an interactive session asks for and a headless run refuses. A refused call does not fail the run; add `--strict` for a non-zero exit. Under the lock, `-y`, `--approve-high`, wider modes and non-managed `allow` rules are refused. |
| `workspace_trust` | unset (`store` on a managed machine) | Managed only. `store` keeps a headless run from executing an untrusted repository's project hooks and `.mcp.json` servers; `never` runs none, trust store or not. |
| `sandbox` | `workspace-write` | Lock to `workspace-write`, or `no-network` for teams with no networked tools. |
| `privacy_redact_prompt_bodies` | `true` | Keeps prompt, response, tool-argument and tool-output bodies out of audit records; they keep lengths and SHA-256 digests. Set `false` to log bodies (in plaintext). |
| `session_encryption_enabled` | `true` | Encrypts session records, prompt history, title and first-prompt sidecars and checkpoints at rest. The key is created on first use and kept in the OS keychain; `ZCODE_SESSION_KEY` overrides it. If no usable key can be loaded or stored, zcode stops rather than writing plaintext. |
| `keychain_require_os_backend` | `false` | Refuses zcode's own file store for secrets when no OS keychain is usable. Set it on hosts where secrets must never sit beside their key. |
| `session_retention_days` | `0` (keep) | Session retention window. |
| `audit_retention_days` | `90` | Audit-log retention window. |
| `audit_fail_closed` | `false` | Refuse to run tools while the audit log cannot be written, instead of warning once and recording the gap later. |
| `update_require_signature` | `false` | Updates are verified either way. `true` also makes `ZCODE_ALLOW_UNSIGNED_UPDATE` ineffective; `false`, even when managed, does not turn verification off. |
| `update_pinned_version` | empty | Pin the fleet to one version during a staged rollout. |
| `egress_allowlist` | empty | Approved hosts for provider, update, marketplace, MCP and control-plane traffic. |
| `egress_denylist` | empty | Explicit host blocks. |
| `egress_allow_private_network_plaintext` | `false` | Whether plaintext HTTP to private ranges is permitted. |
| `cloud_telemetry_opt_in` | `false` | Leave off unless remote audit shipping is actually deployed. |
| `control_plane_url`, `control_plane_token` | empty | Audit sync and policy-bundle endpoint. |
| `control_plane_policy_sync` | `false` | Pull policy bundles from the control plane. |
| `control_plane_policy_verify_hash` | `true` | Require a matching `sha256` on an unsigned bundle. It detects a damaged transfer, not a forged bundle; pin a key for that. |
| `control_plane_managed_settings_sync` | `false` | Pull managed settings from the control plane. Like policy sync, it counts only when set in managed config. |
| `control_plane_bundle_pubkey` | empty | ed25519 public key (base64 or hex) that bundles must be signed with. Managed config only. Without it, a bundle can only add restrictions. |
| `control_plane_policy_sync_required` | `false` | Refuse to run when a freshly verified policy bundle cannot be fetched, instead of using the last verified one. |
| `plugin_marketplace_allowlist`, `plugin_marketplace_blocklist` | empty | Source prefixes plugins may, or may never, come from. |
| `plugin_marketplace_managed_only` | `false` | Ignore the user's own source list and allow only the managed one. |
| `api_auth_required`, `api_bearer_token` | `false` / empty | Required only when exposing the API, IDE bridge or daemon surfaces beyond the local user. |
| `api_oidc_issuer`, `api_oidc_audience`, `api_oidc_jwks_*` | empty | OIDC verification for those surfaces. |

Verify a managed machine with `zcode doctor enterprise --json` and treat a
failure as a deployment blocker.

## Policy file

`~/.zcode/policy/policy.toml` is a separate, deliberately small file:

```toml
default_approval_mode = "tiered-auto"
allow_network = true
block_destructive_shell = true
blocked_tool = "network"
blocked_shell_pattern = "curl | sh"
```

Policy parsing is **strict**: unknown keys, invalid booleans, empty blocks and
control bytes all fail closed with a targeted startup error rather than being
ignored. Inspect the effective policy with `zcode policy show` and check a file
with `zcode policy validate`.

Three tiers can supply policy, in this order: the administrator's `policy.toml`
beside the managed config (`/etc/zcode/policy.toml` on Linux), a signed
control-plane bundle, and the user's file above. The first two are a floor: the
user's file can tighten them and never loosen them. See
[fleet deployment](../fleet/README.md).

## Instruction files

Instruction discovery walks from the current directory up to the repository
root looking for `ZCODE.md`, `AGENTS.md`, `CLAUDE.md` and `GEMINI.md`, and can
additionally include home-level files as user-global defaults.
`@relative/or/absolute/path.md` imports are resolved recursively, depth-limited
and cycle-safe (`instruction_imports_enabled`,
`instruction_import_max_depth`, `instruction_file_cap_bytes`,
`instruction_total_cap_bytes`). An imported file may import others in turn, to
a maximum depth of **four hops** from the file that started the chain; the
fifth is dropped with a warning. `instruction_import_max_depth` moves the cap.

## Other files under `~/.zcode`

| Path | Contents |
| --- | --- |
| `~/.zcode/projects/<project>/<session_id>.jsonl` | Session transcripts |
| `~/.zcode/checkpoints/<session_id>/*.json` | Checkpoints |
| `~/.zcode/shares/*.json` | Share bundles |
| `~/.zcode/logs/audit-*.jsonl` | HMAC-chained audit log |
| `~/.zcode/mcp/servers.json` | `zcode mcp add` registry |
| `~/.zcode/mcp/auth.json` | MCP auth store |
| `~/.zcode/permissions/rules.tsv` | Saved permission rules |
| `~/.zcode/keybindings.json` | Key bindings |
| `~/.zcode/trust/repos.json` | Repo trust store |
| `~/.zcode/marketplace/` | Marketplace source registry and cache |
| `~/.zcode/output-styles/*.md` | User output styles |
| `~/.zcode/daemon/state.json` | Remote share daemon state |

Workspace equivalents live under `.zcode/` (`agents/`, `hooks/`, `plugins/`,
`commands/`, `output-styles/`, `config.toml`, `marketplace.json`). Delete a
project's workspace state with `zcode project purge [path]`.
