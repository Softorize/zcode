//! `updatedPermissions`: the permission update entries a `PermissionRequest`
//! hook may ride along with an `allow`, and the one thing that can pre-approve
//! a FOLLOWING call in an unattended run.
//!
//! Documented (hooks, "Permission update entries"): "The `updatedPermissions`
//! output field and the `permission_suggestions` input field both use the same
//! array of entry objects. Each entry has a `type` that determines its other
//! fields, and a `destination` that controls where the change is written."
//!
//! | `type`           | Fields                            | Effect |
//! | `addRules`       | `rules`, `behavior`, `destination` | "Adds permission rules. `rules` is an array of `{toolName, ruleContent?}` objects. Omit `ruleContent` to match the whole tool. `behavior` is `"allow"`, `"deny"`, or `"ask"`" |
//! | `setMode`        | `mode`, `destination`              | "Changes the permission mode. Valid modes are `default`, `auto`, `acceptEdits`, `dontAsk`, `bypassPermissions`, `plan`, and `manual` as an alias for `default`" |
//! | `addDirectories` | `directories`, `destination`       | "Adds working directories. `directories` is an array of path strings" |
//!
//! This module is the PARSER and the dispatcher; it performs no permission
//! change itself. Each entry is handed to a `Sink` callback that the session
//! owner (`AgentRuntime`) implements with the appliers it already has -- the
//! rule store, the live permission mode, the additional-working-directories
//! list. Keeping the two apart is what lets the parse be tested without a
//! session and lets the appliers stay the single definition of what a mode
//! change or a directory addition means.
//!
//! Fail closed, everywhere:
//!
//!   * Entries are only ever parsed from a decision the caller already
//!     resolved to `behavior: "allow"` ("For `"allow"` only"). Enforcing that
//!     is `core/hooks.zig`'s job -- it drops the field for any other
//!     behavior -- because that is where the behavior is known.
//!   * An unrecognised `type`, `behavior`, `mode` or `destination` is SKIPPED,
//!     never coerced onto a neighbouring value. `permission_decision
//!     .modeFromString` maps anything unknown to `default`, which would turn a
//!     typo into a real mode change, so the documented mode set is checked
//!     here first.
//!   * `replaceRules` / `removeRules` / `removeDirectories` are documented but
//!     not implemented. Skipping them is the closed direction for all three:
//!     nothing is granted, and nothing an operator wrote is taken away.
//!   * Malformed JSON, a non-array root and a non-object entry yield nothing
//!     rather than a partial guess.
//!   * The entry, rule and directory counts are capped so a hostile hook
//!     cannot make one answer cost unbounded work.
//!
//! Whether a given destination can actually be honoured is the sink's call,
//! not this module's: `destination` is parsed and passed through, and a sink
//! that cannot write a settings file says so by refusing the entry.

const std = @import("std");
const parse_helpers = @import("parse_helpers.zig");
const permission_rule_string = @import("permission_rule_string.zig");

/// Upper bounds on one `updatedPermissions` answer. Generous for any real
/// hook and small enough that a hostile one buys nothing.
pub const max_entries: usize = 64;
pub const max_rules_per_entry: usize = 64;
pub const max_directories_per_entry: usize = 64;

/// `addRules`' `behavior`: "`behavior` is `"allow"`, `"deny"`, or `"ask"`".
/// Deliberately this module's own enum rather than
/// `permission_rules.Action` -- the parser has no business importing the rule
/// store, and the sink maps it in one line.
pub const Behavior = enum {
    allow,
    deny,
    ask,

    fn parse(raw: []const u8) ?Behavior {
        if (std.ascii.eqlIgnoreCase(raw, "allow")) return .allow;
        if (std.ascii.eqlIgnoreCase(raw, "deny")) return .deny;
        if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
        return null;
    }
};

/// "The `destination` field on every entry determines whether the change stays
/// in memory or persists to a settings file."
///
/// | `session` | in-memory only, discarded when the session ends |
/// | `localSettings` | `.claude/settings.local.json` |
/// | `projectSettings` | `.claude/settings.json` |
/// | `userSettings` | `~/.claude/settings.json` |
///
/// An ABSENT `destination` is read as `session`, the narrowest of the four: an
/// entry that does not say where it should be written has not asked for
/// anything to be written.
pub const Destination = enum {
    session,
    local_settings,
    project_settings,
    user_settings,

    fn parse(raw: []const u8) ?Destination {
        if (std.ascii.eqlIgnoreCase(raw, "session")) return .session;
        if (std.ascii.eqlIgnoreCase(raw, "localSettings")) return .local_settings;
        if (std.ascii.eqlIgnoreCase(raw, "projectSettings")) return .project_settings;
        if (std.ascii.eqlIgnoreCase(raw, "userSettings")) return .user_settings;
        return null;
    }
};

/// The documented mode set, as its canonical spelling.
///
/// "Valid modes are `default`, `auto`, `acceptEdits`, `dontAsk`,
/// `bypassPermissions`, `plan`, and `manual` as an alias for `default`."
/// `manual` is normalized to `default` here so the sink never has to know
/// about the alias.
///
/// Returns null for anything else, which is the whole point: the tree's
/// `permission_decision.modeFromString` has an "unknown -> default"
/// catch-all, so handing it an unvalidated string would let `acceptEdts`
/// silently become a mode change to `default`.
fn canonicalModeName(raw: []const u8) ?[]const u8 {
    const documented = [_][]const u8{
        "default",
        "auto",
        "acceptEdits",
        "dontAsk",
        "bypassPermissions",
        "plan",
    };
    for (documented) |name| {
        if (std.ascii.eqlIgnoreCase(raw, name)) return name;
    }
    if (std.ascii.eqlIgnoreCase(raw, "manual")) return "default";
    return null;
}

/// Where an entry's effect is carried out. Every callback is optional: a
/// caller that cannot apply one kind of update leaves it null and those
/// entries are counted as skipped instead of silently succeeding.
///
/// A callback that returns an error, or returns `false`, means "this entry was
/// not applied" -- the dispatcher records it and carries on with the next
/// entry rather than abandoning the rest of the array.
pub const Sink = struct {
    ctx: *anyopaque,
    /// One rule, already rendered into the settings.json rule-string grammar
    /// (`Tool`, `Tool(content)`, `mcp__server__tool`) so the sink parses it
    /// with the same grammar a settings file would.
    add_rule: ?*const fn (ctx: *anyopaque, behavior: Behavior, rule_string: []const u8, dest: Destination) anyerror!bool = null,
    /// `mode` is one of the canonical documented spellings (never `manual`).
    set_mode: ?*const fn (ctx: *anyopaque, mode: []const u8, dest: Destination) anyerror!bool = null,
    add_directory: ?*const fn (ctx: *anyopaque, path: []const u8, dest: Destination) anyerror!bool = null,
};

/// What `apply` did, for logging and for tests. `skipped` counts every entry
/// or sub-item that was recognised-but-refused, unrecognised, malformed, or
/// had no sink callback.
pub const Applied = struct {
    rules: usize = 0,
    modes: usize = 0,
    directories: usize = 0,
    skipped: usize = 0,

    pub fn any(self: Applied) bool {
        return self.rules + self.modes + self.directories > 0;
    }
};

/// Parse `raw` (the `decision.updatedPermissions` array, verbatim JSON) and
/// hand each recognised entry to `sink`, in array order.
///
/// Best-effort by construction: never fails the call that carried the update.
/// A hook that attached a malformed entry still gets its `allow`.
pub fn apply(allocator: std.mem.Allocator, raw: ?[]const u8, sink: Sink) Applied {
    var out: Applied = .{};
    const json = raw orelse return out;
    const trimmed = std.mem.trim(u8, json, " \t\r\n");
    if (trimmed.len == 0) return out;

    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, trimmed) catch return out;
    defer parsed.deinit();
    if (parsed.value != .array) return out;

    for (parsed.value.array.items, 0..) |entry, index| {
        if (index >= max_entries) break;
        applyEntry(allocator, entry, sink, &out);
    }
    return out;
}

fn applyEntry(allocator: std.mem.Allocator, entry: std.json.Value, sink: Sink, out: *Applied) void {
    if (entry != .object) {
        out.skipped += 1;
        return;
    }
    const kind = stringField(entry, "type") orelse {
        out.skipped += 1;
        return;
    };
    // An absent `destination` is the in-memory one; an unrecognised one is not
    // a destination at all and the entry is dropped.
    const dest = if (stringField(entry, "destination")) |d|
        Destination.parse(d) orelse {
            out.skipped += 1;
            return;
        }
    else
        .session;

    if (std.mem.eql(u8, kind, "addRules")) {
        applyAddRules(allocator, entry, dest, sink, out);
    } else if (std.mem.eql(u8, kind, "setMode")) {
        applySetMode(entry, dest, sink, out);
    } else if (std.mem.eql(u8, kind, "addDirectories")) {
        applyAddDirectories(entry, dest, sink, out);
    } else {
        // `replaceRules` / `removeRules` / `removeDirectories` land here, as
        // does a typo. See the module header for why skipping is the closed
        // direction for each of them.
        out.skipped += 1;
    }
}

fn applyAddRules(
    allocator: std.mem.Allocator,
    entry: std.json.Value,
    dest: Destination,
    sink: Sink,
    out: *Applied,
) void {
    const behavior_raw = stringField(entry, "behavior") orelse {
        out.skipped += 1;
        return;
    };
    const behavior = Behavior.parse(behavior_raw) orelse {
        out.skipped += 1;
        return;
    };
    const rules = entry.object.get("rules") orelse {
        out.skipped += 1;
        return;
    };
    if (rules != .array) {
        out.skipped += 1;
        return;
    }
    const callback = sink.add_rule orelse {
        out.skipped += 1;
        return;
    };

    for (rules.array.items, 0..) |rule, index| {
        if (index >= max_rules_per_entry) break;
        if (rule != .object) {
            out.skipped += 1;
            continue;
        }
        const tool_name = stringField(rule, "toolName") orelse {
            out.skipped += 1;
            continue;
        };
        if (std.mem.trim(u8, tool_name, " \t\r\n").len == 0) {
            out.skipped += 1;
            continue;
        }
        // "Omit `ruleContent` to match the whole tool." An explicit JSON
        // `null` means the same thing; a non-string value is malformed.
        const content: ?[]const u8 = switch (rule.object.get("ruleContent") orelse std.json.Value{ .null = {} }) {
            .string => |s| s,
            .null => null,
            else => {
                out.skipped += 1;
                continue;
            },
        };
        // Render through the grammar's own serializer so `ruleContent` with a
        // literal paren in it comes out escaped exactly as a settings file
        // would have to write it.
        const rule_string = permission_rule_string.toString(allocator, .{
            .tool_name = tool_name,
            .rule_content = content,
            .bare_name = content == null,
        }) catch {
            out.skipped += 1;
            continue;
        };
        defer allocator.free(rule_string);

        const applied = callback(sink.ctx, behavior, rule_string, dest) catch false;
        if (applied) out.rules += 1 else out.skipped += 1;
    }
}

fn applySetMode(entry: std.json.Value, dest: Destination, sink: Sink, out: *Applied) void {
    const raw = stringField(entry, "mode") orelse {
        out.skipped += 1;
        return;
    };
    const mode = canonicalModeName(raw) orelse {
        out.skipped += 1;
        return;
    };
    const callback = sink.set_mode orelse {
        out.skipped += 1;
        return;
    };
    const applied = callback(sink.ctx, mode, dest) catch false;
    if (applied) out.modes += 1 else out.skipped += 1;
}

fn applyAddDirectories(entry: std.json.Value, dest: Destination, sink: Sink, out: *Applied) void {
    const dirs = entry.object.get("directories") orelse {
        out.skipped += 1;
        return;
    };
    if (dirs != .array) {
        out.skipped += 1;
        return;
    }
    const callback = sink.add_directory orelse {
        out.skipped += 1;
        return;
    };
    for (dirs.array.items, 0..) |item, index| {
        if (index >= max_directories_per_entry) break;
        const path = switch (item) {
            .string => |s| s,
            else => {
                out.skipped += 1;
                continue;
            },
        };
        if (std.mem.trim(u8, path, " \t\r\n").len == 0) {
            out.skipped += 1;
            continue;
        }
        const applied = callback(sink.ctx, path, dest) catch false;
        if (applied) out.directories += 1 else out.skipped += 1;
    }
}

fn stringField(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return switch (field) {
        .string => |s| s,
        else => null,
    };
}

const testing = std.testing;

/// Records what a sink was asked to do, so a parse can be asserted without a
/// session behind it.
const Recorder = struct {
    allocator: std.mem.Allocator,
    rules: std.array_list.Managed([]u8) = undefined,
    modes: std.array_list.Managed([]u8) = undefined,
    dirs: std.array_list.Managed([]u8) = undefined,
    refuse: bool = false,

    fn init(allocator: std.mem.Allocator) Recorder {
        return .{
            .allocator = allocator,
            .rules = std.array_list.Managed([]u8).init(allocator),
            .modes = std.array_list.Managed([]u8).init(allocator),
            .dirs = std.array_list.Managed([]u8).init(allocator),
        };
    }

    fn deinit(self: *Recorder) void {
        for (self.rules.items) |s| self.allocator.free(s);
        for (self.modes.items) |s| self.allocator.free(s);
        for (self.dirs.items) |s| self.allocator.free(s);
        self.rules.deinit();
        self.modes.deinit();
        self.dirs.deinit();
    }

    fn addRule(ctx: *anyopaque, behavior: Behavior, rule_string: []const u8, dest: Destination) anyerror!bool {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (self.refuse) return false;
        const line = try std.fmt.allocPrint(self.allocator, "{s} {s} {s}", .{
            @tagName(behavior),
            rule_string,
            @tagName(dest),
        });
        try self.rules.append(line);
        return true;
    }

    fn setMode(ctx: *anyopaque, mode: []const u8, dest: Destination) anyerror!bool {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (self.refuse) return false;
        const line = try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ mode, @tagName(dest) });
        try self.modes.append(line);
        return true;
    }

    fn addDirectory(ctx: *anyopaque, path: []const u8, dest: Destination) anyerror!bool {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (self.refuse) return false;
        const line = try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ path, @tagName(dest) });
        try self.dirs.append(line);
        return true;
    }

    fn sink(self: *Recorder) Sink {
        return .{
            .ctx = @ptrCast(self),
            .add_rule = addRule,
            .set_mode = setMode,
            .add_directory = addDirectory,
        };
    }
};

test "addRules without ruleContent matches the whole tool" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const json =
        \\[{"type":"addRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"session"}]
    ;
    const applied = apply(testing.allocator, json, rec.sink());
    try testing.expectEqual(@as(usize, 1), applied.rules);
    try testing.expectEqual(@as(usize, 0), applied.skipped);
    try testing.expectEqual(@as(usize, 1), rec.rules.items.len);
    try testing.expectEqualStrings("allow Bash session", rec.rules.items[0]);
}

test "addRules renders toolName plus ruleContent as the rule-string grammar" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const json =
        \\[{"type":"addRules","behavior":"deny","destination":"localSettings",
        \\  "rules":[{"toolName":"Bash","ruleContent":"npm test"},
        \\           {"toolName":"mcp__github__get_issue"}]}]
    ;
    const applied = apply(testing.allocator, json, rec.sink());
    try testing.expectEqual(@as(usize, 2), applied.rules);
    try testing.expectEqualStrings("deny Bash(npm test) local_settings", rec.rules.items[0]);
    try testing.expectEqualStrings("deny mcp__github__get_issue local_settings", rec.rules.items[1]);
}

test "setMode accepts every documented mode and normalizes the manual alias" {
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "default", .want = "default" },
        .{ .in = "auto", .want = "auto" },
        .{ .in = "acceptEdits", .want = "acceptEdits" },
        .{ .in = "dontAsk", .want = "dontAsk" },
        .{ .in = "bypassPermissions", .want = "bypassPermissions" },
        .{ .in = "plan", .want = "plan" },
        // "manual as an alias for default".
        .{ .in = "manual", .want = "default" },
    };
    for (cases) |case| {
        var rec = Recorder.init(testing.allocator);
        defer rec.deinit();
        const json = try std.fmt.allocPrint(
            testing.allocator,
            "[{{\"type\":\"setMode\",\"mode\":\"{s}\",\"destination\":\"session\"}}]",
            .{case.in},
        );
        defer testing.allocator.free(json);
        const applied = apply(testing.allocator, json, rec.sink());
        try testing.expectEqual(@as(usize, 1), applied.modes);
        try testing.expectEqual(@as(usize, 1), rec.modes.items.len);
        const want = try std.fmt.allocPrint(testing.allocator, "{s} session", .{case.want});
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, rec.modes.items[0]);
    }
}

test "an unrecognised mode is skipped, not read as default" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const json =
        \\[{"type":"setMode","mode":"acceptEdts","destination":"session"}]
    ;
    const applied = apply(testing.allocator, json, rec.sink());
    try testing.expectEqual(@as(usize, 0), applied.modes);
    try testing.expectEqual(@as(usize, 1), applied.skipped);
    try testing.expectEqual(@as(usize, 0), rec.modes.items.len);
}

test "addDirectories passes each path through in order" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const json =
        \\[{"type":"addDirectories","directories":["/tmp/extra","/tmp/other"],"destination":"session"}]
    ;
    const applied = apply(testing.allocator, json, rec.sink());
    try testing.expectEqual(@as(usize, 2), applied.directories);
    try testing.expectEqualStrings("/tmp/extra session", rec.dirs.items[0]);
    try testing.expectEqualStrings("/tmp/other session", rec.dirs.items[1]);
}

test "several entries in one answer are applied in array order" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const json =
        \\[{"type":"setMode","mode":"acceptEdits","destination":"session"},
        \\ {"type":"addDirectories","directories":["/tmp/extra"],"destination":"session"}]
    ;
    const applied = apply(testing.allocator, json, rec.sink());
    try testing.expectEqual(@as(usize, 1), applied.modes);
    try testing.expectEqual(@as(usize, 1), applied.directories);
    try testing.expectEqual(@as(usize, 0), applied.skipped);
}

test "an absent destination is read as session" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const json =
        \\[{"type":"setMode","mode":"plan"}]
    ;
    _ = apply(testing.allocator, json, rec.sink());
    try testing.expectEqualStrings("plan session", rec.modes.items[0]);
}

test "an unrecognised destination drops the entry" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const json =
        \\[{"type":"setMode","mode":"bypassPermissions","destination":"managedSettings"}]
    ;
    const applied = apply(testing.allocator, json, rec.sink());
    try testing.expectEqual(@as(usize, 0), applied.modes);
    try testing.expectEqual(@as(usize, 1), applied.skipped);
}

test "the documented-but-unimplemented entry types are skipped, never guessed at" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const json =
        \\[{"type":"replaceRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"session"},
        \\ {"type":"removeRules","rules":[{"toolName":"Bash"}],"behavior":"deny","destination":"session"},
        \\ {"type":"removeDirectories","directories":["/tmp/extra"],"destination":"session"}]
    ;
    const applied = apply(testing.allocator, json, rec.sink());
    try testing.expectEqual(@as(usize, 0), applied.rules);
    try testing.expectEqual(@as(usize, 0), applied.directories);
    try testing.expectEqual(@as(usize, 3), applied.skipped);
}

test "malformed shapes yield nothing instead of a partial guess" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const cases = [_][]const u8{
        "not json",
        // Not an array.
        "{\"type\":\"setMode\",\"mode\":\"plan\"}",
        // Entry is not an object.
        "[\"setMode\"]",
        // No `type`.
        "[{\"mode\":\"plan\"}]",
        // addRules with no behavior.
        "[{\"type\":\"addRules\",\"rules\":[{\"toolName\":\"Bash\"}]}]",
        // addRules with an unrecognised behavior.
        "[{\"type\":\"addRules\",\"behavior\":\"maybe\",\"rules\":[{\"toolName\":\"Bash\"}]}]",
        // rules is not an array.
        "[{\"type\":\"addRules\",\"behavior\":\"allow\",\"rules\":\"Bash\"}]",
        // A rule with no toolName, and one with a blank name.
        "[{\"type\":\"addRules\",\"behavior\":\"allow\",\"rules\":[{\"ruleContent\":\"x\"},{\"toolName\":\"  \"}]}]",
        // directories is not an array / holds a non-string.
        "[{\"type\":\"addDirectories\",\"directories\":\"/tmp\"}]",
        "[{\"type\":\"addDirectories\",\"directories\":[7]}]",
    };
    for (cases) |json| {
        const applied = apply(testing.allocator, json, rec.sink());
        try testing.expect(!applied.any());
    }
    try testing.expectEqual(@as(usize, 0), rec.rules.items.len);
    try testing.expectEqual(@as(usize, 0), rec.modes.items.len);
    try testing.expectEqual(@as(usize, 0), rec.dirs.items.len);
}

test "a null raw field applies nothing" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    const applied = apply(testing.allocator, null, rec.sink());
    try testing.expect(!applied.any());
    try testing.expectEqual(@as(usize, 0), applied.skipped);
}

test "a sink with no callback for an entry type counts it skipped" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    var partial = rec.sink();
    partial.set_mode = null;
    const json =
        \\[{"type":"setMode","mode":"acceptEdits","destination":"session"}]
    ;
    const applied = apply(testing.allocator, json, partial);
    try testing.expectEqual(@as(usize, 0), applied.modes);
    try testing.expectEqual(@as(usize, 1), applied.skipped);
}

test "a sink that refuses an entry reports it skipped and keeps going" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    rec.refuse = true;
    const json =
        \\[{"type":"setMode","mode":"acceptEdits","destination":"session"},
        \\ {"type":"addDirectories","directories":["/tmp/extra"],"destination":"session"}]
    ;
    const applied = apply(testing.allocator, json, rec.sink());
    try testing.expect(!applied.any());
    try testing.expectEqual(@as(usize, 2), applied.skipped);
}

test "the entry count is capped" {
    var rec = Recorder.init(testing.allocator);
    defer rec.deinit();
    var buf = std.array_list.Managed(u8).init(testing.allocator);
    defer buf.deinit();
    try buf.append('[');
    var i: usize = 0;
    while (i < max_entries + 10) : (i += 1) {
        if (i > 0) try buf.append(',');
        try buf.appendSlice("{\"type\":\"addDirectories\",\"directories\":[\"/tmp/x\"]}");
    }
    try buf.append(']');
    const applied = apply(testing.allocator, buf.items, rec.sink());
    try testing.expectEqual(max_entries, applied.directories);
}
