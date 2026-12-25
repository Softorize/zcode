const std = @import("std");
const rt = @import("zcode_runtime");
const build_options = @import("build_options");
const parse_helpers = @import("core/parse_helpers.zig");
const egress = @import("core/egress.zig");
const ssrf_guard = @import("core/ssrf_guard.zig");
const config_mod = @import("core/config.zig");
const redirects = @import("providers/redirects.zig");

const default_update_manifest_url = "https://github.com/Softorize/zcode/releases/latest/download/update.json";
const default_release_api_url = "https://api.github.com/repos/Softorize/zcode/releases/latest";

// The Fulcio certificate of a genuine release carries this SAN with the
// release's own tag appended: `...release.yml@refs/tags/v1.2.3`. The updater
// verifies against that EXACT string for the version it is about to install
// (`expectedSigningIdentity`), never a pattern. A pattern such as
// `refs/tags/v.*` accepts every release ever signed, so a mirror or anyone who
// can edit release assets could serve an old, genuinely signed (and possibly
// vulnerable) binary under a new version number, walk past the downgrade and
// pin checks, and have it verify. Anchored to the repository and workflow so a
// token from any other GitHub project cannot sign a zcode release either.
const release_identity_prefix = "https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v";
const cosign_oidc_issuer = "https://token.actions.githubusercontent.com";

/// Release assets are signed with `cosign sign-blob --bundle` in the
/// standard Sigstore bundle format; the bundle sits next to each binary as
/// `<asset>.sigstore.json`.
const signature_bundle_suffix = ".sigstore.json";

/// Oldest cosign that can read a standard Sigstore bundle (`--new-bundle-format`
/// arrived in 2.4.0; 3.x reads it by default).
const min_cosign_major = 2;
const min_cosign_minor = 4;

const ReleaseSource = enum {
    manifest,
    mirror,
    github_api,
};

const ReleaseInfo = struct {
    version: []u8,
    asset_url: []u8,
    checksum: ?[]u8 = null,
    checksum_manifest_url: ?[]u8 = null,
    source: ReleaseSource,

    fn deinit(self: *ReleaseInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.version);
        allocator.free(self.asset_url);
        if (self.checksum) |value| allocator.free(value);
        if (self.checksum_manifest_url) |value| allocator.free(value);
    }
};

/// How a `zcode update` run ended. Every refusal has its own exit status
/// (documented in docs/RELEASES.md, "Updater exit codes"), so fleet automation
/// can tell a tampered download from an unreachable mirror from a policy hold.
/// They all used to `return;` and exit 0, including a signature or checksum
/// failure.
pub const Outcome = enum {
    /// The binary was replaced.
    updated,
    /// Nothing to do: already on the latest release, or this build is newer
    /// and no downgrade was asked for.
    up_to_date,
    /// No release information: the manifest, the GitHub API or a configured
    /// mirror could not be fetched or parsed.
    check_failed,
    /// `update_pinned_version` / ZCODE_UPDATE_PINNED_VERSION holds the
    /// install below the available release.
    blocked_by_pin,
    /// Refused before downloading: an insecure or egress-denied URL, a remote
    /// version that is not strict X.Y.Z, an unparseable pin, or an
    /// unsupported platform.
    refused_by_policy,
    /// The download itself failed.
    download_failed,
    /// The download does not match: checksum mismatch, or the signature does
    /// not verify as the release it claims to be. Treat as tampering.
    verification_failed,
    /// Verification is required but could not be done: cosign missing or too
    /// old, no signature bundle, no checksum entry, or cosign could not reach
    /// its trust root.
    unverifiable,
    /// Verified, but the running binary could not be replaced.
    install_failed,

    pub fn exitCode(self: Outcome) u8 {
        return switch (self) {
            .updated, .up_to_date => 0,
            .check_failed => 3,
            .blocked_by_pin => 4,
            .refused_by_policy => 5,
            .download_failed => 6,
            .verification_failed => 7,
            .unverifiable => 8,
            .install_failed => 9,
        };
    }
};

pub fn cmdUpdate(allocator: std.mem.Allocator, writer: anytype) !void {
    _ = try runUpdate(allocator, null, writer);
}

/// The REPL's `/upgrade` entry point: it renders the progress text and has
/// no exit status to set, so the outcome is dropped here. `zcode update`
/// calls `runUpdate` and exits with `Outcome.exitCode`.
pub fn cmdUpdateWithConfig(allocator: std.mem.Allocator, cfg_opt: ?*const config_mod.Config, writer: anytype) !void {
    _ = try runUpdate(allocator, cfg_opt, writer);
}

pub fn runUpdate(allocator: std.mem.Allocator, cfg_opt: ?*const config_mod.Config, writer: anytype) !Outcome {
    const current_version = build_options.app_version;
    try writer.print("Current version: {s}\n", .{current_version});
    try writer.writeAll("Checking for updates...\n");
    const allow_unsigned_update = envFlag("ZCODE_ALLOW_UNSIGNED_UPDATE");
    // Signature verification is REQUIRED by default. The checksum the
    // updater enforces comes from the same GitHub release as the binary,
    // so it proves integrity of the download but carries no authenticity:
    // whoever can replace the asset can replace SHA256SUMS/update.json
    // beside it. Only the cosign/Fulcio signature binds the artifact to
    // zcode's release workflow. ZCODE_ALLOW_UNSIGNED_UPDATE=1 is the
    // single documented escape hatch.
    const require_signature = requireSignaturePolicy(cfg_opt);
    const pinned_version = pinnedUpdateVersion(cfg_opt);
    const allow_downgrade = envFlag("ZCODE_UPDATE_ALLOW_DOWNGRADE");

    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag != .macos and os_tag != .linux) {
        try writer.writeAll("Self-update is supported on macOS and Linux only.\n");
        return .refused_by_policy;
    }

    const os_str = comptime switch (@import("builtin").os.tag) {
        .macos => "macos",
        .linux => "linux",
        else => "unknown",
    };
    const arch_str = comptime switch (@import("builtin").cpu.arch) {
        .aarch64 => "aarch64",
        .x86_64 => "x86_64",
        else => "unknown",
    };
    const asset_name = comptime "zcode-" ++ os_str ++ "-" ++ arch_str;

    if (pinned_version) |pinned| {
        if (!isStrictReleaseVersion(pinned)) {
            try writer.print(
                "Update refused: update_pinned_version '{s}' is not an X.Y.Z release version.\n",
                .{pinned},
            );
            return .refused_by_policy;
        }
    }

    const mirror_url = manifestOverride();
    var release_info = fetchPreferredReleaseInfo(allocator, asset_name, mirror_url, curl_fetcher) catch |err| {
        if (err == error.NonHttpsUpdateUrl) {
            // Raised for a plaintext override and for a URL the egress
            // policy denies; either way nothing was fetched.
            try writer.print(
                "Update refused: {s} is not an https URL the egress policy allows.\n",
                .{mirror_url orelse default_update_manifest_url},
            );
            return .refused_by_policy;
        }
        if (mirror_url) |url| {
            // A configured mirror is the operator's decision about where
            // updates come from. When it is down, falling back to public
            // GitHub "latest" would break a staged rollout and make a call
            // the operator routed away from, so report the mirror instead.
            try writer.print(
                "Failed to check for updates: the configured update mirror could not be used ({s}).\n" ++
                    "  - ZCODE_UPDATE_MANIFEST_URL={s}\n" ++
                    "  - zcode does not fall back to public GitHub when a mirror is configured.\n",
                .{ @errorName(err), url },
            );
            return .check_failed;
        }
        // Both the update manifest and the GitHub releases API return 404
        // while the repository has no published release, which is
        // indistinguishable here from a genuine network failure (neither
        // fetch helper surfaces the HTTP status). Say so, rather than
        // blaming the user's connectivity for a release that does not exist.
        try writer.writeAll(
            "Failed to check for updates: no release info available.\n" ++
                "  - No zcode release has been published yet, or\n" ++
                "  - curl is unavailable / the network is unreachable.\n" ++
                "Build from source in the meantime: see docs/getting-started.md.\n",
        );
        return .check_failed;
    };
    defer release_info.deinit(allocator);

    const base_end = std.mem.indexOfScalar(u8, current_version, '+') orelse current_version.len;
    const current_base = current_version[0..base_end];
    const remote_version = release_info.version;

    // The remote version becomes part of the signing identity the download
    // must verify against, so it has to be a plain release version. Anything
    // else -- "vfoo", "1.0", build metadata, stray characters -- is refused
    // rather than compared lexicographically.
    if (!isStrictReleaseVersion(remote_version)) {
        try writer.print(
            "Update refused: the release source reports version '{s}', which is not an X.Y.Z release version.\n",
            .{remote_version},
        );
        return .refused_by_policy;
    }

    switch (planUpdate(current_base, remote_version, pinned_version, allow_downgrade)) {
        .up_to_date => {
            try writer.print("Already up to date (v{s}).\n", .{current_base});
            return .up_to_date;
        },
        .local_newer => {
            try writer.print(
                "Current build v{s} is newer than the latest release v{s}. Not downgrading.\n" ++
                    "  - To install v{s} anyway: ZCODE_UPDATE_ALLOW_DOWNGRADE=1 zcode update\n",
                .{ current_base, remote_version, remote_version },
            );
            return .up_to_date;
        },
        // Enterprise update pin: operator holds a specific version, updater
        // refuses to advance even if a newer release is available. Set via
        // update_pinned_version / ZCODE_UPDATE_PINNED_VERSION. The remote
        // version compared here is only a claim until the download verifies,
        // and it verifies only as the exact tag `v<remote_version>`, so a
        // newer release cannot slip under the pin by claiming an older number.
        .blocked_by_pin => {
            try writer.print(
                "Update blocked: update_pinned_version={s} (remote v{s}).\n",
                .{ pinned_version.?, remote_version },
            );
            return .blocked_by_pin;
        },
        .downgrade => try writer.print(
            "Downgrading to v{s} (current: v{s}) because ZCODE_UPDATE_ALLOW_DOWNGRADE=1.\n",
            .{ remote_version, current_base },
        ),
        .install => try writer.print("New version available: v{s} (current: v{s})\n", .{ remote_version, current_base }),
    }
    try writer.print("Release source: {s}\n", .{switch (release_info.source) {
        .manifest => "manifest",
        .mirror => "mirror",
        .github_api => "github-api",
    }});

    var exe_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path_len = std.process.executablePath(rt.io, &exe_path_buf) catch {
        try writer.writeAll("Could not determine current executable path.\n");
        return .install_failed;
    };
    const exe_path = exe_path_buf[0..exe_path_len];

    const update_path = try std.fmt.allocPrint(allocator, "{s}.update", .{exe_path});
    defer allocator.free(update_path);

    // Reject an asset URL that isn't HTTPS before invoking curl. A
    // compromised manifest or GitHub API response cannot redirect the
    // download to an insecure scheme, and `--proto =https` /
    // `--proto-redir =https` below enforce the same rule on the wire.
    if (!isHttpsUrl(release_info.asset_url)) {
        try writer.print("Refusing to download over insecure scheme: {s}\n", .{release_info.asset_url});
        return .refused_by_policy;
    }
    // Defense-in-depth: also gate via the central egress chokepoint
    // so SSRF targets (cloud metadata, RFC1918, link-local) cannot
    // be reached even when isHttpsUrl says yes. A compromised manifest
    // pointing at https://169.254.169.254/... would otherwise pass
    // the scheme check and trigger an IMDS fetch.
    switch (egress.checkUrl(allocator, release_info.asset_url, .{})) {
        .allow => {},
        .deny_scheme, .deny_ssrf, .deny_allowlist, .deny_denylist => {
            try writer.print("Refusing to download URL refused by egress policy: {s}\n", .{release_info.asset_url});
            return .refused_by_policy;
        },
    }

    try writer.print("Downloading {s}...\n", .{asset_name});

    // --max-time / --connect-timeout bound the curl. Without them, a
    // dead or slow-loris asset host hangs the auto-updater forever
    // (the user has to Ctrl+C; the binary is never updated and the
    // tmp file leaks). 180s total + 10s connect leaves headroom for
    // a multi-MB binary on a slow link without inviting indefinite
    // waits.
    //
    // Redirects: GitHub answers a release download with a 302 to its asset
    // storage host, so cross-origin hops are followed -- but by
    // `redirects.curlGet`, not by curl: each hop must be https and pass the
    // egress allowlist / deny list / SSRF guard on its own, and integrity
    // comes from the checksum and signature checks below, not from where the
    // bytes were served.
    var refusal: redirects.RefusalReport = .{};
    const dl = redirects.curlGet(allocator, release_info.asset_url, .{
        .max_time = "180",
        .output_path = update_path,
    }, &refusal) catch |err| {
        std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
        if (err == error.RedirectRefused) {
            try writeRedirectRefusal(writer, &refusal);
            // A hop the egress policy refused is a policy refusal; one that
            // left the rules (plaintext, too many hops) is a failed download.
            return if (refusal.reason == .egress) .refused_by_policy else .download_failed;
        }
        try writer.writeAll("Download failed.\n");
        return .download_failed;
    };
    allocator.free(dl.body);

    if (release_info.checksum) |expected| {
        const actual = sha256FileHex(allocator, update_path) catch |err| {
            std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
            try writer.print("Checksum verification failed: {s}\n", .{@errorName(err)});
            return .verification_failed;
        };
        defer allocator.free(actual);

        if (!std.ascii.eqlIgnoreCase(actual, expected)) {
            std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
            try writer.print(
                "Checksum mismatch for {s}. Expected {s}, got {s}. Update aborted.\n",
                .{ asset_name, expected, actual },
            );
            return .verification_failed;
        }
        try writer.writeAll("Checksum verified.\n");
    } else if (release_info.checksum_manifest_url) |manifest_url| {
        const manifest = fetchUrlViaCurl(allocator, manifest_url, 512 * 1024) catch {
            std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
            try writer.writeAll("Failed to fetch release checksum manifest.\n");
            return .unverifiable;
        };
        defer allocator.free(manifest);

        const expected_sha = extractChecksumForAsset(allocator, manifest, asset_name) catch |err| {
            std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
            try writer.print("Checksum parsing failed: {s}\n", .{@errorName(err)});
            return .unverifiable;
        };
        defer if (expected_sha) |value| allocator.free(value);

        if (expected_sha) |expected| {
            const actual = sha256FileHex(allocator, update_path) catch |err| {
                std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
                try writer.print("Checksum verification failed: {s}\n", .{@errorName(err)});
                return .verification_failed;
            };
            defer allocator.free(actual);

            if (!std.ascii.eqlIgnoreCase(actual, expected)) {
                std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
                try writer.print(
                    "Checksum mismatch for {s}. Expected {s}, got {s}. Update aborted.\n",
                    .{ asset_name, expected, actual },
                );
                return .verification_failed;
            }
            try writer.writeAll("Checksum verified.\n");
        } else if (!allow_unsigned_update) {
            std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
            try writer.print(
                "Checksum entry for {s} not found in manifest. Update aborted.\nSet ZCODE_ALLOW_UNSIGNED_UPDATE=1 to bypass.\n",
                .{asset_name},
            );
            return .unverifiable;
        } else {
            try writer.writeAll("Warning: checksum entry missing, proceeding due to ZCODE_ALLOW_UNSIGNED_UPDATE=1.\n");
        }
    } else if (!allow_unsigned_update) {
        std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
        try writer.writeAll(
            "Release checksum manifest is missing. Update aborted.\nSet ZCODE_ALLOW_UNSIGNED_UPDATE=1 to bypass.\n",
        );
        return .unverifiable;
    } else {
        try writer.writeAll("Warning: no checksum manifest found, proceeding due to ZCODE_ALLOW_UNSIGNED_UPDATE=1.\n");
    }

    // Cosign signature verification on top of the checksum. The checksum
    // ships beside the binary, so it says nothing about origin; the Sigstore
    // bundle binds the bytes to zcode's release workflow AND to the tag
    // `v<remote_version>`, which is what makes the version shown above, the
    // downgrade refusal and the pin trustworthy.
    const identity = try expectedSigningIdentity(allocator, remote_version);
    defer allocator.free(identity);
    const sig = verifyCosignSignature(allocator, writer, release_info.asset_url, update_path, identity) catch SignatureCheck{ .result = .signature_missing };
    switch (sig.result) {
        .verified => {},
        .mismatch => {
            std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
            try writer.print(
                "Signature verification FAILED: the download is not the v{s} release signed by\n  {s}\nUpdate aborted.\n",
                .{ remote_version, identity },
            );
            if (sig.detail.len > 0) try writer.print("  cosign: {s}\n", .{sig.detail});
            return .verification_failed;
        },
        .tool_missing, .tool_too_old, .signature_missing, .verifier_unavailable => {
            if (require_signature) {
                std.Io.Dir.cwd().deleteFile(rt.io, update_path) catch {};
                try writer.writeAll(signatureUnverifiedAbortMessage(sig.result));
                if (sig.detail.len > 0) try writer.print("  cosign: {s}\n", .{sig.detail});
                return .unverifiable;
            }
            try writer.writeAll(
                "Warning: cosign signature NOT verified; installing on the checksum alone, which is published from the same release as the binary and so proves nothing about its origin. Proceeding because ZCODE_ALLOW_UNSIGNED_UPDATE=1.\n",
            );
        },
    }

    const chmod_args = [_][]const u8{ "chmod", "+x", update_path };
    _ = std.process.run(allocator, rt.io, .{
        .argv = &chmod_args,
        .stdout_limit = .limited(256),
        .stderr_limit = .limited(256),
    }) catch {};

    std.Io.Dir.renameAbsolute(update_path, exe_path, rt.io) catch |err| {
        try writer.print("Failed to replace binary: {s}. The update was downloaded to {s}.\n", .{ @errorName(err), update_path });
        return .install_failed;
    };

    try writer.print("Updated to v{s}. Restart zcode to use the new version.\n", .{remote_version});
    return .updated;
}

/// What to do once the remote version is known.
const Plan = enum { install, up_to_date, local_newer, blocked_by_pin, downgrade };

/// Pure decision, so the ordering rules are testable without a network:
///   - same version: nothing to do;
///   - remote older: nothing to do, unless the user or admin explicitly set
///     ZCODE_UPDATE_ALLOW_DOWNGRADE=1;
///   - remote above the pin: blocked;
///   - otherwise install.
/// Callers have already checked that `remote` and `pinned` are strict
/// release versions.
fn planUpdate(current: []const u8, remote: []const u8, pinned: ?[]const u8, allow_downgrade: bool) Plan {
    var downgrade = false;
    switch (compareVersions(current, remote)) {
        .eq => return .up_to_date,
        .gt => {
            if (!allow_downgrade) return .local_newer;
            downgrade = true;
        },
        .lt => {},
    }
    if (pinned) |pin| {
        if (compareVersions(remote, pin) == .gt) return .blocked_by_pin;
    }
    return if (downgrade) .downgrade else .install;
}

/// True for `MAJOR.MINOR.PATCH` with an optional `-prerelease`, and nothing
/// else: no `v` prefix, no build metadata, no characters outside the semver
/// alphabet. The value is spliced into the signing identity the download has
/// to verify against, so it must not be able to carry anything but a version.
fn isStrictReleaseVersion(version: []const u8) bool {
    if (version.len == 0 or version.len > 64) return false;
    for (version) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-')) return false;
    }
    const parsed = std.SemanticVersion.parse(version) catch return false;
    return parsed.build == null;
}

/// The Fulcio SAN a genuine `v<version>` release is signed with.
fn expectedSigningIdentity(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ release_identity_prefix, version });
}

/// The abort text for an update that could not be verified, naming the
/// actual blocker so the operator knows whether to install cosign or to
/// chase a release that shipped without signature assets.
fn signatureUnverifiedAbortMessage(result: SignatureResult) []const u8 {
    return switch (result) {
        .tool_missing =>
        \\cosign is not installed, so this update cannot be verified. Update aborted.
        \\  - Install cosign 2.4 or newer (https://github.com/sigstore/cosign) and re-run `zcode update`.
        \\  - The release SHA256SUMS alone is not authenticity: it ships from the same
        \\    release as the binary, so it cannot attest where the binary came from.
        \\  - To install unverified anyway: ZCODE_ALLOW_UNSIGNED_UPDATE=1 zcode update
        \\
        ,
        .tool_too_old =>
        \\The installed cosign is older than 2.4 and cannot read the release's Sigstore
        \\bundle, so this update cannot be verified. Update aborted.
        \\  - Upgrade cosign (https://github.com/sigstore/cosign) and re-run `zcode update`.
        \\  - To install unverified anyway: ZCODE_ALLOW_UNSIGNED_UPDATE=1 zcode update
        \\
        ,
        .verifier_unavailable =>
        \\cosign could not load the Sigstore trust root (no network to its TUF mirror?),
        \\so this update cannot be verified. Update aborted.
        \\  - Re-run `zcode update` with access to tuf-repo-cdn.sigstore.dev, or verify the
        \\    download by hand as docs/security/VERIFY_RELEASE.md describes.
        \\  - To install unverified anyway: ZCODE_ALLOW_UNSIGNED_UPDATE=1 zcode update
        \\
        ,
        else =>
        \\No cosign signature was found for this release, so the download cannot be
        \\verified. Update aborted.
        \\  - The release may be missing its .sigstore.json bundle asset.
        \\  - To install unverified anyway: ZCODE_ALLOW_UNSIGNED_UPDATE=1 zcode update
        \\
        ,
    };
}

/// Whether the cosign signature must verify before the binary is
/// replaced. Fail closed: the answer is yes unless somebody opts out
/// explicitly.
fn requireSignaturePolicy(cfg_opt: ?*const config_mod.Config) bool {
    return requireSignaturePolicyWith(
        cfg_opt,
        envFlag("ZCODE_UPDATE_REQUIRE_SIGNATURE"),
        envFlag("ZCODE_ALLOW_UNSIGNED_UPDATE"),
    );
}

/// Precedence:
///   1. `update_require_signature = true` (config or managed policy) --
///      always enforce; ZCODE_ALLOW_UNSIGNED_UPDATE is ignored.
///   2. `ZCODE_UPDATE_REQUIRE_SIGNATURE` -- enforce.
///   3. `ZCODE_ALLOW_UNSIGNED_UPDATE=1` -- the one documented escape hatch,
///      which prints a warning naming what was not verified.
///   4. Otherwise: enforce.
///
/// `update_require_signature = false` is the key's default and means "not
/// forced", never "disabled". A managed lock of `false` used to turn
/// verification off fleet-wide, and `zcode config show` prints
/// `update_require_signature = false` on every default install, so copying
/// that output into managed config silently disabled signature checks.
fn requireSignaturePolicyWith(cfg_opt: ?*const config_mod.Config, env_require: bool, env_allow_unsigned: bool) bool {
    if (cfg_opt) |cfg| {
        if (cfg.update_require_signature) return true;
    }
    if (env_require) return true;
    if (env_allow_unsigned) return false;
    return true;
}

/// Outcome of signature verification.
///
/// `tool_missing` and `signature_missing` used to collapse into one
/// `missing` value, so "cosign is not installed on this machine" (the
/// normal state on a developer laptop) was indistinguishable from "this
/// release has no signature" -- and both silently degraded to a
/// checksum-only install. They are separate now so the message can tell
/// the operator exactly what to do.
const SignatureResult = enum { verified, mismatch, tool_missing, tool_too_old, signature_missing, verifier_unavailable };

const SignatureCheck = struct {
    result: SignatureResult,
    /// The last line cosign printed, for the abort message. Points into a
    /// static buffer; empty when there is nothing worth showing.
    detail: []const u8 = "",
};

const CosignVersion = struct { major: u32, minor: u32 };

var cosign_detail_buf: [512]u8 = undefined;

fn verifyCosignSignature(
    allocator: std.mem.Allocator,
    writer: anytype,
    asset_url: []const u8,
    artifact_path: []const u8,
    identity: []const u8,
) !SignatureCheck {
    if (!isHttpsUrl(asset_url)) return .{ .result = .signature_missing };

    // `cosign version --json`, not `cosign --version`: cosign has no
    // `--version` flag (v2 and v3 both answer "unknown flag"), so the old
    // probe reported every installed cosign as missing and no update ever
    // reached verification.
    const probe = std.process.run(allocator, rt.io, .{
        .argv = &[_][]const u8{ "cosign", "version", "--json" },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return .{ .result = .tool_missing };
    defer allocator.free(probe.stdout);
    defer allocator.free(probe.stderr);
    switch (probe.term) {
        .exited => |code| if (code != 0) return .{ .result = .tool_missing },
        else => return .{ .result = .tool_missing },
    }
    const cosign_version = parseCosignVersion(probe.stdout) orelse return .{ .result = .tool_too_old };
    if (!cosignCanReadBundles(cosign_version)) return .{ .result = .tool_too_old };

    const bundle_url = try std.fmt.allocPrint(allocator, "{s}" ++ signature_bundle_suffix, .{asset_url});
    defer allocator.free(bundle_url);
    const bundle_path = try std.fmt.allocPrint(allocator, "{s}" ++ signature_bundle_suffix, .{artifact_path});
    defer allocator.free(bundle_path);
    defer std.Io.Dir.cwd().deleteFile(rt.io, bundle_path) catch {};

    downloadViaCurl(allocator, bundle_url, bundle_path) catch return .{ .result = .signature_missing };

    try writer.writeAll("Verifying Sigstore bundle...\n");
    var argv_buf: [12][]const u8 = undefined;
    const argv = cosignVerifyArgv(&argv_buf, cosign_version, bundle_path, identity, artifact_path);
    const verify = std.process.run(allocator, rt.io, .{
        .argv = argv,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return .{ .result = .tool_missing };
    defer allocator.free(verify.stdout);
    defer allocator.free(verify.stderr);

    switch (verify.term) {
        .exited => |code| if (code == 0) {
            try writer.print("Sigstore bundle verified: signed by {s}\n", .{identity});
            return .{ .result = .verified };
        },
        else => {},
    }
    const detail = lastLine(verify.stderr);
    const n = @min(detail.len, cosign_detail_buf.len);
    @memcpy(cosign_detail_buf[0..n], detail[0..n]);
    return .{ .result = classifyCosignFailure(verify.stderr), .detail = cosign_detail_buf[0..n] };
}

/// `cosign verify-blob` for a standard Sigstore bundle, bound to the exact
/// release identity. cosign 2.4-2.x needs `--new-bundle-format` to read the
/// bundle; 3.x reads it by default and only warns that the flag is deprecated,
/// so the flag is passed to 2.x alone.
fn cosignVerifyArgv(
    buf: *[12][]const u8,
    version: CosignVersion,
    bundle_path: []const u8,
    identity: []const u8,
    artifact_path: []const u8,
) []const []const u8 {
    var n: usize = 0;
    for ([_][]const u8{ "cosign", "verify-blob" }) |a| {
        buf[n] = a;
        n += 1;
    }
    if (version.major < 3) {
        buf[n] = "--new-bundle-format";
        n += 1;
    }
    for ([_][]const u8{
        "--bundle",                  bundle_path,
        "--certificate-identity",    identity,
        "--certificate-oidc-issuer", cosign_oidc_issuer,
        artifact_path,
    }) |a| {
        buf[n] = a;
        n += 1;
    }
    return buf[0..n];
}

fn cosignCanReadBundles(v: CosignVersion) bool {
    return v.major > min_cosign_major or (v.major == min_cosign_major and v.minor >= min_cosign_minor);
}

/// Major/minor from `cosign version --json` (`"gitVersion": "v3.1.7"`).
fn parseCosignVersion(json_text: []const u8) ?CosignVersion {
    const key = "\"gitVersion\"";
    const at = std.mem.indexOf(u8, json_text, key) orelse return null;
    var rest = json_text[at + key.len ..];
    const open = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    rest = rest[open + 1 ..];
    if (rest.len > 0 and rest[0] == 'v') rest = rest[1..];
    var it = std.mem.splitScalar(u8, rest, '.');
    const major = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const minor_raw = it.next() orelse return null;
    var end: usize = 0;
    while (end < minor_raw.len and std.ascii.isDigit(minor_raw[end])) end += 1;
    const minor = std.fmt.parseInt(u32, minor_raw[0..end], 10) catch return null;
    return .{ .major = major, .minor = minor };
}

/// A cosign failure that is about reaching the Sigstore trust root (TUF) or
/// the network is not evidence of tampering; everything else is.
fn classifyCosignFailure(stderr: []const u8) SignatureResult {
    // An identity mismatch quotes the certificate's own names, which whoever
    // signed the file chose: no word in them may excuse it.
    for ([_][]const u8{ "expected SAN", "expected identities", "certificate identity", "no matching signatures" }) |m| {
        if (parse_helpers.containsIgnoreCase(stderr, m)) return .mismatch;
    }
    const markers = [_][]const u8{ "tuf", "dial tcp", "no such host", "connection refused", "i/o timeout", "tls handshake timeout" };
    for (markers) |m| {
        if (parse_helpers.containsIgnoreCase(stderr, m)) return .verifier_unavailable;
    }
    return .mismatch;
}

fn lastLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const nl = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
    return trimmed[nl + 1 ..];
}

fn downloadViaCurl(allocator: std.mem.Allocator, url: []const u8, output_path: []const u8) !void {
    if (!isHttpsUrl(url)) return error.NonHttpsUpdateUrl;
    // Defense-in-depth: also gate on the central egress policy.
    // The signature/cert URLs come from the manifest (already
    // gated), but a compromised manifest pointing them at a
    // link-local target would otherwise pass isHttpsUrl and let
    // zcode hit cloud metadata via the cosign-fetch path.
    switch (egress.checkUrl(allocator, url, .{})) {
        .allow => {},
        .deny_scheme, .deny_ssrf, .deny_allowlist, .deny_denylist => return error.NonHttpsUpdateUrl,
    }
    // Bound the curl. Cosign sig/cert artifacts are tiny (a few KB)
    // so 60s total is plenty; without a cap, a hung mirror would
    // block the whole update flow. Redirects as for the asset download.
    const got = redirects.curlGet(allocator, url, .{ .max_time = "60", .output_path = output_path }, null) catch
        return error.DownloadFailed;
    allocator.free(got.body);
}

fn pinnedUpdateVersion(cfg_opt: ?*const config_mod.Config) ?[]const u8 {
    if (cfg_opt) |cfg| {
        if (cfg.update_pinned_version.len > 0) return trimVersionPrefix(cfg.update_pinned_version);
        if (cfg.isManagedLocked("update_pinned_version")) return null;
    }
    const raw = @import("core/env.zig").getenv("ZCODE_UPDATE_PINNED_VERSION") orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    return trimVersionPrefix(trimmed);
}

/// The operator's mirror, if one is configured.
fn manifestOverride() ?[]const u8 {
    const value = @import("core/env.zig").getenv("ZCODE_UPDATE_MANIFEST_URL") orelse return null;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

/// Fetches a URL's body. A seam so the source-selection rules can be tested
/// without a network; production uses curl.
const Fetcher = struct {
    ctx: ?*anyopaque = null,
    fetchFn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8, max_bytes: usize, accept: ?[]const u8) anyerror![]u8,

    fn fetch(self: Fetcher, allocator: std.mem.Allocator, url: []const u8, max_bytes: usize, accept: ?[]const u8) ![]u8 {
        return self.fetchFn(self.ctx, allocator, url, max_bytes, accept);
    }
};

const curl_fetcher: Fetcher = .{ .fetchFn = curlFetch };

fn curlFetch(_: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8, max_bytes: usize, accept: ?[]const u8) anyerror![]u8 {
    return fetchUrlViaCurlWithAccept(allocator, url, max_bytes, accept);
}

/// Where release information comes from:
///   - `mirror_url` set (ZCODE_UPDATE_MANIFEST_URL): that manifest and
///     NOTHING else. A failing mirror is an error, never a reason to ask
///     public GitHub, which would break staged rollouts and reach a host the
///     operator routed away from.
///   - otherwise: the public `latest/download/update.json`, then the GitHub
///     releases API.
fn fetchPreferredReleaseInfo(allocator: std.mem.Allocator, asset_name: []const u8, mirror_url: ?[]const u8, fetcher: Fetcher) !ReleaseInfo {
    if (mirror_url) |url| {
        // Only accept https:// overrides. An attacker who can set an
        // env var in the operator's shell could otherwise point zcode
        // at http://evil/manifest.json and substitute both the manifest
        // and the binary it describes.
        if (!isHttpsUrl(url)) return error.NonHttpsUpdateUrl;
        var info = try fetchReleaseInfoFromManifest(allocator, url, asset_name, fetcher);
        info.source = .mirror;
        return info;
    }

    if (fetchReleaseInfoFromManifest(allocator, default_update_manifest_url, asset_name, fetcher)) |release_info| {
        return release_info;
    } else |_| {}

    return fetchReleaseInfoFromGithubApi(allocator, asset_name, fetcher);
}

fn fetchReleaseInfoFromManifest(allocator: std.mem.Allocator, manifest_url: []const u8, asset_name: []const u8, fetcher: Fetcher) !ReleaseInfo {
    const manifest_json = try fetcher.fetch(allocator, manifest_url, 512 * 1024, null);
    defer allocator.free(manifest_json);
    return parseReleaseInfoFromManifestJson(allocator, manifest_json, asset_name);
}

fn fetchReleaseInfoFromGithubApi(allocator: std.mem.Allocator, asset_name: []const u8, fetcher: Fetcher) !ReleaseInfo {
    const release_json = try fetcher.fetch(allocator, default_release_api_url, 256 * 1024, "application/vnd.github+json");
    defer allocator.free(release_json);
    return parseReleaseInfoFromGithubApiJson(allocator, release_json, asset_name);
}

fn parseReleaseInfoFromManifestJson(allocator: std.mem.Allocator, manifest_json: []const u8, asset_name: []const u8) !ReleaseInfo {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, manifest_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidReleaseManifest;

    const version = try allocator.dupe(u8, trimVersionPrefix(getObjectString(parsed.value.object, "version") orelse return error.InvalidReleaseManifest));
    errdefer allocator.free(version);

    const checksums_url = if (getObjectString(parsed.value.object, "checksums_url")) |value|
        try allocator.dupe(u8, value)
    else
        null;
    errdefer if (checksums_url) |value| allocator.free(value);

    const assets_value = parsed.value.object.get("assets") orelse return error.InvalidReleaseManifest;
    if (assets_value != .array) return error.InvalidReleaseManifest;

    for (assets_value.array.items) |asset| {
        if (asset != .object) continue;
        const name = getObjectString(asset.object, "name") orelse continue;
        if (!std.mem.eql(u8, name, asset_name)) continue;

        const url = getObjectString(asset.object, "url") orelse continue;
        const sha256 = getObjectString(asset.object, "sha256");
        const asset_url = try allocator.dupe(u8, url);
        errdefer allocator.free(asset_url);
        const checksum = if (sha256) |value| try allocator.dupe(u8, value) else null;
        return .{
            .version = version,
            .asset_url = asset_url,
            .checksum = checksum,
            .checksum_manifest_url = checksums_url,
            .source = .manifest,
        };
    }

    // `version` and `checksums_url` are released by the errdefers above.
    // They used to be freed here as well, so a manifest with no asset for
    // this platform double-freed and crashed `zcode update` instead of
    // reporting it.
    return error.AssetNotFound;
}

fn parseReleaseInfoFromGithubApiJson(allocator: std.mem.Allocator, release_json: []const u8, asset_name: []const u8) !ReleaseInfo {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, release_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidReleaseManifest;

    const version = try allocator.dupe(u8, trimVersionPrefix(getObjectString(parsed.value.object, "tag_name") orelse return error.InvalidReleaseManifest));
    errdefer allocator.free(version);

    const assets = parsed.value.object.get("assets") orelse return error.InvalidReleaseManifest;
    if (assets != .array) return error.InvalidReleaseManifest;

    var asset_url: ?[]u8 = null;
    errdefer if (asset_url) |value| allocator.free(value);
    var checksum_manifest_url: ?[]u8 = null;
    errdefer if (checksum_manifest_url) |value| allocator.free(value);

    for (assets.array.items) |asset| {
        if (asset != .object) continue;
        const name = getObjectString(asset.object, "name") orelse continue;
        const url = getObjectString(asset.object, "browser_download_url") orelse continue;

        // First match wins; a second asset of the same name would otherwise
        // overwrite (and leak) the first URL.
        if (asset_url == null and std.mem.eql(u8, name, asset_name)) {
            asset_url = try allocator.dupe(u8, url);
        } else if (checksum_manifest_url == null and looksLikeChecksumManifest(name)) {
            checksum_manifest_url = try allocator.dupe(u8, url);
        }
    }

    // No explicit frees: the errdefers above own `version` and
    // `checksum_manifest_url` on this path (freeing them here too was a
    // double free when the release lacked this platform's asset).
    const chosen_url = asset_url orelse return error.AssetNotFound;

    return .{
        .version = version,
        .asset_url = chosen_url,
        .checksum = null,
        .checksum_manifest_url = checksum_manifest_url,
        .source = .github_api,
    };
}

/// Return true if `url` is absolute and uses https:// (loopback exempted so
/// automated tests can point at a local test server).
///
/// The loopback exemption used to be a prefix match, so
/// `http://localhost.evil.com/zcode.tar.gz` and
/// `http://127.0.0.1.evil.com/update.json` were both accepted: a
/// `ZCODE_UPDATE_MANIFEST_URL` override -- or a compromised manifest naming
/// such an asset URL -- downgraded the whole update flow (manifest AND
/// binary, whose checksum comes from that same manifest) to cleartext against
/// an attacker-controlled host. Parse the authority and compare the host
/// exactly, matching `egress.zig`'s rule for plaintext schemes.
fn isHttpsUrl(url: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return true;
    if (!std.ascii.startsWithIgnoreCase(url, "http://")) return false;
    const host = ssrf_guard.extractHost(url) orelse return false;
    return hostIsLoopback(host);
}

/// Exact loopback-host test. Mirrors the identically-named private helper in
/// `core/egress.zig`; `localhost.evil.com` and `127.0.0.1@evil.com` both fail
/// here where a prefix match let them through.
fn hostIsLoopback(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.Io.net.IpAddress.parse(host, 0)) |addr| {
        switch (addr) {
            .ip4 => |ip4| return ip4.bytes[0] == 127,
            .ip6 => |ip6| return std.mem.eql(u8, &ip6.bytes, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }),
        }
    } else |_| {}
    return false;
}

fn fetchUrlViaCurl(allocator: std.mem.Allocator, url: []const u8, max_output_bytes: usize) ![]u8 {
    return fetchUrlViaCurlWithAccept(allocator, url, max_output_bytes, null);
}

fn fetchUrlViaCurlWithAccept(allocator: std.mem.Allocator, url: []const u8, max_output_bytes: usize, accept_header: ?[]const u8) ![]u8 {
    // Refuse to fetch anything that isn't HTTPS. The manifest and asset
    // checksum flow relies on transport integrity; downgrading to HTTP
    // lets a MITM swap both the manifest and the binary. Localhost is
    // exempted for automated tests.
    if (!isHttpsUrl(url)) return error.NonHttpsUpdateUrl;
    // Also gate on the central egress policy so SSRF targets are
    // refused even when ZCODE_UPDATE_MANIFEST_URL is operator-set.
    // Without this, an env override pointing at
    // https://169.254.169.254/latest/meta-data/iam/... would pass
    // the scheme check and let zcode fetch cloud-metadata through
    // the updater path.
    switch (egress.checkUrl(allocator, url, .{})) {
        .allow => {},
        .deny_scheme, .deny_ssrf, .deny_allowlist, .deny_denylist => return error.NonHttpsUpdateUrl,
    }

    var accept_owned: ?[]u8 = null;
    defer if (accept_owned) |a| allocator.free(a);
    if (accept_header) |header| accept_owned = try std.fmt.allocPrint(allocator, "Accept: {s}", .{header});
    const headers: []const []const u8 = if (accept_owned) |a| &.{a} else &.{};

    // Manifest / GitHub API / checksum-manifest fetches: small JSON
    // bodies, so 30s total is generous. Without --max-time a hung
    // GitHub mirror or DNS-poisoned manifest URL blocks the whole
    // update-check at startup. Redirects as for the asset download: the
    // `releases/latest/download/update.json` manifest URL is itself a
    // redirect to a GitHub storage host.
    const got = redirects.curlGet(allocator, url, .{
        .headers = headers,
        .max_time = "30",
        .stdout_limit = max_output_bytes,
    }, null) catch return error.UpdateFetchFailed;
    return got.body;
}

/// Say why a release download stopped at a redirect, and -- for the case an
/// enterprise allowlist will hit -- what to add.
fn writeRedirectRefusal(writer: anytype, refusal: *const redirects.RefusalReport) !void {
    try writer.print("Download stopped at a redirect to {s}: {s}.\n", .{ refusal.targetHost(), refusal.describe() });
    if (refusal.reason == .egress and refusal.decision == .deny_allowlist) {
        try writer.writeAll(
            "GitHub serves release assets from its storage hosts (release-assets.githubusercontent.com,\n" ++
                "objects.githubusercontent.com). To let `zcode update` download them under an egress\n" ++
                "allowlist, add `*.githubusercontent.com` (or those two hosts) next to `github.com`.\n",
        );
    }
}

fn trimVersionPrefix(version: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, version, "v")) version[1..] else version;
}

fn getObjectString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn looksLikeChecksumManifest(name: []const u8) bool {
    return parse_helpers.containsIgnoreCase(name, "sha256") or
        parse_helpers.containsIgnoreCase(name, "checksum");
}

fn extractChecksumForAsset(allocator: std.mem.Allocator, manifest: []const u8, asset_name: []const u8) !?[]u8 {
    var lines = std.mem.splitScalar(u8, manifest, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        if (std.mem.startsWith(u8, line, "SHA256(") and std.mem.indexOf(u8, line, ")=") != null) {
            const close_idx = std.mem.indexOf(u8, line, ")=").?;
            const file_name = std.mem.trim(u8, line["SHA256(".len..close_idx], " \t");
            const hash = std.mem.trim(u8, line[close_idx + 2 ..], " \t");
            if (std.mem.eql(u8, file_name, asset_name) and isHexLen(hash, 64)) {
                return @as(?[]u8, try allocator.dupe(u8, hash));
            }
            continue;
        }

        var tok = std.mem.tokenizeAny(u8, line, " \t");
        const hash = tok.next() orelse continue;
        var file_name = tok.next() orelse continue;
        if (file_name.len > 0 and file_name[0] == '*') file_name = file_name[1..];
        if (std.mem.eql(u8, file_name, asset_name) and isHexLen(hash, 64)) {
            return @as(?[]u8, try allocator.dupe(u8, hash));
        }
    }

    return null;
}

fn isHexLen(value: []const u8, expected_len: usize) bool {
    if (value.len != expected_len) return false;
    for (value) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

fn sha256FileHex(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(256 * 1024 * 1024));
    defer allocator.free(data);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const alphabet = "0123456789abcdef";
    const out = try allocator.alloc(u8, digest.len * 2);
    errdefer allocator.free(out);
    for (digest, 0..) |b, idx| {
        out[idx * 2] = alphabet[@as(usize, b >> 4)];
        out[idx * 2 + 1] = alphabet[@as(usize, b & 0x0f)];
    }
    return out;
}

fn envFlag(name: []const u8) bool {
    const ptr = @import("core/env.zig").getenv(name) orelse return false;
    const value = std.mem.trim(u8, ptr, " \t\r\n");
    return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true") or std.ascii.eqlIgnoreCase(value, "yes");
}

fn compareVersions(a: []const u8, b: []const u8) std.math.Order {
    const parsed_a = std.SemanticVersion.parse(a) catch return std.mem.order(u8, a, b);
    const parsed_b = std.SemanticVersion.parse(b) catch return std.mem.order(u8, a, b);
    return parsed_a.order(parsed_b);
}

const testing = std.testing;

test "compareVersions handles semver ordering" {
    try testing.expect(compareVersions("0.5.0", "0.5.0") == .eq);
    try testing.expect(compareVersions("0.5.1", "0.5.0") == .gt);
    try testing.expect(compareVersions("0.4.17", "0.5.0") == .lt);
}

test "isHttpsUrl accepts https and real loopback only" {
    try testing.expect(isHttpsUrl("https://github.com/Softorize/zcode/releases/latest/download/update.json"));
    try testing.expect(isHttpsUrl("http://127.0.0.1:8123/update.json"));
    try testing.expect(isHttpsUrl("http://localhost:8123/update.json"));
    try testing.expect(isHttpsUrl("http://[::1]:8123/update.json"));
    try testing.expect(!isHttpsUrl("http://example.test/update.json"));
    try testing.expect(!isHttpsUrl("update.json"));
}

test "isHttpsUrl rejects loopback-looking hostnames" {
    // These passed the old prefix match and downgraded the update flow to
    // cleartext against an attacker-controlled host.
    try testing.expect(!isHttpsUrl("http://localhost.evil.com/update.json"));
    try testing.expect(!isHttpsUrl("http://127.0.0.1.evil.com/zcode-linux-x86_64"));
    try testing.expect(!isHttpsUrl("http://localhost-evil.com/update.json"));
    try testing.expect(!isHttpsUrl("http://127.0.0.1@evil.com/update.json"));
}

test "parse manifest release info prefers inline asset checksum" {
    const raw =
        \\{
        \\  "version": "v1.2.3",
        \\  "checksums_url": "https://example.test/SHA256SUMS",
        \\  "assets": [
        \\    {
        \\      "name": "zcode-linux-x86_64",
        \\      "url": "https://example.test/zcode-linux-x86_64",
        \\      "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        \\    }
        \\  ]
        \\}
    ;

    var parsed = try parseReleaseInfoFromManifestJson(testing.allocator, raw, "zcode-linux-x86_64");
    defer parsed.deinit(testing.allocator);

    try testing.expectEqualStrings("1.2.3", parsed.version);
    try testing.expectEqualStrings("https://example.test/zcode-linux-x86_64", parsed.asset_url);
    try testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", parsed.checksum.?);
    try testing.expectEqualStrings("https://example.test/SHA256SUMS", parsed.checksum_manifest_url.?);
    try testing.expect(parsed.source == .manifest);
}

test "parse github api release info finds checksum manifest fallback" {
    const raw =
        \\{
        \\  "tag_name": "v2.0.0",
        \\  "assets": [
        \\    {
        \\      "name": "zcode-linux-x86_64",
        \\      "browser_download_url": "https://example.test/zcode-linux-x86_64"
        \\    },
        \\    {
        \\      "name": "SHA256SUMS",
        \\      "browser_download_url": "https://example.test/SHA256SUMS"
        \\    }
        \\  ]
        \\}
    ;

    var parsed = try parseReleaseInfoFromGithubApiJson(testing.allocator, raw, "zcode-linux-x86_64");
    defer parsed.deinit(testing.allocator);

    try testing.expectEqualStrings("2.0.0", parsed.version);
    try testing.expectEqualStrings("https://example.test/zcode-linux-x86_64", parsed.asset_url);
    try testing.expect(parsed.checksum == null);
    try testing.expectEqualStrings("https://example.test/SHA256SUMS", parsed.checksum_manifest_url.?);
    try testing.expect(parsed.source == .github_api);
}

test "a manifest without this platform's asset reports it instead of double-freeing" {
    // Regression (OPS-17): version/checksums_url were freed explicitly AND by
    // their errdefers, so testing.allocator panicked with a double free.
    const raw =
        \\{
        \\  "version": "1.2.3",
        \\  "checksums_url": "https://example.test/SHA256SUMS",
        \\  "assets": [
        \\    { "name": "zcode-linux-x86_64", "url": "https://example.test/zcode-linux-x86_64", "sha256": "aa" }
        \\  ]
        \\}
    ;
    try testing.expectError(error.AssetNotFound, parseReleaseInfoFromManifestJson(testing.allocator, raw, "zcode-macos-aarch64"));
    // Without checksums_url too (the other errdefer arm).
    const bare =
        \\{ "version": "1.2.3", "assets": [] }
    ;
    try testing.expectError(error.AssetNotFound, parseReleaseInfoFromManifestJson(testing.allocator, bare, "zcode-macos-aarch64"));
}

test "a GitHub release without this platform's asset reports it instead of double-freeing" {
    // Regression (OPS-17), GitHub API path: version and the checksum
    // manifest URL were freed twice.
    const raw =
        \\{
        \\  "tag_name": "v2.0.0",
        \\  "assets": [
        \\    { "name": "zcode-linux-x86_64", "browser_download_url": "https://example.test/zcode-linux-x86_64" },
        \\    { "name": "SHA256SUMS", "browser_download_url": "https://example.test/SHA256SUMS" }
        \\  ]
        \\}
    ;
    try testing.expectError(error.AssetNotFound, parseReleaseInfoFromGithubApiJson(testing.allocator, raw, "zcode-macos-aarch64"));
}

test "a GitHub release listing the asset twice keeps the first URL without leaking" {
    const raw =
        \\{
        \\  "tag_name": "v2.0.0",
        \\  "assets": [
        \\    { "name": "zcode-linux-x86_64", "browser_download_url": "https://example.test/first" },
        \\    { "name": "zcode-linux-x86_64", "browser_download_url": "https://example.test/second" }
        \\  ]
        \\}
    ;
    var parsed = try parseReleaseInfoFromGithubApiJson(testing.allocator, raw, "zcode-linux-x86_64");
    defer parsed.deinit(testing.allocator);
    try testing.expectEqualStrings("https://example.test/first", parsed.asset_url);
}

test "signature verification is required on a default install" {
    // Regression: requireSignaturePolicy returned true only when
    // `update_require_signature` or ZCODE_UPDATE_REQUIRE_SIGNATURE was
    // set, i.e. never on a default install, so `zcode update` replaced
    // the running binary on the strength of a checksum published from
    // the same release as the binary itself.
    try testing.expect(requireSignaturePolicyWith(null, false, false));

    // An unset config is still enforce-by-default: the config key is a
    // bool with no "unset" state, so only the documented env escape hatch
    // can turn enforcement off.
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    try testing.expect(!cfg.update_require_signature);
    try testing.expect(requireSignaturePolicyWith(&cfg, false, false));
    try testing.expect(!requireSignaturePolicyWith(&cfg, false, true));

    cfg.update_require_signature = true;
    try testing.expect(requireSignaturePolicyWith(&cfg, false, false));
    // `true` closes the escape hatch.
    try testing.expect(requireSignaturePolicyWith(&cfg, false, true));
}

test "a managed update_require_signature = false does not disable verification" {
    // Regression (DOCS-23): a managed lock of `false` returned "not
    // required", so copying `zcode config show` output (which prints the
    // default `false`) into managed.toml switched signature checks off for
    // the whole fleet without a word.
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    try cfg.setOwnedString(allocator, &cfg.managed_locked_keys, "update_require_signature");
    try testing.expect(cfg.isManagedLocked("update_require_signature"));
    try testing.expect(!cfg.update_require_signature);
    try testing.expect(requireSignaturePolicyWith(&cfg, false, false));
}

test "an unverifiable update names the actual blocker" {
    // `missing` used to mean both "cosign is not installed" and "this
    // release has no signature", and both degraded to a checksum-only
    // install with the same warning.
    const tool = signatureUnverifiedAbortMessage(.tool_missing);
    try testing.expect(std.mem.indexOf(u8, tool, "cosign is not installed") != null);
    const unsigned = signatureUnverifiedAbortMessage(.signature_missing);
    try testing.expect(std.mem.indexOf(u8, unsigned, "No cosign signature") != null);
    const old = signatureUnverifiedAbortMessage(.tool_too_old);
    try testing.expect(std.mem.indexOf(u8, old, "older than 2.4") != null);
    const offline = signatureUnverifiedAbortMessage(.verifier_unavailable);
    try testing.expect(std.mem.indexOf(u8, offline, "trust root") != null);
    // All must point at the single documented escape hatch.
    for ([_][]const u8{ tool, unsigned, old, offline }) |msg| {
        try testing.expect(std.mem.indexOf(u8, msg, "ZCODE_ALLOW_UNSIGNED_UPDATE=1") != null);
    }
}

test "cosign verification is bound to the exact release tag" {
    // Regression (SUPPLY-07): the identity was the regexp
    // `release.yml@refs/tags/v.*`, so any release ever signed verified as
    // any other, and a manifest claiming 99.0.0 could install an old binary.
    const allocator = testing.allocator;
    const identity = try expectedSigningIdentity(allocator, "1.2.3");
    defer allocator.free(identity);
    try testing.expectEqualStrings(
        "https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v1.2.3",
        identity,
    );

    var buf: [12][]const u8 = undefined;
    const argv = cosignVerifyArgv(&buf, .{ .major = 3, .minor = 1 }, "/tmp/z.sigstore.json", identity, "/tmp/z");
    var exact_at: ?usize = null;
    for (argv, 0..) |a, i| {
        try testing.expect(!std.mem.eql(u8, a, "--certificate-identity-regexp"));
        try testing.expect(!std.mem.eql(u8, a, "--new-bundle-format"));
        if (std.mem.eql(u8, a, "--certificate-identity")) exact_at = i;
    }
    try testing.expect(exact_at != null);
    try testing.expectEqualStrings(identity, argv[exact_at.? + 1]);
    try testing.expectEqualStrings("/tmp/z", argv[argv.len - 1]);

    // cosign 2.4-2.x cannot read the standard bundle without the flag.
    const argv2 = cosignVerifyArgv(&buf, .{ .major = 2, .minor = 6 }, "/tmp/z.sigstore.json", identity, "/tmp/z");
    var has_flag = false;
    for (argv2) |a| has_flag = has_flag or std.mem.eql(u8, a, "--new-bundle-format");
    try testing.expect(has_flag);
}

test "cosign is probed with the version subcommand and gated at 2.4" {
    // Regression: the probe ran `cosign --version`, which every cosign
    // rejects as an unknown flag, so verification never ran.
    const v3 = parseCosignVersion("{\n  \"gitVersion\": \"v3.1.7\",\n  \"gitCommit\": \"b885\"\n}").?;
    try testing.expectEqual(@as(u32, 3), v3.major);
    try testing.expectEqual(@as(u32, 1), v3.minor);
    try testing.expect(cosignCanReadBundles(v3));
    try testing.expect(cosignCanReadBundles(parseCosignVersion("{\"gitVersion\":\"v2.4.1\"}").?));
    try testing.expect(!cosignCanReadBundles(parseCosignVersion("{\"gitVersion\":\"v2.2.4\"}").?));
    try testing.expect(parseCosignVersion("not json") == null);
}

test "a cosign trust-root failure is not reported as tampering" {
    try testing.expectEqual(SignatureResult.verifier_unavailable, classifyCosignFailure(
        "Error: getting trusted root from TUF: failed to download 10.root.json: dial tcp 127.0.0.1:9: connect: connection refused",
    ));
    try testing.expectEqual(SignatureResult.mismatch, classifyCosignFailure(
        "Error: failed to verify certificate identity: expected SAN value \"...@refs/tags/v99.0.0\", got \"...@refs/tags/v0.12.1\"",
    ));
    try testing.expectEqual(SignatureResult.mismatch, classifyCosignFailure(
        "Error: none of the expected identities matched what was in the certificate, got subjects [https://github.com/evil/tuf/connection refused]",
    ));
}

test "remote release versions must be strict X.Y.Z" {
    try testing.expect(isStrictReleaseVersion("99.0.0"));
    try testing.expect(isStrictReleaseVersion("1.2.3-rc.1"));
    try testing.expect(!isStrictReleaseVersion("vfoo"));
    try testing.expect(!isStrictReleaseVersion("1.0"));
    try testing.expect(!isStrictReleaseVersion("1.2.3+build.5"));
    try testing.expect(!isStrictReleaseVersion("1.2.3 --certificate-identity-regexp=.*"));
    try testing.expect(!isStrictReleaseVersion("1.2.3/../../x"));
    try testing.expect(!isStrictReleaseVersion(""));
}

test "the updater never downgrades or passes a pin without being told to" {
    try testing.expectEqual(Plan.up_to_date, planUpdate("1.2.3", "1.2.3", null, false));
    try testing.expectEqual(Plan.install, planUpdate("1.2.3", "1.3.0", null, false));
    // Older remote: nothing to do unless the downgrade is explicit.
    try testing.expectEqual(Plan.local_newer, planUpdate("1.3.0", "1.2.3", null, false));
    try testing.expectEqual(Plan.downgrade, planUpdate("1.3.0", "1.2.3", null, true));
    // Pin holds the ceiling, for upgrades and explicit downgrades alike.
    try testing.expectEqual(Plan.blocked_by_pin, planUpdate("1.2.3", "1.4.0", "1.3.0", false));
    try testing.expectEqual(Plan.install, planUpdate("1.2.3", "1.3.0", "1.3.0", false));
    try testing.expectEqual(Plan.blocked_by_pin, planUpdate("2.0.0", "1.5.0", "1.4.0", true));
    try testing.expectEqual(Plan.downgrade, planUpdate("2.0.0", "1.4.0", "1.4.0", true));
}

test "every update refusal has its own non-zero exit code" {
    try testing.expectEqual(@as(u8, 0), Outcome.updated.exitCode());
    try testing.expectEqual(@as(u8, 0), Outcome.up_to_date.exitCode());
    var seen: [256]bool = @splat(false);
    inline for (@typeInfo(Outcome).@"enum".field_names) |name| {
        const o = @field(Outcome, name);
        const code = o.exitCode();
        if (o != .updated and o != .up_to_date) {
            // 1 and 2 are zcode's generic runtime and usage errors.
            try testing.expect(code > 2);
            try testing.expect(!seen[code]);
            seen[code] = true;
        }
    }
}

const RecordingFetcher = struct {
    urls: [8][]const u8 = undefined,
    n: usize = 0,

    fn fetchFn(ctx: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8, max_bytes: usize, accept: ?[]const u8) anyerror![]u8 {
        _ = allocator;
        _ = max_bytes;
        _ = accept;
        const self: *RecordingFetcher = @ptrCast(@alignCast(ctx.?));
        if (self.n < self.urls.len) self.urls[self.n] = url;
        self.n += 1;
        return error.UpdateFetchFailed;
    }

    fn fetcher(self: *RecordingFetcher) Fetcher {
        return .{ .ctx = self, .fetchFn = fetchFn };
    }

    fn askedFor(self: *const RecordingFetcher, needle: []const u8) bool {
        for (self.urls[0..@min(self.n, self.urls.len)]) |u| {
            if (std.mem.indexOf(u8, u, needle) != null) return true;
        }
        return false;
    }
};

test "a configured mirror that fails never falls back to public GitHub" {
    // Regression (SUPPLY-12): any manifest error fell through to
    // api.github.com/.../releases/latest, so a staged rollout behind a
    // private mirror jumped to whatever was newest upstream.
    var rec: RecordingFetcher = .{};
    const result = fetchPreferredReleaseInfo(testing.allocator, "zcode-linux-x86_64", "https://mirror.corp.example/zcode/update.json", rec.fetcher());
    try testing.expectError(error.UpdateFetchFailed, result);
    try testing.expectEqual(@as(usize, 1), rec.n);
    try testing.expect(rec.askedFor("mirror.corp.example"));
    try testing.expect(!rec.askedFor("github.com"));

    // With no mirror, the public manifest and then the API are both tried.
    var public: RecordingFetcher = .{};
    try testing.expectError(error.UpdateFetchFailed, fetchPreferredReleaseInfo(testing.allocator, "zcode-linux-x86_64", null, public.fetcher()));
    try testing.expectEqual(@as(usize, 2), public.n);
    try testing.expect(public.askedFor("api.github.com"));

    // A plaintext mirror is refused before anything is fetched.
    var plain: RecordingFetcher = .{};
    try testing.expectError(error.NonHttpsUpdateUrl, fetchPreferredReleaseInfo(testing.allocator, "zcode-linux-x86_64", "http://mirror.corp.example/update.json", plain.fetcher()));
    try testing.expectEqual(@as(usize, 0), plain.n);
}
