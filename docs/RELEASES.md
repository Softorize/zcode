# Release Packaging

> **Status: no release published yet.** This repository has no tags, so every
> `https://github.com/Softorize/zcode/releases/...` URL on this page returns
> 404 today. The packaging, checksum, Sigstore signature, provenance
> attestation and air-gap paths described here are implemented and will work
> from the first tag onwards. Until then, build from source -- see
> [getting started](getting-started.md).

`zcode` release packaging is driven from the repository itself.
[docs/security/VERIFY_RELEASE.md](security/VERIFY_RELEASE.md) is the
verification guide for everything listed here.

## What Ships

- Per-platform release binaries, stripped, built ReleaseSafe with a plain
  semantic version (`-Dapp_version_override`):
  - `zcode-linux-x86_64`, `zcode-linux-aarch64` (static, musl libc)
  - `zcode-macos-x86_64`, `zcode-macos-aarch64` (Developer ID signed and
    notarized on a release; see [macOS signing](#macos-signing))
- The Linux binaries are statically linked against musl, so they run on any
  distribution. musl has no NSS, so the host-name lookups zcode makes itself
  (the private-network egress guard) use `/etc/hosts` and DNS only, with no
  mDNS `.local` and no `nss-*` modules, while the system `curl` that zcode
  runs for downloads uses the host's resolver. Build from source on the host
  for a glibc binary.
- `<file>.sigstore.json` beside every binary, SBOM, the VSIX, every air-gap
  tarball and `SHA256SUMS`: a cosign keyless Sigstore bundle
- `zcode-<os>-<arch>.cdx.json`: a CycloneDX SBOM per binary, with its SHA-256,
  the Zig version and (Linux) the bundled musl version
- `zcode-vscode-vX.Y.Z.vsix`: VS Code extension bundle
- `zcode-X.Y.Z-<os>-<arch>-airgap.tar.gz`: air-gap bundles with an offline,
  fail-closed verifying installer
- `zcode-attestations.jsonl`: GitHub build-provenance attestations (SLSA v1.0
  Build Level 2, as GitHub documents them) for the binaries, SBOMs, VSIX and
  air-gap tarballs, for offline `gh attestation verify --bundle`
- `install.sh`, `zcode.1` (man page), `update.json`, `zcode.rb`
- `SHA256SUMS` over every file above, and its signature
  `SHA256SUMS.sigstore.json`

## Workflow

A pushed `v*` tag runs [.github/workflows/release.yml](../.github/workflows/release.yml):

1. **Gate** (`scripts/release/release_gate.sh`, `require_ci_green.sh`). The
   release stops unless:
   - the tag is `vX.Y.Z`, or `vX.Y.Z-alpha.N` / `-beta.N` / `-rc.N`;
   - the tag without `v` equals `.version` in `build.zig.zon`;
   - the tagged commit is an ancestor of `main` (merged before tagging);
   - every check in `scripts/release/required_checks.txt` passed on that
     exact commit.

   A tag with a `-alpha`/`-beta`/`-rc` suffix is published as a GitHub
   pre-release and never marked latest, so `zcode update` and `install.sh`
   do not move users to it.
2. **Build** ([release-build.yml](../.github/workflows/release-build.yml),
   `contents: read` only). Each target is built on a hosted runner of its own
   OS and architecture (`ubuntu-24.04`, `ubuntu-24.04-arm`, `macos-15-intel`,
   `macos-15`), macOS binaries are signed and notarized, and then **the
   finished binary is executed**: `--version` must report the release
   version and `scripts/ci/cli_smoke.sh` must pass against it. Each target's
   SBOM is generated there, from the Zig that built it. The VSIX is built in
   its own job with `npm ci --ignore-scripts`.
3. **Publish** (runs in the `release` environment; the only job with
   `id-token: write` and `contents: write`, and it runs no npm or other
   third-party build tooling). Sigstore-signs every binary, SBOM and the
   VSIX; attests them; builds, signs and attests the air-gap tarballs; writes
   `update.json`, `zcode.rb` and `SHA256SUMS` over every file; signs
   `SHA256SUMS`; runs the full release audit
   (`scripts/release/audit_release_artifacts.sh`); then creates the release.

The same build and publish phases run on every pull request that touches the
release path, in [release-dryrun.yml](../.github/workflows/release-dryrun.yml),
with placeholder signatures and no publishing, so a release that would fail
is found before anyone tags it.

### What the repository owner configures

These are GitHub settings, not files in this repository:

- a `release` environment with required reviewers, and deployment limited
  to tags matching `v*`;
- a tag ruleset on `refs/tags/v*` restricting who may create or move release
  tags;
- the checks in `scripts/release/required_checks.txt` as required status
  checks on `main`, without an "always" bypass, and a second reviewer;
- the Apple secrets below, and `vars.HOMEBREW_TAP_REPO` plus
  `secrets.HOMEBREW_TAP_TOKEN` once a tap repository exists.

### macOS signing

A release (not a pre-release) **fails** unless these repository secrets are
set: `APPLE_DEVELOPER_ID_APPLICATION`, `APPLE_SIGNING_CERT_B64`,
`APPLE_SIGNING_CERT_PASSWORD`, `APPLE_NOTARY_APPLE_ID`,
`APPLE_NOTARY_TEAM_ID`, `APPLE_NOTARY_PASSWORD`. After signing, the build
checks that `codesign` reports a Team ID and the hardened runtime, and that
`notarytool` reports the submission `Accepted`. A pre-release may ship
unsigned macOS binaries; its release notes then say, at the top, that they are
not Developer ID signed or notarized.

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

The release workflow generates `zcode.rb` (and lists it in `SHA256SUMS`). It
pushes the formula to a tap only for a release (not a pre-release), and only
when both `vars.HOMEBREW_TAP_REPO` and `secrets.HOMEBREW_TAP_TOKEN` are set.
No tap repository exists yet, so there is no default.

## Provenance Verification

```bash
gh attestation verify zcode-macos-aarch64 \
  --repo Softorize/zcode \
  --signer-workflow Softorize/zcode/.github/workflows/release.yml \
  --source-ref refs/tags/vX.Y.Z \
  --deny-self-hosted-runners
```

Offline, add `--bundle zcode-attestations.jsonl --custom-trusted-root
trusted_root.jsonl` (create the trust root on a connected machine with
`gh attestation trusted-root > trusted_root.jsonl`). See
[VERIFY_RELEASE.md](security/VERIFY_RELEASE.md).
