# Deploying zcode via Microsoft Intune

> **Status: no release published yet.** This repository has no tags, so every
> `https://github.com/Softorize/zcode/releases/...` URL on this page returns
> 404 today. The packaging, checksum, Sigstore, attestation and air-gap paths described
> here are implemented and will work from the first tag onwards. Until then,
> build from source -- see
> [getting started](../getting-started.md).

Targets: macOS and Linux devices enrolled in Intune. zcode's fleet controls
are plain files (see the [fleet README](README.md#managed-files-zcode-reads)),
so on both platforms Intune's job is to run a root script that writes them.
zcode does not read Intune configuration profiles, plist payloads or the
settings catalog. Windows is not a supported enterprise platform for zcode.

## macOS

### Binary

Deploy the signed, notarized `.pkg` described in [JAMF.md](JAMF.md#1-package-the-binary)
as a macOS app (LOB `.pkg`) in Intune.

### Managed files

Add a shell script under **Devices > macOS > Shell scripts** with **Run script
as signed-in user: No** (the default, so it runs as root). The script is the
same one the Jamf playbook uses; it writes every managed file, a SHA-256
sidecar for each, and ownership and modes that let every user read them.
Replace the example `control_plane_bundle_pubkey` with your own key
([CONTROL_PLANE.md](CONTROL_PLANE.md)); the one shown has no private half.

<!-- fleet-check: INTUNE-macOS heredocs -->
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

Set **Script frequency** to re-run it (for example every day) so a deleted or
edited file is put back.

## Linux

Intune manages Ubuntu Desktop and RHEL devices. It does not install
applications on Linux: install the zcode binary with the package tooling you
already use, or the verifying air-gap installer shown in
[ANSIBLE.md](ANSIBLE.md#tasksmainyml).

Add a Bash script under **Devices > Scripts and remediations > Platform
scripts** for Linux, with execution context **Root**. Intune re-runs it on its
schedule (every 15 minutes unless you change the frequency), which also
restores a file someone deletes or edits.

<!-- fleet-check: INTUNE-Linux heredocs -->
```sh
#!/bin/bash
set -eu
dir="/etc/zcode"
settings_dir="/etc/claude-code"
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
  sha256sum "$f" | cut -d' ' -f1 > "$f.sha256"
done

chown -R root:root "$dir" "$settings_dir"
chmod 0755 "$dir" "$dir/managed.d" "$settings_dir"
chmod 0644 "$dir"/*.toml "$dir"/*.sha256 "$dir/managed.d/"* "$settings_dir/managed-settings.json"
```

## On both platforms

- `managed-settings.json` is also Claude Code's managed settings file. If your
  fleet already deploys one for Claude Code, merge these keys into it instead
  of overwriting it.
- The managed files are readable by every user, so they hold no secret. Do not
  put `control_plane_token` in them; write each user's token into that user's
  own `~/.zcode/config.toml` (mode 0600). See
  [where the token goes](README.md#where-the-control-plane-token-goes).
- A device that cannot reach the control plane warns and keeps its last
  verified policy bundle. Add `control_plane_policy_sync_required = true` to
  `managed.toml` only if such a device should stop running zcode until it can
  sync again.

## Verify

Run on a device, or from an Intune custom compliance discovery script:

```sh
zcode --version
zcode config path
zcode doctor enterprise --json
```

Expected: `managed_critical_locks`, `managed_config_hash`,
`managed_dropin_hash` and `admin_policy_hash` pass, and
`policy_settings_tier` names the administrator-owned `managed-settings.json`.
Before your control plane serves signed bundles, `policy_sync` reports the
sync failure; zcode keeps running.
