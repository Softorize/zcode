const std = @import("std");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const rng = @import("rng.zig");
const clock = @import("clock.zig");
const egress = @import("egress.zig");
const ssrf_guard = @import("ssrf_guard.zig");
const url_host = @import("url_host.zig");
const logger_mod = @import("logger.zig");
const http_common = @import("../providers/common.zig");
const config_mod = @import("config.zig");

/// True when a bearer token may be attached to a request for this URL.
///
/// The token is safe on TLS, or on a plaintext connection that genuinely
/// terminates on this machine. The previous implementation prefix-matched
/// "http://localhost" / "http://127.0.0.1", so `http://localhost.evil.com/`
/// and `http://127.0.0.1.evil.com/` both passed and shipped
/// `Authorization: Bearer <token>` in cleartext to a public host. Parse the
/// authority and compare the host exactly instead -- the same rule
/// `egress.zig` already applies to plaintext schemes (see its
/// "loopback-looking hostnames are not treated as loopback" test).
fn tokenTransportAllowed(control_plane_url: []const u8) bool {
    const scheme = url_host.extractScheme(control_plane_url) orelse return false;
    if (std.mem.eql(u8, scheme, "https")) return true;
    if (!std.mem.eql(u8, scheme, "http")) return false;
    const host = ssrf_guard.extractHost(control_plane_url) orelse return false;
    return hostIsLoopback(host);
}

/// Exact loopback-host test. Mirrors the identically-named private helper in
/// `egress.zig`; the parse-then-compare shape is what makes
/// `localhost.evil.com` (and a `127.0.0.1@evil.com` userinfo smuggle) fail
/// where a prefix match let them through.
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

/// Route a control-plane request through the central egress chokepoint before
/// it is issued. The policy-bundle and managed-settings fetches write the
/// highest-authority config in the product, yet they were the only outbound
/// paths in zcode with no SSRF/allowlist check at all: a `control_plane_url`
/// of `http://169.254.169.254/...`, or any host outside a fleet-configured
/// egress allowlist, was fetched and applied verbatim.
fn ensureEgressAllowed(allocator: std.mem.Allocator, endpoint: []const u8) !void {
    switch (egress.checkUrl(allocator, endpoint, .{})) {
        .allow => {},
        .deny_scheme, .deny_ssrf, .deny_allowlist, .deny_denylist => return error.ControlPlaneEgressDenied,
    }
}

/// Ship one audit entry to the control plane.
///
/// Takes the `logger.Entry` the local write produced rather than the
/// event/payload the caller passed to the logger. That is deliberate and
/// load-bearing:
///
///   - the payload is the redacted one (both redactSecrets and, under
///     privacy mode, the prompt-body redactor run inside AuditLogger.log,
///     so the caller's copy still holds secrets the local line removed);
///   - `ts` is the timestamp of the local line, not a second clock read,
///     so the documented `(ts, event, hmac)` dedupe tuple matches;
///   - `hmac` is forwarded, so an auditor can re-verify the chain after
///     ingest -- which docs/security/AUDIT_LOG.md promises and is the
///     whole point of shipping to a SIEM: the local copy sits on the
///     endpoint an attacker controls.
pub fn syncAuditEntry(
    allocator: std.mem.Allocator,
    control_plane_url: []const u8,
    token: []const u8,
    entry: *const logger_mod.Entry,
) !void {
    if (control_plane_url.len == 0) return;

    const endpoint = try std.fmt.allocPrint(allocator, "{s}/v1/audit/events", .{control_plane_url});
    defer allocator.free(endpoint);

    // Audit sync is best-effort: a policy denial is logged and dropped so a
    // misconfigured control plane cannot break the tool call that emitted it.
    ensureEgressAllowed(allocator, endpoint) catch {
        std.log.warn("control_plane: audit sync blocked by egress policy", .{});
        return;
    };

    var headers = std.array_list.Managed([]const u8).init(allocator);
    defer headers.deinit();

    if (token.len > 0) {
        if (!tokenTransportAllowed(control_plane_url)) {
            std.log.warn("control_plane: refusing to send auth token over insecure connection", .{});
            return;
        }
        const auth = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{token});
        try headers.append(auth);
    }
    defer {
        for (headers.items) |h| allocator.free(h);
    }

    const body = try buildAuditEventBody(allocator, entry);
    defer allocator.free(body);

    const response = http_common.callHttpJson(
        allocator,
        endpoint,
        headers.items,
        body,
        2_000,
    ) catch |err| {
        std.log.warn("control_plane: audit sync failed: {s}", .{@errorName(err)});
        return;
    };
    allocator.free(response);
}

/// The JSON body POSTed to `<control_plane>/v1/audit/events`, built from
/// the written entry. Separated out so the wire contract is testable
/// without a live collector.
fn buildAuditEventBody(allocator: std.mem.Allocator, entry: *const logger_mod.Entry) ![]u8 {
    var body_buf = std_io.StringBuilder.init(allocator);
    defer body_buf.deinit();
    try body_buf.writer().print("{f}", .{std.json.fmt(.{
        .event = entry.event,
        .payload = entry.payload,
        .ts = entry.ts,
        .hmac = entry.hmac,
        // The attribution envelope is part of the HMAC input, so the
        // remote record has to carry it or the ingest cannot recompute
        // the MAC.
        .actor = .{
            .host = entry.actor.host,
            .user = entry.actor.user,
            .pid = entry.actor.pid,
            .version = entry.actor.version,
            .session = entry.actor.session_id,
        },
        // Where the entry sits in the endpoint's chain, and the sealed head
        // right after it. `seq` gaps are dropped deliveries; `prev_hash`
        // not equal to the previous event's `hash` is a re-chained or
        // inserted line; and a later local log that ends before the last
        // `seq` the collector holds was cut on the endpoint.
        .chain = .{
            .day = entry.chain.day,
            .line = entry.chain.line,
            .seq = entry.chain.seq,
            .prev_hash = entry.chain.prev_hash,
            .hash = entry.chain.hash,
            .anchor_mac = entry.chain.anchor_mac,
        },
    }, .{})});
    return allocator.dupe(u8, body_buf.items());
}

/// The two things a control plane hands out. Each has its own endpoint, its
/// own payload key, its own cache file and -- because the kind is part of the
/// signed message -- its own signatures: a signed policy bundle cannot be
/// replayed as a managed-settings bundle or the other way round.
pub const BundleKind = enum {
    policy,
    managed_settings,

    pub fn label(self: BundleKind) []const u8 {
        return switch (self) {
            .policy => "policy",
            .managed_settings => "managed-settings",
        };
    }

    fn endpointPath(self: BundleKind) []const u8 {
        return switch (self) {
            .policy => "/v1/policy/bundle",
            .managed_settings => "/v1/settings/managed",
        };
    }

    /// File name of this kind's cache under `cacheDirFor`.
    pub fn cacheFileName(self: BundleKind) []const u8 {
        return switch (self) {
            .policy => "policy-bundle.json",
            .managed_settings => "managed-settings-bundle.json",
        };
    }

    fn payloadKeys(self: BundleKind) []const []const u8 {
        return switch (self) {
            .policy => &.{ "policy_toml", "policy" },
            .managed_settings => &.{ "managed_toml", "settings_toml", "config_toml" },
        };
    }
};

/// What a verified bundle is allowed to do.
///
///   - `.signed`: the bundle carries an ed25519 signature that verifies against
///     the `control_plane_bundle_pubkey` pinned in MANAGED config, and it has
///     not expired. It speaks with managed authority.
///   - `.unsigned`: no key is pinned. The `sha256` field, when checked, only
///     proves the payload was not truncated in transit -- it comes from the same
///     response it vouches for, so it says nothing about who wrote it. Such a
///     bundle may only add restrictions.
pub const Authority = enum { signed, unsigned };

/// Inputs for one sync. `pubkey` must come from the managed layer only; the
/// caller decides that (see `policy_load.zig` and `config_parse.load`).
pub const Settings = struct {
    url: []const u8,
    token: []const u8,
    verify_hash: bool,
    pubkey: ?[32]u8 = null,
    /// Unix seconds. Injected so expiry is testable.
    now: i64,
};

/// The sync inputs from a merged `Config`. The pinned key counts only when it
/// came from managed config: a key the governed user or a repository could
/// write would let them vouch for their own bundle.
pub fn settingsFromConfig(cfg: *const config_mod.Config, verify_hash: bool) Settings {
    const pubkey: ?[32]u8 = if (cfg.control_plane_bundle_pubkey.len > 0 and cfg.isManagedLocked("control_plane_bundle_pubkey"))
        decodePublicKey(cfg.control_plane_bundle_pubkey) catch null
    else
        null;
    return .{
        .url = cfg.control_plane_url,
        .token = cfg.control_plane_token,
        .verify_hash = verify_hash,
        .pubkey = pubkey,
        .now = clock.nowSeconds(),
    };
}

pub const Bundle = struct {
    /// The response exactly as received; this is what the cache stores, so the
    /// signature can be checked again on every later load.
    raw: []u8,
    /// The TOML payload (policy or managed settings).
    payload: []u8,
    version: ?u64 = null,
    expires_at: ?i64 = null,
    authority: Authority,

    pub fn deinit(self: *Bundle, allocator: std.mem.Allocator) void {
        allocator.free(self.raw);
        allocator.free(self.payload);
        self.* = undefined;
    }
};

pub const max_bundle_bytes: usize = 1024 * 1024;

/// Directory holding the control-plane caches: `<zcode_home>/policy/control-plane`.
/// Caller owns the result.
pub fn cacheDirFor(allocator: std.mem.Allocator, zcode_home: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ zcode_home, "policy", "control-plane" });
}

/// `<cacheDirFor(zcode_home)>/<kind.cacheFileName()>`. Caller owns the result.
pub fn cachePathFor(allocator: std.mem.Allocator, zcode_home: []const u8, kind: BundleKind) ![]u8 {
    return std.fs.path.join(allocator, &.{ zcode_home, "policy", "control-plane", kind.cacheFileName() });
}

/// Decode a pinned ed25519 public key: 32 raw bytes as standard base64 (what
/// `openssl pkey -pubout -outform DER | tail -c 32 | base64` prints) or as 64
/// hex digits.
pub fn decodePublicKey(text: []const u8) ![32]u8 {
    var out: [32]u8 = undefined;
    try decodeFixed(&out, std.mem.trim(u8, text, " \t\r\n"));
    // Reject a key that is not a valid curve point now, at the configuration
    // boundary, rather than on the first verification.
    _ = std.crypto.sign.Ed25519.PublicKey.fromBytes(out) catch return error.InvalidBundlePublicKey;
    return out;
}

fn decodeFixed(out: []u8, text: []const u8) !void {
    if (text.len == out.len * 2) {
        _ = std.fmt.hexToBytes(out, text) catch return error.InvalidBundleEncoding;
        return;
    }
    const decoder = std.base64.standard.Decoder;
    const n = decoder.calcSizeForSlice(text) catch return error.InvalidBundleEncoding;
    if (n != out.len) return error.InvalidBundleEncoding;
    decoder.decode(out, text) catch return error.InvalidBundleEncoding;
}

/// The exact bytes an operator signs. Line-oriented so a shell script can
/// produce it with `printf` (docs/fleet/sign-control-plane-bundle.sh):
///
///     zcode-control-plane-bundle-v1
///     kind=<policy|managed-settings>
///     version=<decimal u64>
///     expires_at=<decimal unix seconds>
///     sha256=<lowercase hex of the payload>
///
/// each line ending in `\n`. Signing the payload's hash rather than the
/// payload keeps the message small and unambiguous; the kind line stops a
/// signature for one endpoint being replayed on the other.
pub fn signingMessage(allocator: std.mem.Allocator, kind: BundleKind, version: u64, expires_at: i64, payload_sha256_hex: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "zcode-control-plane-bundle-v1\nkind={s}\nversion={d}\nexpires_at={d}\nsha256={s}\n",
        .{ kind.label(), version, expires_at, payload_sha256_hex },
    );
}

/// Check a raw bundle response and extract its payload.
///
/// With a pinned key the bundle must carry `version`, `expires_at` and a
/// `signature` (base64 or hex of the 64-byte ed25519 signature over
/// `signingMessage`), and must not have expired. Without one, `sha256` is
/// required when `verify_hash` is set -- the legacy integrity check -- and the
/// result is `.unsigned`. A `sha256` that is present is always checked.
pub fn verifyBundle(allocator: std.mem.Allocator, kind: BundleKind, raw: []const u8, settings: Settings) !Bundle {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return error.InvalidControlPlaneBundle;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidControlPlaneBundle;
    const obj = parsed.value.object;

    const payload_text = blk: {
        for (kind.payloadKeys()) |key| {
            if (obj.get(key)) |v| {
                if (v != .string) return error.InvalidControlPlaneBundle;
                break :blk v.string;
            }
        }
        return error.MissingBundlePayload;
    };

    const digest = try sha256Hex(allocator, payload_text);
    defer allocator.free(digest);

    if (obj.get("sha256")) |hash_val| {
        if (hash_val != .string) return error.InvalidControlPlaneBundle;
        // Constant-time, case-insensitive: see `constantTimeHexEqlIgnoreCase`.
        if (!constantTimeHexEqlIgnoreCase(digest, std.mem.trim(u8, hash_val.string, " \t\r\n"))) {
            return error.BundleHashMismatch;
        }
    } else if (settings.verify_hash and settings.pubkey == null) {
        return error.MissingBundleHash;
    }

    const version: ?u64 = if (obj.get("version")) |v| switch (v) {
        .integer => |i| if (i < 0) return error.InvalidControlPlaneBundle else @as(u64, @intCast(i)),
        else => return error.InvalidControlPlaneBundle,
    } else null;
    const expires_at: ?i64 = if (obj.get("expires_at")) |v| switch (v) {
        .integer => |i| i,
        else => return error.InvalidControlPlaneBundle,
    } else null;

    var authority: Authority = .unsigned;
    if (settings.pubkey) |key_bytes| {
        const sig_val = obj.get("signature") orelse return error.MissingBundleSignature;
        if (sig_val != .string) return error.InvalidControlPlaneBundle;
        const ver = version orelse return error.MissingBundleVersion;
        const exp = expires_at orelse return error.MissingBundleExpiry;

        var sig_bytes: [std.crypto.sign.Ed25519.Signature.encoded_length]u8 = undefined;
        decodeFixed(&sig_bytes, std.mem.trim(u8, sig_val.string, " \t\r\n")) catch return error.BundleSignatureInvalid;
        const message = try signingMessage(allocator, kind, ver, exp, digest);
        defer allocator.free(message);

        const public_key = std.crypto.sign.Ed25519.PublicKey.fromBytes(key_bytes) catch return error.InvalidBundlePublicKey;
        const signature = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes);
        signature.verify(message, public_key) catch return error.BundleSignatureInvalid;

        if (exp <= settings.now) return error.BundleExpired;
        authority = .signed;
    }

    const raw_copy = try allocator.dupe(u8, raw);
    errdefer allocator.free(raw_copy);
    return .{
        .raw = raw_copy,
        .payload = try allocator.dupe(u8, payload_text),
        .version = version,
        .expires_at = expires_at,
        .authority = authority,
    };
}

/// GET the bundle from the control plane. Network, egress and transport
/// failures all surface as errors; the caller decides what an outage means.
pub fn fetchBundle(allocator: std.mem.Allocator, kind: BundleKind, settings: Settings) ![]u8 {
    if (settings.url.len == 0) return error.ControlPlaneUrlMissing;
    const endpoint = try std.fmt.allocPrint(allocator, "{s}{s}", .{ settings.url, kind.endpointPath() });
    defer allocator.free(endpoint);
    try ensureEgressAllowed(allocator, endpoint);

    var headers = std.array_list.Managed([]const u8).init(allocator);
    defer headers.deinit();
    defer for (headers.items) |h| allocator.free(h);

    if (settings.token.len > 0) {
        if (!tokenTransportAllowed(settings.url)) return error.InsecureControlPlaneTokenTransport;
        try headers.append(try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{settings.token}));
    }

    const raw = try http_common.callHttp(allocator, .GET, endpoint, headers.items, null, 5_000);
    if (raw.len > max_bundle_bytes) {
        allocator.free(raw);
        return error.ControlPlaneBundleTooLarge;
    }
    return raw;
}

/// Reads and re-verifies the cached bundle. Null when there is no cache.
pub fn loadCachedBundle(allocator: std.mem.Allocator, kind: BundleKind, settings: Settings, cache_path: []const u8) !?Bundle {
    const raw = std.Io.Dir.cwd().readFileAlloc(rt.io, cache_path, allocator, .limited(max_bundle_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(raw);
    return try verifyBundle(allocator, kind, raw, settings);
}

/// Checks a bundle payload before it is cached (a strict parse of the TOML).
/// Returning false rejects the bundle and keeps the previous cache.
pub const PayloadValidator = *const fn (allocator: std.mem.Allocator, payload: []const u8) bool;

pub const SyncOutcome = struct {
    /// The bundle to apply this run: the fresh one when the sync succeeded,
    /// otherwise the last cached bundle that still verifies. Null when there
    /// is neither.
    bundle: ?Bundle = null,
    /// True when this run fetched, verified and accepted a new bundle.
    synced: bool = false,
    /// True when `bundle` came from the cache because the sync did not succeed.
    from_cache: bool = false,
    /// Human-readable description of what went wrong, or null when nothing did.
    problem: ?[]u8 = null,

    pub fn deinit(self: *SyncOutcome, allocator: std.mem.Allocator) void {
        if (self.bundle) |*b| b.deinit(allocator);
        if (self.problem) |p| allocator.free(p);
        self.* = undefined;
    }

    fn note(self: *SyncOutcome, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
        const line = std.fmt.allocPrint(allocator, fmt, args) catch return;
        if (self.problem) |prev| {
            defer allocator.free(prev);
            defer allocator.free(line);
            self.problem = std.fmt.allocPrint(allocator, "{s}; {s}", .{ prev, line }) catch null;
        } else {
            self.problem = line;
        }
    }
};

/// Fetch, verify and cache one bundle, falling back to the last cached bundle
/// that still verifies when anything about the fetch fails.
///
/// Never returns a network error: an outage is a `problem`, and the caller
/// decides whether that is a warning or (with `control_plane_policy_sync_required`)
/// a refusal to run. Rules:
///
///   - a fresh bundle is written to the cache only after it verified and
///     passed `validator`, so a bad response never replaces a good cache;
///   - with a pinned key, a fresh bundle whose `version` is below the cached
///     signed bundle's is a rollback and is refused;
///   - the cache is re-verified on every load, so an edit to it is noticed:
///     it stops verifying and is not used.
pub fn syncBundle(
    allocator: std.mem.Allocator,
    kind: BundleKind,
    settings: Settings,
    cache_path: []const u8,
    validator: ?PayloadValidator,
) SyncOutcome {
    return syncBundleFrom(allocator, kind, settings, cache_path, validator, fetchBundle(allocator, kind, settings));
}

/// `syncBundle` with the fetch already done, so the accept/fallback rules are
/// testable without a server. Takes ownership of a successful `fetched`.
fn syncBundleFrom(
    allocator: std.mem.Allocator,
    kind: BundleKind,
    settings: Settings,
    cache_path: []const u8,
    validator: ?PayloadValidator,
    fetched: anyerror![]u8,
) SyncOutcome {
    var outcome = SyncOutcome{};

    var cached: ?Bundle = loadCachedBundle(allocator, kind, settings, cache_path) catch |err| blk: {
        outcome.note(allocator, "the cached bundle at {s} was not used ({s})", .{ cache_path, @errorName(err) });
        break :blk null;
    };

    const fresh: ?Bundle = blk: {
        const raw = fetched catch |err| {
            outcome.note(allocator, "could not fetch {s}{s} ({s})", .{ settings.url, kind.endpointPath(), @errorName(err) });
            break :blk null;
        };
        defer allocator.free(raw);
        var candidate = verifyBundle(allocator, kind, raw, settings) catch |err| {
            outcome.note(allocator, "the bundle from {s} was rejected ({s})", .{ settings.url, @errorName(err) });
            break :blk null;
        };
        if (cached) |c| {
            if (c.authority == .signed and candidate.authority == .signed) {
                if ((candidate.version orelse 0) < (c.version orelse 0)) {
                    outcome.note(allocator, "the bundle from {s} is version {d}, older than the cached version {d} (rollback refused)", .{ settings.url, candidate.version orelse 0, c.version orelse 0 });
                    candidate.deinit(allocator);
                    break :blk null;
                }
            }
        }
        if (validator) |v| {
            if (!v(allocator, candidate.payload)) {
                outcome.note(allocator, "the bundle from {s} does not parse as a valid {s} file", .{ settings.url, kind.label() });
                candidate.deinit(allocator);
                break :blk null;
            }
        }
        writeCacheAtomic(allocator, cache_path, candidate.raw) catch |err| {
            outcome.note(allocator, "could not write the cache at {s} ({s})", .{ cache_path, @errorName(err) });
        };
        logger_mod.recordEventFields("policy_sync", .{
            .kind = kind.label(),
            .path = cache_path,
            .sha256 = logger_mod.sha256Hex(candidate.payload),
            .version = candidate.version,
            .signature_verified = candidate.authority == .signed,
        });
        break :blk candidate;
    };

    if (fresh) |f| {
        if (cached) |*c| c.deinit(allocator);
        outcome.bundle = f;
        outcome.synced = true;
    } else if (cached) |c| {
        outcome.bundle = c;
        outcome.from_cache = true;
    }
    return outcome;
}

/// A short status a later reader (`zcode doctor enterprise`) can report
/// without redoing the sync. Fixed storage: it outlives every allocator in
/// the run and is written at most once per kind per process.
pub const SyncReport = struct {
    attempted: bool = false,
    synced: bool = false,
    from_cache: bool = false,
    have_bundle: bool = false,
    authority: Authority = .unsigned,
    version: ?u64 = null,
    expires_at: ?i64 = null,
    /// True when sync was turned on by a layer that is not managed config and
    /// was therefore ignored.
    ignored_unmanaged: bool = false,
    problem_buf: [480]u8 = undefined,
    problem_len: usize = 0,

    pub fn problem(self: *const SyncReport) ?[]const u8 {
        return if (self.problem_len == 0) null else self.problem_buf[0..self.problem_len];
    }

    pub fn setProblem(self: *SyncReport, text: []const u8) void {
        const n = @min(text.len, self.problem_buf.len);
        @memcpy(self.problem_buf[0..n], text[0..n]);
        self.problem_len = n;
    }

    pub fn record(self: *SyncReport, outcome: *const SyncOutcome) void {
        self.attempted = true;
        self.synced = outcome.synced;
        self.from_cache = outcome.from_cache;
        self.have_bundle = outcome.bundle != null;
        if (outcome.bundle) |b| {
            self.authority = b.authority;
            self.version = b.version;
            self.expires_at = b.expires_at;
        }
        if (outcome.problem) |p| self.setProblem(p);
    }
};

pub var policy_report: SyncReport = .{};
pub var managed_settings_report: SyncReport = .{};

pub fn writeCacheAtomic(allocator: std.mem.Allocator, cache_path: []const u8, bytes: []const u8) !void {
    const dir = std.fs.path.dirname(cache_path) orelse return error.InvalidPolicyPath;
    std.Io.Dir.cwd().createDirPath(rt.io, dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    // Atomic write: a SIGINT/crash between createFile (which truncates to 0
    // bytes) and writeAll would discard the verified bundle we just accepted.
    // Same discipline as src/core/keychain.zig and src/core/logger.zig.
    try writePolicyFileAtomic(allocator, cache_path, bytes);
}

fn writePolicyFileAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    var nonce: [8]u8 = undefined;
    rng.bytes(&nonce);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{x}{x}{x}{x}{x}{x}{x}{x}", .{
        target, nonce[0], nonce[1], nonce[2], nonce[3], nonce[4], nonce[5], nonce[6], nonce[7],
    });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
        file.sync(rt.io) catch {};
        file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch |err| {
            std.log.warn("control_plane: chmod failed for policy tmp file: {s}", .{@errorName(err)});
        };
    }
    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

fn sha256Hex(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});

    const out = try allocator.alloc(u8, digest.len * 2);
    for (digest, 0..) |byte, idx| {
        out[idx * 2] = nibbleToHex(@intCast((byte >> 4) & 0x0f));
        out[idx * 2 + 1] = nibbleToHex(@intCast(byte & 0x0f));
    }
    return out;
}

fn nibbleToHex(n: u4) u8 {
    return if (n < 10) @as(u8, '0') + n else @as(u8, 'a') + (n - 10);
}

/// Case-insensitive byte-by-byte compare in constant time. Does not
/// short-circuit on mismatch, so timing cannot reveal where the two
/// strings diverge. Used for SHA-256 hex compare of policy bundles.
fn constantTimeHexEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |ac, bc| {
        const an: u8 = if (ac >= 'A' and ac <= 'Z') ac + 32 else ac;
        const bn: u8 = if (bc >= 'A' and bc <= 'Z') bc + 32 else bc;
        diff |= an ^ bn;
    }
    return diff == 0;
}

const testing = std.testing;

test "shipped audit record carries the hmac, the local ts and the redacted payload" {
    // Regression: the POST body was exactly {event, payload, ts} with a
    // second clock read for ts and the caller's *un-redacted* payload, so
    // the SIEM copy was unauthenticated, un-chainable and could contain
    // secrets the local line had removed.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try logger_mod.AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
    defer audit.deinit();
    audit.setSessionId("sess-body");

    var entry = try audit.logEntry("tool_invocation",
        \\{"tool_name":"shell","token":"ghp_0123456789012345678901234567890123456789"}
    );
    defer entry.deinit();

    const body = try buildAuditEventBody(testing.allocator, &entry);
    defer testing.allocator.free(body);

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings(entry.hmac, obj.get("hmac").?.string);
    try testing.expectEqual(entry.ts, obj.get("ts").?.integer);
    try testing.expectEqualStrings(entry.payload, obj.get("payload").?.string);
    try testing.expect(std.mem.indexOf(u8, body, "ghp_") == null);
    try testing.expectEqualStrings("sess-body", obj.get("actor").?.object.get("session").?.string);
    // The chain position and the sealed head travel with it.
    const chain = obj.get("chain").?.object;
    try testing.expectEqual(@as(i64, @intCast(entry.chain.seq)), chain.get("seq").?.integer);
    try testing.expectEqualStrings(&entry.chain.hash, chain.get("hash").?.string);
    try testing.expectEqualStrings(&entry.chain.prev_hash, chain.get("prev_hash").?.string);
    try testing.expectEqual(@as(usize, 64), chain.get("anchor_mac").?.string.len);
}

/// A loopback audit collector: answers every POST with 200 and keeps the
/// bodies. Woken by a connection on stop (see providers/retry_policy_tests).
const AuditCollector = struct {
    server: std.Io.net.Server = undefined,
    port: u16 = 0,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    bodies: std.ArrayList([]u8) = .empty,

    fn start(self: *AuditCollector) !void {
        const any_port: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
        self.server = try any_port.listen(rt.io, .{ .reuse_address = true });
        self.port = self.server.socket.address.ip4.port;
        if (self.port == 0) return error.EphemeralPortNotResolved;
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn stop(self: *AuditCollector) void {
        self.stopping.store(true, .release);
        const here: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port } };
        if (here.connect(rt.io, .{ .mode = .stream })) |poke| poke.close(rt.io) else |_| {}
        if (self.thread) |t| t.join();
        self.thread = null;
        self.server.deinit(rt.io);
        for (self.bodies.items) |b| testing.allocator.free(b);
        self.bodies.deinit(testing.allocator);
    }

    fn serve(self: *AuditCollector) void {
        while (true) {
            const conn = self.server.accept(rt.io) catch return;
            defer conn.close(rt.io);
            if (self.stopping.load(.acquire)) return;
            var buf: [256 * 1024]u8 = undefined;
            var len: usize = 0;
            var body_start: ?usize = null;
            var content_length: usize = 0;
            while (len < buf.len) {
                if (body_start) |bs| {
                    if (len - bs >= content_length) break;
                } else if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |at| {
                    body_start = at + 4;
                    content_length = contentLength(buf[0..at]) orelse 0;
                    if (len - (at + 4) >= content_length) break;
                }
                var into: [1][]u8 = .{buf[len..]};
                const n = conn.read(rt.io, &into) catch break;
                if (n == 0) break;
                len += n;
            }
            if (body_start) |bs| {
                const copy = testing.allocator.dupe(u8, buf[bs..@min(len, bs + content_length)]) catch return;
                self.mutex.lockUncancelable(rt.io);
                self.bodies.append(testing.allocator, copy) catch testing.allocator.free(copy);
                self.mutex.unlock(rt.io);
            }
            var unbuffered: [0]u8 = undefined;
            var sw = conn.writer(rt.io, &unbuffered);
            sw.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}") catch {};
        }
    }

    fn contentLength(headers: []const u8) ?usize {
        var it = std.mem.splitSequence(u8, headers, "\r\n");
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "content-length")) continue;
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch null;
        }
        return null;
    }
};

test "DATA-06: every audit line, session and chain records included, reaches the collector" {
    // Regression: `session_start`/`session_resume`, `api.auth.denied` and
    // `permission_update` were written with `audit.log` only and never
    // shipped, so the collector's chain started at line 2 and could never be
    // re-verified. Every event now goes through the logger, which ships what
    // it writes -- chain records too.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var collector: AuditCollector = .{};
    try collector.start();
    defer collector.stop();
    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}", .{collector.port});
    defer testing.allocator.free(url);

    var audit = try logger_mod.AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
    defer audit.deinit();
    try audit.setRemote(url, "");
    try audit.log("session_start", "{\"session\":\"s1\"}");
    try audit.log("api.auth.denied", "{\"method\":\"run\"}");
    try audit.log("permission_update", "{\"rules\":1}");
    try audit.log("tool_invocation", "{\"tool_name\":\"shell\"}");

    const bucket = @divFloor(clock.nowSeconds(), 86_400);
    const log_path = try logger_mod.dayFilePath(testing.allocator, log_dir, bucket);
    defer testing.allocator.free(log_path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(rt.io, log_path, testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(raw);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |l| {
        if (l.len > 0) lines += 1;
    }
    try testing.expectEqual(@as(usize, 5), lines); // the day's link + 4 events

    collector.mutex.lockUncancelable(rt.io);
    defer collector.mutex.unlock(rt.io);
    try testing.expectEqual(lines, collector.bodies.items.len);
    // In order, with consecutive sequence numbers: nothing dropped.
    for (collector.bodies.items, 0..) |body, k| {
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, body, .{});
        defer parsed.deinit();
        const seq = parsed.value.object.get("chain").?.object.get("seq").?.integer;
        try testing.expectEqual(@as(i64, @intCast(k + 1)), seq);
    }
}

test "control plane token transport requires https or loopback" {
    try testing.expect(tokenTransportAllowed("https://control.example.com"));
    try testing.expect(tokenTransportAllowed("http://localhost:8080"));
    try testing.expect(tokenTransportAllowed("http://127.0.0.1:8080"));
    try testing.expect(tokenTransportAllowed("http://127.9.9.9:8080"));
    try testing.expect(tokenTransportAllowed("http://[::1]:8080"));
    try testing.expect(!tokenTransportAllowed("http://control.example.com"));
}

test "control plane token transport rejects loopback-looking hostnames" {
    // The old prefix match sent `Authorization: Bearer <token>` in cleartext
    // to these public hosts.
    try testing.expect(!tokenTransportAllowed("http://localhost.evil.com/"));
    try testing.expect(!tokenTransportAllowed("http://127.0.0.1.evil.com/"));
    try testing.expect(!tokenTransportAllowed("http://localhost-evil.com/"));
    // Userinfo smuggling: the real host is evil.com, not 127.0.0.1.
    try testing.expect(!tokenTransportAllowed("http://127.0.0.1@evil.com/"));
    // Non-http(s) schemes carry no transport guarantee at all.
    try testing.expect(!tokenTransportAllowed("ftp://localhost/"));
    try testing.expect(!tokenTransportAllowed("localhost:8080"));
}

test "control plane egress gate denies SSRF targets and allows https" {
    // Cloud metadata over plaintext: denied by scheme before any request.
    try testing.expectError(
        error.ControlPlaneEgressDenied,
        ensureEgressAllowed(testing.allocator, "http://169.254.169.254/v1/policy/bundle"),
    );
    // A loopback-looking public host is denied here too.
    try testing.expectError(
        error.ControlPlaneEgressDenied,
        ensureEgressAllowed(testing.allocator, "http://localhost.evil.com/v1/policy/bundle"),
    );
    // Legitimate control planes still pass.
    try ensureEgressAllowed(testing.allocator, "https://control.example.com/v1/policy/bundle");
    try ensureEgressAllowed(testing.allocator, "http://127.0.0.1:8080/v1/policy/bundle");
}

test "syncBundle refuses an SSRF control-plane URL before fetching and writes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir_path);
    const cache_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "policy-bundle.json" });
    defer testing.allocator.free(cache_path);

    for ([_][]const u8{ "http://169.254.169.254", "http://localhost.evil.com" }) |url| {
        try testing.expectError(error.ControlPlaneEgressDenied, fetchBundle(testing.allocator, .policy, .{ .url = url, .token = "", .verify_hash = true, .now = 0 }));
        var outcome = syncBundle(testing.allocator, .managed_settings, .{ .url = url, .token = "", .verify_hash = true, .now = 0 }, cache_path, null);
        defer outcome.deinit(testing.allocator);
        try testing.expect(outcome.bundle == null);
        try testing.expect(!outcome.synced);
        try testing.expect(std.mem.indexOf(u8, outcome.problem.?, "ControlPlaneEgressDenied") != null);
    }
    // Nothing was written: the bundle never reached the filesystem.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, cache_path, .{}));
}

test "sha256 hex helper stable" {
    const allocator = testing.allocator;
    const digest = try sha256Hex(allocator, "abc");
    defer allocator.free(digest);
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", digest);
}

test "constantTimeHexEqlIgnoreCase handles case and mismatch" {
    try testing.expect(constantTimeHexEqlIgnoreCase("abc123", "ABC123"));
    try testing.expect(constantTimeHexEqlIgnoreCase("ba7816bf", "BA7816BF"));
    try testing.expect(!constantTimeHexEqlIgnoreCase("abc123", "abc124"));
    try testing.expect(!constantTimeHexEqlIgnoreCase("abc", "abcd"));
    try testing.expect(constantTimeHexEqlIgnoreCase("", ""));
}

const TestKey = struct {
    kp: std.crypto.sign.Ed25519.KeyPair,

    fn init(seed_byte: u8) !TestKey {
        return .{ .kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(seed_byte)) };
    }

    fn pub_bytes(self: TestKey) [32]u8 {
        return self.kp.public_key.toBytes();
    }

    /// A bundle JSON for `kind`, signed over `signed_payload` (normally the
    /// same as `payload`; a test passes a different one to forge).
    fn bundle(self: TestKey, kind: BundleKind, payload: []const u8, signed_payload: []const u8, version: u64, expires_at: i64) ![]u8 {
        const a = testing.allocator;
        const digest = try sha256Hex(a, signed_payload);
        defer a.free(digest);
        const msg = try signingMessage(a, kind, version, expires_at, digest);
        defer a.free(msg);
        const sig = try self.kp.sign(msg, null);
        var b64: [88]u8 = undefined;
        const sig_b64 = std.base64.standard.Encoder.encode(&b64, &sig.toBytes());
        const self_hash = try sha256Hex(a, payload);
        defer a.free(self_hash);
        return switch (kind) {
            .policy => std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .policy_toml = payload, .sha256 = self_hash, .version = version, .expires_at = expires_at, .signature = sig_b64 }, .{})}),
            .managed_settings => std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .managed_toml = payload, .sha256 = self_hash, .version = version, .expires_at = expires_at, .signature = sig_b64 }, .{})}),
        };
    }
};

test "a signed bundle verifies against the pinned key and gets managed authority" {
    const key = try TestKey.init(7);
    const raw = try key.bundle(.policy, "blocked_tool = \"WebFetch\"\n", "blocked_tool = \"WebFetch\"\n", 3, 2_000);
    defer testing.allocator.free(raw);

    var b = try verifyBundle(testing.allocator, .policy, raw, .{ .url = "", .token = "", .verify_hash = true, .pubkey = key.pub_bytes(), .now = 1_000 });
    defer b.deinit(testing.allocator);
    try testing.expectEqual(Authority.signed, b.authority);
    try testing.expectEqual(@as(?u64, 3), b.version);
    try testing.expectEqualStrings("blocked_tool = \"WebFetch\"\n", b.payload);

    // Without a pinned key the same bundle is only integrity-checked.
    var u = try verifyBundle(testing.allocator, .policy, raw, .{ .url = "", .token = "", .verify_hash = true, .now = 1_000 });
    defer u.deinit(testing.allocator);
    try testing.expectEqual(Authority.unsigned, u.authority);
}

test "NET-12: a bundle whose self-hash matches but whose signature is bad is rejected" {
    // The old check compared sha256(payload) with a `sha256` field taken from
    // the same response, so anyone who could write the response could also
    // write a matching hash. A forged payload with a correct self-hash must
    // now fail on the signature.
    const key = try TestKey.init(7);
    const evil = "block_destructive_shell = false\n";
    const raw = try key.bundle(.policy, evil, "blocked_tool = \"WebFetch\"\n", 3, 2_000);
    defer testing.allocator.free(raw);
    const settings: Settings = .{ .url = "", .token = "", .verify_hash = true, .pubkey = key.pub_bytes(), .now = 1_000 };
    try testing.expectError(error.BundleSignatureInvalid, verifyBundle(testing.allocator, .policy, raw, settings));

    // A different key's signature is rejected too.
    const other = try TestKey.init(9);
    const raw_other = try other.bundle(.policy, evil, evil, 3, 2_000);
    defer testing.allocator.free(raw_other);
    try testing.expectError(error.BundleSignatureInvalid, verifyBundle(testing.allocator, .policy, raw_other, settings));

    // A policy signature cannot be replayed as managed settings.
    const raw_policy = try key.bundle(.policy, evil, evil, 3, 2_000);
    defer testing.allocator.free(raw_policy);
    const as_managed = try std.mem.replaceOwned(u8, testing.allocator, raw_policy, "\"policy_toml\"", "\"managed_toml\"");
    defer testing.allocator.free(as_managed);
    try testing.expectError(error.BundleSignatureInvalid, verifyBundle(testing.allocator, .managed_settings, as_managed, settings));

    // With a key pinned, an unsigned bundle is not acceptable at all.
    const digest = try sha256Hex(testing.allocator, evil);
    defer testing.allocator.free(digest);
    const unsigned = try std.fmt.allocPrint(testing.allocator, "{f}", .{std.json.fmt(.{ .policy_toml = evil, .sha256 = digest }, .{})});
    defer testing.allocator.free(unsigned);
    try testing.expectError(error.MissingBundleSignature, verifyBundle(testing.allocator, .policy, unsigned, settings));
}

test "a signed bundle past expires_at is refused" {
    const key = try TestKey.init(7);
    const raw = try key.bundle(.managed_settings, "approval_mode = \"strict\"\n", "approval_mode = \"strict\"\n", 1, 1_000);
    defer testing.allocator.free(raw);
    try testing.expectError(error.BundleExpired, verifyBundle(testing.allocator, .managed_settings, raw, .{ .url = "", .token = "", .verify_hash = true, .pubkey = key.pub_bytes(), .now = 1_000 }));
}

test "an unsigned bundle still needs its sha256 when verify_hash is on" {
    const raw = "{\"policy_toml\":\"blocked_tool = \\\"WebFetch\\\"\\n\"}";
    try testing.expectError(error.MissingBundleHash, verifyBundle(testing.allocator, .policy, raw, .{ .url = "", .token = "", .verify_hash = true, .now = 0 }));
    var b = try verifyBundle(testing.allocator, .policy, raw, .{ .url = "", .token = "", .verify_hash = false, .now = 0 });
    defer b.deinit(testing.allocator);
    try testing.expectEqual(Authority.unsigned, b.authority);
    const bad = "{\"policy_toml\":\"x = 1\\n\",\"sha256\":\"00\"}";
    try testing.expectError(error.BundleHashMismatch, verifyBundle(testing.allocator, .policy, bad, .{ .url = "", .token = "", .verify_hash = false, .now = 0 }));
}

test "decodePublicKey takes base64 or hex and rejects anything else" {
    const key = try TestKey.init(7);
    const bytes = key.pub_bytes();
    var b64: [44]u8 = undefined;
    const as_b64 = std.base64.standard.Encoder.encode(&b64, &bytes);
    try testing.expectEqualSlices(u8, &bytes, &(try decodePublicKey(as_b64)));
    const as_hex = std.fmt.bytesToHex(bytes, .lower);
    try testing.expectEqualSlices(u8, &bytes, &(try decodePublicKey(&as_hex)));
    try testing.expectError(error.InvalidBundleEncoding, decodePublicKey("not a key"));
    try testing.expectError(error.InvalidBundleEncoding, decodePublicKey(as_b64[0..40]));
}

test "NET-10: an unreachable control plane falls back to the last verified bundle" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir_path);
    const cache_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "cp", "policy-bundle.json" });
    defer testing.allocator.free(cache_path);

    const key = try TestKey.init(7);
    const settings: Settings = .{ .url = "https://cp.example", .token = "", .verify_hash = true, .pubkey = key.pub_bytes(), .now = 1_000 };

    // First run: the fetch succeeds and the bundle is cached.
    const v2 = try key.bundle(.policy, "blocked_tool = \"WebFetch\"\n", "blocked_tool = \"WebFetch\"\n", 2, 5_000);
    {
        var outcome = syncBundleFrom(testing.allocator, .policy, settings, cache_path, null, v2);
        defer outcome.deinit(testing.allocator);
        try testing.expect(outcome.synced);
        try testing.expect(outcome.problem == null);
        try testing.expectEqual(@as(?u64, 2), outcome.bundle.?.version);
    }

    // Second run: the control plane is down. The run gets the cached bundle and
    // a problem to warn about, instead of an error that stops zcode.
    {
        var outcome = syncBundleFrom(testing.allocator, .policy, settings, cache_path, null, error.ConnectionRefused);
        defer outcome.deinit(testing.allocator);
        try testing.expect(!outcome.synced);
        try testing.expect(outcome.from_cache);
        try testing.expectEqual(@as(?u64, 2), outcome.bundle.?.version);
        try testing.expect(std.mem.indexOf(u8, outcome.problem.?, "ConnectionRefused") != null);
    }

    // A replayed older signed bundle is a rollback: refused, cache kept.
    {
        const v1 = try key.bundle(.policy, "", "", 1, 5_000);
        var outcome = syncBundleFrom(testing.allocator, .policy, settings, cache_path, null, v1);
        defer outcome.deinit(testing.allocator);
        try testing.expect(!outcome.synced);
        try testing.expectEqual(@as(?u64, 2), outcome.bundle.?.version);
        try testing.expect(std.mem.indexOf(u8, outcome.problem.?, "rollback") != null);
    }

    // A payload the validator refuses never replaces the cache.
    {
        const v3 = try key.bundle(.policy, "nonsense\n", "nonsense\n", 3, 5_000);
        const refuse = struct {
            fn f(_: std.mem.Allocator, _: []const u8) bool {
                return false;
            }
        }.f;
        var outcome = syncBundleFrom(testing.allocator, .policy, settings, cache_path, refuse, v3);
        defer outcome.deinit(testing.allocator);
        try testing.expectEqual(@as(?u64, 2), outcome.bundle.?.version);
    }

    // Editing the cache is noticed: it stops verifying and is not used.
    {
        const cached = try std.Io.Dir.cwd().readFileAlloc(rt.io, cache_path, testing.allocator, .limited(max_bundle_bytes));
        defer testing.allocator.free(cached);
        const edited = try std.mem.replaceOwned(u8, testing.allocator, cached, "WebFetch", "WebSerch");
        defer testing.allocator.free(edited);
        try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = cache_path, .data = edited });
        var outcome = syncBundleFrom(testing.allocator, .policy, settings, cache_path, null, error.ConnectionRefused);
        defer outcome.deinit(testing.allocator);
        try testing.expect(outcome.bundle == null);
        try testing.expect(std.mem.indexOf(u8, outcome.problem.?, "was not used") != null);
    }
}
