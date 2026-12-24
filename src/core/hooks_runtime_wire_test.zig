//! Phase 5 (PRD #534, hooks-01) RUNTIME wiring integration tests.
//!
//! `core/hooks_lifecycle_test.zig` proves the hook ENGINE (`hooks.runEvent`)
//! produces the right `HookRunResult` for each lifecycle event. These tests
//! prove the next link in the chain: the live `AgentRuntime` actually CALLS the
//! engine at its lifecycle points and acts on the result -- SessionStart's
//! additionalContext reaches the session history, a UserPromptSubmit exit-2
//! blocks, and a Stop exit-2 surfaces the force-continue signal.
//!
//! The runtime's firing path is suppressed under `is_test` by default (so the
//! 2200+ hermetic unit tests never spawn hooks); these tests opt in explicitly
//! via `agent_runtime.hooks_test_override`, matching the task contract "gate so
//! it does not fire under test unless a test explicitly drives it".
//!
//! Each test builds a minimal real `AgentRuntime` (all deps under a tmp tree)
//! with a hermetic user-scope `settings.json`, then drives the runtime's own
//! `fireLifecycleHook` / `maybeFireSessionStart` helpers and asserts on the
//! resulting `LifecycleOutcome` and the session `History`.

const std = @import("std");
const rt = @import("zcode_runtime");
const agent_runtime = @import("../agent_runtime.zig");
const hooks = @import("hooks.zig");
const config_mod = @import("config.zig");
const policy_mod = @import("../policy/policy.zig");
const logger_mod = @import("logger.zig");
const session_store = @import("../session/store.zig");
const mcp_client = @import("../mcp/client.zig");
const paths = @import("paths.zig");
const env = @import("env.zig");
const test_helpers = @import("test_helpers.zig");
const cost_mod = @import("cost.zig");
const budget_control_mod = @import("budget_control.zig");
const sdk_headless = @import("../sdk/headless.zig");
const mock_provider = @import("../providers/mock.zig");
const hook_notice = @import("hook_notice.zig");
const prompt_helpers = @import("prompt_helpers.zig");

const testing = std.testing;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Override HOME (and clear XDG_CONFIG_HOME) so the user settings source resolves
/// under `home`; creates `{home}/.zcode` so paths.resolve pins zcode_home there.
/// Mirrors the helper in hooks_lifecycle_test.zig (that one is module-private).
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
            const z = self.allocator.dupeSentinel(u8, h, 0) catch return;
            defer self.allocator.free(z);
            _ = setenv("HOME", z, 1);
            self.allocator.free(h);
        } else {
            _ = unsetenv("HOME");
        }
        if (self.prev_xdg) |x| {
            const z = self.allocator.dupeSentinel(u8, x, 0) catch return;
            defer self.allocator.free(z);
            _ = setenv("XDG_CONFIG_HOME", z, 1);
            self.allocator.free(x);
        } else {
            _ = unsetenv("XDG_CONFIG_HOME");
        }
    }
};

fn writeFileMakingDirs(dir: std.Io.Dir, sub_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |parent| {
        dir.createDirPath(rt.io, parent) catch {};
    }
    try dir.writeFile(rt.io, .{ .sub_path = sub_path, .data = data });
}

/// Bundle the heavyweight runtime dependencies so each test sets them up with a
/// single call and tears them down with `defer harness.deinit()`. All paths live
/// under the test's tmp tree, so the runtime is fully hermetic.
const Harness = struct {
    cfg: config_mod.Config,
    policy: policy_mod.Policy,
    audit: logger_mod.AuditLogger,
    store: session_store.Store,
    mcp: mcp_client.Client,
    runtime: agent_runtime.AgentRuntime,
    cwd: []u8,
    logs_dir: []u8,
    sessions_dir: []u8,
    registry_path: []u8,
    allocator: std.mem.Allocator,

    /// `root` is the tmp dir's absolute realpath (from tmpDirCwd). Dep dirs are
    /// derived from it via path.join -- they need not pre-exist because each
    /// dependency's init() calls paths.ensureDir on its own directory.
    fn init(allocator: std.mem.Allocator, root: []const u8, cwd: []const u8) !*Harness {
        const self = try allocator.create(Harness);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.cwd = try allocator.dupe(u8, cwd);
        errdefer allocator.free(self.cwd);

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
        errdefer self.mcp.deinit();

        self.runtime = try agent_runtime.AgentRuntime.init(
            allocator,
            self.cwd,
            &self.cfg,
            &self.policy,
            &self.audit,
            &self.store,
            &self.mcp,
            null,
            false,
            false,
            false,
            false,
        );
        return self;
    }

    fn deinit(self: *Harness) void {
        self.runtime.deinit();
        self.mcp.deinit();
        self.store.deinit();
        self.audit.deinit();
        self.policy.deinit();
        self.cfg.deinit(self.allocator);
        self.allocator.free(self.cwd);
        self.allocator.free(self.logs_dir);
        self.allocator.free(self.sessions_dir);
        self.allocator.free(self.registry_path);
        self.allocator.destroy(self);
    }

    /// True when the session history contains a turn whose content includes
    /// `needle` -- the test assertion for "injected context reached the session".
    fn historyContains(self: *Harness, needle: []const u8) bool {
        for (self.runtime.history.view()) |turn| {
            if (std.mem.indexOf(u8, turn.content, needle) != null) return true;
        }
        return false;
    }

    /// Point the runtime at the scripted mock provider so a loop-level test can
    /// drive `handlePromptDetailed` through the real turn loop without any
    /// network. The runtime owns `active_provider`/`active_model`, so free the
    /// old slices before re-duping. `intent_reprompt_enabled` is turned off so
    /// the non-native (mock) no-tool-call path ends the inner loop cleanly on a
    /// plain answer rather than nudging for tool calls.
    fn useMockProvider(self: *Harness) !void {
        const reassigned_1 = try self.allocator.dupe(u8, "mock");
        self.allocator.free(self.runtime.active_provider);
        self.runtime.active_provider = reassigned_1;
        const reassigned_2 = try self.allocator.dupe(u8, "mock-agent");
        self.allocator.free(self.runtime.active_model);
        self.runtime.active_model = reassigned_2;
        self.cfg.intent_reprompt_enabled = false;
    }
};

test "runtime: SessionStart additionalContext reaches the session history" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // User-scope SessionStart hook echoing additionalContext.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"SessionStart":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"additionalContext\":\"SESSION_INJECTED\"}}'"}]}]}}
    );

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();

    // Fire SessionStart exactly as the first turn does. The hook's
    // additionalContext must be injected into the session history.
    h.runtime.maybeFireSessionStart();
    try testing.expect(h.runtime.session_start_fired);
    try testing.expect(h.historyContains("SESSION_INJECTED"));

    // A second call is a no-op (once-per-session), so the context is not
    // duplicated and no second hook runs.
    h.runtime.maybeFireSessionStart();
}

test "a plain session fires SessionStart and NOT Setup" {
    // "Fires only when you launch Claude Code with --init-only, or with
    // --init or --maintenance in non-interactive mode ... For per-session
    // initialization, use SessionStart instead."
    //
    // The runtime used to fire Setup from the first turn of every session,
    // right beside SessionStart, which made a Setup hook a second,
    // mis-spelled SessionStart -- exactly the confusion the docs call out --
    // and left the real, flag-triggered event with no firing point at all.
    // `main.zig` now owns Setup, ahead of the turn loop, so this pins the
    // negative half: a session nothing asked to initialize runs no Setup hook.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Both events are configured, so the test is discriminating in both
    // directions rather than merely asserting silence.
    const setup_stamp = try std.fs.path.join(alloc, &.{ root, "setup-ran" });
    defer alloc.free(setup_stamp);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"Setup":[{{"matcher":"*","hooks":[{{"type":"command","command":"touch '{s}'"}}]}}],"SessionStart":[{{"matcher":"startup","hooks":[{{"type":"command","command":"echo SESSION_START_INJECTED"}}]}}]}}}}
    , .{setup_stamp});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"ANSWER\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    var result = try h.runtime.handlePromptDetailed("say something");
    defer result.deinit(alloc);

    // SessionStart still fires, and its plain stdout still becomes context.
    try testing.expect(h.historyContains("SESSION_START_INJECTED"));
    // Setup did not.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(rt.io, setup_stamp, .{}),
    );
}

test "hooks-permissions-02: TaskCompleted fires exactly once on the done transition, not on every update" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "task_completed_count.txt" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"TaskCompleted\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"echo x >> '{s}'\"}}]}}]}}}}",
        .{sentinel},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    const task = @import("../tools/task.zig");
    const created = try task.taskCreate(alloc, cwd, "swarm-task", "test task", "");
    defer alloc.free(created);

    // Extract the numeric id from "task created\nid=<N>\n...".
    const id_line_start = std.mem.indexOf(u8, created, "id=").? + 3;
    const id_line_end = std.mem.indexOfScalarPos(u8, created, id_line_start, '\n').?;
    const id = created[id_line_start..id_line_end];

    // First transition into "done": TaskCompleted fires once.
    const upd1 = try task.taskUpdate(alloc, cwd, id, null, null, "done", null, null);
    defer alloc.free(upd1);
    const after_first = std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096)) catch |err| {
        std.debug.print("TaskCompleted hook did not fire on first done transition: {any}\n", .{err});
        return error.TaskCompletedHookDidNotRun;
    };
    defer alloc.free(after_first);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, after_first, "x\n"));

    // A subsequent update that is STILL done (e.g. editing the summary) does
    // not re-fire TaskCompleted -- it only fires on the transition.
    const upd2 = try task.taskUpdate(alloc, cwd, id, null, "revised summary", "done", null, null);
    defer alloc.free(upd2);
    const after_second = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(after_second);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, after_second, "x\n"));
}

test "a TaskCompleted hook exiting 2 keeps the task open and its stderr is the tool result" {
    // Docs, hooks#taskcompleted-decision-control: "Exit code 2: the task is
    // not marked as completed and the stderr message is fed back to the model
    // as feedback", and for a TaskUpdate call "Claude receives the reason as
    // the tool result and the turn continues". Both halves are asserted,
    // because the hook used to fire and have its verdict discarded: the task
    // was written as completed BEFORE the hook ran, and the result the model
    // got was the ordinary record dump.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"TaskCompleted":[{"matcher":"*","hooks":[{"type":"command","command":"echo 'the test suite has to pass first' >&2; exit 2"}]}]}}
    );

    const task = @import("../tools/task.zig");
    const created = try task.taskCreate(alloc, cwd, "swarm-task", "test task", "");
    defer alloc.free(created);
    const id_start = std.mem.indexOf(u8, created, "id=").? + 3;
    const id_end = std.mem.indexOfScalarPos(u8, created, id_start, '\n').?;
    const id = created[id_start..id_end];

    const blocked = try task.taskUpdate(alloc, cwd, id, null, null, "completed", null, null);
    defer alloc.free(blocked);

    // The hook's own feedback is what came back.
    try testing.expect(std.mem.indexOf(u8, blocked, "the test suite has to pass first") != null);
    // And the record says the task is still open, both in the result and on
    // disk -- "is not marked as completed" is about the record.
    try testing.expect(std.mem.indexOf(u8, blocked, "status=completed") == null);
    const after = try task.taskGet(alloc, cwd, id);
    defer alloc.free(after);
    try testing.expect(std.mem.indexOf(u8, after, "status=completed") == null);

    // The transition is still available: with the hook satisfied (here,
    // removed) the same call closes the task.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", "{}");
    const closed = try task.taskUpdate(alloc, cwd, id, null, null, "completed", null, null);
    defer alloc.free(closed);
    try testing.expect(std.mem.indexOf(u8, closed, "status=completed") != null);
}

test "a blocking TaskCompleted hook cannot leave a finished background agent unresolved" {
    // The veto is a model-facing contract: "the task is not marked as
    // completed and the stderr message is fed back to the model as feedback".
    // zcode's own bookkeeping path has no model to feed back to and no caller
    // that retries -- `finishBackgroundAgentTask` is `void` and drops the
    // string -- so a veto there does not keep the task open for someone to
    // close later, it loses the fact that the agent finished at all. Worse,
    // nothing resolves it afterwards: `refreshTaskRuntimeState` only rescues a
    // `running` record that has a `run_pid`, and an in-process background
    // agent never sets one.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"TaskCompleted":[{"matcher":"*","hooks":[{"type":"command","command":"echo 'not so fast' >&2; exit 2"}]}]}}
    );

    const task = @import("../tools/task.zig");
    const created = try task.taskCreate(alloc, cwd, "swarm-task", "background agent: default", "");
    defer alloc.free(created);
    const id_start = std.mem.indexOf(u8, created, "id=").? + 3;
    const id_end = std.mem.indexOfScalarPos(u8, created, id_start, '\n').?;
    const id = created[id_start..id_end];

    // What `spawnBackgroundAgent` does, then what the finished thread does.
    const running = try task.taskUpdateInternal(alloc, cwd, id, null, null, "running", "background agent started", null);
    alloc.free(running);
    const finished = try task.taskUpdateInternal(alloc, cwd, id, null, null, "done", "the agent's result", null);
    defer alloc.free(finished);

    // The agent really did finish, so the record says so -- on disk, which is
    // the only place anything will look afterwards.
    const after = try task.taskGet(alloc, cwd, id);
    defer alloc.free(after);
    try testing.expect(std.mem.indexOf(u8, after, "status=done") != null);
    try testing.expect(std.mem.indexOf(u8, after, "status=running") == null);
    // And no veto prose in the result the caller frees unread.
    try testing.expect(std.mem.indexOf(u8, finished, "NOT marked completed") == null);
}

test "a TaskCompleted hook's continue:false is ignored on TaskUpdate and honoured on TaskOutput" {
    // The documented opt-out is "on a `TaskUpdate` call", which is a property
    // of the call and not of the event (hooks#taskcompleted-decision-control).
    // TaskOutput with an `output` argument resolves the task through the same
    // gate but is NOT that call, so the universal `continue: false` latch
    // applies to it like it does to every other event.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"TaskCompleted":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"continue\":false,\"stopReason\":\"HALT-AFTER-TASK\"}'"}]}]}}
    );

    const task = @import("../tools/task.zig");
    var latch: hooks.StopLatch = .{};
    const guard = hooks.installStopLatch(&latch);
    defer guard.release();
    hooks.clearStopRequest();

    {
        const created = try task.taskCreate(alloc, cwd, "swarm-task", "closed by TaskUpdate", "");
        defer alloc.free(created);
        const s = std.mem.indexOf(u8, created, "id=").? + 3;
        const id = created[s..std.mem.indexOfScalarPos(u8, created, s, '\n').?];

        const upd = try task.taskUpdate(alloc, cwd, id, null, null, "done", null, null);
        defer alloc.free(upd);
        try testing.expect(std.mem.indexOf(u8, upd, "status=done") != null);
        try testing.expect(hooks.stopRequested() == null);
    }

    {
        const created = try task.taskCreate(alloc, cwd, "swarm-task", "closed by TaskOutput", "");
        defer alloc.free(created);
        const s = std.mem.indexOf(u8, created, "id=").? + 3;
        const id = created[s..std.mem.indexOfScalarPos(u8, created, s, '\n').?];

        const out = try task.taskOutput(alloc, cwd, id, "the result", null, false);
        defer alloc.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "status=done") != null);
        const stop = hooks.stopRequested() orelse return error.StopNotLatched;
        try testing.expectEqualStrings("HALT-AFTER-TASK", stop.reason);
    }

    hooks.clearStopRequest();
}

test "runtime: UserPromptSubmit exit-2 blocks the prompt with its reason" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"UserPromptSubmit":[{"matcher":"*","hooks":[{"type":"command","command":"echo PROMPT_DENIED; exit 2"}]}]}}
    );

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();

    const outcome = h.runtime.fireLifecycleHook(.{
        .event = .user_prompt_submit,
        .cwd = h.runtime.cwd,
        .prompt = "do the thing",
    });
    defer if (outcome.reason) |r| alloc.free(r);

    // exit 2 -> blocked; the runtime short-circuits the turn with this reason.
    try testing.expect(outcome.blocked);
    try testing.expect(outcome.reason != null);
    try testing.expect(std.mem.indexOf(u8, outcome.reason.?, "PROMPT_DENIED") != null);
}

test "runtime: Stop exit-2 surfaces the force-continue signal" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"Stop":[{"matcher":"*","hooks":[{"type":"command","command":"echo CONTINUE_PLEASE; exit 2"}]}]}}
    );

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();

    const outcome = h.runtime.fireLifecycleHook(.{
        .event = .stop,
        .cwd = h.runtime.cwd,
    });
    defer if (outcome.reason) |r| alloc.free(r);

    // Stop is blocking-capable: exit 2 is the force-continue signal the turn
    // loop acts on (re-enter the model loop with the reason as a nudge).
    try testing.expect(outcome.blocked);
    try testing.expect(outcome.reason != null);
    try testing.expect(std.mem.indexOf(u8, outcome.reason.?, "CONTINUE_PLEASE") != null);
}

test "runtime: a non-blocking Stop hook does not force continuation" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Exit 0 -> not blocked; the turn stops normally.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"Stop":[{"matcher":"*","hooks":[{"type":"command","command":"echo ok; exit 0"}]}]}}
    );

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();

    const outcome = h.runtime.fireLifecycleHook(.{
        .event = .stop,
        .cwd = h.runtime.cwd,
    });
    defer if (outcome.reason) |r| alloc.free(r);
    try testing.expect(!outcome.blocked);
}

test "runtime: hooks suppressed under is_test when override is off" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A hook that WOULD block; but with the override off it must never fire.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"UserPromptSubmit":[{"matcher":"*","hooks":[{"type":"command","command":"echo NOPE; exit 2"}]}]}}
    );

    // Override deliberately NOT enabled: the default is_test suppression holds.
    try testing.expect(!agent_runtime.hooks_test_override);

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();

    const outcome = h.runtime.fireLifecycleHook(.{
        .event = .user_prompt_submit,
        .cwd = h.runtime.cwd,
        .prompt = "hello",
    });
    defer if (outcome.reason) |r| alloc.free(r);
    // Suppressed -> no block, no reason: hermetic tests stay hook-free.
    try testing.expect(!outcome.blocked);
    try testing.expect(outcome.reason == null);
    try testing.expect(!h.historyContains("NOPE"));
}

// ── Phase 22 (agent-loop-deep-12): loop-level Stop-hook continuation ───────────
//
// The four tests above prove the runtime's `fireLifecycleHook(.stop)` helper
// returns the right `LifecycleOutcome`. The two tests below prove the next link:
// the turn loop in `handlePromptDetailedWithModeAndReporter` actually FIRES the
// Stop hook at turn-end and, on an exit-2 block, runs one more model round
// (injecting the hook's reason as a system turn). They drive the loop through
// the scripted `mock` provider, so there is no network.

/// Scope `ZCODE_MOCK_RESPONSES` for one test: the mock provider returns these
/// JSON envelopes in order (clamping at the last), so two distinct responses let
/// a test prove whether the loop ran a second model round.
const MockResponses = struct {
    fn install(alloc: std.mem.Allocator, json_array: []const u8) !void {
        const z = try alloc.dupeSentinel(u8, json_array, 0);
        defer alloc.free(z);
        _ = setenv("ZCODE_MOCK_RESPONSES", z, 1);
    }
    fn clear() void {
        _ = unsetenv("ZCODE_MOCK_RESPONSES");
    }
};

test "runtime loop: a blocking Stop hook forces exactly one more model round" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A Stop hook that exits 2 (force-continue) on its FIRST invocation and 0
    // thereafter, using an absolute counter file so re-entry is detected. The
    // blocking reason is printed on stdout so the loop injects it as a system
    // turn (the existing helper tests confirm stdout becomes the reason).
    const counter = try std.fmt.allocPrint(alloc, "{s}/.stop_count", .{cwd});
    defer alloc.free(counter);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"Stop":[{{"matcher":"*","hooks":[{{"type":"command","command":"n=$(cat '{s}' 2>/dev/null || echo 0); echo $((n+1)) > '{s}'; if [ \"$n\" = \"0\" ]; then echo STOP_HOOK_CONTINUE; exit 2; fi; exit 0"}}]}}]}}}}
    , .{ counter, counter });
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    // Two distinct scripted answers: the loop ending on the SECOND proves a
    // forced continuation ran a second model round.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"FIRST_ANSWER\",\"tool_calls\":[]}","{\"assistant\":\"SECOND_ANSWER\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    // The turn-level reactive-compaction guard must be preserved across a Stop
    // continuation (reference query.ts:1292-1297 keeps hasAttemptedReactiveCompact
    // so a hook->retry->error spiral cannot reset the guard). The runtime tracks
    // it per-call; the loop's `compaction_applied_any` accumulator lives outside
    // the stop-retry label, so it cannot be reset by a continuation -- assert the
    // turn does not spuriously report compaction either.
    var result = try h.runtime.handlePromptDetailed("say something");
    defer result.deinit(alloc);

    // The Stop hook blocked once, so the loop ran a second round and ended on
    // the second scripted answer.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "SECOND_ANSWER") != null);
    // The hook's force-continue reason was injected as a system turn.
    try testing.expect(h.historyContains("STOP_HOOK_CONTINUE"));
    // No spurious compaction flag (the continuation must not flip it on).
    try testing.expect(!result.compaction_applied);
}

test "runtime loop: a non-blocking Stop hook ends the turn with no extra round" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A Stop hook that exits 0 (no force-continue): the turn ends after the
    // first model round and the hook's stdout is NOT injected as a continuation.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"Stop":[{"matcher":"*","hooks":[{"type":"command","command":"echo STOP_HOOK_NOOP; exit 0"}]}]}}
    );

    // Distinct response markers from the blocking test above: the mock provider
    // keys its process-global response index by the script hash and only resets
    // the index when the hash changes, so reusing the other test's exact array
    // would carry its advanced index into this test. Unique content -> unique
    // hash -> index resets to 0 here (mock.zig:nextScriptedResponseIndex).
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"NOOP_ANSWER_ONE\",\"tool_calls\":[]}","{\"assistant\":\"NOOP_ANSWER_TWO\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    var result = try h.runtime.handlePromptDetailed("say something");
    defer result.deinit(alloc);

    // No continuation: the turn ended on the FIRST scripted answer and the
    // non-blocking hook's stdout was never injected into history.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "NOOP_ANSWER_ONE") != null);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "NOOP_ANSWER_TWO") == null);
    try testing.expect(!h.historyContains("STOP_HOOK_NOOP"));
}

test "bench-r23 fix-up: the stop after a forced continuation carries stop_hook_active true" {
    // The regression. `stop_hook_active` was added as the documented loop
    // guard, and the only test for its `true` branch called `hooks.run`
    // directly with the field already set -- which proves the payload
    // serialiser, not the runtime. Through `AgentRuntime` the value could
    // never be `true`: the Stop fire site was gated on
    // `stop_hook_continuations < max_stop_hook_continuations` with the cap
    // hard-coded to 1, so the stop at the end of the forced continuation --
    // the one dispatch that would carry `true` -- was the one the gate
    // skipped. A hook could not tell its re-run from a first stop no matter
    // what it did.
    //
    // So this drives a real turn and reads BOTH payloads off disk: the first
    // stop must say `false`, and the stop after the block must say `true`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // One payload file per invocation, numbered by a counter file, so the two
    // dispatches can be compared instead of the second overwriting the first.
    //
    // The whole hook is a BRACE GROUP, and that is load-bearing:
    // `runCommandWithStdin` appends `< <payload temp file>` to the command
    // string, and in sh that redirect binds to the last simple command alone.
    // Written as a bare list the `cat` would read the inherited (empty) stdin
    // and every payload file would come out empty; the group makes the
    // redirect the group's, so the `cat` inside it sees the payload.
    const counter = try std.fmt.allocPrint(alloc, "{s}/.stop_n", .{cwd});
    defer alloc.free(counter);
    const payload_prefix = try std.fmt.allocPrint(alloc, "{s}/stop-payload", .{cwd});
    defer alloc.free(payload_prefix);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"Stop":[{{"matcher":"*","hooks":[{{"type":"command","command":"{{ n=$(cat '{s}' 2>/dev/null || echo 0); n=$((n+1)); echo $n > '{s}'; cat > '{s}'.$n; if [ \"$n\" = \"1\" ]; then echo GUARD_CONTINUE; exit 2; fi; }}"}}]}}]}}}}
    , .{ counter, counter, payload_prefix });
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"GUARD_ANSWER_ONE\",\"tool_calls\":[]}","{\"assistant\":\"GUARD_ANSWER_TWO\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    var result = try h.runtime.handlePromptDetailed("say something");
    defer result.deinit(alloc);

    // The block was honoured, so a second round ran -- without that there is
    // no second stop to inspect.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "GUARD_ANSWER_TWO") != null);

    const first_path = try std.fmt.allocPrint(alloc, "{s}.1", .{payload_prefix});
    defer alloc.free(first_path);
    const second_path = try std.fmt.allocPrint(alloc, "{s}.2", .{payload_prefix});
    defer alloc.free(second_path);

    const first = try std.Io.Dir.cwd().readFileAlloc(rt.io, first_path, alloc, .limited(64 * 1024));
    defer alloc.free(first);
    var first_parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, first, .{});
    defer first_parsed.deinit();
    try testing.expectEqual(false, first_parsed.value.object.get("stop_hook_active").?.bool);

    // The payload the field exists for, and the one no test could reach
    // before: this stop is happening only because the hook blocked.
    const second = std.Io.Dir.cwd().readFileAlloc(rt.io, second_path, alloc, .limited(64 * 1024)) catch |err| {
        std.debug.print("the Stop hook never fired a second time: {s} ({any})\n", .{ second_path, err });
        return error.StopHookDidNotReFire;
    };
    defer alloc.free(second);
    var second_parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, second, .{});
    defer second_parsed.deinit();
    try testing.expectEqual(true, second_parsed.value.object.get("stop_hook_active").?.bool);
}

test "bench-r23 fix-up: CLAUDE_CODE_STOP_HOOK_BLOCK_CAP bounds the blocks and the overridden stop still fires" {
    // The other half: the documented variable had no reader anywhere in the
    // tree (`grep -rn STOP_HOOK_BLOCK_CAP src/` was empty) and the hard-coded
    // 1 it replaces was applied as "may this hook fire?" rather than "may this
    // block stand?".
    //
    // The hook here ALWAYS blocks, so with the cap at 2 the only way the turn
    // can end is the override. What that must leave behind: three dispatches
    // (two whose block was honoured, one whose block was overridden), not two,
    // because "Claude Code overrides it and ends the turn anyway" is about the
    // veto and not about whether the hook runs.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const counter = try std.fmt.allocPrint(alloc, "{s}/.cap_n", .{cwd});
    defer alloc.free(counter);
    const payload_prefix = try std.fmt.allocPrint(alloc, "{s}/cap-payload", .{cwd});
    defer alloc.free(payload_prefix);
    // Brace-grouped for the same reason as the test above: the appended
    // `< <payload file>` must be the group's redirect, not just `exit 2`'s.
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"Stop":[{{"matcher":"*","hooks":[{{"type":"command","command":"{{ n=$(cat '{s}' 2>/dev/null || echo 0); n=$((n+1)); echo $n > '{s}'; cat > '{s}'.$n; echo CAP_CONTINUE; exit 2; }}"}}]}}]}}}}
    , .{ counter, counter, payload_prefix });
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"CAP_ANSWER_ONE\",\"tool_calls\":[]}","{\"assistant\":\"CAP_ANSWER_TWO\",\"tool_calls\":[]}","{\"assistant\":\"CAP_ANSWER_THREE\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    try env.setOverride(hooks.STOP_HOOK_BLOCK_CAP_ENV, "2");
    defer env.clearOverrides();

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    // It TERMINATES -- with no cap an always-blocking hook never lets the turn
    // end, which is the unbounded bill the variable exists to stop.
    var result = try h.runtime.handlePromptDetailed("say something");
    defer result.deinit(alloc);

    const counted = try std.Io.Dir.cwd().readFileAlloc(rt.io, counter, alloc, .limited(1024));
    defer alloc.free(counted);
    try testing.expectEqualStrings("3", std.mem.trim(u8, counted, " \t\r\n"));

    // Two continuations were granted, so the turn got as far as the third
    // scripted answer and no further.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "CAP_ANSWER_THREE") != null);

    // The overridden dispatch is a real dispatch with the guard set, so a hook
    // that wants to behave differently on its last call can see that it is.
    const third_path = try std.fmt.allocPrint(alloc, "{s}.3", .{payload_prefix});
    defer alloc.free(third_path);
    const third = try std.Io.Dir.cwd().readFileAlloc(rt.io, third_path, alloc, .limited(64 * 1024));
    defer alloc.free(third);
    var third_parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, third, .{});
    defer third_parsed.deinit();
    try testing.expectEqual(true, third_parsed.value.object.get("stop_hook_active").?.bool);
}

test "bench-r23 fix-up: the Stop block cap reader honours 0 and falls back on a typo" {
    defer env.clearOverrides();

    // Unset: the documented default.
    env.clearOverrides();
    try testing.expectEqual(hooks.STOP_HOOK_BLOCK_CAP_DEFAULT, hooks.stopHookBlockCap());
    try testing.expectEqual(@as(u32, 8), hooks.STOP_HOOK_BLOCK_CAP_DEFAULT);

    try env.setOverride(hooks.STOP_HOOK_BLOCK_CAP_ENV, "3");
    try testing.expectEqual(@as(u32, 3), hooks.stopHookBlockCap());

    // `0` is honoured as itself: a Stop hook may never hold a turn open. It is
    // NOT "unset", which would restore the default of 8 and mean the opposite
    // of what the operator wrote.
    try env.setOverride(hooks.STOP_HOOK_BLOCK_CAP_ENV, "0");
    try testing.expectEqual(@as(u32, 0), hooks.stopHookBlockCap());

    // A typo must not decide whether a turn can end.
    try env.setOverride(hooks.STOP_HOOK_BLOCK_CAP_ENV, "lots");
    try testing.expectEqual(hooks.STOP_HOOK_BLOCK_CAP_DEFAULT, hooks.stopHookBlockCap());
    try env.setOverride(hooks.STOP_HOOK_BLOCK_CAP_ENV, "-1");
    try testing.expectEqual(hooks.STOP_HOOK_BLOCK_CAP_DEFAULT, hooks.stopHookBlockCap());
}

// --- Phase 22 (agent-loop-deep-11): typed terminal limits --------------------
// These exercise the real turn loop in handlePromptDetailedWithModeAndReporter
// and assert on TurnResult.terminal_reason, the machine-readable discriminator
// added for this task. The mock provider drives the loop without network.

test "agent-loop-deep-11: structured-output cap stops with the typed reason after N attempts" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // The mock always returns the same final answer whose inner `assistant`
    // text is prose, not schema-valid JSON. Unique marker so the mock's
    // process-global response index resets (keyed by script hash).
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"SCHEMA_INVALID_PROSE_ANSWER\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    // Activate a response schema (requires an object with key "answer") and a
    // budget of 2 ATTEMPTS: a first try plus one retry, then stop.
    h.runtime.pending_response_schema = try alloc.dupe(u8,
        \\{"type":"object","required":["answer"]}
    );
    h.cfg.max_structured_output_retries = 2;

    var result = try h.runtime.handlePromptDetailed("produce structured output");
    defer result.deinit(alloc);

    try testing.expectEqual(agent_runtime.TerminalReason.max_structured_output_retries, result.terminal_reason);
    // ONE corrective system nudge, not two. The documented budget counts
    // attempts and not retries on top of a first try -- "Defaults to 5, a
    // first attempt plus four retries" -- so a budget of 2 buys 2 model
    // requests with 1 nudge between them. Testing the budget before charging
    // the attempt spent 2 on 3 requests: one extra round of tokens past what
    // the operator asked to pay for, every time.
    var nudge_count: usize = 0;
    for (h.runtime.history.view()) |turn| {
        if (std.mem.indexOf(u8, turn.content, "did not match the required output schema") != null) nudge_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), nudge_count);
    // And the answer reports the attempts actually made, which is the budget.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "Stopped after 2 attempt(s)") != null);
}

test "bench-r6 headless-structured-output: a repeated StructuredOutput call fails the run, it does not complete it" {
    // The regression that made a `--json-schema` run the model never satisfies
    // exit 0 with `subtype: success`, an empty `result` and no
    // `structured_output` field at all.
    //
    // Three links, all pinned here. The schema is delivered to the model as a
    // TOOL it must call, so (a) the retry/ceiling block further up the loop --
    // guarded on `tool_calls.len == 0`, i.e. a final TEXT answer -- could never
    // see it, leaving `max_structured_output_retries` as dead code on this
    // path; (b) a model that cannot satisfy the schema re-sends a
    // byte-identical call, which the generic no-progress stall guard read as
    // "repeated itself, nothing more to do" and ended as `.completed`; and (c)
    // the guard sits ABOVE the old acceptance block, so judging the payload
    // there alone could not have helped.
    //
    // ONE scripted response, so the mock clamps and every round is
    // byte-identical -- exactly the shape the stall guard used to claim.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A `StructuredOutput` call whose payload violates the schema below: a
    // string where an array is required.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"\",\"tool_calls\":[{\"name\":\"StructuredOutput\",\"args\":{\"functions\":\"REPEATED_BAD_PAYLOAD\"}}]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    h.runtime.pending_response_schema = try alloc.dupe(u8,
        \\{"type":"object","properties":{"functions":{"type":"array","items":{"type":"string"}}},"required":["functions"]}
    );
    h.cfg.max_structured_output_retries = 2;

    var result = try h.runtime.handlePromptDetailed("list the function names");
    defer result.deinit(alloc);

    // The run FAILS, with the typed reason, and reports an error subtype.
    try testing.expectEqual(agent_runtime.TerminalReason.max_structured_output_retries, result.terminal_reason);
    try testing.expect(result.terminal_reason != .completed);
    try testing.expect(sdk_headless.mapTerminalReason(result.terminal_reason).subtype.isError());
    // The answer says why, rather than leaving the envelope's `result` empty.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "Stopped after 2 attempt(s)") != null);
    // The model was TOLD what the validator rejected -- the tool ran and
    // validated against the active schema instead of being refused for want
    // of an interactive approver.
    try testing.expect(h.historyContains("does not match required schema"));
    try testing.expect(!h.historyContains("requires interactive approval"));
    // And the payload the schema rejected was never passed off as the answer.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "REPEATED_BAD_PAYLOAD") == null);
}

test "bench-r6 headless-structured-output: a valid StructuredOutput payload still ends the turn as the answer" {
    // The other side of the boundary the test above pins: moving the
    // acceptance arm above the stall guard must not cost a conforming payload
    // its turn-ending break, nor charge it an attempt.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"\",\"tool_calls\":[{\"name\":\"StructuredOutput\",\"args\":{\"functions\":[\"alpha\",\"beta\"]}}]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    h.runtime.pending_response_schema = try alloc.dupe(u8,
        \\{"type":"object","properties":{"functions":{"type":"array","items":{"type":"string"}}},"required":["functions"]}
    );
    h.cfg.max_structured_output_retries = 2;

    var result = try h.runtime.handlePromptDetailed("list the function names");
    defer result.deinit(alloc);

    try testing.expectEqual(agent_runtime.TerminalReason.completed, result.terminal_reason);
    // The payload IS the answer, which is where `structuredOutputFor` reads
    // the envelope's `structured_output` from.
    const structured = try sdk_headless.structuredOutputFor(
        alloc,
        h.runtime.pending_response_schema,
        result.final_text,
    );
    defer if (structured.len > 0) alloc.free(structured);
    try testing.expect(std.mem.indexOf(u8, structured, "alpha") != null);
    try testing.expect(std.mem.indexOf(u8, structured, "beta") != null);
    try testing.expect(!h.historyContains("does not match required schema"));
}

test "bench-r6 headless-structured-output: MAX_STRUCTURED_OUTPUT_RETRIES bounds the attempts" {
    // The documented variable had no reader at all: the only thing that looked
    // at `cfg.max_structured_output_retries` was the TOML key, so an operator
    // who pinned the environment variable got the default 5 regardless.
    //
    // Three DISTINCT scripted answers, each a non-conforming
    // `StructuredOutput` call carrying its own marker, so which ones the loop
    // actually paid for is observable: a pin of 2 must spend the first two and
    // never reach the third.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"ROUND_ONE\",\"tool_calls\":[{\"name\":\"StructuredOutput\",\"args\":{\"functions\":\"bad-one\"}}]}","{\"assistant\":\"ROUND_TWO\",\"tool_calls\":[{\"name\":\"StructuredOutput\",\"args\":{\"functions\":\"bad-two\"}}]}","{\"assistant\":\"ROUND_THREE\",\"tool_calls\":[{\"name\":\"StructuredOutput\",\"args\":{\"functions\":\"bad-three\"}}]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    h.runtime.pending_response_schema = try alloc.dupe(u8,
        \\{"type":"object","properties":{"functions":{"type":"array","items":{"type":"string"}}},"required":["functions"]}
    );
    // The configured value is deliberately LARGER than the pin, so a pass only
    // comes from reading the environment.
    h.cfg.max_structured_output_retries = 9;
    _ = setenv("MAX_STRUCTURED_OUTPUT_RETRIES", "2", 1);
    defer _ = unsetenv("MAX_STRUCTURED_OUTPUT_RETRIES");

    var result = try h.runtime.handlePromptDetailed("list the function names");
    defer result.deinit(alloc);

    try testing.expectEqual(agent_runtime.TerminalReason.max_structured_output_retries, result.terminal_reason);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "Stopped after 2 attempt(s)") != null);
    // Two attempts means two model requests: the first two scripted answers
    // were seen and the third never was.
    try testing.expect(h.historyContains("ROUND_ONE"));
    try testing.expect(h.historyContains("ROUND_TWO"));
    try testing.expect(!h.historyContains("ROUND_THREE"));
}

test "agent-loop-deep-11: a schema-valid answer completes with terminal_reason completed" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // The inner `assistant` text is a JSON object satisfying the schema. The
    // backslash-escaped quotes keep the outer envelope valid JSON.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"{\\\"answer\\\":42}\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    h.runtime.pending_response_schema = try alloc.dupe(u8,
        \\{"type":"object","required":["answer"]}
    );
    h.cfg.max_structured_output_retries = 2;

    var result = try h.runtime.handlePromptDetailed("produce structured output");
    defer result.deinit(alloc);

    // A valid first answer means no retries and a clean completion.
    try testing.expectEqual(agent_runtime.TerminalReason.completed, result.terminal_reason);
    try testing.expect(!h.historyContains("did not match the required output schema"));
}

test "agent-loop-deep-11: the loop's USD-cap decision matches estimateCost X decideUsd" {
    // The loop computes cumulative spend with cost.estimateCostWithCache over
    // the session token totals and gates on budget_control.decideUsd against
    // cfg.max_budget_usd. Drive that expression here so the wiring (not just
    // the pure helper) is covered without depending on a priced mock provider.
    // `estimateCost` is the zero-cache wrapper over the same function, so a
    // cache-free round like this one prices identically either way; the point
    // of the assertion is the decideUsd wiring, not the cache terms.
    const provider = "anthropic";
    const model = "claude-opus-4-6";

    // A round that consumes 1M input + 1M output tokens at opus pricing
    // ($15/$75 per M) costs $90 -- well above a $0.50 cap.
    const cumulative_usd = cost_mod.estimateCost(provider, model, 1_000_000, 1_000_000);
    try testing.expect(cumulative_usd > 0.5);
    try testing.expectEqual(budget_control_mod.Decision.stop, budget_control_mod.decideUsd(cumulative_usd, 0.5));

    // A tiny round (10 input + 10 output tokens) stays under the same cap.
    const small_usd = cost_mod.estimateCost(provider, model, 10, 10);
    try testing.expectEqual(budget_control_mod.Decision.proceed, budget_control_mod.decideUsd(small_usd, 0.5));

    // A zero cap (default) never trips regardless of spend.
    try testing.expectEqual(budget_control_mod.Decision.proceed, budget_control_mod.decideUsd(cumulative_usd, 0));
}

test "hooks: a PostToolUse continue:false stops the run before the next model request" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Documented universal hook output: "continue | true | If false, Claude
    // stops processing entirely after the hook runs", with "stopReason |
    // Message shown to the user when continue is false". PostToolUse fires
    // AFTER its tool ran, so the contract under test is "no further model
    // request", not "undo the call".
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"continue\":false,\"stopReason\":\"CONTINUE_FALSE_STOP\"}'"}]}]}}
    );

    // A real file to read: the dispatcher refuses exploration tools on an
    // EMPTY workspace, and a refused tool fires PostToolUseFailure rather
    // than the PostToolUse this test configures.
    try writeFileMakingDirs(tmp.dir, "proj/note.txt", "hello\n");

    // Round 1 asks for a harmless read-only tool call; the SECOND scripted
    // answer is what a run that treated `continue:false` as advisory would
    // end on, so its absence is the discriminating observation.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"checking\",\"tool_calls\":[{\"name\":\"ReadFile\",\"args\":{\"path\":\"note.txt\"}}]}","{\"assistant\":\"CONTINUE_FALSE_SECOND_TURN\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    var result = try h.runtime.handlePromptDetailed("read a file");
    defer result.deinit(alloc);

    // The tool really ran before the stop: `continue:false` on a PostToolUse
    // hook is "no further model request", not "undo the call".
    try testing.expectEqual(@as(usize, 1), result.tool_traces.len);
    try testing.expect(result.tool_traces[0].executed);
    // The hook's stopReason is what the user (and the --print envelope) sees.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "CONTINUE_FALSE_STOP") != null);
    // The second model round never happened.
    try testing.expect(!h.historyContains("CONTINUE_FALSE_SECOND_TURN"));
    try testing.expectEqual(@as(usize, 1), result.rounds);
    // The hook got exactly what it asked for, so this is not a failure and
    // not a budget exhaustion: a `--print` caller must still exit 0.
    try testing.expectEqual(agent_runtime.TerminalReason.completed, result.terminal_reason);
    // The stop was recorded on THIS runtime's own latch, not on a process-wide
    // one: that is what keeps a background sub-agent's `continue: false` from
    // truncating the foreground turn (and vice versa). The turn's guard has
    // been released by now, so nothing outside the run can even see it.
    try testing.expect(h.runtime.hook_stop_latch.get() != null);
    try testing.expect(hooks.stopRequested() == null);
}

test "hooks: a hook that does not set continue:false leaves the loop alone" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // The control for the test above: same shape, `continue` simply absent.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"systemMessage\":\"POST_TOOL_NOTE\"}'"}]}]}}
    );

    try writeFileMakingDirs(tmp.dir, "proj/note.txt", "hello\n");

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"looking\",\"tool_calls\":[{\"name\":\"ReadFile\",\"args\":{\"path\":\"note.txt\"}}]}","{\"assistant\":\"ADVISORY_SECOND_TURN\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    // The hook's `systemMessage` is a real operator notice, and an emitter
    // with no listener writes one to stderr. Park it for the duration so this
    // test does not decorate the runner's output.
    hook_notice.resetForTest();
    defer hook_notice.resetForTest();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    var result = try h.runtime.handlePromptDetailed("read a file");
    defer result.deinit(alloc);

    // The loop went on to the second round and ended on its answer.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "ADVISORY_SECOND_TURN") != null);
}

test "agent-loop-deep-11: max-rounds stop reports terminal_reason max_turns" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // The mock always asks for a tool call, never producing a final answer, so
    // the loop runs tool rounds until max_tool_rounds. A LOW cap of 1 forces the
    // max-rounds stop on the first round. ReadFile on a path that does not exist
    // is a harmless read-only tool that returns an error string but executes.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"checking\",\"tool_calls\":[{\"name\":\"ReadFile\",\"args\":{\"path\":\"does_not_exist.txt\"}}]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();
    h.cfg.max_tool_rounds = 1;

    var result = try h.runtime.handlePromptDetailed("loop forever");
    defer result.deinit(alloc);

    try testing.expectEqual(agent_runtime.TerminalReason.max_turns, result.terminal_reason);
}

// ── Output contract: no turn ends on an unexecuted, typed-out tool call ──────
//
// A model that writes its tool call into the MESSAGE BODY leaves the
// structured tool-call channel empty, so every extractor reports "no tool
// calls" and the loop reads that as a finished answer. Live-seen on a local
// GLM model driven through the OpenAI-shaped path: the turn ended on raw
// `<tool_call>Monitor<arg_key>...` markup and the process exited 0 with
// nothing executed. These drive the real turn loop through the scripted mock
// provider and pin both halves of the fix -- the reprompt that recovers, and
// the end-of-turn contract that refuses to call it a success.

test "output contract: a turn never ends with typed-out tool-call markup as its answer" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // The verbatim shape of the live stall: narration, then a tool call typed
    // into the body, reaching for a `Monitor` tool that does not exist. The
    // structured `tool_calls` array is empty, exactly as the provider saw it.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"I'll wait for the background task to exit using Monitor.<tool_call>Monitor<arg_key>command</arg_key><arg_value>wait</arg_value></tool_call>\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    // useMockProvider turns the reprompt off, which is the point: the
    // contract must hold even when no recovery was attempted at all.
    try h.useMockProvider();

    var result = try h.runtime.handlePromptDetailed("run the build in the background and wait for it");
    defer result.deinit(alloc);

    // 1. The markup is gone from the answer -- it was never an answer.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "<tool_call>") == null);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "<arg_key>") == null);
    // 2. The turn reports a failure, so `--print` exits non-zero instead of
    //    telling an automated caller the work was done.
    try testing.expectEqual(
        agent_runtime.TerminalReason.output_contract_violation,
        result.terminal_reason,
    );
    try testing.expect(sdk_headless.mapTerminalReason(result.terminal_reason).subtype.isError());
    // 3. The diagnostic says what happened and names the tool the model was
    //    reaching for, which is the one clue a user needs here.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "Monitor") != null);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "nothing ran") != null);
}

test "output contract: a plain final answer still completes untouched" {
    // The discriminating half: the guard must not fire on an ordinary answer,
    // nor on one that merely QUOTES tool-call markup in a code span.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"The loop ended because the model wrote `<tool_call>` as text and QUOTED_ANSWER_KEPT.\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    var result = try h.runtime.handlePromptDetailed("why did the turn exit 0?");
    defer result.deinit(alloc);

    try testing.expectEqual(agent_runtime.TerminalReason.completed, result.terminal_reason);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "QUOTED_ANSWER_KEPT") != null);
}

test "output contract: typed-out markup reprompts for a real tool call first" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // First response types the call into the body; the second is a real
    // answer. The loop ending on the SECOND proves the markup was treated as
    // an unfinished action rather than a final answer.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"<tool_call>Read<arg_key>file_path</arg_key><arg_value>/w/config.toml</arg_value></tool_call>\",\"tool_calls\":[]}",
        \\ "{\"assistant\":\"RECOVERED_REAL_ANSWER\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();
    // Opt the reprompt back in -- this test is about the recovery path.
    h.cfg.intent_reprompt_enabled = true;

    var result = try h.runtime.handlePromptDetailed("what does the config say?");
    defer result.deinit(alloc);

    // The nudge names the real mistake ("markup written as ordinary message
    // text"), not the generic "no tool_calls were emitted" -- which reads as
    // false to a model that can see the call it just wrote.
    try testing.expect(h.historyContains("written as ordinary message text"));
    // And the loop ran another round and ended on the real answer, with no
    // contract violation left to report.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "RECOVERED_REAL_ANSWER") != null);
    try testing.expectEqual(agent_runtime.TerminalReason.completed, result.terminal_reason);
}

// ── ...and the contract does not eat a structured-output payload ────────────
//
// `--json-schema` makes `final_text` a MACHINE payload, not an assistant
// answer: the structured-output paths put the schema-validated JSON there and
// `sdk/headless.structuredOutputFor` reads the result envelope's
// `structured_output` straight off it. The detector's exemptions are Markdown
// notions -- a fenced block, an inline code span -- and a JSON document has
// neither, so before this was scoped every marker inside a JSON string value
// counted as "plain" text: a payload that merely REPORTED this failure mode
// was freed, replaced with English prose and reported as
// `error_during_execution`, and the caller lost the `structured_output` field
// (structuredOutputFor returns nothing for a final text that does not start
// with `{`/`[`) along with its exit code.

test "output contract: a schema-valid payload survives even when it quotes tool-call markup" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A payload the schema accepts, whose string value happens to contain the
    // markup the guard hunts for. Nothing is wrong with this answer: the model
    // is reporting on a tool-call-markup bug, which is exactly the kind of
    // report a `--json-schema` caller asks for.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"{\\\"answer\\\":\\\"the model emitted <tool_call>Monitor</tool_call> instead of a real call\\\"}\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    h.runtime.pending_response_schema = try alloc.dupe(u8,
        \\{"type":"object","required":["answer"]}
    );
    h.cfg.max_structured_output_retries = 2;

    var result = try h.runtime.handlePromptDetailed("report the bug as JSON");
    defer result.deinit(alloc);

    // 1. The turn succeeded: a validated payload is not a contract violation.
    try testing.expectEqual(agent_runtime.TerminalReason.completed, result.terminal_reason);
    // 2. The payload reached the caller byte-for-byte, markup and all.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "<tool_call>Monitor</tool_call>") != null);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "\"answer\"") != null);
    // 3. And so the `structured_output` field is actually populated, which is
    //    the whole point of the flag.
    const structured = try sdk_headless.structuredOutputFor(
        alloc,
        h.runtime.pending_response_schema,
        result.final_text,
    );
    defer if (structured.len > 0) alloc.free(structured);
    try testing.expect(structured.len > 0);
    try testing.expect(std.mem.indexOf(u8, structured, "<tool_call>Monitor") != null);
}

test "output contract: an active schema never buys an exit-0 turn that answers with markup" {
    // The fail-closed half, end to end: `--json-schema` scopes the guard, it
    // does not disable it. A turn whose closing text is raw markup is not a
    // payload (markup does not parse as JSON, so no schema makes it one), and
    // the turn must still fail and still not hand the markup back -- here via
    // the schema-retry ceiling, which reaches this answer first and is the
    // truer reason; `isStructuredPayload`'s own tests pin the predicate the
    // contract consults.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"SCHEMA_ACTIVE_RAW_MARKUP <tool_call>Monitor<arg_key>command</arg_key><arg_value>wait</arg_value></tool_call>\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    h.runtime.pending_response_schema = try alloc.dupe(u8,
        \\{"type":"object","required":["answer"]}
    );
    // No schema retries: the first non-conforming answer ends the turn, so the
    // contract sees the markup rather than the retry-cap message.
    h.cfg.max_structured_output_retries = 0;

    var result = try h.runtime.handlePromptDetailed("report the bug as JSON");
    defer result.deinit(alloc);

    try testing.expect(std.mem.indexOf(u8, result.final_text, "<tool_call>") == null);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "<arg_key>") == null);
    try testing.expect(sdk_headless.mapTerminalReason(result.terminal_reason).subtype.isError());
}

// --- hooks-permissions-02 (CORRECTED): StopFailure fires instead of Stop ----
// when the turn ends on a model/API error, not (per the original gap guess)
// when a Stop *hook's* own execution fails -- see agent_runtime.zig's
// `fireStopFailureHook` doc comment for the verified reference correction.

test "hooks-permissions-02 (corrected): StopFailure fires instead of Stop when the model call errors" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "stop_failure.json" });
    defer alloc.free(sentinel);
    const stop_sentinel = try std.fs.path.join(alloc, &.{ root, "stop_fired.txt" });
    defer alloc.free(stop_sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"StopFailure":[{{"matcher":"*","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}],"Stop":[{{"matcher":"*","hooks":[{{"type":"command","command":"echo x >> '{s}'"}}]}}]}}}}
    , .{ sentinel, stop_sentinel });
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    // Force a deterministic, hermetic model-call error with no network I/O at
    // all: the availableModels allowlist gate (agent_history.zig, ahead of
    // any provider adapter creation) rejects "mock-agent" outright.
    h.allocator.free(h.cfg.available_models);
    h.cfg.available_models = try h.allocator.dupe(u8, "some-other-model");

    var result = try h.runtime.handlePromptDetailed("say something");
    defer result.deinit(alloc);

    try testing.expect(std.mem.indexOf(u8, result.final_text, "Model error:") != null);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "ModelNotAllowed") != null);

    // StopFailure fired with the error captured in its stdin payload.
    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("StopFailure", parsed.value.object.get("hook_event_name").?.string);
    // `error` is a documented FIXED-LIST token, not `@errorName(err)`: a
    // pre-flight refusal of the requested model is a request-level problem,
    // so it reads `invalid_request` (see `hook_event.stopFailureErrorFor`).
    // The `ModelNotAllowed` prose stays in `error_details` / the turn text,
    // which is what the two assertions above already check.
    try testing.expectEqualStrings("invalid_request", parsed.value.object.get("error").?.string);
    try testing.expect(parsed.value.object.get("error_details") != null);

    // The death-spiral guard skipped Stop entirely -- it never ran.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, stop_sentinel, .{}));
}

// --- hooks-permissions-03: CwdChanged fires on a real Bash `cd` -------------

test "hooks-permissions-03: a Bash cd during a turn fires CwdChanged with old_cwd/new_cwd" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj/sub");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "cwd_changed.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"CwdChanged":[{{"matcher":"*","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"Changing directory.\",\"tool_calls\":[{\"name\":\"Bash\",\"args\":{\"command\":\"cd sub\"}}]}","{\"assistant\":\"Done.\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();
    h.allocator.free(h.cfg.sandbox);
    h.cfg.sandbox = try h.allocator.dupe(u8, "danger-full-access");

    var result = try h.runtime.handlePromptDetailed("cd into sub and report");
    defer result.deinit(alloc);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("CwdChanged", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings(cwd, parsed.value.object.get("old_cwd").?.string);
    try testing.expect(std.mem.endsWith(u8, parsed.value.object.get("new_cwd").?.string, "sub"));
}

// --- hooks-permissions-03: InstructionsLoaded fires on real memory discovery -

test "hooks-permissions-03: InstructionsLoaded fires once for a ZCODE.md discovered at session start, not again next turn" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "proj/ZCODE.md", .data = "# Project notes\nUse tabs.\n" });

    const sentinel = try std.fs.path.join(alloc, &.{ root, "instructions_loaded_count.txt" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"InstructionsLoaded":[{{"matcher":"*","hooks":[{{"type":"command","command":"cat >> '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"FIRST\",\"tool_calls\":[]}","{\"assistant\":\"SECOND\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    var result1 = try h.runtime.handlePromptDetailed("what does the project say");
    defer result1.deinit(alloc);

    // `instructions.discover` walks UP from cwd to the filesystem root, so
    // this tmp dir (nested inside the real zcode checkout under
    // `.zig-cache/tmp/...`) also picks up THIS repo's own ancestor CLAUDE.md
    // as a second, unrelated entry -- an environmental artifact of running
    // under this repo's own tree, not something to special-case in the
    // production code. Assert on the ZCODE.md-specific occurrence count
    // instead of the total InstructionsLoaded count so the test is robust to
    // that ambient discovery.
    const first_data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(16 * 1024));
    defer alloc.free(first_data);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, first_data, "ZCODE.md"));
    // memory_type classification itself (User vs Project vs Local) is
    // unit-tested directly against `classifyMemoryType` in agent_runtime.zig
    // -- this HOME-overridden harness puts the whole tmp tree under the fake
    // $HOME, so the project file classifies as "User" here, not "Project".
    try testing.expect(std.mem.indexOf(u8, first_data, "\"memory_type\":\"User\"") != null);
    try testing.expect(std.mem.indexOf(u8, first_data, "\"load_reason\":\"session_start\"") != null);

    // A second turn with no cache-busting event (no /clear, /compact, edit) is
    // a cache HIT: the discovery cost is skipped and InstructionsLoaded does
    // not fire again for either file.
    var result2 = try h.runtime.handlePromptDetailed("and now");
    defer result2.deinit(alloc);
    const second_data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(16 * 1024));
    defer alloc.free(second_data);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, second_data, "ZCODE.md"));
}

// --- bench-r15: empty-round recovery ----------------------------------------
//
// A turn whose model round came back empty is recoverable: the loop re-asks,
// with a nudge that tells the model what the empty response violated. Observed
// live, it recovered nothing -- zcode sent the SAME 68406-byte body five times,
// burned four extra round trips, and then printed a give-up message while
// reporting `subtype:"success"`, `is_error:false`, exit 0.
//
// Two defects, both pinned below. The nudge was appended as a `.system`
// HISTORY turn, and a real agent round renders `wire_messages`, not
// `request.history` -- the packet's `[HISTORY]` block sits above the static
// boundary, so `roundDelta` cuts it too. So the retry was structurally
// incapable of changing the request it was retrying. And the give-up that
// followed left the turn on the success arm.

test "bench-r15 empty-round-recovery: the retry nudge reaches the WIRE, not just the history" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // One scripted response with no assistant text and no tool calls: every
    // round comes back empty, so the retry budget is spent in full.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    mock_provider.resetWireRecordForTest();
    var result = try h.runtime.handlePromptDetailed("use the Grep tool to find rule_417");
    defer result.deinit(alloc);

    // More than one request: the loop did retry.
    try testing.expect(mock_provider.requestCountForTest() > 1);
    // And the LAST request carried the nudge. This is the assertion the bug
    // failed: the nudge was in the history the whole time, and a history
    // assertion therefore passed while the wire body never changed.
    const wire = mock_provider.lastWireTextForTest();
    try testing.expect(std.mem.indexOf(u8, wire, "Your previous response was empty") != null);
    // Carried under the directive header, so the model does not read it as the
    // conversation evidence the packet's own guide tells it to discount.
    try testing.expect(std.mem.indexOf(u8, wire, agent_runtime.AgentRuntime.WIRE_DIRECTIVE_HEADER) != null);
}

test "bench-r15 empty-round-recovery: an exhausted retry budget is a failure, not a success" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    var result = try h.runtime.handlePromptDetailed("use the Grep tool to find rule_417");
    defer result.deinit(alloc);

    // The answer slot holds the give-up advice...
    try testing.expect(std.mem.indexOf(u8, result.final_text, "returned no output after several attempts") != null);
    // ...so the run must not claim success. Before this, the same turn exited
    // 0 with `subtype:"success"` and that text where the answer belonged.
    try testing.expectEqual(agent_runtime.TerminalReason.empty_model_output, result.terminal_reason);
    try testing.expect(sdk_headless.mapTerminalReason(result.terminal_reason).subtype.isError());
}

test "bench-r15 empty-round-recovery: a round that recovers still completes" {
    // The discriminating half. An empty first round followed by a real answer
    // is a SUCCESS -- the retry is a recovery mechanism, and turning every
    // empty round into a failed run would be the opposite error.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"\",\"tool_calls\":[]}","{\"assistant\":\"RECOVERED_ANSWER\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    var result = try h.runtime.handlePromptDetailed("use the Grep tool to find rule_417");
    defer result.deinit(alloc);

    try testing.expect(std.mem.indexOf(u8, result.final_text, "RECOVERED_ANSWER") != null);
    try testing.expectEqual(agent_runtime.TerminalReason.completed, result.terminal_reason);
    try testing.expect(!sdk_headless.mapTerminalReason(result.terminal_reason).subtype.isError());
}

test "bench-r15 r2: a per-round nudge is replaced each round, not stacked" {
    // The r1 drain was append-only, so every round's copy of a per-round
    // directive stayed in the message array for the rest of the turn. Four
    // retries left four `[SYSTEM_DIRECTIVE]` blocks on the wire, each one
    // stating a condition the request had already moved past, and a turn's
    // shipped bytes grew with the square of the rounds. The live copy is the
    // only meaningful one, so the wire must carry exactly one.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Every round comes back empty, so the loop issues the nudge on every
    // retry and the final request is the one with the most history behind it.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    mock_provider.resetWireRecordForTest();
    var result = try h.runtime.handlePromptDetailed("use the Grep tool to find rule_417");
    defer result.deinit(alloc);

    // The retry really did run several times -- otherwise there is nothing to
    // stack and the count below would pass for the wrong reason.
    try testing.expect(mock_provider.requestCountForTest() > 2);
    const wire = mock_provider.lastWireTextForTest();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire, "Your previous response was empty"));
    try testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, wire, agent_runtime.AgentRuntime.WIRE_DIRECTIVE_HEADER),
    );

    // bench-r22: `proj/` is an empty workspace, so this request also carries
    // the empty-workspace protocol -- which that round moved OUT of the system
    // prefix, where its mid-turn disappearance re-prefilled the whole prompt.
    // It rides its own volatile slot rather than a round directive for the
    // reason this very test exists: a directive is written to the history, and
    // a condition that holds for ten rounds would leave ten copies of itself in
    // the rendered `[HISTORY]`.
    //
    // bench-r22 r2: ONE, not two. Its first home after the move was
    // `[WORKING_CONTEXT]`, which is replaced every round -- but round 1's
    // rendering of that block is the bytes of message 0, which is never
    // rewritten, so a second frozen copy rode along for the whole turn and
    // outlived its own condition. A volatile slot of its own leaves exactly
    // one copy per request, whether the turn took three retries or thirty.
    try testing.expect(mock_provider.requestCountForTest() > 2);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire, "EMPTY-WORKSPACE PROTOCOL ACTIVE."));
}

test "bench-r22 r2: the empty-workspace prohibition leaves the request once a file exists" {
    // The defect this pins. The prohibition is absolute -- "FORBIDDEN on this
    // turn (and every turn until source files exist): ... ListDir, Stat, Read,
    // or any file-name or file-content search on workspace paths ... Calling
    // them is a hard failure of the protocol" -- and the condition behind it
    // goes false the moment the model writes its first file. Rendered into the
    // packet, round 1's copy becomes wire message 0 and is never rewritten, so
    // every later round of a scaffolding task carried a ban on reading back
    // what it had just written while the live block said the protocol was over.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Round 1 scaffolds; round 2 answers. So round 2's request is the first one
    // built against a workspace that has source in it.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"scaffolding\",\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"file_path\":\"main.zig\",\"content\":\"pub fn main() void {}\\n\"}}]}","{\"assistant\":\"SCAFFOLD_DONE\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();
    // The Write has to actually run: a refused one leaves the workspace empty
    // and the protocol legitimately still active.
    h.runtime.permission_mode_override = .acceptEdits;

    mock_provider.resetWireRecordForTest();
    var result = try h.runtime.handlePromptDetailed("set up a zig project here");
    defer result.deinit(alloc);

    // The Write really did land -- otherwise the workspace is still empty and
    // the assertion below passes for the wrong reason.
    try testing.expect(!prompt_helpers.workspaceIsEffectivelyEmpty(cwd));
    try testing.expect(mock_provider.requestCountForTest() >= 2);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "SCAFFOLD_DONE") != null);

    // Not one stale copy, anywhere in the request.
    const wire = mock_provider.lastWireTextForTest();
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, wire, "EMPTY-WORKSPACE PROTOCOL"));
}

/// Whether `sub_path` under `tmp` exists and contains `needle`.
fn fileMentions(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    sub_path: []const u8,
    needle: []const u8,
) !bool {
    const body = tmp.dir.readFileAlloc(rt.io, sub_path, allocator, .limited(64 * 1024)) catch return false;
    defer allocator.free(body);
    return std.mem.indexOf(u8, body, needle) != null;
}

/// Whether any turn of `runtime`'s history contains `needle`.
fn historyMentions(runtime: *agent_runtime.AgentRuntime, needle: []const u8) bool {
    var i: usize = 0;
    while (i < runtime.history.len()) : (i += 1) {
        if (std.mem.indexOf(u8, runtime.history.at(i).content, needle) != null) return true;
    }
    return false;
}

/// A workspace with one source file in it, for the stall-guard tests below:
/// `Read` has something to succeed on (a failed Read is not an inspection
/// round at all) and the empty-workspace protocol stays out of the way.
fn stallGuardWorkspace(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    try tmp.dir.createDirPath(rt.io, "proj");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "proj/main.zig",
        .data = "pub fn counter() u8 {\n    return 41;\n}\n",
    });
    return test_helpers.tmpDirPath(allocator, tmp, "proj");
}

test "bench-r22 r2: the read-only stall guard round advertises the same tool block" {
    // The cache win bench-r22 measured, pinned. The guard used to drop every
    // local inspection schema for its round, which moved the front of the
    // advertised block (`Read` sits at index 1 of the default set) and cost a
    // full re-prefill on the guard round and again on the round after it, when
    // the tool came back. Nothing in the tree checked the advertised block, so
    // the lane's own offline repro ("tool count 9 -> 8 -> 9") was unpinned.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    const cwd = try stallGuardWorkspace(alloc, &tmp);
    defer alloc.free(cwd);

    // Two inspection-only rounds arm the guard; round 3 is the guard round and
    // the model obeys it, which is the common case the stable block is for.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"looking\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"file_path\":\"main.zig\"}}]}",
        \\ "{\"assistant\":\"still looking\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"file_path\":\"main.zig\"}}]}",
        \\ "{\"assistant\":\"fixing\",\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"file_path\":\"main.zig\",\"content\":\"pub fn counter() u8 {\\n    return 42;\\n}\\n\"}}]}",
        \\ "{\"assistant\":\"GUARD_ROUND_ACTED\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();
    // The guard round's Write has to actually run: a refused one never gets
    // past the stall branch, and the round after it would not be a guard round
    // at all.
    h.runtime.permission_mode_override = .acceptEdits;

    mock_provider.resetWireRecordForTest();
    var result = try h.runtime.handlePromptDetailed("fix the off-by-one in the counter in main.zig");
    defer result.deinit(alloc);

    try testing.expect(std.mem.indexOf(u8, result.final_text, "GUARD_ROUND_ACTED") != null);
    try testing.expect(try fileMentions(alloc, &tmp, "proj/main.zig", "return 42;"));
    // The guard really did fire -- otherwise every round is an ordinary one and
    // the comparison below proves nothing. The directive is issued as a
    // `.system` history turn before being drained onto the wire.
    try testing.expect(historyMentions(&h.runtime, "READ-ONLY STALL GUARD"));

    const rounds = mock_provider.requestCountForTest();
    try testing.expect(rounds >= 4);
    // Byte-identical tool block on every round of the turn, guard round
    // included. This is the whole prefix-cache claim.
    const first = mock_provider.advertisedToolsForTest(0);
    try testing.expect(first.len > 0);
    var i: usize = 1;
    while (i < rounds) : (i += 1) {
        try testing.expectEqualStrings(first, mock_provider.advertisedToolsForTest(i));
    }
    try testing.expect(mock_provider.advertisesToolForTest(2, "Read"));
}

test "bench-r22 r2: a guard round spent on refused Reads escalates instead of ending the turn" {
    // The defect this pins. bench-r22 downgraded the guard from a structural
    // restriction (inspection schemas withheld) to prose plus a dispatch
    // refusal, but left the escalation tuned for the old world: two rounds in
    // which the model called an inspection tool anyway TERMINATED the turn with
    // "Execution paused: kept inspecting without taking an action." as
    // final_text. Withholding the schemas is what used to make the model act,
    // and the repo's own history says models ignore prose prohibitions
    // (`prompt_helpers.emptyWorkspaceAdvisory`, the kimi-k2.6 screenshots), so
    // the newly-primary path ended turns that previously produced an action.
    //
    // The ladder now escalates before it gives up: prose first (cheap, stable
    // block), then the schema filter, and only then the hard stop.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    const cwd = try stallGuardWorkspace(alloc, &tmp);
    defer alloc.free(cwd);

    // Rounds 1-2 arm the guard. Rounds 3-4 ignore it and are refused. Round 5
    // is the one the old escalation never reached.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"looking\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"file_path\":\"main.zig\"}}]}",
        \\ "{\"assistant\":\"still looking\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"file_path\":\"main.zig\"}}]}",
        \\ "{\"assistant\":\"one more look\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"file_path\":\"main.zig\"}}]}",
        \\ "{\"assistant\":\"one more look\",\"tool_calls\":[{\"name\":\"Read\",\"args\":{\"file_path\":\"main.zig\"}}]}",
        \\ "{\"assistant\":\"fixing\",\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"file_path\":\"main.zig\",\"content\":\"pub fn counter() u8 {\\n    return 42;\\n}\\n\"}}]}",
        \\ "{\"assistant\":\"ESCALATION_RECOVERED\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();
    h.runtime.permission_mode_override = .acceptEdits;

    mock_provider.resetWireRecordForTest();
    var result = try h.runtime.handlePromptDetailed("fix the off-by-one in the counter in main.zig");
    defer result.deinit(alloc);

    // The turn reached its own answer, and the action it was being steered
    // toward actually landed. Before this it stopped on round 4 with zcode's
    // advice where the model's answer belongs and the file untouched.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "ESCALATION_RECOVERED") != null);
    try testing.expect(try fileMentions(alloc, &tmp, "proj/main.zig", "return 42;"));
    try testing.expect(std.mem.indexOf(u8, result.final_text, "kept inspecting without taking an action") == null);
    try testing.expectEqual(agent_runtime.TerminalReason.completed, result.terminal_reason);
    try testing.expect(mock_provider.requestCountForTest() >= 6);

    // And the ladder is a ladder: the first guard round keeps the cache-stable
    // block, the round after a refused one withholds the inspection schemas.
    try testing.expect(mock_provider.advertisesToolForTest(2, "Read"));
    try testing.expectEqualStrings(
        mock_provider.advertisedToolsForTest(0),
        mock_provider.advertisedToolsForTest(2),
    );
    try testing.expect(!mock_provider.advertisesToolForTest(3, "Read"));
    try testing.expect(!mock_provider.advertisesToolForTest(3, "Grep"));
    // The action tools the same round's directive points the model at are of
    // course still there -- the filter takes out local inspection, nothing else.
    try testing.expect(mock_provider.advertisesToolForTest(3, "Write"));
    try testing.expect(
        mock_provider.advertisedToolCountForTest(3) < mock_provider.advertisedToolCountForTest(2),
    );
}

test "bench-r15 r2: a reasoning-only round is retried once the nudge can reach the wire" {
    // r1 moved every provider that spells the field as a bare `reasoning`
    // (OpenRouter, some vLLM builds) straight onto an immediate hard failure:
    // zero retries, `.empty_model_output`, exit 1. The justification was a
    // live measurement in which the retry recovered nothing -- but that
    // measurement was taken while the nudge was being written into a packet no
    // request ever sent, so the retry had been re-sending a byte-identical
    // body. Now that a mid-turn directive reaches the wire, a reasoning-only
    // round gets the same bounded recovery an empty one does, with a nudge
    // that names the actual mistake.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Round 1 is reasoning-only (the mock attaches `reasoning_text` to every
    // response); round 2 puts the result in the visible channel.
    try MockResponses.install(alloc,
        \\["{\"assistant\":\"\",\"tool_calls\":[]}","{\"assistant\":\"RECOVERED_FROM_REASONING\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();
    const thinking_z = try alloc.dupeSentinel(u8, "Now use Grep to find rule_417 in rules.py.", 0);
    defer alloc.free(thinking_z);
    _ = setenv("ZCODE_MOCK_THINKING", thinking_z, 1);
    defer _ = unsetenv("ZCODE_MOCK_THINKING");

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    mock_provider.resetWireRecordForTest();
    var result = try h.runtime.handlePromptDetailed("use the Grep tool to find rule_417");
    defer result.deinit(alloc);

    // Recovered, and reported as the success it is.
    try testing.expect(std.mem.indexOf(u8, result.final_text, "RECOVERED_FROM_REASONING") != null);
    try testing.expectEqual(agent_runtime.TerminalReason.completed, result.terminal_reason);
    try testing.expect(!sdk_headless.mapTerminalReason(result.terminal_reason).subtype.isError());
    // Two requests, and the second one carried the reasoning-specific nudge --
    // not the generic "your previous response was empty", which reads as false
    // to a model that can see the paragraphs it wrote.
    try testing.expectEqual(@as(usize, 2), mock_provider.requestCountForTest());
    const wire = mock_provider.lastWireTextForTest();
    try testing.expect(std.mem.indexOf(u8, wire, "contained ONLY internal reasoning") != null);
    try testing.expect(std.mem.indexOf(u8, wire, "Your previous response was empty") == null);
}

test "bench-r15 empty-round-recovery: a reasoning-only round that never recovers is reported, not called a success" {
    // The exhaustion half. Once the retry budget is spent the turn still stops
    // with the ACCURATE diagnostic -- "reasoned but no visible answer", not the
    // generic empty-response advice -- and still must not report success.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try MockResponses.install(alloc,
        \\["{\"assistant\":\"\",\"tool_calls\":[]}"]
    );
    defer MockResponses.clear();
    // The mock reports this as the round's `reasoning_text`, which is what the
    // extractor now recovers from a `delta.reasoning` stream.
    const thinking_z = try alloc.dupeSentinel(u8, "Now use Grep to find rule_417 in rules.py.", 0);
    defer alloc.free(thinking_z);
    _ = setenv("ZCODE_MOCK_THINKING", thinking_z, 1);
    defer _ = unsetenv("ZCODE_MOCK_THINKING");

    var h = try Harness.init(alloc, root, cwd);
    defer h.deinit();
    try h.useMockProvider();

    mock_provider.resetWireRecordForTest();
    var result = try h.runtime.handlePromptDetailed("use the Grep tool to find rule_417");
    defer result.deinit(alloc);

    try testing.expect(std.mem.indexOf(u8, result.final_text, "internal reasoning but no visible answer") != null);
    try testing.expect(std.mem.indexOf(u8, result.final_text, "returned no output after several attempts") == null);
    // Recovery was attempted -- bounded by the same `max_auto_continuations`
    // budget the empty-round arms use -- before the turn gave up.
    try testing.expect(mock_provider.requestCountForTest() > 1);
    try testing.expectEqual(agent_runtime.TerminalReason.empty_model_output, result.terminal_reason);
    try testing.expect(sdk_headless.mapTerminalReason(result.terminal_reason).subtype.isError());
}
