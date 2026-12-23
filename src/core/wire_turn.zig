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
//! One thing it is deliberately NOT *entirely*: append-only. `setVolatileText`
//! holds a named block whose newest value is the only meaningful one, so a
//! block that is purely a snapshot of the current round's state costs the wire
//! one copy rather than one per round. Everything else -- including the
//! packet's selected `[CONTEXT]` blocks, which are regenerated every round but
//! carry content the model read -- still appends. See that function for where
//! the line is and why it is drawn there.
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

/// A named text block whose newest value replaces its predecessor instead of
/// accumulating beside it. Kept out of `entries` so that replacing one cannot
/// empty a message, split a `tool_result` run, or otherwise disturb the shape
/// of the array the rounds built up.
const VolatileBlock = struct {
    tag: []const u8,
    text: []const u8,
    /// Emitted after every non-tail block, whatever order the blocks were
    /// installed in. See `Conversation.setVolatileTailText`.
    tail: bool = false,
};

pub const Conversation = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    volatiles: std.ArrayList(VolatileBlock) = .empty,
    flat: std.ArrayList(Message) = .empty,

    pub fn init(child_allocator: std.mem.Allocator) Conversation {
        return .{ .arena = std.heap.ArenaAllocator.init(child_allocator) };
    }

    pub fn deinit(self: *Conversation) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Drop every message and every volatile block, keeping the arena's
    /// capacity. Called when the turn restarts its conversation from scratch (a
    /// `/compact`-style reset, or a Stop-hook continuation that re-renders the
    /// opening user packet) -- the freshly rendered packet carries its own copy
    /// of the per-round region inline, so a surviving volatile block would be a
    /// second, staler copy of it.
    pub fn reset(self: *Conversation) void {
        self.entries = .empty;
        self.volatiles = .empty;
        self.flat = .empty;
        _ = self.arena.reset(.retain_capacity);
    }

    pub fn isEmpty(self: *const Conversation) bool {
        return self.entries.items.len == 0 and !self.hasVolatileText();
    }

    /// The role of the newest message as `messages()` will emit it, or null
    /// when there is none yet. A volatile block rides at the tail of the
    /// trailing user message -- creating one if the array ends on an assistant
    /// message -- so an installed volatile block makes the newest role `.user`
    /// whatever `entries` ends on. Callers use this to keep the array from
    /// ending on an assistant message, which both APIs read as a prefill to
    /// continue rather than a turn to answer.
    pub fn lastRole(self: *const Conversation) ?Role {
        if (self.hasVolatileText()) return .user;
        if (self.entries.items.len == 0) return null;
        return self.entries.items[self.entries.items.len - 1].role;
    }

    fn hasVolatileText(self: *const Conversation) bool {
        for (self.volatiles.items) |v| {
            if (v.text.len > 0) return true;
        }
        return false;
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

    /// Install the user-turn text block named `tag`, replacing whatever was
    /// installed under that tag before. `text == ""` removes it. The block is
    /// emitted by `messages()` as the last block of the trailing user message,
    /// which is where appending it landed anyway -- so the wire shape of the
    /// round being sent is unchanged and only the stale copies disappear.
    ///
    /// Why this is not `addText`. What belongs here is a block that is a
    /// snapshot of the current round's state and nothing else -- the budget
    /// line, `[WORKING_CONTEXT]` with the round counter and the required next
    /// action. `[WORKING_CONTEXT]` says exactly that in its own first line
    /// ("regenerated every model round and authoritative for continuation"), so
    /// an older copy is not merely redundant, it contradicts the live one.
    /// Appending such a block left every earlier copy in the array, so a turn's
    /// shipped bytes grew quadratically in rounds -- at round 15, fourteen
    /// superseded `[BUDGET]`/`[WORKING_CONTEXT]` messages worth tens of
    /// kilobytes against a few of real tool output, and on an endpoint without
    /// prompt caching that prefill is wall-clock time.
    ///
    /// What must NOT come through here is anything the model may still need
    /// later, and that is two distinct categories:
    ///
    ///   * **Cumulative announcements.** Instruction entries that activate
    ///     mid-turn (a subdirectory `CLAUDE.md`, a `paths:`-scoped rule) are
    ///     each announced exactly once and have to stay announced.
    ///   * **Content.** The packet's `[CONTEXT]` block looks like part of the
    ///     same per-round region -- it is regenerated every round and sits
    ///     below the same static boundary -- but it holds selected file
    ///     excerpts and tool output, i.e. evidence rather than a directive. It
    ///     is transient only because the selector's budget shrinks as the
    ///     history grows, so a file the model is still working on can drop out
    ///     of a later round's selection. Replacing it would delete bytes the
    ///     model had read, which is information loss, not deduplication.
    ///
    /// Both go through `addText`. `prompt_engine.splitRoundDelta` is what cuts
    /// the packet's per-round region into the half that may come here and the
    /// half that may not.
    ///
    /// No stable cache prefix is lost by dropping the old copies: the block
    /// changed every round, so nothing after the first one was ever a cache
    /// hit, and the surviving copy sits at the very end of the array where it
    /// cannot push a breakpoint off a stable prefix.
    pub fn setVolatileText(self: *Conversation, tag: []const u8, text: []const u8) !void {
        return self.setVolatileBlock(tag, text, false);
    }

    /// `setVolatileText` for the one block that must be the LAST text of the
    /// request: a tail block is emitted after every ordinary volatile block
    /// regardless of when either was installed.
    ///
    /// The ordering used to be incidental. Blocks came out in
    /// first-registration order and the agent loop installed the task
    /// restatement last, which held only for as long as every earlier slot had
    /// already registered -- and a slot whose text is empty in the early rounds
    /// (a per-round directive, a mode instruction) registers when it first
    /// fires. So a directive that first fired in round 4 landed after the task
    /// and the task was no longer last, in exactly the correction rounds where
    /// being last is the point. Registering empty slots (below) pins their
    /// position, and this declares the tail outright so no install order can
    /// reach behind it.
    pub fn setVolatileTailText(self: *Conversation, tag: []const u8, text: []const u8) !void {
        return self.setVolatileBlock(tag, text, true);
    }

    fn setVolatileBlock(
        self: *Conversation,
        tag: []const u8,
        text: []const u8,
        tail: bool,
    ) !void {
        const a = self.arena.allocator();
        for (self.volatiles.items) |*existing| {
            if (!std.mem.eql(u8, existing.tag, tag)) continue;
            // The previous value is simply forgotten. It lives in the
            // turn-scoped arena, so there is nothing to free and the only cost
            // is arena high-water mark -- bounded by the round budget, and the
            // append-only version paid exactly the same copy while also
            // shipping it.
            existing.text = if (text.len == 0) "" else try a.dupe(u8, text);
            existing.tail = tail;
            return;
        }
        // Registered even when the text is empty, and that is deliberate: the
        // slot's POSITION is decided here, by the order the caller reaches its
        // slots in, and a caller that installs the same slots in the same order
        // every round must get the same emitted order every round whether or
        // not a given slot has anything to say this time. An empty slot still
        // emits nothing (see `messages`), so the cost is one array entry per
        // distinct tag -- bounded by the number of tags, not by rounds.
        try self.volatiles.append(a, .{
            .tag = try a.dupe(u8, tag),
            .text = if (text.len == 0) "" else try a.dupe(u8, text),
            .tail = tail,
        });
    }

    /// Echo back the assistant's extended-thinking block. `signature` is the
    /// provider's own opaque value; pass "" when the response carried none.
    ///
    /// An unsigned block is dropped rather than echoed. The API requires the
    /// signature on a returned thinking block, so a block without one fails the
    /// request whether the key is omitted or sent as `""` -- and the signature
    /// is the provider's own, so there is nothing zcode can put there. This is
    /// not hypothetical: a stalled stream can deliver `thinking_delta` frames
    /// and never the `signature_delta`, and that is a path the turn loop
    /// auto-continues from, so echoing it back would 400 the next round. The
    /// thinking text still reaches the user through the history; only the
    /// unreplayable wire block goes.
    pub fn addThinking(self: *Conversation, thinking: []const u8, signature: []const u8) !void {
        if (thinking.len == 0 or signature.len == 0) return;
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

    /// Does this conversation already carry a `tool_result` whose content is
    /// exactly `content`?
    ///
    /// bench-r16: `[WORKING_CONTEXT]`'s `recent_tool_outcomes` re-renders each
    /// recent tool call as indented text, `output=` body and all -- a design
    /// from before this module existed, when a flattened user string was the
    /// only way the model ever saw tool output. Now that a round emits the real
    /// `tool_use`/`tool_result` pair, the re-render is a second copy of bytes
    /// the same request already carries in the structural place the API defines
    /// for them, and it is in the volatile block, so it is rebuilt and re-sent
    /// every round. Measured on a live capture: 26.9 KB over three tasks, 7.7%
    /// of a late-round request and rising with the round count.
    ///
    /// The runtime asks this before rendering an outcome, so the elision is
    /// conditioned on the duplicate actually being present rather than on a
    /// count of rounds. That matters because the two are not always in step: a
    /// compaction or a Stop-hook continuation calls `reset`, after which the
    /// wire carries nothing while the outcome ring still holds ten entries. The
    /// answer is then false for all of them and every body is rendered in full
    /// -- which is the direction this has to fail in, since after a reset
    /// `recent_tool_outcomes` is the only copy left.
    ///
    /// Scans every message, not just the trailing one (unlike `hasToolResult`,
    /// whose question is about the round being answered right now): an outcome
    /// can be several rounds old and still be on the wire.
    pub fn hasToolResultContent(self: *const Conversation, content: []const u8) bool {
        if (content.len == 0) return false;
        for (self.entries.items) |entry| {
            if (entry.role != .user) continue;
            for (entry.blocks.items) |block| {
                switch (block) {
                    .tool_result => |tr| if (std.mem.eql(u8, tr.content, content)) return true,
                    else => {},
                }
            }
        }
        return false;
    }

    /// Answer every `tool_use` in the trailing assistant message with one
    /// explicit error result -- i.e. every call that was recorded and then left
    /// without an outcome.
    ///
    /// The API rejects a request whose assistant turn carries `tool_use` blocks
    /// no `tool_result` answers, and the round body has many exits between
    /// `addToolUse` and the point where the real results are emitted (a
    /// no-progress stop, a mode-guidance stop, an interrupt). Any of them would
    /// otherwise leave the conversation unsendable for the rest of the turn, so
    /// the loop calls this at the single place a request is built, where it is
    /// the last word on the invariant regardless of which exit was taken.
    ///
    /// Returns how many results it had to invent -- zero on the normal path,
    /// where the emitter already answered them all. A no-op unless the newest
    /// message is an assistant message with unanswered calls.
    pub fn answerPendingToolUses(self: *Conversation, content: []const u8) !usize {
        if (self.entries.items.len == 0) return 0;
        const last_index = self.entries.items.len - 1;
        if (self.entries.items[last_index].role != .assistant) return 0;

        // Snapshot the ids before the first insert: `addToolResult` appends a
        // new user entry, which can reallocate `entries` and invalidate the
        // block slice this loop reads. The id strings themselves live in the
        // arena and do not move.
        const a = self.arena.allocator();
        var pending: std.ArrayList([]const u8) = .empty;
        for (self.entries.items[last_index].blocks.items) |block| {
            switch (block) {
                .tool_use => |tu| try pending.append(a, tu.id),
                else => {},
            }
        }
        for (pending.items) |id| try self.addToolResult(id, content, true);
        return pending.items.len;
    }

    /// The conversation as the provider adapter wants it. Messages that ended
    /// up with no content are dropped: the API rejects an empty content array,
    /// and an empty message carries nothing anyway. Borrowed from the arena,
    /// valid until the next mutation or `deinit`.
    ///
    /// Any installed volatile block (see `setVolatileText`) is spliced on at
    /// the end, as the trailing blocks of the trailing user message, in the
    /// order its tag first registered -- except that a block installed through
    /// `setVolatileTailText` comes after all of them. `entries` is not touched,
    /// so building the array twice yields the same array rather than two copies
    /// of the volatile tail.
    pub fn messages(self: *Conversation) ![]const Message {
        const a = self.arena.allocator();
        self.flat.clearRetainingCapacity();
        try self.flat.ensureTotalCapacity(a, self.entries.items.len + 1);
        for (self.entries.items) |entry| {
            if (entry.blocks.items.len == 0) continue;
            self.flat.appendAssumeCapacity(.{
                .role = entry.role.name(),
                .content = entry.blocks.items,
            });
        }

        var tail_count: usize = 0;
        for (self.volatiles.items) |v| {
            if (v.text.len > 0) tail_count += 1;
        }
        if (tail_count == 0) return self.flat.items;

        // Grow the trailing user message if there is one, otherwise start a
        // new one -- an assistant message with nothing after it reads as a
        // prefill to continue, and a volatile block is round guidance for the
        // model's next move, which is a user turn either way.
        const head: []const ContentBlock = blk: {
            if (self.flat.items.len > 0) {
                const last = self.flat.items[self.flat.items.len - 1];
                if (std.mem.eql(u8, last.role, Role.user.name())) {
                    _ = self.flat.pop();
                    break :blk last.content;
                }
            }
            break :blk &.{};
        };

        const content = try a.alloc(ContentBlock, head.len + tail_count);
        @memcpy(content[0..head.len], head);
        var at = head.len;
        // Two passes, not one: a tail block goes after every ordinary one no
        // matter when either was installed. Within each pass the order is the
        // order the tags first registered in, which `setVolatileBlock` pins
        // even for a slot that was empty at the time.
        for ([_]bool{ false, true }) |want_tail| {
            for (self.volatiles.items) |v| {
                if (v.tail != want_tail) continue;
                if (v.text.len == 0) continue;
                content[at] = .{ .text = .{ .text = v.text } };
                at += 1;
            }
        }
        self.flat.appendAssumeCapacity(.{ .role = Role.user.name(), .content = content });
        return self.flat.items;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const comptime_str = @import("comptime_str.zig");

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

test "a thinking block with no signature is dropped, not echoed unsigned" {
    // A stalled stream delivers thinking_delta frames and no signature_delta,
    // so reasoning_text is non-empty while reasoning_signature is "". Echoing
    // that back -- with the key omitted or with "" -- is a 400 either way, and
    // the turn loop auto-continues from exactly that stream, so the next round
    // would carry the poison.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addThinking("half a thought", "");
    try conv.addText(.assistant, "visible answer");
    try conv.addToolUse("toolu_unsigned", "Bash", "{}");

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 1), msgs.len);
    try testing.expectEqual(@as(usize, 2), msgs[0].content.len);
    for (msgs[0].content) |block| {
        try testing.expect(block != .thinking);
    }
    try testing.expectEqualStrings("visible answer", msgs[0].content[0].text.text);
}

test "a round that recorded tool calls and never answered them is still sendable" {
    // The round body can break out between `addToolUse` and the tool-result
    // emitter (a no-progress stop, mode guidance, an interrupt). A Stop hook
    // that forces a continuation then builds the next request from this same
    // conversation, and an assistant turn whose tool_use blocks have no
    // tool_result is rejected outright.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "do the thing");
    try conv.addText(.assistant, "running two");
    try conv.addToolUse("toolu_p1", "Bash", "{}");
    try conv.addToolUse("toolu_p2", "Read", "{}");

    try testing.expectEqual(@as(usize, 2), try conv.answerPendingToolUses("not executed"));

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 3), msgs.len);
    try testing.expectEqualStrings("user", msgs[2].role);
    try testing.expectEqual(@as(usize, 2), msgs[2].content.len);
    try testing.expectEqualStrings("toolu_p1", msgs[2].content[0].tool_result.tool_use_id);
    try testing.expect(msgs[2].content[0].tool_result.is_error);
    try testing.expectEqualStrings("not executed", msgs[2].content[0].tool_result.content);
    try testing.expectEqualStrings("toolu_p2", msgs[2].content[1].tool_result.tool_use_id);
}

test "answerPendingToolUses leaves an already-answered round alone" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addToolUse("toolu_a", "Bash", "{}");
    try conv.addToolResult("toolu_a", "ok", false);
    try testing.expectEqual(@as(usize, 0), try conv.answerPendingToolUses("not executed"));

    // Nor does it invent a result for an assistant turn that made no calls.
    try conv.addText(.assistant, "just text");
    try testing.expectEqual(@as(usize, 0), try conv.answerPendingToolUses("not executed"));

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 3), msgs.len);
    try testing.expectEqual(@as(usize, 1), msgs[1].content.len);
}

test "reset drops a round's unanswered tool calls instead of carrying them" {
    // The other way out of the same corner: a compaction or a Stop-hook
    // continuation re-renders the opening user packet, and the half-finished
    // round must not survive into it.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet with the pre-compaction history");
    try conv.addToolUse("toolu_dangling", "Bash", "{}");

    conv.reset();
    try testing.expect(conv.isEmpty());
    try conv.addText(.user, "packet re-rendered from the compacted history");

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 1), msgs.len);
    try testing.expectEqual(@as(usize, 1), msgs[0].content.len);
    try testing.expectEqualStrings(
        "packet re-rendered from the compacted history",
        msgs[0].content[0].text.text,
    );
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

/// Total bytes of text content in a message array -- the thing a round's
/// request body pays for.
fn textBytes(msgs: []const Message) usize {
    var total: usize = 0;
    for (msgs) |m| {
        for (m.content) |block| {
            switch (block) {
                .text => |t| total += t.text.len,
                .tool_result => |tr| total += tr.content.len,
                else => {},
            }
        }
    }
    return total;
}

test "the per-round volatile block replaces its predecessor instead of accumulating" {
    // The regression this exists for: the delta below the packet's static
    // boundary ([BUDGET] + [WORKING_CONTEXT]) is regenerated every round and
    // only its newest copy is authoritative, but it used to be appended -- so
    // round 15 shipped fourteen superseded copies and a turn's wire bytes grew
    // quadratically in rounds.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();

    const round_block = "[BUDGET]\nctx_window=200000\n\n[WORKING_CONTEXT]\n" ++
        comptime_str.repeat("x", 1000);
    try conv.addText(.user, "the opening packet");

    var round: usize = 1;
    while (round <= 15) : (round += 1) {
        try conv.addText(.assistant, "thinking");
        try conv.addToolUse("toolu_r", "Bash", "{}");
        try conv.addToolResult("toolu_r", "tool output", false);
        try conv.setVolatileText("round-delta", round_block);

        const msgs = try conv.messages();
        var volatile_copies: usize = 0;
        for (msgs) |m| {
            for (m.content) |block| {
                switch (block) {
                    .text => |t| if (std.mem.startsWith(u8, t.text, "[BUDGET]")) {
                        volatile_copies += 1;
                    },
                    else => {},
                }
            }
        }
        try testing.expectEqual(@as(usize, 1), volatile_copies);
    }

    // What the array grows by per round is now only the real content: the
    // assistant text and the tool result, not another kilobyte of guidance.
    const final = try conv.messages();
    try testing.expect(textBytes(final) < "the opening packet".len + round_block.len +
        15 * ("thinking".len + "tool output".len) + 64);
}

test "the volatile block is the last block of the trailing user message" {
    // Placement has to match what appending produced, or the fix would change
    // the shape of the round being sent rather than just dropping stale copies:
    // tool_results still lead their message, the delta still trails it.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");
    try conv.addToolUse("toolu_a", "Bash", "{}");
    try conv.addToolResult("toolu_a", "out", false);
    try conv.setVolatileText("round-delta", "[BUDGET]\nround=2\n");

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 3), msgs.len);
    try testing.expectEqualStrings("user", msgs[2].role);
    try testing.expectEqual(@as(usize, 2), msgs[2].content.len);
    try testing.expectEqualStrings("toolu_a", msgs[2].content[0].tool_result.tool_use_id);
    try testing.expectEqualStrings("[BUDGET]\nround=2\n", msgs[2].content[1].text.text);
}

test "a volatile block supplies the trailing user turn after an assistant message" {
    // A round whose assistant reply made no tool calls leaves the array ending
    // on an assistant message, which both APIs read as a prefill to continue.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");
    try conv.addText(.assistant, "no calls this round");
    try conv.setVolatileText("round-delta", "[BUDGET]\nround=2\n");
    try testing.expect(conv.lastRole().? == .user);

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 3), msgs.len);
    try testing.expectEqualStrings("user", msgs[2].role);
    try testing.expectEqual(@as(usize, 1), msgs[2].content.len);
    try testing.expectEqualStrings("[BUDGET]\nround=2\n", msgs[2].content[0].text.text);
}

test "clearing the volatile block takes it off the wire and off lastRole" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");
    try conv.addText(.assistant, "reply");
    try conv.setVolatileText("round-delta", "[BUDGET]\nround=2\n");
    try conv.setVolatileText("round-delta", "");

    try testing.expect(conv.lastRole().? == .assistant);
    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 2), msgs.len);
    try testing.expectEqualStrings("assistant", msgs[1].role);
}

test "an empty volatile block reserves its slot and puts nothing on the wire" {
    // The slot is registered -- that is what fixes its POSITION in the tail for
    // the round it finally carries text in -- but an empty one contributes no
    // content block, so the conversation is still empty by every observable
    // measure. Same assertions as when an empty value was not registered at
    // all; only the reason they hold has changed.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.setVolatileText("round-delta", "");
    try testing.expect(conv.isEmpty());
    try testing.expect(conv.lastRole() == null);
    try testing.expectEqual(@as(usize, 0), (try conv.messages()).len);
}

test "distinct tags coexist; each replaces only its own predecessor" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");
    try conv.setVolatileText("budget", "budget-1");
    try conv.setVolatileText("hints", "hints-1");
    try conv.setVolatileText("budget", "budget-2");

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 1), msgs.len);
    try testing.expectEqual(@as(usize, 3), msgs[0].content.len);
    try testing.expectEqualStrings("packet", msgs[0].content[0].text.text);
    // Installation order is stable, so a replacement keeps its slot.
    try testing.expectEqualStrings("budget-2", msgs[0].content[1].text.text);
    try testing.expectEqualStrings("hints-1", msgs[0].content[2].text.text);
}

// --- bench-r20 fix-up: the tail order is declared, not incidental -----------

test "a tag first installed empty keeps its place in the volatile tail" {
    // The agent loop installs its volatile slots in a fixed order every round,
    // and most of them are empty in most rounds -- a per-round directive, a
    // mode instruction. If an empty value did not register the tag, a slot that
    // first carries text in round 4 would be appended AFTER the slots that
    // happened to be non-empty in round 2, and the emitted order would depend
    // on which condition fired first rather than on the loop's install order.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");

    // Round 2: the directive slot is reached first but has nothing to say.
    try conv.setVolatileText("round-directive", "");
    try conv.setVolatileText("round-delta", "round=2");
    // Round 4: the directive fires for the first time.
    try conv.setVolatileText("round-directive", "stop reading, act");
    try conv.setVolatileText("round-delta", "round=4");

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 1), msgs.len);
    try testing.expectEqual(@as(usize, 3), msgs[0].content.len);
    try testing.expectEqualStrings("packet", msgs[0].content[0].text.text);
    try testing.expectEqualStrings("stop reading, act", msgs[0].content[1].text.text);
    try testing.expectEqualStrings("round=4", msgs[0].content[2].text.text);
}

test "a tail volatile is emitted after every ordinary one, whatever the install order" {
    // `setVolatileTailText` is what makes "the task goes last" a property of
    // the conversation rather than of the order the caller happened to install
    // things in. Installed FIRST here on purpose: install order must not be
    // able to put an ordinary block behind it.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");

    try conv.setVolatileTailText("active-request", "[ACTIVE_REQUEST]\nthe task");
    try conv.setVolatileText("round-delta", "round=4");
    try conv.setVolatileText("round-directive", "stop reading, act");

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 1), msgs.len);
    const content = msgs[0].content;
    try testing.expectEqual(@as(usize, 4), content.len);
    try testing.expectEqualStrings("packet", content[0].text.text);
    try testing.expectEqualStrings("round=4", content[1].text.text);
    try testing.expectEqualStrings("stop reading, act", content[2].text.text);
    try testing.expectEqualStrings("[ACTIVE_REQUEST]\nthe task", content[3].text.text);
}

test "a tail volatile still replaces its own predecessor rather than accumulating" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");
    try conv.setVolatileTailText("active-request", "task round 2");
    try conv.setVolatileTailText("active-request", "task round 3");

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 2), msgs[0].content.len);
    try testing.expectEqualStrings("task round 3", msgs[0].content[1].text.text);
    try testing.expect(conv.lastRole().? == .user);
}

test "building the message array twice does not duplicate the volatile tail" {
    // `messages()` is read by the request builder and the 413 reducer reads its
    // output; splicing into `entries` would have made a second call ship two
    // copies of the block the first call spliced in.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");
    try conv.setVolatileText("round-delta", "delta");

    const first = try renderMessages(testing.allocator, try conv.messages());
    defer testing.allocator.free(first);
    const second = try renderMessages(testing.allocator, try conv.messages());
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(first, second);
}

test "activated instructions keep accumulating beside the volatile block" {
    // A subdirectory CLAUDE.md or a paths:-scoped rule activates mid-turn and
    // is announced exactly once, so it must NOT be volatile: round 3 has to
    // still carry what round 2 activated.
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");

    try conv.addText(.assistant, "r1");
    try conv.addText(.user, "source=src/CLAUDE.md");
    try conv.setVolatileText("round-delta", "round=2");

    try conv.addText(.assistant, "r2");
    try conv.addText(.user, "source=tests/CLAUDE.md");
    try conv.setVolatileText("round-delta", "round=3");

    const json = try renderMessages(testing.allocator, try conv.messages());
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "src/CLAUDE.md") != null);
    try testing.expect(std.mem.indexOf(u8, json, "tests/CLAUDE.md") != null);
    try testing.expect(std.mem.indexOf(u8, json, "round=2") == null);
    try testing.expect(std.mem.indexOf(u8, json, "round=3") != null);
}

test "reset drops the volatile block along with the messages" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addText(.user, "packet");
    try conv.setVolatileText("round-delta", "round=2");
    conv.reset();
    try testing.expect(conv.isEmpty());
    try testing.expect(conv.lastRole() == null);
    try testing.expectEqual(@as(usize, 0), (try conv.messages()).len);
}

test "a volatile block does not disturb tool_result ordering in its message" {
    var conv = Conversation.init(testing.allocator);
    defer conv.deinit();
    try conv.addToolUse("toolu_a", "Bash", "{}");
    try conv.addToolUse("toolu_b", "Bash", "{}");
    try conv.setVolatileText("round-delta", "round guidance");
    try conv.addToolResult("toolu_a", "A", false);
    try conv.addToolResult("toolu_b", "B", false);

    const msgs = try conv.messages();
    try testing.expectEqual(@as(usize, 2), msgs.len);
    try testing.expectEqual(@as(usize, 3), msgs[1].content.len);
    try testing.expectEqualStrings("toolu_a", msgs[1].content[0].tool_result.tool_use_id);
    try testing.expectEqualStrings("toolu_b", msgs[1].content[1].tool_result.tool_use_id);
    try testing.expectEqualStrings("round guidance", msgs[1].content[2].text.text);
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
