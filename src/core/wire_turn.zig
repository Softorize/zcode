//! The Messages-API conversation zcode builds up over the rounds of one turn.
//!
//! The Anthropic Messages API is a *message array*: an assistant message whose
//! content carries `tool_use` blocks, followed by a user message whose content
//! carries one `tool_result` block per `tool_use`, matched by id. Nothing about
//! that shape can be expressed by regenerating a single flattened user string
//! each round, which is what zcode used to send -- so the provider never saw a
//! `tool_use` or a `tool_result` at all, and the model's own ids were discarded.
//!
//! This module owns that array for the lifetime of one `runTurn`. It is a pure
//! accumulator: strings in, `wire_protocol.Message` slices out. No IO, no
//! provider knowledge, no JSON. The provider adapter decides how to serialise
//! what comes out of `messages()`.
//!
//! Two invariants it enforces, both of them API requirements rather than
//! preferences:
//!
//!   * **Adjacent same-role messages are merged.** The API combines
//!     consecutive turns of one role, so emitting them separately is at best
//!     noise and at worst a rejection. Callers can therefore append blocks in
//!     whatever order the agent loop reaches them without tracking role
//!     boundaries.
//!   * **`tool_result` blocks sit at the head of their message.** The docs are
//!     explicit that every `tool_result` must come before any text content in
//!     the user message that carries them, so `addToolResult` inserts after
//!     the last existing `tool_result` instead of appending at the end.
//!
//! Everything is allocated from a turn-scoped arena, so `deinit` is a single
//! free and no individual block needs ownership bookkeeping. A turn is bounded
//! by `max_tool_rounds` and each tool result is capped before it gets here, so
//! the arena's high-water mark is bounded by the same budget the flattened
//! history already lived within.

const std = @import("std");
const wire = @import("wire_protocol.zig");

pub const ContentBlock = wire.ContentBlock;
pub const Message = wire.Message;

pub const Role = enum {
    user,
    assistant,

    fn name(self: Role) []const u8 {
        return switch (self) {
            .user => "user",
            .assistant => "assistant",
        };
    }
};

const Entry = struct {
    role: Role,
    blocks: std.ArrayList(ContentBlock) = .empty,
};

pub const Conversation = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    flat: std.ArrayList(Message) = .empty,

    pub fn init(child_allocator: std.mem.Allocator) Conversation {
        return .{ .arena = std.heap.ArenaAllocator.init(child_allocator) };
    }

    pub fn deinit(self: *Conversation) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Drop every message, keeping the arena's capacity. Called when the turn
    /// restarts its conversation from scratch (a `/compact`-style reset, or a
    /// Stop-hook continuation that re-renders the opening user packet).
    pub fn reset(self: *Conversation) void {
        self.entries = .empty;
        self.flat = .empty;
        _ = self.arena.reset(.retain_capacity);
    }

    pub fn isEmpty(self: *const Conversation) bool {
        return self.entries.items.len == 0;
    }

    /// The role of the newest message, or null when there is none yet.
    pub fn lastRole(self: *const Conversation) ?Role {
        if (self.entries.items.len == 0) return null;
        return self.entries.items[self.entries.items.len - 1].role;
    }

    fn entryFor(self: *Conversation, role: Role) !*Entry {
        const a = self.arena.allocator();
        if (self.entries.items.len > 0) {
            const last = &self.entries.items[self.entries.items.len - 1];
            if (last.role == role) return last;
        }
        try self.entries.append(a, .{ .role = role });
        return &self.entries.items[self.entries.items.len - 1];
    }

    pub fn addText(self: *Conversation, role: Role, text: []const u8) !void {
        if (text.len == 0) return;
        const a = self.arena.allocator();
        const entry = try self.entryFor(role);
        try entry.blocks.append(a, .{ .text = .{ .text = try a.dupe(u8, text) } });
    }

    /// Echo back the assistant's extended-thinking block. `signature` is the
    /// provider's own opaque value; pass "" when the response carried none.
    pub fn addThinking(self: *Conversation, thinking: []const u8, signature: []const u8) !void {
        if (thinking.len == 0) return;
        const a = self.arena.allocator();
        const entry = try self.entryFor(.assistant);
        try entry.blocks.append(a, .{ .thinking = .{
            .thinking = try a.dupe(u8, thinking),
            .signature = try a.dupe(u8, signature),
        } });
    }

    /// Record a tool call the model asked for. `id` is the model's own
    /// `tool_use` id -- the `tool_result` that answers it must carry the same
    /// string, so a synthesized id would break the pairing. `input_json` is
    /// the raw JSON object the model sent, emitted verbatim; an empty or
    /// obviously non-object value degrades to `{}` rather than producing a
    /// malformed body.
    pub fn addToolUse(self: *Conversation, id: []const u8, name: []const u8, input_json: []const u8) !void {
        if (id.len == 0 or name.len == 0) return;
        const a = self.arena.allocator();
        const trimmed = std.mem.trim(u8, input_json, " \t\r\n");
        const input = if (trimmed.len > 1 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}')
            try a.dupe(u8, trimmed)
        else
            "{}";
        const entry = try self.entryFor(.assistant);
        try entry.blocks.append(a, .{ .tool_use = .{
            .id = try a.dupe(u8, id),
            .name = try a.dupe(u8, name),
            .input = input,
        } });
    }

    /// Answer one `tool_use` id. Inserted after the last `tool_result` already
    /// in the trailing user message, so results stay ahead of any text that
    /// message picks up later.
    pub fn addToolResult(self: *Conversation, tool_use_id: []const u8, content: []const u8, is_error: bool) !void {
        if (tool_use_id.len == 0) return;
        const a = self.arena.allocator();
        const entry = try self.entryFor(.user);
        const block = ContentBlock{ .tool_result = .{
            .tool_use_id = try a.dupe(u8, tool_use_id),
            .content = try a.dupe(u8, content),
            .is_error = is_error,
        } };
        var at: usize = 0;
        for (entry.blocks.items) |existing| {
            if (existing != .tool_result) break;
            at += 1;
        }
        try entry.blocks.insert(a, at, block);
    }

    /// True when `tool_use_id` already has an answer in the trailing user
    /// message. Lets the agent loop fill in a synthetic result for every call
    /// a round left unanswered without double-answering the ones it ran.
    pub fn hasToolResult(self: *const Conversation, tool_use_id: []const u8) bool {
        if (self.entries.items.len == 0) return false;
        const last = &self.entries.items[self.entries.items.len - 1];
        if (last.role != .user) return false;
        for (last.blocks.items) |block| {
            switch (block) {
                .tool_result => |tr| if (std.mem.eql(u8, tr.tool_use_id, tool_use_id)) return true,
                else => {},
            }
        }
        return false;
    }

    /// The conversation as the provider adapter wants it. Messages that ended
    /// up with no content are dropped: the API rejects an empty content array,
    /// and an empty message carries nothing anyway. Borrowed from the arena,
    /// valid until the next mutation or `deinit`.
    pub fn messages(self: *Conversation) ![]const Message {
        const a = self.arena.allocator();
        self.flat.clearRetainingCapacity();
        try self.flat.ensureTotalCapacity(a, self.entries.items.len);
        for (self.entries.items) |entry| {
            if (entry.blocks.items.len == 0) continue;
            self.flat.appendAssumeCapacity(.{
                .role = entry.role.name(),
                .content = entry.blocks.items,
            });
        }
        return self.flat.items;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn renderMessages(allocator: std.mem.Allocator, msgs: []const Message) ![]u8 {
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    try buf.writer.writeAll("[");
    for (msgs, 0..) |m, i| {
        if (i > 0) try buf.writer.writeByte(',');
        try m.toJson(&buf.writer);
    }
    try buf.writer.writeAll("]");
    return allocator.dupe(u8, buf.writer.buffered());
}

test "a tool-using round becomes user, assistant tool_use, user tool_result" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();

    try testing.expect(conv.isEmpty());
    try conv.addText(.user, "do the thing");
    try conv.addText(.assistant, "on it");
    try conv.addToolUse("toolu_stream_1", "Bash", "{\"command\":\"echo hi\"}");
    try conv.addToolResult("toolu_stream_1", "hi\n", false);

    const msgs = try conv.messages();
    const json = try renderMessages(testing.allocator, msgs);
    defer testing.allocator.free(json);

    try testing.expectEqualStrings(
        "[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"do the thing\"}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"on it\"}," ++
            "{\"type\":\"tool_use\",\"id\":\"toolu_stream_1\",\"name\":\"Bash\",\"input\":{\"command\":\"echo hi\"}}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_stream_1\",\"content\":\"hi\\n\",\"is_error\":false}]}]",
        json,
    );
}

test "the model's own tool_use id is what the tool_result answers" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addToolUse("toolu_write_1", "Write", "{}");
    try conv.addToolResult("toolu_write_1", "created out.txt", false);

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 2), msgs.len);
    try testing.expectEqualStrings("toolu_write_1", msgs[0].content[0].tool_use.id);
    try testing.expectEqualStrings("toolu_write_1", msgs[1].content[0].tool_result.tool_use_id);
}

test "adjacent blocks of one role merge into a single message" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "first");
    try conv.addText(.user, "second");
    try conv.addText(.assistant, "reply");

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 2), msgs.len);
    try testing.expectEqual(@as(usize, 2), msgs[0].content.len);
    try testing.expectEqualStrings("user", msgs[0].role);
    try testing.expectEqualStrings("assistant", msgs[1].role);
}

test "parallel tool_results all land in one user message, ahead of any text" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addToolUse("toolu_a", "Bash", "{}");
    try conv.addToolUse("toolu_b", "Bash", "{}");
    try conv.addToolResult("toolu_a", "A", false);
    // The round's trailing guidance text arrives between the two results; the
    // second result must still precede it.
    try conv.addText(.user, "round guidance");
    try conv.addToolResult("toolu_b", "B", true);

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 2), msgs.len);
    const content = msgs[1].content;
    try testing.expectEqual(@as(usize, 3), content.len);
    try testing.expectEqualStrings("toolu_a", content[0].tool_result.tool_use_id);
    try testing.expectEqualStrings("toolu_b", content[1].tool_result.tool_use_id);
    try testing.expect(content[1].tool_result.is_error);
    try testing.expectEqualStrings("round guidance", content[2].text.text);
}

test "hasToolResult reports only the trailing user message's answers" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addToolUse("toolu_1", "Bash", "{}");
    try testing.expect(!conv.hasToolResult("toolu_1"));
    try conv.addToolResult("toolu_1", "ok", false);
    try testing.expect(conv.hasToolResult("toolu_1"));
    try testing.expect(!conv.hasToolResult("toolu_2"));

    // A later round moves on; the previous round's answers are no longer the
    // pending set.
    try conv.addText(.assistant, "next round");
    try testing.expect(!conv.hasToolResult("toolu_1"));
}

test "a thinking block is echoed back ahead of the tool_use it preceded" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addThinking("deciding", "sig-1");
    try conv.addText(.assistant, "echoing now");
    try conv.addToolUse("toolu_t", "Bash", "{}");

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 1), msgs.len);
    try testing.expectEqualStrings("assistant", msgs[0].role);
    try testing.expectEqual(@as(usize, 3), msgs[0].content.len);
    try testing.expectEqualStrings("deciding", msgs[0].content[0].thinking.thinking);
    try testing.expectEqualStrings("sig-1", msgs[0].content[0].thinking.signature);
}

test "a non-object tool_use input degrades to {} instead of a malformed body" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addToolUse("toolu_x", "Bash", "not json at all");
    try conv.addToolUse("toolu_y", "Bash", "");

    const msgs = try conv.messages();
    try testing.expectEqualStrings("{}", msgs[0].content[0].tool_use.input);
    try testing.expectEqualStrings("{}", msgs[0].content[1].tool_use.input);
}

test "empty strings and ids are ignored rather than emitted as empty blocks" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "");
    try conv.addThinking("", "sig");
    try conv.addToolUse("", "Bash", "{}");
    try conv.addToolResult("", "x", false);
    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 0), msgs.len);
}

test "reset clears the conversation so a continuation starts clean" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "first turn");
    try testing.expect(!conv.isEmpty());
    conv.reset();
    try testing.expect(conv.isEmpty());
    try conv.addText(.user, "second turn");
    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 1), msgs.len);
    try testing.expectEqualStrings("second turn", msgs[0].content[0].text.text);
}

test "lastRole tracks the newest message" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try testing.expect(conv.lastRole() == null);
    try conv.addText(.user, "u");
    try testing.expect(conv.lastRole().? == .user);
    try conv.addText(.assistant, "a");
    try testing.expect(conv.lastRole().? == .assistant);
}
