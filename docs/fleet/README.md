# Fleet deployment

> **Status: no release published yet.** This repository has no tags, so every
> `https://github.com/Softorize/zcode/releases/...` URL on this page returns
> 404 today. The packaging, checksum, Sigstore signature, provenance attestation
> and air-gap paths described here are implemented and will work from the first tag onwards. Until then,
> build from source -- see
> [getting started](../getting-started.md).

zcode supports fleet-wide configuration through read-only files that an MDM,
configuration-management tool, or group-policy equivalent pushes to each
macOS/Linux machine. The playbooks below write exactly these files:
[JAMF.md](JAMF.md), [ANSIBLE.md](ANSIBLE.md), [INTUNE.md](INTUNE.md).

## Managed files zcode reads

| File | Linux | macOS | What it controls |
|---|---|---|---|
| `managed.toml` | `/etc/zcode/managed.toml` | `/Library/Application Support/zcode/managed.toml` | Config keys, locked against every other layer |
| `managed.d/*.toml` | `/etc/zcode/managed.d/` | `/Library/Application Support/zcode/managed.d/` | Drop-ins, sorted by filename, later files win |
| `policy.toml` | `/etc/zcode/policy.toml` | `/Library/Application Support/zcode/policy.toml` | Tool-policy floor: `blocked_tool`, `blocked_shell_pattern`, `allow_network`, `block_destructive_shell` |
| `policy_plugins.json` | `/etc/zcode/policy_plugins.json` | `/Library/Application Support/zcode/policy_plugins.json` | Plugin block-list |
| `managed-mcp.json` | `/etc/zcode/managed-mcp.json` | `/Library/Application Support/zcode/managed-mcp.json` | When present, the only MCP server list |
| `managed-settings.json` | `/etc/claude-code/managed-settings.json` | `/Library/Application Support/ClaudeCode/managed-settings.json` | The settings.json policy tier (permission rules, hooks, MCP and trust switches) |

`zcode config path` prints all of them for the machine it runs on.

**`managed-settings.json` is Claude Code's file.** zcode reads Claude Code's
OS-standard managed settings path so that one policy governs both tools. An
organisation that already deploys Claude Code managed settings is therefore
governing zcode with them too, and deploying this file for zcode changes Claude
Code's policy as well. It is the only place for these controls:

- `permissions.disableBypassPermissionsMode: "disable"` -- stops `-y` /
  `--dangerously-skip-permissions` / `--permission-mode bypassPermissions` on
  its own. A managed `approval_mode = "strict"` in `managed.toml` refuses them
  too;
- `allowManagedPermissionRulesOnly`, `allowManagedHooksOnly`,
  `allowManagedMcpServersOnly` -- only rules, hooks and MCP servers from this
  file apply;
- `workspaceTrust: "never" | "store"` -- whether a checkout's own hooks and
  `.mcp.json` servers may run (see the guide on permissions).

zcode reads only the file. A macOS configuration-profile (plist) payload for
Claude Code is not read by zcode.

### Ownership and modes

Every managed file must be **readable by every zcode user** and writable by
root only: owner `root` (`root:wheel` on macOS), directories `0755`, files
`0644`. A managed file a user cannot read stops zcode for that user (fail
closed, `permission denied reading config file`), so `0640`/`0600` is not an
option. **Put no secrets in these files**; see
[where the control-plane token goes](#where-the-control-plane-token-goes).

Each managed file may have a SHA-256 sidecar, `<file>.sha256`, holding the
file's hex digest (the first word is used, so plain `shasum`/`sha256sum` output
works):

```sh
# macOS
shasum -a 256 managed.toml | cut -d' ' -f1 > managed.toml.sha256
# Linux
sha256sum managed.toml | cut -d' ' -f1 > managed.toml.sha256
```

A sidecar must not be group- or world-writable. When it is present and does
not match, zcode refuses to run. `zcode doctor enterprise` reports a missing
sidecar as a warning.

### Strict parsing

Managed files fail closed: an unknown key, a boolean other than `true`/`false`, a control byte, a bad value, an
unreadable file, or a bad `.sha256` sidecar stops zcode with a message naming
the file, instead of falling back to user config. A `policy_plugins.json` that
is present but not valid JSON loads every plugin disabled and refuses installs
until it is fixed.

### Rolling out a new key to a mixed-version fleet

Because an unknown key fails closed, a key added in a newer zcode would stop
every machine still on an older one. Two file-level lines prevent that; they
can appear in any managed file and in a signed managed-settings bundle:

<!-- fleet-check: README-rollout managed.toml -->
```toml
approval_mode = "strict"
workspace_trust = "store"
sandbox = "workspace-write"
egress_allowlist = "api.anthropic.com"
egress_allow_private_network_plaintext = false
privacy_redact_prompt_bodies = true
session_encryption_enabled = true
session_retention_days = 180
audit_retention_days = 180
update_require_signature = true
update_pinned_version = "0.10.337"
cloud_telemetry_opt_in = false
```

<!-- fleet-check: README-rollout managed.d/50-next.toml -->
```toml
# Settings only zcode 0.99.0 and later understand. An older zcode skips this
# whole file with a warning and keeps running on the rest of the policy.
min_zcode_version = "0.99.0"
# key_added_in_0_99 = true
```

- `min_zcode_version = "X.Y.Z"`: a zcode older than that skips the whole file
  with a warning, and `zcode doctor enterprise` reports it as
  `managed_version_gate`. Put the new key in its own `managed.d` drop-in with
  this line.
- `optional_keys = "key_a,key_b"`: keys an older zcode may not know yet. An
  unknown key in the list is a warning; the rest of the file still applies.
  Use it only for keys the policy does not depend on, since an older client
  then runs without them.

An unknown key that is not in `optional_keys` still fails closed, and the error
names the key, the file and the zcode version. `zcode doctor enterprise --json`
still prints its JSON when the configuration cannot be loaded, with the cause
as a `config_load` failure.

### Test overrides

`ZCODE_MANAGED_CONFIG=/path/to/managed.toml` points the managed tier at
another file for rehearsal and CI. It is honoured **only while nothing is
deployed at the paths above** -- none of `managed.toml`, `managed.d/*.toml`,
`policy.toml` or `policy_plugins.json`. Once an administrator file exists, the
variable is ignored (with a warning on stderr), so the user the policy governs
cannot redirect it or void it with `ZCODE_MANAGED_CONFIG=/dev/null`. While it
is honoured, `policy.toml` and `policy_plugins.json` are read from the same
directory as the file it names. `zcode doctor enterprise` reports the variable
whenever it is set.

`ZCODE_MANAGED_SETTINGS_JSON` is honoured in zcode's own test builds only. A
release binary never reads it and always uses the OS path in the table above;
`zcode doctor enterprise` reports it as ignored when it is set.

## Common fleet overrides

This `managed.toml` sets every control `zcode doctor enterprise` checks as a
critical lock (the baseline in
[enterprise readiness](../enterprise/READINESS.md)). It is checked against the
real parser by `scripts/ci/check_fleet_docs.sh`.

<!-- fleet-check: README managed.toml -->
```toml
# Require explicit approval for high-risk actions.
approval_mode = "strict"
workspace_trust = "store"

# Keep tool execution inside the workspace by default. Use
# "no-network" for higher-security teams that do not need networked tools.
sandbox = "workspace-write"

# Force prompt-body redaction in the audit log.
privacy_redact_prompt_bodies = true

# Mandatory at-rest session encryption.
session_encryption_enabled = true

# Emergency kill switches for self-hosted feature control.
feature_kill_switches = "browser_bridge,preprocessor"

# 180-day session retention for compliance.
session_retention_days = 180

# 180-day tamper-evident audit-log retention.
audit_retention_days = 180

# Disable telemetry uploads to the control plane unless remote audit
# shipping is explicitly deployed.
cloud_telemetry_opt_in = false

# Restrict all zcode-managed outbound HTTP(S)/WS(S) calls to approved hosts.
# Supports exact hosts and wildcard suffixes. Every host zcode must reach is
# listed, the control plane included.
egress_allowlist = "api.openai.com,api.anthropic.com,*.company.internal,zcode.internal.example.com"

# Plaintext HTTP to private-network hosts for providers that do not already
# allow it. Setting this to false does NOT stop the `openai-compatible` and
# `local`/`ollama` providers from using plaintext HTTP on a LAN host: that is
# a property of those adapters. What constrains them is `egress_allowlist`
# above, which is checked for every provider request whatever the scheme.
egress_allow_private_network_plaintext = false

# Pin the control plane a fleet uses for policy + audit shipping, and the
# ed25519 key that signs its bundles. This key is an EXAMPLE whose private half
# was thrown away: replace it with the output of
# `docs/fleet/sign-control-plane-bundle.sh keygen` (see CONTROL_PLANE.md).
control_plane_url = "https://zcode.internal.example.com"
control_plane_bundle_pubkey = "rtyO5ugWxRe4mT6CFxpetwAa8chsYFwxgsSsSW1yt98="
control_plane_policy_sync = true
control_plane_managed_settings_sync = true

# Only plugins from the approved registry (see "Plugin sources" below).
plugin_marketplace_allowlist = "https://plugins.company.internal"
plugin_marketplace_managed_only = true

# Hold a staged rollout until the deployment ring advances.
update_require_signature = true
update_pinned_version = "0.10.337"
```

`egress_allowlist` must cover `control_plane_url`'s host: a sync whose host is
not on the list is refused (`ControlPlaneEgressDenied`) like any other request.
Add the update, marketplace and MCP hosts your fleet uses as well.

Tool policy is not a `managed.toml` key; it lives in `policy.toml` beside it:

<!-- fleet-check: README policy.toml -->
```toml
# Administrator tool-policy floor. The user's own
# ~/.zcode/policy/policy.toml can add to it but cannot lift anything here.
block_destructive_shell = true
blocked_shell_pattern = "curl | sh"
blocked_shell_pattern = "| bash"
```

The policy file has five keys: `default_approval_mode`, `allow_network`,
`block_destructive_shell`, `blocked_tool` (repeatable) and
`blocked_shell_pattern` (repeatable). The tiers merge as a floor: block lists
from every tier add up, and a restrictive `allow_network = false` or
`block_destructive_shell = true` set here cannot be undone by the user's file.

The OS-standard `managed-settings.json` that turns off permission bypass and
keeps a checkout's own hooks and `.mcp.json` servers from running until the
user has trusted it with `zcode trust allow` (without it, a headless `-p` run
trusts the directory it runs in):

<!-- fleet-check: README managed-settings.json -->
```json
{
  "permissions": {
    "disableBypassPermissionsMode": "disable"
  },
  "workspaceTrust": "store"
}
```

Stricter fleets add `"allowManagedHooksOnly": true` and
`"allowManagedMcpServersOnly": true` (only hooks and MCP servers declared in
this file, or in `managed-mcp.json`, run), and
`"allowManagedPermissionRulesOnly": true` once the file carries the permission
rules users need (allow and deny rules from every other settings file are then
ignored).

Authentication is not required for the default local CLI deployment.
zcode relies on the OS user/session boundary for local use and records
evidence through local audit logs. Configure application-level auth only
when exposing the JSON-lines API, IDE bridge, or daemon-like surfaces beyond
the local user boundary:

```toml
api_auth_required = true
api_oidc_issuer = "https://idp.company.example"
api_oidc_audience = "zcode"
api_oidc_jwks_file = "/etc/zcode/oidc-jwks.json"
```

For public IdPs, prefer RS256 with a pinned JWKS distributed by MDM.

Inspect the effective gate state locally with `/features`.
Inspect fleet posture with `zcode doctor enterprise --json`.

The enterprise doctor expects managed deployments to lock the critical
fleet controls in managed config: `approval_mode`, `sandbox`, `workspace_trust`,
`egress_allowlist`, `egress_allow_private_network_plaintext`,
`privacy_redact_prompt_bodies`, `session_encryption_enabled`,
`session_retention_days`, `audit_retention_days`,
`update_require_signature`, `update_pinned_version`, and
`cloud_telemetry_opt_in`. `doctor enterprise --json` exits 1 when one is missing
or unsafe, on an unmanaged machine, or when user settings would widen the
posture.

## Upgrades and downgrades

zcode's on-disk state (session transcripts, the trust store, the MCP server
registry, the prompt history, `state.json`, the file keychain) has no format
version, apart from encrypted session records (`encrypted_v1`). A newer build
reads what older builds wrote. Going back is not supported: an older build can
misread state a newer one wrote, for example transcripts in the current
Claude Code record shape load as empty in builds that predate it, and a
project whose path has non-ASCII characters keeps its newer sessions in a
bucket older builds do not look in. Builds up to 0.12.117 also cannot read the
encrypted session transcripts, prompt history, titles and checkpoints that 0.12.118 writes. Stage rollouts with
`update_pinned_version` and move rings forward; if a ring must go back,
restore the user state saved before the upgrade rather than running an older
binary over newer state.

Concurrent zcode processes on one machine are expected (several terminals,
an IDE and a CLI, parallel CI jobs). The MCP server registry, the trust store,
settings saved to `config.toml`, `state.json`, the prompt history, plugin
enable/disable settings and the saved output style are updated under a
per-file lock (`<file>.lock`, or `~/.zcode/locks/` for a file in a project; released
by the kernel if a process dies), so parallel `zcode mcp add` or
`zcode trust allow` runs keep every entry; a lock held for more than 10
seconds fails the command with a message naming the file.

## Control plane

Both syncs are configured in managed config only; the same keys in a user's or
a repository's config are ignored with a warning.

- `control_plane_policy_sync = true`: each run fetches
  `GET /v1/policy/bundle` and applies it as a policy tier between the
  administrator's `policy.toml` and the user's own file.
- `control_plane_managed_settings_sync = true`: each run fetches
  `GET /v1/settings/managed` and merges it at managed precedence after the
  deployed managed files (its keys lock, like theirs). A bundle cannot change
  `control_plane_*` keys.

What a run does with a bundle:

1. It verifies it. With `control_plane_bundle_pubkey` pinned in managed config,
   the bundle must carry `version`, `expires_at` and an ed25519 `signature` by
   that key, must not have expired, and must not be older than the bundle
   already cached. Without a pinned key the optional `sha256` field is only a
   check against truncation in transit (it comes from the same response it
   vouches for, so it proves nothing about who wrote it): such a bundle is
   applied as restrictions only -- a policy bundle can add blocks but lift
   nothing, a managed-settings bundle can only tighten
   `approval_mode = "strict"`, `privacy_redact_prompt_bodies`,
   `session_encryption_enabled`, `update_require_signature`,
   `cloud_telemetry_opt_in = false`, `egress_allow_private_network_plaintext =
   false` and `feature_kill_switches` -- and nothing it sets is locked.
2. It caches it under `~/.zcode/policy/control-plane/` (mode 0600) and verifies
   the cache again on every later run, so a cached bundle the user edits stops
   verifying and is not used. The root-owned managed directory is never
   written to.
3. When the control plane cannot be reached -- offline, off VPN, DNS failure,
   refused by `egress_allowlist` -- the run prints a warning and uses the last
   cached bundle that still verifies. A laptop is not locked out by an outage.
   Set `control_plane_policy_sync_required = true` to fail closed instead:
   every command except `zcode version`, `zcode config path`, `zcode --help`
   and `zcode doctor enterprise` then refuses to run until a fresh, verified
   policy bundle arrives. The doctor reports the failure as `policy_sync`.

The response format, how to generate the signing key and how to sign a bundle
are in [CONTROL_PLANE.md](CONTROL_PLANE.md).

### Where the control-plane token goes

`control_plane_token` is sent as `Authorization: Bearer <token>` on every sync
and audit upload. It is a per-user secret, and managed files are readable by
every user, so **do not put it in `managed.toml`**. Write it into each user's
own `~/.zcode/config.toml` (mode `0600`, owned by that user) with a per-user
MDM script or login hook:

```toml
control_plane_token = "<this user's token>"
```

The token is only sent over HTTPS, or plain HTTP to a loopback address. If your
control plane authenticates devices another way (mTLS at a proxy, network
location), leave the token out.

## Plugin sources

`policy_plugins.json` force-disables individual plugins:

<!-- fleet-check: README policy_plugins.json -->
```json
{"enabledPlugins": {"corp-lint@local": false}}
```

Plugin ids are `<name>@local` for installed plugins and `<name>@inline` for a
`--plugin-dir` plugin (which also matches `@local`); a plugin installed from a
named catalog also answers to `<name>@<catalog>`.

Three managed keys decide where plugins may come from at all:

- `plugin_marketplace_allowlist`: URL or path prefixes
  (`https://plugins.company.internal`, `file:///opt/zcode-plugins`,
  `/opt/zcode-plugins`). Every registry source (`zcode marketplace add` and
  `refresh`), every install source and every `--plugin-dir` must match one. A user's own `zcode trust marketplace-allow`
  prefix can only narrow it. Under an allowlist every catalog entry must be
  hash-pinned (`source_sha256`).
- `plugin_marketplace_blocklist`: prefixes nothing may match.
- `plugin_marketplace_managed_only = true`: only the managed allowlist counts;
  with no allowlist, no plugin source is allowed.

With an allowlist or the managed-only switch set, an installed plugin whose
recorded install source is not allowed -- or that has no recorded source,
because it was copied in by hand, installed by another tool, or ships inside a
checkout -- loads disabled. `--plugin-url` is not supported and is refused.
See [the plugin API](../PLUGIN_API.md#marketplace-catalogs).

## Enforcement caveats

- Managed files are read-only by file permission, not by the binary. Own them
  root-only and keep group/world write off; see
  [ownership and modes](#ownership-and-modes).
- Set update policy with the managed keys `update_pinned_version` and
  `update_require_signature`. Once they are managed-locked, the
  `ZCODE_UPDATE_PINNED_VERSION` and `ZCODE_UPDATE_REQUIRE_SIGNATURE`
  environment variables are ignored, so there is nothing to push into the
  user's environment.
- Air-gapped environments should use the bundles produced by
  `scripts/release/airgap_bundle.sh`. Verify the tarball itself first;
  the bundled installer then re-verifies the binary offline and refuses if a
  verifier fails or none is present. Use
  `ZCODE_AIRGAP_ALLOW_UNVERIFIED=1` only as an emergency break-glass
  override.

## Rollout playbooks

- [JAMF.md](JAMF.md) -- Jamf Pro script policy (macOS)
- [ANSIBLE.md](ANSIBLE.md) -- Linux via Ansible role
- [INTUNE.md](INTUNE.md) -- Microsoft Intune shell/platform scripts (macOS and Linux)
- [CONTROL_PLANE.md](CONTROL_PLANE.md) -- bundle format, signing key, offline behaviour
