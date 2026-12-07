//! The replayed-thinking probe: what to do with a `400` or `422` that a
//! gateway returned and zcode cannot recognise.
//!
//! zcode's retry table deliberately surfaces an unrecognised 4xx on the first
//! response rather than replaying it -- a deterministic client-side schema
//! rejection cannot succeed on a byte-identical retry, and the live fault that
//! earned that rule cost three 92 KiB POSTs per turn (see
//! `providers/retry_policy_tests.zig`). That stays true for every request that
//! carries no extended-thinking block.
//!
//! There is exactly one documented exception, and it is not about transience.
//! Per the gateway compatibility guide (code.claude.com/docs/en/
//! llm-gateway-protocol, "Retry unchanged, then without earlier thinking"):
//!
//!   > If Claude Code doesn't recognize the error body of your gateway's `400`
//!   > or `422`, it can retry a request that carried `thinking` or
//!   > `redacted_thinking` blocks from earlier turns. Claude Code retries once
//!   > in case the error was transient, and once to test whether your gateway
//!   > rewrote the upstream's error body for a rejected thinking signature.
//!
//! The second retry is the point: a gateway that rewrites the upstream's error
//! body turns "this thinking signature is not valid for you" into an opaque
//! 400, and the only way to tell that case from a real schema rejection is to
//! send the request once more without the blocks and see whether it goes
//! through. The operator's log is documented to show "1. The same body again"
//! and "2. The same body without those blocks, sent only if your gateway
//! answers the first retry with another `400` or `422`".
//!
//! Two gates keep that from re-opening the fault the retry table closed:
//!
//!   * **The request must carry a thinking block from an earlier turn.** A
//!     request with none has nothing the second retry could change, so a
//!     replay of it would be the pointless kind. This is the gate that leaves
//!     every non-thinking request on the surface-immediately path.
//!   * **The connection must not be the direct Claude API.** env-vars:
//!     the retries happen "Except on a direct connection to the Claude API" --
//!     the upstream's own error bodies are the ones zcode recognises, so there
//!     is nothing to probe for behind them. "The connection" means the
//!     endpoint the adapter was actually built with, not whichever variable
//!     names one: zcode resolves a configured base URL AHEAD of the
//!     environment, so a gate reading only the variable was inert for an
//!     operator whose gateway lives in settings.json and, worse, called a
//!     settings-configured direct connection a gateway and sent the real API
//!     two extra whole-conversation POSTs. See
//!     `agent_history.providerBaseUrlOverride`.
//!
//! `CLAUDE_CODE_DISABLE_REPLAYED_THINKING_PROBE=1` turns off **both** retries,
//! for the operator whose gateway "rejects requests itself under a content
//! policy" and who would rather see the first rejection than pay for three.
//!
//! What this module does NOT decide: whether the error was recognised. By the
//! time `providers/common.zig` has mapped a status to `error.HttpStatusCode`,
//! every body shape zcode knows how to recover from has already been peeled
//! off into its own error class (`RequestTooLarge`, `MaxTokensOverflow`,
//! `RateLimited`, ...), so "unrecognised" is what reaching that error with a
//! 400 or 422 means. The caller passes the status; this module only says
//! whether 400/422 is the probeable class.

const std = @import("std");
const env = @import("env.zig");
const gateway_hints = @import("gateway_hints.zig");
const wire_protocol = @import("wire_protocol.zig");

/// The operator switch that turns off both retries.
pub const DISABLE_ENV = "CLAUDE_CODE_DISABLE_REPLAYED_THINKING_PROBE";

/// How many extra requests one rejection may cost: the unchanged replay and
/// the one with the earlier thinking blocks removed. Not configurable --
/// the documented sequence is exactly those two.
pub const MAX_PROBES: u8 = 2;

/// Whether a status code is in the class this probe covers. Only the two the
/// guide names: a 4xx outside them keeps the retry table's answer.
pub fn probeableStatus(status: u16) bool {
    return status == 400 or status == 422;
}

/// Whether the endpoint a request went to is "a direct connection to the
/// Claude API", the one case the probe is documented NOT to apply to.
///
/// `base_url_override` is the endpoint override this run resolved for the
/// provider -- its configured base URL if the operator set one, else its
/// base-URL environment variable, in the precedence the adapter itself was
/// built with (`agent_history.providerBaseUrlOverride`); null or empty when
/// neither is set. It must be the resolved endpoint and not just the
/// environment variable, or this answers about a different request than the
/// one that was sent. Only the
/// Anthropic provider can reach the direct API at all; for every other
/// provider the endpoint is somebody else's, whatever it is set to. An
/// Anthropic run with no override lands on the adapter's own default, which
/// IS the direct API -- so an absent override has to answer "direct", not
/// "unknown", or the probe would arm itself on the default configuration.
pub fn directClaudeApi(provider_name: []const u8, base_url_override: ?[]const u8) bool {
    if (!std.mem.eql(u8, provider_name, "anthropic")) return false;
    const url = base_url_override orelse return true;
    if (url.len == 0) return true;
    return gateway_hints.directAnthropicEndpoint(url);
}

/// Whether both retries are armed for this run: not the direct Claude API, and
/// the operator has not switched them off.
pub fn enabled(provider_name: []const u8, base_url_override: ?[]const u8) bool {
    if (env.isTruthy(env.getenv(DISABLE_ENV))) return false;
    return !directClaudeApi(provider_name, base_url_override);
}

/// Whether the conversation this request carries holds a thinking block from
/// an earlier turn -- the fact that makes the second retry meaningful.
pub fn carriesEarlierThinking(messages: []const wire_protocol.Message) bool {
    for (messages) |message| {
        for (message.content) |block| {
            if (block == .thinking) return true;
        }
    }
    return false;
}

/// The same conversation with every thinking block removed, for the second
/// retry.
///
/// The copy is shallow: each retained `ContentBlock` is copied by value and
/// its strings keep borrowing from the caller's conversation, so the caller
/// must not free those while the result is in use. Both returned slices are
/// freshly allocated and belong to the caller.
///
/// A message whose content was nothing but thinking blocks is dropped rather
/// than sent with an empty `content` array, which the Messages API refuses --
/// a retry that trades one 400 for another is not a probe.
pub const Stripped = struct {
    messages: []wire_protocol.Message,
    blocks: []wire_protocol.ContentBlock,

    pub fn deinit(self: Stripped, allocator: std.mem.Allocator) void {
        allocator.free(self.messages);
        allocator.free(self.blocks);
    }
};

/// Returns null when there was nothing to remove, so the caller can tell "the
/// second retry would be byte-identical to the first" from "here it is".
pub fn stripEarlierThinking(
    allocator: std.mem.Allocator,
    messages: []const wire_protocol.Message,
) !?Stripped {
    var kept_blocks: usize = 0;
    var kept_messages: usize = 0;
    var dropped: usize = 0;
    for (messages) |message| {
        var mine: usize = 0;
        for (message.content) |block| {
            if (block != .thinking) mine += 1 else dropped += 1;
        }
        kept_blocks += mine;
        if (mine > 0) kept_messages += 1;
    }
    if (dropped == 0) return null;
    // Nothing but thinking in the whole conversation: an empty `messages`
    // array is refused too, so there is no body left to probe with. Same
    // answer as "nothing to remove" -- give up and let the rejection stand.
    if (kept_messages == 0) return null;

    const blocks = try allocator.alloc(wire_protocol.ContentBlock, kept_blocks);
    errdefer allocator.free(blocks);
    const out = try allocator.alloc(wire_protocol.Message, kept_messages);
    errdefer allocator.free(out);

    var block_at: usize = 0;
    var message_at: usize = 0;
    for (messages) |message| {
        const start = block_at;
        for (message.content) |block| {
            if (block == .thinking) continue;
            blocks[block_at] = block;
            block_at += 1;
        }
        if (block_at == start) continue;
        out[message_at] = .{ .role = message.role, .content = blocks[start..block_at] };
        message_at += 1;
    }

    return .{ .messages = out, .blocks = blocks };
}

const testing = std.testing;

test "probeableStatus covers exactly the two statuses the guide names" {
    try testing.expect(probeableStatus(400));
    try testing.expect(probeableStatus(422));
    // Everything else keeps the retry table's answer, including the other
    // 4xx classes that already have their own row there.
    for ([_]u16{ 401, 402, 403, 404, 408, 409, 413, 429, 500, 529 }) |status| {
        try testing.expect(!probeableStatus(status));
    }
}

test "directClaudeApi: the anthropic default and the real host are direct, a proxy is not" {
    // No override at all: the adapter's own default is the direct API, so this
    // must answer "direct" -- the arm that keeps the probe off the default
    // configuration, where the upstream's error bodies are the recognisable
    // ones.
    try testing.expect(directClaudeApi("anthropic", null));
    try testing.expect(directClaudeApi("anthropic", ""));
    try testing.expect(directClaudeApi("anthropic", "https://api.anthropic.com"));
    try testing.expect(directClaudeApi("anthropic", "https://api.anthropic.com/"));

    try testing.expect(!directClaudeApi("anthropic", "http://127.0.0.1:4010"));
    try testing.expect(!directClaudeApi("anthropic", "https://gateway.example/anthropic"));
    // Not the direct API however it is spelled: a cleartext hop to the real
    // host, and a userinfo authority that only looks like it.
    try testing.expect(!directClaudeApi("anthropic", "http://api.anthropic.com"));
    try testing.expect(!directClaudeApi("anthropic", "https://api.anthropic.com@proxy.example/"));

    // Another provider's endpoint is never the Claude API, default or not.
    try testing.expect(!directClaudeApi("openai", null));
    try testing.expect(!directClaudeApi("local", "http://127.0.0.1:11434"));
}

test "enabled: armed behind a gateway, off on the direct API, off under the switch" {
    try env.setOverride(DISABLE_ENV, "");
    defer env.clearOverrides();

    try testing.expect(enabled("anthropic", "http://127.0.0.1:4010"));
    try testing.expect(!enabled("anthropic", null));

    // The switch turns both retries off wherever the request was going.
    try env.setOverride(DISABLE_ENV, "1");
    try testing.expect(!enabled("anthropic", "http://127.0.0.1:4010"));
    try testing.expect(!enabled("anthropic", null));

    // Only an affirmative value is an instruction; `0` leaves the endpoint
    // default in charge, same reading every other switch in the tree gives.
    try env.setOverride(DISABLE_ENV, "0");
    try testing.expect(enabled("anthropic", "http://127.0.0.1:4010"));
}

test "carriesEarlierThinking sees a thinking block anywhere in the conversation" {
    const plain = [_]wire_protocol.Message{
        .{ .role = "user", .content = &.{.{ .text = .{ .text = "hi" } }} },
        .{ .role = "assistant", .content = &.{.{ .text = .{ .text = "hello" } }} },
    };
    try testing.expect(!carriesEarlierThinking(&plain));

    const with_thinking = [_]wire_protocol.Message{
        .{ .role = "user", .content = &.{.{ .text = .{ .text = "hi" } }} },
        .{ .role = "assistant", .content = &.{
            .{ .thinking = .{ .thinking = "pondering", .signature = "sig" } },
            .{ .text = .{ .text = "hello" } },
        } },
    };
    try testing.expect(carriesEarlierThinking(&with_thinking));
}

test "stripEarlierThinking removes the blocks and keeps everything else in order" {
    const messages = [_]wire_protocol.Message{
        .{ .role = "user", .content = &.{.{ .text = .{ .text = "hi" } }} },
        .{ .role = "assistant", .content = &.{
            .{ .thinking = .{ .thinking = "pondering", .signature = "sig" } },
            .{ .text = .{ .text = "running it" } },
            .{ .tool_use = .{ .id = "toolu_1", .name = "Bash", .input = "{}" } },
        } },
        .{ .role = "user", .content = &.{
            .{ .tool_result = .{ .tool_use_id = "toolu_1", .content = "ok", .is_error = false } },
        } },
    };

    const stripped = (try stripEarlierThinking(testing.allocator, &messages)).?;
    defer stripped.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 3), stripped.messages.len);
    try testing.expect(!carriesEarlierThinking(stripped.messages));
    try testing.expectEqual(@as(usize, 2), stripped.messages[1].content.len);
    try testing.expectEqualStrings("assistant", stripped.messages[1].role);
    try testing.expectEqualStrings("running it", stripped.messages[1].content[0].text.text);
    try testing.expectEqualStrings("toolu_1", stripped.messages[1].content[1].tool_use.id);
    // The answering tool_result still follows its tool_use, which is the one
    // pairing the API checks on the retried body.
    try testing.expectEqualStrings("toolu_1", stripped.messages[2].content[0].tool_result.tool_use_id);
}

test "stripEarlierThinking drops a message that was nothing but thinking" {
    // An empty `content` array is refused by the API, so the whole message
    // goes rather than the retry trading one 400 for another.
    const messages = [_]wire_protocol.Message{
        .{ .role = "user", .content = &.{.{ .text = .{ .text = "hi" } }} },
        .{ .role = "assistant", .content = &.{
            .{ .thinking = .{ .thinking = "only thinking", .signature = "sig" } },
        } },
        .{ .role = "user", .content = &.{.{ .text = .{ .text = "still there?" } }} },
    };

    const stripped = (try stripEarlierThinking(testing.allocator, &messages)).?;
    defer stripped.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), stripped.messages.len);
    try testing.expectEqualStrings("hi", stripped.messages[0].content[0].text.text);
    try testing.expectEqualStrings("still there?", stripped.messages[1].content[0].text.text);
}

test "stripEarlierThinking returns null when there is nothing to remove" {
    // The caller needs this to tell "the second retry would be byte-identical"
    // from "here is a different body", because replaying the identical request
    // a third time is the fault the retry table exists to prevent.
    const messages = [_]wire_protocol.Message{
        .{ .role = "user", .content = &.{.{ .text = .{ .text = "hi" } }} },
    };
    try testing.expect((try stripEarlierThinking(testing.allocator, &messages)) == null);
    try testing.expect((try stripEarlierThinking(testing.allocator, &.{})) == null);
}

test "stripEarlierThinking refuses to strip a conversation down to nothing" {
    // An empty `messages` array is as invalid as an empty `content` one, so a
    // conversation that is nothing but thinking has no probeable body left.
    // The caller reads the null as "give up", which is the fail-closed answer.
    const messages = [_]wire_protocol.Message{
        .{ .role = "assistant", .content = &.{
            .{ .thinking = .{ .thinking = "only thinking", .signature = "sig" } },
        } },
    };
    try testing.expect((try stripEarlierThinking(testing.allocator, &messages)) == null);
}
