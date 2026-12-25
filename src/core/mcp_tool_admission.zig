//! Admission control for an MCP server's `tools/list` entries: which of them
//! may go into a request, and what their input schema has to look like first.
//!
//! The Claude API enforces rules on the tool array a request carries, and it
//! enforces them on the WHOLE array: one tool whose name is too long or whose
//! schema it refuses 400s the request, so every turn against that server
//! fails, not just the calls to the bad tool. The documented answer is to
//! settle the question before the tool reaches the wire -- drop the tool when
//! it cannot be fixed, rewrite the schema when it can:
//!
//!   * "Claude Code leaves an MCP tool out of the tools it sends to Claude
//!     when its full name is over 128 characters. The Claude API rejects a
//!     request that includes such a tool, so leaving the tool out keeps the
//!     server's other tools working."
//!   * "If one of your MCP server's tools has an input schema that breaks
//!     either of two rules the API enforces, Claude Code excludes that tool.
//!     The server's other tools are unaffected", the first rule being
//!     "Top-level property names must be 1 to 64 characters long and use only
//!     ASCII letters and digits, `_`, `.`, and `-`".
//!   * "Some MCP servers declare a tool's input schema as a JSON Schema
//!     union, with `anyOf`, `oneOf`, or `allOf` at the top level of the
//!     schema. The Claude API doesn't accept those keywords at the schema
//!     root ... Tools with a root-level combinator stay available. Before
//!     sending the tool to the API, Claude Code flattens the schema into a
//!     single object and prepends a sentence to the tool's description that
//!     tells Claude which parameter groups belong together."
//!
//! Pure and allocator-explicit: nothing here connects, reads the environment
//! or looks at a live session, so every rule is directly testable against a
//! literal schema.
//!
//! Where each half is applied, and why they are not applied in the same
//! place:
//!
//!   * The DROP rules live at the advertise seam
//!     (`tools/tool_schemas.appendMcpToolSchemas`), because a dropped tool is
//!     only absent from the request -- `/mcp` still lists it, which is how an
//!     operator is told to shorten the name.
//!   * The FLATTEN rewrite lives at the parse seam
//!     (`mcp/parsers.parseToolsResponse`), the one place a `tools/list` entry
//!     becomes a `ToolInfo`. It has to happen there rather than at the
//!     advertise seam because the flattened schema is needed TWICE: once for
//!     the wire, and once by `core/mcp_args.buildArgumentsJson`, which
//!     rebuilds a `tools/call`'s `arguments` object out of the schema's root
//!     `properties` map that it reads back through
//!     `Client.cachedToolInputSchema`. Flatten only on the way to the wire
//!     and a root-level `anyOf` leaves no root `properties` behind, so every
//!     argument the model supplied counts as undeclared and is stripped --
//!     the server gets an empty object and the call round-trips doing
//!     nothing.

const std = @import("std");
const parse_helpers = @import("parse_helpers.zig");
const comptime_str = @import("comptime_str.zig");
const std_io = @import("std_io.zig");

/// "Claude Code leaves an MCP tool out of the tools it sends to Claude when
/// its full name is over 128 characters." Measured on the full
/// `mcp__<server>__<tool>` form, which is what the request carries.
pub const max_full_tool_name_chars: usize = 128;

/// "Top-level property names must be 1 to 64 characters long".
pub const max_top_level_property_name_chars: usize = 64;

/// The root-level JSON Schema keywords the Claude API does not accept.
/// Nested inside `properties` they are fine and are sent unchanged.
pub const root_combinators = [_][]const u8{ "allOf", "anyOf", "oneOf" };

/// Why a tool was left out of the tools zcode sends to the API.
pub const Rejection = enum {
    /// The `mcp__<server>__<tool>` form is over `max_full_tool_name_chars`.
    name_too_long,
    /// A top-level property name is empty or over
    /// `max_top_level_property_name_chars`.
    property_name_length,
    /// A top-level property name uses a character outside ASCII letters and
    /// digits, `_`, `.` and `-`.
    property_name_characters,
    /// The schema still declares a combinator at its root. `flatten
    /// RootCombinator` is meant to have rewritten it by now, so reaching
    /// here means no acceptable schema could be produced -- and "When Claude
    /// Code can't produce a schema the API accepts ... the tool is skipped."
    unflattened_root_combinator,

    /// The operator-facing reason, for a log line or a "why is this tool
    /// missing" answer.
    pub fn reason(self: Rejection) []const u8 {
        return switch (self) {
            .name_too_long => "its full name is over 128 characters",
            .property_name_length => "a top-level property name is not 1 to 64 characters long",
            .property_name_characters => "a top-level property name uses a character the API does not allow",
            .unflattened_root_combinator => "its input schema declares a combinator at the schema root",
        };
    }
};

/// Is `c` allowed in a top-level property name? "ASCII letters and digits,
/// `_`, `.`, and `-`".
fn isAllowedPropertyChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or
        c == '_' or c == '.' or c == '-';
}

/// The rule `name` breaks as a top-level property name, or null when it is
/// acceptable. Split out so the rule is testable without a schema around it.
pub fn propertyNameRejection(name: []const u8) ?Rejection {
    if (name.len == 0 or name.len > max_top_level_property_name_chars) return .property_name_length;
    for (name) |c| {
        if (!isAllowedPropertyChar(c)) return .property_name_characters;
    }
    return null;
}

/// Why `full_name` / `schema_json` may not be advertised, or null when the
/// tool may go on the wire.
///
/// `schema_json` is the schema as it will be SENT -- already flattened by
/// `flattenRootCombinator`, so the root `properties` this inspects are the
/// merged ones.
///
/// A schema that does not parse is NOT rejected here. The documented second
/// schema rule (validity against the draft 2020-12 meta-schema) is not
/// implemented, and `parse_helpers.parseJsonBounded` also refuses a schema
/// that is merely nested deeper than our own bound -- so treating an
/// unreadable schema as a rejection would drop tools for a reason the API
/// never gave. Such a tool goes out as before and, if the API refuses it,
/// the request's own error path reports that.
pub fn rejection(
    allocator: std.mem.Allocator,
    full_name: []const u8,
    schema_json: []const u8,
) ?Rejection {
    if (full_name.len > max_full_tool_name_chars) return .name_too_long;

    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, schema_json) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;

    // The flatten pass runs at the parse seam and is best effort, so this
    // seam does not take its success on trust: a root combinator that is
    // still here is one the API would refuse.
    for (root_combinators) |keyword| {
        if (parsed.value.object.get(keyword) != null) return .unflattened_root_combinator;
    }

    const props = parsed.value.object.get("properties") orelse return null;
    if (props != .object) return null;
    var it = props.object.iterator();
    while (it.next()) |entry| {
        if (propertyNameRejection(entry.key_ptr.*)) |r| return r;
    }
    return null;
}

/// A schema whose root-level combinator was flattened away, plus the sentence
/// that goes in front of the tool's description. Caller owns both.
pub const Flattened = struct {
    /// The rewritten schema: a single object, with the combinator keyword
    /// gone and every branch's properties merged into the root.
    json: []u8,
    /// "a sentence to the tool's description that tells Claude which
    /// parameter groups belong together".
    note: []u8,

    pub fn deinit(self: *Flattened, allocator: std.mem.Allocator) void {
        allocator.free(self.json);
        allocator.free(self.note);
        self.* = undefined;
    }
};

/// Flatten a root-level `anyOf` / `oneOf` / `allOf` into a single object, or
/// return null when `schema_json` has no root-level combinator (the common
/// case) and so needs no rewrite.
///
/// What the merge keeps, per the documented rules:
///   * every branch's `properties`, merged into the root's own; on a name
///     collision the first declaration wins, so the root's own property
///     beats a branch's and an earlier branch beats a later one.
///   * `allOf`: "properties from every branch are merged, and each branch's
///     `required` list still applies" -- so the branch `required` names join
///     the root's.
///   * `anyOf` and `oneOf`: "properties from every branch are merged, and
///     each branch's `required` list is described in the tool description" --
///     so the branch `required` names are NOT added to the root's. Marking
///     them required would mean no single branch could ever satisfy the
///     schema.
///
/// Every other root keyword (`description`, `additionalProperties`, `$schema`
/// ...) is carried through untouched, and a combinator nested inside a
/// property's own schema is left exactly as the server wrote it.
///
/// A schema that declares MORE than one root combinator is flattened across
/// all of them. Stopping at the first would still have to strip the others
/// (the API refuses every one of the three at the root), which would lose
/// their branches' properties outright and leave the model unable to supply
/// parameters the server requires.
pub fn flattenRootCombinator(allocator: std.mem.Allocator, schema_json: []const u8) !?Flattened {
    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, schema_json) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;

    // Every root combinator the schema declares, in `root_combinators` order.
    // A keyword whose value is not an array has no branches but still has to
    // be stripped, so it counts as found.
    var found_buf: [root_combinators.len]Combinator = undefined;
    var found: usize = 0;
    for (root_combinators) |keyword| {
        const value = root.get(keyword) orelse continue;
        found_buf[found] = .{
            .keyword = keyword,
            .branches = if (value == .array) value.array.items else &.{},
        };
        found += 1;
    }
    if (found == 0) return null;
    const combinators = found_buf[0..found];

    // Merged `properties`, in declaration order: the root's own first, then
    // each branch's, first declaration winning a name collision. A list, not
    // a map, because declaration order has to survive into the JSON and a
    // tool's property count is small enough that the linear dedup below is
    // cheaper than a hash map.
    var props = std.array_list.Managed(Property).init(allocator);
    defer props.deinit();
    if (root.get("properties")) |own| try appendProperties(&props, own);
    for (combinators) |c| {
        for (c.branches) |branch| {
            if (branch != .object) continue;
            try appendProperties(&props, branch.object.get("properties") orelse continue);
        }
    }

    // Merged `required`. Only `allOf` contributes branch names; see above.
    var required = std.array_list.Managed([]const u8).init(allocator);
    defer required.deinit();
    if (root.get("required")) |own| try appendRequired(&required, own);
    for (combinators) |c| {
        if (!std.mem.eql(u8, c.keyword, "allOf")) continue;
        for (c.branches) |branch| {
            if (branch != .object) continue;
            if (branch.object.get("required")) |req| try appendRequired(&required, req);
        }
    }

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.writeAll("{\"type\":\"object\"");

    // The root's other keywords, untouched. `type` was written just above
    // (the API needs the root to be an object whatever the server declared),
    // `properties` and `required` are written below from the merged lists,
    // and the combinator keywords are dropped -- which is the whole point.
    var root_it = root.iterator();
    while (root_it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "type")) continue;
        if (std.mem.eql(u8, key, "properties") or std.mem.eql(u8, key, "required")) continue;
        if (isRootCombinator(key)) continue;
        try w.print(",{f}:{f}", .{ std.json.fmt(key, .{}), std.json.fmt(entry.value_ptr.*, .{}) });
    }

    try w.writeAll(",\"properties\":{");
    for (props.items, 0..) |prop, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("{f}:{f}", .{ std.json.fmt(prop.name, .{}), std.json.fmt(prop.schema, .{}) });
    }
    try w.writeAll("}");

    if (required.items.len > 0) {
        try w.writeAll(",\"required\":[");
        for (required.items, 0..) |name, i| {
            if (i > 0) try w.writeAll(",");
            try w.print("{f}", .{std.json.fmt(name, .{})});
        }
        try w.writeAll("]");
    }
    try w.writeAll("}");

    const json = try out.toOwnedSlice();
    errdefer allocator.free(json);
    const note = try describeGroups(allocator, combinators);
    return .{ .json = json, .note = note };
}

/// One root-level combinator the schema declared, and its branches (empty
/// when the keyword's value was not an array).
const Combinator = struct {
    keyword: []const u8,
    branches: []const std.json.Value,
};

/// One entry of a merged `properties` map: the name, and the schema the
/// server declared for it (a borrowed value from the parsed document).
const Property = struct {
    name: []const u8,
    schema: std.json.Value,
};

/// Append the entries of a `properties` value, keeping the first declaration
/// of each name.
fn appendProperties(out: *std.array_list.Managed(Property), value: std.json.Value) !void {
    if (value != .object) return;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.name, name)) break;
        } else try out.append(.{ .name = name, .schema = entry.value_ptr.* });
    }
}

fn isRootCombinator(key: []const u8) bool {
    for (root_combinators) |keyword| {
        if (std.mem.eql(u8, key, keyword)) return true;
    }
    return false;
}

/// Append the string entries of a `required` value, skipping names already
/// present so the merged list has no duplicates.
fn appendRequired(out: *std.array_list.Managed([]const u8), value: std.json.Value) !void {
    if (value != .array) return;
    for (value.array.items) |item| {
        if (item != .string) continue;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, item.string)) break;
        } else try out.append(item.string);
    }
}

/// The sentence prepended to the tool's description, naming each branch's
/// parameter group so the model can tell which parameters belong together --
/// information the flattened schema itself can no longer carry for
/// `anyOf`/`oneOf`. One clause per combinator the root declared, so a schema
/// that declared two of them says so.
fn describeGroups(allocator: std.mem.Allocator, combinators: []const Combinator) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    // `defer` (safe after `toOwnedSlice`): an errdefer plus the explicit
    // deinit on the no-clauses path deinit-ed it twice if allocPrint failed.
    defer out.deinit();
    const w = out.writer();

    var clauses: usize = 0;
    for (combinators) |c| {
        var groups = std_io.StringBuilder.init(allocator);
        defer groups.deinit();
        var group_count: usize = 0;
        for (c.branches) |branch| {
            if (branch != .object) continue;
            const names = try describeBranch(allocator, branch.object);
            defer allocator.free(names);
            if (names.len == 0) continue;
            try groups.writer().print(" ({s})", .{names});
            group_count += 1;
        }
        if (group_count == 0) continue;
        if (clauses > 0) try w.writeAll(" ");
        try w.writeAll(if (std.mem.eql(u8, c.keyword, "allOf"))
            "Parameter groups (all of them apply):"
        else if (std.mem.eql(u8, c.keyword, "oneOf"))
            "Parameter groups (supply exactly one of them):"
        else
            "Parameter groups (supply at least one of them):");
        try w.writeAll(groups.items());
        try w.writeAll(".");
        clauses += 1;
    }

    if (clauses == 0) {
        // Nothing nameable in any branch: say the schema was rewritten
        // anyway, so a reader of the tool's description is not left thinking
        // the server's declaration reached the API unchanged.
        return std.fmt.allocPrint(
            allocator,
            "This tool's input schema declared a root-level {s}, which was flattened into one object.",
            .{combinators[0].keyword},
        );
    }
    return out.toOwnedSlice();
}

/// One branch's parameter group as a comma-separated name list: its own
/// `required` names, or -- for a branch that requires nothing -- the
/// properties it declares. Empty when the branch names neither.
fn describeBranch(allocator: std.mem.Allocator, branch: std.json.ObjectMap) ![]u8 {
    const names = branch.get("required") orelse branch.get("properties") orelse return allocator.alloc(u8, 0);
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    var wrote: usize = 0;
    switch (names) {
        .array => for (names.array.items) |item| {
            if (item != .string) continue;
            if (wrote > 0) try out.appendSlice(", ");
            try out.appendSlice(item.string);
            wrote += 1;
        },
        .object => {
            var it = names.object.iterator();
            while (it.next()) |entry| {
                if (wrote > 0) try out.appendSlice(", ");
                try out.appendSlice(entry.key_ptr.*);
                wrote += 1;
            }
        },
        else => {},
    }
    return out.toOwnedSlice();
}

const testing = std.testing;

fn flattenForTest(schema: []const u8) !?Flattened {
    return flattenRootCombinator(testing.allocator, schema);
}

test "a full name at the 128-character ceiling is admitted and one over it is not" {
    const at_limit = comptime_str.repeat("m", 128);
    const over = comptime_str.repeat("m", 129);
    try testing.expectEqual(@as(?Rejection, null), rejection(testing.allocator, at_limit, "{}"));
    try testing.expectEqual(Rejection.name_too_long, rejection(testing.allocator, over, "{}").?);
}

test "a 142-character mcp__ name from a 130-character tool is rejected" {
    // The shape the bench fixture declares: a 130-character tool name on a
    // server called `bench` makes `mcp__bench__<tool>` 142 characters.
    const tool = comptime_str.repeat("e", 130);
    const full = "mcp__bench__" ++ tool;
    try testing.expectEqual(@as(usize, 142), full.len);
    try testing.expectEqual(Rejection.name_too_long, rejection(testing.allocator, full, "{}").?);
}

test "a top-level property name over 64 characters rejects the tool" {
    const name = comptime_str.repeat("p", 70);
    const schema = "{\"type\":\"object\",\"properties\":{\"" ++ name ++ "\":{\"type\":\"string\"}}}";
    try testing.expectEqual(
        Rejection.property_name_length,
        rejection(testing.allocator, "mcp__bench__badprop", schema).?,
    );
}

test "a top-level property name at 64 characters is admitted" {
    const name = comptime_str.repeat("p", 64);
    const schema = "{\"type\":\"object\",\"properties\":{\"" ++ name ++ "\":{\"type\":\"string\"}}}";
    try testing.expectEqual(
        @as(?Rejection, null),
        rejection(testing.allocator, "mcp__bench__ok", schema),
    );
}

test "property-name rules cover the empty name and the allowed character set" {
    try testing.expectEqual(Rejection.property_name_length, propertyNameRejection("").?);
    try testing.expectEqual(@as(?Rejection, null), propertyNameRejection("a.b-c_D9"));
    try testing.expectEqual(Rejection.property_name_characters, propertyNameRejection("has space").?);
    try testing.expectEqual(Rejection.property_name_characters, propertyNameRejection("brack[et]").?);
    // A nested property name is the server's business, not ours: only the
    // TOP level is checked.
    const nested = "{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"object\"," ++
        "\"properties\":{\"has space\":{\"type\":\"string\"}}}}}";
    try testing.expectEqual(@as(?Rejection, null), rejection(testing.allocator, "mcp__s__t", nested));
}

test "an unreadable schema is not a rejection" {
    try testing.expectEqual(@as(?Rejection, null), rejection(testing.allocator, "mcp__s__t", "not json"));
    try testing.expectEqual(@as(?Rejection, null), rejection(testing.allocator, "mcp__s__t", "[]"));
}

test "a schema with no root-level combinator is left alone" {
    try testing.expect(try flattenForTest("{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}}}") == null);
    try testing.expect(try flattenForTest("not json") == null);
    // A combinator nested inside a property is accepted by the API and must
    // not trigger a rewrite.
    try testing.expect(try flattenForTest(
        "{\"type\":\"object\",\"properties\":{\"x\":{\"anyOf\":[{\"type\":\"string\"}]}}}",
    ) == null);
}

test "a root-level anyOf merges every branch's properties and requires none of them" {
    var flat = (try flattenForTest(
        "{\"type\":\"object\",\"anyOf\":[" ++
            "{\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}," ++
            "{\"properties\":{\"other\":{\"type\":\"string\"}},\"required\":[\"other\"]}]}",
    )).?;
    defer flat.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"},\"other\":{\"type\":\"string\"}}}",
        flat.json,
    );
    try testing.expectEqualStrings(
        "Parameter groups (supply at least one of them): (text) (other).",
        flat.note,
    );
}

test "the flattened anyOf schema is what mcp_args needs to rebuild arguments" {
    // The second half of the root-combinator failure: `buildArgumentsJson`
    // rebuilds a tools/call's `arguments` from the schema's ROOT `properties`
    // map, so a schema that still carried its anyOf declared nothing and
    // every argument the model supplied was stripped.
    const mcp_args = @import("mcp_args.zig");
    const raw = "{\"type\":\"object\",\"anyOf\":[" ++
        "{\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}," ++
        "{\"properties\":{\"other\":{\"type\":\"string\"}},\"required\":[\"other\"]}]}";
    try testing.expect(try mcp_args.buildArgumentsJson(testing.allocator, "text=BENCH-COMBO-9C21", raw) == null);

    var flat = (try flattenForTest(raw)).?;
    defer flat.deinit(testing.allocator);
    const built = (try mcp_args.buildArgumentsJson(testing.allocator, "text=BENCH-COMBO-9C21", flat.json)).?;
    defer testing.allocator.free(built);
    try testing.expectEqualStrings("{\"text\":\"BENCH-COMBO-9C21\"}", built);
}

test "a root-level allOf keeps every branch's required list" {
    var flat = (try flattenForTest(
        "{\"type\":\"object\",\"allOf\":[" ++
            "{\"properties\":{\"a\":{\"type\":\"string\"}},\"required\":[\"a\"]}," ++
            "{\"properties\":{\"b\":{\"type\":\"integer\"}},\"required\":[\"b\"]}]}",
    )).?;
    defer flat.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"},\"b\":{\"type\":\"integer\"}}," ++
            "\"required\":[\"a\",\"b\"]}",
        flat.json,
    );
    try testing.expectEqualStrings("Parameter groups (all of them apply): (a) (b).", flat.note);
}

test "a root-level oneOf says exactly one group" {
    var flat = (try flattenForTest(
        "{\"oneOf\":[{\"properties\":{\"a\":{\"type\":\"string\"}},\"required\":[\"a\"]}]}",
    )).?;
    defer flat.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"}}}",
        flat.json,
    );
    try testing.expectEqualStrings("Parameter groups (supply exactly one of them): (a).", flat.note);
}

test "flattening carries the root's own properties, required and other keywords through" {
    var flat = (try flattenForTest(
        "{\"type\":\"object\",\"description\":\"d\",\"additionalProperties\":false," ++
            "\"properties\":{\"id\":{\"type\":\"string\"}},\"required\":[\"id\"]," ++
            "\"anyOf\":[{\"properties\":{\"a\":{\"type\":\"string\"}},\"required\":[\"a\"]}]}",
    )).?;
    defer flat.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"description\":\"d\",\"additionalProperties\":false," ++
            "\"properties\":{\"id\":{\"type\":\"string\"},\"a\":{\"type\":\"string\"}}," ++
            "\"required\":[\"id\"]}",
        flat.json,
    );
}

test "a colliding property name keeps the first declaration" {
    var flat = (try flattenForTest(
        "{\"anyOf\":[{\"properties\":{\"x\":{\"type\":\"string\"}}}," ++
            "{\"properties\":{\"x\":{\"type\":\"integer\"}}}]}",
    )).?;
    defer flat.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}}}",
        flat.json,
    );
}

test "a combinator with nothing usable in it still flattens to an object" {
    var flat = (try flattenForTest("{\"anyOf\":[]}")).?;
    defer flat.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"type\":\"object\",\"properties\":{}}", flat.json);
    try testing.expectEqualStrings(
        "This tool's input schema declared a root-level anyOf, which was flattened into one object.",
        flat.note,
    );
}

test "two root combinators at once both flatten, rather than one surviving as a loss" {
    // Stopping at the first keyword would still have to strip the second --
    // the API refuses all three at the root -- and the model would then be
    // unable to supply `b` at all.
    var flat = (try flattenForTest(
        "{\"allOf\":[{\"properties\":{\"a\":{\"type\":\"string\"}},\"required\":[\"a\"]}]," ++
            "\"anyOf\":[{\"properties\":{\"b\":{\"type\":\"string\"}},\"required\":[\"b\"]}," ++
            "{\"properties\":{\"c\":{\"type\":\"string\"}},\"required\":[\"c\"]}]}",
    )).?;
    defer flat.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"}," ++
            "\"b\":{\"type\":\"string\"},\"c\":{\"type\":\"string\"}},\"required\":[\"a\"]}",
        flat.json,
    );
    try testing.expectEqualStrings(
        "Parameter groups (all of them apply): (a). " ++
            "Parameter groups (supply at least one of them): (b) (c).",
        flat.note,
    );
}

test "a branch that requires nothing is described by the properties it declares" {
    var flat = (try flattenForTest(
        "{\"anyOf\":[{\"properties\":{\"a\":{\"type\":\"string\"},\"b\":{\"type\":\"string\"}}}]}",
    )).?;
    defer flat.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "Parameter groups (supply at least one of them): (a, b).",
        flat.note,
    );
}

test "a flattened schema passes the admission rules a root combinator would fail" {
    // The whole point: after flattening, the schema the request carries is a
    // plain object the API accepts, and the tool stays advertised.
    var flat = (try flattenForTest(
        "{\"type\":\"object\",\"anyOf\":[{\"properties\":{\"text\":{\"type\":\"string\"}}}]}",
    )).?;
    defer flat.deinit(testing.allocator);
    try testing.expectEqual(
        @as(?Rejection, null),
        rejection(testing.allocator, "mcp__bench__combo", flat.json),
    );
    try testing.expect(std.mem.indexOf(u8, flat.json, "anyOf") == null);

    // And the schema as the server declared it is refused, so a flatten that
    // could not be produced leaves the tool out instead of 400ing the turn:
    // "When Claude Code can't produce a schema the API accepts ... the tool
    // is skipped."
    try testing.expectEqual(
        Rejection.unflattened_root_combinator,
        rejection(
            testing.allocator,
            "mcp__bench__combo",
            "{\"type\":\"object\",\"anyOf\":[{\"properties\":{\"text\":{\"type\":\"string\"}}}]}",
        ).?,
    );
}
