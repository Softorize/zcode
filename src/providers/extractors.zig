const std = @import("std");
const std_io = @import("../core/std_io.zig");
const parse_helpers = @import("../core/parse_helpers.zig");
const json_text = @import("../core/json_text.zig");

pub const TokenUsage = struct {
    input_tokens: ?usize = null,
    output_tokens: ?usize = null,
    // Anthropic-specific cache accounting. Optional (null != 0) so providers
    // that omit these fields do not falsely report zero cache usage.
    cache_read_input_tokens: ?usize = null,
    cache_creation_input_tokens: ?usize = null,
    // Anthropic server_tool_use.web_search_requests count.
    web_search_requests: ?usize = null,
};

pub fn extractTokenUsage(allocator: std.mem.Allocator, response_json: []const u8) TokenUsage {
    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, response_json) catch return .{};
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return .{};

    // OpenAI/DeepSeek/Ollama-like usage object. Anthropic responses also use a
    // top-level `usage` object with `input_tokens`/`output_tokens`, so this
    // branch catches them via the fallbacks below; the cache/web-search fields
    // are Anthropic-only and stay null for the other providers (they omit them).
    if (root.object.get("usage")) |usage| {
        if (usage == .object) {
            var out: TokenUsage = .{};
            out.input_tokens = getIntField(usage.object, "prompt_tokens") orelse getIntField(usage.object, "input_tokens");
            out.output_tokens = getIntField(usage.object, "completion_tokens") orelse getIntField(usage.object, "output_tokens");
            extractAnthropicCacheFields(usage.object, &out);
            if (out.input_tokens != null or out.output_tokens != null) return out;
        }
    }

    // Anthropic usage object.
    if (root.object.get("usage")) |usage2| {
        if (usage2 == .object) {
            var out2: TokenUsage = .{};
            out2.input_tokens = getIntField(usage2.object, "input_tokens");
            out2.output_tokens = getIntField(usage2.object, "output_tokens");
            extractAnthropicCacheFields(usage2.object, &out2);
            if (out2.input_tokens != null or out2.output_tokens != null) return out2;
        }
    }

    // Gemini usage metadata.
    if (root.object.get("usageMetadata")) |usage_meta| {
        if (usage_meta == .object) {
            var out3: TokenUsage = .{};
            out3.input_tokens = getIntField(usage_meta.object, "promptTokenCount");
            out3.output_tokens = getIntField(usage_meta.object, "candidatesTokenCount") orelse getIntField(usage_meta.object, "responseTokenCount");
            if (out3.input_tokens != null or out3.output_tokens != null) return out3;
        }
    }

    // Ollama top-level counters.
    var out4: TokenUsage = .{};
    out4.input_tokens = getIntField(root.object, "prompt_eval_count");
    out4.output_tokens = getIntField(root.object, "eval_count");
    if (out4.input_tokens != null or out4.output_tokens != null) return out4;

    return .{};
}

/// Pull the authoritative token usage out of a RAW SSE / JSONL stream body.
///
/// Streaming providers report usage in frames, not in a single response object:
/// Anthropic puts the prompt-side counts (including the cache read/creation
/// split) on `message_start`'s nested `message.usage` and the final output count
/// on `message_delta`'s top-level `usage`; OpenAI-compatible servers with
/// `stream_options.include_usage` emit one trailing chunk with a top-level
/// `usage`. The interactive path used to have no access to any of it -- the raw
/// frames were discarded before it ran -- and fell back to a tokenizer
/// estimate, which made `/cost`, the context meter and the budget cap guesses.
///
/// Fields are merged by maximum across frames: every one of these counters is
/// monotonic within a single response (Anthropic's `message_start` reports
/// `output_tokens: 1` and `message_delta` the final total), so the max is the
/// final value and frame ordering does not matter. A counter no frame reported
/// stays null, so the caller can tell "provider sent no usage" from "zero".
pub fn extractSseTokenUsage(allocator: std.mem.Allocator, raw: []const u8) TokenUsage {
    var out: TokenUsage = .{};

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        // SSE frames are `data: {...}`; Ollama-style JSONL is a bare object.
        const data = if (std.mem.startsWith(u8, trimmed, "data:"))
            std.mem.trim(u8, trimmed["data:".len..], " \t")
        else
            trimmed;
        if (data.len == 0 or data[0] != '{') continue;
        // Cheap pre-filter: the vast majority of frames are text deltas.
        if (std.mem.indexOf(u8, data, "usage") == null) continue;

        _ = arena.reset(.retain_capacity);
        var parsed = parse_helpers.parseJsonBounded(std.json.Value, arena.allocator(), data) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const root = parsed.value.object;

        mergeUsageFrom(root, &out);
        // Anthropic `message_start` nests the real usage one level down.
        if (root.get("message")) |msg| {
            if (msg == .object) mergeUsageFrom(msg.object, &out);
        }
    }

    return out;
}

fn mergeUsageFrom(obj: std.json.ObjectMap, out: *TokenUsage) void {
    const usage = obj.get("usage") orelse return;
    if (usage != .object) return;
    var frame: TokenUsage = .{};
    frame.input_tokens = getIntField(usage.object, "prompt_tokens") orelse getIntField(usage.object, "input_tokens");
    frame.output_tokens = getIntField(usage.object, "completion_tokens") orelse getIntField(usage.object, "output_tokens");
    extractAnthropicCacheFields(usage.object, &frame);
    mergeMax(&out.input_tokens, frame.input_tokens);
    mergeMax(&out.output_tokens, frame.output_tokens);
    mergeMax(&out.cache_read_input_tokens, frame.cache_read_input_tokens);
    mergeMax(&out.cache_creation_input_tokens, frame.cache_creation_input_tokens);
    mergeMax(&out.web_search_requests, frame.web_search_requests);
}

fn mergeMax(dst: *?usize, src: ?usize) void {
    const v = src orelse return;
    dst.* = if (dst.*) |existing| @max(existing, v) else v;
}

/// Pull Anthropic cache-token and web-search counts out of a `usage` object.
/// `cache_read_input_tokens` / `cache_creation_input_tokens` sit directly on
/// the usage object; `web_search_requests` is nested under `server_tool_use`.
/// All three stay null when absent so non-Anthropic providers report null,
/// not a misleading zero. `getIntField` already guards negatives/overflow.
fn extractAnthropicCacheFields(obj: std.json.ObjectMap, out: *TokenUsage) void {
    out.cache_read_input_tokens = getIntField(obj, "cache_read_input_tokens");
    out.cache_creation_input_tokens = getIntField(obj, "cache_creation_input_tokens");
    if (obj.get("server_tool_use")) |stu| {
        if (stu == .object) {
            out.web_search_requests = getIntField(stu.object, "web_search_requests");
        }
    }
}

fn getIntField(obj: std.json.ObjectMap, key: []const u8) ?usize {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        // `std.math.cast` returns null on overflow. On 32-bit targets
        // a valid i64 JSON integer (e.g. a large token count) can
        // exceed usize=u32 and would otherwise panic on @intCast.
        .integer => |n| if (n < 0) null else std.math.cast(usize, n),
        .number_string => |s| std.fmt.parseInt(usize, s, 10) catch null,
        else => null,
    };
}

/// An Anthropic extended-thinking block, as it must be echoed back with the
/// `tool_result` that answers the same assistant turn. `signature` is the
/// provider's opaque attestation: the API wants the block returned "complete
/// and unmodified", so it is carried through verbatim and never synthesized.
/// Both fields are owned by the caller (free with `deinit`).
pub const ThinkingBlock = struct {
    thinking: []u8,
    signature: []u8,

    pub fn deinit(self: *ThinkingBlock, allocator: std.mem.Allocator) void {
        allocator.free(self.thinking);
        allocator.free(self.signature);
        self.* = undefined;
    }

    pub fn isEmpty(self: ThinkingBlock) bool {
        return self.thinking.len == 0;
    }
};

/// Pull the thinking block out of an Anthropic Messages response, in either
/// shape: the non-streaming `content[]` entry of type `thinking`, or the SSE
/// `thinking_delta` / `signature_delta` fragments that have to be concatenated
/// back together. Returns empty strings when the response carried no thinking,
/// which is the normal case for a model with extended thinking off.
pub fn extractAnthropicThinking(allocator: std.mem.Allocator, raw: []const u8) !ThinkingBlock {
    var text = std_io.StringBuilder.init(allocator);
    defer text.deinit();
    var signature = std_io.StringBuilder.init(allocator);
    defer signature.deinit();

    if (std.mem.indexOf(u8, raw, "data:") != null) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (!std.mem.startsWith(u8, trimmed, "data:")) continue;
            const data = std.mem.trim(u8, trimmed["data:".len..], " \t");
            if (data.len == 0 or data[0] != '{') continue;
            _ = arena.reset(.retain_capacity);
            var parsed = parse_helpers.parseJsonBounded(std.json.Value, arena.allocator(), data) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const delta = parsed.value.object.get("delta") orelse continue;
            if (delta != .object) continue;
            const dt = delta.object.get("type") orelse continue;
            if (dt != .string) continue;
            if (std.mem.eql(u8, dt.string, "thinking_delta")) {
                if (delta.object.get("thinking")) |t| {
                    if (t == .string) try text.writer().writeAll(t.string);
                }
            } else if (std.mem.eql(u8, dt.string, "signature_delta")) {
                if (delta.object.get("signature")) |s| {
                    if (s == .string) try signature.writer().writeAll(s.string);
                }
            }
        }
    } else {
        var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, raw) catch {
            return .{ .thinking = try allocator.dupe(u8, ""), .signature = try allocator.dupe(u8, "") };
        };
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("content")) |content| {
                if (content == .array) {
                    for (content.array.items) |entry| {
                        if (entry != .object) continue;
                        const typ = entry.object.get("type") orelse continue;
                        if (typ != .string or !std.mem.eql(u8, typ.string, "thinking")) continue;
                        if (entry.object.get("thinking")) |t| {
                            if (t == .string) try text.writer().writeAll(t.string);
                        }
                        if (entry.object.get("signature")) |s| {
                            if (s == .string) try signature.writer().writeAll(s.string);
                        }
                    }
                }
            }
        }
    }

    const owned_text = try text.toOwnedSlice();
    errdefer allocator.free(owned_text);
    const owned_sig = try signature.toOwnedSlice();
    return .{ .thinking = owned_text, .signature = owned_sig };
}

/// The reasoning text one `delta` or `message` object carries, under whichever
/// spelling the dialect in front of us uses, or null when it carries none.
///
/// `reasoning_content` is the OpenAI-compatible spelling (DeepSeek-R1,
/// kimi-k2.6, most vLLM builds). The bare `reasoning` is what OpenRouter and
/// some vLLM builds send instead, and its absence here was not cosmetic: the
/// agent loop reads `reasoning_text` to tell "the model returned literally
/// nothing" (auto-retry) apart from "the model reasoned but produced no
/// visible answer" (report it and stop). With the bare spelling unread, a
/// round that streamed `delta.reasoning` and then stopped on a tool-call stop
/// token with zero content looked like the former, so the loop ran its
/// empty-response retry cascade instead of the accurate diagnostic.
///
/// The first non-empty spelling wins rather than both being concatenated: a
/// gateway that mirrors one field into the other would otherwise make the
/// monologue appear twice.
fn reasoningTextOf(value: std.json.Value) ?[]const u8 {
    if (value != .object) return null;
    inline for (.{ "reasoning_content", "reasoning" }) |key| {
        if (value.object.get(key)) |field| {
            if (field == .string and field.string.len > 0) return field.string;
        }
    }
    return null;
}

/// Concatenate `delta.reasoning_content` / `delta.reasoning` (SSE) or the same
/// two spellings on `choices[0].message` / `message` (non-streaming) into a
/// single string. Returns an empty owned slice when no reasoning is present.
/// The agent loop reads this to tell apart "model returned literally nothing"
/// (auto-retry) from "model reasoned but produced no content" (don't
/// auto-retry). See `reasoningTextOf` for why both spellings are read.
pub fn extractReasoningText(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (std.mem.indexOf(u8, raw, "data:") != null) {
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (!std.mem.startsWith(u8, trimmed, "data:")) continue;
            const data = std.mem.trim(u8, trimmed["data:".len..], " \t");
            if (std.mem.eql(u8, data, "[DONE]") or data.len == 0 or data[0] != '{') continue;

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            var parsed = parse_helpers.parseJsonBounded(std.json.Value, arena.allocator(), data) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            if (parsed.value.object.get("choices")) |choices| {
                if (choices == .array and choices.array.items.len > 0 and choices.array.items[0] == .object) {
                    if (choices.array.items[0].object.get("delta")) |delta| {
                        if (reasoningTextOf(delta)) |rc| try out.writer().writeAll(rc);
                    }
                }
            }
        }
        return out.toOwnedSlice();
    }

    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, raw) catch return allocator.dupe(u8, "");
    defer parsed.deinit();
    if (parsed.value != .object) return allocator.dupe(u8, "");

    if (parsed.value.object.get("choices")) |choices| {
        if (choices == .array and choices.array.items.len > 0 and choices.array.items[0] == .object) {
            if (choices.array.items[0].object.get("message")) |m| {
                if (reasoningTextOf(m)) |rc| try out.writer().writeAll(rc);
            }
        }
    }
    if (parsed.value.object.get("message")) |m| {
        if (reasoningTextOf(m)) |rc| try out.writer().writeAll(rc);
    }
    return out.toOwnedSlice();
}

pub fn parseSseText(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, raw, "data:") == null) {
        return allocator.dupe(u8, raw);
    }

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    var saw_json_payload_without_text = false;

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "data:")) continue;
        const data = std.mem.trim(u8, trimmed["data:".len..], " \t");
        if (std.mem.eql(u8, data, "[DONE]") or data.len == 0) continue;

        if (extractStreamingTextPiece(allocator, data)) |piece| {
            defer allocator.free(piece);
            try out.writer().writeAll(piece);
        } else {
            // A mid-stream `event: error` frame means the generation failed;
            // it carries no text, so it used to fall into the
            // "json payload without extractable text" bucket below and vanish.
            // The turn then just ended short -- empty or truncated, with no
            // indication of failure -- and none of the retry / fallback stack
            // could react. Surface it as the typed error instead.
            if (sseErrorFrameError(allocator, data)) |stream_err| {
                std.log.warn("provider stream error frame ({s}): {s}", .{
                    @errorName(stream_err),
                    data[0..@min(data.len, 512)],
                });
                return stream_err;
            }
            if (looksLikeJsonPayload(data)) {
                saw_json_payload_without_text = true;
                continue;
            }
            try out.writer().writeAll(data);
        }
    }

    if (out.items().len == 0) {
        if (saw_json_payload_without_text) {
            // Caller can fall back to non-stream send() instead of printing raw JSON chunks.
            return allocator.dupe(u8, "");
        }
        return allocator.dupe(u8, raw);
    }
    return out.toOwnedSlice();
}

/// Upper bound on concurrent tool calls reassembled from one stream. The old
/// implementation had a fixed 16 slots and SILENTLY dropped call 17 and beyond,
/// so an over-eager parallel turn lost work with no trace. The list grows on
/// demand up to this bound, and going over it is logged rather than swallowed.
const MAX_STREAM_TOOL_CALLS: usize = 128;

/// One tool call being reassembled from stream frames.
const PendingToolCall = struct {
    /// The slot the STREAM assigned: OpenAI's `delta.tool_calls[].index`, or
    /// Anthropic's `content_block` `index`. `null` when a frame carried none,
    /// in which case arrival order is used as before.
    index: ?i64,
    name: []u8,
    /// The provider's tool-call id (`tool_call_id` / `tool_use.id`), or "" when
    /// the stream did not supply one. Carried so a correct tool-role reply can
    /// be built; the old code read only `name` and `arguments`.
    id: []u8,
    args: std_io.StringBuilder,
    /// Set when an argument append failed (OOM). A half-written `args` string
    /// is NOT safe to pass on: `parse_json.parseArgumentsField` falls back to
    /// treating unparseable args as a raw key=value blob, so a truncated call
    /// would be dispatched with silently wrong arguments. One failed slot
    /// therefore discards the whole batch -- the turn then looks like "no tool
    /// calls", which the agent loop already handles visibly.
    args_failed: bool,
};

/// Extract tool calls from raw SSE event data. Handles both:
/// - Anthropic: content_block_start(tool_use) + input_json_delta events
/// - OpenAI: delta.tool_calls with accumulated function.arguments
///
/// Returns a JSON array string like
/// `[{"name":"Read","id":"toolu_1","args":"{...}"}]`, or an empty string when
/// the stream carried no tool calls.
///
/// Slots are keyed on the index the stream supplies, NOT on arrival order.
/// OpenAI names a call only in its first chunk and then interleaves argument
/// fragments for indices 0, 1, 2...; appending every fragment to the
/// most-recently-named call (what this did before) concatenated index 0's later
/// fragments onto index 1, producing two malformed argument strings for any
/// turn with parallel tool calls. Anthropic blocks happen to arrive
/// sequentially, so they were unaffected in practice -- they are keyed by index
/// here too, rather than relying on that.
pub fn parseSseToolCalls(allocator: std.mem.Allocator, raw: []const u8) []u8 {
    var calls: std.ArrayList(PendingToolCall) = .empty;
    defer {
        for (calls.items) |*c| {
            allocator.free(c.name);
            allocator.free(c.id);
            c.args.deinit();
        }
        calls.deinit(allocator);
    }
    var over_cap = false;

    // Find (or create) the accumulator for a stream-supplied index. A null
    // index means "the frame did not say", which falls back to the most recent
    // slot for a delta and to a fresh slot for a start.
    const Slots = struct {
        fn find(list: *std.ArrayList(PendingToolCall), index: ?i64) ?*PendingToolCall {
            if (index) |want| {
                for (list.items) |*c| {
                    if (c.index != null and c.index.? == want) return c;
                }
                // A gateway that named the call in an index-less frame and then
                // indexed its argument fragments would otherwise lose every
                // fragment. Adopt the one un-indexed slot -- safe because a
                // stream with SEVERAL parallel calls always indexes them, so
                // this can only ever be the single-call case.
                if (list.items.len == 1 and list.items[0].index == null) {
                    list.items[0].index = want;
                    return &list.items[0];
                }
                return null;
            }
            if (list.items.len == 0) return null;
            return &list.items[list.items.len - 1];
        }
    };

    // Single arena for all JSON parsing -- previous version created one
    // per SSE line which was wasteful on streams with hundreds of lines.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "data:")) continue;
        const data = std.mem.trim(u8, trimmed["data:".len..], " \t");
        if (data.len == 0 or data[0] != '{') continue;

        // Reset arena each iteration to bound memory usage while
        // keeping a single init/deinit pair for the outer loop.
        _ = arena.reset(.retain_capacity);
        var parsed = parse_helpers.parseJsonBounded(std.json.Value, arena.allocator(), data) catch continue;
        defer parsed.deinit();
        const obj = if (parsed.value == .object) parsed.value.object else continue;

        const frame_index = getIntegerField(obj, "index");

        // Anthropic: content_block_start with tool_use
        if (obj.get("type")) |typ| {
            if (typ == .string and std.mem.eql(u8, typ.string, "content_block_start")) {
                if (obj.get("content_block")) |cb| {
                    if (cb == .object) {
                        if (cb.object.get("type")) |cbt| {
                            if (cbt == .string and std.mem.eql(u8, cbt.string, "tool_use")) {
                                if (cb.object.get("name")) |name_val| {
                                    if (name_val == .string) {
                                        const id_str: []const u8 = if (cb.object.get("id")) |iv|
                                            (if (iv == .string) iv.string else "")
                                        else
                                            "";
                                        if (!openSlot(allocator, &calls, frame_index, name_val.string, id_str)) {
                                            over_cap = true;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            // Anthropic: input_json_delta
            if (typ == .string and std.mem.eql(u8, typ.string, "content_block_delta")) {
                if (obj.get("delta")) |delta| {
                    if (delta == .object) {
                        if (delta.object.get("type")) |dt| {
                            if (dt == .string and std.mem.eql(u8, dt.string, "input_json_delta")) {
                                if (delta.object.get("partial_json")) |pj| {
                                    if (pj == .string) {
                                        if (Slots.find(&calls, frame_index)) |slot| {
                                            slot.args.appendSlice(pj.string) catch {
                                                slot.args_failed = true;
                                            };
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // OpenAI: delta.tool_calls
        if (obj.get("choices")) |choices| {
            if (choices == .array and choices.array.items.len > 0) {
                const first = choices.array.items[0];
                if (first == .object) {
                    if (first.object.get("delta")) |delta| {
                        if (delta == .object) {
                            if (delta.object.get("tool_calls")) |tc| {
                                if (tc == .array) {
                                    for (tc.array.items) |tc_item| {
                                        if (tc_item != .object) continue;
                                        // Per-entry index, not the frame's: one
                                        // chunk can carry fragments for several
                                        // parallel calls at once.
                                        const item_index = getIntegerField(tc_item.object, "index") orelse frame_index;
                                        const item_id: []const u8 = if (tc_item.object.get("id")) |iv|
                                            (if (iv == .string) iv.string else "")
                                        else
                                            "";
                                        if (tc_item.object.get("function")) |func| {
                                            if (func == .object) {
                                                if (func.object.get("name")) |name_val| {
                                                    if (name_val == .string and name_val.string.len > 0) {
                                                        if (!openSlot(allocator, &calls, item_index, name_val.string, item_id)) {
                                                            over_cap = true;
                                                        }
                                                    }
                                                }
                                                if (func.object.get("arguments")) |args_val| {
                                                    if (args_val == .string) {
                                                        if (Slots.find(&calls, item_index)) |slot| {
                                                            slot.args.appendSlice(args_val.string) catch {
                                                                slot.args_failed = true;
                                                            };
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (over_cap) {
        std.log.warn("provider stream carried more than {d} tool calls; the extras were dropped", .{MAX_STREAM_TOOL_CALLS});
    }
    if (calls.items.len == 0) return parseJsonlToolCalls(allocator, raw);
    for (calls.items) |c| {
        if (c.args_failed) {
            // Fail closed: see PendingToolCall.args_failed.
            std.log.warn("tool-call argument reassembly ran out of memory; dropping this turn's tool calls rather than dispatching truncated arguments", .{});
            return allocator.dupe(u8, "") catch "";
        }
        // Same rule, for the far likelier cause: the stream stopped partway
        // through an `input_json_delta` / `function.arguments` run, so the
        // accumulator holds a PREFIX of the argument object. `args_failed`
        // covered only OOM, so such a slot was emitted and the dispatcher's
        // raw-blob fallback took it from there -- a call whose arguments the
        // model never finished must never get that far.
        if (!argsAreComplete(allocator, c.args.items())) {
            std.log.warn("tool call '{s}' has an unfinished argument object ({d} bytes); dropping this turn's tool calls rather than dispatching it", .{ c.name, c.args.items().len });
            return allocator.dupe(u8, "") catch "";
        }
    }

    // Build the tool_calls JSON array
    var out = std_io.StringBuilder.init(allocator);
    out.writer().writeByte('[') catch return allocator.dupe(u8, "") catch "";
    for (calls.items, 0..) |c, i| {
        if (i > 0) out.writer().writeAll(",") catch {};
        out.writer().writeAll("{\"name\":\"") catch {};
        writeJsonEscapedString(&out, c.name);
        if (c.id.len > 0) {
            out.writer().writeAll("\",\"id\":\"") catch {};
            writeJsonEscapedString(&out, c.id);
        }
        out.writer().writeAll("\",\"args\":\"") catch {};
        writeJsonEscapedString(&out, c.args.items());
        out.writer().writeAll("\"}") catch {};
    }
    out.writer().writeByte(']') catch {};
    return out.toOwnedSlice() catch allocator.dupe(u8, "") catch "";
}

/// Tool calls from a streamed body that is NOT server-sent events: one bare
/// JSON object per line, which is what Ollama's `/api/chat` writes when
/// `"stream": true`.
///
/// Such a stream delivers a native function call WHOLE inside one line
/// (`{"message":{"role":"assistant","tool_calls":[{"function":{...}}]}}`)
/// rather than as the argument fragments `parseSseToolCalls` reassembles, and
/// that function's loop skips every line without a `data:` prefix -- so a
/// streamed local turn dropped every native tool call it made. That is why
/// the local adapter's streaming path used to inline its tool schemas into
/// the system prompt as prose instead of sending a `tools` array at all.
///
/// Delegates each candidate line to `extractNativeToolCalls`, so the emitted
/// shape is byte-for-byte what the same provider's non-streaming reply
/// produces. Only reached when the SSE reassembly found nothing, so an SSE
/// provider's frames never go near it.
fn parseJsonlToolCalls(allocator: std.mem.Allocator, raw: []const u8) []u8 {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        // A JSON object, and not an SSE frame: those were handled by the caller.
        if (trimmed.len == 0 or trimmed[0] != '{') continue;
        const found = extractNativeToolCalls(allocator, trimmed);
        if (found.len == 0) continue;
        defer allocator.free(found);
        // `extractNativeToolCalls` returns `[]const u8`; this function owns a
        // mutable slice like every other return path here.
        return allocator.dupe(u8, found) catch "";
    }
    return allocator.dupe(u8, "") catch "";
}

/// Did the stream finish this slot's argument text? An empty accumulation is
/// the legitimate no-argument case (providers really do open a `tool_use` block
/// and send no `input_json_delta` at all), so only a non-empty one has to parse
/// as a whole JSON value. Bounded parse, because the bytes are model-supplied.
fn argsAreComplete(allocator: std.mem.Allocator, args: []const u8) bool {
    const trimmed = std.mem.trim(u8, args, " \t\r\n");
    if (trimmed.len == 0) return true;
    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, trimmed) catch return false;
    parsed.deinit();
    return true;
}

/// Start (or complete) the slot for `index`. A slot already opened at that
/// index keeps its accumulated arguments and only fills in a name/id it did not
/// have -- OpenAI can send the id in one chunk and the name in the next.
/// Returns false only when the per-stream cap is already full.
fn openSlot(
    allocator: std.mem.Allocator,
    calls: *std.ArrayList(PendingToolCall),
    index: ?i64,
    name: []const u8,
    id: []const u8,
) bool {
    if (index) |want| {
        for (calls.items) |*c| {
            if (c.index != null and c.index.? == want) {
                if (c.name.len == 0 and name.len > 0) {
                    c.name = allocator.dupe(u8, name) catch c.name;
                }
                if (c.id.len == 0 and id.len > 0) {
                    c.id = allocator.dupe(u8, id) catch c.id;
                }
                return true;
            }
        }
        // Deliberately NO "adopt the un-indexed slot" here, unlike
        // Slots.find: a frame carrying a NAME is a new call, so merging it
        // into an existing slot would silently lose one of two distinct tool
        // calls. An extra slot at worst produces one call with empty
        // arguments, which the dispatcher rejects visibly.
    }
    if (calls.items.len >= MAX_STREAM_TOOL_CALLS) return false;
    const name_owned = allocator.dupe(u8, name) catch return true;
    const id_owned = allocator.dupe(u8, id) catch {
        allocator.free(name_owned);
        return true;
    };
    calls.append(allocator, .{
        .index = index,
        .name = name_owned,
        .id = id_owned,
        .args = std_io.StringBuilder.init(allocator),
        .args_failed = false,
    }) catch {
        allocator.free(name_owned);
        allocator.free(id_owned);
    };
    return true;
}

fn getIntegerField(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// Classify one SSE `data:` payload as a provider error frame, returning the
/// typed error it maps to (or null when the payload is not an error frame).
///
/// Anthropic can abort a stream at any point with
///   event: error
///   data: {"type":"error","error":{"type":"overloaded_error","message":"..."}}
/// and OpenAI-compatible gateways emit a bare `{"error":{...}}` frame for the
/// same situation. Both arrive with HTTP 200 already on the wire, so the status
/// check cannot catch them -- this is the only place the failure is visible.
///
/// The mapping targets the errors the retry stack already understands, so a
/// mid-stream overload behaves exactly like a 529 (retry, then fallback_model)
/// and a mid-stream rate limit exactly like a 429. Anything unrecognized
/// becomes `error.StreamErrorEvent`: not retriable, but at least reported.
///
/// Pre-filters on the literal `"error"` before parsing, so the ordinary frames
/// that dominate a stream cost one substring scan and no allocation.
pub fn sseErrorFrameError(allocator: std.mem.Allocator, data: []const u8) ?anyerror {
    if (data.len == 0 or data[0] != '{') return null;
    if (std.mem.indexOf(u8, data, "\"error\"") == null) return null;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var parsed = parse_helpers.parseJsonBounded(std.json.Value, arena.allocator(), data) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;

    // Anthropic: {"type":"error","error":{"type":"overloaded_error",...}}.
    // Require either the top-level type marker or a populated `error` field, so
    // a frame that merely carries `"error":null` (how some gateways mark
    // success) is not mistaken for a failure.
    const err_field = root.get("error");
    const err_obj: ?std.json.ObjectMap = if (err_field) |e|
        (if (e == .object) e.object else null)
    else
        null;
    const has_error_payload = err_obj != null or
        (if (err_field) |e| e == .string and e.string.len > 0 else false);
    const typed_error_frame = if (root.get("type")) |t|
        t == .string and std.mem.eql(u8, t.string, "error")
    else
        false;
    if (!has_error_payload and !typed_error_frame) return null;

    const err_type: []const u8 = if (err_obj) |o| blk: {
        // Anthropic uses `error.type`; OpenAI-style gateways use `error.code`.
        if (o.get("type")) |t| {
            if (t == .string) break :blk t.string;
        }
        if (o.get("code")) |c| {
            if (c == .string) break :blk c.string;
        }
        break :blk "";
    } else "";

    return mapSseErrorType(err_type);
}

fn mapSseErrorType(err_type: []const u8) anyerror {
    if (std.mem.eql(u8, err_type, "overloaded_error")) return error.ServerOverloaded;
    if (std.mem.eql(u8, err_type, "rate_limit_error") or
        std.mem.eql(u8, err_type, "rate_limit_exceeded")) return error.RateLimited;
    if (std.mem.eql(u8, err_type, "authentication_error") or
        std.mem.eql(u8, err_type, "permission_error")) return error.AuthenticationFailed;
    // `api_error` / `timeout_error` are Anthropic's transient server-side
    // classes; HttpTransport is the retriable bucket in shouldRetryHttpError.
    if (std.mem.eql(u8, err_type, "api_error") or
        std.mem.eql(u8, err_type, "timeout_error")) return error.HttpTransport;
    return error.StreamErrorEvent;
}

fn looksLikeJsonPayload(data: []const u8) bool {
    const trimmed = std.mem.trim(u8, data, " \t\r\n");
    if (trimmed.len == 0) return false;
    return trimmed[0] == '{' or trimmed[0] == '[';
}

pub fn extractStreamingTextPiece(allocator: std.mem.Allocator, data: []const u8) ?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var parsed = parse_helpers.parseJsonBounded(std.json.Value, arena.allocator(), data) catch return null;
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return null;

    if (root.object.get("choices")) |choices| {
        if (choices == .array and choices.array.items.len > 0 and choices.array.items[0] == .object) {
            const first = choices.array.items[0].object;
            if (first.get("delta")) |delta| {
                if (delta == .object) {
                    if (delta.object.get("content")) |c| {
                        if (c == .string) return allocator.dupe(u8, c.string) catch null;
                    }
                    // delta.reasoning_content / delta.reasoning (kimi-k2.6,
                    // DeepSeek-R1, Qwen3-thinking) is intentionally NOT
                    // surfaced.
                    // Surfacing it spams the transcript with the
                    // model's internal monologue. The non-streaming
                    // extractor (extractOpenAI below) still falls
                    // back to reasoning_content when content is
                    // genuinely empty so a pure-reasoning turn isn't
                    // lost.
                }
            }
        }
    }

    if (root.object.get("type")) |t| {
        if (t == .string and std.mem.eql(u8, t.string, "content_block_delta")) {
            if (root.object.get("delta")) |delta| {
                if (delta == .object) {
                    if (delta.object.get("text")) |txt| {
                        if (txt == .string) return allocator.dupe(u8, txt.string) catch null;
                    }
                }
            }
        }
    }

    if (root.object.get("message")) |m| {
        if (m == .object) {
            if (m.object.get("content")) |c| {
                if (c == .string and c.string.len > 0) return allocator.dupe(u8, c.string) catch null;
            }
            // Fall back to thinking / reasoning_content fields so that
            // reasoning-mode models (Qwen3, DeepSeek-R1, abliterated
            // variants) show their output instead of rendering nothing
            // while the user waits. Without this, a model that emits
            // only thinking tokens produced an empty stream and the
            // spinner stuck on "thinking" with no visible output.
            if (m.object.get("thinking")) |t| {
                if (t == .string and t.string.len > 0) return allocator.dupe(u8, t.string) catch null;
            }
            if (reasoningTextOf(m)) |rc| return allocator.dupe(u8, rc) catch null;
        }
    }

    return null;
}

pub fn extractFirstText(allocator: std.mem.Allocator, response_json: []const u8) ![]u8 {
    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, response_json) catch {
        return allocator.dupe(u8, response_json);
    };
    defer parsed.deinit();

    const root = parsed.value;

    if (root == .object) {
        if (extractOpenAI(root.object)) |text| {
            return allocator.dupe(u8, text);
        }
        if (extractAnthropic(allocator, root.object)) |text| {
            return text;
        }
        // Anthropic responses with only tool_use blocks (no text blocks)
        // have a content array but extractAnthropic returns null because
        // collectTextFields finds no "text" entries. Without this guard,
        // the raw JSON would be returned as the "text" and displayed to
        // the user. Return empty string so the agent runtime treats it
        // as a tool-only turn.
        if (isAnthropicResponse(root.object)) {
            return allocator.dupe(u8, "");
        }
        if (extractGemini(allocator, root.object)) |text| {
            return text;
        }
        if (extractOllama(root.object)) |text| {
            return allocator.dupe(u8, text);
        }
    }

    return allocator.dupe(u8, response_json);
}

fn extractOpenAI(obj: std.json.ObjectMap) ?[]const u8 {
    const choices = obj.get("choices") orelse return null;
    if (choices != .array or choices.array.items.len == 0) return null;

    const first = choices.array.items[0];
    if (first != .object) return null;

    const message = first.object.get("message") orelse return null;
    if (message != .object) return null;

    if (message.object.get("content")) |content| {
        if (content == .string and content.string.len > 0) {
            return content.string;
        }
        // A few gateways answer with the content-parts array shape
        // (`[{"type":"text","text":"..."}]`) rather than a bare string.
        // Take the first text part; a multi-part text answer from a chat
        // completion is not something these servers emit, and the
        // alternative here is reporting no answer at all.
        if (content == .array) {
            for (content.array.items) |part| {
                if (part != .object) continue;
                const text = part.object.get("text") orelse continue;
                if (text == .string and text.string.len > 0) return text.string;
            }
        }
    }
    if (reasoningTextOf(message)) |reasoning| return reasoning;

    // Everything below here is "a well-formed chat completion whose
    // message carries no text". That is an empty answer, and the only
    // correct extraction is the empty string.
    //
    // Returning null instead sent the caller on to the Anthropic, Gemini
    // and Ollama extractors, none of which match, and out the far end of
    // `extractFirstText`, which dupes the WHOLE RESPONSE BODY as the
    // answer. So a reply like
    //   {"choices":[{"message":{"role":"assistant","content":""},
    //    "finish_reason":"stop"}],"usage":{...}}
    // -- which an OpenAI-compatible server produces readily, e.g. when a
    // reasoning model spends its entire max_tokens budget before
    // emitting content -- was rendered to the user as a page of JSON,
    // and the retry-on-empty logic never saw an empty response to retry.
    //
    // A tool-only turn (`tool_calls` with no content) used to be special
    // cased here to return "" for exactly this reason. It no longer
    // needs to be: it is the same case.
    return "";
}

fn extractAnthropic(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ?[]u8 {
    const content = obj.get("content") orelse return null;
    if (content != .array or content.array.items.len == 0) return null;
    return collectTextFields(allocator, content.array.items, "text");
}

/// Returns true if the response looks like an Anthropic Messages API
/// envelope (has "type":"message" and a "content" array). Used to
/// distinguish tool-only Anthropic responses from unknown formats
/// so we return "" instead of dumping the raw JSON.
fn isAnthropicResponse(obj: std.json.ObjectMap) bool {
    if (obj.get("type")) |typ| {
        if (typ == .string and std.mem.eql(u8, typ.string, "message")) return true;
    }
    // Also match if there's a content array with tool_use entries
    if (obj.get("content")) |content| {
        if (content == .array) return true;
    }
    return false;
}

fn extractGemini(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ?[]u8 {
    const candidates = obj.get("candidates") orelse return null;
    if (candidates != .array or candidates.array.items.len == 0) return null;

    const first_candidate = candidates.array.items[0];
    if (first_candidate != .object) return null;

    const content = first_candidate.object.get("content") orelse return null;
    if (content != .object) return null;

    const parts = content.object.get("parts") orelse return null;
    if (parts != .array or parts.array.items.len == 0) return null;
    return collectTextFields(allocator, parts.array.items, "text");
}

fn extractOllama(obj: std.json.ObjectMap) ?[]const u8 {
    const message = obj.get("message") orelse return null;
    if (message != .object) return null;

    const content = message.object.get("content") orelse return null;
    if (content != .string) return null;

    return content.string;
}

fn collectTextFields(allocator: std.mem.Allocator, items: []const std.json.Value, field: []const u8) ?[]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    for (items) |item| {
        if (item != .object) continue;
        const text = item.object.get(field) orelse continue;
        if (text != .string or text.string.len == 0) continue;
        out.appendSlice(text.string) catch return null;
    }

    if (out.items().len == 0) {
        out.deinit();
        return null;
    }

    return out.toOwnedSlice() catch null;
}

/// Build zcode's canonical `[{"name","args"},...]` tool-calls array
/// from an Anthropic-style content[] slice. Each `tool_use` entry
/// becomes one output object; the `input` field is stringified so
/// it matches zcode's existing "args is a JSON-string" contract.
/// Non-tool_use entries (plain text blocks, thinking blocks) are
/// skipped.
fn extractAnthropicToolUse(allocator: std.mem.Allocator, items: []const std.json.Value) []const u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    out.writer().writeByte('[') catch {
        out.deinit();
        return "";
    };

    var count: usize = 0;
    for (items) |entry| {
        if (entry != .object) continue;
        const typ = entry.object.get("type") orelse continue;
        if (typ != .string or !std.mem.eql(u8, typ.string, "tool_use")) continue;
        const name_val = entry.object.get("name") orelse continue;
        if (name_val != .string) continue;

        if (count > 0) out.writer().writeAll(",") catch continue;
        out.writer().writeAll("{\"name\":\"") catch continue;
        writeJsonEscapedString(&out, name_val.string);
        // The model's own tool_use id. Dropping it (which this did) is what
        // left the follow-up request unable to pair a `tool_result` to the
        // call it answers -- the Messages API matches them by this string, so
        // a locally minted substitute answers nothing. Mirrors the shape
        // `parseSseToolCalls` already documents for the streaming path.
        if (entry.object.get("id")) |id_val| {
            if (id_val == .string and id_val.string.len > 0) {
                out.writer().writeAll("\",\"id\":\"") catch continue;
                writeJsonEscapedString(&out, id_val.string);
            }
        }
        out.writer().writeAll("\",\"args\":\"") catch continue;

        if (entry.object.get("input")) |input| {
            // Anthropic's input is an object; serialize it to a JSON
            // string and then escape that string for embedding inside
            // a JSON string field (matches the Ollama code path).
            var obj_buf = std_io.StringBuilder.init(allocator);
            defer obj_buf.deinit();
            obj_buf.writer().print("{f}", .{std.json.fmt(input, .{})}) catch continue;
            writeJsonEscapedString(&out, obj_buf.items());
        } else {
            out.writer().writeAll("{}") catch continue;
        }

        out.writer().writeAll("\"}") catch continue;
        count += 1;
    }

    out.writer().writeByte(']') catch {
        out.deinit();
        return "";
    };
    if (count == 0) {
        out.deinit();
        return "";
    }
    return out.toOwnedSlice() catch "";
}

pub fn extractNativeToolCalls(allocator: std.mem.Allocator, response_json: []const u8) []const u8 {
    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, response_json) catch return "";
    defer parsed.deinit();

    if (parsed.value != .object) return "";

    // Anthropic's tool_use format is top-level content[] with entries of
    // type "tool_use" that carry `name` and `input` (object). Detect it
    // first because the presence of a top-level content array is a
    // strong signal -- OpenAI and Ollama don't produce one at the root.
    if (parsed.value.object.get("content")) |content| {
        if (content == .array and content.array.items.len > 0) {
            // Only treat this as Anthropic if we see at least one tool_use entry.
            var has_tool_use = false;
            for (content.array.items) |entry| {
                if (entry != .object) continue;
                const typ = entry.object.get("type") orelse continue;
                if (typ != .string) continue;
                if (std.mem.eql(u8, typ.string, "tool_use")) {
                    has_tool_use = true;
                    break;
                }
            }
            if (has_tool_use) {
                return extractAnthropicToolUse(allocator, content.array.items);
            }
        }
    }

    // Try OpenAI format: choices[0].message.tool_calls
    // Then Ollama format: message.tool_calls
    const tool_calls = blk: {
        if (parsed.value.object.get("choices")) |choices| {
            if (choices == .array and choices.array.items.len > 0) {
                const first = choices.array.items[0];
                if (first == .object) {
                    if (first.object.get("message")) |msg| {
                        if (msg == .object) {
                            if (msg.object.get("tool_calls")) |tc| break :blk tc;
                        }
                    }
                }
            }
        }
        // Ollama format: message.tool_calls at top level.
        if (parsed.value.object.get("message")) |msg| {
            if (msg == .object) {
                if (msg.object.get("tool_calls")) |tc| break :blk tc;
            }
        }
        return "";
    };
    if (tool_calls != .array or tool_calls.array.items.len == 0) return "";

    // Build a simplified tool_calls JSON array: [{"name":"...","args":"..."},...]
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    out.writer().writeByte('[') catch {
        out.deinit();
        return "";
    };

    var count: usize = 0;
    for (tool_calls.array.items) |tc| {
        if (tc != .object) continue;
        const func = tc.object.get("function") orelse continue;
        if (func != .object) continue;
        const name_val = func.object.get("name") orelse continue;
        if (name_val != .string) continue;
        const args_val = func.object.get("arguments") orelse continue;

        // Build each entry in a scratch buffer so a partial write failure
        // cannot leave `out` in a malformed state (e.g. trailing comma without
        // a following object). Only append to `out` once the entry is complete.
        var entry = std_io.StringBuilder.init(allocator);
        defer entry.deinit();

        entry.writer().writeAll("{\"name\":\"") catch continue;
        writeJsonEscapedString(&entry, name_val.string);
        entry.writer().writeAll("\",\"args\":") catch continue;
        // args may be a JSON string (OpenAI) or a JSON object (Ollama).
        if (args_val == .string) {
            entry.writer().writeByte('"') catch continue;
            writeJsonEscapedString(&entry, args_val.string);
            entry.writer().writeByte('"') catch continue;
        } else if (args_val == .object) {
            // Ollama returns arguments as a JSON object -- serialize it to a string.
            entry.writer().writeByte('"') catch continue;
            var obj_buf = std_io.StringBuilder.init(allocator);
            defer obj_buf.deinit();
            obj_buf.writer().print("{f}", .{std.json.fmt(args_val, .{})}) catch continue;
            writeJsonEscapedString(&entry, obj_buf.items());
            entry.writer().writeByte('"') catch continue;
        } else {
            entry.writer().writeAll("\"{}\"") catch continue;
        }
        entry.writer().writeByte('}') catch continue;

        if (count > 0) out.writer().writeAll(",") catch continue;
        out.writer().writeAll(entry.items()) catch continue;
        count += 1;
    }

    out.writer().writeByte(']') catch {
        out.deinit();
        return "";
    };
    if (count == 0) {
        out.deinit();
        return "";
    }
    return out.toOwnedSlice() catch "";
}

/// RFC 8259 requires every code point below 0x20 to be escaped, and §8.1
/// requires the document to be valid UTF-8. Both rules were broken here
/// before `core/json_text.zig` existed, and both broke the same two
/// consumers:
///
///   * The internal `tool_calls_json` array this file builds from the MODEL'S
///     OWN tool-call arguments, which can carry any byte. A single 0x0c made
///     `core/parse_json.zig` reject the array, and the tool call was then
///     silently dropped -- the turn looked like an empty or garbled response
///     with no error anywhere.
///   * The request bodies `providers/common.zig` writes through this function
///     (the structured-output schema name/description and `tool_choice`),
///     where a byte that is not part of a valid UTF-8 scalar is an invalid
///     request body a strict server answers with HTTP 400.
///
/// So this is now one thin wrapper over the shared encoder: control bytes
/// escaped, invalid UTF-8 replaced visibly with U+FFFD, everything else
/// untouched. Error-swallowing is the long-standing contract of this helper
/// (it writes into a caller-owned `StringBuilder` and its callers have no
/// error path), so it is kept.
pub fn writeJsonEscapedString(out: *std_io.StringBuilder, s: []const u8) void {
    json_text.writeChars(out.writer(), s) catch return;
}

/// One inbound HTTP response header. Names are lowercased on parse (HTTP
/// headers are case-insensitive; the reference uses `Headers.get`, which
/// lowercases). When produced by `parseCurlHeaderDump`, both `name` and
/// `value` are heap-allocated copies (self-owned) so the pair outlives the
/// raw dump buffer; free the whole slice with `freeHeaderDump`. Test fixtures
/// that construct `HeaderPair` from string literals own nothing.
pub const HeaderPair = struct {
    name: []const u8,
    value: []const u8,
};

pub const CurlResponseWithStatus = struct {
    body: []const u8,
    status_code: u16,
    /// Parsed response headers. Defaults to empty so existing callers that
    /// build this struct without header data keep compiling unchanged.
    headers: []const HeaderPair = &.{},
};

pub fn parseCurlResponseWithStatus(raw: []const u8, marker: []const u8) ?CurlResponseWithStatus {
    const marker_idx = std.mem.lastIndexOf(u8, raw, marker) orelse return null;
    const status_slice = std.mem.trim(u8, raw[marker_idx + marker.len ..], " \t\r\n");
    if (status_slice.len == 0) return null;

    const status_code = std.fmt.parseInt(u16, status_slice, 10) catch return null;
    return .{
        .body = raw[0..marker_idx],
        .status_code = status_code,
    };
}

// Bound the number of headers parsed and the length of each value so a
// hostile server cannot blow up memory via a giant or repetitive dump.
const MAX_HEADERS = 200;
const MAX_VALUE_LEN = 8 * 1024;

/// Parse the output of curl's `-D <file>` (dump-header) into a list of
/// `HeaderPair`. The dump is the raw response status line plus `Name: Value`
/// lines, terminated by a blank line. With `-L` (follow redirects) curl emits
/// one such block per response in the redirect chain; we return only the LAST
/// block's headers (the final response the body belongs to).
///
/// Header names are lowercased. Both name and value are heap-allocated copies,
/// so the returned pairs are self-owned and outlive `raw`. Free the whole slice
/// with `freeHeaderDump`.
///
/// A malformed dump (no blank-line terminator, truncated mid-line) yields a
/// best-effort partial slice rather than an error.
pub fn parseCurlHeaderDump(allocator: std.mem.Allocator, raw: []const u8) ![]HeaderPair {
    var pairs: std.ArrayList(HeaderPair) = .empty;
    errdefer freeHeaderDump(allocator, pairs.toOwnedSlice(allocator) catch &.{});

    var line_iter = std.mem.splitScalar(u8, raw, '\n');
    while (line_iter.next()) |raw_line| {
        // Tolerate CRLF: strip a trailing CR left by the \n split.
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        if (line.len == 0) continue; // blank line: block separator, ignore.

        // A status line ("HTTP/1.1 200 OK", "HTTP/2 301") starts a NEW block.
        // Reset so headers from an earlier redirect block are discarded; we
        // only keep the headers that follow the LAST status line (the final
        // response with `-L`). Do NOT reset on the blank line that terminates
        // a block, or the final block's headers would be wiped.
        if (std.mem.startsWith(u8, line, "HTTP/")) {
            freeBlock(allocator, &pairs);
            continue;
        }

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue; // not a header line
        const name_raw = std.mem.trim(u8, line[0..colon], " \t");
        if (name_raw.len == 0) continue;
        const value_raw = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (pairs.items.len >= MAX_HEADERS) continue;

        // Names are small: dupe + lowercase. Values are capped in length to
        // bound memory against a hostile server, then duped so the pair is
        // self-owned (the raw dump buffer is freed by the caller right after).
        const name_lower = try std.ascii.allocLowerString(allocator, name_raw);
        errdefer allocator.free(name_lower);
        const value_src = if (value_raw.len > MAX_VALUE_LEN) value_raw[0..MAX_VALUE_LEN] else value_raw;
        const value = try allocator.dupe(u8, value_src);
        errdefer allocator.free(value);

        try pairs.append(allocator, .{ .name = name_lower, .value = value });
    }

    return pairs.toOwnedSlice(allocator);
}

/// Free the pairs accumulated for the prior block (called when a new `HTTP/`
/// status line is seen) and reset the list, retaining capacity.
fn freeBlock(allocator: std.mem.Allocator, pairs: *std.ArrayList(HeaderPair)) void {
    for (pairs.items) |h| {
        allocator.free(h.name);
        allocator.free(h.value);
    }
    pairs.clearRetainingCapacity();
}

/// Free a header slice returned by `parseCurlHeaderDump`. Both the name and
/// value strings were heap-allocated. Do NOT call this on `HeaderPair`s built
/// from string literals (e.g. test fixtures).
pub fn freeHeaderDump(allocator: std.mem.Allocator, headers: []const HeaderPair) void {
    for (headers) |h| {
        allocator.free(h.name);
        allocator.free(h.value);
    }
    allocator.free(headers);
}

/// Find a header by its lowercased name. `name_lowercased` must already be
/// lowercase; the stored names are lowercased on parse. Returns the first
/// matching value, or null.
pub fn findHeader(headers: []const HeaderPair, name_lowercased: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (std.mem.eql(u8, h.name, name_lowercased)) return h.value;
    }
    return null;
}

// --- Tests ---

const testing = std.testing;

test "parseSseText parses OpenAI and DeepSeek style deltas" {
    const allocator = testing.allocator;
    const raw =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n" ++
        "data: [DONE]\n";

    const parsed = try parseSseText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("Hello", parsed);
}

test "parseSseText parses Anthropic content delta" {
    const allocator = testing.allocator;
    const raw =
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"Hi\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\" there\"}}\n";

    const parsed = try parseSseText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("Hi there", parsed);
}

test "parseSseText returns empty for json payloads without extractable text" {
    const allocator = testing.allocator;
    const raw =
        "data: {\"foo\":\"bar\"}\n" ++
        "data: {\"baz\":1}\n";

    const parsed = try parseSseText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("", parsed);
}

test "parseSseToolCalls recovers a native tool call from Ollama JSONL frames" {
    // Ollama's streaming transport is not SSE: one bare JSON object per line,
    // with a native function call delivered whole inside one of them. Every
    // line was skipped by the `data:`-only loop, so a streamed local turn
    // dropped the tool call entirely -- which is why the local adapter's
    // streaming path used to describe its tools in prose instead of sending
    // them.
    const allocator = testing.allocator;
    const raw =
        "{\"model\":\"qwen\",\"message\":{\"role\":\"assistant\",\"content\":\"\"},\"done\":false}\n" ++
        "{\"model\":\"qwen\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":" ++
        "[{\"function\":{\"name\":\"Read\",\"arguments\":{\"file_path\":\"/tmp/a.zig\"}}}]},\"done\":false}\n" ++
        "{\"model\":\"qwen\",\"message\":{\"role\":\"assistant\",\"content\":\"\"},\"done\":true}\n";

    const out = parseSseToolCalls(allocator, raw);
    defer allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"Read\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "/tmp/a.zig") != null);
}

test "parseSseToolCalls stays empty on a JSONL stream that called no tool" {
    const allocator = testing.allocator;
    const raw =
        "{\"message\":{\"role\":\"assistant\",\"content\":\"hello\"},\"done\":false}\n" ++
        "{\"message\":{\"role\":\"assistant\",\"content\":\"\"},\"done\":true}\n";

    const out = parseSseToolCalls(allocator, raw);
    defer allocator.free(out);
    try testing.expectEqualStrings("", out);
}

test "parseSseToolCalls keys parallel OpenAI tool calls on the stream index" {
    // The regression: argument fragments were appended to the most recently
    // NAMED call, and OpenAI names a call only in its first chunk and then
    // interleaves fragments for indices 0, 1, 2... So index 0's later
    // fragments landed in index 1's buffer and BOTH calls came out with
    // malformed arguments -- then got dispatched, because
    // parse_json.parseArgumentsField falls back to treating unparseable args
    // as a raw key=value blob rather than refusing them.
    const allocator = testing.allocator;
    const raw =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a\",\"function\":{\"name\":\"Read\",\"arguments\":\"\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_b\",\"function\":{\"name\":\"Bash\",\"arguments\":\"\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"file_path\\\":\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"{\\\"command\\\":\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"/tmp/a.zig\\\"}\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"\\\"ls\\\"}\"}}]}}]}\n" ++
        "data: [DONE]\n";

    const out = parseSseToolCalls(allocator, raw);
    defer allocator.free(out);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    const arr = parsed.value.array.items;
    try testing.expectEqual(@as(usize, 2), arr.len);

    try testing.expectEqualStrings("Read", arr[0].object.get("name").?.string);
    try testing.expectEqualStrings("call_a", arr[0].object.get("id").?.string);
    // Each call's fragments stayed in its own slot: complete, parseable JSON.
    try testing.expectEqualStrings("{\"file_path\":\"/tmp/a.zig\"}", arr[0].object.get("args").?.string);

    try testing.expectEqualStrings("Bash", arr[1].object.get("name").?.string);
    try testing.expectEqualStrings("call_b", arr[1].object.get("id").?.string);
    try testing.expectEqualStrings("{\"command\":\"ls\"}", arr[1].object.get("args").?.string);
}

test "parseSseToolCalls reassembles Anthropic tool_use blocks by index" {
    const allocator = testing.allocator;
    const raw =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_01\",\"name\":\"Read\",\"input\":{}}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"/tmp/x.zig\\\"}\"}}\n" ++
        "data: {\"type\":\"message_stop\"}\n";

    const out = parseSseToolCalls(allocator, raw);
    defer allocator.free(out);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    const arr = parsed.value.array.items;
    try testing.expectEqual(@as(usize, 1), arr.len);
    try testing.expectEqualStrings("Read", arr[0].object.get("name").?.string);
    try testing.expectEqualStrings("toolu_01", arr[0].object.get("id").?.string);
    try testing.expectEqualStrings("{\"file_path\":\"/tmp/x.zig\"}", arr[0].object.get("args").?.string);
}

test "parseSseToolCalls keeps a single call whose name frame carried no index" {
    // Some OpenAI-compatible gateways omit `index` on the chunk that names the
    // call and then put it on the argument fragments. Keying strictly on the
    // index would drop every fragment, so the single un-indexed slot is
    // adopted -- unambiguous, because a stream with several parallel calls
    // always indexes them.
    const allocator = testing.allocator;
    const raw =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"name\":\"Bash\"}}]}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]}}]}\n";

    const out = parseSseToolCalls(allocator, raw);
    defer allocator.free(out);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    const arr = parsed.value.array.items;
    try testing.expectEqual(@as(usize, 1), arr.len);
    try testing.expectEqualStrings("Bash", arr[0].object.get("name").?.string);
    try testing.expectEqualStrings("{\"command\":\"ls\"}", arr[0].object.get("args").?.string);
}

test "provider-3: a tool call whose arguments never finished is not emitted" {
    // A stream cut mid-`input_json_delta` (the transport salvages curl exit 28
    // instead of failing the turn) leaves the accumulator holding a PREFIX of
    // the argument object. The slot was emitted anyway, because `args_failed`
    // only ever covered OOM -- so a call whose arguments the model never
    // finished reached the dispatcher, where parseArgumentsField falls back to
    // treating an unparseable args string as a raw blob. Same fail-closed rule
    // as args_failed: one unfinished slot discards the whole batch, which the
    // agent loop already handles as "no tool calls" (visibly, and with the
    // truncation signal still set).
    const allocator = testing.allocator;
    const raw =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_01\",\"name\":\"Read\",\"input\":{}}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\\\"/tmp/x.zig\\\"}\"}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_02\",\"name\":\"Write\",\"input\":{}}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\\\"/src/main.zig\\\",\\\"content\\\":\\\"half a f\"}}\n";

    const out = parseSseToolCalls(allocator, raw);
    defer allocator.free(out);
    try testing.expectEqualStrings("", out);

    // The control: the same two calls, both finished, still come through -- a
    // blanket refusal would be the opposite bug.
    const complete =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_01\",\"name\":\"Read\",\"input\":{}}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\\\"/tmp/x.zig\\\"}\"}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_02\",\"name\":\"Write\",\"input\":{}}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\\\"/src/main.zig\\\"}\"}}\n";
    const out_complete = parseSseToolCalls(allocator, complete);
    defer allocator.free(out_complete);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out_complete, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);

    // A tool that takes no arguments at all sends an empty accumulation, which
    // is legitimate and must not be mistaken for a cut-off one.
    const no_args =
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_03\",\"name\":\"GitStatus\",\"input\":{}}}\n";
    const out_no_args = parseSseToolCalls(allocator, no_args);
    defer allocator.free(out_no_args);
    try testing.expect(std.mem.indexOf(u8, out_no_args, "\"name\":\"GitStatus\"") != null);
}

test "parseSseToolCalls returns nothing for a stream with no tool calls" {
    const allocator = testing.allocator;
    const out = parseSseToolCalls(allocator, "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\ndata: [DONE]\n");
    defer allocator.free(out);
    try testing.expectEqualStrings("", out);
}

test "parseSseText surfaces a mid-stream Anthropic error frame as ServerOverloaded" {
    // Anthropic aborts a 200 stream with `event: error`. The frame carries no
    // text, so it used to be filed as "json payload without extractable text"
    // and dropped: the turn ended with the partial preamble (or nothing) and
    // no retry, fallback or user-visible failure. It must map onto the same
    // typed error a 529 produces so the existing overload -> fallback_model
    // path fires.
    const allocator = testing.allocator;
    const raw =
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"Let me \"}}\n" ++
        "\n" ++
        "event: error\n" ++
        "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n";

    try testing.expectError(error.ServerOverloaded, parseSseText(allocator, raw));
}

test "parseSseText maps stream error frames onto the retry stack's typed errors" {
    const allocator = testing.allocator;
    const cases = [_]struct { data: []const u8, expected: anyerror }{
        .{ .data = "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}", .expected = error.RateLimited },
        .{ .data = "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"bad key\"}}", .expected = error.AuthenticationFailed },
        .{ .data = "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"internal\"}}", .expected = error.HttpTransport },
        // OpenAI-compatible gateways send a bare error object with a `code`.
        .{ .data = "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}", .expected = error.RateLimited },
        // Unrecognized class: still reported rather than silently swallowed.
        .{ .data = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"nope\"}}", .expected = error.StreamErrorEvent },
    };
    for (cases) |c| {
        const raw = try std.fmt.allocPrint(allocator, "data: {s}\n", .{c.data});
        defer allocator.free(raw);
        try testing.expectError(c.expected, parseSseText(allocator, raw));
    }
}

test "sseErrorFrameError ignores ordinary frames" {
    const allocator = testing.allocator;
    // No `error` key at all.
    try testing.expect(sseErrorFrameError(allocator, "{\"type\":\"message_stop\"}") == null);
    // `error: null` is how some gateways mark success -- must not trip.
    try testing.expect(sseErrorFrameError(allocator, "{\"error\":null,\"choices\":[]}") == null);
    // The word appears only inside content, and the frame is not an error frame.
    try testing.expect(sseErrorFrameError(allocator, "{\"choices\":[{\"delta\":{\"content\":\"an \\\"error\\\" occurred\"}}]}") == null);
    // Not JSON at all.
    try testing.expect(sseErrorFrameError(allocator, "[DONE]") == null);
}

test "extractSseTokenUsage reads real usage out of Anthropic stream frames" {
    // The interactive path used to estimate token usage with the tokenizer
    // because the raw frames were discarded before anything could read them,
    // so /cost, the context meter and --max-budget-usd were all guesses and
    // the cache read/creation split (which bills at 0.1x / 1.25x) was lost
    // entirely. message_start carries the prompt side, message_delta the
    // final output count.
    const allocator = testing.allocator;
    const raw =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":37,\"cache_read_input_tokens\":8192,\"cache_creation_input_tokens\":1024,\"output_tokens\":1}}}\n" ++
        "\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"hi\"}}\n" ++
        "\n" ++
        "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":412}}\n";

    const usage = extractSseTokenUsage(allocator, raw);
    try testing.expectEqual(@as(?usize, 37), usage.input_tokens);
    try testing.expectEqual(@as(?usize, 412), usage.output_tokens);
    try testing.expectEqual(@as(?usize, 8192), usage.cache_read_input_tokens);
    try testing.expectEqual(@as(?usize, 1024), usage.cache_creation_input_tokens);
}

test "extractSseTokenUsage reads an OpenAI include_usage trailer and stays null otherwise" {
    const allocator = testing.allocator;
    const openai =
        "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":5}}\n" ++
        "data: [DONE]\n";
    const usage = extractSseTokenUsage(allocator, openai);
    try testing.expectEqual(@as(?usize, 11), usage.input_tokens);
    try testing.expectEqual(@as(?usize, 5), usage.output_tokens);
    // No cache fields on this provider: null, not a misleading zero.
    try testing.expectEqual(@as(?usize, null), usage.cache_read_input_tokens);

    // A stream with no usage frame at all leaves everything null so the caller
    // knows to fall back to its estimate.
    const none = extractSseTokenUsage(allocator, "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n");
    try testing.expectEqual(@as(?usize, null), none.input_tokens);
    try testing.expectEqual(@as(?usize, null), none.output_tokens);
}

test "parseSseText keeps non-json token streams" {
    const allocator = testing.allocator;
    const raw =
        "data: Hel\n" ++
        "data: lo\n";

    const parsed = try parseSseText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("Hello", parsed);
}

test "parseSseText suppresses reasoning-only chunks" {
    // delta.reasoning_content is the model's internal monologue
    // (kimi-k2.6, DeepSeek-R1, Qwen3-thinking). Surfacing it inline
    // dumped the entire reasoning transcript into the chat window and
    // broke the fullscreen layout. Keep it out of the visible stream;
    // the non-streaming extractor still uses it as a last-resort
    // fallback when content is empty so pure-reasoning turns aren't
    // lost.
    const allocator = testing.allocator;
    const raw =
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"The\"}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\" plan\"}}]}\n" ++
        "data: [DONE]\n";

    const parsed = try parseSseText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("", parsed);
}

test "parseSseText keeps content chunks even when reasoning chunks interleave" {
    const allocator = testing.allocator;
    const raw =
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"thinking...\"}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"answer\"}}]}\n" ++
        "data: [DONE]\n";

    const parsed = try parseSseText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("answer", parsed);
}

test "extractFirstText concatenates Anthropic text blocks" {
    const allocator = testing.allocator;
    const raw =
        "{\"content\":[" ++
        "{\"type\":\"text\",\"text\":\"Hello\"}," ++
        "{\"type\":\"tool_use\",\"id\":\"t1\"}," ++
        "{\"type\":\"text\",\"text\":\" world\"}" ++
        "]}";

    const parsed = try extractFirstText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("Hello world", parsed);
}

test "extractFirstText reads an OpenAI-compatible reply's content" {
    const allocator = testing.allocator;
    const raw =
        "{\"id\":\"c1\",\"object\":\"chat.completion\",\"choices\":[{\"index\":0," ++
        "\"message\":{\"role\":\"assistant\",\"content\":\"Hello.\"},\"finish_reason\":\"stop\"}]}";

    const parsed = try extractFirstText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("Hello.", parsed);
}

test "extractFirstText falls back to reasoning_content when content is empty" {
    // GLM, DeepSeek-R1 and Qwen3-thinking put a turn's only output in
    // reasoning_content when the answer never materialised. Reporting
    // nothing would send the agent loop into its empty-response retry;
    // the text is what the model produced.
    const allocator = testing.allocator;
    const raw =
        "{\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":" ++
        "{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"Let me think.\"}," ++
        "\"finish_reason\":\"stop\"}]}";

    const parsed = try extractFirstText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("Let me think.", parsed);
}

test "extractFirstText reports an empty OpenAI reply as empty, never as its own JSON" {
    // The regression: a well-formed completion with no text fell through
    // every extractor and `extractFirstText` duped the whole body, so a
    // page of JSON was rendered to the user as the assistant's answer
    // and the retry-on-empty path never saw an empty answer.
    const allocator = testing.allocator;
    const cases = [_][]const u8{
        "{\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":" ++
            "{\"role\":\"assistant\",\"content\":\"\"},\"finish_reason\":\"stop\"}]," ++
            "\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":0}}",
        "{\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":" ++
            "{\"role\":\"assistant\",\"content\":null},\"finish_reason\":\"length\"}]}",
        "{\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":" ++
            "{\"role\":\"assistant\"},\"finish_reason\":\"stop\"}]}",
    };
    for (cases) |raw| {
        const parsed = try extractFirstText(allocator, raw);
        defer allocator.free(parsed);
        try testing.expectEqualStrings("", parsed);
    }
}

test "extractFirstText reads the content-parts array shape some gateways use" {
    const allocator = testing.allocator;
    const raw =
        "{\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":" ++
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Hello.\"}]}," ++
        "\"finish_reason\":\"stop\"}]}";

    const parsed = try extractFirstText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("Hello.", parsed);
}

test "extractFirstText still reaches the other providers' shapes" {
    // The empty-string return above must not shadow a non-OpenAI reply:
    // nothing else carries choices[0].message, and this pins that.
    const allocator = testing.allocator;
    const ollama = try extractFirstText(allocator, "{\"message\":{\"role\":\"assistant\",\"content\":\"Hi\"}}");
    defer allocator.free(ollama);
    try testing.expectEqualStrings("Hi", ollama);

    // `choices` present but not the OpenAI chat shape -> not claimed.
    const other = try extractFirstText(allocator, "{\"choices\":[{\"text\":\"legacy completion\"}]}");
    defer allocator.free(other);
    try testing.expectEqualStrings("{\"choices\":[{\"text\":\"legacy completion\"}]}", other);
}

test "extractFirstText concatenates Gemini text parts" {
    const allocator = testing.allocator;
    const raw =
        "{\"candidates\":[{\"content\":{\"parts\":[" ++
        "{\"text\":\"Hello\"}," ++
        "{\"inlineData\":{\"mimeType\":\"text/plain\"}}," ++
        "{\"text\":\" world\"}" ++
        "]}}]}";

    const parsed = try extractFirstText(allocator, raw);
    defer allocator.free(parsed);

    try testing.expectEqualStrings("Hello world", parsed);
}

test "parse curl response extracts status and body" {
    const raw = "{\"ok\":true}\n__ZCODE_HTTP_STATUS__:200";
    const parsed = parseCurlResponseWithStatus(raw, "\n__ZCODE_HTTP_STATUS__:") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 200), parsed.status_code);
    try testing.expectEqualStrings("{\"ok\":true}", parsed.body);
}

test "parse curl response returns null without status marker" {
    try testing.expect(parseCurlResponseWithStatus("{\"ok\":true}", "\n__ZCODE_HTTP_STATUS__:") == null);
}

test "extractTokenUsage parses OpenAI usage payload" {
    const allocator = testing.allocator;
    const usage = extractTokenUsage(
        allocator,
        "{\"usage\":{\"prompt_tokens\":123,\"completion_tokens\":45,\"total_tokens\":168}}",
    );
    try testing.expectEqual(@as(?usize, 123), usage.input_tokens);
    try testing.expectEqual(@as(?usize, 45), usage.output_tokens);
}

test "extractTokenUsage parses Anthropic usage payload" {
    const allocator = testing.allocator;
    const usage = extractTokenUsage(
        allocator,
        "{\"usage\":{\"input_tokens\":77,\"output_tokens\":12}}",
    );
    try testing.expectEqual(@as(?usize, 77), usage.input_tokens);
    try testing.expectEqual(@as(?usize, 12), usage.output_tokens);
    // No cache/web-search fields present -> all null (not zero).
    try testing.expectEqual(@as(?usize, null), usage.cache_read_input_tokens);
    try testing.expectEqual(@as(?usize, null), usage.cache_creation_input_tokens);
    try testing.expectEqual(@as(?usize, null), usage.web_search_requests);
}

test "extractTokenUsage parses Anthropic cache tokens" {
    const allocator = testing.allocator;
    const usage = extractTokenUsage(
        allocator,
        "{\"usage\":{\"input_tokens\":77,\"output_tokens\":12,\"cache_read_input_tokens\":40,\"cache_creation_input_tokens\":8}}",
    );
    try testing.expectEqual(@as(?usize, 77), usage.input_tokens);
    try testing.expectEqual(@as(?usize, 12), usage.output_tokens);
    try testing.expectEqual(@as(?usize, 40), usage.cache_read_input_tokens);
    try testing.expectEqual(@as(?usize, 8), usage.cache_creation_input_tokens);
    try testing.expectEqual(@as(?usize, null), usage.web_search_requests);
}

test "extractTokenUsage parses Anthropic web_search_requests" {
    const allocator = testing.allocator;
    const usage = extractTokenUsage(
        allocator,
        "{\"usage\":{\"input_tokens\":5,\"output_tokens\":3,\"server_tool_use\":{\"web_search_requests\":2}}}",
    );
    try testing.expectEqual(@as(?usize, 5), usage.input_tokens);
    try testing.expectEqual(@as(?usize, 3), usage.output_tokens);
    try testing.expectEqual(@as(?usize, 2), usage.web_search_requests);
}

test "extractTokenUsage leaves cache fields null for OpenAI payload" {
    const allocator = testing.allocator;
    const usage = extractTokenUsage(
        allocator,
        "{\"usage\":{\"prompt_tokens\":123,\"completion_tokens\":45,\"total_tokens\":168}}",
    );
    try testing.expectEqual(@as(?usize, 123), usage.input_tokens);
    try testing.expectEqual(@as(?usize, 45), usage.output_tokens);
    try testing.expectEqual(@as(?usize, null), usage.cache_read_input_tokens);
    try testing.expectEqual(@as(?usize, null), usage.cache_creation_input_tokens);
    try testing.expectEqual(@as(?usize, null), usage.web_search_requests);
}

test "extractTokenUsage parses Gemini usage payload" {
    const allocator = testing.allocator;
    const usage = extractTokenUsage(
        allocator,
        "{\"usageMetadata\":{\"promptTokenCount\":200,\"candidatesTokenCount\":31}}",
    );
    try testing.expectEqual(@as(?usize, 200), usage.input_tokens);
    try testing.expectEqual(@as(?usize, 31), usage.output_tokens);
}

test "extractNativeToolCalls parses OpenAI format" {
    const allocator = testing.allocator;
    const raw =
        "{\"choices\":[{\"message\":{\"tool_calls\":[" ++
        "{\"function\":{\"name\":\"Bash\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]}}]}";

    const result = extractNativeToolCalls(allocator, raw);
    defer if (result.len > 0) allocator.free(result);

    try testing.expect(result.len > 0);
    try testing.expect(std.mem.indexOf(u8, result, "Bash") != null);
    try testing.expect(std.mem.indexOf(u8, result, "command") != null);
}

test "extractNativeToolCalls parses Ollama format with object arguments" {
    const allocator = testing.allocator;
    const raw =
        "{\"message\":{\"tool_calls\":[" ++
        "{\"function\":{\"name\":\"Bash\",\"arguments\":{\"command\":\"git log --oneline -3\"}}}]}}";

    const result = extractNativeToolCalls(allocator, raw);
    defer if (result.len > 0) allocator.free(result);

    try testing.expect(result.len > 0);
    try testing.expect(std.mem.indexOf(u8, result, "Bash") != null);
    try testing.expect(std.mem.indexOf(u8, result, "git log") != null);
}

test "extractNativeToolCalls returns empty for no tool calls" {
    const allocator = testing.allocator;
    const raw = "{\"message\":{\"content\":\"Hello world\"}}";

    const result = extractNativeToolCalls(allocator, raw);
    try testing.expectEqualStrings("", result);
}

test "extractNativeToolCalls parses Anthropic tool_use content blocks" {
    const allocator = testing.allocator;
    const raw = "{\"content\":[" ++
        "{\"type\":\"text\",\"text\":\"I'll read that file.\"}," ++
        "{\"type\":\"tool_use\",\"id\":\"toolu_01\",\"name\":\"Read\",\"input\":{\"path\":\"/etc/hosts\"}}" ++
        "]}";

    const result = extractNativeToolCalls(allocator, raw);
    defer if (result.len > 0) allocator.free(result);

    try testing.expect(result.len > 0);
    try testing.expect(std.mem.indexOf(u8, result, "Read") != null);
    try testing.expect(std.mem.indexOf(u8, result, "path") != null);
    try testing.expect(std.mem.indexOf(u8, result, "/etc/hosts") != null);
}

test "extractNativeToolCalls carries the Anthropic tool_use id through" {
    const allocator = testing.allocator;
    const raw = "{\"content\":[" ++
        "{\"type\":\"tool_use\",\"id\":\"toolu_stream_1\",\"name\":\"Bash\",\"input\":{\"command\":\"echo hi\"}}" ++
        "]}";
    const result = extractNativeToolCalls(allocator, raw);
    defer if (result.len > 0) allocator.free(result);

    // The id is what pairs the follow-up tool_result to this call; dropping it
    // left the request unanswerable.
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, result, .{});
    defer parsed.deinit();
    const entry = parsed.value.array.items[0].object;
    try testing.expectEqualStrings("toolu_stream_1", entry.get("id").?.string);
    try testing.expectEqualStrings("Bash", entry.get("name").?.string);
}

test "extractAnthropicThinking reads a non-streaming thinking block with its signature" {
    const allocator = testing.allocator;
    const raw = "{\"content\":[" ++
        "{\"type\":\"thinking\",\"thinking\":\"weighing it up\",\"signature\":\"sig-xyz\"}," ++
        "{\"type\":\"text\",\"text\":\"done\"}" ++
        "]}";
    var block = try extractAnthropicThinking(allocator, raw);
    defer block.deinit(allocator);
    try testing.expectEqualStrings("weighing it up", block.thinking);
    try testing.expectEqualStrings("sig-xyz", block.signature);
}

test "extractAnthropicThinking reassembles SSE thinking and signature deltas" {
    const allocator = testing.allocator;
    const raw =
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"first \"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"second\"}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig-1\"}}\n";
    var block = try extractAnthropicThinking(allocator, raw);
    defer block.deinit(allocator);
    try testing.expectEqualStrings("first second", block.thinking);
    try testing.expectEqualStrings("sig-1", block.signature);
}

test "extractAnthropicThinking is empty for a response with no thinking" {
    const allocator = testing.allocator;
    var block = try extractAnthropicThinking(allocator, "{\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}");
    defer block.deinit(allocator);
    try testing.expect(block.isEmpty());
    try testing.expectEqualStrings("", block.signature);

    var junk = try extractAnthropicThinking(allocator, "not json");
    defer junk.deinit(allocator);
    try testing.expect(junk.isEmpty());
}

test "extractNativeToolCalls skips Anthropic text-only content" {
    const allocator = testing.allocator;
    const raw = "{\"content\":[" ++
        "{\"type\":\"text\",\"text\":\"Just a plain reply, no tool use.\"}" ++
        "]}";

    const result = extractNativeToolCalls(allocator, raw);
    // Should fall through to return "" since there's no tool_use block and no OpenAI/Ollama fallback match either.
    try testing.expectEqualStrings("", result);
}

test "parseCurlHeaderDump returns only the final block after a redirect" {
    const allocator = testing.allocator;
    // First block is a 301 redirect (with its own headers we must discard),
    // second block is the final 429 response carrying the headers we care about.
    const raw =
        "HTTP/1.1 301 Moved Permanently\r\n" ++
        "Location: https://api.example.com/v1/messages\r\n" ++
        "Retry-After: 999\r\n" ++
        "\r\n" ++
        "HTTP/2 429 \r\n" ++
        "Content-Type: application/json\r\n" ++
        "Retry-After: 5\r\n" ++
        "X-Should-Retry: true\r\n" ++
        "Anthropic-RateLimit-Unified-Reset: 1717000000\r\n" ++
        "\r\n";

    const headers = try parseCurlHeaderDump(allocator, raw);
    defer freeHeaderDump(allocator, headers);

    // Final block headers are present, lowercased.
    try testing.expectEqualStrings("5", findHeader(headers, "retry-after") orelse "MISSING");
    try testing.expectEqualStrings("true", findHeader(headers, "x-should-retry") orelse "MISSING");
    try testing.expectEqualStrings("1717000000", findHeader(headers, "anthropic-ratelimit-unified-reset") orelse "MISSING");
    try testing.expectEqualStrings("application/json", findHeader(headers, "content-type") orelse "MISSING");

    // The redirect block's Location must NOT survive (only the final block).
    try testing.expect(findHeader(headers, "location") == null);
    // Retry-After must be the FINAL block's value (5), never the redirect's 999.
    try testing.expect(!std.mem.eql(u8, findHeader(headers, "retry-after") orelse "", "999"));
}

test "parseCurlHeaderDump tolerates a malformed truncated dump without crashing" {
    const allocator = testing.allocator;
    // No trailing blank line, truncated mid-stream, mixed LF/CRLF.
    const raw =
        "HTTP/1.1 200 OK\n" ++
        "Content-Type: application/json\n" ++
        "X-Truncated: partial-valu"; // no newline, no blank-line terminator

    const headers = try parseCurlHeaderDump(allocator, raw);
    defer freeHeaderDump(allocator, headers);

    // Best-effort: the well-formed lines parse; nothing crashes.
    try testing.expectEqualStrings("application/json", findHeader(headers, "content-type") orelse "MISSING");
    try testing.expectEqualStrings("partial-valu", findHeader(headers, "x-truncated") orelse "MISSING");
}

test "parseCurlHeaderDump on garbage input returns empty without crashing" {
    const allocator = testing.allocator;
    const raw = "this is not a header dump at all\njust some random text\n";
    const headers = try parseCurlHeaderDump(allocator, raw);
    defer freeHeaderDump(allocator, headers);
    // The second line has no colon, the first does ("dump at all" has none either).
    // "this is not a header dump at all" has no colon -> skipped. Result empty.
    try testing.expectEqual(@as(usize, 0), headers.len);
}

test "findHeader returns null for absent header" {
    const headers = [_]HeaderPair{
        .{ .name = "content-type", .value = "text/plain" },
    };
    try testing.expect(findHeader(&headers, "retry-after") == null);
    try testing.expectEqualStrings("text/plain", findHeader(&headers, "content-type") orelse "MISSING");
}

test "writeJsonEscapedString escapes C0 control bytes so the result reparses" {
    // Regression: control bytes were written raw, which made the internal
    // `tool_calls_json` array this file builds from model-supplied arguments
    // unparseable -- and the tool call was then silently dropped.
    //
    // Asserted by parsing the wrapped document back, not by comparing the
    // escaped string: a differently-broken encoding would pass the latter.
    const raw = "a\x01b\x08c\x0bd\x0ce\x1bf\x00g\"h\\i\nj\tk";

    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try out.append('"');
    writeJsonEscapedString(&out, raw);
    try out.append('"');

    const value = out.items();
    for (value[1 .. value.len - 1]) |c| try testing.expect(c >= 0x20);

    const doc = try std.fmt.allocPrint(testing.allocator, "{{\"v\":{s}}}", .{value});
    defer testing.allocator.free(doc);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, doc, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(raw, parsed.value.object.get("v").?.string);
}

test "bench-r15: extractReasoningText reads the bare `reasoning` spelling from an SSE delta" {
    // The vLLM build observed live streams `delta.reasoning` and then stops on
    // a tool-call stop token with zero content. Only `reasoning_content` was
    // read, so `reasoning_text` came back empty and the agent loop could not
    // tell this round apart from one that produced literally nothing -- it ran
    // the empty-response retry cascade instead of reporting a reasoning-only
    // round.
    const allocator = testing.allocator;
    const raw =
        "data: {\"choices\":[{\"delta\":{\"reasoning\":\"Now use Grep to find \"}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning\":\"rule_417 in rules.py.\"}}]}\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n" ++
        "data: [DONE]\n";

    const reasoning = try extractReasoningText(allocator, raw);
    defer allocator.free(reasoning);

    try testing.expectEqualStrings("Now use Grep to find rule_417 in rules.py.", reasoning);
}

test "bench-r15: extractReasoningText reads the bare `reasoning` spelling from a non-streaming message" {
    const allocator = testing.allocator;
    const raw =
        "{\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":" ++
        "{\"role\":\"assistant\",\"content\":null,\"reasoning\":\"Thinking it over.\"}," ++
        "\"finish_reason\":\"stop\"}]}";

    const reasoning = try extractReasoningText(allocator, raw);
    defer allocator.free(reasoning);

    try testing.expectEqualStrings("Thinking it over.", reasoning);
}

test "bench-r15: a gateway that mirrors reasoning into both fields is not counted twice" {
    // Some proxies copy `reasoning` into `reasoning_content` (or the reverse).
    // Concatenating both spellings would hand the "reasoned but no visible
    // answer" diagnostic a doubled monologue.
    const allocator = testing.allocator;
    const raw =
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"once.\"," ++
        "\"reasoning\":\"once.\"}}]}\n" ++
        "data: [DONE]\n";

    const reasoning = try extractReasoningText(allocator, raw);
    defer allocator.free(reasoning);

    try testing.expectEqualStrings("once.", reasoning);
}

test "bench-r15: a non-string `reasoning` value is ignored rather than mistaken for text" {
    // The Responses-API dialect spells `reasoning` as an OBJECT of request
    // options, and a server that echoes the request shape back would otherwise
    // be read as having produced reasoning text. Skip it and report none.
    const allocator = testing.allocator;
    const raw =
        "{\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":" ++
        "{\"role\":\"assistant\",\"content\":\"hi\",\"reasoning\":{\"effort\":\"high\"}}," ++
        "\"finish_reason\":\"stop\"}]}";

    const reasoning = try extractReasoningText(allocator, raw);
    defer allocator.free(reasoning);

    try testing.expectEqualStrings("", reasoning);
}
