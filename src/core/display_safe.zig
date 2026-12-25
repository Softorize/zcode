//! Utilities for safely rendering attacker-controllable strings to
//! the operator's terminal. The common pattern: a piece of state
//! (env var value, MCP server name from disk, plugin display text)
//! lives in a file or env var that an attacker may have written
//! AND eventually flows through `try writer.print("{s}", .{...})`
//! into the user's stdout/stderr. If we don't escape C0 control
//! bytes and DEL, the value can:
//!
//!   - corrupt TSV / column-aligned output (a stored newline
//!     inserts a phantom row),
//!   - smuggle a secondary line into JSONL log sinks when the
//!     value lands in an std.log.warn format string,
//!   - or worse, emit ANSI escapes that move the cursor, hide
//!     text, or fake a prompt -- a classic terminal-injection
//!     attack vector.
//!
//! The rule is the same across passes 50/51/52: anything below
//! 0x20 and 0x7f gets rewritten to \xHH. UTF-8 high-bit bytes
//! pass through unchanged so locale-correct paths and prose
//! survive intact.

const std = @import("std");
const rt = @import("zcode_runtime");

/// Allocate a copy of `value` with C0 control bytes and DEL
/// rewritten as `\xHH`. Caller owns the returned slice.
///
/// The UTF-8 encodings of the C1 controls (U+0080..U+009F, `C2 80`..`C2 9F`)
/// are rewritten too, byte by byte: U+009B is CSI and U+009D is OSC on
/// terminals that honour 8-bit controls, so they are as live as ESC.
pub fn sanitize(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var buf = std.Io.Writer.Allocating.init(allocator);
    errdefer buf.deinit();
    try writeEscaped(&buf.writer, value);
    var list = buf.toArrayList();
    return list.toOwnedSlice(allocator);
}

/// Write `value` to `w` with the same escaping as `sanitize`.
pub fn writeEscaped(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        const b = value[i];
        if (b < 0x20 or b == 0x7f) {
            try w.print("\\x{x:0>2}", .{b});
        } else if (b == 0xc2 and i + 1 < value.len and value[i + 1] >= 0x80 and value[i + 1] <= 0x9f) {
            try w.print("\\xc2\\x{x:0>2}", .{value[i + 1]});
            i += 1;
        } else {
            try w.writeByte(b);
        }
    }
}

/// True when `bytes` holds anything `stripTerminalControls` would remove.
pub fn hasTerminalControl(bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b == '\t' or b == '\n') continue;
        if (b < 0x20 or b == 0x7f) return true;
        if (b == 0xc2 and i + 1 < bytes.len and bytes[i + 1] >= 0x80 and bytes[i + 1] <= 0x9f) return true;
        if (b >= 0x80 and b <= 0x9f) return true;
    }
    return false;
}

/// A copy of `bytes` that is safe to write to a terminal while keeping its
/// layout: every escape SEQUENCE is removed whole -- CSI (`ESC [` ... final
/// byte), OSC (`ESC ]` ... BEL or ST, which is how a title is set or the
/// clipboard written via OSC 52), DCS/SOS/PM/APC, and the two-byte forms --
/// as are their single-byte C1 spellings (U+009B CSI, U+009D OSC, ...), every
/// other C0 control except tab and newline, carriage return (which would let
/// a line overwrite what came before it) and DEL. Printable text, including
/// all other UTF-8, is untouched.
///
/// This is the filter text a SERVER wrote passes through before zcode shows
/// it: an MCP server's resources, prompts, completions, `serverInfo` and
/// instructions (`mcp/parsers.zig`), and a provider's error message
/// (`providers/common.zig`). Caller owns the result.
pub fn stripTerminalControls(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b == 0x1b) {
            i = skipEscape(bytes, i + 1);
            continue;
        }
        // C1 as UTF-8 (C2 80..9F) or as a raw byte outside any sequence.
        if (b == 0xc2 and i + 1 < bytes.len and bytes[i + 1] >= 0x80 and bytes[i + 1] <= 0x9f) {
            i = skipC1(bytes, bytes[i + 1], i + 2);
            continue;
        }
        if (b >= 0x80 and b <= 0x9f and !isContinuationOfValidUtf8(bytes, i)) {
            i = skipC1(bytes, b, i + 1);
            continue;
        }
        if (b == '\t' or b == '\n' or (b >= 0x20 and b != 0x7f)) {
            try w.writeByte(b);
        }
        i += 1;
    }
    var list = out.toArrayList();
    return list.toOwnedSlice(allocator);
}

/// Skip an escape sequence whose ESC has been consumed; returns the index
/// after it.
fn skipEscape(bytes: []const u8, start: usize) usize {
    if (start >= bytes.len) return start;
    const kind = bytes[start];
    if (kind == '[') return skipCsi(bytes, start + 1);
    if (kind == ']' or kind == 'P' or kind == 'X' or kind == '^' or kind == '_') return skipString(bytes, start + 1);
    // ESC + intermediates + one final byte (ESC ( B), or ESC + one final
    // byte (ESC c, ESC 7).
    if (kind >= 0x20 and kind <= 0x2f) {
        var j = start;
        while (j < bytes.len and bytes[j] >= 0x20 and bytes[j] <= 0x2f) j += 1;
        return if (j < bytes.len) j + 1 else j;
    }
    if (kind >= 0x30 and kind <= 0x7e) return start + 1;
    return start;
}

fn skipC1(bytes: []const u8, c1: u8, after: usize) usize {
    return switch (c1) {
        0x9b => skipCsi(bytes, after),
        0x9d, 0x90, 0x98, 0x9e, 0x9f => skipString(bytes, after),
        else => after,
    };
}

/// CSI parameters and intermediates (0x20..0x3f), then one final byte.
fn skipCsi(bytes: []const u8, start: usize) usize {
    var j = start;
    while (j < bytes.len and bytes[j] >= 0x20 and bytes[j] <= 0x3f) j += 1;
    if (j < bytes.len and bytes[j] >= 0x40 and bytes[j] <= 0x7e) j += 1;
    return j;
}

/// An OSC/DCS/SOS/PM/APC body, up to BEL, ESC \ or ST (U+009C, raw or UTF-8).
fn skipString(bytes: []const u8, start: usize) usize {
    var j = start;
    while (j < bytes.len) : (j += 1) {
        const c = bytes[j];
        if (c == 0x07) return j + 1;
        if (c == 0x1b) return if (j + 1 < bytes.len and bytes[j + 1] == '\\') j + 2 else j + 1;
        if (c == 0x9c) return j + 1;
        if (c == 0xc2 and j + 1 < bytes.len and bytes[j + 1] == 0x9c) return j + 2;
    }
    return j;
}

/// A byte in 0x80..0x9F is a UTF-8 continuation byte when a lead byte before
/// it announced it.
fn isContinuationOfValidUtf8(bytes: []const u8, i: usize) bool {
    var back: usize = 1;
    while (back <= 3 and back <= i) : (back += 1) {
        const lead = bytes[i - back];
        if (lead >= 0x80 and lead <= 0xbf) continue; // another continuation
        const need: usize = if (lead >= 0xc2 and lead <= 0xdf) 1 else if (lead >= 0xe0 and lead <= 0xef) 2 else if (lead >= 0xf0 and lead <= 0xf4) 3 else 0;
        return need >= back;
    }
    return false;
}

/// Run `stripTerminalControls` over every string VALUE in a parsed JSON tree,
/// in place, allocating replacements from `arena` (the `std.json.Parsed`
/// arena). Object keys are left alone: they are looked up, not displayed.
/// Strings without a control are not copied.
pub fn scrubJsonStrings(arena: std.mem.Allocator, value: *std.json.Value) !void {
    _ = try scrubJsonStringsCounting(arena, value);
}

/// `scrubJsonStrings`, returning whether any string changed.
fn scrubJsonStringsCounting(arena: std.mem.Allocator, value: *std.json.Value) !bool {
    switch (value.*) {
        .string => |bytes| {
            if (!hasTerminalControl(bytes)) return false;
            value.* = .{ .string = try stripTerminalControls(arena, bytes) };
            return true;
        },
        .array => |*array| {
            var changed = false;
            for (array.items) |*item| changed = (try scrubJsonStringsCounting(arena, item)) or changed;
            return changed;
        },
        .object => |*object| {
            var changed = false;
            var it = object.iterator();
            while (it.next()) |entry| changed = (try scrubJsonStringsCounting(arena, entry.value_ptr)) or changed;
            return changed;
        },
        else => return false,
    }
}

/// `stripTerminalControls` for a body that may be JSON: a JSON document keeps
/// its structure (each string value scrubbed, then re-serialised, so a
/// `\u001b` escape is removed too, where a byte filter would never see it);
/// anything else is filtered as text. Caller owns the result.
pub fn scrubMaybeJson(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '[')) {
        if (rt.json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{})) |parsed_const| {
            var parsed = parsed_const;
            defer parsed.deinit();
            // Untouched bytes when there was nothing to remove, so a clean
            // error body is exactly what the server sent.
            if (!try scrubJsonStringsCounting(parsed.arena.allocator(), &parsed.value)) return allocator.dupe(u8, body);
            var out = std.Io.Writer.Allocating.init(allocator);
            errdefer out.deinit();
            try std.json.Stringify.value(parsed.value, .{}, &out.writer);
            var list = out.toArrayList();
            return list.toOwnedSlice(allocator);
        } else |_| {}
    }
    return stripTerminalControls(allocator, body);
}

/// `{f}` formatter for untrusted text in a `print`: `display_safe.text(key)`
/// prints `key` escaped exactly like `sanitize`, without allocating. Use it
/// for anything a repo, a file name or a remote party controls (config keys,
/// paths, project and server names) on its way to the terminal.
pub fn text(value: []const u8) Text {
    return .{ .value = value };
}

pub const Text = struct {
    value: []const u8,

    pub fn format(self: Text, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try writeEscaped(w, self.value);
    }
};

/// Returns true if `value` contains any byte that `sanitize` would
/// rewrite. Cheap pre-check for callers that want to short-circuit
/// the allocation when the input is already clean.
pub fn hasControlByte(value: []const u8) bool {
    for (value, 0..) |b, i| {
        if (b < 0x20 or b == 0x7f) return true;
        if (b == 0xc2 and i + 1 < value.len and value[i + 1] >= 0x80 and value[i + 1] <= 0x9f) return true;
    }
    return false;
}

const testing = std.testing;

test "sanitize escapes newline, ESC, NUL, DEL" {
    const alloc = testing.allocator;

    const out1 = try sanitize(alloc, "evil\nhack");
    defer alloc.free(out1);
    try testing.expectEqualStrings("evil\\x0ahack", out1);

    const out2 = try sanitize(alloc, "red\x1b[31m");
    defer alloc.free(out2);
    try testing.expectEqualStrings("red\\x1b[31m", out2);

    const out3 = try sanitize(alloc, "a\x00b");
    defer alloc.free(out3);
    try testing.expectEqualStrings("a\\x00b", out3);

    const out4 = try sanitize(alloc, "a\x7fb");
    defer alloc.free(out4);
    try testing.expectEqualStrings("a\\x7fb", out4);
}

test "sanitize preserves UTF-8 high-bit bytes" {
    const alloc = testing.allocator;
    const out = try sanitize(alloc, "caf\xc3\xa9");
    defer alloc.free(out);
    try testing.expectEqualStrings("caf\xc3\xa9", out);
}

test "hasControlByte short-circuit" {
    try testing.expect(hasControlByte("a\nb"));
    try testing.expect(hasControlByte("a\x1bb"));
    try testing.expect(hasControlByte("a\x7fb"));
    try testing.expect(!hasControlByte("plain ascii"));
    try testing.expect(!hasControlByte("caf\xc3\xa9"));
    try testing.expect(!hasControlByte(""));
}

test "NET-18: stripTerminalControls removes escape sequences whole and keeps layout" {
    const alloc = testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "bad \x1b]0;PWNED-TITLE\x07 \x1b[2J\x1b[31mRED\x1b[0m \x1b]52;c;ZXZpbA==\x07 end", .want = "bad  RED  end" },
        .{ .in = "line one\nline\ttwo", .want = "line one\nline\ttwo" },
        .{ .in = "safe\rFAKE", .want = "safeFAKE" },
        .{ .in = "a\x1bPq#0;1;2\x1b\\b", .want = "ab" },
        .{ .in = "x\xc2\x9b31my", .want = "xy" }, // C1 CSI as UTF-8
        .{ .in = "x\x9b31my", .want = "xy" }, // raw C1 CSI
        .{ .in = "x\xc2\x9d0;T\x07y", .want = "xy" }, // C1 OSC
        .{ .in = "caf\xc3\xa9 \xe2\x80\x94 \xf0\x9f\x98\x80", .want = "caf\xc3\xa9 \xe2\x80\x94 \xf0\x9f\x98\x80" },
        .{ .in = "nul\x00del\x7fbell\x07", .want = "nuldelbell" },
        .{ .in = "\x1b7saved\x1b8", .want = "saved" },
        .{ .in = "trailing\x1b", .want = "trailing" },
    };
    for (cases) |c| {
        const got = try stripTerminalControls(alloc, c.in);
        defer alloc.free(got);
        try testing.expectEqualStrings(c.want, got);
        try testing.expect(std.mem.indexOfScalar(u8, got, 0x1b) == null);
    }
}

test "NET-18: scrubMaybeJson removes JSON-escaped controls a byte filter cannot see" {
    const alloc = testing.allocator;
    const body = "{\"error\":{\"message\":\"bad \\u001b]0;PWNED\\u0007 \\u001b[2Jok\"}}";
    const got = try scrubMaybeJson(alloc, body);
    defer alloc.free(got);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, got, .{});
    defer parsed.deinit();
    const msg = parsed.value.object.get("error").?.object.get("message").?.string;
    try testing.expectEqualStrings("bad  ok", msg);
    // Not JSON: filtered as text.
    const stripped = try scrubMaybeJson(alloc, "plain \x1b[31mred");
    defer alloc.free(stripped);
    try testing.expectEqualStrings("plain red", stripped);
}

test "sanitize escapes the C1 controls too" {
    const out = try sanitize(testing.allocator, "a\xc2\x9bb");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\\xc2\\x9bb", out);
}

test "sanitize and text escape the UTF-8 C1 controls (CSI, OSC) but keep other UTF-8" {
    const alloc = testing.allocator;
    const out = try sanitize(alloc, "a\xc2\x9b31mb\xc2\x9d0;t\x07 caf\xc3\xa9 \xc2\xa0");
    defer alloc.free(out);
    try testing.expectEqualStrings("a\\xc2\\x9b31mb\\xc2\\x9d0;t\\x07 caf\xc3\xa9 \xc2\xa0", out);

    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.print("key '{f}'", .{text("\x1b]52;c;cHduZWQx\x07")});
    try testing.expectEqualStrings("key '\\x1b]52;c;cHduZWQx\\x07'", w.buffered());
    try testing.expect(std.mem.indexOfScalar(u8, w.buffered(), 0x1b) == null);
}
