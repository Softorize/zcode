# Deploying zcode via Ansible

> **Status: no release published yet.** This repository has no tags, so every
> `https://github.com/Softorize/zcode/releases/...` URL on this page returns
> 404 today. The packaging, checksum, Sigstore signature, provenance
> attestation and air-gap paths described here are implemented and will work
> from the first tag onwards. Until then,
> build from source -- see
> [getting started](../getting-started.md).

Target: Linux (Debian / Ubuntu / RHEL / Fedora) managed by Ansible. The
files, paths and rules are in the
[fleet README](README.md#managed-files-zcode-reads).

## Role layout

```
roles/zcode/
  tasks/main.yml
  files/managed.toml
  files/managed.d/20-security.toml
  files/policy.toml
  files/managed-settings.json
  defaults/main.yml
```

## `defaults/main.yml`

```yaml
zcode_version: "0.10.337"
zcode_arch: x86_64
# SHA-256 of zcode-<version>-linux-<arch>-airgap.tar.gz, taken from that
# release's SHA256SUMS AFTER verifying SHA256SUMS.sigstore.json (or the
# tarball's own .sigstore.json) on a connected machine, as
# docs/security/VERIFY_RELEASE.md describes. This is the role's trust anchor.
zcode_airgap_sha256: "<sha256 from the verified SHA256SUMS>"
zcode_install_dir: /usr/local/bin
zcode_managed_dir: /etc/zcode
zcode_settings_dir: /etc/claude-code
```

## `files/managed.toml`

Replace the example `control_plane_bundle_pubkey` with your own key
([CONTROL_PLANE.md](CONTROL_PLANE.md)); the one shown has no private half.

<!-- fleet-check: ANSIBLE managed.toml -->
```toml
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
```

Additional managed policy can be layered through sorted drop-ins:

<!-- fleet-check: ANSIBLE managed.d/20-security.toml -->
```toml
# files/managed.d/20-security.toml
approval_mode = "strict"
workspace_trust = "store"
sandbox = "workspace-write"
update_require_signature = true
update_pinned_version = "0.10.337"
```

Tool policy is not a `managed.toml` key; it lives in `policy.toml` beside it,
read as a floor the user's own `~/.zcode/policy/policy.toml` cannot lower:

<!-- fleet-check: ANSIBLE policy.toml -->
```toml
# files/policy.toml
block_destructive_shell = true
blocked_shell_pattern = "curl | sh"
```

The settings.json policy tier, shared with Claude Code (merge into an existing
Claude Code `managed-settings.json` rather than overwriting it):

<!-- fleet-check: ANSIBLE managed-settings.json -->
```json
{
  "permissions": {
    "disableBypassPermissionsMode": "disable"
  },
  "workspaceTrust": "store"
}
```

Do not set `api_auth_required` for the default local CLI deployment.
Add bearer/OIDC settings only if Ansible also exposes zcode's API, IDE bridge,
or daemon-like surfaces beyond the local user boundary.

`managed.toml` is readable by every user, so it must not hold
`control_plane_token`: template each user's token into that user's own
`~/.zcode/config.toml` (mode 0600, owned by the user). See
[where the token goes](README.md#where-the-control-plane-token-goes). Update
pinning and signature enforcement come from the managed
`update_pinned_version` / `update_require_signature` keys, which outrank the
`ZCODE_UPDATE_*` environment variables once locked, so the role sets no
environment variables.

## `tasks/main.yml`

```yaml
- name: Private staging directory (root-owned, mode 0700)
  tempfile:
    state: directory
    suffix: zcode
  register: zcode_stage

- name: Download air-gapped bundle, pinned to its verified checksum
  get_url:
    url: "https://github.com/Softorize/zcode/releases/download/v{{ zcode_version }}/zcode-{{ zcode_version }}-linux-{{ zcode_arch }}-airgap.tar.gz"
    dest: "{{ zcode_stage.path }}/zcode-airgap.tar.gz"
    checksum: "sha256:{{ zcode_airgap_sha256 }}"
    mode: "0600"

- name: Extract
  unarchive:
    src: "{{ zcode_stage.path }}/zcode-airgap.tar.gz"
    dest: "{{ zcode_stage.path }}"
    remote_src: yes

- name: Run verifying installer
  command: >
    {{ zcode_stage.path }}/zcode-{{ zcode_version }}-linux-{{ zcode_arch }}-airgap/install.sh
  environment:
    ZCODE_INSTALL_DIR: "{{ zcode_install_dir }}"

- name: Remove staging directory
  file:
    path: "{{ zcode_stage.path }}"
    state: absent

- name: Ensure managed config dirs
  file:
    path: "{{ item }}"
    state: directory
    owner: root
    group: root
    mode: "0755"
  loop:
    - "{{ zcode_managed_dir }}"
    - "{{ zcode_managed_dir }}/managed.d"
    - "{{ zcode_settings_dir }}"

# Readable by every user (0644): a managed file a user cannot read stops
# zcode for that user. None of these files may hold a secret.
- name: Deploy managed files
  copy:
    src: "{{ item }}"
    dest: "{{ zcode_managed_dir }}/{{ item }}"
    owner: root
    group: root
    mode: "0644"
  loop:
    - managed.toml
    - managed.d/20-security.toml
    - policy.toml

- name: Write SHA-256 sidecars
  copy:
    content: "{{ lookup('file', item, rstrip=false) | hash('sha256') }}\n"
    dest: "{{ zcode_managed_dir }}/{{ item }}.sha256"
    owner: root
    group: root
    mode: "0644"
  loop:
    - managed.toml
    - managed.d/20-security.toml
    - policy.toml

- name: Deploy managed-settings.json
  copy:
    src: managed-settings.json
    dest: "{{ zcode_settings_dir }}/managed-settings.json"
    owner: root
    group: root
    mode: "0644"
```

## Verify

```sh
ansible all -m shell -a 'zcode --version && zcode doctor enterprise --json && zcode audit verify'
```

Expected: `managed_critical_locks`, `managed_config_hash`,
`managed_dropin_hash` and `admin_policy_hash` pass. A host that cannot reach
the control plane reports `policy_sync` and keeps running on its last verified
bundle.

## Notes

- The trust anchor is `zcode_airgap_sha256`. `get_url` refuses a tarball
  whose SHA-256 differs, so a swapped or tampered bundle is stopped before
  anything in it runs. Take the value from a `SHA256SUMS` whose
  `SHA256SUMS.sigstore.json` you verified (or verify the tarball's own
  `.sigstore.json`) on a connected machine; never copy it from the same place
  you download the tarball from without verifying it.
- The bundle's `install.sh` then re-verifies the binary offline: the
  bundle-local `SHA256SUMS`, `cosign verify-blob --trusted-root` and/or
  `gh attestation verify --custom-trusted-root`, whichever of cosign 2.4+ and
  gh is installed on the host. It refuses to install if any of them fails, or
  if neither is present (`ZCODE_AIRGAP_ALLOW_UNVERIFIED=1` is break-glass for
  a missing tool only). It cannot vouch for itself, which is why the pinned
  checksum comes first.
- The bundle is staged in a root-owned private temporary directory, not a
  predictable path in world-writable `/tmp`.
- On locked-down hosts without outbound HTTPS, mirror the bundle on an
  internal artifact store and change the `get_url` URL; keep the checksum.
- Tool-level policy is `/etc/zcode/policy.toml`, deployed above (see
  the main README).
