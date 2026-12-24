# Control plane bundles

A zcode control plane is any HTTPS server that answers two GET requests:

| Endpoint | Turned on by (managed config) | Applied as |
|---|---|---|
| `/v1/policy/bundle` | `control_plane_policy_sync = true` | A tool-policy tier between the administrator's `policy.toml` and the user's own policy file |
| `/v1/settings/managed` | `control_plane_managed_settings_sync = true` | Managed config, merged after the deployed `managed.toml` and `managed.d/*.toml` |

Both URLs are `control_plane_url` plus the path. Requests carry
`Authorization: Bearer <control_plane_token>` when the user's config has a
token (see [where the token goes](README.md#where-the-control-plane-token-goes)).
The host must be on `egress_allowlist`. A request takes at most 5 seconds.

## Bundle format

```json
{
  "policy_toml": "blocked_tool = \"WebFetch\"\n",
  "version": 1767225600,
  "expires_at": 1769904000,
  "sha256": "<hex SHA-256 of policy_toml>",
  "signature": "<base64 ed25519 signature>"
}
```

The managed-settings endpoint returns the same object with `managed_toml` in
place of `policy_toml`.

| Field | Required | Meaning |
|---|---|---|
| `policy_toml` / `managed_toml` | always | The file body: the policy-file grammar for a policy bundle, `managed.toml` keys for a managed-settings bundle. A managed-settings bundle may not set `control_plane_*` keys. |
| `version` | with a pinned key | Whole number that must never go down. A bundle older than the cached one is refused as a rollback. A Unix timestamp at signing time works. |
| `expires_at` | with a pinned key | Unix time after which zcode refuses the bundle. Choose it longer than your longest expected offline period, or set `control_plane_policy_sync_required = true` and accept that offline machines stop. |
| `sha256` | without a pinned key, when `control_plane_*_verify_hash = true` | Hex SHA-256 of the payload. Always checked when present. It is integrity against truncation only: it travels in the same response as the payload. |
| `signature` | with a pinned key | ed25519 over the message below, base64 (or 128 hex digits). |

The signed message is these five lines, each ending in `\n`:

```
zcode-control-plane-bundle-v1
kind=policy
version=1767225600
expires_at=1769904000
sha256=<lowercase hex SHA-256 of the payload>
```

`kind` is `policy` or `managed-settings`, so a signature for one endpoint is
not valid on the other.

## Authority

| Bundle | Policy bundle | Managed-settings bundle |
|---|---|---|
| Signed by the key in managed `control_plane_bundle_pubkey`, not expired | A floor, like the administrator's `policy.toml` | Merged at managed precedence; its lockable keys lock |
| No key pinned | Restrictions only: adds blocks, cannot lift a default or anything else | Only tightens `approval_mode = "strict"`, `privacy_redact_prompt_bodies = true`, `session_encryption_enabled = true`, `update_require_signature = true`, `cloud_telemetry_opt_in = false`, `egress_allow_private_network_plaintext = false`, `feature_kill_switches`; nothing locks; every other line is ignored with a warning |
| Key pinned, bundle unsigned, wrongly signed, expired or older than the cache | Refused | Refused |

`control_plane_bundle_pubkey` is honoured only from managed config. A key in a
user's or a repository's config does not count.

## Caching and outages

A fresh bundle is cached only after it verified and parsed, at
`~/.zcode/policy/control-plane/policy-bundle.json` and
`managed-settings-bundle.json` (mode 0600). Every run verifies the cache again,
so an edited cache stops verifying and is not used.

When a sync fails -- network down, DNS, a refused or invalid bundle -- the run
prints a warning that names the cause and uses the last cached bundle that
still verifies. With `control_plane_policy_sync_required = true` a failed policy
sync stops the run instead (exit 2); `zcode version`, `zcode config path`,
`zcode --help` and `zcode doctor enterprise` still run, and the doctor reports
`policy_sync` as `fail`. `zcode doctor enterprise --json` reports
`policy_sync`, `managed_settings_sync` and `control_plane_bundle_signing` on
every run where a sync is configured.

## Generating the key and signing

[`sign-control-plane-bundle.sh`](sign-control-plane-bundle.sh) does both with
OpenSSL 3.0 or later. On the signing host, never on the managed machines:

```sh
# Once: create the key and print the managed config line for it.
OPENSSL=/opt/homebrew/bin/openssl sh docs/fleet/sign-control-plane-bundle.sh keygen bundle-signing.pem
# control_plane_bundle_pubkey = "rtyO5ugWxRe4mT6CFxpetwAa8chsYFwxgsSsSW1yt98="

# Each release of policy: sign it, valid for 30 days.
now=$(date +%s)
sh docs/fleet/sign-control-plane-bundle.sh sign policy policy.toml "$now" $((now + 30*86400)) bundle-signing.pem > policy-bundle.json
sh docs/fleet/sign-control-plane-bundle.sh sign managed-settings managed.toml "$now" $((now + 30*86400)) bundle-signing.pem > managed-bundle.json
```

Serve `policy-bundle.json` at `/v1/policy/bundle` and `managed-bundle.json` at
`/v1/settings/managed`. Put the printed `control_plane_bundle_pubkey` line in
`managed.toml`. To rotate the key, deploy the new public key in managed config
first and only then start serving bundles signed with it; machines that have
not received the new `managed.toml` keep using their last verified bundle.

The macOS `/usr/bin/openssl` is LibreSSL, which cannot sign with Ed25519; the
script says so and stops. Point `OPENSSL` at an OpenSSL 3 build.
