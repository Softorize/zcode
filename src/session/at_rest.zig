//! At-rest encryption for the conversation data zcode keeps under its home
//! directory: session transcripts, the prompt-history log, the title and
//! first-prompt sidecars, and checkpoint bundles.
//!
//! One key protects all of it -- the session key, `zcode:__session_key__` in
//! the keychain (or `ZCODE_SESSION_KEY`). This module owns three things that
//! used to be scattered or missing:
//!
//!   * The KEYRING. Every sealed item names the key it was sealed under by a
//!     key id (`kid`, a one-way fingerprint of the key), and rotation keeps
//!     the previous keys, so a rotated, re-provisioned or restored install
//!     still opens everything it wrote. A missing or locked key is an error
//!     with instructions whenever there is anything it would have opened --
//!     it is never silently replaced by a fresh one (that is how every older
//!     session used to be orphaned).
//!
//!   * The ENVELOPES. A JSON line (`{"type":"encrypted_v1","v":2,...}`) for
//!     line-oriented files, and a binary blob for whole files. Both are
//!     AES-256-GCM with a random 96-bit nonce, and both bind the ciphertext to
//!     WHAT it is through the associated data: a transcript record to its
//!     session id and position, a sidecar to its session and kind, a
//!     checkpoint file to its place in the checkpoint tree. Moving a sealed
//!     item somewhere else makes it fail authentication instead of being read
//!     as something it is not. Records written by 0.12.117 and earlier carry
//!     no binding (empty associated data); they still open, and are reported
//!     as unbound.
//!
//!   * The PROCESS-WIDE KEYRING. Prompt history, sidecars and bundles are
//!     written by code that never sees the `Store`, so the store installs its
//!     keyring here once at startup (`install`) and those writers seal with
//!     `active()`. Nothing is installed when encryption is off, and writers
//!     then fall back to plaintext files with mode 0600.

const std = @import("std");
const rt = @import("zcode_runtime");
const rng = @import("../core/rng.zig");
const keychain = @import("../core/keychain.zig");
const env_mod = @import("../core/env.zig");

const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const key_length = Aes256Gcm.key_length;
pub const Key = [key_length]u8;
/// 16 lowercase hex characters: the first 8 bytes of a domain-separated
/// SHA-256 of the key. Identifies a key without revealing anything about it.
pub const KeyId = [16]u8;

pub const record_type = "encrypted_v1";
/// Envelope version that carries `kid` and binds its associated data.
pub const bound_version: i64 = 2;

pub const session_key_env = "ZCODE_SESSION_KEY";
/// The keychain account holding the CURRENT key. Same account and format
/// (64 hex chars) every earlier release used, so nothing has to migrate.
pub const current_key_account = "__session_key__";
/// Prefix of the write-once account each known key is ALSO kept under, as
/// `__session_key_<kid>__`. Rotation writes the new key there before it
/// touches `__session_key__`, which is what makes a kill at any point
/// recoverable.
const per_key_account_prefix = "__session_key_";
const per_key_account_suffix = "__";
/// Non-secret index of every key id this install has used, newest last.
/// Lets startup tell "no key was ever made" from "the key is gone".
pub const index_file_name = "session-keys.json";

/// Leading bytes of a sealed binary file. Starts with NUL so it can never be
/// mistaken for the JSON or text a legacy plaintext file holds.
pub const blob_magic = "\x00zcenc2\n";
const blob_header_len = blob_magic.len + 16 + Aes256Gcm.nonce_length + Aes256Gcm.tag_length;

pub const OpenError = error{
    /// The item is sealed and no keyring is loaded at all.
    SessionKeyRequired,
    /// The item names a key this install does not have (lost, or never here).
    SessionKeyUnknown,
    /// Malformed envelope, or the authentication tag did not verify: the
    /// bytes were altered, or the item was moved from where it was sealed.
    InvalidEncryptedRecord,
    OutOfMemory,
};

pub fn keyId(key: Key) KeyId {
    var h = Sha256.init(.{});
    h.update("zcode-session-key-id/v1\x00");
    h.update(&key);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    var out: KeyId = undefined;
    const alphabet = "0123456789abcdef";
    for (digest[0..8], 0..) |b, i| {
        out[i * 2] = alphabet[b >> 4];
        out[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return out;
}

pub const Source = enum { env, keychain, test_only };

pub const Keyring = struct {
    allocator: std.mem.Allocator,
    current: Key,
    current_id: KeyId,
    source: Source,
    /// `<zcode_home>`, where the key index lives. Owned. Empty for a test
    /// keyring, which then never touches the keychain.
    zcode_home: []u8,
    /// Keys other than `current`, loaded from the keychain the first time an
    /// item names one (or an unbound legacy record fails under `current`).
    /// Startup therefore pays for exactly one keychain read, as before.
    older: std.ArrayListUnmanaged(Entry) = .empty,
    /// Key ids the index lists whose key could not be read.
    missing: std.ArrayListUnmanaged(KeyId) = .empty,
    /// Set only AFTER `older` and `missing` are complete: a thread that sees
    /// it true reads both lists without the lock.
    older_loaded: std.atomic.Value(bool) = .init(false),
    lock: std.Io.Mutex = .init,
    /// This load created the key index: the first run of this release on the
    /// install (or the first with a key at all). The store then seals what
    /// older releases left in plaintext.
    first_run_of_release: bool = false,

    pub const Entry = struct { id: KeyId, key: Key };

    pub fn initForTest(allocator: std.mem.Allocator, key: Key) Keyring {
        return .{
            .allocator = allocator,
            .current = key,
            .current_id = keyId(key),
            .source = .test_only,
            .zcode_home = &.{},
            .older_loaded = .init(true),
        };
    }

    pub fn deinit(self: *Keyring) void {
        std.crypto.secureZero(u8, &self.current);
        for (self.older.items) |*e| std.crypto.secureZero(u8, &e.key);
        self.older.deinit(self.allocator);
        self.missing.deinit(self.allocator);
        if (self.zcode_home.len > 0) self.allocator.free(self.zcode_home);
        self.* = undefined;
    }

    /// Test seam and rotation helper: make `key` openable without making it
    /// current.
    pub fn addOlder(self: *Keyring, key: Key) !void {
        const id = keyId(key);
        if (std.mem.eql(u8, &id, &self.current_id)) return;
        for (self.older.items) |e| if (std.mem.eql(u8, &e.id, &id)) return;
        try self.older.append(self.allocator, .{ .id = id, .key = key });
    }

    fn ensureOlderLoaded(self: *Keyring) void {
        if (self.older_loaded.load(.acquire)) return;
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        if (self.older_loaded.load(.acquire)) return;
        defer self.older_loaded.store(true, .release);
        if (self.zcode_home.len == 0) return;
        var index = readIndex(self.allocator, self.zcode_home) catch return;
        defer index.deinit(self.allocator);
        for (index.keys) |kid| {
            if (std.mem.eql(u8, &kid, &self.current_id)) continue;
            const key = readPerKeyAccount(self.allocator, kid) catch {
                self.missing.append(self.allocator, kid) catch {};
                continue;
            };
            self.older.append(self.allocator, .{ .id = kid, .key = key }) catch {};
        }
    }

    /// The key named `kid`, loading older keys on first need.
    pub fn find(self: *Keyring, kid: []const u8) ?Key {
        if (kid.len == 16 and std.mem.eql(u8, kid, &self.current_id)) return self.current;
        self.ensureOlderLoaded();
        for (self.older.items) |e| {
            if (std.mem.eql(u8, &e.id, kid)) return e.key;
        }
        return null;
    }

    /// Every key, current first. For legacy items that name none.
    pub fn allKeys(self: *Keyring, out: *std.ArrayListUnmanaged(Key), allocator: std.mem.Allocator) !void {
        try out.append(allocator, self.current);
        self.ensureOlderLoaded();
        for (self.older.items) |e| try out.append(allocator, e.key);
    }

    pub fn isMissing(self: *Keyring, kid: []const u8) bool {
        self.ensureOlderLoaded();
        for (self.missing.items) |m| if (std.mem.eql(u8, &m, kid)) return true;
        return false;
    }
};

// --- process-wide keyring -------------------------------------------------

var active_keyring: ?*Keyring = null;

/// Install the keyring the session store loaded, for writers that never see
/// the store (prompt history, bundles). Called once, before any thread
/// starts. Passing null uninstalls.
pub fn install(kr: ?*Keyring) void {
    active_keyring = kr;
}

pub fn active() ?*Keyring {
    return active_keyring;
}

/// Uninstall `kr` only if it is the one installed (a store being torn down
/// must not clear another store's keyring).
pub fn uninstallIf(kr: *Keyring) void {
    if (active_keyring == kr) active_keyring = null;
}

// --- associated data ------------------------------------------------------

/// Purposes, so a sealed item of one kind can never be opened as another.
pub const Purpose = enum {
    record,
    history,
    sidecar,
    checkpoint,

    fn name(self: Purpose) []const u8 {
        return @tagName(self);
    }
};

fn buildAad(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, purpose: Purpose, kid: []const u8, binding: []const []const u8) !void {
    try buf.appendSlice(allocator, "zcode/at-rest/v2\x00");
    try buf.appendSlice(allocator, purpose.name());
    try buf.append(allocator, 0);
    try buf.appendSlice(allocator, kid);
    for (binding) |part| {
        try buf.append(allocator, 0);
        try buf.appendSlice(allocator, part);
    }
}

// --- JSON-line envelopes --------------------------------------------------

/// Seal one transcript record, bound to `session_id` and position `seq`.
/// Returns the envelope JSON (no newline). Caller owns it.
pub fn sealRecord(allocator: std.mem.Allocator, kr: *Keyring, plaintext: []const u8, session_id: []const u8, seq: u64) ![]u8 {
    var seq_buf: [24]u8 = undefined;
    const seq_str = std.fmt.bufPrint(&seq_buf, "{d}", .{seq}) catch unreachable;
    return sealLine(allocator, kr, plaintext, .record, &.{ session_id, seq_str }, .{ .sid = session_id, .seq = seq });
}

/// Seal a text item (a prompt-history entry, a sidecar value) as a JSON
/// envelope bound to `purpose` and `binding`. Caller owns the result.
pub fn sealText(allocator: std.mem.Allocator, kr: *Keyring, plaintext: []const u8, purpose: Purpose, binding: []const []const u8) ![]u8 {
    return sealLine(allocator, kr, plaintext, purpose, binding, .{});
}

const ClearFields = struct { sid: ?[]const u8 = null, seq: ?u64 = null };

fn sealLine(
    allocator: std.mem.Allocator,
    kr: *Keyring,
    plaintext: []const u8,
    purpose: Purpose,
    binding: []const []const u8,
    clear: ClearFields,
) ![]u8 {
    var aad: std.ArrayListUnmanaged(u8) = .empty;
    defer aad.deinit(allocator);
    try buildAad(&aad, allocator, purpose, &kr.current_id, binding);

    var nonce: [Aes256Gcm.nonce_length]u8 = undefined;
    rng.secureBytes(&nonce);
    const ciphertext = try allocator.alloc(u8, plaintext.len);
    defer allocator.free(ciphertext);
    var tag: [Aes256Gcm.tag_length]u8 = undefined;
    Aes256Gcm.encrypt(ciphertext, &tag, plaintext, aad.items, nonce, kr.current);

    const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
    const tag_hex = std.fmt.bytesToHex(tag, .lower);
    const cipher_hex = try allocator.alloc(u8, ciphertext.len * 2);
    defer allocator.free(cipher_hex);
    hexInto(cipher_hex, ciphertext);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;
    if (purpose == .record) {
        try w.print("{f}", .{std.json.fmt(.{
            .type = record_type,
            .v = bound_version,
            .alg = "aes-256-gcm",
            .kid = @as([]const u8, &kr.current_id),
            .sid = clear.sid orelse "",
            .seq = clear.seq orelse 0,
            .nonce = @as([]const u8, &nonce_hex),
            .tag = @as([]const u8, &tag_hex),
            .ciphertext = cipher_hex,
        }, .{})});
    } else {
        try w.print("{f}", .{std.json.fmt(.{
            .type = record_type,
            .v = bound_version,
            .alg = "aes-256-gcm",
            .kid = @as([]const u8, &kr.current_id),
            .ctx = purpose.name(),
            .nonce = @as([]const u8, &nonce_hex),
            .tag = @as([]const u8, &tag_hex),
            .ciphertext = cipher_hex,
        }, .{})});
    }
    return out.toOwnedSlice();
}

fn hexInto(dst: []u8, src: []const u8) void {
    const alphabet = "0123456789abcdef";
    for (src, 0..) |b, i| {
        dst[i * 2] = alphabet[b >> 4];
        dst[i * 2 + 1] = alphabet[b & 0x0f];
    }
}

/// What opening a transcript record learned besides its plaintext.
pub const OpenedRecord = struct {
    plaintext: []u8,
    /// False for a record written before records were bound (0.12.117 and
    /// earlier): it opened under empty associated data.
    bound: bool,
    /// The session the record says it belongs to (bound records only).
    /// Borrowed from the parsed envelope.
    sid: []const u8 = "",
    seq: u64 = 0,
};

/// Is `line` (cheaply) an encrypted envelope? A substring probe, used to skip
/// JSON parsing for plaintext lines on hot paths.
pub fn looksSealedLine(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "\"" ++ record_type ++ "\"") != null;
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        else => null,
    };
}

/// Open a parsed transcript-record envelope. A bound record is checked
/// against the session id and position it carries; the CALLER decides
/// whether that session is the one it is loading.
pub fn openRecord(allocator: std.mem.Allocator, kr_opt: ?*Keyring, obj: std.json.ObjectMap) OpenError!OpenedRecord {
    const kr = kr_opt orelse return error.SessionKeyRequired;
    const nonce_hex = getStr(obj, "nonce") orelse return error.InvalidEncryptedRecord;
    const tag_hex = getStr(obj, "tag") orelse return error.InvalidEncryptedRecord;
    const cipher_hex = getStr(obj, "ciphertext") orelse return error.InvalidEncryptedRecord;

    if (getInt(obj, "v")) |v| {
        if (v != bound_version) return error.InvalidEncryptedRecord;
        const kid = getStr(obj, "kid") orelse return error.InvalidEncryptedRecord;
        const sid = getStr(obj, "sid") orelse return error.InvalidEncryptedRecord;
        const seq_raw = getInt(obj, "seq") orelse return error.InvalidEncryptedRecord;
        if (seq_raw < 0) return error.InvalidEncryptedRecord;
        const seq: u64 = @intCast(seq_raw);
        const key = kr.find(kid) orelse return error.SessionKeyUnknown;
        var seq_buf: [24]u8 = undefined;
        const seq_str = std.fmt.bufPrint(&seq_buf, "{d}", .{seq}) catch unreachable;
        const pt = try openHex(allocator, key, kid, .record, &.{ sid, seq_str }, nonce_hex, tag_hex, cipher_hex);
        return .{ .plaintext = pt, .bound = true, .sid = sid, .seq = seq };
    }

    // Legacy (0.12.117 and earlier): no kid, empty associated data. Try the
    // current key first -- the common case -- then any older one.
    if (openLegacy(allocator, kr.current, nonce_hex, tag_hex, cipher_hex)) |pt| {
        return .{ .plaintext = pt, .bound = false };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    kr.ensureOlderLoaded();
    for (kr.older.items) |e| {
        if (openLegacy(allocator, e.key, nonce_hex, tag_hex, cipher_hex)) |pt| {
            return .{ .plaintext = pt, .bound = false };
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    return error.InvalidEncryptedRecord;
}

/// Open a text envelope sealed with `sealText` under the same purpose and
/// binding. `line` is the raw envelope JSON.
pub fn openText(allocator: std.mem.Allocator, kr_opt: ?*Keyring, line: []const u8, purpose: Purpose, binding: []const []const u8) OpenError![]u8 {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidEncryptedRecord,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidEncryptedRecord;
    return openTextValue(allocator, kr_opt, parsed.value.object, purpose, binding);
}

pub fn openTextValue(allocator: std.mem.Allocator, kr_opt: ?*Keyring, obj: std.json.ObjectMap, purpose: Purpose, binding: []const []const u8) OpenError![]u8 {
    const kr = kr_opt orelse return error.SessionKeyRequired;
    const kind = getStr(obj, "type") orelse return error.InvalidEncryptedRecord;
    if (!std.mem.eql(u8, kind, record_type)) return error.InvalidEncryptedRecord;
    if ((getInt(obj, "v") orelse 0) != bound_version) return error.InvalidEncryptedRecord;
    const ctx = getStr(obj, "ctx") orelse return error.InvalidEncryptedRecord;
    if (!std.mem.eql(u8, ctx, purpose.name())) return error.InvalidEncryptedRecord;
    const kid = getStr(obj, "kid") orelse return error.InvalidEncryptedRecord;
    const nonce_hex = getStr(obj, "nonce") orelse return error.InvalidEncryptedRecord;
    const tag_hex = getStr(obj, "tag") orelse return error.InvalidEncryptedRecord;
    const cipher_hex = getStr(obj, "ciphertext") orelse return error.InvalidEncryptedRecord;
    const key = kr.find(kid) orelse return error.SessionKeyUnknown;
    return openHex(allocator, key, kid, purpose, binding, nonce_hex, tag_hex, cipher_hex);
}

fn openHex(
    allocator: std.mem.Allocator,
    key: Key,
    kid: []const u8,
    purpose: Purpose,
    binding: []const []const u8,
    nonce_hex: []const u8,
    tag_hex: []const u8,
    cipher_hex: []const u8,
) OpenError![]u8 {
    var nonce: [Aes256Gcm.nonce_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&nonce, nonce_hex) catch return error.InvalidEncryptedRecord;
    if (nonce_hex.len != nonce.len * 2) return error.InvalidEncryptedRecord;
    var tag: [Aes256Gcm.tag_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&tag, tag_hex) catch return error.InvalidEncryptedRecord;
    if (tag_hex.len != tag.len * 2) return error.InvalidEncryptedRecord;
    if (cipher_hex.len % 2 != 0) return error.InvalidEncryptedRecord;
    const ciphertext = try allocator.alloc(u8, cipher_hex.len / 2);
    defer allocator.free(ciphertext);
    _ = std.fmt.hexToBytes(ciphertext, cipher_hex) catch return error.InvalidEncryptedRecord;

    var aad: std.ArrayListUnmanaged(u8) = .empty;
    defer aad.deinit(allocator);
    try buildAad(&aad, allocator, purpose, kid, binding);

    const plaintext = try allocator.alloc(u8, ciphertext.len);
    errdefer allocator.free(plaintext);
    Aes256Gcm.decrypt(plaintext, ciphertext, tag, aad.items, nonce, key) catch return error.InvalidEncryptedRecord;
    return plaintext;
}

fn openLegacy(allocator: std.mem.Allocator, key: Key, nonce_hex: []const u8, tag_hex: []const u8, cipher_hex: []const u8) OpenError![]u8 {
    var nonce: [Aes256Gcm.nonce_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&nonce, nonce_hex) catch return error.InvalidEncryptedRecord;
    var tag: [Aes256Gcm.tag_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&tag, tag_hex) catch return error.InvalidEncryptedRecord;
    if (cipher_hex.len % 2 != 0) return error.InvalidEncryptedRecord;
    const ciphertext = try allocator.alloc(u8, cipher_hex.len / 2);
    defer allocator.free(ciphertext);
    _ = std.fmt.hexToBytes(ciphertext, cipher_hex) catch return error.InvalidEncryptedRecord;
    const plaintext = try allocator.alloc(u8, ciphertext.len);
    errdefer allocator.free(plaintext);
    Aes256Gcm.decrypt(plaintext, ciphertext, tag, "", nonce, key) catch return error.InvalidEncryptedRecord;
    return plaintext;
}

/// Seal `plaintext` under the legacy (0.12.117) record format: no kid, empty
/// associated data. ONLY for tests and fixtures that must reproduce what an
/// older release wrote.
pub fn sealLegacyRecordForTest(allocator: std.mem.Allocator, key: Key, plaintext: []const u8) ![]u8 {
    var nonce: [Aes256Gcm.nonce_length]u8 = undefined;
    rng.secureBytes(&nonce);
    const ct = try allocator.alloc(u8, plaintext.len);
    defer allocator.free(ct);
    var tag: [Aes256Gcm.tag_length]u8 = undefined;
    Aes256Gcm.encrypt(ct, &tag, plaintext, "", nonce, key);
    const ct_hex = try allocator.alloc(u8, ct.len * 2);
    defer allocator.free(ct_hex);
    hexInto(ct_hex, ct);
    const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
    const tag_hex = std.fmt.bytesToHex(tag, .lower);
    return std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
        .type = record_type,
        .alg = "aes-256-gcm",
        .nonce = @as([]const u8, &nonce_hex),
        .tag = @as([]const u8, &tag_hex),
        .ciphertext = ct_hex,
    }, .{})});
}

// --- binary blobs (whole files) -------------------------------------------

pub fn isSealedBlob(bytes: []const u8) bool {
    return bytes.len >= blob_header_len and std.mem.startsWith(u8, bytes, blob_magic);
}

/// Seal a whole file's bytes. Layout: magic, kid (16 ascii hex), nonce, tag,
/// ciphertext. Caller owns the result.
pub fn sealBlob(allocator: std.mem.Allocator, kr: *Keyring, plaintext: []const u8, purpose: Purpose, binding: []const []const u8) ![]u8 {
    var aad: std.ArrayListUnmanaged(u8) = .empty;
    defer aad.deinit(allocator);
    try buildAad(&aad, allocator, purpose, &kr.current_id, binding);

    const out = try allocator.alloc(u8, blob_header_len + plaintext.len);
    errdefer allocator.free(out);
    @memcpy(out[0..blob_magic.len], blob_magic);
    @memcpy(out[blob_magic.len..][0..16], &kr.current_id);
    const nonce_off = blob_magic.len + 16;
    var nonce: [Aes256Gcm.nonce_length]u8 = undefined;
    rng.secureBytes(&nonce);
    @memcpy(out[nonce_off..][0..nonce.len], &nonce);
    var tag: [Aes256Gcm.tag_length]u8 = undefined;
    Aes256Gcm.encrypt(out[blob_header_len..], &tag, plaintext, aad.items, nonce, kr.current);
    @memcpy(out[nonce_off + nonce.len ..][0..tag.len], &tag);
    return out;
}

pub fn openBlob(allocator: std.mem.Allocator, kr_opt: ?*Keyring, bytes: []const u8, purpose: Purpose, binding: []const []const u8) OpenError![]u8 {
    if (!isSealedBlob(bytes)) return error.InvalidEncryptedRecord;
    const kr = kr_opt orelse return error.SessionKeyRequired;
    const kid = bytes[blob_magic.len..][0..16];
    const key = kr.find(kid) orelse return error.SessionKeyUnknown;
    const nonce_off = blob_magic.len + 16;
    const nonce = bytes[nonce_off..][0..Aes256Gcm.nonce_length].*;
    const tag = bytes[nonce_off + Aes256Gcm.nonce_length ..][0..Aes256Gcm.tag_length].*;

    var aad: std.ArrayListUnmanaged(u8) = .empty;
    defer aad.deinit(allocator);
    try buildAad(&aad, allocator, purpose, kid, binding);

    const ct = bytes[blob_header_len..];
    const plaintext = try allocator.alloc(u8, ct.len);
    errdefer allocator.free(plaintext);
    Aes256Gcm.decrypt(plaintext, ct, tag, aad.items, nonce, key) catch return error.InvalidEncryptedRecord;
    return plaintext;
}

/// Open `bytes` if sealed, else return a copy (a legacy plaintext file).
/// `sealed_out`, when given, reports which it was.
pub fn openBlobOrPlain(allocator: std.mem.Allocator, kr_opt: ?*Keyring, bytes: []const u8, purpose: Purpose, binding: []const []const u8, sealed_out: ?*bool) OpenError![]u8 {
    if (isSealedBlob(bytes)) {
        if (sealed_out) |p| p.* = true;
        return openBlob(allocator, kr_opt, bytes, purpose, binding);
    }
    if (sealed_out) |p| p.* = false;
    return allocator.dupe(u8, bytes);
}

/// Seal `plaintext` with the active keyring when there is one; otherwise
/// return a copy. For whole-file writers.
pub fn sealBlobIfActive(allocator: std.mem.Allocator, plaintext: []const u8, purpose: Purpose, binding: []const []const u8) ![]u8 {
    if (active()) |kr| return sealBlob(allocator, kr, plaintext, purpose, binding);
    return allocator.dupe(u8, plaintext);
}

// --- private files ----------------------------------------------------------

/// Write `bytes` to `target` through a uniquely named sibling temp file and a
/// rename, mode 0600, never following a symlink at the temp path. A reader
/// never sees a torn file, and two writers never share a temp file.
pub fn writeFileAtomicPrivate(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    var nonce: [6]u8 = undefined;
    rng.bytes(&nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.{s}.tmp", .{ target, &hex });
    defer allocator.free(tmp_path);
    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{
            .truncate = true,
            .exclusive = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer file.close(rt.io);
        errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};
        try file.writeStreamingAll(rt.io, bytes);
        file.sync(rt.io) catch {};
    }
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};
    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

// --- key index ------------------------------------------------------------

pub const Index = struct {
    current: ?KeyId = null,
    keys: []KeyId = &.{},

    pub fn deinit(self: *Index, allocator: std.mem.Allocator) void {
        allocator.free(self.keys);
    }

    pub fn contains(self: Index, kid: KeyId) bool {
        for (self.keys) |k| if (std.mem.eql(u8, &k, &kid)) return true;
        return false;
    }
};

fn indexPath(allocator: std.mem.Allocator, zcode_home: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ zcode_home, index_file_name });
}

/// Read the key index. error.FileNotFound when the install has none (a
/// fresh install, or one last run by 0.12.117 or earlier).
pub fn readIndex(allocator: std.mem.Allocator, zcode_home: []const u8) !Index {
    const path = try indexPath(allocator, zcode_home);
    defer allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024));
    defer allocator.free(bytes);
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return error.InvalidKeyIndex;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidKeyIndex;
    const obj = parsed.value.object;
    var out: Index = .{};
    if (getStr(obj, "current")) |c| {
        if (validKid(c)) out.current = c[0..16].*;
    }
    var list: std.ArrayListUnmanaged(KeyId) = .empty;
    errdefer list.deinit(allocator);
    if (obj.get("keys")) |v| if (v == .array) for (v.array.items) |item| {
        if (item != .string or !validKid(item.string)) continue;
        try list.append(allocator, item.string[0..16].*);
    };
    out.keys = try list.toOwnedSlice(allocator);
    return out;
}

fn validKid(s: []const u8) bool {
    if (s.len != 16) return false;
    for (s) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
    return true;
}

pub fn writeIndex(allocator: std.mem.Allocator, zcode_home: []const u8, current: KeyId, keys: []const KeyId) !void {
    const path = try indexPath(allocator, zcode_home);
    defer allocator.free(path);
    var strs = try allocator.alloc([]const u8, keys.len);
    defer allocator.free(strs);
    for (keys, 0..) |*k, i| strs[i] = k;
    const body = try std.fmt.allocPrint(allocator, "{f}\n", .{std.json.fmt(.{
        .version = 1,
        .note = "Key ids only (one-way fingerprints). The keys are in the keychain as zcode/__session_key__ and zcode/__session_key_<id>__.",
        .current = @as([]const u8, &current),
        .keys = strs,
    }, .{})});
    defer allocator.free(body);
    try writeFileAtomicPrivate(allocator, path, body);
}

/// Record `kid` in the index (as current), keeping every id already there.
/// Skips the write when the index already says exactly that.
/// Returns true when this created the index: the first run of this release
/// on the install, which is when plaintext left by older releases is sealed.
pub fn noteKeyInIndex(allocator: std.mem.Allocator, zcode_home: []const u8, kid: KeyId) !bool {
    var created = false;
    var index = readIndex(allocator, zcode_home) catch |err| switch (err) {
        error.FileNotFound => blk: {
            created = true;
            break :blk Index{};
        },
        else => return err,
    };
    defer index.deinit(allocator);
    if (index.contains(kid) and index.current != null and std.mem.eql(u8, &index.current.?, &kid)) return false;
    var keys: std.ArrayListUnmanaged(KeyId) = .empty;
    defer keys.deinit(allocator);
    for (index.keys) |k| if (!std.mem.eql(u8, &k, &kid)) try keys.append(allocator, k);
    try keys.append(allocator, kid);
    try writeIndex(allocator, zcode_home, kid, keys.items);
    return created;
}

// --- keychain storage -------------------------------------------------------

fn perKeyAccount(buf: []u8, kid: KeyId) []const u8 {
    return std.fmt.bufPrint(buf, per_key_account_prefix ++ "{s}" ++ per_key_account_suffix, .{&kid}) catch unreachable;
}

fn keyHex(key: Key) [key_length * 2]u8 {
    return std.fmt.bytesToHex(key, .lower);
}

pub fn readPerKeyAccount(allocator: std.mem.Allocator, kid: KeyId) !Key {
    var buf: [64]u8 = undefined;
    const raw = try keychain.get(allocator, perKeyAccount(&buf, kid));
    defer {
        std.crypto.secureZero(u8, raw);
        allocator.free(raw);
    }
    const key = try parseKey(std.mem.trim(u8, raw, " \t\r\n"));
    // A key filed under the wrong id is not that key.
    const got = keyId(key);
    if (!std.mem.eql(u8, &got, &kid)) return error.InvalidSessionKey;
    return key;
}

pub fn writePerKeyAccount(allocator: std.mem.Allocator, key: Key) !void {
    var buf: [64]u8 = undefined;
    var hex = keyHex(key);
    defer std.crypto.secureZero(u8, &hex);
    try keychain.set(allocator, perKeyAccount(&buf, keyId(key)), &hex);
}

pub fn writeCurrentAccount(allocator: std.mem.Allocator, key: Key) !void {
    var hex = keyHex(key);
    defer std.crypto.secureZero(u8, &hex);
    try keychain.set(allocator, current_key_account, &hex);
}

pub fn parseKey(raw: []const u8) !Key {
    const key: Key = blk: {
        if (std.mem.startsWith(u8, raw, "hex:")) break :blk try parseHexKey(raw["hex:".len..]);
        if (std.mem.startsWith(u8, raw, "base64:")) break :blk try parseBase64Key(raw["base64:".len..]);
        if (raw.len == key_length * 2) break :blk try parseHexKey(raw);
        break :blk try parseBase64Key(raw);
    };
    // An all-zero key is no key: someone typed 0000... to silence a check,
    // or a secret store truncated the value. Refuse it.
    var all_zero = true;
    for (key) |b| {
        if (b != 0) {
            all_zero = false;
            break;
        }
    }
    if (all_zero) return error.InvalidSessionKey;
    return key;
}

fn parseHexKey(hex: []const u8) !Key {
    var out: Key = undefined;
    if (hex.len != key_length * 2) return error.InvalidSessionKey;
    _ = std.fmt.hexToBytes(&out, hex) catch return error.InvalidSessionKey;
    return out;
}

fn parseBase64Key(encoded: []const u8) !Key {
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return error.InvalidSessionKey;
    if (decoded_len != key_length) return error.InvalidSessionKey;
    var out: Key = undefined;
    std.base64.standard.Decoder.decode(out[0..], encoded) catch return error.InvalidSessionKey;
    return out;
}

// --- cross-process key lock -------------------------------------------------

/// Exclusive advisory lock on `<zcode_home>/session-keys.lock`, held while a
/// key is minted, recovered or rotated. Two zcode processes starting on a
/// fresh install (an IDE and a terminal, parallel CI jobs) used to each mint
/// a key; the last write won and every transcript the others wrote was
/// sealed under a key that no longer existed. Under the lock the loser
/// re-reads, finds the winner's key, and uses it.
pub const KeyLock = struct {
    file: ?std.Io.File = null,

    /// Waits at most `state_file.default_lock_wait_ns`: going on without the
    /// lock could mint a second key, so a stuck holder is an error.
    pub fn acquire(allocator: std.mem.Allocator, zcode_home: []const u8) error{StateFileLocked}!KeyLock {
        @import("../core/paths.zig").ensureDir(zcode_home) catch {};
        const lock_path = std.fs.path.join(allocator, &.{ zcode_home, "session-keys.lock" }) catch return .{};
        defer allocator.free(lock_path);
        const flags: std.posix.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .NOFOLLOW = true };
        const fd = @import("../core/std_io.zig").openFlagsAlloc(rt.gpa, lock_path, flags, 0o600) catch return .{};
        const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
        const state_file = @import("../core/state_file.zig");
        state_file.lockFile(file, lock_path, state_file.default_lock_wait_ns) catch |err| switch (err) {
            error.StateFileLocked => {
                file.close(rt.io);
                return error.StateFileLocked;
            },
            else => {},
        };
        return .{ .file = file };
    }

    pub fn release(self: *KeyLock) void {
        if (self.file) |f| {
            f.unlock(rt.io);
            f.close(rt.io);
        }
        self.file = null;
    }
};

// --- loading --------------------------------------------------------------

pub const LoadError = error{
    /// The keychain is locked (macOS over SSH / launchd). Never replaced.
    SessionKeyLocked,
    /// No key, but this install has used one, or encrypted data exists.
    SessionKeyMissing,
    /// The keychain answered with something other than "not found".
    SessionKeyUnavailable,
    /// A fresh key could not be stored.
    SessionKeyPersistFailed,
    /// Another zcode process held the key lock past the wait.
    StateFileLocked,
    InvalidSessionKey,
    OutOfMemory,
};

/// Why the last `load` failed, for the caller's message. Static strings.
pub var last_load_detail: []const u8 = "";

/// Load the keyring for `zcode_home`. Returns null only when encryption is
/// not required and there is no key at all.
///
/// Precedence: `ZCODE_SESSION_KEY`, then the keychain's current account.
/// A key is minted ONLY when none exists AND nothing on disk says one ever
/// did: no key index, and no encrypted item under `zcode_home`.
pub fn load(allocator: std.mem.Allocator, zcode_home: []const u8, required: bool) LoadError!?*Keyring {
    last_load_detail = "";
    if (env_mod.getenv(session_key_env)) |raw_ptr| {
        const raw = std.mem.trim(u8, raw_ptr, " \t\r\n");
        if (raw.len > 0) {
            const key = parseKey(raw) catch return error.InvalidSessionKey;
            return try newKeyring(allocator, zcode_home, key, .env);
        }
    }

    if (keychain.get(allocator, current_key_account)) |raw_key| {
        defer {
            std.crypto.secureZero(u8, raw_key);
            allocator.free(raw_key);
        }
        const key = parseKey(std.mem.trim(u8, raw_key, " \t\r\n")) catch {
            if (!required) return null;
            last_load_detail = "the keychain entry zcode/__session_key__ does not hold a valid 32-byte key";
            return error.InvalidSessionKey;
        };
        const kr = try newKeyring(allocator, zcode_home, key, .keychain);
        errdefer destroy(kr);
        settleIndex(allocator, kr);
        return kr;
    } else |err| switch (err) {
        error.KeychainLocked => {
            if (!required) return null;
            last_load_detail = keychain.keychain_locked_hint;
            return error.SessionKeyLocked;
        },
        error.NotFound => {},
        else => {
            if (!required) return null;
            last_load_detail = if (keychain.require_os_backend)
                "keychain_require_os_backend = true, and no OS keychain is usable here"
            else
                @errorName(err);
            return error.SessionKeyUnavailable;
        },
    }

    // Nothing under the current account. From here on every path may write
    // a key, so it runs under the key lock -- and first re-reads, because
    // another process may have minted or recovered one while this one
    // waited for the lock.
    var lock = try KeyLock.acquire(allocator, zcode_home);
    defer lock.release();
    if (keychain.get(allocator, current_key_account)) |raw_key| {
        defer {
            std.crypto.secureZero(u8, raw_key);
            allocator.free(raw_key);
        }
        const key = parseKey(std.mem.trim(u8, raw_key, " \t\r\n")) catch {
            if (!required) return null;
            last_load_detail = "the keychain entry zcode/__session_key__ does not hold a valid 32-byte key";
            return error.InvalidSessionKey;
        };
        return try newKeyring(allocator, zcode_home, key, .keychain);
    } else |err| switch (err) {
        error.NotFound => {},
        error.KeychainLocked => {
            if (!required) return null;
            last_load_detail = keychain.keychain_locked_hint;
            return error.SessionKeyLocked;
        },
        else => {
            if (!required) return null;
            last_load_detail = if (keychain.require_os_backend)
                "keychain_require_os_backend = true, and no OS keychain is usable here"
            else
                @errorName(err);
            return error.SessionKeyUnavailable;
        },
    }

    // An interrupted rotation can leave the current account empty while the
    // new key sits under its own id: recover that first.
    if (readIndex(allocator, zcode_home)) |idx| {
        var index = idx;
        defer index.deinit(allocator);
        if (index.current) |cur| {
            if (readPerKeyAccount(allocator, cur)) |key| {
                const kr = try newKeyring(allocator, zcode_home, key, .keychain);
                writeCurrentAccount(allocator, key) catch {};
                return kr;
            } else |_| {}
        }
        if (index.keys.len > 0) {
            if (!required) return null;
            last_load_detail = "this install has used a session key before (see session-keys.json), but the keychain no longer has it";
            return error.SessionKeyMissing;
        }
    } else |_| {}

    if (!required) return null;
    if (encryptedDataExists(allocator, zcode_home)) {
        last_load_detail = "encrypted sessions exist under this zcode home, but the keychain has no session key";
        return error.SessionKeyMissing;
    }

    // First run: mint. Persistence MUST succeed, or every item written this
    // run would be unreadable on the next one.
    var fresh: Key = undefined;
    rng.secureBytes(&fresh);
    writeCurrentAccount(allocator, fresh) catch {
        last_load_detail = "the keychain refused the write";
        return error.SessionKeyPersistFailed;
    };
    writePerKeyAccount(allocator, fresh) catch {};
    const kr = try newKeyring(allocator, zcode_home, fresh, .keychain);
    kr.first_run_of_release = noteKeyInIndex(allocator, zcode_home, kr.current_id) catch false;
    return kr;
}

/// Bring the key index and the loaded key into agreement: finish a rotation
/// that was killed half way, and remember this key's id so a later loss is
/// recognised as a loss. Best-effort: the index is a guard, not the key store.
///
/// The common case (the index already names this key) takes no lock. Anything
/// that would WRITE runs under the key lock and re-reads the current key
/// first: a rotation in another process may have finished since `kr` was
/// loaded, and recording the key it replaced as current would make the next
/// start undo that rotation.
fn settleIndex(allocator: std.mem.Allocator, kr: *Keyring) void {
    if (readIndex(allocator, kr.zcode_home)) |idx| {
        var index = idx;
        defer index.deinit(allocator);
        if (index.current) |cur| {
            if (std.mem.eql(u8, &cur, &kr.current_id) and index.contains(cur)) return;
        }
    } else |_| {}

    var lock = KeyLock.acquire(allocator, kr.zcode_home) catch return;
    defer lock.release();
    if (keychain.get(allocator, current_key_account)) |raw| {
        defer {
            std.crypto.secureZero(u8, raw);
            allocator.free(raw);
        }
        if (parseKey(std.mem.trim(u8, raw, " \t\r\n"))) |now| {
            if (!std.mem.eql(u8, &now, &kr.current)) {
                const older = kr.current;
                kr.current = now;
                kr.current_id = keyId(now);
                kr.addOlder(older) catch {};
            }
        } else |_| {}
    } else |_| {}
    reconcileInterruptedRotation(allocator, kr);
    kr.first_run_of_release = noteKeyInIndex(allocator, kr.zcode_home, kr.current_id) catch false;
}

fn newKeyring(allocator: std.mem.Allocator, zcode_home: []const u8, key: Key, source: Source) error{OutOfMemory}!*Keyring {
    const kr = try allocator.create(Keyring);
    errdefer allocator.destroy(kr);
    kr.* = .{
        .allocator = allocator,
        .current = key,
        .current_id = keyId(key),
        .source = source,
        .zcode_home = try allocator.dupe(u8, zcode_home),
    };
    return kr;
}

pub fn destroy(kr: *Keyring) void {
    const allocator = kr.allocator;
    uninstallIf(kr);
    kr.deinit();
    allocator.destroy(kr);
}

/// `__session_key__` holds key A but the index says B is current: a rotation
/// stopped after writing the index. B is the key new items must use, and A
/// stays openable as an older key.
fn reconcileInterruptedRotation(allocator: std.mem.Allocator, kr: *Keyring) void {
    var index = readIndex(allocator, kr.zcode_home) catch return;
    defer index.deinit(allocator);
    const cur = index.current orelse return;
    if (std.mem.eql(u8, &cur, &kr.current_id)) return;
    if (!index.contains(kr.current_id)) return; // unrelated index; leave it
    const newer = readPerKeyAccount(allocator, cur) catch return;
    const older = kr.current;
    kr.current = newer;
    kr.current_id = cur;
    kr.addOlder(older) catch {};
    writeCurrentAccount(allocator, newer) catch {};
}

/// Does anything under `zcode_home` hold an encrypted item? Only consulted
/// when the key is missing, so it may read a little: the first 4 KiB of each
/// transcript and of the prompt history.
pub fn encryptedDataExists(allocator: std.mem.Allocator, zcode_home: []const u8) bool {
    const history = std.fs.path.join(allocator, &.{ zcode_home, "history.jsonl" }) catch return true;
    defer allocator.free(history);
    if (fileHeadIsSealed(history)) return true;

    const flat = std.fs.path.join(allocator, &.{ zcode_home, "sessions" }) catch return true;
    defer allocator.free(flat);
    if (dirHoldsSealedJsonl(allocator, flat)) return true;

    const projects = std.fs.path.join(allocator, &.{ zcode_home, "projects" }) catch return true;
    defer allocator.free(projects);
    var dir = std.Io.Dir.cwd().openDir(rt.io, projects, .{ .iterate = true }) catch return false;
    defer dir.close(rt.io);
    var it = dir.iterate();
    while (it.next(rt.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const sub = std.fs.path.join(allocator, &.{ projects, entry.name }) catch return true;
        defer allocator.free(sub);
        if (dirHoldsSealedJsonl(allocator, sub)) return true;
    }
    return false;
}

fn dirHoldsSealedJsonl(allocator: std.mem.Allocator, dir_path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(rt.io);
    var it = dir.iterate();
    while (it.next(rt.io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const p = std.fs.path.join(allocator, &.{ dir_path, entry.name }) catch return true;
        defer allocator.free(p);
        if (fileHeadIsSealed(p)) return true;
    }
    return false;
}

fn fileHeadIsSealed(path: []const u8) bool {
    const file = std.Io.Dir.cwd().openFile(rt.io, path, .{}) catch return false;
    defer file.close(rt.io);
    var buf: [4096]u8 = undefined;
    const n = file.readPositionalAll(rt.io, &buf, 0) catch return false;
    return looksSealedLine(buf[0..n]);
}

/// The actionable message for a `load` failure, written to `writer`.
pub fn writeLoadErrorHelp(writer: anytype, err: anyerror) !void {
    switch (err) {
        error.SessionKeyLocked => try writer.print(
            "error: the session encryption key is in a locked keychain, so zcode cannot open your sessions.\n" ++
                "  - {s}\n" ++
                "  - zcode will not create a replacement key: that would leave every existing session unreadable.\n",
            .{keychain.keychain_locked_hint},
        ),
        error.SessionKeyMissing => try writer.print(
            "error: the session encryption key is missing ({s}).\n" ++
                "  zcode will not create a new key in its place: that would leave every existing session unreadable.\n" ++
                "  - Restore the keychain entry zcode/__session_key__ (or, with the file keychain, ~/.zcode/keychain.seed\n" ++
                "    and ~/.zcode/keychain/__session_key__.bin) from a backup, or\n" ++
                "  - export ZCODE_SESSION_KEY=hex:<64 hex chars> with the key those sessions were written under, or\n" ++
                "  - if those sessions are to be abandoned, run `zcode session rotate-key --replace-lost-key --yes`\n" ++
                "    (they stay on disk, unreadable, until `zcode session delete --all --yes` removes them).\n",
            .{if (last_load_detail.len > 0) last_load_detail else "no key in the keychain"},
        ),
        error.SessionKeyUnavailable => try writer.print(
            "error: the keychain could not be read for the session encryption key ({s}).\n" ++
                "  - Fix the keychain backend (Keychain on macOS, libsecret/secret-tool on Linux{s}),\n" ++
                "  - or export ZCODE_SESSION_KEY=hex:<64 hex chars> to supply the key explicitly.\n" ++
                "  zcode will not create a replacement key while the existing one may still be there.\n",
            .{
                if (last_load_detail.len > 0) last_load_detail else "unknown error",
                if (keychain.require_os_backend) "" else ", or ZCODE_KEYCHAIN_BACKEND=file",
            },
        ),
        error.StateFileLocked => try writer.writeAll(
            "error: another zcode process has held the session key lock (~/.zcode/session-keys.lock) for too long.\n" ++
                "  - Try again, or check for a stuck zcode process.\n",
        ),
        error.SessionKeyPersistFailed => try writer.writeAll(
            "error: cannot persist the session encryption key and cannot continue with encryption enabled.\n" ++
                "  - Install/start an OS keychain backend (Keychain on macOS, libsecret on Linux),\n" ++
                "  - or export ZCODE_SESSION_KEY=hex:<64 hex chars> to supply a key explicitly,\n" ++
                "  - or set session_encryption_enabled = false in ~/.zcode/config.toml.\n",
        ),
        error.InvalidSessionKey => try writer.print(
            "error: the session encryption key is not a valid 32-byte key ({s}).\n" ++
                "  - ZCODE_SESSION_KEY takes hex:<64 hex chars>, base64:<44 chars>, or 64 bare hex chars.\n",
            .{if (last_load_detail.len > 0) last_load_detail else "ZCODE_SESSION_KEY"},
        ),
        else => try writer.print("error: could not load the session encryption key: {s}\n", .{@errorName(err)}),
    }
    // What the file store itself found (a damaged or missing seed), which
    // "fix the keychain backend" alone does not say.
    if (keychain.file_store_detail.len > 0) try writer.print("  file store: {s}\n", .{keychain.file_store_detail});
}

// --- tests ------------------------------------------------------------------

const testing = std.testing;

fn testKey(fill: u8) Key {
    var k: Key = undefined;
    @memset(&k, fill);
    k[0] = 0x42;
    return k;
}

test "at_rest: a bound record opens only for its own session and position" {
    const a = testing.allocator;
    var kr = Keyring.initForTest(a, testKey(7));
    defer kr.deinit();

    const sealed = try sealRecord(a, &kr, "{\"type\":\"user\"}", "session-A", 3);
    defer a.free(sealed);

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, a, sealed, .{});
    defer parsed.deinit();
    const opened = try openRecord(a, &kr, parsed.value.object);
    defer a.free(opened.plaintext);
    try testing.expect(opened.bound);
    try testing.expectEqualStrings("session-A", opened.sid);
    try testing.expectEqual(@as(u64, 3), opened.seq);
    try testing.expectEqualStrings("{\"type\":\"user\"}", opened.plaintext);

    // Relabel the clear session id or position: authentication fails.
    for ([_][2][]const u8{
        .{ "\"sid\":\"session-A\"", "\"sid\":\"session-B\"" },
        .{ "\"seq\":3", "\"seq\":4" },
    }) |swap| {
        const forged = try std.mem.replaceOwned(u8, a, sealed, swap[0], swap[1]);
        defer a.free(forged);
        var p2 = try rt.json_safe.parseFromSlice(std.json.Value, a, forged, .{});
        defer p2.deinit();
        try testing.expectError(error.InvalidEncryptedRecord, openRecord(a, &kr, p2.value.object));
    }

    // Strip the version to pass it off as a legacy record: still refused.
    const stripped = try std.mem.replaceOwned(u8, a, sealed, "\"v\":2,", "");
    defer a.free(stripped);
    var p3 = try rt.json_safe.parseFromSlice(std.json.Value, a, stripped, .{});
    defer p3.deinit();
    try testing.expectError(error.InvalidEncryptedRecord, openRecord(a, &kr, p3.value.object));
}

test "at_rest: legacy unbound records open under current or older keys, flagged unbound" {
    const a = testing.allocator;
    const old = testKey(1);
    var kr = Keyring.initForTest(a, testKey(2));
    defer kr.deinit();
    try kr.addOlder(old);

    const legacy = try sealLegacyRecordForTest(a, old, "{\"type\":\"assistant\"}");
    defer a.free(legacy);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, a, legacy, .{});
    defer parsed.deinit();
    const opened = try openRecord(a, &kr, parsed.value.object);
    defer a.free(opened.plaintext);
    try testing.expect(!opened.bound);
    try testing.expectEqualStrings("{\"type\":\"assistant\"}", opened.plaintext);
}

test "at_rest: an item under a key the ring lacks is SessionKeyUnknown, not garbage" {
    const a = testing.allocator;
    var writer_ring = Keyring.initForTest(a, testKey(3));
    defer writer_ring.deinit();
    var reader_ring = Keyring.initForTest(a, testKey(4));
    defer reader_ring.deinit();

    const sealed = try sealText(a, &writer_ring, "secret prompt", .history, &.{});
    defer a.free(sealed);
    try testing.expectError(error.SessionKeyUnknown, openText(a, &reader_ring, sealed, .history, &.{}));
    try testing.expectError(error.SessionKeyRequired, openText(a, null, sealed, .history, &.{}));
    // Wrong purpose or binding: refused.
    try testing.expectError(error.InvalidEncryptedRecord, openText(a, &writer_ring, sealed, .sidecar, &.{}));
    const sc = try sealText(a, &writer_ring, "title", .sidecar, &.{ "s1", ".aititle" });
    defer a.free(sc);
    try testing.expectError(error.InvalidEncryptedRecord, openText(a, &writer_ring, sc, .sidecar, &.{ "s2", ".aititle" }));
    const ok = try openText(a, &writer_ring, sc, .sidecar, &.{ "s1", ".aititle" });
    defer a.free(ok);
    try testing.expectEqualStrings("title", ok);
}

test "at_rest: blobs round-trip, are bound, and are recognisable" {
    const a = testing.allocator;
    var kr = Keyring.initForTest(a, testKey(5));
    defer kr.deinit();
    const sealed = try sealBlob(a, &kr, "{\"bundle\":1}", .checkpoint, &.{"s/b.json"});
    defer a.free(sealed);
    try testing.expect(isSealedBlob(sealed));
    try testing.expect(std.mem.indexOf(u8, sealed, "bundle") == null);
    const back = try openBlob(a, &kr, sealed, .checkpoint, &.{"s/b.json"});
    defer a.free(back);
    try testing.expectEqualStrings("{\"bundle\":1}", back);
    try testing.expectError(error.InvalidEncryptedRecord, openBlob(a, &kr, sealed, .checkpoint, &.{"s/other.json"}));
    var sealed_flag = true;
    const plain = try openBlobOrPlain(a, &kr, "{\"legacy\":true}", .checkpoint, &.{"x"}, &sealed_flag);
    defer a.free(plain);
    try testing.expect(!sealed_flag);
}

test "at_rest: key ids are stable fingerprints that do not reveal the key" {
    const k = testKey(9);
    const id1 = keyId(k);
    const id2 = keyId(k);
    try testing.expectEqualSlices(u8, &id1, &id2);
    const hex = keyHex(k);
    try testing.expect(std.mem.indexOf(u8, &hex, &id1) == null);
    try testing.expect(validKid(&id1));
}

test "at_rest: the key index round-trips and keeps every id" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(a, &tmp);
    defer a.free(home);

    try testing.expectError(error.FileNotFound, readIndex(a, home));
    const k1 = keyId(testKey(1));
    const k2 = keyId(testKey(2));
    try testing.expect(try noteKeyInIndex(a, home, k1));
    try testing.expect(!try noteKeyInIndex(a, home, k2));
    try testing.expect(!try noteKeyInIndex(a, home, k2));
    var idx = try readIndex(a, home);
    defer idx.deinit(a);
    try testing.expectEqual(@as(usize, 2), idx.keys.len);
    try testing.expect(idx.contains(k1) and idx.contains(k2));
    try testing.expectEqualSlices(u8, &k2, &idx.current.?);
}

test "at_rest: encryptedDataExists sees a sealed transcript in a project bucket" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(a, &tmp);
    defer a.free(home);
    try testing.expect(!encryptedDataExists(a, home));
    try tmp.dir.createDirPath(rt.io, "projects/-p");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "projects/-p/plain.jsonl", .data = "{\"type\":\"user\"}\n" });
    try testing.expect(!encryptedDataExists(a, home));
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "projects/-p/enc.jsonl", .data = "{\"type\":\"encrypted_v1\",\"nonce\":\"00\"}\n" });
    try testing.expect(encryptedDataExists(a, home));
}

// --- streamed whole files ---------------------------------------------------
//
// Workspace copies inside a checkpoint can be large, so they are sealed in
// 1 MiB chunks rather than read whole. Each chunk is its own AES-256-GCM
// message whose associated data carries the item's binding, the chunk index
// and whether it is the last chunk: chunks cannot be reordered, dropped, or
// the file cut short without the open failing.

pub const stream_magic = "\x00zcencs\n";
const stream_chunk: usize = 1 << 20;
const last_chunk_flag: u32 = 0x8000_0000;

pub fn isSealedStreamHead(head: []const u8) bool {
    return head.len >= stream_magic.len and std.mem.startsWith(u8, head, stream_magic);
}

fn chunkAad(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, purpose: Purpose, kid: []const u8, binding: []const u8, index: u64, last: bool) !void {
    var idx_buf: [24]u8 = undefined;
    const idx = std.fmt.bufPrint(&idx_buf, "{d}", .{index}) catch unreachable;
    try buildAad(buf, allocator, purpose, kid, &.{ binding, idx, if (last) "last" else "more" });
}

/// Seal everything readable from `src` into `dst` (already open for writing).
pub fn sealFileTo(allocator: std.mem.Allocator, kr: *Keyring, src: std.Io.File, dst: std.Io.File, purpose: Purpose, binding: []const u8) !void {
    try dst.writeStreamingAll(rt.io, stream_magic);
    try dst.writeStreamingAll(rt.io, &kr.current_id);
    const buf = try allocator.alloc(u8, stream_chunk);
    defer allocator.free(buf);
    const ct = try allocator.alloc(u8, stream_chunk);
    defer allocator.free(ct);
    var aad: std.ArrayListUnmanaged(u8) = .empty;
    defer aad.deinit(allocator);

    var offset: u64 = 0;
    var index: u64 = 0;
    // Read one chunk ahead so the last chunk is known when it is sealed.
    var n = try src.readPositionalAll(rt.io, buf, offset);
    while (true) {
        offset += n;
        const chunk = buf[0..n];
        // A full chunk may still be the last one; peek one byte to know.
        var peek: [1]u8 = undefined;
        const more = n == stream_chunk and (try src.readPositionalAll(rt.io, &peek, offset)) == 1;
        const last = !more;
        aad.clearRetainingCapacity();
        try chunkAad(&aad, allocator, purpose, &kr.current_id, binding, index, last);
        var nonce: [Aes256Gcm.nonce_length]u8 = undefined;
        rng.secureBytes(&nonce);
        var tag: [Aes256Gcm.tag_length]u8 = undefined;
        Aes256Gcm.encrypt(ct[0..n], &tag, chunk, aad.items, nonce, kr.current);
        var len_le: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_le, @as(u32, @intCast(n)) | (if (last) last_chunk_flag else 0), .little);
        try dst.writeStreamingAll(rt.io, &len_le);
        try dst.writeStreamingAll(rt.io, &nonce);
        try dst.writeStreamingAll(rt.io, &tag);
        try dst.writeStreamingAll(rt.io, ct[0..n]);
        if (last) return;
        index += 1;
        n = try src.readPositionalAll(rt.io, buf, offset);
    }
}

/// Open a file sealed by `sealFileTo` from `src` into `dst`. Fails, having
/// written some plaintext, if any chunk does not verify: callers write to a
/// temp file and rename only on success.
pub fn openFileTo(allocator: std.mem.Allocator, kr_opt: ?*Keyring, src: std.Io.File, dst: std.Io.File, purpose: Purpose, binding: []const u8) !void {
    const kr = kr_opt orelse return error.SessionKeyRequired;
    var head: [stream_magic.len + 16]u8 = undefined;
    if ((try src.readPositionalAll(rt.io, &head, 0)) != head.len or !isSealedStreamHead(&head)) return error.InvalidEncryptedRecord;
    const kid = head[stream_magic.len..][0..16];
    const key = kr.find(kid) orelse return error.SessionKeyUnknown;
    const ct = try allocator.alloc(u8, stream_chunk);
    defer allocator.free(ct);
    const pt = try allocator.alloc(u8, stream_chunk);
    defer allocator.free(pt);
    var aad: std.ArrayListUnmanaged(u8) = .empty;
    defer aad.deinit(allocator);

    var offset: u64 = head.len;
    var index: u64 = 0;
    while (true) {
        var hdr: [4 + Aes256Gcm.nonce_length + Aes256Gcm.tag_length]u8 = undefined;
        if ((try src.readPositionalAll(rt.io, &hdr, offset)) != hdr.len) return error.InvalidEncryptedRecord;
        offset += hdr.len;
        const raw_len = std.mem.readInt(u32, hdr[0..4], .little);
        const last = (raw_len & last_chunk_flag) != 0;
        const n: usize = raw_len & ~last_chunk_flag;
        if (n > stream_chunk) return error.InvalidEncryptedRecord;
        const nonce = hdr[4..][0..Aes256Gcm.nonce_length].*;
        const tag = hdr[4 + Aes256Gcm.nonce_length ..][0..Aes256Gcm.tag_length].*;
        if ((try src.readPositionalAll(rt.io, ct[0..n], offset)) != n) return error.InvalidEncryptedRecord;
        offset += n;
        aad.clearRetainingCapacity();
        try chunkAad(&aad, allocator, purpose, kid, binding, index, last);
        Aes256Gcm.decrypt(pt[0..n], ct[0..n], tag, aad.items, nonce, key) catch return error.InvalidEncryptedRecord;
        try dst.writeStreamingAll(rt.io, pt[0..n]);
        if (last) {
            // Anything after the last chunk is not ours.
            var extra: [1]u8 = undefined;
            if ((try src.readPositionalAll(rt.io, &extra, offset)) != 0) return error.InvalidEncryptedRecord;
            return;
        }
        index += 1;
    }
}

test "at_rest: streamed files round-trip, and truncation or a moved file is refused" {
    const a = testing.allocator;
    var kr = Keyring.initForTest(a, testKey(6));
    defer kr.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const big = try a.alloc(u8, stream_chunk + 1234);
    defer a.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "src.bin", .data = big });
    {
        const src = try tmp.dir.openFile(rt.io, "src.bin", .{});
        defer src.close(rt.io);
        const dst = try tmp.dir.createFile(rt.io, "sealed.bin", .{});
        defer dst.close(rt.io);
        try sealFileTo(a, &kr, src, dst, .checkpoint, "s/b.workspace/files/x");
    }
    {
        const src = try tmp.dir.openFile(rt.io, "sealed.bin", .{});
        defer src.close(rt.io);
        const dst = try tmp.dir.createFile(rt.io, "back.bin", .{});
        defer dst.close(rt.io);
        try openFileTo(a, &kr, src, dst, .checkpoint, "s/b.workspace/files/x");
    }
    const back = try tmp.dir.readFileAlloc(rt.io, "back.bin", a, .limited(big.len + 1));
    defer a.free(back);
    try testing.expectEqualSlices(u8, big, back);

    {
        const src = try tmp.dir.openFile(rt.io, "sealed.bin", .{});
        defer src.close(rt.io);
        const dst = try tmp.dir.createFile(rt.io, "moved.bin", .{});
        defer dst.close(rt.io);
        try testing.expectError(error.InvalidEncryptedRecord, openFileTo(a, &kr, src, dst, .checkpoint, "s/b.workspace/files/y"));
    }
    // Cut after the first chunk: the "more" chunk is not the last one.
    const sealed = try tmp.dir.readFileAlloc(rt.io, "sealed.bin", a, .limited(big.len * 2));
    defer a.free(sealed);
    const first_len = stream_magic.len + 16 + 4 + 12 + 16 + stream_chunk;
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "cut.bin", .data = sealed[0..first_len] });
    {
        const src = try tmp.dir.openFile(rt.io, "cut.bin", .{});
        defer src.close(rt.io);
        const dst = try tmp.dir.createFile(rt.io, "cut-out.bin", .{});
        defer dst.close(rt.io);
        try testing.expectError(error.InvalidEncryptedRecord, openFileTo(a, &kr, src, dst, .checkpoint, "s/b.workspace/files/x"));
    }
}

test {
    _ = @import("atrest_test.zig");
}

test "a process that loaded the key before a rotation finished does not undo it" {
    const env = @import("../core/env.zig");
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(a, &tmp);
    defer a.free(home);
    defer env.clearOverrides();
    try env.setOverride("HOME", home);
    try env.setOverride("XDG_CONFIG_HOME", "");
    try env.setOverride("ZCODE_KEYCHAIN_BACKEND", "file");

    const old = testKey(0x11);
    const new = testKey(0x22);
    // This process read the old key. Another one then rotated, but the index
    // it left does not name the new key yet (its write is what we race).
    const kr = try newKeyring(a, home, old, .keychain);
    defer destroy(kr);
    try writePerKeyAccount(a, old);
    try writePerKeyAccount(a, new);
    try writeCurrentAccount(a, new);

    settleIndex(a, kr);

    try testing.expectEqualSlices(u8, &new, &kr.current);
    var index = try readIndex(a, home);
    defer index.deinit(a);
    try testing.expectEqualSlices(u8, &keyId(new), &index.current.?);
    // What was sealed under the old key still opens.
    try testing.expect(kr.find(&keyId(old)) != null);
}
