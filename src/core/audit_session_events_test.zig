//! enterprise-ops-005 regression tests: the session-lifecycle audit record
//! must name the session it actually opens.
//!
//! `AgentRuntime.initFromSession` calls the ordinary constructor first, which
//! used to mint a session id, stamp it on the audit attribution AND write
//! `session_start` with it -- and then `initFromSession` threw that id away
//! and substituted the resumed one. So every `--resume` / `--continue` run
//! wrote a `session_start` naming a session that never existed, while every
//! subsequent line on disk carried the resumed id. A SIEM could not join the
//! opening event to the session it opens, which is the whole point of the
//! event, and there was no `session_resume` for the real id either.
//!
//! These tests build a real `AgentRuntime` over a tmp tree (the dependency
//! bundle mirrors `core/hooks_runtime_wire_test.zig`'s Harness) and read the
//! audit log back off disk.

const std = @import("std");
const rt = @import("zcode_runtime");
const agent_runtime = @import("../agent_runtime.zig");
const config_mod = @import("config.zig");
const policy_mod = @import("../policy/policy.zig");
const logger_mod = @import("logger.zig");
const session_store = @import("../session/store.zig");
const mcp_client = @import("../mcp/client.zig");
const paths = @import("paths.zig");
const env = @import("env.zig");
const clock = @import("clock.zig");
const test_helpers = @import("test_helpers.zig");

const testing = std.testing;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Override HOME (and clear XDG_CONFIG_HOME) so settings/cost sidecars resolve
/// under the tmp tree rather than the developer's real home. Mirrors the
/// module-private helper in `core/hooks_runtime_wire_test.zig`.
const HomeOverride = struct {
    prev_home: ?[]u8,
    prev_xdg: ?[]u8,
    allocator: std.mem.Allocator,

    fn install(allocator: std.mem.Allocator, home: []const u8) !HomeOverride {
        const prev_home = if (env.getOwned(allocator, "HOME")) |v| v else |_| null;
        const prev_xdg = if (env.getOwned(allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;

        const home_z = try allocator.dupeSentinel(u8, home, 0);
        defer allocator.free(home_z);
        _ = setenv("HOME", home_z, 1);
        _ = unsetenv("XDG_CONFIG_HOME");

        const zcode_home = try std.fs.path.join(allocator, &.{ home, ".zcode" });
        defer allocator.free(zcode_home);
        try paths.ensureDir(zcode_home);

        return .{ .prev_home = prev_home, .prev_xdg = prev_xdg, .allocator = allocator };
    }

    fn deinit(self: *HomeOverride) void {
        if (self.prev_home) |h| {
            if (self.allocator.dupeSentinel(u8, h, 0)) |z| {
                defer self.allocator.free(z);
                _ = setenv("HOME", z, 1);
            } else |_| {}
            self.allocator.free(h);
        } else {
            _ = unsetenv("HOME");
        }
        if (self.prev_xdg) |x| {
            if (self.allocator.dupeSentinel(u8, x, 0)) |z| {
                defer self.allocator.free(z);
                _ = setenv("XDG_CONFIG_HOME", z, 1);
            } else |_| {}
            self.allocator.free(x);
        } else {
            _ = unsetenv("XDG_CONFIG_HOME");
        }
    }
};

/// Every dependency `AgentRuntime` needs, all under `root`.
const Deps = struct {
    cfg: config_mod.Config,
    policy: policy_mod.Policy,
    audit: logger_mod.AuditLogger,
    store: session_store.Store,
    mcp: mcp_client.Client,
    logs_dir: []u8,
    sessions_dir: []u8,
    registry_path: []u8,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator, root: []const u8) !*Deps {
        const self = try allocator.create(Deps);
        errdefer allocator.destroy(self);
        self.allocator = allocator;

        self.logs_dir = try std.fs.path.join(allocator, &.{ root, "logs" });
        errdefer allocator.free(self.logs_dir);
        self.sessions_dir = try std.fs.path.join(allocator, &.{ root, "sessions" });
        errdefer allocator.free(self.sessions_dir);
        self.registry_path = try std.fs.path.join(allocator, &.{ root, "mcp", "registry.json" });
        errdefer allocator.free(self.registry_path);

        self.cfg = try config_mod.Config.init(allocator);
        errdefer self.cfg.deinit(allocator);
        self.policy = try policy_mod.Policy.init(allocator);
        errdefer self.policy.deinit();
        self.audit = try logger_mod.AuditLogger.init(allocator, self.logs_dir);
        errdefer self.audit.deinit();
        self.store = try session_store.Store.init(allocator, self.sessions_dir, false);
        errdefer self.store.deinit();
        self.mcp = try mcp_client.Client.init(allocator, self.registry_path);
        return self;
    }

    fn deinit(self: *Deps) void {
        self.mcp.deinit();
        self.store.deinit();
        self.audit.deinit();
        self.policy.deinit();
        self.cfg.deinit(self.allocator);
        self.allocator.free(self.logs_dir);
        self.allocator.free(self.sessions_dir);
        self.allocator.free(self.registry_path);
        self.allocator.destroy(self);
    }
};

fn readAuditLog(allocator: std.mem.Allocator, logs_dir: []const u8) ![]u8 {
    const bucket = @divTrunc(clock.nowSeconds(), 86_400);
    const filename = try std.fmt.allocPrint(allocator, "audit-{d}.jsonl", .{bucket});
    defer allocator.free(filename);
    const path = try std.fs.path.join(allocator, &.{ logs_dir, filename });
    defer allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1024 * 1024));
}

/// Fail if any session id mentioned anywhere in `log` differs from
/// `expected`. Covers both the `actor` envelope (`"session":"<id>"`) and the
/// payload, which is JSON-encoded as a string and so appears escaped
/// (`\"session\":\"<id>\"`). Catches exactly the phantom-id symptom: an entry
/// naming a session nothing else on disk refers to.
fn expectEverySessionIdIs(log: []const u8, expected: []const u8, needle: []const u8, terminator: u8) !void {
    var i: usize = 0;
    var seen: usize = 0;
    while (std.mem.indexOfPos(u8, log, i, needle)) |hit| {
        const start = hit + needle.len;
        const rest = log[start..];
        const end = std.mem.indexOfScalar(u8, rest, terminator) orelse rest.len;
        const id = rest[0..end];
        if (id.len > 0) {
            seen += 1;
            testing.expectEqualStrings(expected, id) catch |err| {
                std.debug.print("audit log names an unexpected session id: {s}\n", .{id});
                return err;
            };
        }
        i = start + end;
    }
    try testing.expect(seen > 0);
}

test "enterprise-ops-005: a resumed session's lifecycle record names the resumed id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    var home = try HomeOverride.install(testing.allocator, root);
    defer home.deinit();

    const deps = try Deps.init(testing.allocator, root);
    defer deps.deinit();

    // Persist a session with one turn, so there is something to resume.
    const original_id = try deps.store.createSessionId();
    defer testing.allocator.free(original_id);
    try deps.store.appendTurn(original_id, .user, "hello", "");

    var loaded = try deps.store.load(original_id);
    defer loaded.deinit(testing.allocator);

    var runtime = try agent_runtime.AgentRuntime.initFromSession(
        testing.allocator,
        root,
        &deps.cfg,
        &deps.policy,
        &deps.audit,
        &deps.store,
        &deps.mcp,
        null,
        &loaded,
        false,
        false,
        false,
        false,
    );
    defer runtime.deinit();

    try testing.expectEqualStrings(original_id, runtime.session_id);

    const log = try readAuditLog(testing.allocator, deps.logs_dir);
    defer testing.allocator.free(log);

    // A lifecycle record exists for the resumed session...
    try testing.expect(std.mem.indexOf(u8, log, "session_resume") != null);
    // ...and no `session_start` naming the id that was minted and discarded.
    try testing.expect(std.mem.indexOf(u8, log, "session_start") == null);
    // Every session id in the log -- attribution envelope and payload alike --
    // is the resumed one.
    try expectEverySessionIdIs(log, original_id, "\"session\":\"", '"');
    try expectEverySessionIdIs(log, original_id, "\\\"session\\\":\\\"", '\\');
}

test "enterprise-ops-005: a fresh session still writes session_start for its own id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    var home = try HomeOverride.install(testing.allocator, root);
    defer home.deinit();

    const deps = try Deps.init(testing.allocator, root);
    defer deps.deinit();

    var runtime = try agent_runtime.AgentRuntime.init(
        testing.allocator,
        root,
        &deps.cfg,
        &deps.policy,
        &deps.audit,
        &deps.store,
        &deps.mcp,
        null,
        false,
        false,
        false,
        false,
    );
    const session_id = try testing.allocator.dupe(u8, runtime.session_id);
    defer testing.allocator.free(session_id);
    runtime.deinit();

    const log = try readAuditLog(testing.allocator, deps.logs_dir);
    defer testing.allocator.free(log);

    try testing.expect(std.mem.indexOf(u8, log, "session_start") != null);
    try testing.expect(std.mem.indexOf(u8, log, "session_resume") == null);
    try expectEverySessionIdIs(log, session_id, "\"session\":\"", '"');
    try expectEverySessionIdIs(log, session_id, "\\\"session\\\":\\\"", '\\');
}
