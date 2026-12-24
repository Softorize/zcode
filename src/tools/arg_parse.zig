const std = @import("std");

pub fn parseBool(v: []const u8) bool {
    return std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "yes");
}

pub fn parseUsize(v: ?[]const u8, fallback: usize) usize {
    const raw = v orelse return fallback;
    return std.fmt.parseInt(usize, raw, 10) catch fallback;
}

pub fn getArg(input_args: []const u8, key: []const u8) ?[]const u8 {
    return getArgDepth(input_args, key, 0);
}

/// permissions-settings-007: the argument names a file tool reads its target
/// path from, in the ONE resolution order the whole product uses. `path` is
/// zcode's own name; `file_path` and `notebook_path` are the reference
/// schema's names, which models trained on it emit.
///
/// The dispatcher's handlers and `core/permission_rules`'s path matcher both
/// resolve through this list. They used to carry their own copies in
/// different orders, which meant a call could name two of these keys and have
/// the gate approve one file while the dispatcher opened the other.
pub const PATH_ARG_KEYS = [_][]const u8{ "path", "file_path", "notebook_path" };

/// The path argument of `input_args`, resolved in `PATH_ARG_KEYS` order.
pub fn primaryPathArg(input_args: []const u8) ?[]const u8 {
    for (PATH_ARG_KEYS) |key| {
        if (getArg(input_args, key)) |value| return value;
    }
    return null;
}

/// Input fields the product answers to under more than one NAME, each group
/// listed canonical spelling first. `PATH_ARG_KEYS` is the path field's group;
/// it keeps its own name because the handlers reach it through
/// `primaryPathArg` and `core/permission_rules` rejects the whole group as a
/// primary content field.
///
/// A gate that reads only the single name a permission rule spells is evaded
/// by the model naming the field the other way: a `Bash(run_in_background:true)`
/// deny rule never fired on `background: true`, the spelling
/// `tool_dispatch.handleShell` records that models "consistently emit", so the
/// call ran in the background the operator had denied. This is the same hazard
/// `PATH_ARG_KEYS` exists to prevent, one field at a time.
///
/// So both ends read the same table: a handler that resolves a field in one
/// ordered lookup goes through `primaryAliasArg`, and
/// `permission_rules.paramRuleMatches` matches a `Tool(param:value)` rule when
/// ANY spelling in the named field's group carries a matching value. The order
/// inside a group is therefore the handlers' resolution order. The one group
/// no handler can resolve this way is the shell timeout: `handleShell` reads
/// `timeout_seconds` and `timeout_ms`/`timeout` as two differently-scaled
/// quantities, not one value, which is precisely why the gate must not assume
/// a single key either.
pub const ARG_ALIAS_GROUPS = [_][]const []const u8{
    &PATH_ARG_KEYS,
    &.{ "run_in_background", "background" },
    &.{ "subagent_type", "agent" },
    &.{ "taskId", "id", "shell_id", "bash_id" },
    &.{ "timeout", "timeout_ms", "timeout_seconds" },
};

/// The alias group `name` belongs to, or null when the field has exactly one
/// spelling and a plain `getArg` is the whole resolution.
pub fn aliasGroup(name: []const u8) ?[]const []const u8 {
    for (ARG_ALIAS_GROUPS) |group| {
        for (group) |alias| {
            if (std.mem.eql(u8, alias, name)) return group;
        }
    }
    return null;
}

/// The value of the field `name` names, resolved across its alias group in
/// `ARG_ALIAS_GROUPS` order (canonical spelling first).
pub fn primaryAliasArg(input_args: []const u8, name: []const u8) ?[]const u8 {
    const group = aliasGroup(name) orelse return getArg(input_args, name);
    for (group) |alias| {
        if (getArg(input_args, alias)) |value| return value;
    }
    return null;
}

fn getArgDepth(input_args: []const u8, key: []const u8, depth: usize) ?[]const u8 {
    var it = PairIterator.init(input_args);
    while (it.next()) |pair| {
        if (std.mem.eql(u8, pair.key, key)) return pair.value;
        if (depth < 4 and isArgumentContainerKey(pair.key)) {
            if (unwrapObjectBody(pair.value)) |nested| {
                if (getArgDepth(nested, key, depth + 1)) |nested_match| return nested_match;
            }
        }
    }
    return null;
}

/// One top-level `key=value` pair out of a flattened tool-arg blob, as
/// borrowed sub-slices of the input (no allocation, no un-escaping -- the
/// zero-copy contract `getArg` has always had).
pub const Pair = struct {
    key: []const u8,
    value: []const u8,
    /// True when the pair arrived in the lossless length-prefixed form, so
    /// `value` is byte-exact rather than scanner-delimited.
    length_prefixed: bool,
};

/// Walk the top-level pairs of a flattened tool-arg blob, in order.
///
/// This holds the scanner that used to be inlined in `getArgDepth`, which is
/// now a search over it. Anything that needs to see *all* the arguments rather
/// than look one up -- rebuilding them as the JSON object a hook's stdin
/// payload documents, for instance -- must walk them through here as well:
/// see `policy/policy.zig`'s `parseArgValue` doc comment for what a second,
/// stale decoder of this encoding cost the last time there were two.
pub const PairIterator = struct {
    input: []const u8,
    i: usize = 0,

    pub fn init(input_args: []const u8) PairIterator {
        return .{ .input = input_args };
    }

    pub fn next(self: *PairIterator) ?Pair {
        const input_args = self.input;
        while (self.i < input_args.len) {
            while (self.i < input_args.len and (input_args[self.i] == ';' or input_args[self.i] == ',' or input_args[self.i] == '\n' or std.ascii.isWhitespace(input_args[self.i]))) : (self.i += 1) {}
            if (self.i >= input_args.len) break;

            const start = self.i;

            // Length-prefixed pair (`key#<len>=<len raw bytes>`) -- the
            // lossless form `core/parse_helpers.writeKvPair` emits for any
            // value the scanner below would truncate. Checked before the
            // scanner so the payload is never searched for separators: a
            // `content` holding `;`, a newline or a quote comes back
            // byte-identical instead of being cut at the first one.
            if (scanLengthPrefixedPair(input_args, start)) |pair| {
                self.i = pair.end;
                if (self.i < input_args.len and (input_args[self.i] == ';' or input_args[self.i] == ',' or input_args[self.i] == '\n')) self.i += 1;
                return .{ .key = pair.key, .value = pair.value, .length_prefixed = true };
            }

            var i = start;
            var nesting: usize = 0;
            var in_string = false;
            var quote: u8 = 0;
            scan: while (i < input_args.len) : (i += 1) {
                const ch = input_args[i];
                if (in_string) {
                    if (ch == '\\' and i + 1 < input_args.len) {
                        i += 1;
                        continue;
                    }
                    if (ch == quote) {
                        in_string = false;
                        quote = 0;
                    }
                    continue;
                }

                switch (ch) {
                    '"', '\'' => {
                        in_string = true;
                        quote = ch;
                    },
                    '[', '{', '(' => nesting += 1,
                    ']', '}', ')' => {
                        if (nesting > 0) nesting -= 1;
                    },
                    ';', ',', '\n' => {
                        if (nesting == 0) break :scan;
                    },
                    else => {},
                }
            }

            // Recovery path: if an unclosed quote swallowed the rest of the input,
            // the scan above will have walked all the way to the end and every
            // subsequent `,`/`;` was ignored. Rewind to `start` and find the real
            // top-level separator without string handling so later keys remain
            // discoverable. Without this, a malformed payload like
            // `name="unclosed, model=gpt-4` would make `model` silently unfindable.
            if (in_string and i == input_args.len) {
                i = start;
                var recover_nest: usize = 0;
                while (i < input_args.len) : (i += 1) {
                    const ch = input_args[i];
                    switch (ch) {
                        '[', '{', '(' => recover_nest += 1,
                        ']', '}', ')' => {
                            if (recover_nest > 0) recover_nest -= 1;
                        },
                        ';', ',', '\n' => {
                            if (recover_nest == 0) break;
                        },
                        else => {},
                    }
                }
            }

            self.i = i;
            const pair = std.mem.trim(u8, input_args[start..i], " \t");
            const sep = std.mem.indexOfScalar(u8, pair, '=') orelse std.mem.indexOfScalar(u8, pair, ':') orelse {
                if (self.i < input_args.len) self.i += 1;
                continue;
            };
            const k = std.mem.trim(u8, pair[0..sep], " \t\"'");
            const v = trimOuterQuotes(std.mem.trim(u8, pair[sep + 1 ..], " \t"));
            if (self.i < input_args.len and (input_args[self.i] == ';' or input_args[self.i] == ',' or input_args[self.i] == '\n')) self.i += 1;
            return .{ .key = k, .value = v, .length_prefixed = false };
        }
        return null;
    }
};

/// One pair in the length-prefixed form `key#<len>=<len raw bytes>`.
pub const LengthPrefixedPair = struct {
    key: []const u8,
    /// Borrowed sub-slice of the input: the payload verbatim, with no
    /// un-escaping and therefore no allocation.
    value: []const u8,
    /// Index one past the last payload byte.
    end: usize,
};

/// Recognise `key#<len>=` at `start` and hand back the exact `<len>`
/// bytes that follow.
///
/// This is the half of the lossless tool-arg round-trip that lives on
/// the read side; `core/parse_helpers.zig` documents the encoding and
/// why escaping could not be used instead (getArg returns borrowed
/// slices and has no allocator).
///
/// Returns null for anything that is not unambiguously this form, so a
/// hand-written text-mode `k=v` blob -- or a JSON-ish `"k":"v"` one --
/// still takes the scanner path. The payload is required to end either
/// at the end of the input or on a top-level separator; that boundary
/// check is what keeps a legacy value that merely happens to look like
/// `foo#3=bar...` from being misread as length-prefixed.
///
/// Public because `core/args_json.zig` walks the same blob to rebuild a
/// JSON object from it (`tool_use.input` on the SDK wire, and the whole
/// `StructuredOutput` document). Re-splitting a segment on its first
/// `=` the way it used to turned `summary#8=one, two;` into the key
/// `summary#8` with the value `one` -- wrong key, value cut at the
/// comma -- so that walker has to recognise this form, and recognising
/// it means calling this scanner rather than growing a second copy of
/// it that would drift.
pub fn scanLengthPrefixedPair(input: []const u8, start: usize) ?LengthPrefixedPair {
    var i = start;
    while (i < input.len) : (i += 1) {
        switch (input[i]) {
            '=' => break,
            // `:` is the other key/value separator getArg accepts (JSON-ish
            // text mode) and a quote means a quoted key -- the encoder
            // emits neither, so seeing one rules out this form.
            ':', ';', ',', '\n', '"', '\'' => return null,
            else => {},
        }
    }
    if (i >= input.len) return null;

    const head = input[start..i];
    // Split on the *last* marker so a key that legitimately contains one
    // (`item#1`) still resolves: the encoder force-prefixes those.
    const marker = std.mem.lastIndexOfScalar(u8, head, '#') orelse return null;
    const pair_key = head[0..marker];
    const digits = head[marker + 1 ..];
    // 12 digits caps the count at ~1e12, far past the 1 MiB per-value
    // parse bound, and keeps parseInt away from usize overflow.
    if (pair_key.len == 0 or digits.len == 0 or digits.len > 12) return null;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    const declared_len = std.fmt.parseInt(usize, digits, 10) catch return null;

    const value_start = i + 1;
    if (declared_len > input.len - value_start) return null;
    const value_end = value_start + declared_len;
    if (value_end < input.len) {
        switch (input[value_end]) {
            ';', ',', '\n' => {},
            else => return null,
        }
    }

    return .{ .key = pair_key, .value = input[value_start..value_end], .end = value_end };
}

fn trimOuterQuotes(value: []const u8) []const u8 {
    if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or (value[0] == '\'' and value[value.len - 1] == '\''))) {
        return value[1 .. value.len - 1];
    }
    return value;
}

fn unwrapObjectBody(value: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len >= 2 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') {
        return trimmed[1 .. trimmed.len - 1];
    }

    const unquoted = trimOuterQuotes(trimmed);
    if (unquoted.len >= 2 and unquoted[0] == '{' and unquoted[unquoted.len - 1] == '}') {
        return unquoted[1 .. unquoted.len - 1];
    }

    return null;
}

fn isArgumentContainerKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "args") or
        std.mem.eql(u8, key, "arguments") or
        std.mem.eql(u8, key, "payload") or
        std.mem.eql(u8, key, "parameters") or
        std.mem.eql(u8, key, "input") or
        std.mem.eql(u8, key, "schema");
}

/// True when a bash tool-call args blob asks for its own sandbox to be turned
/// off -- the model-facing `dangerouslyDisableSandbox` boolean on the
/// `Bash`/`shell` schema, which the argument flattening has already reduced to
/// `dangerouslyDisableSandbox=true` by the time any gate sees it.
///
/// This lives next to the parser because two modules have to agree about it:
/// `policy.classifyTool` prices a call carrying the flag at HIGH so the user is
/// always asked, and `agent_tools.resolveBashSandboxProfile` is what actually
/// swaps in the `danger-full-access` profile. If those two ever disagreed about
/// which spellings of "true" count, a call could take the profile without
/// taking the prompt -- exactly the hole the HIGH classification exists to
/// close. One predicate, one answer.
pub fn sandboxDisableRequested(args: []const u8) bool {
    const raw = getArg(args, "dangerouslyDisableSandbox") orelse return false;
    return parseBool(raw);
}

const testing = std.testing;

test "sandboxDisableRequested recognizes every spelling parseBool accepts" {
    try testing.expect(sandboxDisableRequested("command=ls,dangerouslyDisableSandbox=true"));
    try testing.expect(sandboxDisableRequested("command=ls,dangerouslyDisableSandbox=1"));
    try testing.expect(sandboxDisableRequested("command=ls,dangerouslyDisableSandbox=yes"));
    try testing.expect(!sandboxDisableRequested("command=ls,dangerouslyDisableSandbox=false"));
    try testing.expect(!sandboxDisableRequested("command=ls"));
}

test "parse key value args" {
    try testing.expectEqualStrings("src/main.zig", getArg("path=src/main.zig;append=false", "path").?);
    try testing.expectEqualStrings("[\"Approve\",\"Discuss\"]", getArg("question=\"Continue?\",choices=[\"Approve\",\"Discuss\"]", "choices").?);
    try testing.expectEqualStrings("README.md", getArg("\"path\":\"README.md\", \"max_bytes\":1024", "path").?);
    try testing.expectEqualStrings("ollama --version", getArg("schema={\"command\":\"ollama --version\",\"timeout_seconds\":10}", "command").?);
    try testing.expectEqualStrings("ls", getArg("args={\"schema\":{\"command\":\"ls\"}}", "command").?);
    try testing.expect(getArg("x=1", "missing") == null);
}

test "unclosed quote recovery lets later args parse" {
    // Without the recovery pass, the unclosed `"` in the first pair would
    // swallow the rest of the input and `model`/`other` would be invisible.
    const input = "name=\"unclosed, model=gpt-4, other=x";
    try testing.expectEqualStrings("gpt-4", getArg(input, "model").?);
    try testing.expectEqualStrings("x", getArg(input, "other").?);
}

test "length-prefixed pair returns a payload full of separators verbatim" {
    // These are the exact bytes the flattener emits for
    // Write(file_path="src/foo.zig", content="const std = @import(\"std\");\n...").
    // Before the length prefix existed the value was written raw and the
    // `;` inside `@import("std");` ended the pair, so the tool wrote 26
    // of the 50 bytes and still reported "created src/foo.zig".
    const input = "file_path=src/foo.zig;content#50=const std = @import(\"std\");\npub fn main() void {}\n;";
    try testing.expectEqualStrings("src/foo.zig", getArg(input, "file_path").?);
    try testing.expectEqualStrings(
        "const std = @import(\"std\");\npub fn main() void {}\n",
        getArg(input, "content").?,
    );

    // The same pair without the byte count -- the exact text the
    // flattener used to emit. Pinned here so the reason the prefix
    // exists stays visible: the scanner has no way to know the `;` after
    // `@import("std")` belongs to the value, and stops there.
    const unprefixed = "file_path=src/foo.zig;content=const std = @import(\"std\");\npub fn main() void {}\n";
    try testing.expectEqualStrings("const std = @import(\"std\")", getArg(unprefixed, "content").?);
}

test "keys after a length-prefixed payload stay findable" {
    // The Edit case: `old_string` carries `;` and a newline, and
    // `new_string` sits behind it. The scanner used to stop at the first
    // `;` inside old_string, which both truncated it and (because the
    // remainder still looked like pairs) let a *different* edit through.
    const input = "old_string#13=a = 1;\nb = 2;;new_string#13=a = 3;\nb = 4;;replace_all=false";
    try testing.expectEqualStrings("a = 1;\nb = 2;", getArg(input, "old_string").?);
    try testing.expectEqualStrings("a = 3;\nb = 4;", getArg(input, "new_string").?);
    try testing.expectEqualStrings("false", getArg(input, "replace_all").?);
}

test "length-prefixed payload may contain quotes, backslashes and UTF-8" {
    const payload = "\xce\xb1, \xce\xb2;\n\xce\xb3 \\ \xce\xb4 \"\xce\xb5\"";
    try testing.expectEqual(@as(usize, 20), payload.len);
    const input = "content#20=" ++ "\xce\xb1, \xce\xb2;\n\xce\xb3 \\ \xce\xb4 \"\xce\xb5\"" ++ ";after=tail";
    try testing.expectEqualStrings(payload, getArg(input, "content").?);
    try testing.expectEqualStrings("tail", getArg(input, "after").?);
}

test "text that only looks length-prefixed falls back to the scanner" {
    // `foo#3=barbaz` declares 3 bytes but byte 3 of the payload is `b`,
    // not a top-level separator, so the boundary check rejects the
    // length-prefixed reading and the legacy scanner returns the whole
    // value. This is what keeps hand-written text-mode args safe.
    try testing.expectEqualStrings("barbaz", getArg("foo#3=barbaz", "foo#3").?);
    // A non-numeric count is not the length-prefixed form at all.
    try testing.expectEqualStrings("v", getArg("key#x=v", "key#x").?);
    // A count that runs past the end of the input is rejected too.
    try testing.expectEqualStrings("ab", getArg("k#99=ab", "k#99").?);
}

test "length-prefixed container keys still recurse into nested objects" {
    // `schema` is an argument-container key: getArg unwraps the object
    // body and searches inside it. That has to keep working when the
    // container value took the length-prefixed path.
    const nested = "{\"command\":\"echo hi;\"}";
    const input = "schema#22={\"command\":\"echo hi;\"};tail=1";
    try testing.expectEqual(@as(usize, 22), nested.len);
    try testing.expectEqualStrings("echo hi;", getArg(input, "command").?);
    try testing.expectEqualStrings("1", getArg(input, "tail").?);
}

test "Write content survives the JSON flatten -> getArg round-trip byte-identically" {
    // Full path: the `input` object of an Anthropic tool_use block,
    // serialized to a JSON string, through parseArgumentsField (what
    // parse_json.parseNativeToolCallsJson calls) and back out of getArg.
    const parse_helpers = @import("../core/parse_helpers.zig");

    const args_json =
        \\{"file_path":"src/foo.zig","content":"const std = @import(\"std\");\npub fn main() void {}\n"}
    ;
    const flat = try parse_helpers.parseArgumentsField(testing.allocator, .{ .string = args_json });
    defer testing.allocator.free(flat);

    // Pin the wire shape so a future refactor cannot quietly go back to
    // the raw form.
    try testing.expectEqualStrings(
        "file_path=src/foo.zig;content#50=const std = @import(\"std\");\npub fn main() void {}\n;",
        flat,
    );

    try testing.expectEqualStrings("src/foo.zig", getArg(flat, "file_path").?);
    const content = getArg(flat, "content").?;
    try testing.expectEqualStrings("const std = @import(\"std\");\npub fn main() void {}\n", content);
    try testing.expectEqual(@as(usize, 50), content.len);
}

test "Edit old_string/new_string survive the round-trip independently" {
    const parse_helpers = @import("../core/parse_helpers.zig");

    const args_json =
        \\{"file_path":"src/x.zig","old_string":"a = 1;\nb = 2;","new_string":"a = 3;\nb = 4;","replace_all":false}
    ;
    const flat = try parse_helpers.parseArgumentsField(testing.allocator, .{ .string = args_json });
    defer testing.allocator.free(flat);

    try testing.expectEqualStrings("src/x.zig", getArg(flat, "file_path").?);
    try testing.expectEqualStrings("a = 1;\nb = 2;", getArg(flat, "old_string").?);
    try testing.expectEqualStrings("a = 3;\nb = 4;", getArg(flat, "new_string").?);
    try testing.expectEqualStrings("false", getArg(flat, "replace_all").?);
}

test "round-trip preserves embedded quotes, backslashes, commas and UTF-8" {
    const parse_helpers = @import("../core/parse_helpers.zig");

    const args_json =
        \\{"content":"\u03b1, \u03b2;\n\u03b3 \\ \u03b4 \"\u03b5\"\ttab","path":"docs/\u00e9t\u00e9.md"}
    ;
    const flat = try parse_helpers.parseArgumentsField(testing.allocator, .{ .string = args_json });
    defer testing.allocator.free(flat);

    try testing.expectEqualStrings(
        "\xce\xb1, \xce\xb2;\n\xce\xb3 \\ \xce\xb4 \"\xce\xb5\"\ttab",
        getArg(flat, "content").?,
    );
    try testing.expectEqualStrings("docs/\xc3\xa9t\xc3\xa9.md", getArg(flat, "path").?);
}

test "plain values still flatten to the bare readable key=value form" {
    // The length prefix is only spent where it is needed: simple scalar
    // args and well-formed JSON containers (MultiEdit's `edits`, AskUser's
    // `choices`) stay readable in traces and permission prompts.
    const parse_helpers = @import("../core/parse_helpers.zig");

    const args_json =
        \\{"command":"ollama --version","timeout_seconds":10,"choices":["Approve","Discuss"]}
    ;
    const flat = try parse_helpers.parseArgumentsField(testing.allocator, .{ .string = args_json });
    defer testing.allocator.free(flat);

    try testing.expectEqualStrings(
        "command=ollama --version;timeout_seconds=10;choices=[\"Approve\",\"Discuss\"]",
        flat,
    );
    try testing.expectEqualStrings("ollama --version", getArg(flat, "command").?);
    try testing.expectEqualStrings("[\"Approve\",\"Discuss\"]", getArg(flat, "choices").?);
}

test "MultiEdit edits array with separator-bearing strings round-trips" {
    // MultiEdit's `edits` is a JSON array, which is self-delimiting for
    // the scanner, so it stays bare -- but the payload it carries must
    // still come back intact for file_tool.multiEdit to re-parse.
    const parse_helpers = @import("../core/parse_helpers.zig");

    const args_json =
        \\{"file_path":"a.zig","edits":[{"old_string":"x = 1;\ny = 2;","new_string":"x = 9;"}]}
    ;
    const flat = try parse_helpers.parseArgumentsField(testing.allocator, .{ .string = args_json });
    defer testing.allocator.free(flat);

    const edits = getArg(flat, "edits").?;
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, edits, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(
        "x = 1;\ny = 2;",
        parsed.value.array.items[0].object.get("old_string").?.string,
    );
}

test "PairIterator enumerates every top-level pair in order" {
    var it = PairIterator.init("file_path=/a.txt;content=hello;replace_all=true");
    const first = it.next().?;
    try testing.expectEqualStrings("file_path", first.key);
    try testing.expectEqualStrings("/a.txt", first.value);
    const second = it.next().?;
    try testing.expectEqualStrings("content", second.key);
    try testing.expectEqualStrings("hello", second.value);
    const third = it.next().?;
    try testing.expectEqualStrings("replace_all", third.key);
    try testing.expectEqualStrings("true", third.value);
    try testing.expect(it.next() == null);
}

test "PairIterator flags a length-prefixed pair and returns its payload verbatim" {
    var it = PairIterator.init("file_path=src/foo.zig;content#15=one;\ntwo, three;");
    const first = it.next().?;
    try testing.expect(!first.length_prefixed);
    const second = it.next().?;
    try testing.expect(second.length_prefixed);
    try testing.expectEqualStrings("content", second.key);
    try testing.expectEqualStrings("one;\ntwo, three", second.value);
    try testing.expect(it.next() == null);
}

test "PairIterator yields nothing for input with no key=value pair" {
    var it = PairIterator.init("ls -la");
    try testing.expect(it.next() == null);
    var empty = PairIterator.init("");
    try testing.expect(empty.next() == null);
}

test "PairIterator and getArg agree on a malformed unclosed-quote payload" {
    // The recovery path getArg has always had: an unclosed quote must not make
    // later keys unfindable. The iterator is now the only copy of that scanner,
    // so the two cannot drift apart.
    const input = "name=\"unclosed, model=gpt-4";
    try testing.expectEqualStrings("gpt-4", getArg(input, "model").?);
    var it = PairIterator.init(input);
    var saw_model = false;
    while (it.next()) |pair| {
        if (std.mem.eql(u8, pair.key, "model")) saw_model = true;
    }
    try testing.expect(saw_model);
}
