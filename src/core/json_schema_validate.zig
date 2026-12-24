//! Startup validation for the `--json-schema` value: is this document a JSON
//! Schema at all?
//!
//! `--json-schema` is documented to be checked *before* the prompt runs:
//! "The schema you passed to `--json-schema` in non-interactive mode failed
//! JSON Schema compilation, so `claude` exits with code 1 instead of running
//! the prompt" (public docs, the errors page). Until this module existed
//! zcode only ever used the schema to validate the MODEL's output, so a typo
//! in the schema cost a full run plus five structured-output retries and then
//! exited with `error_max_structured_output_retries` -- a pipeline paid for a
//! turn and got output no consumer could read, instead of paying nothing and
//! getting a diagnostic naming the broken keyword.
//!
//! The documented contract has three rungs, checked in this order, each with
//! its own message:
//!
//!   1. not parseable JSON       -> `--json-schema is not valid JSON`
//!   2. valid JSON, not an object -> `--json-schema must be a JSON object`
//!   3. fails schema compilation  -> `--json-schema is not a valid JSON
//!                                   Schema: <diagnostic>`
//!
//! and the diagnostic is "the validator's diagnostic", which "names the
//! keyword or location that failed" -- the documented example being
//! `data/type must be equal to one of the allowed values` for
//! `{"type":"not-a-real-type"}`. So a failure is reported as a JSON-pointer
//! path rooted at `data` plus what that location should have been, which is
//! the shape a reader can act on without a copy of the meta-schema.
//!
//! ## What "valid" means here
//!
//! This validates the schema DOCUMENT against the draft 2020-12 keyword
//! grammar -- every keyword that has a required shape must have it, and every
//! subschema position is walked recursively. It is deliberately NOT a full
//! meta-schema evaluator, and it is deliberately lenient in exactly two
//! places, both for fail-open reasons that matter more than completeness:
//!
//!   - **An unknown keyword is ignored, never rejected.** JSON Schema permits
//!     extension keywords and every real-world schema carries some
//!     (`x-order`, `nullable`, a vendor annotation). Rejecting them would
//!     break schemas that compile fine, which is a worse failure than missing
//!     a typo'd keyword name -- a typo'd keyword is inert, while a typo'd
//!     keyword VALUE silently changes what the schema accepts, and that is
//!     what rungs 1-3 above catch.
//!   - **`format` is accepted as a string and never interpreted.** Documented
//!     explicitly: "Schemas that use the `format` keyword, such as
//!     `"format": "email"`, are valid: Claude Code accepts `format` as an
//!     annotation and doesn't enforce it." So an unrecognized format name is
//!     not a compilation failure.
//!
//! Recursion is depth-capped (`max_depth`), so a hostile or
//! machine-generated schema nested thousands of levels deep is refused with a
//! diagnostic rather than overflowing the stack at startup. That is the
//! fail-closed direction: the cap is far above any hand-written schema.

const std = @import("std");
const std_io = @import("std_io.zig");

/// How deep a subschema chain may nest before the document is refused.
///
/// Every level costs one frame of `validateSchema`. 64 is orders of magnitude
/// above a real schema (an API response body is typically 3-6 deep) while
/// leaving the startup stack untouched for a generated or hostile document.
const max_depth: usize = 64;

/// The draft 2020-12 `simpleTypes` enumeration -- the only values `type` may
/// name, individually or inside an array.
const simple_types = [_][]const u8{
    "array",
    "boolean",
    "integer",
    "null",
    "number",
    "object",
    "string",
};

/// What a `--json-schema` value turned out to be.
///
/// The three failure arms are separate because the documentation gives each
/// one its own message, and a caller that wants to branch (rather than print)
/// should not have to parse prose to tell "you passed something that is not
/// JSON" from "you passed a schema with a broken keyword".
pub const Outcome = union(enum) {
    /// A JSON object that passes the keyword grammar.
    ok,
    /// Not parseable as JSON at all.
    not_json,
    /// Parsed, but the root is not a JSON object.
    not_object,
    /// Parsed as an object, but a keyword has the wrong shape. Carries the
    /// owned diagnostic, e.g. `data/type must be equal to one of the allowed
    /// values`.
    invalid: []u8,

    pub fn deinit(self: Outcome, allocator: std.mem.Allocator) void {
        switch (self) {
            .invalid => |m| allocator.free(m),
            else => {},
        }
    }
};

/// Validate a `--json-schema` value. The returned `Outcome` owns its
/// diagnostic; call `deinit`.
///
/// Never fails for any reason other than allocation, so a caller can treat a
/// non-`.ok` result as "the user's schema is wrong" with no second error
/// channel to reason about.
pub fn validate(allocator: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!Outcome {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return .not_json;

    var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .not_json,
    };
    defer parsed.deinit();

    // A boolean is a legal schema in a SUBschema position, but the documented
    // top-level check is "valid JSON that isn't an object" -> `must be a JSON
    // object`, so the root is held to the stricter rule.
    if (parsed.value != .object) return .not_object;

    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(allocator);

    if (try validateSchema(allocator, parsed.value, &path, 0)) |message| return .{ .invalid = message };
    return .ok;
}

/// Write the documented `Error:` line for a failed `Outcome` to stderr.
///
/// Lives here, beside the rules it reports on, so the three documented
/// messages have exactly one spelling in the tree. A no-op for `.ok`.
pub fn report(outcome: Outcome) void {
    const stderr = std_io.stderrWriter();
    switch (outcome) {
        .ok => {},
        .not_json => stderr.writeAll("Error: --json-schema is not valid JSON\n") catch {},
        .not_object => stderr.writeAll("Error: --json-schema must be a JSON object\n") catch {},
        .invalid => |m| stderr.print(
            "Error: --json-schema is not a valid JSON Schema: {s}\n",
            .{m},
        ) catch {},
    }
}

/// Validate one schema position. Returns null when it is well formed, or an
/// owned diagnostic naming the first location that is not.
///
/// `path` is the JSON pointer to this position, carried as a mutable stack:
/// each recursion appends its segment and truncates back on the way out, so
/// the whole walk costs one buffer instead of a string per node.
fn validateSchema(
    allocator: std.mem.Allocator,
    node: std.json.Value,
    path: *std.ArrayList(u8),
    depth: usize,
) std.mem.Allocator.Error!?[]u8 {
    if (depth > max_depth) return try diag(allocator, path, "is nested deeper than the {d}-level limit", .{max_depth});

    // `true` and `false` are both complete schemas in draft 2019-09 and
    // later ("always match" / "never match"), so a subschema position holding
    // a boolean is correct and has nothing further to check.
    switch (node) {
        .bool => return null,
        .object => {},
        else => return try diag(allocator, path, "must be object,boolean", .{}),
    }

    const obj = node.object;
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (try validateKeyword(allocator, key, val, path, depth)) |d| return d;
    }
    return null;
}

/// Validate a single keyword of a schema object.
///
/// Dispatch is a flat name match rather than a lookup table because each arm
/// needs a different check, and the grouping below is the draft's own: the
/// subschema positions first (they recurse), then the applicators, then the
/// scalar-shaped assertions, then the annotations. An unrecognized name falls
/// through to `null` -- see the leniency note in the module docstring.
fn validateKeyword(
    allocator: std.mem.Allocator,
    key: []const u8,
    val: std.json.Value,
    path: *std.ArrayList(u8),
    depth: usize,
) std.mem.Allocator.Error!?[]u8 {
    const restore = path.items.len;
    defer path.shrinkRetainingCapacity(restore);
    try pushSegment(allocator, path, key);

    // --- Positions holding exactly one subschema -------------------------
    if (matchAny(key, &.{
        "additionalItems",
        "additionalProperties",
        "contains",
        "contentSchema",
        "else",
        "if",
        "items",
        "not",
        "propertyNames",
        "then",
        "unevaluatedItems",
        "unevaluatedProperties",
    })) {
        return try validateSchema(allocator, val, path, depth + 1);
    }

    // --- Positions holding a non-empty array of subschemas ---------------
    if (matchAny(key, &.{ "allOf", "anyOf", "oneOf", "prefixItems" })) {
        if (val != .array) return try diag(allocator, path, "must be array", .{});
        if (val.array.items.len == 0) return try diag(allocator, path, "must NOT have fewer than 1 items", .{});
        for (val.array.items, 0..) |item, idx| {
            const inner = path.items.len;
            defer path.shrinkRetainingCapacity(inner);
            try pushIndex(allocator, path, idx);
            if (try validateSchema(allocator, item, path, depth + 1)) |d| return d;
        }
        return null;
    }

    // --- Positions holding a map of name -> subschema --------------------
    if (matchAny(key, &.{
        "$defs",
        "definitions",
        "dependentSchemas",
        "patternProperties",
        "properties",
    })) {
        if (val != .object) return try diag(allocator, path, "must be object", .{});
        var it = val.object.iterator();
        while (it.next()) |entry| {
            const inner = path.items.len;
            defer path.shrinkRetainingCapacity(inner);
            try pushSegment(allocator, path, entry.key_ptr.*);
            if (try validateSchema(allocator, entry.value_ptr.*, path, depth + 1)) |d| return d;
        }
        return null;
    }

    // `dependencies` is the draft-07 spelling that ajv still compiles, and
    // its value may be EITHER a subschema or an array of property names --
    // which is why it cannot join either group above.
    if (std.mem.eql(u8, key, "dependencies")) {
        if (val != .object) return try diag(allocator, path, "must be object", .{});
        var it = val.object.iterator();
        while (it.next()) |entry| {
            const inner = path.items.len;
            defer path.shrinkRetainingCapacity(inner);
            try pushSegment(allocator, path, entry.key_ptr.*);
            if (entry.value_ptr.* == .array) {
                if (try requireStringArray(allocator, entry.value_ptr.*, path)) |d| return d;
            } else if (try validateSchema(allocator, entry.value_ptr.*, path, depth + 1)) |d| return d;
        }
        return null;
    }

    // --- `type`: the keyword the documented example fails on -------------
    if (std.mem.eql(u8, key, "type")) {
        switch (val) {
            .string => |s| {
                if (!isSimpleType(s)) return try diag(allocator, path, "must be equal to one of the allowed values", .{});
                return null;
            },
            .array => |arr| {
                if (arr.items.len == 0) return try diag(allocator, path, "must NOT have fewer than 1 items", .{});
                for (arr.items, 0..) |item, idx| {
                    const inner = path.items.len;
                    defer path.shrinkRetainingCapacity(inner);
                    try pushIndex(allocator, path, idx);
                    if (item != .string or !isSimpleType(item.string)) {
                        return try diag(allocator, path, "must be equal to one of the allowed values", .{});
                    }
                }
                return null;
            },
            // Neither branch of the meta-schema's `anyOf` can match, which is
            // the failure ajv reports as "must match a schema in anyOf"; name
            // the two shapes instead, since that is what a reader needs.
            else => return try diag(allocator, path, "must be string or array", .{}),
        }
    }

    // --- Arrays of property names ----------------------------------------
    if (std.mem.eql(u8, key, "required")) {
        if (val != .array) return try diag(allocator, path, "must be array", .{});
        return try requireStringArray(allocator, val, path);
    }
    if (std.mem.eql(u8, key, "dependentRequired")) {
        if (val != .object) return try diag(allocator, path, "must be object", .{});
        var it = val.object.iterator();
        while (it.next()) |entry| {
            const inner = path.items.len;
            defer path.shrinkRetainingCapacity(inner);
            try pushSegment(allocator, path, entry.key_ptr.*);
            if (entry.value_ptr.* != .array) return try diag(allocator, path, "must be array", .{});
            if (try requireStringArray(allocator, entry.value_ptr.*, path)) |d| return d;
        }
        return null;
    }

    // --- Scalar-shaped assertions ----------------------------------------
    if (matchAny(key, &.{ "exclusiveMaximum", "exclusiveMinimum", "maximum", "minimum" })) {
        if (!isNumber(val)) return try diag(allocator, path, "must be number", .{});
        return null;
    }
    if (std.mem.eql(u8, key, "multipleOf")) {
        if (!isNumber(val)) return try diag(allocator, path, "must be number", .{});
        if (!(numberValue(val) > 0)) return try diag(allocator, path, "must be > 0", .{});
        return null;
    }
    if (matchAny(key, &.{
        "maxContains",
        "maxItems",
        "maxLength",
        "maxProperties",
        "minContains",
        "minItems",
        "minLength",
        "minProperties",
    })) {
        if (!isNonNegativeInteger(val)) return try diag(allocator, path, "must be integer", .{});
        return null;
    }
    if (matchAny(key, &.{ "deprecated", "readOnly", "uniqueItems", "writeOnly" })) {
        if (val != .bool) return try diag(allocator, path, "must be boolean", .{});
        return null;
    }
    if (std.mem.eql(u8, key, "enum")) {
        if (val != .array) return try diag(allocator, path, "must be array", .{});
        // An empty `enum` compiles but can never match anything, which is
        // always a mistake rather than an intent; the meta-schema's own
        // `minItems: 1` says so.
        if (val.array.items.len == 0) return try diag(allocator, path, "must NOT have fewer than 1 items", .{});
        return null;
    }
    if (std.mem.eql(u8, key, "examples")) {
        if (val != .array) return try diag(allocator, path, "must be array", .{});
        return null;
    }

    // --- String-shaped keywords, including `format` ----------------------
    //
    // `format` is here and nowhere else on purpose: its VALUE must be a
    // string, and its MEANING is never interpreted (documented: accepted as
    // an annotation, not enforced), so an unrecognized format name passes.
    if (matchAny(key, &.{
        "$anchor",
        "$comment",
        "$dynamicAnchor",
        "$dynamicRef",
        "$id",
        "$ref",
        "$schema",
        "contentEncoding",
        "contentMediaType",
        "description",
        "format",
        "pattern",
        "title",
    })) {
        if (val != .string) return try diag(allocator, path, "must be string", .{});
        return null;
    }
    if (std.mem.eql(u8, key, "$vocabulary")) {
        if (val != .object) return try diag(allocator, path, "must be object", .{});
        return null;
    }

    // `const` and `default` take any JSON value; an unknown keyword is
    // ignored. Both land here.
    return null;
}

/// Every item of `val` must be a string. Used by `required`,
/// `dependentRequired` and draft-07 `dependencies`, which all name
/// properties.
fn requireStringArray(
    allocator: std.mem.Allocator,
    val: std.json.Value,
    path: *std.ArrayList(u8),
) std.mem.Allocator.Error!?[]u8 {
    for (val.array.items, 0..) |item, idx| {
        if (item != .string) {
            const inner = path.items.len;
            defer path.shrinkRetainingCapacity(inner);
            try pushIndex(allocator, path, idx);
            return try diag(allocator, path, "must be string", .{});
        }
    }
    return null;
}

fn isSimpleType(name: []const u8) bool {
    for (simple_types) |t| {
        if (std.mem.eql(u8, name, t)) return true;
    }
    return false;
}

fn matchAny(key: []const u8, names: []const []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, key, n)) return true;
    }
    return false;
}

fn isNumber(val: std.json.Value) bool {
    return switch (val) {
        .integer, .float => true,
        // `number_string` is what the parser yields for a numeric literal too
        // large or too precise for i64/f64. It is still a number, and a
        // schema bound that extreme is the user's business, not a shape
        // error.
        .number_string => true,
        else => false,
    };
}

fn numberValue(val: std.json.Value) f64 {
    return switch (val) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

fn isNonNegativeInteger(val: std.json.Value) bool {
    return switch (val) {
        .integer => |i| i >= 0,
        // JSON has one number type, so `2.0` is a legal spelling of 2 and
        // ajv accepts it for an integer-typed keyword; `2.5` is not.
        .float => |f| f >= 0 and @floor(f) == f,
        else => false,
    };
}

/// Append one JSON-pointer segment, escaping per RFC 6901 so a property
/// literally named `a/b` does not read as two levels of nesting.
fn pushSegment(allocator: std.mem.Allocator, path: *std.ArrayList(u8), segment: []const u8) std.mem.Allocator.Error!void {
    try path.append(allocator, '/');
    for (segment) |c| switch (c) {
        '~' => try path.appendSlice(allocator, "~0"),
        '/' => try path.appendSlice(allocator, "~1"),
        else => try path.append(allocator, c),
    };
}

fn pushIndex(allocator: std.mem.Allocator, path: *std.ArrayList(u8), idx: usize) std.mem.Allocator.Error!void {
    var buf: [24]u8 = undefined;
    const printed = std.fmt.bufPrint(&buf, "/{d}", .{idx}) catch return;
    try path.appendSlice(allocator, printed);
}

/// Build the owned diagnostic: `data` + the JSON pointer + what the location
/// should have been. `data` is the instance root's conventional name in this
/// message shape, which is why the documented example reads `data/type ...`
/// and not `/type ...`.
fn diag(
    allocator: std.mem.Allocator,
    path: *std.ArrayList(u8),
    comptime fmt: []const u8,
    args: anytype,
) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "data");
    try out.appendSlice(allocator, path.items);
    try out.append(allocator, ' ');
    const tail = try std.fmt.allocPrint(allocator, fmt, args);
    defer allocator.free(tail);
    try out.appendSlice(allocator, tail);
    return out.toOwnedSlice(allocator);
}

const testing = std.testing;

test "bench-r5 json-schema: the documented invalid-type example is refused with the documented diagnostic" {
    // Documented (errors page, "The --json-schema value is not a valid JSON
    // Schema"): `{"type":"not-a-real-type"}` fails compilation and reports
    // `Error: --json-schema is not a valid JSON Schema: data/type must be
    // equal to one of the allowed values`. The text after the second colon
    // is "the validator's diagnostic" and "names the keyword or location that
    // failed", so both halves are pinned: the path AND the reason.
    const allocator = testing.allocator;
    var outcome = try validate(allocator, "{\"type\":\"not-a-real-type\"}");
    defer outcome.deinit(allocator);
    try testing.expect(outcome == .invalid);
    try testing.expectEqualStrings(
        "data/type must be equal to one of the allowed values",
        outcome.invalid,
    );
}

test "bench-r5 json-schema: the two pre-compilation checks are distinguished" {
    // Documented: "Claude Code runs two checks before schema compilation: it
    // rejects a value that isn't parseable JSON with `Error: --json-schema is
    // not valid JSON`, and valid JSON that isn't an object with `Error:
    // --json-schema must be a JSON object`." Three different messages means
    // three different outcomes, not one lumped failure.
    const allocator = testing.allocator;
    for ([_][]const u8{ "{\"type\":", "not json at all", "", "   " }) |bad| {
        var outcome = try validate(allocator, bad);
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .not_json);
    }
    for ([_][]const u8{ "[]", "\"object\"", "42", "true", "null" }) |not_obj| {
        var outcome = try validate(allocator, not_obj);
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .not_object);
    }
}

test "bench-r5 json-schema: a realistic structured-output schema compiles" {
    const allocator = testing.allocator;
    const schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "functions": {
        \\      "type": "array",
        \\      "items": {"type": "string", "minLength": 1},
        \\      "maxItems": 10
        \\    },
        \\    "count": {"type": "integer", "minimum": 0},
        \\    "kind": {"enum": ["a", "b"]},
        \\    "nullable": {"type": ["string", "null"]}
        \\  },
        \\  "required": ["functions"],
        \\  "additionalProperties": false,
        \\  "$defs": {"unused": {"type": "boolean"}}
        \\}
    ;
    var outcome = try validate(allocator, schema);
    defer outcome.deinit(allocator);
    if (outcome == .invalid) std.debug.print("unexpected diagnostic: {s}\n", .{outcome.invalid});
    try testing.expect(outcome == .ok);
}

test "bench-r5 json-schema: the format keyword is an annotation, never enforced" {
    // Documented: "Schemas that use the `format` keyword, such as `"format":
    // "email"`, are valid: Claude Code accepts `format` as an annotation and
    // doesn't enforce it." A format name no validator knows must therefore
    // still compile -- only a non-string VALUE is a shape error.
    const allocator = testing.allocator;
    {
        var outcome = try validate(allocator, "{\"type\":\"string\",\"format\":\"email\"}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .ok);
    }
    {
        var outcome = try validate(allocator, "{\"type\":\"string\",\"format\":\"not-a-known-format\"}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .ok);
    }
    {
        var outcome = try validate(allocator, "{\"format\":7}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .invalid);
        try testing.expectEqualStrings("data/format must be string", outcome.invalid);
    }
}

test "bench-r5 json-schema: an unknown keyword is ignored rather than refused" {
    // Fail-open on purpose (see the module docstring): extension keywords are
    // normal, and refusing them would break schemas that compile. A typo'd
    // keyword NAME is inert; a typo'd keyword VALUE is what the checks catch.
    const allocator = testing.allocator;
    var outcome = try validate(allocator, "{\"type\":\"object\",\"x-vendor-order\":[1,2],\"nullable\":true}");
    defer outcome.deinit(allocator);
    try testing.expect(outcome == .ok);
}

test "bench-r5 json-schema: a broken keyword inside a nested subschema names its own path" {
    // The diagnostic has to name the LOCATION, not just the keyword, or a
    // deep schema gives the user nothing to act on.
    const allocator = testing.allocator;
    {
        var outcome = try validate(allocator, "{\"properties\":{\"a\":{\"type\":\"nope\"}}}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .invalid);
        try testing.expectEqualStrings(
            "data/properties/a/type must be equal to one of the allowed values",
            outcome.invalid,
        );
    }
    {
        var outcome = try validate(allocator, "{\"items\":{\"minLength\":\"5\"}}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .invalid);
        try testing.expectEqualStrings("data/items/minLength must be integer", outcome.invalid);
    }
    {
        var outcome = try validate(allocator, "{\"anyOf\":[{\"type\":\"string\"},{\"type\":4}]}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .invalid);
        try testing.expectEqualStrings("data/anyOf/1/type must be string or array", outcome.invalid);
    }
    {
        var outcome = try validate(allocator, "{\"required\":[\"a\",3]}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .invalid);
        try testing.expectEqualStrings("data/required/1 must be string", outcome.invalid);
    }
}

test "bench-r5 json-schema: a property name with a pointer metacharacter is escaped" {
    // RFC 6901: a property literally named `a/b` must not read as two levels
    // in the diagnostic, or the path points somewhere that does not exist.
    const allocator = testing.allocator;
    var outcome = try validate(allocator, "{\"properties\":{\"a/b\":{\"type\":\"nope\"}}}");
    defer outcome.deinit(allocator);
    try testing.expect(outcome == .invalid);
    try testing.expectEqualStrings(
        "data/properties/a~1b/type must be equal to one of the allowed values",
        outcome.invalid,
    );
}

test "bench-r5 json-schema: a boolean subschema is legal but a boolean root is not" {
    const allocator = testing.allocator;
    {
        // `true`/`false` are complete schemas in a subschema position.
        var outcome = try validate(allocator, "{\"additionalProperties\":false,\"items\":true}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .ok);
    }
    {
        // ...but the documented top-level check is "must be a JSON object".
        var outcome = try validate(allocator, "true");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .not_object);
    }
}

test "bench-r5 json-schema: a pathologically nested schema is refused, not a stack overflow" {
    const allocator = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    const levels = max_depth + 20;
    for (0..levels) |_| try buf.appendSlice(allocator, "{\"not\":");
    try buf.appendSlice(allocator, "{}");
    for (0..levels) |_| try buf.append(allocator, '}');

    var outcome = try validate(allocator, buf.items);
    defer outcome.deinit(allocator);
    try testing.expect(outcome == .invalid);
    try testing.expect(std.mem.indexOf(u8, outcome.invalid, "nested deeper than") != null);
}

test "bench-r5 json-schema: numeric keyword bounds are checked, not just their type" {
    const allocator = testing.allocator;
    {
        var outcome = try validate(allocator, "{\"multipleOf\":0}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .invalid);
        try testing.expectEqualStrings("data/multipleOf must be > 0", outcome.invalid);
    }
    {
        var outcome = try validate(allocator, "{\"minItems\":-1}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .invalid);
        try testing.expectEqualStrings("data/minItems must be integer", outcome.invalid);
    }
    {
        // JSON has one number type, so `2.0` is a legal spelling of 2.
        var outcome = try validate(allocator, "{\"minItems\":2.0,\"maximum\":1.5}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .ok);
    }
    {
        var outcome = try validate(allocator, "{\"allOf\":[]}");
        defer outcome.deinit(allocator);
        try testing.expect(outcome == .invalid);
        try testing.expectEqualStrings("data/allOf must NOT have fewer than 1 items", outcome.invalid);
    }
}
