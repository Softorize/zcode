//! What an AskUserQuestion question carries besides its text and its option
//! labels: the header (a short subject, e.g. "Library") and each option's
//! description. The ask bridge (`ask_user_fn`: a question and a list of
//! labels, answering with the chosen label) has no room for them, so the
//! tool stamps them here right before it asks, and the question dialog
//! reads them back for the question it is showing. A stamp for any other
//! question is ignored, so a dialog never shows another question's details.

const std = @import("std");
const rt = @import("zcode_runtime");

pub const MAX_OPTIONS: usize = 8;

/// What the question dialog answers when the person dismisses an
/// AskUserQuestion question (esc) instead of picking: no option's label can
/// be this, so the tool tells it apart from an answer.
pub const DECLINED: []const u8 = "\x00declined";

/// What the model is told for a dismissed question (an `error=` line after
/// its `question=` line). The transcript finds it to say "not answered"
/// rather than show the tool's raw lines.
pub const DECLINED_NOTE: []const u8 = "the user declined to answer; do not assume an answer";

/// How the question being asked sits in its call: whether more than one
/// option may be picked, and which of how many questions it is.
pub const Shape = struct {
    multi_select: bool = false,
    /// 1-based.
    index: usize = 1,
    total: usize = 1,
};

/// A copy of one stamp, owned by the reader.
pub const Details = struct {
    header_buf: [64]u8 = undefined,
    header_len: usize = 0,
    desc_buf: [MAX_OPTIONS][160]u8 = undefined,
    desc_len: [MAX_OPTIONS]usize = @splat(0),
    label_buf: [MAX_OPTIONS][96]u8 = undefined,
    label_len: [MAX_OPTIONS]usize = @splat(0),
    count: usize = 0,
    shape: Shape = .{},

    pub fn header(self: *const Details) []const u8 {
        return self.header_buf[0..self.header_len];
    }

    /// The description stamped for the option labelled `label`, or "".
    pub fn description(self: *const Details, label: []const u8) []const u8 {
        for (0..self.count) |i| {
            if (std.mem.eql(u8, self.label_buf[i][0..self.label_len[i]], label)) return self.desc_buf[i][0..self.desc_len[i]];
        }
        return "";
    }
};

var mutex: std.Io.Mutex = .init;
var question_buf: [512]u8 = undefined;
var question_len: usize = 0;
var stamped: Details = .{};
var active: bool = false;

fn copyInto(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

/// Record the header and option descriptions of the question about to be
/// asked. `descriptions[i]` belongs to `labels[i]`.
pub fn stamp(question: []const u8, header: []const u8, labels: []const []const u8, descriptions: []const []const u8, shape: Shape) void {
    mutex.lock(rt.io) catch return;
    defer mutex.unlock(rt.io);
    question_len = copyInto(&question_buf, question);
    stamped = .{ .shape = shape };
    stamped.header_len = copyInto(&stamped.header_buf, header);
    const n = @min(@min(labels.len, descriptions.len), MAX_OPTIONS);
    for (0..n) |i| {
        stamped.label_len[i] = copyInto(&stamped.label_buf[i], labels[i]);
        stamped.desc_len[i] = copyInto(&stamped.desc_buf[i], descriptions[i]);
    }
    stamped.count = n;
    active = true;
}

/// Forget the stamp once the question is answered.
pub fn clear() void {
    mutex.lock(rt.io) catch return;
    defer mutex.unlock(rt.io);
    active = false;
    question_len = 0;
}

/// Copy the stamp for `question` into `out`; false when there is none.
pub fn lookup(question: []const u8, out: *Details) bool {
    mutex.lock(rt.io) catch return false;
    defer mutex.unlock(rt.io);
    if (!active) return false;
    if (question.len > question_buf.len) {
        if (!std.mem.startsWith(u8, question, question_buf[0..question_len])) return false;
    } else if (!std.mem.eql(u8, question, question_buf[0..question_len])) return false;
    out.* = stamped;
    return true;
}

const testing = std.testing;

test "a stamp is read back for its own question only" {
    stamp("Which library?", "Library", &.{ "Alpha", "Beta" }, &.{ "The first choice", "The second choice" }, .{ .multi_select = true, .index = 2, .total = 3 });
    defer clear();
    var d: Details = .{};
    try testing.expect(lookup("Which library?", &d));
    try testing.expectEqualStrings("Library", d.header());
    try testing.expect(d.shape.multi_select);
    try testing.expectEqual(@as(usize, 2), d.shape.index);
    try testing.expectEqual(@as(usize, 3), d.shape.total);
    try testing.expectEqualStrings("The second choice", d.description("Beta"));
    try testing.expectEqualStrings("", d.description("Gamma"));
    try testing.expect(!lookup("Another question?", &d));
    clear();
    try testing.expect(!lookup("Which library?", &d));
}
