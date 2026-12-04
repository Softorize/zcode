//! What Ctrl+O has to have in hand to do its documented job: "Ctrl+O |
//! Toggle transcript viewer | Shows detailed tool usage and execution"
//! (code.claude.com/docs/en/interactive-mode).
//!
//! A tool-output card is clipped to a handful of lines and then printed, and
//! the lines it dropped used to be gone for good -- the card even offered
//! "... +42 lines (ctrl+o to expand)" with nothing behind the offer, because
//! the transcript stores rendered lines and the full output was never kept
//! anywhere. This is the store that makes the offer real: every tool result
//! the session renders is recorded here in full, and the Ctrl+O handler reads
//! it back to append the detail under the compact transcript.
//!
//! Bounded on both axes, because the alternative is a session that grows a
//! copy of every byte any tool ever printed: at most `max_entries` tool
//! results are kept (oldest dropped first) and at most `max_total_bytes`
//! across all of them, with each single entry clipped to `max_entry_bytes`.
//! A clipped entry says so in its own text rather than silently ending, so
//! the expanded view never looks like the tool stopped early.

const std = @import("std");
const rt = @import("zcode_runtime");

pub const max_entries: usize = 24;
pub const max_entry_bytes: usize = 64 * 1024;
pub const max_total_bytes: usize = 256 * 1024;

const clip_note = "\n... (output clipped; the tool printed more than the detail view keeps)";

pub const Entry = struct {
    label: []u8,
    text: []u8,

    fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        allocator.free(self.text);
    }
};

var entries: std.array_list.Managed(Entry) = undefined;
var initialized: bool = false;
var total_bytes: usize = 0;

fn ensureInit() void {
    if (initialized) return;
    entries = std.array_list.Managed(Entry).init(rt.gpa);
    initialized = true;
}

/// Record one tool result in full. `label` is the card's heading (the tool
/// name plus whatever detail it showed), `text` the untruncated output.
/// Best-effort: an allocation failure drops the entry rather than failing the
/// tool call that produced it.
pub fn record(label: []const u8, text: []const u8) void {
    ensureInit();
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return;

    const clipped = trimmed.len > max_entry_bytes;
    const keep = if (clipped) trimmed[0..max_entry_bytes] else trimmed;

    const owned_text = if (clipped)
        std.mem.concat(rt.gpa, u8, &.{ keep, clip_note }) catch return
    else
        rt.gpa.dupe(u8, keep) catch return;
    const owned_label = rt.gpa.dupe(u8, label) catch {
        rt.gpa.free(owned_text);
        return;
    };
    entries.append(.{ .label = owned_label, .text = owned_text }) catch {
        rt.gpa.free(owned_text);
        rt.gpa.free(owned_label);
        return;
    };
    total_bytes += owned_text.len + owned_label.len;

    while (entries.items.len > max_entries or
        (total_bytes > max_total_bytes and entries.items.len > 1))
    {
        var dropped = entries.orderedRemove(0);
        total_bytes -= @min(total_bytes, dropped.text.len + dropped.label.len);
        dropped.deinit(rt.gpa);
    }
}

pub fn items() []const Entry {
    ensureInit();
    return entries.items;
}

/// Drop everything. Called when the conversation it describes goes away, so
/// `/clear` does not leave the previous session's tool output one keypress
/// from the screen.
pub fn clear() void {
    ensureInit();
    for (entries.items) |*entry| entry.deinit(rt.gpa);
    entries.clearRetainingCapacity();
    total_bytes = 0;
}

const testing = std.testing;

test "record keeps a tool result and clear drops it" {
    clear();
    defer clear();
    record("Bash(cat fixture.txt)", "L01\nL02\nBENCHTUI-DEEP-MARKER-83\n");
    try testing.expectEqual(@as(usize, 1), items().len);
    try testing.expectEqualStrings("Bash(cat fixture.txt)", items()[0].label);
    try testing.expect(std.mem.indexOf(u8, items()[0].text, "BENCHTUI-DEEP-MARKER-83") != null);
    clear();
    try testing.expectEqual(@as(usize, 0), items().len);
}

test "record ignores an empty or whitespace-only result" {
    clear();
    defer clear();
    record("Bash", "");
    record("Bash", "   \n\t\n");
    try testing.expectEqual(@as(usize, 0), items().len);
}

test "record drops the oldest entries past the cap" {
    clear();
    defer clear();
    var i: usize = 0;
    while (i < max_entries + 5) : (i += 1) {
        var buf: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "output {d}", .{i});
        record("Bash", text);
    }
    try testing.expectEqual(max_entries, items().len);
    // The newest survived and the very first did not.
    try testing.expect(std.mem.indexOf(u8, items()[items().len - 1].text, "output 28") != null);
    try testing.expect(std.mem.indexOf(u8, items()[0].text, "output 0\n") == null);
}

test "record says so when it clips a single huge result" {
    clear();
    defer clear();
    const big = rt.gpa.alloc(u8, max_entry_bytes + 1024) catch unreachable;
    defer rt.gpa.free(big);
    @memset(big, 'x');
    record("Bash", big);
    try testing.expectEqual(@as(usize, 1), items().len);
    try testing.expect(std.mem.indexOf(u8, items()[0].text, "output clipped") != null);
}
