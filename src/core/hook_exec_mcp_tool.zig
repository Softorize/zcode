//! hooks-permissions-06: execute `mcp_tool` hook types -- a hook action that
//! invokes an already-configured MCP server's tool, rather than running a
//! shell command / prompt / HTTP POST. Mirrors `hook_exec_http.zig`'s shape
//! (an `Outcome` struct, a non-blocking-error degrade path) for the other
//! network-backed hook type.
//!
//! Wiring: `runMcpToolHook` takes an optional `Invoker` callback so this
//! module never has to construct or know about a live MCP client itself.
//! `hooks.zig`'s `mcpToolInvoker` is the real adapter: `hooks.processDef`
//! passes it (bound to `HookContext.mcp_ctx`, an opaque handle onto
//! `mcp.Client`) whenever a live client was threaded through -- which every
//! real, non-test call site in agent_tools.zig/agent_runtime.zig does (both
//! already carry a `*mcp.Client` on their context for the model-facing
//! `mcp_invoke` tool, and now hand the same handle to the hooks layer). With
//! no live client wired (most unit tests, or a hook fired before the client
//! is bound), this degrades to a clear non-blocking error explaining that no
//! bridge is connected -- the hook still reports "ran" (so `once`/dedup
//! semantics behave normally) instead of the entry silently vanishing the
//! way an unparsed `mcp_tool` hook used to (hook_config.zig's
//! `orelse continue`).

const std = @import("std");
const hook_config = @import("hook_config.zig");
const hook_io = @import("hook_io.zig");

/// Outcome of running an `mcp_tool` hook. Mirrors `hook_exec_http.HttpOutcome`:
/// `blocked` means the tool's result carried a blocking stdout-contract
/// signal; a transport/bridge error is a non-blocking error (`ran == true`,
/// `blocked == false`, `error_message` set). All owned slices are duped onto
/// the supplied allocator and freed in `deinit`.
pub const McpToolOutcome = struct {
    ran: bool = false,
    blocked: bool = false,
    reason: ?[]u8 = null,
    additional_context: ?[]u8 = null,
    error_message: ?[]u8 = null,

    pub fn deinit(self: *McpToolOutcome, allocator: std.mem.Allocator) void {
        if (self.reason) |v| allocator.free(v);
        if (self.additional_context) |v| allocator.free(v);
        if (self.error_message) |v| allocator.free(v);
        self.reason = null;
        self.additional_context = null;
        self.error_message = null;
    }
};

/// One flat `path -> value` pair available to `interpolate`, sourced from the
/// hook's own stdin payload fields (e.g. `tool_input.command`, `tool_name`).
pub const Field = struct { path: []const u8, value: []const u8 };

/// Deepest nesting level `buildFields` walks when flattening `tool_input` into
/// dotted paths. The documented form is one level (`${tool_input.file_path}`);
/// a few more cost nothing and keep a nested argument object reachable, while
/// the bound stops a pathological payload from exploding the table.
const max_field_depth: usize = 4;

/// The `path -> value` table `interpolate` resolves `${...}` against, plus the
/// strings it had to allocate to build it (the dotted paths, and any non-string
/// JSON scalar rendered to text). `fields` entries may also borrow from the
/// caller's payload, so the table must not outlive it.
pub const FieldTable = struct {
    fields: []const Field = &.{},
    owned: []const []u8 = &.{},
    allocator: std.mem.Allocator,

    pub fn deinit(self: *FieldTable) void {
        for (self.owned) |s| self.allocator.free(s);
        self.allocator.free(self.owned);
        self.allocator.free(self.fields);
        self.fields = &.{};
        self.owned = &.{};
    }
};

/// Build the substitution table for an `mcp_tool` hook from the hook's own
/// payload. `tool_input_raw` is the tool's arguments in whatever form the
/// dispatch layer carries them -- zcode's internal flattened
/// `key=value;key=value` blob, or already-JSON.
///
/// The table always carries `tool_name` and `tool_input`, and -- whenever the
/// arguments yield an object -- one `tool_input.<key>` entry per scalar member.
/// That dotted form is what the docs name: "String values support `${path}`
/// substitution from the hook's JSON input, such as `"${tool_input.file_path}"`".
/// Without those entries a documented template resolves through
/// `interpolate`'s miss rule and silently substitutes "", so the hook fires,
/// the server is called, and the one value the template asked for is blank.
///
/// The arguments are normalised through `hook_io.toolInputObject`, the same
/// decoding a command hook's stdin `tool_input` goes through, so a path that
/// resolves here is exactly a field a command hook could have read -- the two
/// cannot drift. Arguments that yield no object (a bare non-pair blob, or an
/// empty one) contribute no dotted entries, and every `${tool_input.x}` then
/// misses and resolves to "" like any other unknown path.
pub fn buildFields(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    tool_input_raw: []const u8,
) !FieldTable {
    var fields: std.ArrayList(Field) = .empty;
    var owned: std.ArrayList([]u8) = .empty;
    errdefer {
        for (owned.items) |s| allocator.free(s);
        owned.deinit(allocator);
        fields.deinit(allocator);
    }

    try fields.append(allocator, .{ .path = "tool_name", .value = tool_name });

    const object_json = hook_io.toolInputObject(allocator, tool_input_raw) catch null;
    if (object_json) |json| {
        try owned.append(allocator, json);
        // `${tool_input}` is the whole input as the hook's JSON input spells
        // it, not zcode's internal blob -- paths resolve against the former.
        try fields.append(allocator, .{ .path = "tool_input", .value = json });
        if (@import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, json, .{})) |parsed| {
            var p = parsed;
            defer p.deinit();
            if (p.value == .object) {
                try expandObject(allocator, &fields, &owned, "tool_input", p.value.object, 0);
            }
        } else |_| {}
    } else {
        // No object to be had; the raw argument text is still the best answer
        // for `${tool_input}`, exactly as the stdin payload carries it.
        try fields.append(allocator, .{ .path = "tool_input", .value = tool_input_raw });
    }

    return .{
        .fields = try fields.toOwnedSlice(allocator),
        .owned = try owned.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Emit one `<prefix>.<key>` field per member of `obj`, recursing into nested
/// objects up to `max_field_depth`. Every emitted path, and every value that is
/// not already a borrowable string, is duped onto `owned` -- the parsed JSON is
/// freed as soon as `buildFields` returns.
fn expandObject(
    allocator: std.mem.Allocator,
    fields: *std.ArrayList(Field),
    owned: *std.ArrayList([]u8),
    prefix: []const u8,
    obj: std.json.ObjectMap,
    depth: usize,
) !void {
    var it = obj.iterator();
    while (it.next()) |entry| {
        const path = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ prefix, entry.key_ptr.* });
        try owned.append(allocator, path);
        switch (entry.value_ptr.*) {
            .string, .number_string => |s| {
                const value = try allocator.dupe(u8, s);
                try owned.append(allocator, value);
                try fields.append(allocator, .{ .path = path, .value = value });
            },
            .integer => |n| {
                const value = try std.fmt.allocPrint(allocator, "{d}", .{n});
                try owned.append(allocator, value);
                try fields.append(allocator, .{ .path = path, .value = value });
            },
            .float => |n| {
                const value = try std.fmt.allocPrint(allocator, "{d}", .{n});
                try owned.append(allocator, value);
                try fields.append(allocator, .{ .path = path, .value = value });
            },
            .bool => |b| try fields.append(allocator, .{ .path = path, .value = if (b) "true" else "false" }),
            .null => try fields.append(allocator, .{ .path = path, .value = "" }),
            // A nested object is reachable one level deeper; the container
            // itself has no scalar text, so only its members get entries.
            .object => |nested| {
                if (depth + 1 < max_field_depth) {
                    try expandObject(allocator, fields, owned, path, nested, depth + 1);
                }
            },
            // There is no documented index syntax for arrays, so an array
            // member contributes no path of its own.
            .array => {},
        }
    }
}

/// Result an `Invoker` reports back for one tool call. `output` is owned by
/// the caller of `Invoker` (duped onto the allocator passed to it).
pub const InvokeResult = struct {
    output: []u8,
    is_error: bool = false,
};

/// Signature for a live MCP-tool invoker: call `tool` on `server` with the
/// (already-interpolated) JSON `input_json`, honoring `timeout_ms`. `ctx`
/// carries whatever handle the caller needs (the live client registry); this
/// module never constructs one itself -- see the header scope note.
pub const Invoker = *const fn (
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
    server: []const u8,
    tool: []const u8,
    input_json: []const u8,
    timeout_ms: u64,
) anyerror!InvokeResult;

/// Interpolate `${path}` placeholders in an mcp_tool hook's `input` JSON
/// template using the flat fields parsed out of the hook's own stdin payload
/// (mirrors the http hook's `${VAR}` env interpolation, but sourced from the
/// hook payload instead of the process environment). A `${path}` with no
/// match in `fields` resolves to "" rather than being left literal -- the
/// same undefined-reference behavior `hook_exec_http.interpolateEnvVars`
/// uses. A bare `$` or an unterminated `${` is copied through literally.
/// Caller owns the returned slice.
///
/// `template` is a JSON object (hook_config re-serializes the hook's `input`),
/// and the docs put the placeholder in a *string* value, so a substitution
/// almost always lands inside a JSON string literal. Pasting a raw value there
/// would break the document the moment the value carries a quote, a backslash
/// or a newline -- and `${tool_input.file_path}`, the documented example, is
/// exactly the kind of value that can. So string-literal state is tracked
/// while scanning and a value landing inside one is JSON-escaped; a
/// placeholder outside any literal (`{"n":${tool_input.count}}`) still
/// substitutes raw so a numeric template keeps working.
pub fn interpolate(allocator: std.mem.Allocator, template: []const u8, fields: []const Field) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var in_string = false;
    var i: usize = 0;
    while (i < template.len) {
        const c = template[i];
        // Inside a literal, a backslash escape is copied as a unit so an
        // escaped quote does not flip the state.
        if (in_string and c == '\\' and i + 1 < template.len) {
            try out.appendSlice(allocator, template[i .. i + 2]);
            i += 2;
            continue;
        }
        if (c == '"') {
            in_string = !in_string;
            try out.append(allocator, c);
            i += 1;
            continue;
        }
        if (c == '$' and i + 1 < template.len and template[i + 1] == '{') {
            const close = std.mem.indexOfScalarPos(u8, template, i + 2, '}') orelse {
                try out.append(allocator, c);
                i += 1;
                continue;
            };
            const path = template[i + 2 .. close];
            const value = lookup(fields, path) orelse "";
            if (in_string) {
                try appendJsonEscaped(&out, allocator, value);
            } else {
                try out.appendSlice(allocator, value);
            }
            i = close + 1;
            continue;
        }
        try out.append(allocator, c);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Append `s` escaped for the inside of a JSON string literal.
fn appendJsonEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(allocator, "\\\""),
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        '\r' => try out.appendSlice(allocator, "\\r"),
        '\t' => try out.appendSlice(allocator, "\\t"),
        0x08 => try out.appendSlice(allocator, "\\b"),
        0x0c => try out.appendSlice(allocator, "\\f"),
        else => {
            if (c < 0x20) {
                const hex = "0123456789abcdef";
                try out.appendSlice(allocator, "\\u00");
                try out.append(allocator, hex[(c >> 4) & 0xf]);
                try out.append(allocator, hex[c & 0xf]);
            } else {
                try out.append(allocator, c);
            }
        },
    };
}

fn lookup(fields: []const Field, path: []const u8) ?[]const u8 {
    for (fields) |f| {
        if (std.mem.eql(u8, f.path, path)) return f.value;
    }
    return null;
}

/// Run an `mcp_tool` hook. `def.mcp_input_json` (when set) is interpolated
/// against `fields` before being handed to `invoker`. With `invoker == null`
/// (no live registry wired -- today's only real call site), this degrades to
/// a documented non-blocking no-op rather than silently doing nothing.
pub fn runMcpToolHook(
    allocator: std.mem.Allocator,
    def: hook_config.HookDef,
    fields: []const Field,
    timeout_ms: u64,
    invoker: ?Invoker,
    invoker_ctx: ?*anyopaque,
) !McpToolOutcome {
    if (def.mcp_server.len == 0 or def.mcp_tool.len == 0) {
        return .{ .ran = true, .error_message = try allocator.dupe(u8, "mcp_tool hook is missing its \"server\"/\"tool\" fields") };
    }

    const input_json = if (def.mcp_input_json.len > 0)
        try interpolate(allocator, def.mcp_input_json, fields)
    else
        try allocator.dupe(u8, "{}");
    defer allocator.free(input_json);

    const inv = invoker orelse {
        return .{
            .ran = true,
            .error_message = try std.fmt.allocPrint(
                allocator,
                "mcp_tool hook {s}/{s} did not run: no MCP tool bridge is connected in this build",
                .{ def.mcp_server, def.mcp_tool },
            ),
        };
    };

    const result = inv(invoker_ctx.?, allocator, def.mcp_server, def.mcp_tool, input_json, timeout_ms) catch |err| {
        return .{
            .ran = true,
            .error_message = try std.fmt.allocPrint(
                allocator,
                "mcp_tool hook {s}/{s} failed: {s}",
                .{ def.mcp_server, def.mcp_tool, @errorName(err) },
            ),
        };
    };
    defer allocator.free(result.output);

    if (result.is_error) {
        return .{ .ran = true, .error_message = try allocator.dupe(u8, result.output) };
    }
    var parsed = hook_io.parseOutput(allocator, result.output);
    defer parsed.deinit();

    const decision_block = if (parsed.output.decision) |d| std.ascii.eqlIgnoreCase(d, "block") else false;
    const denied = parsed.output.permission_decision == .deny;
    if (decision_block or denied) {
        const reason = parsed.output.reason orelse result.output;
        return .{ .ran = true, .blocked = true, .reason = try allocator.dupe(u8, reason) };
    }
    if (parsed.output.additional_context) |ac| {
        return .{ .ran = true, .additional_context = try allocator.dupe(u8, ac) };
    }
    return .{ .ran = true };
}

const testing = std.testing;

test "interpolate substitutes known paths and blanks unknown ones" {
    const fields = [_]Field{
        .{ .path = "tool_input.command", .value = "git status" },
        .{ .path = "tool_name", .value = "Bash" },
    };
    const out = try interpolate(testing.allocator, "{\"q\":\"${tool_input.command}\",\"who\":\"${tool_name}\",\"x\":\"${missing}\"}", &fields);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("{\"q\":\"git status\",\"who\":\"Bash\",\"x\":\"\"}", out);
}

test "buildFields exposes the documented dotted tool_input paths" {
    var table = try buildFields(
        testing.allocator,
        "Write",
        \\{"file_path":"/w/note.txt","content":"ok\n","count":3,"ratio":1.5,"flag":true,"nothing":null}
        ,
    );
    defer table.deinit();

    try testing.expectEqualStrings("Write", lookup(table.fields, "tool_name").?);
    // The whole-blob entry survives for a template that wants it.
    try testing.expect(lookup(table.fields, "tool_input") != null);
    // The documented dotted form resolves instead of missing.
    try testing.expectEqualStrings("/w/note.txt", lookup(table.fields, "tool_input.file_path").?);
    try testing.expectEqualStrings("ok\n", lookup(table.fields, "tool_input.content").?);
    try testing.expectEqualStrings("3", lookup(table.fields, "tool_input.count").?);
    try testing.expectEqualStrings("true", lookup(table.fields, "tool_input.flag").?);
    try testing.expectEqualStrings("", lookup(table.fields, "tool_input.nothing").?);
    try testing.expect(lookup(table.fields, "tool_input.ratio") != null);
    // An unknown path still misses, so `interpolate` blanks it.
    try testing.expect(lookup(table.fields, "tool_input.nope") == null);
}

test "buildFields resolves dotted paths from zcode's flattened tool-arg blob" {
    // This is the form `HookContext.tool_args` actually carries -- not JSON.
    // A table built only from a JSON parse misses every dotted path here, which
    // is what made `${tool_input.file_path}` substitute "" in practice.
    var table = try buildFields(testing.allocator, "Write", "file_path=/w/note.txt;content=ok");
    defer table.deinit();

    try testing.expectEqualStrings("/w/note.txt", lookup(table.fields, "tool_input.file_path").?);
    try testing.expectEqualStrings("ok", lookup(table.fields, "tool_input.content").?);
    // `${tool_input}` is the input as the hook's JSON input spells it.
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, lookup(table.fields, "tool_input").?, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/w/note.txt", parsed.value.object.get("file_path").?.string);
}

test "buildFields reaches a nested object and tolerates a non-object tool_input" {
    var nested = try buildFields(testing.allocator, "Edit", "{\"opts\":{\"dry_run\":false}}");
    defer nested.deinit();
    try testing.expectEqualStrings("false", lookup(nested.fields, "tool_input.opts.dry_run").?);

    // A blob with no `key=value` pair at all yields no object, so it
    // contributes no dotted entries; the flat entries are still there and
    // `${tool_input}` still carries the argument text.
    var bare = try buildFields(testing.allocator, "Read", "not pair shaped");
    defer bare.deinit();
    try testing.expectEqualStrings("Read", lookup(bare.fields, "tool_name").?);
    try testing.expectEqualStrings("not pair shaped", lookup(bare.fields, "tool_input").?);
    try testing.expect(lookup(bare.fields, "tool_input.x") == null);

    var empty = try buildFields(testing.allocator, "Read", "");
    defer empty.deinit();
    try testing.expectEqualStrings("", lookup(empty.fields, "tool_input").?);
}

test "buildFields + interpolate render the documented input template" {
    var table = try buildFields(testing.allocator, "Write", "file_path=/w/note.txt");
    defer table.deinit();

    const out = try interpolate(
        testing.allocator,
        "{\"path\":\"/w/mcp-hook.txt\",\"note\":\"${tool_input.file_path}\"}",
        table.fields,
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("{\"path\":\"/w/mcp-hook.txt\",\"note\":\"/w/note.txt\"}", out);

    // The result must still be parseable JSON.
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/w/note.txt", parsed.value.object.get("note").?.string);
}

test "interpolate escapes a substitution landing inside a JSON string literal" {
    const fields = [_]Field{
        .{ .path = "tool_input.file_path", .value = "/w/a\"b\\c\nd.txt" },
        .{ .path = "tool_input.count", .value = "7" },
    };

    // Inside a string literal the value is JSON-escaped, so the template still
    // parses -- a raw paste would have ended the string early.
    const inside = try interpolate(testing.allocator, "{\"note\":\"${tool_input.file_path}\"}", &fields);
    defer testing.allocator.free(inside);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, inside, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/w/a\"b\\c\nd.txt", parsed.value.object.get("note").?.string);

    // Outside any literal the value is substituted raw, so a numeric template
    // keeps producing a number.
    const outside = try interpolate(testing.allocator, "{\"n\":${tool_input.count}}", &fields);
    defer testing.allocator.free(outside);
    try testing.expectEqualStrings("{\"n\":7}", outside);

    // An escaped quote inside the template does not flip the literal state.
    const escaped = try interpolate(testing.allocator, "{\"a\":\"x\\\"y\",\"n\":${tool_input.count}}", &fields);
    defer testing.allocator.free(escaped);
    try testing.expectEqualStrings("{\"a\":\"x\\\"y\",\"n\":7}", escaped);
}

test "interpolate passes through text with no placeholders and tolerates a bare dollar sign" {
    const out = try interpolate(testing.allocator, "plain $ text", &.{});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("plain $ text", out);
}

test "runMcpToolHook with no invoker reports a clear non-blocking error" {
    const def = hook_config.HookDef{
        .event = .pre_tool_use,
        .hook_type = .mcp_tool,
        .mcp_server = "github",
        .mcp_tool = "search_issues",
    };
    var outcome = try runMcpToolHook(testing.allocator, def, &.{}, 5000, null, null);
    defer outcome.deinit(testing.allocator);
    try testing.expect(outcome.ran);
    try testing.expect(!outcome.blocked);
    try testing.expect(outcome.error_message != null);
    try testing.expect(std.mem.indexOf(u8, outcome.error_message.?, "github") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.error_message.?, "search_issues") != null);
}

test "runMcpToolHook rejects a def missing server/tool" {
    const def = hook_config.HookDef{ .event = .pre_tool_use, .hook_type = .mcp_tool };
    var outcome = try runMcpToolHook(testing.allocator, def, &.{}, 5000, null, null);
    defer outcome.deinit(testing.allocator);
    try testing.expect(outcome.ran);
    try testing.expect(!outcome.blocked);
    try testing.expect(outcome.error_message != null);
}

const FakeInvoker = struct {
    var last_server_buf: [64]u8 = undefined;
    var last_server_len: usize = 0;
    var last_input_buf: [256]u8 = undefined;
    var last_input_len: usize = 0;
    var response: []const u8 = "{}";
    var is_error: bool = false;

    fn call(ctx: *anyopaque, allocator: std.mem.Allocator, server: []const u8, tool: []const u8, input_json: []const u8, timeout_ms: u64) anyerror!InvokeResult {
        _ = ctx;
        _ = tool;
        _ = timeout_ms;
        last_server_len = @min(server.len, last_server_buf.len);
        @memcpy(last_server_buf[0..last_server_len], server[0..last_server_len]);
        last_input_len = @min(input_json.len, last_input_buf.len);
        @memcpy(last_input_buf[0..last_input_len], input_json[0..last_input_len]);
        return .{ .output = try allocator.dupe(u8, response), .is_error = is_error };
    }
};

test "runMcpToolHook calls the invoker with interpolated input and maps a deny to blocked" {
    FakeInvoker.response = "{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\"}}";
    FakeInvoker.is_error = false;
    const fields = [_]Field{.{ .path = "tool_input.command", .value = "rm -rf /" }};
    const def = hook_config.HookDef{
        .event = .pre_tool_use,
        .hook_type = .mcp_tool,
        .mcp_server = "policy",
        .mcp_tool = "check",
        .mcp_input_json = "{\"cmd\":\"${tool_input.command}\"}",
    };
    var dummy: u8 = 0;
    var outcome = try runMcpToolHook(testing.allocator, def, &fields, 5000, FakeInvoker.call, @ptrCast(&dummy));
    defer outcome.deinit(testing.allocator);
    try testing.expect(outcome.ran);
    try testing.expect(outcome.blocked);
    try testing.expectEqualStrings("policy", FakeInvoker.last_server_buf[0..FakeInvoker.last_server_len]);
    try testing.expect(std.mem.indexOf(u8, FakeInvoker.last_input_buf[0..FakeInvoker.last_input_len], "rm -rf /") != null);
}
