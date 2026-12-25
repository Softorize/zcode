const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const rng = @import("rng.zig");
const clock = @import("clock.zig");
const paths = @import("paths.zig");
const parse_helpers = @import("parse_helpers.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// File names inside the log directory. `audit-<day>.jsonl` holds the
/// entries; the other three are the chain's bookkeeping.
pub const key_file_name = "hmac.key";
/// The sealed head: where the chain ends right now (day file, line count,
/// byte size, hash of the last line, running sequence number), MAC'd with
/// the HMAC key and rewritten after every append. It is what turns "the
/// lines that are there verify" into "and nothing after them is missing".
pub const head_file_name = "audit.head";
/// The advisory lock every writer holds around "read where the chain ends,
/// append, move the head". `flock`, so a killed holder releases it.
pub const lock_file_name = "audit.lock";

/// Event names of the records the logger writes about its own chain.
pub const chain_event = "audit.chain";
pub const anomaly_event = "audit.anomaly";
pub const retention_event = "audit.retention";

/// How long a writer waits for another process's lock before writing
/// without it. A holder keeps the lock for one append (a few syscalls and
/// an fsync), so reaching this means a stopped or wedged process, not load.
const default_lock_timeout_ms: u64 = 2000;

const zero_hash: [32]u8 = @splat(0);

/// Per-process attribution stamped onto every audit line.
///
/// The on-disk entry used to be `{ts, event, payload, hmac}` only, which
/// answered "something happened" but never "on whose machine, in which
/// process, under which session" -- the first question any incident
/// response asks, and the one docs/compliance/SOC2_CONTROLS.md maps
/// CC7.2 onto. Stamped once at `AuditLogger` init so the per-event cost
/// is a struct copy.
pub const Attribution = struct {
    host: []const u8 = "",
    user: []const u8 = "",
    pid: i64 = 0,
    version: []const u8 = "",
    session_id: []const u8 = "",

    /// True when nothing is set. An empty attribution contributes
    /// nothing to the entry HMAC and emits no `actor` object, so logs
    /// written before attribution existed still verify byte-for-byte.
    pub fn isEmpty(self: Attribution) bool {
        return self.host.len == 0 and self.user.len == 0 and self.pid == 0 and
            self.version.len == 0 and self.session_id.len == 0;
    }
};

/// Where one written entry sits in the chain, and the sealed head that was
/// current right after it was written. Shipped with every remote event, so
/// a collector can tell a dropped event (a `seq` gap), a re-chained one
/// (`prev_hash` is not the previous event's `hash`) and a local truncation
/// (the endpoint's file ends before the last `seq` it shipped).
pub const Chain = struct {
    /// Day bucket of the file the entry is in.
    day: i64 = 0,
    /// 1-based line number of the entry in that file.
    line: u64 = 0,
    /// Running count of entries in this chain, across days.
    seq: u64 = 0,
    /// Hex SHA-256 of the previous line (what this entry's HMAC chains from).
    prev_hash: [64]u8 = @splat('0'),
    /// Hex SHA-256 of this line, newline included (the next entry's `prev_hash`).
    hash: [64]u8 = @splat('0'),
    /// Hex MAC of the sealed head written after this entry.
    anchor_mac: [64]u8 = @splat('0'),
};

/// One audit entry exactly as it was written to disk.
///
/// `log()` used to compute the HMAC privately and return nothing, so the
/// control-plane copy of an event was built from the *original* payload
/// with no hmac: unauthenticated, unchained, and bypassing both
/// redactors. Returning the written entry lets the remote record be the
/// same bytes the local line holds, and therefore re-verifiable.
pub const Entry = struct {
    allocator: std.mem.Allocator,
    ts: i64,
    /// Borrowed from the caller (event names are static strings).
    event: []const u8,
    /// Owned: the payload after secret + privacy redaction.
    payload: []u8,
    /// Owned: hex HMAC of this entry, as written.
    hmac: []u8,
    /// Borrowed from the logger; valid for the logger's lifetime.
    actor: Attribution,
    chain: Chain = .{},

    pub fn deinit(self: *Entry) void {
        self.allocator.free(self.payload);
        self.allocator.free(self.hmac);
    }
};

/// Where remote shipping goes. Borrowed for the duration of one call.
pub const Remote = struct {
    url: []const u8,
    token: []const u8,
};

pub const Options = struct {
    /// Days of `audit-<day>.jsonl` to keep; 0 keeps everything.
    retention_days: u32 = 90,
    /// A second copy of the sealed head, kept outside the log directory so
    /// that deleting the whole directory (log and key together) is noticed
    /// by the next writer and recorded at the start of the new chain.
    anchor_mirror_path: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// Sealed head
// ---------------------------------------------------------------------------

pub const Head = struct {
    day: i64 = 0,
    line: u64 = 0,
    size: u64 = 0,
    last_hash: [32]u8 = zero_hash,
    seq: u64 = 0,
    /// Retention has removed every day file older than this bucket. A link
    /// to an older day that is no longer there is pruning, not deletion.
    pruned_before: i64 = 0,
    key_id: [8]u8 = @splat(0),
    ts: i64 = 0,
};

/// Short, public fingerprint of an HMAC key. Lets a head or a chain record
/// say which key it was written under without revealing the key.
fn keyIdOf(key: [32]u8) [8]u8 {
    var digest: [32]u8 = undefined;
    var h = Sha256.init(.{});
    h.update("zcode-audit-key-id\x1f");
    h.update(&key);
    h.final(&digest);
    return digest[0..8].*;
}

fn headMac(key: [32]u8, head: Head) [32]u8 {
    var m = HmacSha256.init(&key);
    m.update("zcode-audit-head-v1");
    const hash_hex = std.fmt.bytesToHex(head.last_hash, .lower);
    const kid_hex = std.fmt.bytesToHex(head.key_id, .lower);
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "\x1f{d}\x1f{d}\x1f{d}\x1f{s}\x1f{d}\x1f{d}\x1f{s}\x1f{d}", .{
        head.day, head.line, head.size, &hash_hex, head.seq, head.pruned_before, &kid_hex, head.ts,
    }) catch unreachable;
    m.update(text);
    var out: [32]u8 = undefined;
    m.final(&out);
    return out;
}

fn serializeHead(allocator: std.mem.Allocator, key: [32]u8, head: Head) ![]u8 {
    const mac = headMac(key, head);
    return std.fmt.allocPrint(allocator, "{f}\n", .{std.json.fmt(.{
        .v = 1,
        .day = head.day,
        .line = head.line,
        .size = head.size,
        .last_hash = std.fmt.bytesToHex(head.last_hash, .lower),
        .seq = head.seq,
        .pruned_before = head.pruned_before,
        .key_id = std.fmt.bytesToHex(head.key_id, .lower),
        .ts = head.ts,
        .mac = std.fmt.bytesToHex(mac, .lower),
    }, .{})});
}

const HeadFile = struct {
    head: Head,
    mac: [32]u8,
};

fn jsonInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn jsonUint(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const n = jsonInt(obj, key) orelse return null;
    if (n < 0) return null;
    return @intCast(n);
}

fn jsonHex(comptime n: usize, obj: std.json.ObjectMap, key: []const u8) ?[n]u8 {
    const v = obj.get(key) orelse return null;
    if (v != .string or v.string.len != n * 2) return null;
    var out: [n]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, v.string) catch return null;
    return out;
}

fn parseHeadBytes(allocator: std.mem.Allocator, bytes: []const u8) ?HeadFile {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, bytes, " \t\r\n"), .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    return .{
        .head = .{
            .day = jsonInt(obj, "day") orelse return null,
            .line = jsonUint(obj, "line") orelse return null,
            .size = jsonUint(obj, "size") orelse return null,
            .last_hash = jsonHex(32, obj, "last_hash") orelse return null,
            .seq = jsonUint(obj, "seq") orelse return null,
            .pruned_before = jsonInt(obj, "pruned_before") orelse 0,
            .key_id = jsonHex(8, obj, "key_id") orelse return null,
            .ts = jsonInt(obj, "ts") orelse 0,
        },
        .mac = jsonHex(32, obj, "mac") orelse return null,
    };
}

const HeadStatus = union(enum) {
    missing,
    unreadable,
    /// Well-formed, but written under a different HMAC key.
    foreign: Head,
    /// Written under this key, and the MAC does not match: edited.
    bad_seal: Head,
    valid: Head,
};

fn loadHead(allocator: std.mem.Allocator, path: []const u8, key: [32]u8) HeadStatus {
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(4096)) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => .unreadable,
    };
    defer allocator.free(bytes);
    const hf = parseHeadBytes(allocator, bytes) orelse return .unreadable;
    if (!std.mem.eql(u8, &hf.head.key_id, &keyIdOf(key))) return .{ .foreign = hf.head };
    const expected = headMac(key, hf.head);
    if (!constantTimeBytesEql(&expected, &hf.mac)) return .{ .bad_seal = hf.head };
    return .{ .valid = hf.head };
}

/// The head a writer chains from, after reconciling the copy in the log
/// directory with the mirror kept outside it.
const HeadView = struct {
    head: ?Head = null,
    /// The copy in the log directory is gone but the mirror is not.
    primary_missing: bool = false,
    /// The copy in the log directory fails its seal under this key.
    primary_bad_seal: bool = false,
    /// The mirror is ahead of the copy in the log directory.
    rolled_back: bool = false,
    /// A head written under another key: the key was replaced.
    foreign: ?Head = null,
};

fn reconcileHeads(primary: HeadStatus, mirror: HeadStatus) HeadView {
    var view: HeadView = .{};
    switch (primary) {
        .valid => |h| view.head = h,
        .bad_seal => view.primary_bad_seal = true,
        .foreign => |h| view.foreign = h,
        .missing, .unreadable => {},
    }
    switch (mirror) {
        .valid => |m| {
            if (view.head) |h| {
                if (m.seq > h.seq) {
                    view.rolled_back = true;
                    view.head = m;
                }
            } else {
                if (primary == .missing) view.primary_missing = true;
                view.head = m;
            }
        },
        .foreign => |h| if (view.foreign == null) {
            view.foreign = h;
        },
        else => {},
    }
    return view;
}

// ---------------------------------------------------------------------------
// The logger
// ---------------------------------------------------------------------------

/// What a new chain records about the one it replaced, when the writer had
/// to mint a new HMAC key while an earlier log or sealed head still existed.
const ResetInfo = struct {
    previous_files: usize = 0,
    previous: ?Head = null,
};

pub const AuditLogger = struct {
    allocator: std.mem.Allocator,
    log_dir: []u8,
    hmac_key: [32]u8,
    key_id: [8]u8,
    redact_prompt_bodies: bool = false,
    attribution: Attribution = .{},
    host_owned: ?[]u8 = null,
    user_owned: ?[]u8 = null,
    session_owned: ?[]u8 = null,
    mirror_path: ?[]u8 = null,
    remote_url: ?[]u8 = null,
    remote_token: ?[]u8 = null,
    /// `audit_fail_closed`: tools refuse to run while the log cannot be
    /// written (see `toolStartRefusal`).
    fail_closed: bool = false,
    retention_days: u32 = 90,
    /// The retention sweep runs once, under the lock, at the first write.
    swept: bool = false,
    pruned_before_hint: i64 = 0,
    pending_reset: ?ResetInfo = null,
    /// Writes that failed since the last one that succeeded. The next
    /// successful write records the gap as an `audit.anomaly`.
    failed_writes: u64 = 0,
    first_failure_ts: i64 = 0,
    last_failure_name: []const u8 = "",
    warned_write_failure: bool = false,
    warned_lock_timeout: bool = false,
    warned_head_write: bool = false,
    lock_timeout_ms: u64 = default_lock_timeout_ms,
    /// Serialises writers inside one process; `audit.lock` does the same
    /// across processes.
    mutex: std.Io.Mutex = .init,
    /// Tests pin the clock to move between day buckets.
    test_now: ?i64 = null,
    /// Set when the logger could not start (`initUnavailable`): every write
    /// fails with this error, and the doctor reports it.
    unavailable: ?anyerror = null,
    /// Tool calls that have a `tool_start` but no `tool_invocation` yet,
    /// keyed by tool name + argument digest, so the outcome repeats the
    /// start's `call_id`. Bounded: the oldest is dropped when full.
    open_calls: [max_open_calls]OpenCall = undefined,
    open_calls_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, log_dir: []const u8) !AuditLogger {
        return initWithOptions(allocator, log_dir, .{});
    }

    pub fn initWithRetention(allocator: std.mem.Allocator, log_dir: []const u8, retention_days: u32) !AuditLogger {
        return initWithOptions(allocator, log_dir, .{ .retention_days = retention_days });
    }

    /// Opens nothing but the key: the day file, the lock and the head are
    /// touched per write, so a process that never logs anything creates no
    /// audit file, and a long-lived process follows the day boundary.
    pub fn initWithOptions(allocator: std.mem.Allocator, log_dir: []const u8, options: Options) !AuditLogger {
        try paths.ensureDir(log_dir);

        // Load or generate HMAC key for log integrity. Fail hard on
        // any error instead of degrading to a zero-key fallback -- a
        // zero key makes every subsequent entry trivially forgeable
        // by anyone with log-dir write access, and the previous
        // behaviour silently accepted that. Operators now see the
        // error at startup and can fix permissions / rotate the key
        // before the session continues.
        // The caller reports a failure (see `startupProblem`); never with
        // advice to delete the key, which would make every earlier entry
        // unverifiable.
        const loaded = try loadOrCreateHmacKey(allocator, log_dir);

        const owned_dir = try allocator.dupe(u8, log_dir);
        errdefer allocator.free(owned_dir);
        const mirror = if (options.anchor_mirror_path) |p| try allocator.dupe(u8, p) else null;
        errdefer if (mirror) |m| allocator.free(m);

        var logger: AuditLogger = .{
            .allocator = allocator,
            .log_dir = owned_dir,
            .hmac_key = loaded.key,
            .key_id = keyIdOf(loaded.key),
            .mirror_path = mirror,
            .retention_days = options.retention_days,
        };
        logger.installProcessAttribution();
        if (loaded.created) logger.detectReset();
        return logger;
    }

    /// A logger that could not start (an unwritable or full log directory,
    /// an unreadable key): it writes nothing, every write fails with
    /// `reason` and is counted, and the first failure warns. zcode keeps
    /// running on it -- the doctor and the read-only commands have to work
    /// on exactly the machines where state is broken -- unless
    /// `audit_fail_closed` makes tools refuse. It holds no key, so it can
    /// never write an entry under a made-up one.
    pub fn initUnavailable(allocator: std.mem.Allocator, log_dir: []const u8, options: Options, reason: anyerror) !AuditLogger {
        const owned_dir = try allocator.dupe(u8, log_dir);
        errdefer allocator.free(owned_dir);
        const mirror = if (options.anchor_mirror_path) |p| try allocator.dupe(u8, p) else null;
        var logger: AuditLogger = .{
            .allocator = allocator,
            .log_dir = owned_dir,
            .hmac_key = @splat(0),
            .key_id = @splat(0),
            .mirror_path = mirror,
            .retention_days = 0,
            .unavailable = reason,
            // `main` has already said why, with the fix.
            .warned_write_failure = true,
        };
        logger.installProcessAttribution();
        return logger;
    }

    pub fn deinit(self: *AuditLogger) void {
        if (process_logger == self) process_logger = null;
        if (self.host_owned) |v| self.allocator.free(v);
        if (self.user_owned) |v| self.allocator.free(v);
        if (self.session_owned) |v| self.allocator.free(v);
        if (self.mirror_path) |v| self.allocator.free(v);
        if (self.remote_url) |v| self.allocator.free(v);
        if (self.remote_token) |v| self.allocator.free(v);
        self.allocator.free(self.log_dir);
        self.host_owned = null;
        self.user_owned = null;
        self.session_owned = null;
        self.mirror_path = null;
        self.remote_url = null;
        self.remote_token = null;
        self.attribution = .{};
    }

    pub fn setRedactPromptBodies(self: *AuditLogger, value: bool) void {
        self.redact_prompt_bodies = value;
    }

    /// True when prompt, response, argument and output bodies are replaced
    /// by `[REDACTED-BODY]` before they are written. Emitters use it to
    /// skip serialising a body nobody will see.
    pub fn redactsPromptBodies(self: *const AuditLogger) bool {
        return self.redact_prompt_bodies;
    }

    pub fn setFailClosed(self: *AuditLogger, value: bool) void {
        self.fail_closed = value;
    }

    /// Ship every entry this logger writes to `<url>/v1/audit/events`.
    /// The caller decides whether shipping is allowed (opt-in, URL set).
    pub fn setRemote(self: *AuditLogger, url: []const u8, token: []const u8) !void {
        const u = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(u);
        const t = try self.allocator.dupe(u8, token);
        if (self.remote_url) |old| self.allocator.free(old);
        if (self.remote_token) |old| self.allocator.free(old);
        self.remote_url = u;
        self.remote_token = t;
    }

    fn remote(self: *const AuditLogger) ?Remote {
        const url = self.remote_url orelse return null;
        if (url.len == 0) return null;
        return .{ .url = url, .token = self.remote_token orelse "" };
    }

    /// Attach the active session id to every subsequent entry. Called
    /// once the session is known (it is not known at logger init).
    pub fn setSessionId(self: *AuditLogger, session_id: []const u8) void {
        const owned = self.allocator.dupe(u8, session_id) catch return;
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        if (self.session_owned) |old| self.allocator.free(old);
        self.session_owned = owned;
        self.attribution.session_id = owned;
    }

    /// Fill in host / OS user / pid / version. Best effort: a field that
    /// cannot be resolved stays empty rather than failing the logger.
    fn installProcessAttribution(self: *AuditLogger) void {
        self.attribution.version = build_options.app_version;
        self.attribution.pid = currentPid();
        if (hostnameAlloc(self.allocator)) |host| {
            self.host_owned = host;
            self.attribution.host = host;
        } else |_| {}
        if (osUserAlloc(self.allocator)) |user| {
            self.user_owned = user;
            self.attribution.user = user;
        } else |_| {}
    }

    fn now(self: *const AuditLogger) i64 {
        return self.test_now orelse clock.nowSeconds();
    }

    /// A new key was just minted. If an older chain left anything behind --
    /// day files, the head, or the head's mirror outside the directory --
    /// the key was lost or deleted, and the new chain has to say so: the
    /// entries under the old key can no longer be verified, and a chain that
    /// quietly started over is exactly what deleting log and key together
    /// used to look like.
    fn detectReset(self: *AuditLogger) void {
        const files = countDayFiles(self.allocator, self.log_dir);
        var previous: ?Head = null;
        var head_seen = false;
        if (std.fs.path.join(self.allocator, &.{ self.log_dir, head_file_name })) |p| {
            defer self.allocator.free(p);
            if (readHeadUnverified(self.allocator, p)) |h| {
                previous = h;
                head_seen = true;
            }
        } else |_| {}
        if (self.mirror_path) |m| {
            if (readHeadUnverified(self.allocator, m)) |h| {
                if (previous == null or h.seq > previous.?.seq) previous = h;
                head_seen = true;
            }
        }
        if (files == 0 and !head_seen) return;
        self.pending_reset = .{ .previous_files = files, .previous = previous };
        std.log.warn(
            "audit: {s}/hmac.key was missing although an earlier audit chain exists ({d} day file(s){s}); started a new key and chain and recorded the reset in the log. Entries signed with the old key can no longer be verified.",
            .{ self.log_dir, files, if (head_seen) ", sealed head present" else "" },
        );
    }

    pub fn log(self: *AuditLogger, event_type: []const u8, payload: []const u8) !void {
        var entry = try self.logEntry(event_type, payload);
        entry.deinit();
    }

    /// Write one audit entry and return it exactly as written -- the
    /// redacted payload, the entry timestamp, the HMAC and its place in the
    /// chain -- and ship it (and any chain record written with it) to the
    /// control plane when `setRemote` configured one. Every audit event goes
    /// through here, so nothing is written locally that is not also shipped.
    ///
    /// Callers that ship audit events onwards must forward the returned
    /// entry, never the payload they passed in: the redactors run inside
    /// this function, so the caller's copy is un-redacted, and the HMAC is
    /// only computable here.
    pub fn logEntry(self: *AuditLogger, event_type: []const u8, payload: []const u8) !Entry {
        return self.logEntryVia(event_type, payload, null);
    }

    /// `logEntry`, shipping to `remote_override` instead of the logger's
    /// own remote when one is given.
    pub fn logEntryVia(self: *AuditLogger, event_type: []const u8, payload: []const u8, remote_override: ?Remote) !Entry {
        const prepared = try self.preparePayload(payload);
        defer self.allocator.free(prepared);

        var written: std.ArrayList(Entry) = .empty;
        defer {
            for (written.items) |*e| e.deinit();
            written.deinit(self.allocator);
        }
        {
            self.mutex.lockUncancelable(rt.io);
            defer self.mutex.unlock(rt.io);
            if (self.unavailable) |err| {
                self.noteWriteFailure(err);
                return err;
            }
            self.appendWithLock(event_type, prepared, &written) catch |err| {
                self.noteWriteFailure(err);
                return err;
            };
        }

        if (remote_override orelse self.remote()) |r| {
            for (written.items) |*e| shipEntry(self.allocator, r, e);
        }
        return written.pop().?;
    }

    /// Sanitise, normalise to a JSON object, and redact one payload.
    fn preparePayload(self: *AuditLogger, payload: []const u8) ![]u8 {
        // An audit payload has to be a JSON *string* on the wire and on
        // disk. `std.json` serialises a byte slice that fails
        // `utf8ValidateSlice` as an array of byte integers, so a payload
        // carrying one stray byte -- shell output, a binary file read --
        // produced `"payload":[123,34,...]`, which `verifyLog` rejects
        // with "payload not string" and which then breaks chain
        // verification for every line after it. Callers are expected to
        // sanitise their own bodies (see `sanitizeUtf8Alloc`); this is the
        // logger's own backstop, and it costs nothing when the payload is
        // already valid.
        const sanitized: ?[]u8 = if (std.unicode.utf8ValidateSlice(payload))
            null
        else
            try sanitizeUtf8Alloc(self.allocator, payload);
        defer if (sanitized) |owned| self.allocator.free(owned);
        const text = sanitized orelse payload;

        // Every payload is a JSON object, so a SIEM's second-stage parse
        // never fails and privacy mode always has keys to work with. A bare
        // string is wrapped under `text` instead of being written as is.
        const normalized: ?[]u8 = if (isJsonObject(self.allocator, text))
            null
        else
            try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(.{ .text = text }, .{})});
        defer if (normalized) |owned| self.allocator.free(owned);

        const secret_redacted = try redactSecrets(self.allocator, normalized orelse text);
        if (!self.redact_prompt_bodies) return secret_redacted;
        defer self.allocator.free(secret_redacted);
        return redactForPrivacy(self.allocator, secret_redacted);
    }

    fn noteWriteFailure(self: *AuditLogger, err: anyerror) void {
        if (self.failed_writes == 0) self.first_failure_ts = self.now();
        self.failed_writes += 1;
        self.last_failure_name = @errorName(err);
        if (self.warned_write_failure) return;
        self.warned_write_failure = true;
        std.log.warn("audit: could not write to the audit log in {s} ({s}); events are not being recorded{s}. Free disk space or fix the directory's permissions.", .{
            self.log_dir,
            @errorName(err),
            if (self.fail_closed)
                "; tools refuse to run until it can be written (audit_fail_closed = true)"
            else
                "; set audit_fail_closed = true to stop tools from running while this happens",
        });
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "audit log write failed: {s}", .{@errorName(err)}) catch "audit log write failed";
        @import("error_log.zig").record(rt.gpa, msg) catch {};
    }

    /// Write the `tool_start` record a tool call gets before it runs, so a
    /// call that never finishes (zcode killed or crashed while it ran) still
    /// leaves a record. When the write fails and `audit_fail_closed` is set
    /// the tool must not run, and this returns the refusal text (owned);
    /// otherwise it returns null and the logger has warned.
    pub fn toolStartRefusal(self: *AuditLogger, allocator: std.mem.Allocator, tool_name: []const u8, payload: []const u8) ?[]u8 {
        self.log("tool_start", payload) catch |err| {
            if (!self.fail_closed) return null;
            return std.fmt.allocPrint(
                allocator,
                "refused to run {s}: the audit log in {s} cannot be written ({s}) and audit_fail_closed = true. Free disk space or fix the permissions on that directory, then retry.",
                .{ tool_name, self.log_dir, @errorName(err) },
            ) catch null;
        };
        return null;
    }

    /// Open a tool call: mint the `call_id` its `tool_start` and its
    /// `tool_invocation` both carry.
    pub fn beginToolCall(self: *AuditLogger, tool_name: []const u8, args_sha256: []const u8) [16]u8 {
        var raw: [8]u8 = undefined;
        rng.bytes(&raw);
        const id = std.fmt.bytesToHex(raw, .lower);
        const key = openCallKey(tool_name, args_sha256);
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        if (self.open_calls_len == max_open_calls) {
            std.mem.copyForwards(OpenCall, self.open_calls[0 .. max_open_calls - 1], self.open_calls[1..max_open_calls]);
            self.open_calls_len -= 1;
        }
        self.open_calls[self.open_calls_len] = .{ .key = key, .id = id };
        self.open_calls_len += 1;
        return id;
    }

    /// Close the oldest open call with this tool name and argument digest,
    /// returning its `call_id`, or null when none was opened (a refusal).
    pub fn endToolCall(self: *AuditLogger, tool_name: []const u8, args_sha256: []const u8) ?[16]u8 {
        const key = openCallKey(tool_name, args_sha256);
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        for (self.open_calls[0..self.open_calls_len], 0..) |c, i| {
            if (!std.mem.eql(u8, &c.key, &key)) continue;
            std.mem.copyForwards(OpenCall, self.open_calls[i .. self.open_calls_len - 1], self.open_calls[i + 1 .. self.open_calls_len]);
            self.open_calls_len -= 1;
            return c.id;
        }
        return null;
    }

    pub const Health = union(enum) {
        ok,
        /// The error name the log cannot be written with.
        failing: []const u8,
    };

    /// Can this logger write right now? Checks without writing an entry:
    /// the startup error, failed writes so far, then whether the lock file
    /// and today's file can be opened for writing.
    pub fn health(self: *AuditLogger) Health {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        if (self.unavailable) |err| return .{ .failing = @errorName(err) };
        if (self.failed_writes > 0) return .{ .failing = self.last_failure_name };
        const lock_path = std.fs.path.join(self.allocator, &.{ self.log_dir, lock_file_name }) catch return .ok;
        defer self.allocator.free(lock_path);
        const lock = std.Io.Dir.cwd().createFile(rt.io, lock_path, .{ .truncate = false, .permissions = std.Io.File.Permissions.fromMode(0o600) }) catch |err| return .{ .failing = @errorName(err) };
        lock.close(rt.io);
        const day_path = dayFilePath(self.allocator, self.log_dir, @divFloor(self.now(), 86_400)) catch return .ok;
        defer self.allocator.free(day_path);
        if (std.Io.Dir.cwd().openFile(rt.io, day_path, .{ .mode = .write_only })) |f| {
            f.close(rt.io);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return .{ .failing = @errorName(err) },
        }
        return .ok;
    }

    // --- the write path (called with `mutex` held) ------------------------

    const Rec = struct {
        event: []const u8,
        payload: []const u8,
    };

    fn appendWithLock(self: *AuditLogger, event: []const u8, payload: []const u8, written: *std.ArrayList(Entry)) !void {
        var lock = self.acquireLock();
        defer lock.release();

        const ts = self.now();
        const day = @divFloor(ts, 86_400);

        var recs: [2]Rec = undefined;
        var n: usize = 0;
        var retention_payload: ?[]u8 = null;
        defer if (retention_payload) |p| self.allocator.free(p);
        if (!self.swept) {
            self.swept = true;
            if (self.retention_days > 0) {
                retention_payload = self.sweepRetentionLocked(day) catch |err| blk: {
                    std.log.debug("audit log retention cleanup failed: {s}", .{@errorName(err)});
                    break :blk null;
                };
                if (retention_payload) |p| {
                    recs[n] = .{ .event = retention_event, .payload = p };
                    n += 1;
                }
            }
        }
        recs[n] = .{ .event = event, .payload = payload };
        n += 1;
        try self.appendRecords(ts, day, recs[0..n], written);
    }

    /// Delete day files older than the retention window. Returns the
    /// `audit.retention` payload naming what went, or null when nothing did.
    /// Runs under the lock, and the bucket it keeps is today's, so it can
    /// never delete the file a sibling process is writing.
    fn sweepRetentionLocked(self: *AuditLogger, today: i64) !?[]u8 {
        const cutoff = today - @as(i64, @intCast(self.retention_days));
        var dir = try std.Io.Dir.cwd().openDir(rt.io, self.log_dir, .{ .iterate = true });
        defer dir.close(rt.io);

        var removed: std.ArrayList(i64) = .empty;
        defer removed.deinit(self.allocator);
        var it = dir.iterate();
        while (try it.next(rt.io)) |entry| {
            if (entry.kind != .file) continue;
            const bucket = dayOfFileName(entry.name) orelse continue;
            if (bucket >= cutoff) continue;
            const path = try std.fs.path.join(self.allocator, &.{ self.log_dir, entry.name });
            defer self.allocator.free(path);
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch continue;
            try removed.append(self.allocator, bucket);
        }
        if (removed.items.len == 0) return null;
        std.mem.sort(i64, removed.items, {}, std.sort.asc(i64));
        self.pruned_before_hint = @max(self.pruned_before_hint, cutoff);
        return try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(.{
            .removed_days = removed.items,
            .cutoff = cutoff,
            .retention_days = self.retention_days,
        }, .{})});
    }

    fn headPath(self: *const AuditLogger) ![]u8 {
        return std.fs.path.join(self.allocator, &.{ self.log_dir, head_file_name });
    }

    fn currentHead(self: *AuditLogger) HeadView {
        const primary: HeadStatus = if (self.headPath()) |p| blk: {
            defer self.allocator.free(p);
            break :blk loadHead(self.allocator, p, self.hmac_key);
        } else |_| .unreadable;
        const mirror: HeadStatus = if (self.mirror_path) |m| loadHead(self.allocator, m, self.hmac_key) else .missing;
        return reconcileHeads(primary, mirror);
    }

    const Pending = struct {
        event: []const u8,
        payload: []u8,
    };

    fn pushAnomaly(self: *AuditLogger, list: *std.ArrayList(Pending), anomaly: Anomaly) !void {
        const payload = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(anomaly, .{ .emit_null_optional_fields = false })});
        errdefer self.allocator.free(payload);
        try list.append(self.allocator, .{ .event = anomaly_event, .payload = payload });
    }

    fn appendRecords(self: *AuditLogger, ts: i64, day: i64, recs: []const Rec, written: *std.ArrayList(Entry)) !void {
        const view = self.currentHead();

        const day_path = try dayFilePath(self.allocator, self.log_dir, day);
        defer self.allocator.free(day_path);
        const file = try self.openDayFile(day_path);
        defer file.close(rt.io);
        const size = try file.length(rt.io);

        var internal: std.ArrayList(Pending) = .empty;
        defer {
            for (internal.items) |p| self.allocator.free(p.payload);
            internal.deinit(self.allocator);
        }

        var prev_hash: [32]u8 = zero_hash;
        var line: u64 = 0;
        var seq: u64 = if (view.head) |h| h.seq else 0;
        const pruned_before = @max(if (view.head) |h| h.pruned_before else 0, self.pruned_before_hint);
        var torn = false;

        if (size == 0) {
            // A fresh day file opens with a link to where the chain ended,
            // so a whole day deleted from the middle leaves a dangling link.
            var link: LinkPayload = .{ .key_id = std.fmt.bytesToHex(self.key_id, .lower) };
            var prev: ?PrevFile = null;
            if (view.head) |h| {
                prev = .{ .day = h.day, .line = h.line, .size = h.size, .hash = h.last_hash };
            } else if (try self.latestDayFileBefore(day)) |older| {
                prev = older;
            }
            if (prev) |p| {
                prev_hash = p.hash;
                link.prev_day = p.day;
                link.prev_line = p.line;
                link.prev_size = p.size;
                link.prev_hash = std.fmt.bytesToHex(p.hash, .lower);
            }
            if (self.pending_reset) |r| link.reset = resetPayload(r);
            const link_json = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(link, .{ .emit_null_optional_fields = false })});
            errdefer self.allocator.free(link_json);
            try internal.append(self.allocator, .{ .event = chain_event, .payload = link_json });

            if (view.head) |h| {
                if (h.day == day) {
                    try self.pushAnomaly(&internal, .{
                        .kind = "day_file_emptied",
                        .detail = "today's audit file was empty or missing although the sealed head records entries in it",
                        .day = day,
                        .expected_line = h.line,
                        .expected_size = h.size,
                    });
                } else if (h.day >= pruned_before and !self.dayFileExists(h.day)) {
                    try self.pushAnomaly(&internal, .{
                        .kind = "day_file_missing",
                        .detail = "the day file the sealed head points at is gone",
                        .day = h.day,
                        .expected_line = h.line,
                        .expected_size = h.size,
                    });
                }
            }
        } else if (view.head != null and view.head.?.day == day and view.head.?.size == size) {
            prev_hash = view.head.?.last_hash;
            line = view.head.?.line;
        } else {
            // The head does not describe this file (first write after an
            // upgrade, a writer that stopped before moving the head, an old
            // zcode writing without the lock, or a cut): read the file.
            const tail = try scanFile(file, size);
            prev_hash = tail.last_hash;
            line = tail.lines;
            if (tail.torn_bytes > 0) {
                torn = true;
                line += 1;
                try self.pushAnomaly(&internal, .{
                    .kind = "torn_line",
                    .detail = "the file ended in a partial line (an interrupted write); it was closed off and left in place",
                    .day = day,
                    .found_line = line,
                    .bytes = tail.torn_bytes,
                });
            }
            if (view.head) |h| {
                if (h.day == day and size < h.size) {
                    try self.pushAnomaly(&internal, .{
                        .kind = "truncated",
                        .detail = "the audit file is shorter than the sealed head records; entries were removed from its end",
                        .day = day,
                        .expected_line = h.line,
                        .expected_size = h.size,
                        .found_line = tail.lines,
                        .found_size = size,
                    });
                }
            }
            if (view.head == null and self.pending_reset == null) {
                // No sealed head at all: this is a file an older zcode wrote
                // (or the head was lost). Mark where anchored writing starts,
                // so verification holds everything after this line to the
                // full standard and only the part before it is "legacy".
                const anchor_json = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(LinkPayload{
                    .key_id = std.fmt.bytesToHex(self.key_id, .lower),
                    .prev_day = day,
                    .prev_line = line,
                    .prev_size = size,
                    .prev_hash = std.fmt.bytesToHex(prev_hash, .lower),
                    .anchored_from = line + 1,
                }, .{ .emit_null_optional_fields = false })});
                errdefer self.allocator.free(anchor_json);
                try internal.append(self.allocator, .{ .event = chain_event, .payload = anchor_json });
            }
            if (self.pending_reset) |r| {
                const reset_json = try std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(LinkPayload{
                    .key_id = std.fmt.bytesToHex(self.key_id, .lower),
                    .prev_day = day,
                    .prev_line = line,
                    .prev_size = size,
                    .prev_hash = std.fmt.bytesToHex(prev_hash, .lower),
                    .reset = resetPayload(r),
                }, .{ .emit_null_optional_fields = false })});
                errdefer self.allocator.free(reset_json);
                try internal.append(self.allocator, .{ .event = chain_event, .payload = reset_json });
            }
        }

        if (view.primary_bad_seal) try self.pushAnomaly(&internal, .{
            .kind = "head_seal_broken",
            .detail = "audit.head did not match its MAC (it was edited); the chain continued from the log itself",
        });
        if (view.rolled_back) try self.pushAnomaly(&internal, .{
            .kind = "head_rolled_back",
            .detail = "audit.head was older than its mirror outside the log directory",
        });
        if (view.primary_missing) try self.pushAnomaly(&internal, .{
            .kind = "head_missing",
            .detail = "audit.head was gone; the chain continued from its mirror outside the log directory",
        });
        if (view.foreign != null and view.head == null and self.pending_reset == null) try self.pushAnomaly(&internal, .{
            .kind = "key_replaced",
            .detail = "the sealed head was written under a different hmac.key; the key was replaced",
        });
        if (self.failed_writes > 0) try self.pushAnomaly(&internal, .{
            .kind = "write_failed",
            .detail = self.last_failure_name,
            .count = self.failed_writes,
            .first_ts = self.first_failure_ts,
        });

        // Serialise everything, then append it with ONE write so another
        // writer that ignores the lock (an older zcode) cannot interleave.
        var buf = std_io.StringBuilder.init(self.allocator);
        defer buf.deinit();
        if (torn) try buf.append('\n');

        const start_len = written.items.len;
        errdefer {
            for (written.items[start_len..]) |*e| e.deinit();
            written.shrinkRetainingCapacity(start_len);
        }
        for (internal.items) |p| {
            try self.serializeOne(ts, day, p.event, p.payload, &prev_hash, &line, &seq, &buf, written);
        }
        for (recs) |r| {
            try self.serializeOne(ts, day, r.event, r.payload, &prev_hash, &line, &seq, &buf, written);
        }

        writeAppend(file, size, buf.items()) catch |err| {
            // Never leave half a line behind for the next writer to chain on.
            file.setLength(rt.io, size) catch {};
            return err;
        };
        // The bytes are in the file; a failed fsync is not a lost entry.
        file.sync(rt.io) catch {};

        const new_head: Head = .{
            .day = day,
            .line = line,
            .size = size + buf.items().len,
            .last_hash = prev_hash,
            .seq = seq,
            .pruned_before = pruned_before,
            .key_id = self.key_id,
            .ts = ts,
        };
        self.writeHeads(new_head);
        const mac_hex = std.fmt.bytesToHex(headMac(self.hmac_key, new_head), .lower);
        for (written.items[start_len..]) |*e| e.chain.anchor_mac = mac_hex;

        self.pending_reset = null;
        self.failed_writes = 0;
        self.first_failure_ts = 0;
        self.warned_write_failure = false;
    }

    fn serializeOne(
        self: *AuditLogger,
        ts: i64,
        day: i64,
        event: []const u8,
        payload: []const u8,
        prev_hash: *[32]u8,
        line: *u64,
        seq: *u64,
        buf: *std_io.StringBuilder,
        written: *std.ArrayList(Entry),
    ) !void {
        const hmac_hex = try computeEntryHmac(self.allocator, self.hmac_key, prev_hash.*, ts, event, payload, self.attribution);
        errdefer self.allocator.free(hmac_hex);

        // Stage the JSON into a scratch buffer so we can run the
        // ndjson-safe post-processor over it before appending to the
        // file. Escapes U+2028/U+2029 so external log-shippers that
        // split on ECMA-262 line terminators don't chop a line in
        // half when the payload happens to contain one of those
        // code points. Matches the reference's ndjsonSafeStringify.
        var scratch = std_io.StringBuilder.init(self.allocator);
        defer scratch.deinit();
        if (self.attribution.isEmpty()) {
            try scratch.writer().print("{f}", .{std.json.fmt(.{
                .ts = ts,
                .event = event,
                .payload = payload,
                .hmac = hmac_hex,
            }, .{})});
        } else {
            try scratch.writer().print("{f}", .{std.json.fmt(.{
                .ts = ts,
                .event = event,
                .payload = payload,
                .hmac = hmac_hex,
                .actor = .{
                    .host = self.attribution.host,
                    .user = self.attribution.user,
                    .pid = self.attribution.pid,
                    .version = self.attribution.version,
                    .session = self.attribution.session_id,
                },
            }, .{})});
        }
        const line_start = buf.items().len;
        try parse_helpers.appendNdjsonSafe(buf, scratch.items());
        try buf.append('\n');

        var next: [32]u8 = undefined;
        Sha256.hash(buf.items()[line_start..], &next, .{});
        line.* += 1;
        seq.* += 1;

        const payload_copy = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(payload_copy);
        try written.append(self.allocator, .{
            .allocator = self.allocator,
            .ts = ts,
            .event = event,
            .payload = payload_copy,
            .hmac = hmac_hex,
            .actor = self.attribution,
            .chain = .{
                .day = day,
                .line = line.*,
                .seq = seq.*,
                .prev_hash = std.fmt.bytesToHex(prev_hash.*, .lower),
                .hash = std.fmt.bytesToHex(next, .lower),
            },
        });
        prev_hash.* = next;
    }

    fn writeHeads(self: *AuditLogger, head: Head) void {
        const bytes = serializeHead(self.allocator, self.hmac_key, head) catch return;
        defer self.allocator.free(bytes);
        var failed: ?anyerror = null;
        if (self.headPath()) |p| {
            defer self.allocator.free(p);
            writeFileAtomic(self.allocator, p, bytes) catch |err| {
                failed = err;
            };
        } else |err| failed = err;
        if (self.mirror_path) |m| writeFileAtomic(self.allocator, m, bytes) catch |err| {
            failed = err;
        };
        if (failed) |err| {
            // The entry itself is on disk; a stale head only sends the next
            // writer down the slow path. Say so once.
            if (!self.warned_head_write) {
                self.warned_head_write = true;
                std.log.warn("audit: could not update the sealed head ({s}); truncation of the newest entries is not detectable until it can be written", .{@errorName(err)});
            }
        }
    }

    fn openDayFile(self: *AuditLogger, path: []const u8) !std.Io.File {
        const file = openAppendFile(self.allocator, path) catch |err| switch (err) {
            error.FileNotFound => blk: {
                // The directory was removed under a running process.
                try paths.ensureDir(self.log_dir);
                break :blk try openAppendFile(self.allocator, path);
            },
            else => return err,
        };
        // The file may predate this version with wider permissions; the
        // create path already used 0600.
        file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch {};
        return file;
    }

    fn dayFileExists(self: *AuditLogger, day: i64) bool {
        const path = dayFilePath(self.allocator, self.log_dir, day) catch return true;
        defer self.allocator.free(path);
        _ = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch return false;
        return true;
    }

    /// The newest day file before `day`, read in full: where a chain whose
    /// head is gone (first run after an upgrade, or a lost head) continues.
    fn latestDayFileBefore(self: *AuditLogger, day: i64) !?PrevFile {
        var dir = std.Io.Dir.cwd().openDir(rt.io, self.log_dir, .{ .iterate = true }) catch return null;
        defer dir.close(rt.io);
        var best: ?i64 = null;
        var it = dir.iterate();
        while (try it.next(rt.io)) |entry| {
            if (entry.kind != .file) continue;
            const bucket = dayOfFileName(entry.name) orelse continue;
            if (bucket >= day) continue;
            if (best == null or bucket > best.?) best = bucket;
        }
        const older = best orelse return null;
        const path = try dayFilePath(self.allocator, self.log_dir, older);
        defer self.allocator.free(path);
        const file = std.Io.Dir.cwd().openFile(rt.io, path, .{}) catch return null;
        defer file.close(rt.io);
        const size = try file.length(rt.io);
        const tail = try scanFile(file, size);
        return .{ .day = older, .line = tail.lines, .size = size, .hash = tail.last_hash };
    }

    const DirLock = struct {
        file: ?std.Io.File,

        fn release(self: *DirLock) void {
            if (self.file) |f| {
                f.unlock(rt.io);
                f.close(rt.io);
            }
            self.file = null;
        }
    };

    fn acquireLock(self: *AuditLogger) DirLock {
        const path = std.fs.path.join(self.allocator, &.{ self.log_dir, lock_file_name }) catch return .{ .file = null };
        defer self.allocator.free(path);
        const opts: std.Io.Dir.CreateFileOptions = .{ .truncate = false, .permissions = std.Io.File.Permissions.fromMode(0o600) };
        const file = std.Io.Dir.cwd().createFile(rt.io, path, opts) catch blk: {
            paths.ensureDir(self.log_dir) catch return .{ .file = null };
            break :blk std.Io.Dir.cwd().createFile(rt.io, path, opts) catch return .{ .file = null };
        };
        const deadline = clock.monotonicNanos() + self.lock_timeout_ms * std.time.ns_per_ms;
        var backoff: u64 = 100 * std.time.ns_per_us;
        while (true) {
            if (file.tryLock(rt.io, .exclusive) catch false) return .{ .file = file };
            if (clock.monotonicNanos() >= deadline) break;
            clock.sleepNanos(backoff);
            backoff = @min(backoff * 2, 20 * std.time.ns_per_ms);
        }
        file.close(rt.io);
        if (!self.warned_lock_timeout) {
            self.warned_lock_timeout = true;
            std.log.warn("audit: another process held {s}/{s} for {d} ms; writing without it (if that process is writing too, `zcode audit verify` will show a chain break)", .{ self.log_dir, lock_file_name, self.lock_timeout_ms });
        }
        return .{ .file = null };
    }
};

const max_open_calls = 64;

const OpenCall = struct {
    key: [32]u8,
    id: [16]u8,
};

fn openCallKey(tool_name: []const u8, args_sha256: []const u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update(tool_name);
    h.update("\x1f");
    h.update(args_sha256);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// What to tell the operator when the logger could not start, chosen from
/// the actual error. Never "delete hmac.key": that would make every entry
/// written under it unverifiable.
pub fn startupProblem(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "the log directory is not writable by you; check its owner and mode",
        error.NoSpaceLeft, error.DiskQuota => "the disk is full; free some space",
        error.InvalidHmacKey => "hmac.key is not 32 bytes; restore it from a backup (entries written under it cannot be verified without it)",
        error.InsecureHmacKeyPermissions => "hmac.key is readable or writable by other users; run `chmod 600` on it",
        else => "check that the log directory exists and is writable",
    };
}

/// Health of the process logger, for the doctor. Null when none is installed.
pub const ProcessHealth = struct {
    health: AuditLogger.Health,
    log_dir: []const u8,
    fail_closed: bool,
};

pub fn processLoggerHealth() ?ProcessHealth {
    const logger = process_logger orelse return null;
    return .{ .health = logger.health(), .log_dir = logger.log_dir, .fail_closed = logger.fail_closed };
}

const PrevFile = struct {
    day: i64,
    line: u64,
    size: u64,
    hash: [32]u8,
};

/// Payload of an `audit.chain` record. The first line of every day file is
/// one; a mid-file one only ever carries `reset`.
const LinkPayload = struct {
    v: u32 = 2,
    prev_day: ?i64 = null,
    prev_line: ?u64 = null,
    prev_size: ?u64 = null,
    prev_hash: ?[64]u8 = null,
    key_id: [16]u8,
    reset: ?ResetPayload = null,
    /// Set on a mid-file record that starts anchored writing in a file with
    /// no sealed head (one written by zcode 0.12.117 or earlier).
    anchored_from: ?u64 = null,
};

const ResetPayload = struct {
    reason: []const u8 = "hmac.key was missing while an earlier audit log or sealed head existed",
    previous_files: usize = 0,
    previous_day: ?i64 = null,
    previous_line: ?u64 = null,
    previous_seq: ?u64 = null,
    previous_key_id: ?[16]u8 = null,
};

fn resetPayload(r: ResetInfo) ResetPayload {
    var out: ResetPayload = .{ .previous_files = r.previous_files };
    if (r.previous) |h| {
        out.previous_day = h.day;
        out.previous_line = h.line;
        out.previous_seq = h.seq;
        out.previous_key_id = std.fmt.bytesToHex(h.key_id, .lower);
    }
    return out;
}

const Anomaly = struct {
    kind: []const u8,
    detail: []const u8,
    day: ?i64 = null,
    expected_line: ?u64 = null,
    expected_size: ?u64 = null,
    found_line: ?u64 = null,
    found_size: ?u64 = null,
    bytes: ?u64 = null,
    count: ?u64 = null,
    first_ts: ?i64 = null,
};

fn readHeadUnverified(allocator: std.mem.Allocator, path: []const u8) ?Head {
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(4096)) catch return null;
    defer allocator.free(bytes);
    const hf = parseHeadBytes(allocator, bytes) orelse return null;
    return hf.head;
}

fn countDayFiles(allocator: std.mem.Allocator, log_dir: []const u8) usize {
    _ = allocator;
    var dir = std.Io.Dir.cwd().openDir(rt.io, log_dir, .{ .iterate = true }) catch return 0;
    defer dir.close(rt.io);
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(rt.io) catch null) |entry| {
        if (entry.kind == .file and dayOfFileName(entry.name) != null) n += 1;
    }
    return n;
}

/// `audit-<bucket>.jsonl` -> bucket.
pub fn dayOfFileName(name: []const u8) ?i64 {
    if (!std.mem.startsWith(u8, name, "audit-")) return null;
    if (!std.mem.endsWith(u8, name, ".jsonl")) return null;
    if (name.len <= "audit-".len + ".jsonl".len) return null;
    return std.fmt.parseInt(i64, name["audit-".len .. name.len - ".jsonl".len], 10) catch null;
}

pub fn dayFilePath(allocator: std.mem.Allocator, log_dir: []const u8, day: i64) ![]u8 {
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "audit-{d}.jsonl", .{day});
    return std.fs.path.join(allocator, &.{ log_dir, name });
}

fn openAppendFile(allocator: std.mem.Allocator, path: []const u8) !std.Io.File {
    if (builtin.os.tag == .windows) {
        return std.Io.Dir.cwd().createFile(rt.io, path, .{ .read = true, .truncate = false, .permissions = std.Io.File.Permissions.fromMode(0o600) });
    }
    // O_APPEND: even a writer that does not take the lock (an older zcode)
    // cannot land in the middle of this process's line.
    const flags: std.posix.O = .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .APPEND = true,
    };
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const fd = std.c.open(path_z.ptr, @bitCast(flags), @as(c_uint, 0o600));
    if (fd < 0) {
        // Keep the reason: "No space left" and "Permission denied" need
        // different fixes, and the warning names the error.
        return switch (std.posix.errno(fd)) {
            .NOENT => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            .NOSPC => error.NoSpaceLeft,
            .ROFS => error.ReadOnlyFileSystem,
            .NOTDIR => error.NotDir,
            .ISDIR => error.IsDir,
            else => error.OpenFailed,
        };
    }
    return std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
}

fn writeAppend(file: std.Io.File, size: u64, bytes: []const u8) !void {
    if (builtin.os.tag == .windows) return file.writePositionalAll(rt.io, bytes, size);
    return file.writeStreamingAll(rt.io, bytes);
}

const TailInfo = struct {
    /// SHA-256 of the last non-empty complete line, newline included.
    last_hash: [32]u8,
    /// Non-empty complete lines (what the verifier counts).
    lines: u64,
    /// Bytes after the last newline: a partial line.
    torn_bytes: u64,
};

/// Read a whole day file once, in fixed chunks: count its lines and hash
/// its last complete one. No cap on line length, so a 100 KiB tool output
/// on the last line no longer restarts the chain from zero.
fn scanFile(file: std.Io.File, size: u64) !TailInfo {
    var buf: [64 * 1024]u8 = undefined;
    var off: u64 = 0;
    var lines: u64 = 0;
    var line_start: u64 = 0;
    var last_start: u64 = 0;
    var last_end: u64 = 0; // exclusive, newline included; 0 = none
    var last_nl_end: u64 = 0;
    while (off < size) {
        const want: usize = @intCast(@min(@as(u64, buf.len), size - off));
        const n = try file.readPositionalAll(rt.io, buf[0..want], off);
        if (n == 0) break;
        for (buf[0..n], 0..) |b, k| {
            if (b != '\n') continue;
            const nl = off + k;
            if (nl > line_start) {
                lines += 1;
                last_start = line_start;
                last_end = nl + 1;
            }
            line_start = nl + 1;
            last_nl_end = nl + 1;
        }
        off += n;
    }
    var out: TailInfo = .{ .last_hash = zero_hash, .lines = lines, .torn_bytes = size - last_nl_end };
    if (last_end == 0) return out;
    var h = Sha256.init(.{});
    var pos = last_start;
    while (pos < last_end) {
        const want: usize = @intCast(@min(@as(u64, buf.len), last_end - pos));
        const n = try file.readPositionalAll(rt.io, buf[0..want], pos);
        if (n == 0) break;
        h.update(buf[0..n]);
        pos += n;
    }
    h.final(&out.last_hash);
    return out;
}

fn writeFileAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    var nonce: [8]u8 = undefined;
    rng.secureBytes(&nonce);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{x}", .{ target, std.mem.readInt(u64, &nonce, .little) });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};
    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
    }
    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

/// POST one written entry to the control plane. Best effort: the local line
/// is the record of truth, and `syncAuditEntry` reports its own failures.
fn shipEntry(allocator: std.mem.Allocator, r: Remote, entry: *const Entry) void {
    const control_plane = @import("control_plane.zig");
    control_plane.syncAuditEntry(allocator, r.url, r.token, entry) catch |err| {
        std.log.warn("audit sync failed: {s}", .{@errorName(err)});
        // Also record to the in-memory error ring so `/errors` (or a bug
        // report attachment) can surface this without --verbose.
        var msg_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "control-plane audit sync failed: {s}", .{@errorName(err)}) catch "control-plane audit sync failed";
        @import("error_log.zig").record(allocator, msg) catch {};
    };
}

// ---------------------------------------------------------------------------
// Process-wide audit hook
// ---------------------------------------------------------------------------

/// The logger `main` installed for this process, if any. Lets modules that
/// are not handed a logger (config writes, the keychain, policy sync) record
/// a security event with one call.
var process_logger: ?*AuditLogger = null;
var pending_lock: std.Io.Mutex = .init;
const max_pending = 16;
const PendingEvent = struct { event: []const u8, payload: []u8 };
var pending_events: [max_pending]PendingEvent = undefined;
var pending_len: usize = 0;

/// Install `logger` as the process's audit sink and write the events that
/// were recorded before it existed (policy and managed-settings sync run
/// before the logger starts).
pub fn installProcessLogger(logger: *AuditLogger) void {
    pending_lock.lockUncancelable(rt.io);
    process_logger = logger;
    var queued: [max_pending]PendingEvent = undefined;
    const n = pending_len;
    @memcpy(queued[0..n], pending_events[0..n]);
    pending_len = 0;
    pending_lock.unlock(rt.io);
    for (queued[0..n]) |q| {
        logger.log(q.event, q.payload) catch {};
        std.heap.page_allocator.free(q.payload);
    }
}

/// Record one security event through the process logger. `event` must be a
/// static string; `payload` is copied. Never fails: a failed write is
/// reported by the logger itself. Before a logger is installed the event is
/// queued (up to 16), so early startup steps are not lost.
pub fn recordEvent(event: []const u8, payload: []const u8) void {
    pending_lock.lockUncancelable(rt.io);
    const logger = process_logger;
    if (logger == null) {
        defer pending_lock.unlock(rt.io);
        if (pending_len >= max_pending) return;
        const copy = std.heap.page_allocator.dupe(u8, payload) catch return;
        pending_events[pending_len] = .{ .event = event, .payload = copy };
        pending_len += 1;
        return;
    }
    pending_lock.unlock(rt.io);
    logger.?.log(event, payload) catch {};
}

/// `recordEvent` with the payload built from `fields` (any struct
/// `std.json.fmt` accepts).
pub fn recordEventFields(event: []const u8, fields: anytype) void {
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print("{f}", .{std.json.fmt(fields, .{})}) catch {
        const owned = std.fmt.allocPrint(std.heap.page_allocator, "{f}", .{std.json.fmt(fields, .{})}) catch return;
        defer std.heap.page_allocator.free(owned);
        recordEvent(event, owned);
        return;
    };
    recordEvent(event, w.buffered());
}

// ---------------------------------------------------------------------------
// Prompt digests
// ---------------------------------------------------------------------------

/// What one `model_prompt` record carries about the prompt: its digest and
/// length always, and -- when bodies are logged at all -- only the part that
/// changed since the previous round. The rendered prompt holds the whole
/// conversation, so logging it each round made the log grow with the square
/// of the conversation length. A round mostly inserts history between an
/// unchanged head (system prompt, tools) and an unchanged tail (the current
/// request), so the change is what lies between the longest common prefix
/// and the longest common suffix with the previous round's prompt:
///
///   prompt = previous[0..offset] ++ delta ++ previous[previous.len - tail ..]
pub const PromptDelta = struct {
    /// The previous round's prompt, kept only while bodies are logged.
    prev: []u8 = &.{},

    pub const Step = struct {
        /// Bytes at the start kept from the previous prompt; 0 on the
        /// first round.
        offset: usize,
        /// Bytes at the end kept from the previous prompt.
        tail: usize,
        sha256: [32]u8,

        /// The part of `full` that is new this round.
        pub fn delta(self: Step, full: []const u8) []const u8 {
            return full[self.offset .. full.len - self.tail];
        }
    };

    /// `keep` is false when bodies are redacted: nothing is kept and the
    /// step is the whole prompt (only its digest and length are logged).
    pub fn advance(self: *PromptDelta, allocator: std.mem.Allocator, full: []const u8, keep: bool) Step {
        var whole: [32]u8 = undefined;
        Sha256.hash(full, &whole, .{});
        if (!keep) {
            self.deinit(allocator);
            return .{ .offset = 0, .tail = 0, .sha256 = whole };
        }
        const prev = self.prev;
        var offset: usize = 0;
        const limit = @min(prev.len, full.len);
        while (offset < limit and prev[offset] == full[offset]) : (offset += 1) {}
        // Never split a UTF-8 sequence.
        while (offset > 0 and offset < full.len and (full[offset] & 0xc0) == 0x80) : (offset -= 1) {}
        var tail: usize = 0;
        const tail_limit = @min(prev.len - offset, full.len - offset);
        while (tail < tail_limit and prev[prev.len - 1 - tail] == full[full.len - 1 - tail]) : (tail += 1) {}
        var end = full.len - tail;
        while (end < full.len and (full[end] & 0xc0) == 0x80) : (end += 1) {}
        tail = full.len - end;

        if (allocator.dupe(u8, full)) |copy| {
            self.deinit(allocator);
            self.prev = copy;
        } else |_| {
            // Out of memory: log this round whole next time rather than fail.
            self.deinit(allocator);
        }
        return .{ .offset = offset, .tail = tail, .sha256 = whole };
    }

    pub fn deinit(self: *PromptDelta, allocator: std.mem.Allocator) void {
        if (self.prev.len > 0) allocator.free(self.prev);
        self.prev = &.{};
    }
};

/// Hex SHA-256 of `bytes`.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

// ---------------------------------------------------------------------------
// Attribution helpers
// ---------------------------------------------------------------------------

fn currentPid() i64 {
    return switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

fn hostnameAlloc(allocator: std.mem.Allocator) ![]u8 {
    var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const name = try std.posix.gethostname(&buf);
    return allocator.dupe(u8, name);
}

/// The OS principal the process runs as. `USER` / `LOGNAME` when set (an
/// operator-visible name), otherwise the numeric uid, which always
/// resolves and is what a SIEM can join against.
fn osUserAlloc(allocator: std.mem.Allocator) ![]u8 {
    const env_mod = @import("env.zig");
    if (env_mod.getenv("USER")) |value| {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    }
    if (env_mod.getenv("LOGNAME")) |value| {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    }
    const uid: u32 = switch (builtin.os.tag) {
        .linux => std.os.linux.getuid(),
        else => std.c.getuid(),
    };
    return std.fmt.allocPrint(allocator, "uid:{d}", .{uid});
}

// ---------------------------------------------------------------------------
// HMAC + key
// ---------------------------------------------------------------------------

/// Constant-time byte-slice equality. The length check is intentionally
/// non-constant-time -- HMAC outputs are a fixed 64-hex-char width here,
/// so a length mismatch means a corrupted line, not a timing oracle for
/// a secret. The per-byte loop accumulates differences via XOR | OR
/// instead of returning early on the first mismatch, which is the
/// standard pattern for HMAC compare.
fn constantTimeBytesEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

fn computeEntryHmac(
    allocator: std.mem.Allocator,
    key: [32]u8,
    prev_hash: [32]u8,
    ts: i64,
    event: []const u8,
    payload: []const u8,
    actor: Attribution,
) ![]u8 {
    const digest = entryHmac(key, prev_hash, ts, event, payload, actor);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

fn entryHmac(
    key: [32]u8,
    prev_hash: [32]u8,
    ts: i64,
    event: []const u8,
    payload: []const u8,
    actor: Attribution,
) [32]u8 {
    var hasher = HmacSha256.init(&key);
    hasher.update(&prev_hash);
    var ts_buf: [20]u8 = undefined;
    const ts_str = std.fmt.bufPrint(&ts_buf, "{d}", .{ts}) catch "0";
    hasher.update(ts_str);
    hasher.update(event);
    hasher.update(payload);
    // The attribution envelope is covered by the HMAC so a line cannot be
    // re-attributed to another host/user/session without detection. An
    // empty attribution contributes nothing, which keeps every entry
    // written before the envelope existed verifiable unchanged. Fields
    // are separated by 0x1f so adjacent values cannot be re-partitioned.
    if (!actor.isEmpty()) {
        var pid_buf: [20]u8 = undefined;
        const pid_str = std.fmt.bufPrint(&pid_buf, "{d}", .{actor.pid}) catch "0";
        for ([_][]const u8{ actor.host, actor.user, pid_str, actor.version, actor.session_id }) |field| {
            hasher.update("\x1f");
            hasher.update(field);
        }
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

/// Load an HMAC key without creating one. Returns `error.HmacKeyMissing`
/// when the file does not exist, `error.InvalidHmacKey` when it is not
/// exactly 32 bytes, and `error.InsecureHmacKeyPermissions` when
/// group/world can read or write it. Verification uses it, so it never
/// writes anything.
pub fn loadHmacKeyFile(allocator: std.mem.Allocator, key_path: []const u8) ![32]u8 {
    try validateHmacKeyFilePermissions(key_path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, key_path, allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => return error.HmacKeyMissing,
        else => return err,
    };
    defer allocator.free(bytes);
    return parseHmacKeyBytes(bytes);
}

fn loadHmacKeyReadOnly(allocator: std.mem.Allocator, log_dir: []const u8) ![32]u8 {
    const key_path = try std.fs.path.join(allocator, &.{ log_dir, key_file_name });
    defer allocator.free(key_path);
    return loadHmacKeyFile(allocator, key_path);
}

const LoadedKey = struct {
    key: [32]u8,
    created: bool,
};

fn loadOrCreateHmacKey(allocator: std.mem.Allocator, log_dir: []const u8) !LoadedKey {
    const key_path = try std.fs.path.join(allocator, &.{ log_dir, key_file_name });
    defer allocator.free(key_path);

    if (std.Io.Dir.cwd().readFileAlloc(rt.io, key_path, allocator, .limited(4096))) |bytes| {
        defer allocator.free(bytes);
        try validateHmacKeyFilePermissions(key_path);
        return .{ .key = try parseHmacKeyBytes(bytes), .created = false };
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    // Several sessions can start at once on a fresh home. Each used to write a
    // key of its own, the last one won, and everything the others had already
    // recorded failed `zcode audit verify`. So: one creator at a time, and look
    // again once it is our turn.
    const parent = std.fs.path.dirname(key_path) orelse return error.InvalidPath;
    try paths.ensureDir(parent);
    var lock = try @import("state_file.zig").Lock.hold(allocator, key_path);
    defer lock.release();
    if (loadHmacKeyFile(allocator, key_path)) |existing| {
        return .{ .key = existing, .created = false };
    } else |err| switch (err) {
        error.HmacKeyMissing => {},
        else => return err,
    }

    // Generate new key.
    var key: [32]u8 = undefined;
    rng.secureBytes(&key);

    // Atomic write: a SIGINT between createFile (which truncates to
    // 0 bytes) and writeAll would leave a 0-byte hmac.key, and on
    // next start loadOrCreateHmacKey would generate a *new* random
    // key -- silently invalidating the HMAC chain over every prior
    // audit entry, the exact tamper-evidence signal we built the
    // chain for. Same pattern as src/core/keychain.zig::loadOrCreateSeed.
    try writeFileAtomic(allocator, key_path, &key);
    return .{ .key = key, .created = true };
}

fn parseHmacKeyBytes(bytes: []const u8) ![32]u8 {
    if (bytes.len != 32) return error.InvalidHmacKey;
    var key: [32]u8 = undefined;
    @memcpy(&key, bytes[0..32]);
    return key;
}

fn validateHmacKeyFilePermissions(key_path: []const u8) !void {
    const stat = std.Io.Dir.cwd().statFile(rt.io, key_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.HmacKeyMissing,
        else => return err,
    };
    if ((stat.permissions.toMode() & 0o077) != 0) return error.InsecureHmacKeyPermissions;
}

// ---------------------------------------------------------------------------
// Privacy redaction
// ---------------------------------------------------------------------------

/// Privacy-mode redaction, fail-closed.
///
/// A payload that is NOT a JSON object is un-redactable by key and used
/// to be copied through verbatim -- which is exactly how `model_prompt` /
/// `model_response` (bare prompt text) leaked the whole prompt into the
/// audit log with `privacy_redact_prompt_bodies = true` set and
/// `doctor enterprise` reporting PASS. Anything that is not a JSON object
/// is replaced wholesale. (`logEntry` wraps every non-object payload under
/// `text` first, so through the logger this only ever sees objects.)
///
/// Within a JSON object the redaction is *structural*, not textual: the
/// payload is parsed and every value under a body-bearing key is replaced
/// with the sentinel whatever its JSON type. The textual pass it replaced
/// only blanked a value when the byte after the colon was `"`, and
/// `std.json` serialises a `[]const u8` that fails `utf8ValidateSlice` as
/// an *array of byte integers* rather than a string -- so a prompt
/// containing a single invalid UTF-8 byte came out as
/// `{"prompt":[83,69,67,...]}` and sailed through fully recoverable. Any
/// non-string body (array, object, number) is now blanked too, so a
/// serialiser quirk cannot reopen that hole.
///
/// If the payload does not parse (OOM, depth limit, malformed), it is
/// blanked wholesale rather than passed through.
fn redactForPrivacy(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    if (payload.len == 0) return allocator.dupe(u8, "");
    if (!isJsonObject(allocator, payload)) return allocator.dupe(u8, redacted_body_sentinel);
    return redactBodiesStructural(allocator, payload) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => allocator.dupe(u8, redacted_body_sentinel),
    };
}

fn isJsonObject(allocator: std.mem.Allocator, payload: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, payload, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return false;
    return std.json.validate(allocator, payload) catch false;
}

/// JSON keys whose value is model-facing text (or a model-facing blob)
/// and must not survive privacy mode.
const sensitive_body_keys = [_][]const u8{
    "prompt",
    "text",
    "content",
    "input",
    "output",
    "response",
    "message",
    "body",
    "system",
    "user_message",
    "assistant_message",
    // Tool arguments and MCP notification params are model-facing
    // text just like a prompt body: the audit log records them so an
    // auditor can see which command ran, and privacy mode has to be
    // able to take them back out again.
    "args",
    "params",
    // The preprocessor's focus directive restates the user's prompt.
    "focus",
};

fn isSensitiveBodyKey(key: []const u8) bool {
    for (sensitive_body_keys) |candidate| {
        if (std.mem.eql(u8, key, candidate)) return true;
    }
    return false;
}

const redacted_body_sentinel = "[REDACTED-BODY]";

/// Parse `payload`, blank every body-bearing value at any depth and any
/// JSON type, and re-serialise. Caller owns the result.
fn redactBodiesStructural(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, payload, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
    defer parsed.deinit();
    if (parsed.value != .object) return error.NotAnObject;

    blankBodyValues(&parsed.value, 0);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var stringify = std.json.Stringify{ .writer = &out.writer };
    try stringify.write(parsed.value);
    return allocator.dupe(u8, out.written());
}

/// Recursively replace every value under a sensitive key with the
/// sentinel. Values are overwritten in place; the arena owned by the
/// `Parsed` still owns whatever they pointed at, so nothing leaks.
fn blankBodyValues(value: *std.json.Value, depth: usize) void {
    switch (value.*) {
        .object => |*obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (isSensitiveBodyKey(entry.key_ptr.*) or depth >= max_redact_depth) {
                    entry.value_ptr.* = .{ .string = redacted_body_sentinel };
                } else {
                    blankBodyValues(entry.value_ptr, depth + 1);
                }
            }
        },
        .array => |*arr| {
            for (arr.items) |*item| {
                if (depth >= max_redact_depth) {
                    item.* = .{ .string = redacted_body_sentinel };
                } else {
                    blankBodyValues(item, depth + 1);
                }
            }
        },
        else => {},
    }
}

/// Nesting deeper than this is not something zcode writes; it is blanked
/// rather than walked, so a hostile payload cannot exhaust the stack.
const max_redact_depth = 64;

// ---------------------------------------------------------------------------
// Secret redaction
// ---------------------------------------------------------------------------

const redacted_token = "[REDACTED]";

/// Remove secrets from one payload. A JSON payload is redacted
/// structurally: it is parsed, every decoded string (keys included) goes
/// through `redactTextAlloc`, every string under a key that names a
/// credential is replaced outright, and the result is re-serialised -- so
/// the output always parses as JSON again. The textual scan this replaced
/// ran over the *encoded* JSON and could start a match on the `n` of an
/// escaped `\n`, leaving `\[REDACTED]`: an invalid escape that broke the
/// SIEM's second-stage parse and then made privacy mode blank the whole
/// record, tool name and exit status included.
///
/// Anything that is not JSON is scanned as text.
pub fn redactSecrets(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    const trimmed = std.mem.trimStart(u8, payload, " \t\r\n");
    if (trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '[')) {
        if (redactJsonStructural(allocator, payload)) |out| {
            return out;
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        }
    }
    return redactTextAlloc(allocator, payload);
}

fn redactJsonStructural(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, payload, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
    defer parsed.deinit();
    const arena = parsed.arena.allocator();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var w = std.json.Stringify{ .writer = &out.writer };
    try writeRedactedValue(&w, arena, parsed.value, false, 0);
    return allocator.dupe(u8, out.written());
}

const WriteRedactedError = std.json.Stringify.Error || std.mem.Allocator.Error;

fn writeRedactedValue(w: *std.json.Stringify, arena: std.mem.Allocator, value: std.json.Value, under_secret_key: bool, depth: usize) WriteRedactedError!void {
    if (depth >= max_redact_depth) return w.write(redacted_token);
    switch (value) {
        .null, .bool, .integer, .float, .number_string => try w.write(value),
        .string => |s| {
            if (under_secret_key and s.len > 0) return w.write(redacted_token);
            try w.write(try redactTextAlloc(arena, s));
        },
        .array => |arr| {
            try w.beginArray();
            for (arr.items) |item| try writeRedactedValue(w, arena, item, under_secret_key, depth + 1);
            try w.endArray();
        },
        .object => |obj| {
            try w.beginObject();
            var it = obj.iterator();
            while (it.next()) |entry| {
                try w.objectField(try redactTextAlloc(arena, entry.key_ptr.*));
                const secret_key = under_secret_key or isSensitiveJsonKey(entry.key_ptr.*);
                try writeRedactedValue(w, arena, entry.value_ptr.*, secret_key, depth + 1);
            }
            try w.endObject();
        },
    }
}

/// A JSON key whose string value is a credential whatever it looks like:
/// catches provider tokens that match no known prefix (DeepSeek, Azure,
/// Groq, OpenRouter). Case-insensitive substring match.
fn isSensitiveJsonKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 64) return false;
    const patterns = [_][]const u8{
        "token",    "secret", "key",         "credential",
        "password", "passwd", "auth",        "authorization",
        "api_key",  "apikey", "private_key",
    };
    for (patterns) |p| {
        if (containsIgnoreCaseAscii(key, p)) return true;
    }
    return false;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isNameChar(c: u8) bool {
    return isWordChar(c) or c == '-';
}

fn isSecretChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn isB64Char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '+' or c == '/';
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or c == '+' or c == '/' or c == '=';
}

/// Redact secrets in decoded text. Linear in `text.len`: every rule either
/// consumes what it scanned or scans a bounded amount, and the two run
/// checks (long tokens, base64 blobs) are made once per run, at its start,
/// never again from inside it -- a megabyte of one repeated character or of
/// random base64 is a single pass.
pub fn redactTextAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len);

    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        const prev: u8 = if (i > 0) text[i - 1] else ' ';
        if (!isRuleStart(c, prev)) {
            // Copy up to the next place a rule could start in one go.
            var j = i + 1;
            while (j < text.len and !isRuleStart(text[j], text[j - 1])) : (j += 1) {}
            try out.appendSlice(allocator, text[i..j]);
            i = j;
            continue;
        }

        if (c == '-') {
            if (pemPrivateKeyEnd(text, i)) |end| {
                try out.appendSlice(allocator, redacted_token);
                i = end;
                continue;
            }
        }
        if (isNameChar(c) and !isNameChar(prev)) {
            if (try nameRules(allocator, &out, text, i)) |end| {
                i = end;
                continue;
            }
        }
        if (isWordChar(c) and !isWordChar(prev)) {
            if (prefixTokenEnd(text, i)) |end| {
                try out.appendSlice(allocator, redacted_token);
                i = end;
                continue;
            }
        }
        if (isB64Char(c) and !isB64Char(prev)) {
            const end = b64RunEnd(text, i);
            if (looksLikeBase64Secret(text[i..end])) {
                try out.appendSlice(allocator, redacted_token);
                i = end;
                continue;
            }
        }
        if (isSecretChar(c) and !isSecretChar(prev)) {
            var end = i;
            while (end < text.len and isSecretChar(text[end])) : (end += 1) {}
            if (looksLikeLongSecret(text[i..end])) {
                try out.appendSlice(allocator, redacted_token);
                i = end;
                continue;
            }
        }
        try out.append(allocator, c);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Could any rule in `redactTextAlloc` start at a character `c` preceded
/// by `prev`? Only run starts (and the `-` of a PEM armour line) can.
fn isRuleStart(c: u8, prev: u8) bool {
    if (c == '-') return true;
    if (isNameChar(c) and !isNameChar(prev)) return true;
    if (isWordChar(c) and !isWordChar(prev)) return true;
    if (isB64Char(c) and !isB64Char(prev)) return true;
    if (isSecretChar(c) and !isSecretChar(prev)) return true;
    return false;
}

/// `-----BEGIN ... PRIVATE KEY-----` through the matching END line (or the
/// end of the text when it is cut off). Certificates and public keys are
/// left alone.
fn pemPrivateKeyEnd(text: []const u8, i: usize) ?usize {
    const begin = "-----BEGIN ";
    if (!std.mem.startsWith(u8, text[i..], begin)) return null;
    const label_start = i + begin.len;
    const label_limit = @min(text.len, label_start + 64);
    const label_end = std.mem.indexOfPos(u8, text[0..label_limit], label_start, "-----") orelse return null;
    if (std.mem.indexOf(u8, text[label_start..label_end], "PRIVATE") == null) return null;
    const end_marker = std.mem.indexOfPos(u8, text, label_end + 5, "-----END ") orelse return text.len;
    const close_from = end_marker + "-----END ".len;
    const close_limit = @min(text.len, close_from + 64);
    const close = std.mem.indexOfPos(u8, text[0..close_limit], close_from, "-----") orelse return close_limit;
    return close + 5;
}

const TokenPrefix = struct { text: []const u8, min: usize };

/// Known credential prefixes, matched only at the start of a word (so
/// `task-list` does not hide an `sk-` key) and only when enough of a token
/// follows.
const token_prefixes = [_]TokenPrefix{
    .{ .text = "sk-", .min = 8 },      .{ .text = "AIza", .min = 20 },
    .{ .text = "xoxb-", .min = 8 },    .{ .text = "xoxp-", .min = 8 },
    .{ .text = "xoxa-", .min = 8 },    .{ .text = "xoxr-", .min = 8 },
    .{ .text = "xoxs-", .min = 8 },    .{ .text = "xapp-", .min = 8 },
    .{ .text = "ghp_", .min = 16 },    .{ .text = "gho_", .min = 16 },
    .{ .text = "ghu_", .min = 16 },    .{ .text = "ghs_", .min = 16 },
    .{ .text = "ghr_", .min = 16 },    .{ .text = "github_pat_", .min = 16 },
    .{ .text = "glpat-", .min = 12 },  .{ .text = "glu_", .min = 8 },
    .{ .text = "AKIA", .min = 8 },     .{ .text = "ASIA", .min = 8 },
    .{ .text = "sk_live_", .min = 8 }, .{ .text = "sk_test_", .min = 8 },
    .{ .text = "rk_live_", .min = 8 }, .{ .text = "rk_test_", .min = 8 },
    .{ .text = "pk_live_", .min = 8 }, .{ .text = "pk_test_", .min = 8 },
    .{ .text = "SG.", .min = 16 },     .{ .text = "npm_", .min = 16 },
    .{ .text = "pypi-", .min = 16 },   .{ .text = "hf_", .min = 16 },
    .{ .text = "dop_v1_", .min = 16 }, .{ .text = "shpat_", .min = 16 },
    .{ .text = "eyJ", .min = 16 },
};

fn prefixTokenEnd(text: []const u8, i: usize) ?usize {
    switch (text[i]) {
        's', 'A', 'x', 'g', 'r', 'p', 'S', 'n', 'h', 'd', 'e' => {},
        else => return null,
    }
    for (token_prefixes) |p| {
        if (p.text[0] != text[i]) continue;
        if (!std.mem.startsWith(u8, text[i..], p.text)) continue;
        var end = i + p.text.len;
        while (end < text.len and (isSecretChar(text[end]) or (std.mem.eql(u8, p.text, "eyJ") and text[end] == '='))) : (end += 1) {}
        if (end - (i + p.text.len) >= p.min) return end;
    }
    return null;
}

/// Rules that start at a name: URLs, header names, `Bearer`/`Basic`, and
/// `name=value` / `name: value` assignments whose name says "credential".
/// Writes what it keeps plus `[REDACTED]` and returns where scanning
/// resumes, or null when no rule applies (nothing written).
fn nameRules(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, i: usize) !?usize {
    var j = i;
    while (j < text.len and isNameChar(text[j]) and j - i <= 64) : (j += 1) {}
    if (j - i > 64) return null;
    const name = text[i..j];

    // scheme://
    if (j + 3 <= text.len and std.mem.eql(u8, text[j .. j + 3], "://") and std.ascii.isAlphabetic(name[0])) {
        const auth_start = j + 3;
        if (isConnectionScheme(name)) {
            // Database and broker URLs: the whole URL, as before.
            var e = auth_start;
            while (e < text.len and !std.ascii.isWhitespace(text[e]) and text[e] != '"' and text[e] != '\'') : (e += 1) {}
            try out.appendSlice(allocator, redacted_token);
            return e;
        }
        // userinfo: https://user:pass@host -> https://[REDACTED]@host
        var e = auth_start;
        var at: ?usize = null;
        while (e < text.len and e - auth_start < 2048) : (e += 1) {
            const ch = text[e];
            if (ch == '/' or ch == '?' or ch == '#' or std.ascii.isWhitespace(ch) or ch == '"' or ch == '\'' or ch == '<' or ch == '>' or ch == '`') break;
            if (ch == '@') at = e;
        }
        if (at) |a| {
            const userinfo = text[auth_start..a];
            if (userinfo.len > 0 and (std.mem.indexOfScalar(u8, userinfo, ':') != null or userinfo.len >= 16)) {
                try out.appendSlice(allocator, text[i..auth_start]);
                try out.appendSlice(allocator, redacted_token);
                return a;
            }
        }
        return null;
    }

    if (std.mem.startsWith(u8, text[i..], "hooks.slack.com/services/")) {
        var e = i;
        while (e < text.len and !std.ascii.isWhitespace(text[e]) and text[e] != '"' and text[e] != '\'') : (e += 1) {}
        try out.appendSlice(allocator, redacted_token);
        return e;
    }

    if (std.ascii.eqlIgnoreCase(name, "authorization") or std.ascii.eqlIgnoreCase(name, "proxy-authorization")) {
        if (separatorAfter(text, j)) |sep| {
            const end = scanValue(text, sep, true);
            if (end > sep.value_start) {
                try out.appendSlice(allocator, text[i..sep.value_start]);
                try out.appendSlice(allocator, redacted_token);
                return end;
            }
        }
    }

    if (std.ascii.eqlIgnoreCase(name, "bearer") or std.ascii.eqlIgnoreCase(name, "basic")) {
        var k = j;
        while (k < text.len and (text[k] == ' ' or text[k] == '\t')) : (k += 1) {}
        if (k > j) {
            var e = k;
            while (e < text.len and isTokenChar(text[e])) : (e += 1) {}
            if (e - k >= 8 and looksLikeCredential(text[k..e])) {
                try out.appendSlice(allocator, text[i..k]);
                try out.appendSlice(allocator, redacted_token);
                return e;
            }
        }
    }

    if (isSensitiveAssignmentName(name)) {
        if (separatorAfter(text, j)) |sep| {
            const end = scanValue(text, sep, false);
            if (end > sep.value_start and !isPlaceholderValue(text[sep.value_start..end])) {
                try out.appendSlice(allocator, text[i..sep.value_start]);
                try out.appendSlice(allocator, redacted_token);
                return end;
            }
        }
    }
    return null;
}

const Separator = struct {
    value_start: usize,
    quote: ?u8,
};

/// After a name: an optional closing quote (a quoted key), `=` or `:`,
/// optional spaces and an optional opening quote.
fn separatorAfter(text: []const u8, name_end: usize) ?Separator {
    var k = name_end;
    if (k < text.len and (text[k] == '"' or text[k] == '\'')) k += 1;
    while (k < text.len and (text[k] == ' ' or text[k] == '\t')) : (k += 1) {}
    if (k >= text.len) return null;
    const sep = text[k];
    if (sep != '=' and sep != ':') return null;
    if (k + 1 < text.len) {
        const next = text[k + 1];
        if (sep == '=' and next == '=') return null; // comparison
        if (sep == ':' and next == ':') return null; // scope operator
        if (sep == ':' and next == '/' and k + 2 < text.len and text[k + 2] == '/') return null; // URL
    }
    k += 1;
    while (k < text.len and (text[k] == ' ' or text[k] == '\t')) : (k += 1) {}
    var quote: ?u8 = null;
    if (k < text.len and (text[k] == '"' or text[k] == '\'')) {
        quote = text[k];
        k += 1;
    }
    return .{ .value_start = k, .quote = quote };
}

/// End of the value that starts at `sep.value_start`: the closing quote
/// (escape-aware, never past the line), the end of the line for a header,
/// or the first separator character for a bare value.
fn scanValue(text: []const u8, sep: Separator, to_eol: bool) usize {
    var e = sep.value_start;
    if (sep.quote) |q| {
        while (e < text.len and text[e] != q and text[e] != '\n') {
            e += if (text[e] == '\\' and e + 1 < text.len) 2 else 1;
        }
        return @min(e, text.len);
    }
    if (to_eol) {
        while (e < text.len and text[e] != '\n' and text[e] != '\r' and text[e] != '"' and text[e] != '\'') : (e += 1) {}
        return e;
    }
    while (e < text.len) : (e += 1) {
        const ch = text[e];
        if (std.ascii.isWhitespace(ch)) break;
        switch (ch) {
            '"', '\'', '`', ',', ';', '&', '|', '<', '>', ')', '}', ']' => break,
            else => {},
        }
    }
    return e;
}

/// `${VAR}`, `<your-token>`, `%s`, `****`, an already-redacted value, or a
/// structure: not a credential, so leave it readable.
fn isPlaceholderValue(value: []const u8) bool {
    if (value.len == 0) return true;
    return switch (value[0]) {
        '$', '{', '[', '<', '%', '*' => true,
        else => false,
    };
}

/// A `Bearer`/`Basic` argument that is a token rather than an English
/// word ("Bearer authentication"): mixed case, or a digit or symbol.
fn looksLikeCredential(value: []const u8) bool {
    var upper = false;
    var lower = false;
    for (value) |ch| {
        if (std.ascii.isDigit(ch)) return true;
        if (std.ascii.isUpper(ch)) upper = true;
        if (std.ascii.isLower(ch)) lower = true;
        if (!std.ascii.isAlphabetic(ch)) return true;
    }
    return upper and lower;
}

/// Names whose `=`/`:` value is a credential. Exact names, suffixes, and
/// the upper-case `*_KEY` environment-variable convention.
fn isSensitiveAssignmentName(name: []const u8) bool {
    if (name.len < 3 or name.len > 64) return false;
    var buf: [64]u8 = undefined;
    const lower = std.ascii.lowerString(&buf, name);
    const exact = [_][]const u8{
        "password",      "passwd",        "passphrase",            "secret",
        "token",         "apikey",        "api_key",               "api-key",
        "access_token",  "refresh_token", "id_token",              "auth_token",
        "client_secret", "private_key",   "secret_key",            "access_key",
        "session_token", "credentials",   "aws_secret_access_key", "x-api-key",
        "private-token", "x-auth-token",  "secret_access_key",
    };
    for (exact) |e| {
        if (std.mem.eql(u8, lower, e)) return true;
    }
    const suffixes = [_][]const u8{
        "_password",   "-password",   "_passwd",      "_passphrase",
        "_secret",     "-secret",     "_token",       "-token",
        "_apikey",     "_api_key",    "-api-key",     "_private_key",
        "_secret_key", "_access_key", "_credentials",
    };
    for (suffixes) |s| {
        if (std.mem.endsWith(u8, lower, s)) return true;
    }
    var has_lower = false;
    for (name) |ch| {
        if (std.ascii.isLower(ch)) has_lower = true;
    }
    if (!has_lower and (std.mem.endsWith(u8, name, "_KEY") or std.mem.endsWith(u8, name, "_PASS") or std.mem.endsWith(u8, name, "_PWD"))) return true;
    return false;
}

fn isConnectionScheme(scheme: []const u8) bool {
    const schemes = [_][]const u8{
        "postgres", "postgresql", "mysql", "mongodb", "redis", "rediss", "amqp", "amqps",
    };
    for (schemes) |s| {
        if (std.ascii.eqlIgnoreCase(scheme, s)) return true;
    }
    return false;
}

fn b64RunEnd(text: []const u8, i: usize) usize {
    var end = i;
    while (end < text.len and isB64Char(text[end])) : (end += 1) {}
    var pad: usize = 0;
    while (end < text.len and text[end] == '=' and pad < 2) : (end += 1) pad += 1;
    return end;
}

/// A 40+ character base64 run with upper, lower and digits that is not a
/// path (paths have a `/` every few characters): AWS secret access keys,
/// private-key bodies without their armour, encoded credentials.
fn looksLikeBase64Secret(run: []const u8) bool {
    if (run.len < 40) return false;
    var upper = false;
    var lower = false;
    var digit = false;
    var slashes: usize = 0;
    for (run) |ch| {
        if (std.ascii.isUpper(ch)) upper = true;
        if (std.ascii.isLower(ch)) lower = true;
        if (std.ascii.isDigit(ch)) digit = true;
        if (ch == '/') slashes += 1;
    }
    return upper and lower and digit and slashes * 16 <= run.len;
}

fn looksLikeLongSecret(run: []const u8) bool {
    if (run.len < 20) return false;
    var has_upper = false;
    var has_lower = false;
    var has_digit = false;
    for (run) |ch| {
        if (std.ascii.isUpper(ch)) has_upper = true;
        if (std.ascii.isLower(ch)) has_lower = true;
        if (std.ascii.isDigit(ch)) has_digit = true;
    }
    // Mixed case + digits to qualify.
    return has_upper and has_lower and has_digit;
}

fn containsIgnoreCaseAscii(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    const last = haystack.len - needle.len + 1;
    var i: usize = 0;
    while (i < last) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) break;
        }
        if (j == needle.len) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// UTF-8 helpers
// ---------------------------------------------------------------------------

/// U+FFFD REPLACEMENT CHARACTER, the standard stand-in for a byte
/// sequence that is not valid UTF-8.
const utf8_replacement = "\u{FFFD}";

/// Return `text` with every invalid UTF-8 sequence replaced by U+FFFD.
/// Caller owns the result.
///
/// Call this on any model-facing blob before handing it to
/// `std.json.fmt` / `std.json.Stringify` for an audit payload.
/// `Stringify` serialises a `[]const u8` that fails
/// `utf8ValidateSlice` as a JSON **array of byte integers**, not a
/// string, and that breaks both audit redactors at once:
///
///   * `redactSecrets` scans text, so a `ghp_...` token that has been
///     turned into `[103,104,112,95,...]` matches no known prefix and
///     ships to the log in the clear;
///   * the privacy pass has no string value to blank.
///
/// One invalid byte anywhere in a prompt is enough, and prompts routinely
/// carry shell output and file contents that zcode never validated. The
/// structural privacy redactor fails closed on the array form, but secret
/// redaction cannot, so the only sound fix is to never produce it:
/// sanitise here, at the point of serialisation.
pub fn sanitizeUtf8Alloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(text)) return allocator.dupe(u8, text);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try out.ensureTotalCapacity(text.len);

    var i: usize = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            try out.appendSlice(utf8_replacement);
            i += 1;
            continue;
        };
        if (i + seq_len > text.len) {
            // Truncated sequence at the end of the slice.
            try out.appendSlice(utf8_replacement);
            i += 1;
            continue;
        }
        _ = std.unicode.utf8Decode(text[i..][0..seq_len]) catch {
            try out.appendSlice(utf8_replacement);
            i += 1;
            continue;
        };
        try out.appendSlice(text[i..][0..seq_len]);
        i += seq_len;
    }

    return out.toOwnedSlice();
}

/// Largest `n <= limit` such that `text[0..n]` does not end inside a
/// UTF-8 sequence. Cutting a blob at a fixed byte cap otherwise
/// *manufactures* invalid UTF-8 out of a perfectly valid input, which is
/// the `sanitizeUtf8Alloc` hazard above with extra steps.
pub fn utf8TruncateLen(text: []const u8, limit: usize) usize {
    if (text.len <= limit) return text.len;
    var end = limit;
    // Walk back off any continuation byte (0b10xxxxxx) to the lead byte
    // that started the sequence straddling the cap, and cut there.
    while (end > 0 and (text[end] & 0xc0) == 0x80) : (end -= 1) {}
    return end;
}

// ---------------------------------------------------------------------------
// Verification
// ---------------------------------------------------------------------------

/// How bad one finding is. The report's verdict is its worst finding.
pub const Verdict = enum {
    /// Everything present verifies and is anchored.
    intact,
    /// What is there verifies, but part of it was written before anchoring
    /// (zcode 0.12.117 or earlier), so removal of its last entries -- or of
    /// whole files -- cannot be ruled out there. A chain break in such a
    /// file is reported here too when the line verifies against an earlier
    /// line: those versions forked the chain when two sessions wrote at once.
    legacy,
    /// Part of the log cannot be checked with this key.
    unverifiable,
    /// Entries, day files or the sealed head were removed, or the writer
    /// recorded a gap (a cut, an emptied day, a reset chain, failed writes).
    missing,
    /// An entry, the chain or the sealed head was changed.
    altered,

    fn rank(self: Verdict) u8 {
        return switch (self) {
            .intact => 0,
            .legacy => 1,
            .unverifiable => 2,
            .missing => 3,
            .altered => 4,
        };
    }

    /// Documented in docs/security/AUDIT_LOG.md ("Verification").
    pub fn exitCode(self: Verdict) u8 {
        return switch (self) {
            .intact => 0,
            .altered => 1,
            .unverifiable => 2,
            .legacy => 3,
            .missing => 4,
        };
    }

    pub fn label(self: Verdict) []const u8 {
        return switch (self) {
            .intact => "OK",
            .legacy => "LEGACY",
            .unverifiable => "UNVERIFIABLE",
            .missing => "MISSING",
            .altered => "FAIL",
        };
    }
};

pub const Finding = struct {
    verdict: Verdict,
    /// Static one-line reason (stable; what `VerifyResult.reason` carries).
    reason: []const u8,
    /// Owned, human-readable detail.
    message: []u8,
    /// Day file it is about (owned basename), or empty for the head.
    file: []u8,
    /// 1-based line, 0 when it is about a whole file.
    line: usize = 0,
};

pub const FileSummary = struct {
    name: []u8,
    day: ?i64,
    entries: usize,
};

pub const Report = struct {
    allocator: std.mem.Allocator,
    target: []u8,
    files: std.ArrayList(FileSummary) = .empty,
    findings: std.ArrayList(Finding) = .empty,
    entries: usize = 0,
    verdict: Verdict = .intact,
    head_checked: bool = false,

    pub fn deinit(self: *Report) void {
        for (self.files.items) |f| self.allocator.free(f.name);
        self.files.deinit(self.allocator);
        for (self.findings.items) |f| {
            self.allocator.free(f.message);
            self.allocator.free(f.file);
        }
        self.findings.deinit(self.allocator);
        self.allocator.free(self.target);
    }

    pub fn exitCode(self: *const Report) u8 {
        return self.verdict.exitCode();
    }

    fn add(self: *Report, verdict: Verdict, reason: []const u8, file: []const u8, line: usize, comptime fmt: []const u8, args: anytype) !void {
        const message = try std.fmt.allocPrint(self.allocator, fmt, args);
        errdefer self.allocator.free(message);
        const file_copy = try self.allocator.dupe(u8, file);
        errdefer self.allocator.free(file_copy);
        try self.findings.append(self.allocator, .{ .verdict = verdict, .reason = reason, .message = message, .file = file_copy, .line = line });
        if (verdict.rank() > self.verdict.rank()) self.verdict = verdict;
    }

    fn note(self: *Report, file: []const u8, comptime fmt: []const u8, args: anytype) !void {
        try self.add(.intact, "note", file, 0, fmt, args);
    }

    /// The first finding at the report's verdict.
    pub fn worst(self: *const Report) ?*const Finding {
        for (self.findings.items) |*f| {
            if (f.verdict == self.verdict and self.verdict != .intact) return f;
        }
        return null;
    }

    /// Human-readable report: one line per finding, then the summary line
    /// whose first word is the verdict.
    /// `w` is anything with `print` (a `std.Io.Writer` or zcode's
    /// `std_io.StdoutWriter`).
    pub fn render(self: *const Report, w: anytype) !void {
        for (self.findings.items) |f| {
            const tag = if (f.verdict == .intact) "note" else f.verdict.label();
            if (f.file.len == 0) {
                try w.print("{s}: {s}\n", .{ tag, f.message });
            } else if (f.line > 0) {
                try w.print("{s}: {s} line {d}: {s}\n", .{ tag, f.file, f.line, f.message });
            } else {
                try w.print("{s}: {s}: {s}\n", .{ tag, f.file, f.message });
            }
        }
        const files = self.files.items.len;
        switch (self.verdict) {
            .intact => try w.print("OK: {d} entries verified in {s} ({d} file{s}{s}).\n", .{
                self.entries,
                self.target,
                files,
                if (files == 1) "" else "s",
                if (self.head_checked) ", ending where the sealed head says" else "",
            }),
            else => {
                const f = self.worst().?;
                try w.print("{s}: {d} entries checked in {s}; worst finding: {s}\n", .{ self.verdict.label(), self.entries, self.target, f.message });
            },
        }
    }
};

pub const VerifyOptions = struct {
    /// HMAC key file. Default: `hmac.key` next to the log.
    key_path: ?[]const u8 = null,
    /// The head's mirror outside the log directory (the default log
    /// directory only; an archived copy has none).
    mirror_path: ?[]const u8 = null,
};

/// Verify an audit log file, or every `audit-<day>.jsonl` in a directory,
/// together with the day-to-day links and the sealed head. Strictly
/// read-only: it creates nothing, not even a key.
///
/// Errors (all "could not verify", exit 2): `FileNotFound`, `IsDir`-like
/// `NoAuditFiles` for a directory without day files, `AccessDenied`, and
/// the key errors `HmacKeyMissing`, `InvalidHmacKey`,
/// `InsecureHmacKeyPermissions`.
pub fn verifyPath(allocator: std.mem.Allocator, target: []const u8, options: VerifyOptions) !Report {
    const st = try std.Io.Dir.cwd().statFile(rt.io, target, .{});
    const is_dir = st.kind == .directory;
    const dir_path: []const u8 = if (is_dir) target else (std.fs.path.dirname(target) orelse ".");

    // The day files, oldest first.
    var days: std.ArrayList(i64) = .empty;
    defer days.deinit(allocator);
    if (is_dir) {
        var dir = try std.Io.Dir.cwd().openDir(rt.io, target, .{ .iterate = true });
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (try it.next(rt.io)) |entry| {
            if (entry.kind != .file) continue;
            if (dayOfFileName(entry.name)) |d| try days.append(allocator, d);
        }
        if (days.items.len == 0) return error.NoAuditFiles;
        std.mem.sort(i64, days.items, {}, std.sort.asc(i64));
    }

    const default_key = try std.fs.path.join(allocator, &.{ dir_path, key_file_name });
    defer allocator.free(default_key);
    const key = try loadHmacKeyFile(allocator, options.key_path orelse default_key);

    var report: Report = .{ .allocator = allocator, .target = try allocator.dupe(u8, target) };
    errdefer report.deinit();

    // The head first, then the files: a writer appends before it moves the
    // head, so read in this order a concurrent write can only show up as
    // entries after the head, never as a false cut.
    const head_path = try std.fs.path.join(allocator, &.{ dir_path, head_file_name });
    defer allocator.free(head_path);
    const primary = loadHead(allocator, head_path, key);
    const mirror: HeadStatus = if (options.mirror_path) |m| loadHead(allocator, m, key) else .missing;
    const view = reconcileHeads(primary, mirror);
    if (view.primary_bad_seal) try report.add(.altered, "sealed head edited", "", 0, "{s} does not match its MAC: it was edited", .{head_file_name});
    if (view.rolled_back) try report.add(.altered, "sealed head rolled back", "", 0, "{s} is older than its copy at {s}: it was replaced with an earlier one", .{ head_file_name, options.mirror_path.? });
    if (view.primary_missing) try report.add(.missing, "sealed head removed", "", 0, "{s} is missing; used its copy at {s}", .{ head_file_name, options.mirror_path.? });
    if (view.head == null) {
        if (view.foreign) |f| {
            const kid = std.fmt.bytesToHex(f.key_id, .lower);
            try report.add(.unverifiable, "sealed head under another key", "", 0, "{s} was written under a different hmac.key (key id {s}); pass that key with --key", .{ head_file_name, &kid });
        }
    }
    const head = view.head;

    if (!is_dir) {
        const name = std.fs.path.basename(target);
        const day = dayOfFileName(name);
        var res = try verifyOneFile(allocator, key, target, if (head != null and day != null and head.?.day == day.?) head.?.line else null);
        defer res.deinit(allocator);
        try absorbFile(&report, name, day, &res);
        if (res.link) |l| {
            if (l.prev_day) |pd| try report.note(name, "chained from audit-{d}.jsonl (not checked when verifying a single file)", .{pd});
        }
        try reportOpenCalls(&report, name, res.open_starts.items);
        if (head != null and day != null and head.?.day == day.?) {
            try checkHead(&report, name, head.?, &res);
        } else if (res.lines == 0) {
            try report.note(name, "empty", .{});
        } else if (res.link == null and !res.reset_seen) {
            try report.add(.legacy, "written before anchoring", name, 0, "written before chain anchoring (zcode 0.12.117 or earlier): removal of its last entries cannot be detected", .{});
        } else if (head == null) {
            try report.add(.legacy, "no sealed head", name, 0, "no sealed head ({s}) next to the file, so removal of its last entries cannot be ruled out", .{head_file_name});
        }
        return report;
    }

    // Directory: verify each day, then the links between them.
    const results = try allocator.alloc(FileResult, days.items.len);
    var filled: usize = 0;
    defer {
        for (results[0..filled]) |*r| r.deinit(allocator);
        allocator.free(results);
    }
    var names = try allocator.alloc([]u8, days.items.len);
    var named: usize = 0;
    defer {
        for (names[0..named]) |n| allocator.free(n);
        allocator.free(names);
    }
    for (days.items, 0..) |d, k| {
        names[k] = try std.fmt.allocPrint(allocator, "audit-{d}.jsonl", .{d});
        named += 1;
        const path = try std.fs.path.join(allocator, &.{ target, names[k] });
        defer allocator.free(path);
        results[k] = try verifyOneFile(allocator, key, path, if (head != null and head.?.day == d) head.?.line else null);
        filled += 1;
    }

    // Files before the newest reset were signed with the previous key.
    var reset_day: ?i64 = null;
    for (results, 0..) |r, k| {
        if (r.reset_seen) reset_day = days.items[k];
    }

    var anchored = try allocator.alloc(bool, days.items.len);
    defer allocator.free(anchored);
    @memset(anchored, false);

    for (results, 0..) |*r, k| {
        if (reset_day) |rd| {
            if (days.items[k] < rd and r.failed_before_any_entry) {
                r.verdict = .unverifiable;
                r.reason = "written under an earlier key";
                r.setMessage(allocator, "written under the hmac.key that was replaced on day {d}; it cannot be verified with this key", .{rd});
                r.failed_line = 0;
            }
        }
        try absorbFile(&report, names[k], days.items[k], r);
    }

    for (results, 0..) |r, k| {
        const l = r.link orelse continue;
        const pd = l.prev_day orelse {
            if (k > 0 and !r.reset_seen) try report.add(.missing, "chain restarted", names[k], 1, "a new chain starts here although {s} exists", .{names[k - 1]});
            continue;
        };
        // Where is the day it links to?
        var found: ?usize = null;
        for (days.items[0..k], 0..) |d, idx| {
            if (d == pd) found = idx;
        }
        if (found) |idx| {
            for (idx + 1..k) |between| {
                try report.add(.legacy, "not in the chain", names[between], 0, "not part of the chain ({s} links straight to {s}); written by an older zcode, or added", .{ names[k], names[idx] });
            }
            const prev = results[idx];
            if (prev.verdict.rank() >= Verdict.missing.rank() and prev.failed_line > 0) continue; // already reported
            const want = l.prev_hash orelse zero_hash;
            if (!std.mem.eql(u8, &want, &prev.last_hash)) {
                if (l.prev_line != null and prev.lines < l.prev_line.?) {
                    try report.add(.missing, "entries removed", names[idx], 0, "{d} entries were removed from its end ({s} records {d}, the file has {d})", .{ l.prev_line.? - prev.lines, names[k], l.prev_line.?, prev.lines });
                } else {
                    try report.add(.altered, "day changed after it was linked", names[idx], 0, "it no longer ends with the line {s} links to", .{names[k]});
                }
            } else {
                anchored[idx] = true;
            }
        } else {
            const pruned = if (head) |h| pd < h.pruned_before else false;
            if (pruned) continue;
            if (head == null) {
                try report.add(.legacy, "predecessor gone", names[k], 1, "links to audit-{d}.jsonl, which is gone; without the sealed head, pruning by retention cannot be told from deletion", .{pd});
            } else {
                try report.add(.missing, "day file removed", names[k], 1, "links to audit-{d}.jsonl, which is gone although retention has not reached that day", .{pd});
            }
        }
    }

    if (head) |h| {
        var idx: ?usize = null;
        for (days.items, 0..) |d, k| {
            if (d == h.day) idx = k;
        }
        if (idx) |k| {
            try checkHead(&report, names[k], h, &results[k]);
            anchored[k] = true;
            for (k + 1..days.items.len) |later| {
                try report.note(names[later], "newer than the sealed head (a writer stopped before updating it)", .{});
                anchored[later] = true;
            }
        } else {
            try report.add(.missing, "newest day removed", "", 0, "audit-{d}.jsonl, where the sealed head says the chain ends ({d} entries), is gone", .{ h.day, h.line });
        }
    } else if (view.foreign == null) {
        const any_linked = for (results) |r| {
            if (r.link != null) break true;
        } else false;
        if (any_linked) {
            try report.add(.legacy, "no sealed head", "", 0, "no sealed head ({s}) in {s}, so removal of the newest entries cannot be ruled out; copy it with the log", .{ head_file_name, target });
        }
    }

    for (results, 0..) |r, k| {
        if (anchored[k] or r.link != null or r.reset_seen or r.lines == 0) continue;
        if (r.verdict.rank() >= Verdict.missing.rank()) continue;
        try report.add(.legacy, "written before anchoring", names[k], 0, "written before chain anchoring (zcode 0.12.117 or earlier): removal of its last entries cannot be detected", .{});
    }

    // Tool calls that started and never recorded an outcome, across days.
    var open: std.ArrayList([16]u8) = .empty;
    defer open.deinit(allocator);
    for (results) |r| {
        for (r.unmatched_ends.items) |end| {
            for (open.items, 0..) |o, i| {
                if (std.mem.eql(u8, &o, &end)) {
                    _ = open.orderedRemove(i);
                    break;
                }
            }
        }
        try open.appendSlice(allocator, r.open_starts.items);
    }
    try reportOpenCalls(&report, "", open.items);

    return report;
}

/// A `tool_start` with no `tool_invocation`: the call never finished while
/// zcode recorded it (killed, crashed, or still running). Informational --
/// nothing is missing from the log -- but the first thing to look at after
/// an incident.
fn reportOpenCalls(report: *Report, file: []const u8, open: []const [16]u8) !void {
    if (open.len == 0) return;
    try report.note(file, "{d} tool call{s} started with no recorded outcome (zcode was killed or crashed while {s} ran, or {s} still running); first call_id {s}", .{
        open.len,
        if (open.len == 1) "" else "s",
        if (open.len == 1) "it" else "they",
        if (open.len == 1) "it is" else "they are",
        &open[0],
    });
}

fn checkHead(report: *Report, name: []const u8, h: Head, r: *const FileResult) !void {
    report.head_checked = true;
    if (r.verdict.rank() >= Verdict.missing.rank() and r.failed_line > 0) return;
    if (r.lines < h.line) {
        try report.add(.missing, "entries removed", name, 0, "{d} entries were removed from its end (the sealed head records {d}, the file has {d})", .{ h.line - r.lines, h.line, r.lines });
        return;
    }
    const sealed = r.checkpoint_hash orelse zero_hash;
    if (!std.mem.eql(u8, &sealed, &h.last_hash)) {
        try report.add(.altered, "sealed line changed", name, @intCast(h.line), "this is not the line the sealed head sealed", .{});
        return;
    }
    if (r.lines > h.line) {
        try report.note(name, "{d} entr{s} after the sealed head (a writer stopped before updating it)", .{ r.lines - h.line, if (r.lines - h.line == 1) "y" else "ies" });
    }
}

fn absorbFile(report: *Report, name: []const u8, day: ?i64, r: *const FileResult) !void {
    const name_copy = try report.allocator.dupe(u8, name);
    errdefer report.allocator.free(name_copy);
    try report.files.append(report.allocator, .{ .name = name_copy, .day = day, .entries = r.entries });
    report.entries += r.entries;
    for (r.findings.items) |f| {
        try report.add(f.verdict, f.reason, name, f.line, "{s}", .{f.message});
    }
    if (r.verdict != .intact and r.message.len > 0) {
        try report.add(r.verdict, r.reason, name, r.failed_line, "{s}", .{r.message});
    }
}

const LinkSeen = struct {
    prev_day: ?i64 = null,
    prev_line: ?u64 = null,
    prev_hash: ?[32]u8 = null,
};

const FileFinding = struct {
    verdict: Verdict,
    reason: []const u8,
    message: []u8,
    line: usize,
};

const FileResult = struct {
    entries: usize = 0,
    /// Non-empty lines, torn ones included (what the writer counts).
    lines: u64 = 0,
    link: ?LinkSeen = null,
    last_hash: [32]u8 = zero_hash,
    /// Hash of the line the sealed head points at, when asked for.
    checkpoint_hash: ?[32]u8 = null,
    reset_seen: bool = false,
    /// The file starts with lines written before anchoring.
    legacy_part: bool = false,
    /// `call_id`s of `tool_start` entries with no `tool_invocation` yet in
    /// this file, and of `tool_invocation` entries whose start is not in it.
    open_starts: std.ArrayList([16]u8) = .empty,
    unmatched_ends: std.ArrayList([16]u8) = .empty,
    /// The fatal finding, if verification of the file stopped.
    verdict: Verdict = .intact,
    reason: []const u8 = "",
    message: []u8 = &.{},
    failed_line: usize = 0,
    failed_before_any_entry: bool = false,
    /// Non-fatal findings (legacy forks, recorded anomalies, resets).
    findings: std.ArrayList(FileFinding) = .empty,

    fn deinit(self: *FileResult, allocator: std.mem.Allocator) void {
        if (self.message.len > 0) allocator.free(self.message);
        for (self.findings.items) |f| allocator.free(f.message);
        self.findings.deinit(allocator);
        self.open_starts.deinit(allocator);
        self.unmatched_ends.deinit(allocator);
    }

    fn setMessage(self: *FileResult, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
        if (self.message.len > 0) allocator.free(self.message);
        self.message = std.fmt.allocPrint(allocator, fmt, args) catch &.{};
    }

    fn fail(self: *FileResult, allocator: std.mem.Allocator, verdict: Verdict, reason: []const u8, line: usize, comptime fmt: []const u8, args: anytype) void {
        self.verdict = verdict;
        self.reason = reason;
        self.failed_line = line;
        self.failed_before_any_entry = self.entries == 0 or (self.entries == 1 and self.link != null);
        self.setMessage(allocator, fmt, args);
    }

    fn found(self: *FileResult, allocator: std.mem.Allocator, verdict: Verdict, reason: []const u8, line: usize, comptime fmt: []const u8, args: anytype) !void {
        const message = try std.fmt.allocPrint(allocator, fmt, args);
        errdefer allocator.free(message);
        try self.findings.append(allocator, .{ .verdict = verdict, .reason = reason, .message = message, .line = line });
    }
};

const ParsedLine = struct {
    parsed: std.json.Parsed(std.json.Value),
    ts: i64,
    event: []const u8,
    payload: []const u8,
    hmac: []const u8,
    actor: Attribution,

    fn deinit(self: *ParsedLine) void {
        self.parsed.deinit();
    }
};

fn parseLine(allocator: std.mem.Allocator, raw: []const u8) ?ParsedLine {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    errdefer parsed.deinit();
    if (parsed.value != .object) {
        parsed.deinit();
        return null;
    }
    const obj = parsed.value.object;
    const ts = jsonInt(obj, "ts") orelse {
        parsed.deinit();
        return null;
    };
    const event = jsonString(obj, "event");
    const payload = jsonString(obj, "payload");
    const hmac = jsonString(obj, "hmac");
    if (event == null or payload == null or hmac == null) {
        parsed.deinit();
        return null;
    }
    // The attribution envelope, when present, is part of the HMAC input. A
    // line without `actor` verifies with an empty attribution, which is
    // what pre-envelope logs hashed.
    var actor: Attribution = .{};
    if (obj.get("actor")) |actor_val| {
        if (actor_val != .object) {
            parsed.deinit();
            return null;
        }
        actor = .{
            .host = jsonStringField(actor_val.object, "host"),
            .user = jsonStringField(actor_val.object, "user"),
            .pid = jsonInt(actor_val.object, "pid") orelse 0,
            .version = jsonStringField(actor_val.object, "version"),
            .session_id = jsonStringField(actor_val.object, "session"),
        };
    }
    return .{ .parsed = parsed, .ts = ts, .event = event.?, .payload = payload.?, .hmac = hmac.?, .actor = actor };
}

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn jsonStringField(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    return jsonString(obj, key) orelse "";
}

fn lineHmacMatches(key: [32]u8, prev: [32]u8, line: *const ParsedLine) bool {
    const expected = std.fmt.bytesToHex(entryHmac(key, prev, line.ts, line.event, line.payload, line.actor), .lower);
    return constantTimeBytesEql(&expected, line.hmac);
}

fn lineHash(raw: []const u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update(raw);
    h.update("\n");
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

fn parseLinkPayload(allocator: std.mem.Allocator, payload: []const u8) ?struct { link: LinkSeen, reset: bool } {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    return .{
        .link = .{
            .prev_day = jsonInt(obj, "prev_day"),
            .prev_line = jsonUint(obj, "prev_line"),
            .prev_hash = jsonHex(32, obj, "prev_hash"),
        },
        .reset = if (obj.get("reset")) |r| r == .object else false,
    };
}

fn anomalyVerdict(kind: []const u8) Verdict {
    if (std.mem.eql(u8, kind, "head_seal_broken") or std.mem.eql(u8, kind, "head_rolled_back")) return .altered;
    return .missing;
}

fn verifyOneFile(allocator: std.mem.Allocator, key: [32]u8, path: []const u8, checkpoint_line: ?u64) !FileResult {
    const content = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1024 * 1024 * 1024));
    defer allocator.free(content);
    var res: FileResult = .{};
    errdefer res.deinit(allocator);
    try verifyContent(allocator, key, content, checkpoint_line, &res);
    return res;
}

/// Walk one day file's chain. Never returns an error for what the file
/// holds -- only for allocation -- so one bad file does not stop the report.
fn verifyContent(allocator: std.mem.Allocator, key: [32]u8, content: []const u8, checkpoint_line: ?u64, res: *FileResult) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        try lines.append(allocator, raw);
    }
    res.lines = lines.items.len;

    var prev: [32]u8 = zero_hash;
    var legacy = true;
    // Recent line hashes of a legacy file: a line that verifies against one
    // of them was chained by a second writer, not edited.
    var recent: [64][32]u8 = undefined;
    var recent_len: usize = 0;
    var recent_pos: usize = 0;

    var idx: usize = 0;
    while (idx < lines.items.len) : (idx += 1) {
        const raw = lines.items[idx];
        const n = idx + 1;
        var line = parseLine(allocator, raw) orelse {
            if (legacy) {
                try res.found(allocator, .legacy, "partial line", n, "not a complete entry (zcode 0.12.117 and earlier could interleave two sessions' lines)", .{});
                continue;
            }
            if (idx + 1 < lines.items.len and tornLineRecorded(allocator, key, prev, lines.items[idx + 1])) {
                try res.found(allocator, .missing, "interrupted write", n, "an interrupted write left a partial line here (the next writer recorded it)", .{});
                continue;
            }
            res.fail(allocator, .altered, "malformed line", n, "not a valid audit entry (edited, or a write was cut short)", .{});
            return;
        };
        defer line.deinit();

        if (n == 1 and std.mem.eql(u8, line.event, chain_event)) {
            legacy = false;
            if (parseLinkPayload(allocator, line.payload)) |lp| {
                res.link = lp.link;
                prev = lp.link.prev_hash orelse zero_hash;
            } else {
                res.link = .{};
            }
        }

        if (!lineHmacMatches(key, prev, &line)) {
            if (legacy) {
                // zcode 0.12.117 and earlier wrote without a lock: two
                // sessions forked the chain, or overwrote each other's lines
                // so that a surviving line chains from one that is gone.
                // Such a break cannot be told apart from an edit, so it is
                // reported for what it is and the walk goes on from here.
                if (forkedFrom(key, &line, recent[0..recent_len])) |cand| {
                    try res.found(allocator, .legacy, "chain fork", n, "chains from an earlier line, not the one before it (two sessions wrote at once in zcode 0.12.117 or earlier)", .{});
                    prev = cand;
                } else {
                    try res.found(allocator, .legacy, "legacy chain break", n, "chain break in the part written by zcode 0.12.117 or earlier; those versions broke the chain when sessions overlapped, so this cannot be told apart from an edit", .{});
                }
            } else if (findResetAfter(allocator, key, lines.items, idx)) |r| {
                try res.found(allocator, .unverifiable, "earlier key", n, "lines {d}-{d} were written under the hmac.key that was replaced at line {d}", .{ n, r, r + 1 });
                // Resume at the reset record, which chains from the line before it.
                idx = r - 1;
                prev = lineHash(lines.items[r - 1]);
                continue;
            } else {
                res.fail(allocator, .altered, "HMAC mismatch", n, "HMAC mismatch (line edited or chain broken)", .{});
                return;
            }
        }

        if (std.mem.eql(u8, line.event, chain_event)) {
            // A verified chain record ends the legacy part of a file: from
            // here on the writer held the lock.
            legacy = false;
            if (parseLinkPayload(allocator, line.payload)) |lp| {
                if (lp.reset) {
                    res.reset_seen = true;
                    try res.found(allocator, .missing, "chain reset", n, "the chain was reset: hmac.key was missing while an earlier log or sealed head existed, so the entries before this point cannot be verified", .{});
                }
            }
        } else if (std.mem.eql(u8, line.event, anomaly_event)) {
            var kind_buf: [64]u8 = undefined;
            var kind: []const u8 = "unknown";
            var detail_buf: [256]u8 = undefined;
            var detail: []const u8 = "";
            if (rt.json_safe.parseFromSlice(std.json.Value, allocator, line.payload, .{})) |p| {
                defer p.deinit();
                if (p.value == .object) {
                    if (jsonString(p.value.object, "kind")) |k| {
                        const take = @min(k.len, kind_buf.len);
                        @memcpy(kind_buf[0..take], k[0..take]);
                        kind = kind_buf[0..take];
                    }
                    if (jsonString(p.value.object, "detail")) |d| {
                        const take = @min(d.len, detail_buf.len);
                        @memcpy(detail_buf[0..take], d[0..take]);
                        detail = detail_buf[0..take];
                    }
                }
            } else |_| {}
            try res.found(allocator, anomalyVerdict(kind), "recorded by the writer", n, "the writer recorded {s}: {s}", .{ kind, detail });
        }

        if (std.mem.eql(u8, line.event, "tool_start") or std.mem.eql(u8, line.event, "tool_invocation")) {
            try trackToolCall(allocator, res, line.event, line.payload);
        }

        const h = lineHash(raw);
        if (checkpoint_line) |cp| {
            if (cp == n) res.checkpoint_hash = h;
        }
        if (legacy) {
            recent[recent_pos] = prev;
            recent_pos = (recent_pos + 1) % recent.len;
            if (recent_len < recent.len) recent_len += 1;
        }
        prev = h;
        res.entries += 1;
    }
    res.last_hash = prev;
    res.legacy_part = res.link == null and lines.items.len > 0;
}

fn callIdOf(allocator: std.mem.Allocator, payload: []const u8) ?[16]u8 {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const v = jsonString(parsed.value.object, "call_id") orelse return null;
    if (v.len != 16) return null;
    return v[0..16].*;
}

fn trackToolCall(allocator: std.mem.Allocator, res: *FileResult, event: []const u8, payload: []const u8) !void {
    const id = callIdOf(allocator, payload) orelse return;
    if (std.mem.eql(u8, event, "tool_start")) {
        try res.open_starts.append(allocator, id);
        return;
    }
    for (res.open_starts.items, 0..) |s, i| {
        if (std.mem.eql(u8, &s, &id)) {
            _ = res.open_starts.orderedRemove(i);
            return;
        }
    }
    try res.unmatched_ends.append(allocator, id);
}

fn forkedFrom(key: [32]u8, line: *const ParsedLine, recent: []const [32]u8) ?[32]u8 {
    if (lineHmacMatches(key, zero_hash, line)) return zero_hash;
    for (recent) |cand| {
        if (lineHmacMatches(key, cand, line)) return cand;
    }
    return null;
}

/// Index of the first reset record after `idx` that verifies against the
/// line before it.
fn findResetAfter(allocator: std.mem.Allocator, key: [32]u8, lines: []const []const u8, idx: usize) ?usize {
    var j = idx + 1;
    while (j < lines.len) : (j += 1) {
        const raw = lines[j];
        if (std.mem.indexOf(u8, raw, "\"" ++ chain_event ++ "\"") == null) continue;
        if (std.mem.indexOf(u8, raw, "reset") == null) continue;
        var line = parseLine(allocator, raw) orelse continue;
        defer line.deinit();
        if (!std.mem.eql(u8, line.event, chain_event)) continue;
        if (lineHmacMatches(key, lineHash(lines[j - 1]), &line)) return j;
    }
    return null;
}

fn tornLineRecorded(allocator: std.mem.Allocator, key: [32]u8, prev: [32]u8, next_raw: []const u8) bool {
    var line = parseLine(allocator, next_raw) orelse return false;
    defer line.deinit();
    if (!std.mem.eql(u8, line.event, anomaly_event)) return false;
    if (std.mem.indexOf(u8, line.payload, "torn_line") == null) return false;
    return lineHmacMatches(key, prev, &line);
}

pub const VerifyResult = struct {
    entries: usize,
    ok: bool,
    first_bad_line: usize = 0,
    reason: []const u8 = "",
};

/// Single-file chain check with the key in `log_dir`. `ok` is false when an
/// entry was altered or entries are known to be missing; legacy files that
/// verify are `ok`. `zcode audit verify` uses `verifyPath`, which also
/// checks the links between days and the sealed head.
pub fn verifyLog(
    allocator: std.mem.Allocator,
    log_dir: []const u8,
    log_path: []const u8,
) !VerifyResult {
    const key_path = try std.fs.path.join(allocator, &.{ log_dir, key_file_name });
    defer allocator.free(key_path);
    const key = loadHmacKeyFile(allocator, key_path) catch |err| switch (err) {
        error.HmacKeyMissing => return .{ .entries = 0, .ok = false, .reason = "HMAC key missing; cannot verify (copy hmac.key alongside the log, or pass --key)" },
        else => return err,
    };
    var res = try verifyOneFile(allocator, key, log_path, null);
    defer res.deinit(allocator);
    var worst: Verdict = res.verdict;
    var line: usize = res.failed_line;
    var reason: []const u8 = res.reason;
    for (res.findings.items) |f| {
        if (f.verdict.rank() > worst.rank()) {
            worst = f.verdict;
            line = f.line;
            reason = f.reason;
        }
    }
    const ok = worst.rank() < Verdict.unverifiable.rank();
    return .{ .entries = res.entries, .ok = ok, .first_bad_line = if (ok) 0 else line, .reason = if (ok) "" else reason };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");

/// Absolute path of the audit file `AuditLogger` writes right now.
fn testAuditLogPath(allocator: std.mem.Allocator, log_dir: []const u8) ![]u8 {
    return dayFilePath(allocator, log_dir, @divFloor(clock.nowSeconds(), 86_400));
}

fn testReadAll(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024 * 1024));
}

/// The last line of a JSONL file, newline stripped.
fn testLastLine(raw: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, raw, "\n");
    const nl = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
    return trimmed[nl + 1 ..];
}

fn testCountLines(raw: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |l| {
        if (l.len > 0) n += 1;
    }
    return n;
}

fn testVerify(allocator: std.mem.Allocator, target: []const u8, options: VerifyOptions) !Verdict {
    var report = try verifyPath(allocator, target, options);
    defer report.deinit();
    return report.verdict;
}

test "privacy mode redacts a bare-text payload wholesale" {
    // Regression: `privacy_redact_prompt_bodies = true` left the two
    // events that actually carry the prompt bodies (model_prompt /
    // model_response, written as bare text) completely in the clear,
    // because the redactor only blanks the value after a known JSON key.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
    defer audit.deinit();
    audit.setRedactPromptBodies(true);

    try audit.log("model_prompt", "[SYSTEM]\nyou are zcode\n[USER]\nSECRETSENTINEL123 please");
    try audit.log("model_response", "sure, SECRETSENTINEL123");

    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);

    try testing.expect(std.mem.indexOf(u8, raw, "SECRETSENTINEL123") == null);
    try testing.expect(std.mem.indexOf(u8, raw, "you are zcode") == null);
    try testing.expect(std.mem.indexOf(u8, raw, "[REDACTED-BODY]") != null);
    // The event name is metadata and must survive, so the decision trail
    // is still readable with bodies redacted.
    try testing.expect(std.mem.indexOf(u8, raw, "model_prompt") != null);
}

test "privacy mode keeps JSON metadata and blanks only body-bearing keys" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
    defer audit.deinit();
    audit.setRedactPromptBodies(true);

    try audit.log("tool_invocation",
        \\{"tool_name":"shell","args":"cat /etc/shadow","risk_tier":"high","exit_status":0}
    );

    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);

    try testing.expect(std.mem.indexOf(u8, raw, "/etc/shadow") == null);
    try testing.expect(std.mem.indexOf(u8, raw, "[REDACTED-BODY]") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "shell") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "high") != null);
}

test "logEntry returns the redacted payload, ts, hmac and chain position that were written" {
    // Regression: the control-plane copy was built from the caller's
    // original payload with no hmac, so it bypassed both redactors and
    // could not be re-verified after ingest.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
    defer audit.deinit();

    var entry = try audit.logEntry("tool_invocation",
        \\{"tool_name":"shell","token":"ghp_0123456789012345678901234567890123456789"}
    );
    defer entry.deinit();

    // The secret the local line redacts must also be gone from what the
    // caller is handed to ship onwards.
    try testing.expect(std.mem.indexOf(u8, entry.payload, "ghp_") == null);
    try testing.expect(std.mem.indexOf(u8, entry.payload, "[REDACTED]") != null);
    try testing.expectEqual(@as(usize, 64), entry.hmac.len);
    // Line 1 of a new day file is the chain link; the event is line 2.
    try testing.expectEqual(@as(u64, 2), entry.chain.line);
    try testing.expectEqual(@as(u64, 2), entry.chain.seq);

    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);

    // Same hmac and same ts as the on-disk line: the dedupe tuple
    // (ts, event, hmac) the SIEM is documented to key on is now
    // reconstructible from the shipped record.
    try testing.expect(std.mem.indexOf(u8, raw, entry.hmac) != null);
    const last = testLastLine(raw);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, last, .{});
    defer parsed.deinit();
    try testing.expectEqual(entry.ts, parsed.value.object.get("ts").?.integer);
    try testing.expectEqualStrings(entry.payload, parsed.value.object.get("payload").?.string);
    // And `chain.hash` is the SHA-256 of that line, newline included.
    const want = std.fmt.bytesToHex(lineHash(last), .lower);
    try testing.expectEqualStrings(&want, &entry.chain.hash);
}

test "audit entries carry attribution and the HMAC covers it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);

    {
        var audit = try AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
        defer audit.deinit();
        audit.setSessionId("sess-abc123");
        try testing.expect(audit.attribution.pid != 0);
        try audit.log("session_start", "{\"mode\":\"test\"}");
        try audit.log("tool_invocation", "{\"tool_name\":\"shell\"}");
    }

    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "\"actor\"") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "sess-abc123") != null);

    const ok = try verifyLog(testing.allocator, log_dir, log_path);
    try testing.expect(ok.ok);
    try testing.expectEqual(@as(usize, 3), ok.entries); // link + 2 events

    // Re-attributing a line to another session must break verification:
    // the envelope is inside the HMAC, not just the chain hash.
    const tampered = try std.mem.replaceOwned(u8, testing.allocator, raw, "sess-abc123", "sess-xxxxxx");
    defer testing.allocator.free(tampered);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = log_path, .data = tampered });
    const bad = try verifyLog(testing.allocator, log_dir, log_path);
    try testing.expect(!bad.ok);
    try testing.expectEqual(@as(usize, 1), bad.first_bad_line);
}

test "scanFile hashes the last complete line and counts lines" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(rt.io, "audit.jsonl", .{ .read = true, .truncate = true });
    defer file.close(rt.io);

    const empty = try scanFile(file, 0);
    try testing.expectEqualSlices(u8, &zero_hash, &empty.last_hash);
    try testing.expectEqual(@as(u64, 0), empty.lines);

    try file.writeStreamingAll(rt.io, "line one\nline two\npartial-no-newline");
    const tail = try scanFile(file, try file.length(rt.io));
    var expected: [32]u8 = undefined;
    Sha256.hash("line two\n", &expected, .{});
    try testing.expectEqualSlices(u8, &expected, &tail.last_hash);
    try testing.expectEqual(@as(u64, 2), tail.lines);
    try testing.expectEqual(@as(u64, "partial-no-newline".len), tail.torn_bytes);
}

test "audit HMAC key parser requires exact length" {
    try testing.expectError(error.InvalidHmacKey, parseHmacKeyBytes("short"));
    try testing.expectError(error.InvalidHmacKey, parseHmacKeyBytes("123456789012345678901234567890123"));
    const key = try parseHmacKeyBytes("12345678901234567890123456789012");
    try testing.expectEqual(@as(usize, 32), key.len);
}

test "audit HMAC key permissions reject group/world access" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "hmac.key", .data = "12345678901234567890123456789012" });
    const file = try tmp.dir.openFile(rt.io, "hmac.key", .{ .mode = .read_write });
    defer file.close(rt.io);
    file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o644)) catch return error.SkipZigTest;

    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const key_path = try std.fs.path.join(testing.allocator, &.{ root, "hmac.key" });
    defer testing.allocator.free(key_path);

    try testing.expectError(error.InsecureHmacKeyPermissions, validateHmacKeyFilePermissions(key_path));
    try file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600));
    try validateHmacKeyFilePermissions(key_path);
}

test "DATA-02: sessions that start together on a fresh home share one audit key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(root);
    const Starter = struct {
        fn go(dir: []const u8, out: *[32]u8) void {
            const loaded = loadOrCreateHmacKey(std.heap.page_allocator, dir) catch return;
            out.* = loaded.key;
        }
    };
    var keys: [8][32]u8 = @splat(@splat(0));
    var threads: [8]std.Thread = undefined;
    for (&threads, &keys) |*t, *k| t.* = try std.Thread.spawn(.{}, Starter.go, .{ root, k });
    for (threads) |t| t.join();
    const on_disk = try loadHmacKeyReadOnly(std.testing.allocator, root);
    for (keys) |k| try std.testing.expectEqualSlices(u8, &on_disk, &k);
}

test "audit HMAC key loader rejects malformed existing key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "hmac.key", .data = "short" });
    const file = try tmp.dir.openFile(rt.io, "hmac.key", .{ .mode = .read_write });
    defer file.close(rt.io);
    file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch return error.SkipZigTest;

    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    try testing.expectError(error.InvalidHmacKey, loadHmacKeyReadOnly(testing.allocator, root));
    try testing.expectError(error.InvalidHmacKey, loadOrCreateHmacKey(testing.allocator, root));
}

test "redactSecrets strips JSON fields matching sensitive key names" {
    const allocator = testing.allocator;

    // Provider-specific token without a known prefix is redacted when
    // it sits in a field whose key matches the heuristic.
    const ds = "{\"api_key\":\"DeepSeek-aBcDeFgHiJkL\", \"other\":\"ok\"}";
    const r1 = try redactSecrets(allocator, ds);
    defer allocator.free(r1);
    try testing.expect(std.mem.indexOf(u8, r1, "DeepSeek-aBcDeFgHiJkL") == null);
    try testing.expect(std.mem.indexOf(u8, r1, "\"api_key\":\"[REDACTED]\"") != null);
    // Non-sensitive field is preserved.
    try testing.expect(std.mem.indexOf(u8, r1, "\"other\":\"ok\"") != null);

    // Case-insensitive match on the key name.
    const cap = "{\"Authorization\":\"Bearer xyz-123-something-secret-longenough\"}";
    const r2 = try redactSecrets(allocator, cap);
    defer allocator.free(r2);
    try testing.expect(std.mem.indexOf(u8, r2, "xyz-123-something") == null);

    // Whitespace between colon and value is tolerated.
    const ws = "{\"secret\": \"hidden-12345\"}";
    const r3 = try redactSecrets(allocator, ws);
    defer allocator.free(r3);
    try testing.expect(std.mem.indexOf(u8, r3, "hidden-12345") == null);
}

test "a payload with invalid UTF-8 still writes a verifiable string payload" {
    // `std.json` serialises a byte slice that fails `utf8ValidateSlice` as an
    // array of byte integers, so a payload carrying one stray byte produced
    // `"payload":[123,34,...]` on disk -- which `verifyLog` rejects with
    // "payload not string", breaking chain verification for every later line.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
    defer audit.deinit();

    try audit.log("tool_invocation", "{\"tool_name\":\"shell\",\"note\":\"raw \xff\xfe bytes\"}");
    try audit.log("tool_invocation", "{\"tool_name\":\"shell\",\"note\":\"plain\"}");

    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);

    // Never the byte-array form.
    try testing.expect(std.mem.indexOf(u8, raw, "\"payload\":[") == null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"payload\":\"") != null);
    // Metadata beside the bad byte survives, and the chain still verifies.
    try testing.expect(std.mem.indexOf(u8, raw, "shell") != null);

    const result = try verifyLog(testing.allocator, log_dir, log_path);
    try testing.expect(result.ok);
    try testing.expectEqual(@as(usize, 3), result.entries);
}

test "privacy mode blanks a body std.json serialised as a byte array" {
    // Regression (enterprise-ops-001 bypass): `std.json.Stringify` writes a
    // `[]const u8` that fails `utf8ValidateSlice` as a JSON *array of byte
    // integers* instead of a string, so `model_prompt` came out as
    // `{"prompt":[83,69,67,...],"chars":N}`. The old textual redactor only
    // blanked a value when the byte after the colon was `"`, so the byte
    // array was copied through verbatim and the prompt was fully
    // recoverable with privacy_redact_prompt_bodies = true.
    const allocator = testing.allocator;

    const as_array = "{\"prompt\":[83,69,67,82,69,84],\"chars\":6}";
    const red = try redactForPrivacy(allocator, as_array);
    defer allocator.free(red);
    try testing.expect(std.mem.indexOf(u8, red, "83,69,67") == null);
    try testing.expect(std.mem.indexOf(u8, red, "\"prompt\":\"[REDACTED-BODY]\"") != null);
    // Metadata beside the body still survives.
    try testing.expect(std.mem.indexOf(u8, red, "\"chars\":6") != null);
}

test "privacy mode blanks a non-string body of any JSON type, at any depth" {
    const allocator = testing.allocator;

    // Object-valued and number-valued bodies are blanked too: the check is
    // structural now, so no serialiser quirk can reopen the hole.
    const nested =
        \\{"tool_name":"shell","call":{"args":{"cmd":"cat /etc/shadow"},"ok":true},"output":12345}
    ;
    const red = try redactForPrivacy(allocator, nested);
    defer allocator.free(red);
    try testing.expect(std.mem.indexOf(u8, red, "/etc/shadow") == null);
    try testing.expect(std.mem.indexOf(u8, red, "12345") == null);
    try testing.expect(std.mem.indexOf(u8, red, "\"args\":\"[REDACTED-BODY]\"") != null);
    try testing.expect(std.mem.indexOf(u8, red, "\"output\":\"[REDACTED-BODY]\"") != null);
    try testing.expect(std.mem.indexOf(u8, red, "\"tool_name\":\"shell\"") != null);
    try testing.expect(std.mem.indexOf(u8, red, "\"ok\":true") != null);

    // A body inside an array element is reached as well.
    const in_array =
        \\{"messages":[{"role":"user","content":"SECRETSENTINEL"}]}
    ;
    const red2 = try redactForPrivacy(allocator, in_array);
    defer allocator.free(red2);
    try testing.expect(std.mem.indexOf(u8, red2, "SECRETSENTINEL") == null);
    try testing.expect(std.mem.indexOf(u8, red2, "\"role\":\"user\"") != null);
}

test "sanitizeUtf8Alloc keeps non-UTF-8 bodies scannable by redactSecrets" {
    // The byte-array serialisation also defeats `redactSecrets`: a `ghp_`
    // token inside a non-UTF-8 prompt becomes a list of numbers, matches no
    // known prefix, and ships to the log in the clear. Secret redaction
    // cannot fail closed the way the privacy pass does, so the fix is to
    // never produce the array form -- sanitise before serialising.
    const allocator = testing.allocator;
    const token = "gh" ++ "p_" ++ "demoToken1234567890";
    const raw = token ++ " \xff\xfe trailing";

    // Document the serialiser behaviour this guards against.
    const unsanitised = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{ .prompt = raw }, .{})});
    defer allocator.free(unsanitised);
    try testing.expect(std.mem.startsWith(u8, unsanitised, "{\"prompt\":["));

    const clean = try sanitizeUtf8Alloc(allocator, raw);
    defer allocator.free(clean);
    try testing.expect(std.unicode.utf8ValidateSlice(clean));
    try testing.expect(std.mem.startsWith(u8, clean, token));

    const sanitised = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{ .prompt = clean }, .{})});
    defer allocator.free(sanitised);
    try testing.expect(std.mem.startsWith(u8, sanitised, "{\"prompt\":\""));

    const secret_redacted = try redactSecrets(allocator, sanitised);
    defer allocator.free(secret_redacted);
    try testing.expect(std.mem.indexOf(u8, secret_redacted, "demoToken") == null);
    try testing.expect(std.mem.indexOf(u8, secret_redacted, "[REDACTED]") != null);

    // Valid input is passed through unchanged.
    const ok = try sanitizeUtf8Alloc(allocator, "héllo ✓");
    defer allocator.free(ok);
    try testing.expectEqualStrings("héllo ✓", ok);
}

test "utf8TruncateLen never cuts inside a codepoint" {
    // `truncateAuditArgs` used to cut at a fixed 4096-byte boundary, which
    // *manufactures* invalid UTF-8 out of a valid argument string.
    const two_byte = "é"; // 0xC3 0xA9
    const three_byte = "✓"; // 0xE2 0x9C 0x93

    // Cap landing on the second byte of a 2-byte sequence.
    const a = "ab" ++ two_byte ++ "cd";
    try testing.expectEqual(@as(usize, 2), utf8TruncateLen(a, 3));
    try testing.expect(std.unicode.utf8ValidateSlice(a[0..utf8TruncateLen(a, 3)]));

    // Cap landing inside a 3-byte sequence, at either continuation byte.
    const b = "x" ++ three_byte ++ "y";
    try testing.expectEqual(@as(usize, 1), utf8TruncateLen(b, 2));
    try testing.expectEqual(@as(usize, 1), utf8TruncateLen(b, 3));
    // Cap exactly on the boundary after the sequence keeps it whole.
    try testing.expectEqual(@as(usize, 4), utf8TruncateLen(b, 4));

    // Shorter than the cap is returned whole; ASCII is never moved.
    try testing.expectEqual(@as(usize, 3), utf8TruncateLen("abc", 99));
    try testing.expectEqual(@as(usize, 2), utf8TruncateLen("abcd", 2));
}

test "privacy mode survives a payload that is JSON but not an object" {
    const allocator = testing.allocator;
    // A bare array or string is un-redactable by key -> blanked wholesale.
    for ([_][]const u8{ "[1,2,3]", "\"bare string\"", "42", "{not json", "" }) |payload| {
        const red = try redactForPrivacy(allocator, payload);
        defer allocator.free(red);
        if (payload.len == 0) {
            try testing.expectEqualStrings("", red);
        } else {
            try testing.expectEqualStrings("[REDACTED-BODY]", red);
        }
    }
}

test "redacts api-like keys" {
    const allocator = testing.allocator;
    const sample = "token=" ++ "sk" ++ "-" ++ "demo" ++ "Secret" ++ "123" ++ " done";
    const redacted = try redactSecrets(allocator, sample);
    defer allocator.free(redacted);

    try testing.expect(std.mem.indexOf(u8, redacted, "demoSecret") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "[REDACTED]") != null);
}

test "redacts GitHub personal access tokens" {
    const allocator = testing.allocator;
    const sample = "auth=" ++ "gh" ++ "p_" ++ "demoToken" ++ "1234567890" ++ " done";
    const redacted = try redactSecrets(allocator, sample);
    defer allocator.free(redacted);

    try testing.expect(std.mem.indexOf(u8, redacted, "1234567890") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "[REDACTED]") != null);
}

test "redacts AWS access key IDs" {
    const allocator = testing.allocator;
    const sample = "key=" ++ "AK" ++ "IA" ++ "DEMO" ++ "KEY" ++ "1234" ++ " done";
    const redacted = try redactSecrets(allocator, sample);
    defer allocator.free(redacted);

    try testing.expect(std.mem.indexOf(u8, redacted, "DEMOKEY") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "[REDACTED]") != null);
}

test "redacts generic long tokens with mixed case and digits" {
    const allocator = testing.allocator;
    const sample = "token=" ++ "aB3cD" ++ "4eF5g" ++ "H6iJ7" ++ "kL8mN" ++ "9oP0q" ++ " done";
    const redacted = try redactSecrets(allocator, sample);
    defer allocator.free(redacted);

    try testing.expect(std.mem.indexOf(u8, redacted, "aB3cD4eF5") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "[REDACTED]") != null);
}

test "preserves short non-secret strings" {
    const allocator = testing.allocator;
    const redacted = try redactSecrets(allocator, "hello world 123");
    defer allocator.free(redacted);

    try testing.expectEqualStrings("hello world 123", redacted);
}

test "preserves normal long strings without mixed case and digits" {
    const allocator = testing.allocator;
    const redacted = try redactSecrets(allocator, "this_is_a_normal_function_name_that_is_long");
    defer allocator.free(redacted);

    try testing.expectEqualStrings("this_is_a_normal_function_name_that_is_long", redacted);
}

test "redacts Stripe live keys" {
    const allocator = testing.allocator;
    const sample = "key=" ++ "sk" ++ "_live_" ++ "abc" ++ "DEF" ++ "123456" ++ "xyz";
    const redacted = try redactSecrets(allocator, sample);
    defer allocator.free(redacted);

    try testing.expect(std.mem.indexOf(u8, redacted, "abcDEF") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "[REDACTED]") != null);
}

test "redacts JWT tokens" {
    const allocator = testing.allocator;
    const sample = "auth=" ++ "ey" ++ "J" ++ "hbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig";
    const redacted = try redactSecrets(allocator, sample);
    defer allocator.free(redacted);

    try testing.expect(std.mem.indexOf(u8, redacted, "hbGciOiJ") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "[REDACTED]") != null);
}

test "redacts database connection strings" {
    const allocator = testing.allocator;
    const sample = "db=" ++ "post" ++ "gres://" ++ "user:pass@host:5432/db done";
    const redacted = try redactSecrets(allocator, sample);
    defer allocator.free(redacted);

    try testing.expect(std.mem.indexOf(u8, redacted, "user:pass") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "[REDACTED]") != null);
}

test "redacts SendGrid keys" {
    const allocator = testing.allocator;
    const sample = "key=" ++ "SG" ++ "." ++ "abcDEF" ++ "123456" ++ "xyzABC done";
    const redacted = try redactSecrets(allocator, sample);
    defer allocator.free(redacted);

    try testing.expect(std.mem.indexOf(u8, redacted, "abcDEF") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "[REDACTED]") != null);
}

// --- DATA-07: structural redaction, the missing secret types ---------------

test "DATA-07: redaction output always parses and none of the corpus secrets survive" {
    // Regression: the redactor scanned the ENCODED payload and started a
    // match on the `n` of an escaped `\n`, leaving `\[REDACTED]` -- an
    // invalid JSON escape -- and it had no rule at all for PEM blocks,
    // URL userinfo, Bearer tokens, AWS secret keys or `password=`.
    const allocator = testing.allocator;
    const pem_body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj" ++
        "MzEfYyjiWA4R4/M2bS1GB4t7NXp98C3SC6dVMvDuictGeurT8jNbvJZHtCSuYEvu";
    const corpus = [_][]const u8{
        "curl https://admin:Hunter2Pass@db.internal.example/x",
        "Authorization: Bearer abcdef0123456789abcdef0123456789abcdef01",
        "AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        "DD_API_KEY=0123456789abcdef0123456789abcdef",
        "password=correct-horse-battery-staple",
        "-----BEGIN OPENSSH PRIVATE KEY-----\n" ++ pem_body ++ "\n-----END OPENSSH PRIVATE KEY-----",
        "-----BEGIN PRIVATE KEY-----\n" ++ pem_body ++ "\n", // cut off: no END line
        "export GITHUB_TOKEN=" ++ "gh" ++ "s_" ++ "A1b2C3d4E5f6G7h8I9j0K1l2M3n4",
        "token " ++ "gh" ++ "o_" ++ "A1b2C3d4E5f6G7h8I9j0 and " ++ "github" ++ "_pat_" ++ "11ABCDEFG0123456789_abcdefghijk",
        "slack " ++ "xa" ++ "pp-" ++ "1-A0123456789-0123456789012-abcdef",
        "{\"password\": \"s3cr3t-in-json-text\"}",
        "client_secret: 'shh-quoted-value'",
        "-H 'X-Api-Key: zz9plural-z-alpha'",
    };
    const sentinels = [_][]const u8{
        "Hunter2Pass",                     "abcdef0123456789abcdef0123456789abcdef01",
        "wJalrXUtnFEMI",                   "0123456789abcdef0123456789abcdef",
        "correct-horse-battery-staple",    "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cKj",
        "A1b2C3d4E5f6G7h8I9j0K1l2M3n4",    "A1b2C3d4E5f6G7h8I9j0",
        "11ABCDEFG0123456789_abcdefghijk", "A0123456789-0123456789012",
        "s3cr3t-in-json-text",             "shh-quoted-value",
        "zz9plural-z-alpha",
    };

    for (corpus) |text| {
        // As a tool would log it: inside a JSON payload, so the secret sits
        // after an escaped newline or quote.
        const payload = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
            .tool_name = "Bash",
            .args = text,
            .output = text,
            .exit_status = 0,
        }, .{})});
        defer allocator.free(payload);
        const red = try redactSecrets(allocator, payload);
        defer allocator.free(red);

        var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, red, .{}) catch |err| {
            std.debug.print("redacted payload no longer parses ({s}): {s}\n", .{ @errorName(err), red });
            return err;
        };
        defer parsed.deinit();
        try testing.expectEqualStrings("Bash", parsed.value.object.get("tool_name").?.string);
        for (sentinels) |s| {
            if (std.mem.indexOf(u8, red, s) != null) {
                std.debug.print("secret survived redaction: {s}\n  in: {s}\n", .{ s, red });
                return error.SecretSurvived;
            }
        }
    }
}

test "DATA-07: a secret right after an escaped newline keeps the payload valid JSON and its metadata" {
    // The exact r5 shape: `\nDD_API_KEY=...` inside the Bash output.
    const allocator = testing.allocator;
    const payload = "{\"tool_name\":\"Bash\",\"risk_tier\":\"MEDIUM\",\"approval_state\":\"user_approved\",\"exit_status\":0," ++
        "\"output\":\"AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY\\nDD_API_KEY=0123456789abcdef0123456789abcdef\\nok\"}";
    const red = try redactSecrets(allocator, payload);
    defer allocator.free(red);
    try testing.expect(std.mem.indexOf(u8, red, "\\[REDACTED]") == null);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, red, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("MEDIUM", obj.get("risk_tier").?.string);
    try testing.expectEqual(@as(i64, 0), obj.get("exit_status").?.integer);
    const out = obj.get("output").?.string;
    try testing.expect(std.mem.indexOf(u8, out, "wJalr") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\nok") != null);

    // Privacy mode on top keeps the record's metadata now that the payload
    // still parses; it used to blank the whole record.
    const priv = try redactForPrivacy(allocator, red);
    defer allocator.free(priv);
    try testing.expect(std.mem.indexOf(u8, priv, "\"tool_name\":\"Bash\"") != null);
    try testing.expect(std.mem.indexOf(u8, priv, "\"exit_status\":0") != null);
}

test "DATA-07: ordinary text is left readable" {
    const allocator = testing.allocator;
    const keep = [_][]const u8{
        "task-list and sklearn-style names",
        "/Users/zero/projects/zcode/src/App2/Components/HeaderView.swift",
        "git@github.com:org/repo.git and ssh://git@github.com/org/repo",
        "Bearer authentication is described in RFC 6750",
        "max_tokens=4096 token_count=12",
        "password: ${DB_PASSWORD}",
        "sha256 e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "PWD=/home/user/work",
    };
    for (keep) |text| {
        const red = try redactTextAlloc(allocator, text);
        defer allocator.free(red);
        try testing.expectEqualStrings(text, red);
    }
}

test "DATA-07: the redactor is linear: 1 MB of one character and of random base64 in well under a second" {
    const allocator = testing.allocator;
    const size = 1024 * 1024;
    const same = try allocator.alloc(u8, size);
    defer allocator.free(same);
    @memset(same, 'a');

    const b64 = try allocator.alloc(u8, size);
    defer allocator.free(b64);
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var seed: [8]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var prng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed, .little));
    for (b64) |*ch| ch.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];

    // Also the separator-heavy shapes that made per-position rescans
    // quadratic: every position a word start inside one long run.
    const dashes = try allocator.alloc(u8, size);
    defer allocator.free(dashes);
    for (dashes, 0..) |*ch, k| ch.* = if (k % 2 == 0) 'a' else '-';

    for ([_][]const u8{ same, b64, dashes }) |input| {
        const t0 = clock.monotonicNanos();
        const red = try redactTextAlloc(allocator, input);
        const elapsed = clock.monotonicNanos() - t0;
        allocator.free(red);
        if (elapsed >= std.time.ns_per_s) {
            std.debug.print("redacting 1 MB took {d} ms\n", .{elapsed / std.time.ns_per_ms});
            return error.RedactorNotLinear;
        }
    }

    // Through the logger's JSON path too.
    const payload = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{ .output = b64 }, .{})});
    defer allocator.free(payload);
    const t0 = clock.monotonicNanos();
    const red = try redactSecrets(allocator, payload);
    const elapsed = clock.monotonicNanos() - t0;
    allocator.free(red);
    try testing.expect(elapsed < std.time.ns_per_s);
}

// --- DATA-02: one valid chain across processes -----------------------------

const ConcurrentWriter = struct {
    log_dir: []const u8,
    count: usize,
    failed: bool = false,

    fn run(self: *ConcurrentWriter) void {
        var audit = AuditLogger.init(std.heap.smp_allocator, self.log_dir) catch {
            self.failed = true;
            return;
        };
        defer audit.deinit();
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            audit.log("tool_invocation", "{\"tool_name\":\"shell\",\"exit_status\":0}") catch {
                self.failed = true;
                return;
            };
        }
    }
};

test "DATA-02: concurrent writers keep every entry and one valid chain" {
    // Regression: each process wrote at its own idea of EOF with no lock and
    // kept its own prev_hash, so two sessions in one HOME lost lines, tore
    // lines and broke the chain. Each writer here has its own logger (its
    // own open file descriptions), as separate processes do.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    // Mint the key first so the writers do not race to create it.
    {
        var first = try AuditLogger.init(testing.allocator, log_dir);
        first.deinit();
    }

    const writers = 4;
    const per_writer = 40;
    var ctx: [writers]ConcurrentWriter = undefined;
    var threads: [writers]std.Thread = undefined;
    for (&ctx, &threads) |*c, *t| {
        c.* = .{ .log_dir = log_dir, .count = per_writer };
        t.* = try std.Thread.spawn(.{}, ConcurrentWriter.run, .{c});
    }
    for (threads) |t| t.join();
    for (ctx) |c| try testing.expect(!c.failed);

    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);
    try testing.expectEqual(@as(usize, writers * per_writer + 1), testCountLines(raw)); // + the link

    try testing.expectEqual(Verdict.intact, try testVerify(testing.allocator, log_dir, .{}));
}

// --- DATA-03: truncation and deletion are detected --------------------------

fn testWriteN(audit: *AuditLogger, n: usize) !void {
    var i: usize = 0;
    while (i < n) : (i += 1) try audit.log("tool_invocation", "{\"tool_name\":\"shell\",\"exit_status\":0}");
}

fn testTruncateLines(allocator: std.mem.Allocator, path: []const u8, drop: usize) !void {
    const raw = try testReadAll(allocator, path);
    defer allocator.free(raw);
    var keep_end: usize = raw.len;
    var dropped: usize = 0;
    while (dropped < drop) : (dropped += 1) {
        const body = raw[0 .. keep_end - 1];
        keep_end = (std.mem.lastIndexOfScalar(u8, body, '\n') orelse return error.TooShort) + 1;
    }
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = path, .data = raw[0..keep_end] });
}

fn testDirEntries(allocator: std.mem.Allocator, dir_path: []const u8) !usize {
    _ = allocator;
    var dir = try std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true });
    defer dir.close(rt.io);
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(rt.io)) |_| n += 1;
    return n;
}

test "DATA-03: a cut tail fails verification, before and after another session appends" {
    // Regression: cutting the last lines gave `OK: 7 entries verified`, and
    // after one more session the cut was invisible for good, because the
    // writer reseeded from whatever the last line now was.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);
    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);

    {
        var audit = try AuditLogger.init(testing.allocator, log_dir);
        defer audit.deinit();
        try testWriteN(&audit, 12);
    }
    try testing.expectEqual(Verdict.intact, try testVerify(testing.allocator, log_dir, .{}));

    try testTruncateLines(testing.allocator, log_path, 5);
    try testing.expectEqual(Verdict.missing, try testVerify(testing.allocator, log_dir, .{}));
    // Single-file mode sees it too (the head sits next to the file).
    try testing.expectEqual(Verdict.missing, try testVerify(testing.allocator, log_path, .{}));

    // The next session notices, records it, and the record stays.
    {
        var audit = try AuditLogger.init(testing.allocator, log_dir);
        defer audit.deinit();
        try testWriteN(&audit, 1);
    }
    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "truncated") != null);
    var report = try verifyPath(testing.allocator, log_dir, .{});
    defer report.deinit();
    try testing.expectEqual(Verdict.missing, report.verdict);
    try testing.expectEqual(@as(u8, 4), report.exitCode());
}

test "DATA-03: verify is read-only and refuses an empty or missing log" {
    // Regression: `rm audit-*.jsonl; zcode audit verify` printed `OK: 0
    // entries` and exit 0, because the logger -- initialised before the
    // command ran -- had recreated an empty file and possibly a key.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);
    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    {
        var audit = try AuditLogger.init(testing.allocator, log_dir);
        defer audit.deinit();
        try testWriteN(&audit, 3);
    }
    try std.Io.Dir.cwd().deleteFile(rt.io, log_path);
    const before = try testDirEntries(testing.allocator, log_dir);
    try testing.expectError(error.NoAuditFiles, verifyPath(testing.allocator, log_dir, .{}));
    try testing.expectError(error.FileNotFound, verifyPath(testing.allocator, log_path, .{}));
    try testing.expectEqual(before, try testDirEntries(testing.allocator, log_dir));

    // No key: cannot verify, and nothing is minted.
    var empty = testing.tmpDir(.{});
    defer empty.cleanup();
    const empty_dir = try test_helpers.tmpDirCwd(testing.allocator, &empty);
    defer testing.allocator.free(empty_dir);
    try empty.dir.writeFile(rt.io, .{ .sub_path = "audit-1.jsonl", .data = "{}\n" });
    try testing.expectError(error.HmacKeyMissing, verifyPath(testing.allocator, empty_dir, .{}));
    try testing.expectEqual(@as(usize, 1), try testDirEntries(testing.allocator, empty_dir));
}

test "DATA-03: a whole day deleted from the middle, and the newest day deleted, are detected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    const base: i64 = 20_000 * 86_400 + 3600;
    {
        var audit = try AuditLogger.initWithRetention(testing.allocator, log_dir, 0);
        defer audit.deinit();
        for (0..4) |d| {
            audit.test_now = base + @as(i64, @intCast(d)) * 86_400;
            try testWriteN(&audit, 3);
        }
    }
    try testing.expectEqual(Verdict.intact, try testVerify(testing.allocator, log_dir, .{}));

    // Day 2 of 4 goes: day 3's link dangles.
    const day2 = try dayFilePath(testing.allocator, log_dir, 20_001);
    defer testing.allocator.free(day2);
    const saved = try testReadAll(testing.allocator, day2);
    defer testing.allocator.free(saved);
    try std.Io.Dir.cwd().deleteFile(rt.io, day2);
    try testing.expectEqual(Verdict.missing, try testVerify(testing.allocator, log_dir, .{}));
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = day2, .data = saved });
    try testing.expectEqual(Verdict.intact, try testVerify(testing.allocator, log_dir, .{}));

    // The newest day goes: the sealed head points at nothing.
    const day4 = try dayFilePath(testing.allocator, log_dir, 20_003);
    defer testing.allocator.free(day4);
    try std.Io.Dir.cwd().deleteFile(rt.io, day4);
    try testing.expectEqual(Verdict.missing, try testVerify(testing.allocator, log_dir, .{}));
}

test "DATA-03: deleting log and key together starts a chain that says so" {
    // Regression: with log and hmac.key both gone, the next session began a
    // fresh chain that verified OK. The head's mirror outside the log
    // directory survives, and the new chain records the reset.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const log_dir = try std.fs.path.join(testing.allocator, &.{ root, "logs" });
    defer testing.allocator.free(log_dir);
    const mirror = try std.fs.path.join(testing.allocator, &.{ root, "audit.head" });
    defer testing.allocator.free(mirror);

    {
        var audit = try AuditLogger.initWithOptions(testing.allocator, log_dir, .{ .anchor_mirror_path = mirror });
        defer audit.deinit();
        try testWriteN(&audit, 5);
    }
    try testing.expectEqual(Verdict.intact, try testVerify(testing.allocator, log_dir, .{ .mirror_path = mirror }));

    try std.Io.Dir.cwd().deleteTree(rt.io, log_dir);
    {
        var audit = try AuditLogger.initWithOptions(testing.allocator, log_dir, .{ .anchor_mirror_path = mirror });
        defer audit.deinit();
        try testing.expect(audit.pending_reset != null);
        try testWriteN(&audit, 1);
    }
    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "reset") != null);
    try testing.expectEqual(Verdict.missing, try testVerify(testing.allocator, log_dir, .{ .mirror_path = mirror }));
}

test "DATA-03: days chain together and retention pruning is not reported as deletion" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    const base: i64 = 20_000 * 86_400 + 60;
    {
        var audit = try AuditLogger.initWithRetention(testing.allocator, log_dir, 0);
        defer audit.deinit();
        for (0..3) |d| {
            audit.test_now = base + @as(i64, @intCast(d)) * 86_400;
            try testWriteN(&audit, 2);
        }
    }
    // A long-lived process that crosses midnight writes the next day's file.
    const day3 = try dayFilePath(testing.allocator, log_dir, 20_002);
    defer testing.allocator.free(day3);
    const d3 = try testReadAll(testing.allocator, day3);
    defer testing.allocator.free(d3);
    try testing.expect(std.mem.indexOf(u8, d3, "\"prev_day\\\":20001") != null);

    // Ten days later with a 5-day window: the three old days go, under the
    // lock, the removal is logged, and the chain still verifies.
    {
        var audit = try AuditLogger.initWithRetention(testing.allocator, log_dir, 5);
        defer audit.deinit();
        audit.test_now = base + 10 * 86_400;
        try testWriteN(&audit, 1);
    }
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io, day3, .{}));
    var report = try verifyPath(testing.allocator, log_dir, .{});
    defer report.deinit();
    try testing.expectEqual(Verdict.intact, report.verdict);
    const today = try dayFilePath(testing.allocator, log_dir, 20_010);
    defer testing.allocator.free(today);
    const t = try testReadAll(testing.allocator, today);
    defer testing.allocator.free(t);
    try testing.expect(std.mem.indexOf(u8, t, retention_event) != null);
}

// --- DATA-04: no false tamper alarms ----------------------------------------

test "DATA-04: a 100 KiB last line followed by a restart still verifies" {
    // Regression: reseeding read a 64 KiB tail; a longer last line restarted
    // the chain from zero and `audit verify` then reported tampering.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    const big = try testing.allocator.alloc(u8, 100 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    const payload = try std.fmt.allocPrint(testing.allocator, "{f}", .{std.json.fmt(.{ .response = big }, .{})});
    defer testing.allocator.free(payload);
    {
        var audit = try AuditLogger.init(testing.allocator, log_dir);
        defer audit.deinit();
        try audit.log("model_response", payload);
    }
    // Lose the head so the restart has to read the file itself.
    const head = try std.fs.path.join(testing.allocator, &.{ log_dir, head_file_name });
    defer testing.allocator.free(head);
    try std.Io.Dir.cwd().deleteFile(rt.io, head);
    {
        var audit = try AuditLogger.init(testing.allocator, log_dir);
        defer audit.deinit();
        try testWriteN(&audit, 2);
    }
    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    const result = try verifyLog(testing.allocator, log_dir, log_path);
    try testing.expect(result.ok);
    // link, the big response, the mark the second writer leaves when it finds
    // no sealed head, and its two entries.
    try testing.expectEqual(@as(usize, 5), result.entries);
}

test "DATA-04: a collected log directory verifies elsewhere with its own key, or with --key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const src = try std.fs.path.join(testing.allocator, &.{ root, "endpoint" });
    defer testing.allocator.free(src);
    {
        var audit = try AuditLogger.init(testing.allocator, src);
        defer audit.deinit();
        try testWriteN(&audit, 4);
    }
    // "Collect" it: copy the directory's files elsewhere.
    const dst = try std.fs.path.join(testing.allocator, &.{ root, "evidence" });
    defer testing.allocator.free(dst);
    try paths.ensureDir(dst);
    const day_name = std.fs.path.basename(try testAuditLogPath(testing.allocator, src));
    defer testing.allocator.free(std.fs.path.dirname(day_name) orelse "");
    var names_buf: [3][]const u8 = .{ key_file_name, head_file_name, "" };
    const log_path = try testAuditLogPath(testing.allocator, src);
    defer testing.allocator.free(log_path);
    names_buf[2] = std.fs.path.basename(log_path);
    for (names_buf) |n| {
        const from = try std.fs.path.join(testing.allocator, &.{ src, n });
        defer testing.allocator.free(from);
        const to = try std.fs.path.join(testing.allocator, &.{ dst, n });
        defer testing.allocator.free(to);
        const data = try testReadAll(testing.allocator, from);
        defer testing.allocator.free(data);
        try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = to, .data = data });
        const f = try std.Io.Dir.cwd().openFile(rt.io, to, .{ .mode = .read_write });
        defer f.close(rt.io);
        try f.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600));
    }
    try testing.expectEqual(Verdict.intact, try testVerify(testing.allocator, dst, .{}));

    // Key kept apart from the log: --key.
    const moved_key = try std.fs.path.join(testing.allocator, &.{ root, "evidence.key" });
    defer testing.allocator.free(moved_key);
    const dst_key = try std.fs.path.join(testing.allocator, &.{ dst, key_file_name });
    defer testing.allocator.free(dst_key);
    try std.Io.Dir.renameAbsolute(dst_key, moved_key, rt.io);
    try testing.expectError(error.HmacKeyMissing, verifyPath(testing.allocator, dst, .{}));
    try testing.expectEqual(Verdict.intact, try testVerify(testing.allocator, dst, .{ .key_path = moved_key }));
}

test "DATA-04: a log written by 0.12.117 is reported as legacy, not as tampered" {
    // A pre-anchoring log: no link record, chain seeded from zero, one fork
    // where a second session chained from an older line.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);
    const loaded = try loadOrCreateHmacKey(testing.allocator, log_dir);
    const key = loaded.key;

    var content = std_io.StringBuilder.init(testing.allocator);
    defer content.deinit();
    var prev: [32]u8 = zero_hash;
    var fork_from: [32]u8 = zero_hash;
    for (0..6) |k| {
        const ts: i64 = 1_798_000_000 + @as(i64, @intCast(k));
        const payload = "{\"tool_name\":\"shell\"}";
        // Line 5 chains from line 3, as a concurrent writer used to.
        const chain_from = if (k == 4) fork_from else prev;
        const mac = std.fmt.bytesToHex(entryHmac(key, chain_from, ts, "tool_invocation", payload, .{}), .lower);
        const line = try std.fmt.allocPrint(testing.allocator, "{f}\n", .{std.json.fmt(.{ .ts = ts, .event = "tool_invocation", .payload = payload, .hmac = mac }, .{})});
        defer testing.allocator.free(line);
        try content.appendSlice(line);
        if (k == 1) fork_from = lineHash(line[0 .. line.len - 1]);
        prev = lineHash(line[0 .. line.len - 1]);
    }
    const path = try dayFilePath(testing.allocator, log_dir, 20_800);
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = path, .data = content.items() });

    var report = try verifyPath(testing.allocator, log_dir, .{});
    defer report.deinit();
    try testing.expectEqual(Verdict.legacy, report.verdict);
    try testing.expectEqual(@as(u8, 3), report.exitCode());
    try testing.expectEqual(@as(usize, 6), report.entries);

    // Those versions also overwrote each other's lines, so a line can chain
    // from one that is gone; inside the legacy part that cannot be told
    // apart from an edit, and is reported as legacy rather than tampering.
    const edited = try std.mem.replaceOwned(u8, testing.allocator, content.items(), "shell", "shelL");
    defer testing.allocator.free(edited);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = path, .data = edited });
    try testing.expectEqual(Verdict.legacy, try testVerify(testing.allocator, log_dir, .{}));
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = path, .data = content.items() });

    // The first write after the upgrade continues that file, marks where
    // anchored writing starts, and anchors it.
    {
        var audit = try AuditLogger.init(testing.allocator, log_dir);
        defer audit.deinit();
        audit.test_now = 20_800 * 86_400 + 10;
        try testWriteN(&audit, 2);
    }
    try testing.expectEqual(Verdict.legacy, try testVerify(testing.allocator, log_dir, .{})); // the fork stays on record
    // After the mark, an edit is an edit.
    const upgraded = try testReadAll(testing.allocator, path);
    defer testing.allocator.free(upgraded);
    const last = testLastLine(upgraded);
    const at = std.mem.lastIndexOf(u8, upgraded, last).?;
    const tampered = try std.mem.concat(testing.allocator, u8, &.{ upgraded[0..at], "{\"ts\":1,\"event\":\"x\",\"payload\":\"{}\",\"hmac\":\"00\"}\n" });
    defer testing.allocator.free(tampered);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = path, .data = tampered });
    try testing.expectEqual(Verdict.altered, try testVerify(testing.allocator, log_dir, .{}));
}

// --- OPS-07: a logger that cannot start does not stop zcode -----------------

test "OPS-07: an unavailable logger refuses writes, reports itself, and never invents a key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try AuditLogger.initUnavailable(testing.allocator, log_dir, .{}, error.AccessDenied);
    defer audit.deinit();
    try testing.expectError(error.AccessDenied, audit.log("session_start", "{}"));
    try testing.expectEqual(@as(u64, 1), audit.failed_writes);
    try testing.expectEqualStrings("AccessDenied", audit.health().failing);
    // Nothing was written: no day file, no key.
    try testing.expectEqual(@as(usize, 0), try testDirEntries(testing.allocator, log_dir));
    // Without fail-closed a tool still runs; with it, it is refused.
    try testing.expect(audit.toolStartRefusal(testing.allocator, "Bash", "{}") == null);
    audit.setFailClosed(true);
    const refusal = audit.toolStartRefusal(testing.allocator, "Bash", "{}") orelse return error.TestExpectedRefusal;
    testing.allocator.free(refusal);

    // The operator hint is chosen from the error and never says "delete".
    for ([_]anyerror{ error.AccessDenied, error.NoSpaceLeft, error.InvalidHmacKey, error.InsecureHmacKeyPermissions, error.Unexpected }) |e| {
        try testing.expect(std.mem.indexOf(u8, startupProblem(e), "delete") == null);
    }
    try testing.expect(std.mem.indexOf(u8, startupProblem(error.NoSpaceLeft), "disk is full") != null);
}

// --- OPS-13: a call that never finishes still leaves a record ---------------

test "OPS-13: tool_start and tool_invocation share a call_id; an unfinished call is reported" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try AuditLogger.init(testing.allocator, log_dir);
    defer audit.deinit();
    const digest = sha256Hex("command=sleep 100");
    const id = audit.beginToolCall("Bash", &digest);
    const start = try std.fmt.allocPrint(testing.allocator, "{f}", .{std.json.fmt(.{ .call_id = id, .tool_name = "Bash" }, .{})});
    defer testing.allocator.free(start);
    try testing.expect(audit.toolStartRefusal(testing.allocator, "Bash", start) == null);

    // Killed here: the start is on disk, and verify says the call never ended.
    var report = try verifyPath(testing.allocator, log_dir, .{});
    try testing.expectEqual(Verdict.intact, report.verdict);
    var noted = false;
    for (report.findings.items) |f| {
        if (std.mem.indexOf(u8, f.message, "no recorded outcome") != null) noted = true;
    }
    report.deinit();
    try testing.expect(noted);

    // The outcome carries the same id, and closes it.
    const end_id = audit.endToolCall("Bash", &digest) orelse return error.TestExpectedCallId;
    try testing.expectEqualSlices(u8, &id, &end_id);
    try testing.expect(audit.endToolCall("Bash", &digest) == null);
    const done = try std.fmt.allocPrint(testing.allocator, "{f}", .{std.json.fmt(.{ .call_id = end_id, .tool_name = "Bash" }, .{})});
    defer testing.allocator.free(done);
    try audit.log("tool_invocation", done);
    var after = try verifyPath(testing.allocator, log_dir, .{});
    defer after.deinit();
    for (after.findings.items) |f| try testing.expect(std.mem.indexOf(u8, f.message, "no recorded outcome") == null);
}

// --- DATA-14: failures are visible; fail-closed refuses ---------------------

test "DATA-14: a failed write is counted and recorded; fail-closed refuses the tool" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try AuditLogger.init(testing.allocator, log_dir);
    defer audit.deinit();
    try testWriteN(&audit, 1);

    // Make the day file unwritable.
    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    {
        const f = try std.Io.Dir.cwd().openFile(rt.io, log_path, .{ .mode = .read_write });
        defer f.close(rt.io);
        try f.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o400));
    }
    // Root ignores the mode; nothing to test then.
    if (audit.log("tool_invocation", "{}")) |_| return error.SkipZigTest else |_| {}
    try testing.expectEqual(@as(u64, 1), audit.failed_writes);
    try testing.expect(audit.warned_write_failure);

    // Off: the tool goes ahead although its start could not be recorded.
    try testing.expect(audit.toolStartRefusal(testing.allocator, "Bash", "{}") == null);
    // On: the tool is refused, with a message saying what to do.
    audit.setFailClosed(true);
    const refusal = audit.toolStartRefusal(testing.allocator, "Bash", "{\"tool_name\":\"Bash\"}") orelse return error.TestExpectedRefusal;
    defer testing.allocator.free(refusal);
    try testing.expect(std.mem.indexOf(u8, refusal, "audit_fail_closed") != null);
    try testing.expect(audit.health() == .failing);

    // Writable again: the next entry records the gap.
    {
        const f = try std.Io.Dir.cwd().openFile(rt.io, log_path, .{ .mode = .read_only });
        defer f.close(rt.io);
        try f.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600));
    }
    try testing.expect(audit.toolStartRefusal(testing.allocator, "Bash", "{\"tool_name\":\"Bash\"}") == null);
    try testing.expectEqual(@as(u64, 0), audit.failed_writes);
    try testing.expect(audit.health() == .ok);
    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "write_failed") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "tool_start") != null);
    // The recorded gap is reported by verify.
    try testing.expectEqual(Verdict.missing, try testVerify(testing.allocator, log_dir, .{}));
}

test "events recorded before a logger exists are written once it is installed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    // Flush whatever earlier tests queued, so the queue has room.
    {
        var drain_tmp = testing.tmpDir(.{});
        defer drain_tmp.cleanup();
        const drain_dir = try test_helpers.tmpDirCwd(testing.allocator, &drain_tmp);
        defer testing.allocator.free(drain_dir);
        var drain = try AuditLogger.init(testing.allocator, drain_dir);
        installProcessLogger(&drain);
        drain.deinit();
    }
    try testing.expect(process_logger == null);

    recordEventFields("policy_sync", .{ .source = "control_plane", .applied = true });
    var audit = try AuditLogger.init(testing.allocator, log_dir);
    defer audit.deinit();
    installProcessLogger(&audit);
    recordEventFields("config_write", .{ .key = "theme" });

    const log_path = try testAuditLogPath(testing.allocator, log_dir);
    defer testing.allocator.free(log_path);
    const raw = try testReadAll(testing.allocator, log_path);
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "policy_sync") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "config_write") != null);
}

test "PromptDelta logs only what changed since the previous round" {
    const a = testing.allocator;
    var d: PromptDelta = .{};
    defer d.deinit(a);
    const p1 = "SYSTEM tools\n[HISTORY]\n[USER] fix the bug\n";
    const r1 = d.advance(a, p1, true);
    try testing.expectEqualStrings(p1, r1.delta(p1));
    // History is inserted between an unchanged head and an unchanged tail.
    const p2 = "SYSTEM tools\n[HISTORY]\nassistant: reading\ntool: ok\n[USER] fix the bug\n";
    const r2 = d.advance(a, p2, true);
    try testing.expectEqualStrings("assistant: reading\ntool: ok\n", r2.delta(p2));
    // And the previous prompt plus the step rebuilds the new one.
    const rebuilt = try std.mem.concat(a, u8, &.{ p1[0..r2.offset], r2.delta(p2), p1[p1.len - r2.tail ..] });
    defer a.free(rebuilt);
    try testing.expectEqualStrings(p2, rebuilt);
    // With bodies redacted nothing is kept.
    const r3 = d.advance(a, p2, false);
    try testing.expectEqual(@as(usize, 0), r3.offset);
    try testing.expectEqual(@as(usize, 0), d.prev.len);
}

test "redacting a long run of token characters takes linear time" {
    const n = 2 * 1024 * 1024;
    const buf = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(buf);
    @memset(buf, 'a');
    const clock_mod = @import("clock.zig");
    const started = clock_mod.nowMillis();
    const out = try redactSecrets(testing.allocator, buf);
    defer testing.allocator.free(out);
    try testing.expect(clock_mod.nowMillis() - started < 20_000);
}
