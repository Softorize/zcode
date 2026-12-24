# Deploying zcode via Jamf Pro

> **Status: no release published yet.** This repository has no tags, so every
> `https://github.com/Softorize/zcode/releases/...` URL on this page returns
> 404 today. The packaging, checksum, Sigstore signature, provenance attestation
> and air-gap paths described here are implemented and will work from the first tag onwards. Until then,
> build from source -- see
> [getting started](../getting-started.md).

Target: macOS 13+ managed by Jamf Pro. The files, paths and rules are in the
[fleet README](README.md#managed-files-zcode-reads).

## 1. Package the binary

Wrap the release binary (releases are notarized; a pre-release may be
unsigned, so sign it with your own Developer ID) as a signed `.pkg` using
`productbuild` or Composer. Payload layout:

```
/usr/local/bin/zcode                    (mode 0755, owner root:wheel)
/Library/Application Support/zcode/     (mode 0755)
/Library/Application Support/zcode/managed.d/ (mode 0755)
```

Use the air-gapped bundle output directly for the payload if you want
each install to verify itself offline, with `cosign --trusted-root`
and/or `gh attestation verify`.

## 2. Managed files

Jamf ships files with a script, so add this script to the same policy that
installs the .pkg (Priority: **Before**). Scripts in a Jamf policy run as
root. It writes every managed file, a SHA-256 sidecar for each, and sets
ownership and modes that let every user on the Mac read them. Replace the
example `control_plane_bundle_pubkey` with your own key
([CONTROL_PLANE.md](CONTROL_PLANE.md)); the one shown has no private half.

<!-- fleet-check: JAMF heredocs -->
```sh
#!/bin/sh
set -eu
dir="/Library/Application Support/zcode"
settings_dir="/Library/Application Support/ClaudeCode"
mkdir -p "$dir/managed.d" "$settings_dir"

cat > "$dir/managed.toml" <<'EOF'
privacy_redact_prompt_bodies = true
session_encryption_enabled = true
session_retention_days = 180
audit_retention_days = 180
cloud_telemetry_opt_in = false
egress_allowlist = "api.openai.com,api.anthropic.com,*.company.internal,zcode.internal.example.com"
egress_allow_private_network_plaintext = false
control_plane_url = "https://zcode.internal.example.com"
control_plane_bundle_pubkey = "rtyO5ugWxRe4mT6CFxpetwAa8chsYFwxgsSsSW1yt98="
control_plane_policy_sync = true
plugin_marketplace_allowlist = "https://plugins.company.internal"
plugin_marketplace_managed_only = true
EOF

cat > "$dir/managed.d/20-security.toml" <<'EOF'
approval_mode = "strict"
workspace_trust = "store"
sandbox = "workspace-write"
update_require_signature = true
update_pinned_version = "0.10.337"
EOF

cat > "$dir/policy.toml" <<'EOF'
block_destructive_shell = true
blocked_shell_pattern = "curl | sh"
EOF

cat > "$settings_dir/managed-settings.json" <<'EOF'
{
  "permissions": {
    "disableBypassPermissionsMode": "disable"
  },
  "workspaceTrust": "store"
}
EOF

for f in "$dir/managed.toml" "$dir/managed.d/20-security.toml" "$dir/policy.toml"; do
  shasum -a 256 "$f" | cut -d' ' -f1 > "$f.sha256"
done

chown -R root:wheel "$dir" "$settings_dir"
chmod 0755 "$dir" "$dir/managed.d" "$settings_dir"
chmod 0644 "$dir"/*.toml "$dir"/*.sha256 "$dir/managed.d/"* "$settings_dir/managed-settings.json"
```

`managed-settings.json` is the file Claude Code reads too: if your fleet already
deploys Claude Code managed settings, merge these keys into that file instead
of overwriting it.

With `control_plane_policy_sync = true`, a Mac that cannot reach the control
plane (off VPN, offline) warns and keeps the last verified policy bundle. Add
`control_plane_policy_sync_required = true` to `managed.toml` only if such a
Mac should stop running zcode until it can sync again.

Do not set `api_auth_required` for the default local CLI deployment.
Add bearer/OIDC settings only if Jamf also exposes zcode's API, IDE bridge,
or daemon-like surfaces beyond the local user boundary.

## 3. The control-plane token

`managed.toml` is readable by every user, so it must not hold
`control_plane_token`. Write each user's token into that user's own
`~/.zcode/config.toml` (mode 0600, owned by the user), for example from a
per-user Jamf script that fetches it from your secrets service. See
[where the token goes](README.md#where-the-control-plane-token-goes).

There is no environment step: update pinning and signature enforcement come
from the managed `update_pinned_version` / `update_require_signature` keys
above, which outrank the `ZCODE_UPDATE_*` variables once they are locked.

## 4. Verify

On a managed Mac:

```sh
zcode --version
zcode config path
zcode doctor enterprise --json
zcode audit verify
```

Expected: `doctor enterprise --json` prints `"ok":true` and exits 0. It reports `managed_critical_locks` as `pass`, the
sidecars as verified (`managed_config_hash`, `managed_dropin_hash`,
`admin_policy_hash`), `policy_settings_tier` as the administrator-owned file,
and the audit log chain validates clean. Before your control plane serves
signed bundles, `policy_sync` reports the sync failure; zcode keeps running.

## 5. Removal

Jamf policy to uninstall:

```sh
rm -f /usr/local/bin/zcode
rm -rf "/Library/Application Support/zcode"
rm -f "/Library/Application Support/ClaudeCode/managed-settings.json"
```

Keep the last line out if Claude Code on the same Macs still needs its
managed settings.
