# Release Packaging

> **Status: no release published yet.** This repository has no tags, so every
> `https://github.com/Softorize/zcode/releases/...` URL on this page returns
> 404 today. The packaging, checksum, cosign, SLSA and air-gap paths described
> here are implemented and will work from the first tag onwards. Until then,
> build from source -- see
> [getting started](getting-started.md).

`zcode` release packaging is driven from the repository itself.

## What Ships

- Per-platform release binaries:
  - `zcode-linux-x86_64`
  - `zcode-linux-aarch64`
  - `zcode-macos-x86_64`
  - `zcode-macos-aarch64`
- VS Code extension bundle:
  - `zcode-vscode-vX.Y.Z.vsix`
- `SHA256SUMS`
- `update.json`
- `zcode.rb` Homebrew formula artifact
- `install.sh`
- `zcode.1` man page (hashed into `SHA256SUMS`, so `install.sh` can verify it
  before writing it into a shared man directory)
- `zcode.intoto.jsonl` SLSA provenance
- `sbom.cdx.json` plus cosign signature/certificate/bundle
- Air-gapped tarballs with fail-closed verification installers
- GitHub artifact attestations for release binaries

## Workflow

- Tag a release as `vX.Y.Z`
- GitHub Actions runs [.github/workflows/release.yml](../.github/workflows/release.yml)
- Matrix builds the release binaries with a plain semantic version via `-Dapp_version_override`
- macOS runners can sign and notarize release binaries when Apple Developer ID and notary secrets are configured
- Release jobs generate GitHub artifact attestations for the shipped binaries
- SBOM generation and signing, and staging the man page, all happen before
  metadata generation, so `SHA256SUMS` covers binaries, binary
  signatures/certs/bundles, provenance, SBOM artifacts, and `zcode.1`
- Metadata generation writes the manifest consumed by `zcode update` and
  the Homebrew formula consumed by the tap sync step
- Release artifact audit fails the workflow if required signatures,
  provenance, SBOM files, or checksum entries are missing

## Updater

`zcode update` reads the stable manifest URL:

- `https://github.com/Softorize/zcode/releases/latest/download/update.json`

and, if that fails, the GitHub releases API. For a staging or private mirror,
set:

- `ZCODE_UPDATE_MANIFEST_URL` (https only)

When a mirror is set, zcode uses that manifest and nothing else: if the mirror
is unreachable the update fails (exit 3) and zcode does **not** fall back to
public GitHub.

Before the running binary is replaced, the download must:

1. match its SHA-256 from the manifest or the release `SHA256SUMS`, and
2. verify with `cosign` (2.4 or newer) against its Sigstore bundle
   (`<asset>.sigstore.json`) as **exactly**
   `https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v<version>`,
   where `<version>` is the version the manifest announced.

Because the identity names the tag, an older genuinely signed release cannot
be served under a newer version number: it fails verification (exit 7). The
remote version must be a plain `X.Y.Z` (optionally `-rc.N`); anything else is
refused (exit 5).

- **Signature policy.** Verification is required by default.
  `ZCODE_ALLOW_UNSIGNED_UPDATE=1` is the one escape hatch, and prints a
  warning naming what was not verified. `update_require_signature = true` (in
  config or managed policy) also closes that escape hatch. The key's default,
  `false`, means "not forced", not "off": a managed `false` leaves
  verification on.
- **Downgrades.** The updater never installs an older version than the one
  running unless `ZCODE_UPDATE_ALLOW_DOWNGRADE=1` is set. To roll back, point
  `ZCODE_UPDATE_MANIFEST_URL` at the older release's manifest
  (`.../releases/download/vX.Y.Z/update.json`) and set
  `ZCODE_UPDATE_ALLOW_DOWNGRADE=1`.
- **Pin.** `update_pinned_version` / `ZCODE_UPDATE_PINNED_VERSION` refuses any
  release newer than the pin (exit 4). The version compared with the pin is
  the one the signature is bound to, so it cannot be understated.

### Updater exit codes

| Exit | Meaning |
|---|---|
| 0 | Updated, already up to date, or this build is newer than the release (no downgrade requested) |
| 1 | Unexpected runtime error |
| 3 | No release information: manifest, GitHub API or the configured mirror could not be fetched or parsed |
| 4 | Blocked by the update pin |
| 5 | Refused by policy before downloading: insecure or egress-denied URL, remote version not `X.Y.Z`, unparseable pin, unsupported platform |
| 6 | Download failed |
| 7 | Verification failed: checksum mismatch, or the signature is not the release it claims to be. Treat as tampering |
| 8 | Could not verify while verification is required: cosign missing or older than 2.4, no signature bundle, no checksum entry, or cosign could not reach its trust root |
| 9 | Verified, but the running binary could not be replaced |

The REPL's `/upgrade` runs the same flow and prints the same messages.

## Curl Install

Install the latest release with:

```bash
curl -fsSL https://raw.githubusercontent.com/Softorize/zcode/main/install.sh | sh
```

Pin a specific version by setting `ZCODE_VERSION` for `sh`, not for `curl`
(written in front of `curl`, the assignment applies to curl only and the
latest release is installed):

```bash
curl -fsSL https://raw.githubusercontent.com/Softorize/zcode/main/install.sh | ZCODE_VERSION=X.Y.Z sh
```

The installer resolves the version first (for "latest", from GitHub's
`/releases/latest` redirect), prints it, and then requires:

- `cosign` 2.4 or newer;
- the binary's Sigstore bundle (`zcode-<os>-<arch>.sigstore.json`) to verify
  as exactly
  `https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v<that version>`;
- the binary's SHA-256 to match `SHA256SUMS`.

When the release publishes `SHA256SUMS.sigstore.json`, `SHA256SUMS` itself is
verified the same way before any line of it is trusted; a signature that does
not verify aborts the install. The man page has no signature of its own, so it
is installed only when `SHA256SUMS` verified. The installer ends with a
summary that says what was verified and what was not.

For an environment that genuinely cannot run `cosign`:

```bash
curl -fsSL https://raw.githubusercontent.com/Softorize/zcode/main/install.sh \
  | ZCODE_ALLOW_UNSIGNED_INSTALL=1 sh
```

`ZCODE_INSTALL_REQUIRE_SIGNATURE=0` has the same effect, for existing
automation. Both print a warning, and the summary lists the binary and
`SHA256SUMS` signatures as not verified; only the same-release checksum was
checked.

## Homebrew

The release workflow generates `zcode.rb` and can optionally push it to a tap repo when `HOMEBREW_TAP_TOKEN` is configured.

Default tap target:

- `Softorize/homebrew-zcode`

## Provenance Verification

GitHub artifact attestations can be verified with the GitHub CLI:

```bash
gh attestation verify zcode-macos-aarch64 --repo Softorize/zcode
```
