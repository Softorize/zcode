# Enterprise readiness

This checklist describes the default enterprise posture for zcode as a
local, single-user CLI. Authentication is not required for that posture;
local access is governed by the operating system user/session boundary.
Bearer or OIDC authentication is only needed when exposing API, IDE bridge,
or daemon-like surfaces beyond the local user boundary.

## Required baseline

Deploy this managed config through MDM or configuration management, at
`/Library/Application Support/zcode/managed.toml` on macOS or
`/etc/zcode/managed.toml` on Linux (or as `managed.d/*.toml` drop-ins beside
it). Each of these keys is managed-locked once a managed file sets it.
`zcode doctor enterprise` passes its baseline checks with exactly this file,
and fails if any one of these keys is removed:

```toml
approval_mode = "strict"
sandbox = "workspace-write"
workspace_trust = "store"
privacy_redact_prompt_bodies = true
session_encryption_enabled = true
session_retention_days = 90
audit_retention_days = 365
update_require_signature = true
update_pinned_version = "0.12.117"
egress_allowlist = "api.anthropic.com"
egress_allow_private_network_plaintext = false
cloud_telemetry_opt_in = false
```

Adjust the values to the fleet, within these limits:

- `approval_mode`: `strict`, or anything that approves no more than
  `strict` (`manual`, `plan`, `dontAsk`, `default`).
- `sandbox`: `workspace-write`, `read-only` or `no-network`.
- `workspace_trust`: `store` or `never`.
- `session_retention_days` and `audit_retention_days`: the fleet's
  evidence-retention period, above zero.
- `update_pinned_version`: the release the fleet is staged on.
- `egress_allowlist`: the approved provider, update, marketplace, MCP and
  control-plane hosts, comma-separated, never empty. Redirect targets are
  checked too: GitHub release downloads need `github.com` and
  `*.githubusercontent.com`. The list covers connections zcode itself makes.
  It does not cover programs zcode starts: Bash commands, local (stdio) MCP
  servers, command hooks, plugins and language servers.
- `cloud_telemetry_opt_in`: keep it `false` unless remote audit shipping is
  deployed. If `true`, `control_plane_url` must be `https://` or a loopback
  `http://` collector.

Managed files fail closed. Unknown keys, invalid values and control bytes stop
zcode with exit code 2. A boolean must be written `true` or `false`: `TRUE`,
`yes` and `1` are errors in a managed file. Ship a SHA-256 sidecar
(`<file>.sha256`) for each managed file: a sidecar that does not match stops
zcode, and a missing one is reported as a warning.

## What the locks do

A managed lock holds for the whole session, not only when the config is
loaded. One check in the code (`src/core/managed_lock.zig`) decides every
attempt to change the locked posture, whatever route the attempt takes:
startup flags, settings files, `/config set`, `/permissions`, Shift+Tab,
`/yolo`, `/add-dir`, the model's `Config` tool, an SDK `set_permission_mode`
request, and a hook's `setMode` or `addDirectories`. A startup flag that
conflicts with a lock exits with code 2 and names the managed key; that
includes a `--settings` value carrying a conflicting key. An interactive
command (`/config set`, `/permissions`, `/yolo`, `/add-dir`) shows a refusal
and changes nothing, and Shift+Tab cannot move the session past the lock. An
SDK request gets an error response naming the key. A conflicting entry in a user or
project `settings.json` is ignored, and a warning naming the key is printed on
stderr. A conflicting key in a user or project `config.toml` is overridden by
the managed value, as it always was.

With `approval_mode` locked:

- `-y`, `--yolo`, `--dangerously-skip-permissions`, `--approve-high` and
  `--allow-dangerously-skip-permissions` are refused.
- A mode that would approve more than the locked one is refused. That covers
  `--permission-mode`, `--approval-mode`, `permissions.defaultMode`,
  `/permissions mode`, Shift+Tab, `/config set approval_mode`, the `Config`
  tool and the SDK. A mode that decides the same as the locked one keeps the
  locked mode. A narrower mode, such as `plan` under `strict`, is allowed.
- Under `strict` or `manual`, only `allow` rules from the administrator-owned
  managed settings file (below) can approve a call. Allow rules from user or
  project settings, the user's permission rules file, a hook's `addRules` or a
  skill's `allowed-tools` are ignored, `/permissions add allow` is refused,
  and `--allowedTools` or a `--settings` value carrying `permissions.allow` is
  refused at startup. `deny` and `ask` rules from every source still apply.
  The same holds for hooks: an `allow` from a hook that is not in the managed
  settings file has no effect, while its `deny` and `ask` do.
  `--permission-prompt-tool` is refused at startup. A
  non-managed `sandbox.autoAllowBashIfSandboxed` is ignored too.

With `sandbox` locked:

- `-y` and its spellings are refused, because they also skip the file tools'
  workspace containment.
- `--sandbox` with a wider profile is refused. A narrower one is allowed.
- Nothing below the managed tier can widen the writable roots or re-open a
  path. `--add-dir` is refused at startup, and `/add-dir` and a hook's
  `addDirectories` are refused in a session. `permissions.additionalDirectories`,
  the persisted `/add-dir` list and `sandbox.filesystem.allowRead` and
  `allowWrite` are ignored unless they come from the managed settings file.
  So is the part of an `allow` rule that reaches outside the workspace (a bare
  `Write`, an `Edit(//dir/**)`); the rule still applies inside it.
- Nothing can take a command out of the sandbox: `excludedCommands`,
  `sandbox.filesystem.disabled` and a Bash call's `dangerouslyDisableSandbox`
  are ignored from every source, the managed settings file included.

Any other locked key can only be set to the value it already holds. A user's
`feature_kill_switches` cannot turn off a feature the managed config locked
on (`cloud_telemetry_opt_in`, `control_plane_policy_sync`), unless the managed
config also sets `feature_kill_switches`.

## Repository trust on managed machines

On a machine with a managed config (or an administrator-owned
managed-settings.json, below), a headless run (`--print`, `exec`, SDK) by
default no longer treats a never-trusted repository's project hooks and
`.mcp.json` servers as approved. They need `zcode trust allow`, exactly as in
an interactive session. Without a pin, a user's `ZCODE_WORKSPACE_TRUST` or
`workspaceTrust` setting can still change that default. `workspace_trust =
"store"` in the baseline pins it, so neither can lift it. `never` is stricter
still: no repository content runs, trust store or not. Unmanaged machines keep
the documented `-p` behaviour.

In every kind of run, on every machine, a repository's `permissions.allow`,
`permissions.defaultMode`, `permissions.additionalDirectories` and the
granting `sandbox.*` keys need the trust store (or an explicit
`ZCODE_WORKSPACE_TRUST=always`, which a managed pin overrides).

## Claude Code's managed-settings.json

zcode also reads Claude Code's administrator-owned managed settings file, at
`/Library/Application Support/ClaudeCode/managed-settings.json` on macOS and
`/etc/claude-code/managed-settings.json` on Linux. Deploying one governs both
products. It is the only place that managed `allow` rules and managed sandbox
grants can come from, and it can carry `"workspaceTrust": "store"` instead of
the TOML key. The baseline above does not need it. For managed `allow` rules,
managed sandbox grants and the "this machine is managed" signal, zcode never
counts the user-writable `~/.zcode/policy/settings.json`.

## Evidence and verification

Run `zcode doctor enterprise --json` on managed machines and treat failures
as deployment blockers. It prints a JSON object
`{"ok":…,"summary":{"pass":…,"warn":…,"fail":…},"checks":[{"id":…,"status":…,"message":…}]}`
and exits 1 when any check fails, 0 otherwise. If the config cannot be loaded
at all (for example, a managed file that fails validation), it prints the same
object with a single failing `config_load` check and exits 1.

These checks fail:

| Check | Fails when |
| --- | --- |
| `platform` | the OS is not macOS or Linux |
| `managed_config_override`, `managed_settings_override` | `ZCODE_MANAGED_CONFIG` or `ZCODE_MANAGED_SETTINGS_JSON` is set and no managed file is deployed (a warning when the variable is ignored) |
| `managed_config` | no managed config exists at the platform path or in its `managed.d` directory |
| `managed_config_permissions`, `managed_dropin_permissions`, `managed_dropin_dir_permissions` and the `*_hash_permissions` checks | a managed file, drop-in directory or sidecar is group- or world-writable |
| `managed_config_hash`, `managed_dropin_hash` | a sidecar does not match (a missing sidecar is a warning) |
| `managed_sources`, `managed_locks` | a managed file exists but nothing was applied or locked |
| `managed_critical_locks` | any key of the baseline is not managed-locked |
| `managed_locked_values` | a locked key holds a value outside the limits above |
| `approval_mode` | `approval_mode` is not managed-locked, or is locked to a mode that approves more than `strict` |
| `workspace_trust_pin` | neither `workspace_trust` in the managed config nor `workspaceTrust` in the managed settings file is `store` or `never` |
| `widening_settings` | the user's settings files, `--settings`, the user's permission rules file or the `/add-dir` list hold `permissions.allow`, a `defaultMode` wider than the lock, `additionalDirectories`, `sandbox.enabled: false`, `autoAllowBashIfSandboxed`, `excludedCommands` or `sandbox.filesystem.allowRead`, `allowWrite` or `disabled` |
| `sandbox` | the profile requires `sandbox-exec`/`bwrap` and neither is installed |
| `api_auth`, `api_oidc_jwks*` | API auth is required without credentials, or a JWKS source is invalid or not trusted |
| `telemetry` | `cloud_telemetry_opt_in = true` with a `control_plane_url` that is not `https://` or loopback |
| `audit_log_dir_permissions`, `audit_hmac_permissions`, `session_dir_permissions` | the audit or session directory is group- or world-writable, or the HMAC key is readable by others |
| `state_dir_permissions`, `session_output_dir_permissions` | zcode's home or its tool-output directory is group- or world-writable |
| `audit_log` | the audit log cannot be written, so nothing is being recorded |
| `keychain`, `session_encryption` | `keychain_require_os_backend = true` and secrets, or the session key, would be kept in zcode's file store (a warning when the setting is off) |
| `admin_policy`, `admin_policy_hash`, `user_policy` | the administrator's or the user's tool policy cannot be applied, or a sidecar does not match |
| `plugin_policy` | the managed plugin block-list is unreadable; every plugin loads disabled |
| `policy_sync` | `control_plane_policy_sync_required = true` and there is no verified bundle to use |
| `provider_base_url`, `config_valid`, `workspace_settings`, `api_role` | a provider address is invalid or outside the egress lists, or the named setting does not validate |
| `policy_settings_tier` | the policy settings tier is the user-writable `~/.zcode/policy/settings.json` |
| `policy_*` | the tool policy file or its sidecar is group- or world-writable, or the sidecar does not match |

Every other check reports `pass` or `warn`. A warning is advice, not a
blocker: an unenforced sandbox profile, an empty egress allowlist, disabled
session encryption or redaction, retention set to zero, unsigned or unpinned
updates, the file-based keychain backend, a missing sidecar or HMAC key, and
optional API/OIDC material.

- Run `zcode audit verify` during endpoint health checks or forensic
  collection.
- Archive release assets with checksums, Sigstore signatures, provenance
  attestations, and SBOMs.
- Keep CI gates enabled for formatting, tests, integration tests, gitleaks,
  Zig SAST, dependency pin checks, workflow pin checks, reproducible builds,
  CodeQL, and fuzzing.

## Optional API/daemon auth

Use this only when zcode is exposed beyond a local interactive session:

```toml
api_auth_required = true
api_oidc_issuer = "https://idp.company.example"
api_oidc_audience = "zcode"
api_oidc_jwks_file = "/etc/zcode/oidc-jwks.json"
```

Prefer RS256 with a pinned JWKS distributed by the same fleet-management
system that ships managed config.

## Residual risks

- Trusted hooks and plugins run with the local user's privileges, outside
  zcode's approval of tool calls. To run only your own hooks, deploy
  `"allowManagedHooksOnly": true` in the managed settings file.
- An SDK host program that answers permission requests stands in for the user
  at the prompt. The `strict` lock makes zcode ask it; it cannot know who
  answered.
- Secret detection is pattern-based and can miss novel token formats.
- Shell sandboxing is a boundary-reduction control, not a complete host
  confidentiality boundary.
- Local audit logs are tamper-evident but still need remote collection for
  centralized SIEM retention.
