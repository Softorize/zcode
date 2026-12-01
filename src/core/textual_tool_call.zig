//! Detection of a tool call a model wrote as ORDINARY ASSISTANT TEXT.
//!
//! Every provider adapter in `src/providers/` reads tool calls from the
//! structured channel its wire format defines -- `tool_calls` for the
//! OpenAI-shaped providers, `tool_use` content blocks for Anthropic,
//! `functionCall` parts for Gemini. A model that instead types its tool call
//! into the message body produces an assistant message that *looks* like a
//! tool call and *is* prose: the extractor finds no structured call, the loop
//! sees text with no tool call, and -- on a native provider, where "no tool
//! call" is the documented end_turn signal -- the turn ends with the markup
//! itself as the final answer and the process exits 0 as though the work were
//! done.
//!
//! That was live-seen on a local GLM model driven through the OpenAI-shaped
//! path: a turn ended on
//!
//!     ...I'll wait for the background task to exit using Monitor.
//!     <tool_call>Monitor<arg_key>command</arg_key><arg_value>...
//!
//! with exit 0 and nothing executed. The pattern is most likely when the
//! model reaches for a tool that is NOT in the advertised set (there is no
//! `Monitor` tool), because the structured channel has no slot to put it in.
//!
//! This module is the single place that knows what such markup looks like. It
//! is deliberately a *detector*, not a parser: it never synthesises a tool
//! call, because inventing a dispatch for a tool the model made up is worse
//! than refusing. Two callers consume it:
//!
//!   * `agent_tools.shouldRepromptForToolCalls` -- treat the markup as
//!     "announced an action without emitting a tool call", so the loop's
//!     existing, attempt-capped reprompt machinery asks for a real call.
//!   * `agent_runtime`'s end-of-turn output contract -- a turn may never
//!     terminate with this markup as its final text; it fails loud instead.
//!
//! ── Quoted markup is not a tool call ──────────────────────────────────────
//! A legitimate answer can *talk about* this markup -- "the model emitted
//! `<tool_call>` instead of a real call" is a perfectly good sentence, and a
//! coding agent working on a tool-call parser writes it often. Markup inside
//! a fenced code block or an inline code span is therefore ignored: a model
//! that is genuinely trying to call a tool does not wrap the attempt in
//! backticks.

const std = @import("std");
const parse_helpers = @import("parse_helpers.zig");
const comptime_str = @import("comptime_str.zig");

/// A literal marker that only ever appears when a model is writing a tool
/// call in text, and whether a tool name is what directly follows it.
const Marker = struct {
    token: []const u8,
    /// True when the bytes right after the token are the tool's name, so a
    /// diagnostic can name what the model was reaching for. False for a
    /// closing tag and for an argument delimiter, where the next bytes are
    /// something else entirely (an argument key, nothing at all) and reading
    /// them as a tool name would be a confident wrong answer.
    name_follows: bool,
};

/// Each marker is a chat-template token (or the opening of one) from a family
/// of open-weight models:
///
///   * `<tool_call>` / `<tool_call ` / `</tool_call>` / `<tool_calls>` --
///     Qwen, GLM, Hermes and the many templates that copied them. The closing
///     tag counts on its own because a stream can lose the opener.
///   * `<|tool_call` -- the piped-token spelling (Kimi, DeepSeek), which
///     covers `<|tool_call_begin|>`, `<|tool_calls_begin|>` and friends with
///     one prefix.
///   * `<tool_use>` -- the Anthropic block name, which local models fine-tuned
///     on Claude transcripts emit as text.
///   * `<function_call>` / `<function=` -- the Llama 3.x function syntax.
///   * `<invoke name=` -- the `antml`-style invocation spelling.
///   * `<arg_key>` -- GLM's argument delimiter. Listed in its own right
///     because the opener is the part a template most often drops.
///
/// Matching is case-insensitive. Nothing here can occur in ordinary prose by
/// accident: each is an angle-bracketed token, and every one is checked only
/// outside code spans.
const markers = [_]Marker{
    .{ .token = "<tool_call>", .name_follows = true },
    .{ .token = "<tool_call ", .name_follows = true },
    .{ .token = "</tool_call>", .name_follows = false },
    .{ .token = "<tool_calls>", .name_follows = true },
    .{ .token = "<|tool_call", .name_follows = true },
    .{ .token = "<tool_use>", .name_follows = true },
    .{ .token = "<function_call>", .name_follows = true },
    .{ .token = "<function=", .name_follows = true },
    .{ .token = "<invoke name=", .name_follows = true },
    .{ .token = "<arg_key>", .name_follows = false },
};

/// One textual tool call found in assistant text.
pub const Found = struct {
    /// The marker that matched, borrowed from `markers` (static).
    marker: []const u8,
    /// Byte offset of the marker in the text that was searched.
    offset: usize,
    /// The tool name the model was reaching for, when it could be read off
    /// the markup with no guessing. Borrowed from the searched text.
    ///
    /// Only ever used to make a diagnostic concrete ("it was reaching for a
    /// tool named X"). It is NOT a dispatch target: this module never
    /// synthesises a call, so an unrecognised or invented name costs nothing.
    tool_name: ?[]const u8,
};

/// Find the first tool-call markup in `text` that is not inside a fenced code
/// block or an inline code span. Null when there is none.
pub fn find(text: []const u8) ?Found {
    var it = PlainSegments{ .text = text };
    while (it.next()) |seg| {
        var best: ?Found = null;
        for (markers) |marker| {
            const rel = parse_helpers.indexOfIgnoreCase(seg.bytes, marker.token) orelse continue;
            if (best == null or rel < best.?.offset) {
                best = .{
                    .marker = marker.token,
                    .offset = rel,
                    .tool_name = if (marker.name_follows)
                        toolNameAfter(seg.bytes[rel + marker.token.len ..])
                    else
                        null,
                };
            }
        }
        if (best) |b| return .{
            .marker = b.marker,
            .offset = seg.start + b.offset,
            .tool_name = b.tool_name,
        };
    }
    return null;
}

/// True when `text` carries an unexecuted tool call written as plain text.
pub fn contains(text: []const u8) bool {
    return find(text) != null;
}

/// Read the tool name that follows a marker, in the two shapes models
/// actually produce, and only when it is unambiguous:
///
///   * bare, immediately after the marker -- `<tool_call>Monitor<arg_key>`
///   * as a JSON field -- `<tool_call>{"name": "Read", "arguments": ...`
///
/// Anything else (an empty run, a name with a character no tool name may
/// contain, a name longer than any real tool name) yields null rather than a
/// guess. The returned slice borrows `rest`.
fn toolNameAfter(rest: []const u8) ?[]const u8 {
    const after_space = std.mem.trimStart(u8, rest, " \t\r\n");
    if (after_space.len == 0) return null;

    // A JSON body puts the name behind a `"name"` key.
    if (after_space[0] == '{') {
        const key = parse_helpers.indexOfIgnoreCase(after_space, "\"name\"") orelse return null;
        var i = key + "\"name\"".len;
        while (i < after_space.len and (after_space[i] == ' ' or after_space[i] == ':')) i += 1;
        if (i >= after_space.len or after_space[i] != '"') return null;
        return validName(after_space[i + 1 ..], '"');
    }
    // `<invoke name="Read">` quotes it (the marker already ate the `name=`).
    if (after_space[0] == '"' or after_space[0] == '\'') {
        return validName(after_space[1..], after_space[0]);
    }
    return validName(after_space, null);
}

/// The leading run of `s` up to the first delimiter, when it is shaped like a
/// tool name: 1..64 bytes of letters, digits, `_`, `-`, `.` or `:` (MCP tool
/// names are `mcp__server__tool`, agent tools are plain identifiers).
///
/// Whitespace is not a terminator, it is a disqualifier: no tool name has a
/// space in it, so `<tool_call>run this!` is a model writing prose after the
/// token, not a tool called "run". Returning "run" there would print a
/// confident wrong answer in the diagnostic, which is worse than printing
/// none -- so anything that is not name-shaped yields null.
fn validName(s: []const u8, extra_terminator: ?u8) ?[]const u8 {
    var end: usize = 0;
    while (end < s.len) : (end += 1) {
        const c = s[end];
        if (extra_terminator) |t| {
            if (c == t) break;
        }
        if (c == '<' or c == '>' or c == '\n' or c == '\r' or c == '(' or c == '{' or c == ',') break;
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.' and c != ':') return null;
    }
    if (end == 0 or end > 64) return null;
    return s[0..end];
}

/// A run of `text` that is outside every fenced code block and inline code
/// span, with the offset it starts at so a match can be reported against the
/// original text.
const Segment = struct {
    bytes: []const u8,
    start: usize,
};

/// Walks `text` and yields only the parts a model could have meant as a tool
/// call: everything outside ``` / ~~~ fences and outside balanced backtick
/// runs.
///
/// Backtick handling is per line and requires a CLOSING run of the same
/// length on that line. An unmatched backtick ("the `<tool_call> marker")
/// therefore does not swallow the rest of the line -- erring towards
/// reporting the markup, which is the safe direction for a guard.
const PlainSegments = struct {
    text: []const u8,
    pos: usize = 0,
    in_fence: bool = false,
    fence_char: u8 = 0,
    fence_len: usize = 0,
    /// Plain pieces of the current line still to be yielded.
    line: []const u8 = &.{},
    line_start: usize = 0,

    fn next(self: *PlainSegments) ?Segment {
        while (true) {
            if (self.line.len > 0) {
                if (self.takeFromLine()) |seg| return seg;
                continue;
            }
            if (self.pos >= self.text.len) return null;
            const nl = std.mem.indexOfScalarPos(u8, self.text, self.pos, '\n');
            const end = nl orelse self.text.len;
            const raw = self.text[self.pos..end];
            const line_at = self.pos;
            self.pos = if (nl) |n| n + 1 else self.text.len;

            if (self.fenceToggle(raw)) continue;
            if (self.in_fence) continue;
            self.line = raw;
            self.line_start = line_at;
        }
    }

    /// Apply a fence open/close line. Returns true when `raw` WAS a fence
    /// marker (and so carries no prose of its own).
    fn fenceToggle(self: *PlainSegments, raw: []const u8) bool {
        const body = std.mem.trimStart(u8, raw, " \t");
        const indent = raw.len - body.len;
        if (indent > 3 or body.len < 3) return false;
        const c = body[0];
        if (c != '`' and c != '~') return false;
        var run: usize = 0;
        while (run < body.len and body[run] == c) run += 1;
        if (run < 3) return false;

        if (self.in_fence) {
            // A closing fence is the same character and at least as long, and
            // carries no info string.
            if (c == self.fence_char and run >= self.fence_len and
                std.mem.trim(u8, body[run..], " \t\r").len == 0)
            {
                self.in_fence = false;
                self.fence_char = 0;
                self.fence_len = 0;
            }
            return true;
        }
        self.in_fence = true;
        self.fence_char = c;
        self.fence_len = run;
        return true;
    }

    /// Yield the next non-code piece of `self.line`, or null when the line is
    /// exhausted (callers loop).
    fn takeFromLine(self: *PlainSegments) ?Segment {
        const line = self.line;
        const tick = std.mem.indexOfScalar(u8, line, '`') orelse {
            self.line = &.{};
            return .{ .bytes = line, .start = self.line_start };
        };

        var run: usize = 0;
        while (tick + run < line.len and line[tick + run] == '`') run += 1;
        const close = findRun(line[tick + run ..], run);
        if (close == null) {
            // No matching closing run on this line: not a code span, so the
            // backticks are ordinary bytes and the whole line is prose.
            self.line = &.{};
            return .{ .bytes = line, .start = self.line_start };
        }
        const span_end = tick + run + close.? + run;

        const before = line[0..tick];
        const before_start = self.line_start;
        self.line = line[span_end..];
        self.line_start += span_end;
        if (before.len == 0) return null;
        return .{ .bytes = before, .start = before_start };
    }

    /// Offset in `s` of a run of exactly `n` backticks (not part of a longer
    /// run), or null.
    fn findRun(s: []const u8, n: usize) ?usize {
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] != '`') {
                i += 1;
                continue;
            }
            var run: usize = 0;
            while (i + run < s.len and s[i + run] == '`') run += 1;
            if (run == n) return i;
            i += run;
        }
        return null;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "the live GLM stall is detected and names the tool it reached for" {
    // Verbatim shape of the turn that exited 0 with nothing executed.
    const text = "I've started the build in the background. " ++
        "I'll wait for the background task to exit using Monitor." ++
        "<tool_call>Monitor<arg_key>command</arg_key><arg_value>wait</arg_value></tool_call>";
    const found = find(text) orelse return error.MarkupNotDetected;
    try testing.expectEqualStrings("<tool_call>", found.marker);
    try testing.expectEqualStrings("Monitor", found.tool_name.?);
}

test "the second live stall shape -- a Read call typed into the message body" {
    const text = "<tool_call>Read<arg_key>file_path</arg_key><arg_value>/tmp/workspace/a.txt";
    const found = find(text) orelse return error.MarkupNotDetected;
    try testing.expectEqualStrings("Read", found.tool_name.?);
}

test "every marker family is recognised" {
    const cases = [_][]const u8{
        "sure<tool_call>Bash</tool_call>",
        "<tool_call name=\"Bash\">",
        "oops </tool_call>",
        "<tool_calls>[{\"name\":\"Bash\"}]",
        "<|tool_call_begin|>Bash",
        "<tool_use>Bash",
        "<function_call>{\"name\": \"Bash\"}",
        "<function=Bash>{}",
        "<invoke name=\"Bash\">",
        "Bash<arg_key>command</arg_key>",
    };
    for (cases) |c| {
        if (!contains(c)) {
            std.debug.print("marker not detected in: {s}\n", .{c});
            return error.MarkerNotDetected;
        }
    }
}

test "markers are matched case-insensitively" {
    try testing.expect(contains("<TOOL_CALL>Bash"));
    try testing.expect(contains("<Invoke Name=\"Bash\">"));
}

test "a plain final answer is not tool-call markup" {
    const answers = [_][]const u8{
        "",
        "The bug is in src/agent_runtime.zig: the loop ends on no tool call.",
        "Done. 3 files changed, 12 insertions(+).",
        "I compared a < b and b > c, which is why the assertion fires.",
        "Use the tool_calls field, not a tool_call string.",
        "x<y and y>z",
    };
    for (answers) |a| {
        if (contains(a)) {
            std.debug.print("false positive on: {s}\n", .{a});
            return error.FalsePositive;
        }
    }
}

test "markup quoted in an inline code span is prose, not a call" {
    try testing.expect(!contains("The model emitted `<tool_call>` instead of a real call."));
    try testing.expect(!contains("Both ``<tool_call>`` and ``</tool_call>`` show up."));
    // Markup after a closed code span is still a real call.
    try testing.expect(contains("As in `foo`, here goes <tool_call>Bash"));
    // A code span that opens before the markup and closes after it hides it.
    try testing.expect(!contains("see `the <tool_call> token` for details"));
}

test "an unmatched backtick does not hide markup for the rest of the line" {
    // Erring towards detection: a lone backtick is not a code span.
    try testing.expect(contains("the `tool marker <tool_call>Bash"));
}

test "markup inside a fenced code block is prose, not a call" {
    const fenced =
        \\Here is what the model produced:
        \\
        \\```
        \\<tool_call>Monitor<arg_key>command</arg_key>
        \\```
        \\
        \\That is markup, not a call.
    ;
    try testing.expect(!contains(fenced));
}

test "a fence with an info string and a tilde fence both hide markup" {
    try testing.expect(!contains("```xml\n<tool_call>Bash\n```\n"));
    try testing.expect(!contains("~~~\n<tool_call>Bash\n~~~\n"));
    // A tilde fence is not closed by backticks, so the markup stays hidden.
    try testing.expect(!contains("~~~\n<tool_call>Bash\n```\n"));
}

test "markup after a closed fence is still a real call" {
    const text =
        \\```
        \\quoted
        \\```
        \\<tool_call>Bash<arg_key>command</arg_key>
    ;
    try testing.expect(contains(text));
}

test "an unclosed fence hides everything after it" {
    // A model that opens a fence and never closes it has put the rest of the
    // message in a code block; treating it as a call would be a false alarm.
    try testing.expect(!contains("```\n<tool_call>Bash"));
}

test "the first marker in the text is the one reported" {
    const text = "<tool_use>A</tool_use> then <tool_call>B";
    const found = find(text) orelse return error.MarkupNotDetected;
    try testing.expectEqualStrings("<tool_use>", found.marker);
    try testing.expectEqualStrings("A", found.tool_name.?);
}

test "the reported offset points at the marker in the original text" {
    const text = "prefix `code` <tool_call>Bash";
    const found = find(text) orelse return error.MarkupNotDetected;
    try testing.expectEqualStrings("<tool_call>", text[found.offset..][0..found.marker.len]);
}

test "a tool name is read from the JSON shape too" {
    const found = find("<tool_call>{\"name\": \"Bash\", \"arguments\": {}}") orelse
        return error.MarkupNotDetected;
    try testing.expectEqualStrings("Bash", found.tool_name.?);
}

test "an MCP-style qualified tool name survives name validation" {
    const found = find("<tool_call>mcp__github__create_issue<arg_key>title") orelse
        return error.MarkupNotDetected;
    try testing.expectEqualStrings("mcp__github__create_issue", found.tool_name.?);
}

test "an unreadable tool name is null, never a guess" {
    // No name at all, a name with characters no tool name may hold, and a
    // name longer than any real tool name each yield null -- the markup is
    // still detected, which is what the guard needs.
    const cases = [_][]const u8{
        "<tool_call>",
        "<tool_call>\n",
        "<tool_call>run this!<arg_key>",
        "<tool_call>" ++ comptime_str.repeat("n", 65) ++ "<arg_key>",
        "<tool_call>{\"arguments\": {}}",
    };
    for (cases) |c| {
        const found = find(c) orelse {
            std.debug.print("markup not detected in: {s}\n", .{c});
            return error.MarkupNotDetected;
        };
        if (found.tool_name != null) {
            std.debug.print("guessed a name {s} from: {s}\n", .{ found.tool_name.?, c });
            return error.GuessedToolName;
        }
    }
}

test "a closing tag and an argument delimiter never report a tool name" {
    // `</tool_call>` is followed by nothing and `<arg_key>` by an ARGUMENT
    // name -- reading either as the tool name would print a confident wrong
    // answer ("reaching for a tool named command") in the diagnostic.
    const closing = find("oops </tool_call>") orelse return error.MarkupNotDetected;
    try testing.expectEqualStrings("</tool_call>", closing.marker);
    try testing.expect(closing.tool_name == null);

    const arg = find("Bash<arg_key>command</arg_key>") orelse return error.MarkupNotDetected;
    try testing.expectEqualStrings("<arg_key>", arg.marker);
    try testing.expect(arg.tool_name == null);
}

test "detection never allocates and never rewrites its input" {
    // The whole module is a detector: it borrows, it does not build. This
    // pins the property a caller relies on when it hands `find` a borrowed
    // assistant text and keeps the result.
    const text = "<tool_call>Bash<arg_key>command</arg_key>";
    const found = find(text).?;
    const name_at = @intFromPtr(found.tool_name.?.ptr);
    const text_at = @intFromPtr(text.ptr);
    try testing.expect(name_at >= text_at);
    try testing.expect(name_at + found.tool_name.?.len <= text_at + text.len);
}
