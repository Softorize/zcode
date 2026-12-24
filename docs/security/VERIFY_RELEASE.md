# Verifying a zcode release

> **Status: no release published yet.** This repository has no tags, so every
> `https://github.com/Softorize/zcode/releases/...` URL on this page returns
> 404 today. The packaging, checksum, Sigstore signature, provenance
> attestation and air-gap paths described here are implemented and will work
> from the first tag onwards. Until then, build from source -- see
> [getting started](../getting-started.md).

Every tagged zcode release carries two independent proofs, both rooted in the
GitHub Actions OIDC identity of the release workflow at that tag:

- **Sigstore signatures** (cosign keyless): every binary, SBOM, the VSIX,
  every air-gap tarball and `SHA256SUMS` has a `<file>.sigstore.json` bundle.
- **GitHub artifact attestations** (build provenance): binaries, SBOMs, the
  VSIX and the air-gap tarballs, verified with `gh attestation verify`.

Both name the signer as exactly
`https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/vX.Y.Z`.
Verify against the tag you mean to install, not a pattern: a pattern such as
`refs/tags/v.*` also accepts every older release, so an old (possibly
vulnerable) binary could be passed off as a new one.

**SLSA level.** GitHub documents artifact attestations made this way as
**SLSA v1.0 Build Level 2**: provenance is generated and signed by the hosted
build platform, not by the project. zcode does not claim Build Level 3, which
would require the build and the attestation to run inside an isolated
reusable workflow.

## Artifacts attached to each release

| File | Purpose |
|---|---|
| `zcode-<os>-<arch>` | macOS/Linux release binary (Linux: static musl) |
| `zcode-<os>-<arch>.sigstore.json` | Sigstore bundle: cosign keyless signature (ECDSA P-256 key, short-lived Fulcio certificate binding it to the release workflow's OIDC identity) plus the Rekor transparency-log proof |
| `zcode-<os>-<arch>.cdx.json` | CycloneDX SBOM of that binary: its SHA-256, the Zig standard library version, and for Linux the statically linked musl version |
| `zcode-<os>-<arch>.cdx.json.sigstore.json` | Sigstore bundle for the SBOM |
| `zcode-vscode-vX.Y.Z.vsix`, `.sigstore.json` | VS Code extension and its Sigstore bundle |
| `zcode-X.Y.Z-<os>-<arch>-airgap.tar.gz`, `.sigstore.json` | Air-gap bundle and its Sigstore bundle |
| `zcode-attestations.jsonl` | The GitHub build-provenance attestation bundles, for offline `gh attestation verify --bundle` |
| `zcode.1`, `install.sh`, `update.json`, `zcode.rb` | Man page, installer, updater manifest, Homebrew formula |
| `SHA256SUMS` | SHA-256 of every file above |
| `SHA256SUMS.sigstore.json` | Sigstore bundle for `SHA256SUMS`, which authenticates the files that have no signature of their own (man page, installer, manifest, formula) |

## 1. Verify a binary's signature (cosign)

cosign 2.4 or newer reads the standard Sigstore bundle; 3.x reads it by
default, 2.4-2.x need `--new-bundle-format`.

```sh
VERSION=X.Y.Z
cosign verify-blob \
  --bundle zcode-linux-x86_64.sigstore.json \
  --certificate-identity "https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v$VERSION" \
  --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' \
  zcode-linux-x86_64
```

Expected output: `Verified OK`.

The identity pins **this** repository, **this** workflow and **this** tag, so
a signature made by any other GitHub project, any other workflow in this one,
or any other release fails.

## 2. Verify build provenance (GitHub attestations)

```sh
gh attestation verify zcode-linux-x86_64 \
  --repo Softorize/zcode \
  --signer-workflow Softorize/zcode/.github/workflows/release.yml \
  --source-ref "refs/tags/v$VERSION" \
  --deny-self-hosted-runners
```

This proves the binary's digest was attested by the release workflow,
running on a GitHub-hosted runner, for that tag of Softorize/zcode.

## 3. Verify SHA256SUMS, then everything else against it

```sh
cosign verify-blob \
  --bundle SHA256SUMS.sigstore.json \
  --certificate-identity "https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v$VERSION" \
  --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' \
  SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
```

A file that is listed in a verified `SHA256SUMS` and matches it is
authenticated as part of that release. The SBOM, the VSIX and the tarballs
also carry their own `.sigstore.json` and verify exactly like step 1.

`install.sh` does this itself: it verifies `SHA256SUMS.sigstore.json` before
trusting any line of `SHA256SUMS`, verifies the binary's own bundle as the
exact tag it resolved, and installs the man page only when `SHA256SUMS`
verified. It ends with a summary of what was verified and what was not; with
`ZCODE_ALLOW_UNSIGNED_INSTALL=1` that summary lists the signatures as not
verified.

## Air-gapped bundles

`zcode-X.Y.Z-<os>-<arch>-airgap.tar.gz` contains the binary and its Sigstore
bundle, its SBOM and SBOM bundle, `zcode-attestations.jsonl`, the trust roots
captured at release time (`trusted_root.json` for cosign,
`trusted_root.jsonl` for gh), a verifying `install.sh`, `VERIFY.md`, and a
bundle-local `SHA256SUMS` over all of them.

**Verify the tarball on the connected side, before you transfer it.** The
installer inside cannot vouch for itself: whoever can replace the tarball can
replace `install.sh`. Use step 1 on
`zcode-X.Y.Z-<os>-<arch>-airgap.tar.gz` with its `.sigstore.json`, or step 2,
or step 3, and record its SHA-256 for your deployment tooling.

On the air-gapped host the bundled `install.sh` runs, with no network:

1. `SHA256SUMS` over the whole bundle;
2. `cosign verify-blob --trusted-root trusted_root.json` on the binary and
   the SBOM, as exactly v`X.Y.Z` (cosign 2.4 or newer);
3. `gh attestation verify --bundle zcode-attestations.jsonl
   --custom-trusted-root trusted_root.jsonl` on the binary.

It runs every verifier that is on PATH and refuses to install if any of them
fails, or if neither cosign nor gh is available.
`ZCODE_AIRGAP_ALLOW_UNVERIFIED=1` covers only a missing tool, for emergency
break-glass installs; it never overrides a failed check or a checksum
mismatch. The bundled trust roots cannot reflect a key revocation that
happened after the release; refresh them (`gh attestation trusted-root`) when
you import newer material.

## What verification proves

- **Origin**: the file was signed by Softorize/zcode's release workflow, for
  the tag you named.
- **Integrity**: the bytes are the ones that workflow signed.
- **Transparency**: each signature is recorded in Sigstore's public Rekor
  log, so a signature made with a stolen workflow identity is publicly
  visible.
- **Build platform** (SLSA Build L2): the provenance was produced by GitHub's
  hosted runners for that workflow run.

## Failure modes that verification catches

| Attack | Caught by |
|---|---|
| Swapped binary on a mirror | cosign bundle (step 1), signed `SHA256SUMS` |
| Old genuine release served as a new version | exact `--certificate-identity` / `--source-ref` for the tag you expect |
| Signed by a token from a different repo or workflow | identity mismatch (steps 1 and 2) |
| Swapped man page, installer or manifest | signed `SHA256SUMS` (step 3) |
| Tampered air-gap tarball | the tarball's own bundle or attestation, checked before transfer |
| Binary swapped inside an intact air-gap bundle | bundle `SHA256SUMS`, offline cosign and gh checks |

## Reporting a verification failure

Do not install a binary that fails any of the above checks. Report
via the disclosure channel in `SECURITY.md`.
