//! P4 (PRD #534) fallback model selection. Claude Code swaps to a configured
//! fallback model when the primary is overloaded/rate-limited. Pure: inputs in,
//! a model name (or null) out. No allocation, no IO.

const std = @import("std");

pub const Trigger = enum { none, overload, rate_limit };

/// Classify an HTTP status into a fallback trigger. 529 (overloaded) and 503 ->
/// overload; 429 -> rate_limit; everything else -> none.
pub fn triggerFromStatus(status: u16) Trigger {
    return switch (status) {
        529, 503 => .overload,
        429 => .rate_limit,
        else => .none,
    };
}

/// A fallback *chain*, not a single model: "Configure one or more fallback
/// models and Claude Code tries them in order" (model-config, "Fallback model
/// chains"). The chain is carried as the comma-separated spelling the operator
/// wrote -- `--fallback-model opus,haiku`, or a `fallbackModel` settings array
/// joined with commas -- with every entry already resolved to a concrete model
/// id by `core/model_alias.resolveChain`.
///
/// Storing it as one string is what lets `Config.fallback_model` stay a scalar
/// `[]u8` (one owner, one free) while still describing a chain, and it is why
/// every reader goes through the iterator below rather than treating the field
/// as a model id.
pub const Iterator = struct {
    rest: []const u8,

    /// Next non-empty, whitespace-trimmed entry, or null at the end.
    pub fn next(self: *Iterator) ?[]const u8 {
        while (self.rest.len > 0) {
            const comma = std.mem.indexOfScalar(u8, self.rest, ',');
            const raw = if (comma) |i| self.rest[0..i] else self.rest;
            self.rest = if (comma) |i| self.rest[i + 1 ..] else self.rest[self.rest.len..];
            const entry = std.mem.trim(u8, raw, " \t\r\n");
            if (entry.len > 0) return entry;
        }
        return null;
    }
};

/// Iterate a chain's entries in the order they are to be tried.
pub fn iterate(chain: []const u8) Iterator {
    return .{ .rest = chain };
}

/// How many usable entries the chain has. This is also the ceiling on how many
/// times a single turn can swap models, because `nextAfter` only ever moves
/// forward through the chain.
pub fn count(chain: []const u8) usize {
    var it = iterate(chain);
    var n: usize = 0;
    while (it.next() != null) n += 1;
    return n;
}

/// The entry to try *after* `current`.
///
/// - `current` is an entry of the chain: the next entry that differs from it,
///   or null once `current` is the last one -- which is what stops a turn
///   cycling back to a model that is already overloaded.
/// - `current` is not in the chain (the usual case on the first swap, where
///   `current` is the primary model): the chain's first usable entry.
pub fn nextAfter(current: []const u8, chain: []const u8) ?[]const u8 {
    var it = iterate(chain);
    var seen_current = false;
    var first_entry: ?[]const u8 = null;
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry, current)) {
            seen_current = true;
            continue;
        }
        if (first_entry == null) first_entry = entry;
        if (seen_current) return entry;
    }
    // `current` was the chain's last usable entry: nothing left to fall to.
    if (seen_current) return null;
    return first_entry;
}

/// Pick the model to retry with. Returns the chain entry after `current` when
/// the trigger warrants a swap; otherwise null (keep the current model / don't
/// swap). An empty chain never swaps, which is what keeps the default
/// configuration -- no fallback configured at all -- on its old path.
pub fn pick(current: []const u8, chain: []const u8, trigger: Trigger) ?[]const u8 {
    if (trigger == .none) return null;
    return nextAfter(current, chain);
}

/// agent-loop-deep-03: format the persisted swap notice. The reference appends a
/// "Switched to <fallback> due to high demand" system message to the
/// conversation (query.ts:893-951) so the model and the transcript see why the
/// model changed mid-turn. zcode mirrors that phrasing and also names the model
/// that was overloaded so a saved transcript explains the swap. Caller owns the
/// returned slice.
pub fn announceSwap(allocator: std.mem.Allocator, original: []const u8, fallback: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "Switched to {s} due to high demand for {s}",
        .{ fallback, original },
    );
}

const testing = std.testing;

test "triggerFromStatus maps overload and rate-limit" {
    try testing.expectEqual(Trigger.overload, triggerFromStatus(529));
    try testing.expectEqual(Trigger.overload, triggerFromStatus(503));
    try testing.expectEqual(Trigger.rate_limit, triggerFromStatus(429));
    try testing.expectEqual(Trigger.none, triggerFromStatus(200));
    try testing.expectEqual(Trigger.none, triggerFromStatus(400));
}

test "pick swaps only on a real trigger with a distinct fallback" {
    try testing.expectEqualStrings("haiku", pick("opus", "haiku", .overload).?);
    try testing.expectEqualStrings("haiku", pick("opus", "haiku", .rate_limit).?);
    try testing.expect(pick("opus", "haiku", .none) == null);
    try testing.expect(pick("opus", "", .overload) == null);
    try testing.expect(pick("opus", "opus", .overload) == null);
}

test "iterate yields a chain's entries in order, trimmed, skipping blanks" {
    var it = iterate(" opus , , haiku ,");
    try testing.expectEqualStrings("opus", it.next().?);
    try testing.expectEqualStrings("haiku", it.next().?);
    try testing.expect(it.next() == null);

    var empty = iterate("");
    try testing.expect(empty.next() == null);
    var blanks = iterate(" , , ");
    try testing.expect(blanks.next() == null);
}

test "count is the number of usable entries" {
    try testing.expectEqual(@as(usize, 0), count(""));
    try testing.expectEqual(@as(usize, 0), count(" , "));
    try testing.expectEqual(@as(usize, 1), count("haiku"));
    try testing.expectEqual(@as(usize, 2), count("opus, haiku"));
    try testing.expectEqual(@as(usize, 3), count("a,b,c"));
}

test "nextAfter walks the chain instead of returning the same hop twice" {
    // The primary model is not in the chain: start at the first entry.
    try testing.expectEqualStrings("opus", nextAfter("sonnet", "opus,haiku").?);
    // Already on the first entry: fall through to the second.
    try testing.expectEqualStrings("haiku", nextAfter("opus", "opus,haiku").?);
    // On the last entry: the chain is spent, so no further swap.
    try testing.expect(nextAfter("haiku", "opus,haiku") == null);
    // Single-entry chain behaves exactly like the old single-hop fallback.
    try testing.expectEqualStrings("haiku", nextAfter("sonnet", "haiku").?);
    try testing.expect(nextAfter("haiku", "haiku") == null);
    // Empty chain never swaps.
    try testing.expect(nextAfter("sonnet", "") == null);
}

test "nextAfter never hands back the model that is already failing" {
    // A chain that repeats the current entry must not stall on it.
    try testing.expectEqualStrings("opus", nextAfter("haiku", "haiku,haiku,opus").?);
    // Nor may a duplicate of the primary be offered as a "fallback".
    try testing.expectEqualStrings("opus", nextAfter("sonnet", "sonnet,opus").?);
}

test "pick walks a multi-entry chain across successive triggers" {
    const chain = "claude-opus-4-6,claude-haiku-4-5";
    const first = pick("claude-sonnet-4-6", chain, .overload).?;
    try testing.expectEqualStrings("claude-opus-4-6", first);
    const second = pick(first, chain, .overload).?;
    try testing.expectEqualStrings("claude-haiku-4-5", second);
    try testing.expect(pick(second, chain, .overload) == null);
}

test "announceSwap uses the reference 'due to high demand' phrasing" {
    const msg = try announceSwap(testing.allocator, "opus", "haiku");
    defer testing.allocator.free(msg);
    try testing.expectEqualStrings("Switched to haiku due to high demand for opus", msg);
}
