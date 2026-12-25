//! Managed locks: the ONE answer to "may this change move the posture an
//! administrator pinned?"
//!
//! ## Why this module exists
//!
//! A managed config (`managed.toml` plus `managed.d/*.toml`, see
//! `config_parse.mergeManagedConfigSet`) is merged LAST by `config_parse.load`,
//! so every key it sets wins at load time and is recorded in
//! `Config.managed_locked_keys`. That is where the lock used to end. Every path
//! that moves the posture AFTER the load -- a startup flag that never went
//! through `load` (`-y`, `--approve-high`, `--allowedTools`, `--add-dir`), a
//! settings.json key read by its own consumer (`permissions.allow`,
//! `defaultMode`, `additionalDirectories`, `sandbox.filesystem.*`), `/config
//! set`, `/permissions mode`, the Shift+Tab cycle, the SDK's
//! `set_permission_mode`, the model's `Config` tool, a hook's `setMode` /
//! `addDirectories`, a user's `feature_kill_switches` -- re-derived its own
//! idea of what was allowed, and none of them asked about the lock. A fleet
//! that locked `approval_mode = "strict"` was one `-y` away from yolo mode
//! while `doctor enterprise` reported the lock as in force.
//!
//! So the question is asked here, and every one of those paths calls the same
//! function. The functions are pure over a `Posture`; `install` keeps one for
//! the process, for the consumers that hold no `Config` (the rule matcher, the
//! sandbox settings family, the working-directory list).
//!
//! ## The semantics, stated once
//!
//!   * **Approval lock** (`approval_mode` managed-locked). A requested mode is
//!     compared with the locked one by what each actually DECIDES
//!     (`approval.evaluate` across every tier and edit/non-edit call), not by
//!     name. A mode that would allow or ask about something the locked mode
//!     asks about or denies is WIDER and is refused; a mode that decides the
//!     same is EQUIVALENT and the session stays on the locked mode itself; a
//!     strictly narrower mode is a tightening and is always allowed.
//!     `-y`/`--yolo`/`--dangerously-skip-permissions`, `--approve-high` and
//!     `--allow-dangerously-skip-permissions` are widenings by definition.
//!   * **Managed-only allow rules** (approval locked to `strict` or `manual`).
//!     No user, repository or command-line rule may auto-approve a call: an
//!     `allow` rule counts only when it came from the administrator-owned
//!     managed settings file. `deny` and `ask` rules from every source still
//!     apply -- they only ever tighten.
//!   * **Sandbox lock** (`sandbox` managed-locked). Nothing below the managed
//!     tier can widen the writable roots, re-open a path, or take a command
//!     out of the sandbox: `--add-dir`, `permissions.additionalDirectories`,
//!     the persisted `/add-dir` list, `sandbox.filesystem.allowRead` /
//!     `allowWrite` / `disabled`, `excludedCommands` and `-y` (which also
//!     skips the in-process containment). A narrower profile is allowed.
//!   * Any other locked key: a write is refused unless it leaves the value
//!     unchanged.
//!
//! Nothing here changes an unmanaged machine: with no lock every function
//! answers "allowed", which is what makes `zcode -y` behave exactly as before
//! there.

const std = @import("std");
const approval = @import("approval.zig");
const types = @import("types.zig");
const permission_decision = @import("permission_decision.zig");
const config_mod = @import("config.zig");
const std_io = @import("std_io.zig");

/// What the administrator pinned, as far as the posture is concerned.
pub const Posture = struct {
    /// The managed value of `approval_mode` when that key is managed-locked.
    approval_mode: ?[]const u8 = null,
    /// The managed value of `sandbox` when that key is managed-locked.
    sandbox: ?[]const u8 = null,
    /// A managed config file was applied to this run.
    managed: bool = false,

    pub fn fromConfig(cfg: *const config_mod.Config) Posture {
        return .{
            .approval_mode = if (cfg.isManagedLocked("approval_mode") and cfg.managed_approval_mode.len > 0)
                cfg.managed_approval_mode
            else
                null,
            .sandbox = if (cfg.isManagedLocked("sandbox") and cfg.managed_sandbox.len > 0)
                cfg.managed_sandbox
            else
                null,
            .managed = cfg.managed_config_sources.len > 0,
        };
    }

    pub fn anyLock(self: Posture) bool {
        return self.approval_mode != null or self.sandbox != null;
    }
};

// ── Process-wide posture ──────────────────────────────────────────────────
//
// Fixed buffers rather than allocations: the values are short mode/profile
// names, and an allocation would have to be freed at process exit for the
// leak checker's sake by a `defer` nobody would remember to add.

var approval_buf: [48]u8 = undefined;
var sandbox_buf: [48]u8 = undefined;
var installed: Posture = .{};

/// Install the posture for the process. Called once from `main` right after
/// the config is loaded, before any tool can run. A value too long to be a
/// real mode or profile name is installed as the locked value "strict" /
/// "read-only", the narrowest reading, rather than dropped.
pub fn install(p: Posture) void {
    installed = .{ .managed = p.managed };
    if (p.approval_mode) |v| {
        installed.approval_mode = copyInto(&approval_buf, v) orelse "strict";
    }
    if (p.sandbox) |v| {
        installed.sandbox = copyInto(&sandbox_buf, v) orelse "read-only";
    }
}

fn copyInto(buf: []u8, value: []const u8) ?[]const u8 {
    if (value.len > buf.len) return null;
    @memcpy(buf[0..value.len], value);
    return buf[0..value.len];
}

/// The installed posture. Empty (nothing locked) until `install` runs.
pub fn current() Posture {
    return installed;
}

/// Reset process state between tests. Not for production use.
pub fn resetForTest() void {
    installed = .{};
}

// ── Approval posture ──────────────────────────────────────────────────────

/// What a mode request comes to under the posture.
pub const ModeVerdict = enum {
    /// No lock, or a tightening: apply the request as asked.
    allowed,
    /// Decides exactly what the locked mode decides: keep the locked mode.
    locked_equivalent,
    /// Would approve or ask about something the locked mode does not.
    refused,
};

const Outcome = enum(u2) { deny = 0, ask = 1, allow = 2 };

/// What `mode` does with a call of this tier, as `approval.evaluate` decides
/// it with nobody to approve and no flag set. `ask` is "would consult an
/// approver", which interactively is a prompt and headless is a denial; either
/// way it is narrower than an allow and wider than a denial.
fn outcome(mode: []const u8, tier: types.RiskTier, is_edit: bool) Outcome {
    if (approval.needsApproverDecision(mode, tier, is_edit, false, false)) return .ask;
    const decision = approval.evaluate(mode, tier, is_edit, false, false, false, null, null, null) catch return .deny;
    return if (decision.approved) .allow else .deny;
}

/// Every mode name the approval gate knows. Anything else is refused under a
/// lock: an unknown name is not a tightening anyone can reason about.
pub fn isKnownModeName(mode: []const u8) bool {
    if (permission_decision.isDecidableModeName(mode)) return true;
    for ([_][]const u8{ "strict", "manual", "tiered-auto" }) |legacy| {
        if (std.ascii.eqlIgnoreCase(mode, legacy)) return true;
    }
    return false;
}

const judged_tiers = [_]types.RiskTier{ .LOW, .MEDIUM, .HIGH };

/// True when `candidate` never allows or asks about a call `limit` would ask
/// about or deny.
pub fn modeNoWiderThan(candidate: []const u8, limit: []const u8) bool {
    if (!isKnownModeName(candidate)) return false;
    for (judged_tiers) |tier| {
        for ([_]bool{ false, true }) |is_edit| {
            const c = @backingInt(outcome(candidate, tier, is_edit));
            const l = @backingInt(outcome(limit, tier, is_edit));
            if (c > l) return false;
        }
    }
    return true;
}

/// Judge a request to run under `requested` against the locked approval mode.
pub fn checkApprovalMode(p: Posture, requested: []const u8) ModeVerdict {
    const locked = p.approval_mode orelse return .allowed;
    const trimmed = std.mem.trim(u8, requested, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, locked)) return .locked_equivalent;
    if (!modeNoWiderThan(trimmed, locked)) return .refused;
    if (modeNoWiderThan(locked, trimmed)) return .locked_equivalent;
    return .allowed;
}

/// `-y` / `--yolo` / `--dangerously-skip-permissions` / `/yolo`: approves
/// every call and skips the in-process sandbox containment, so it is refused
/// under EITHER lock (unless the administrator locked the bypass mode itself).
pub fn yoloRefused(p: Posture) bool {
    if (p.sandbox != null) return true;
    const locked = p.approval_mode orelse return false;
    return !std.ascii.eqlIgnoreCase(locked, "bypassPermissions");
}

/// A request for the `bypassPermissions` MODE (not yolo): an approval
/// widening, refused unless the lock is that mode.
pub fn bypassModeRefused(p: Posture) bool {
    return checkApprovalMode(p, "bypassPermissions") == .refused;
}

/// `--approve-high`: approves the HIGH tier, so it is refused whenever the
/// locked mode does not already approve it.
pub fn approveHighRefused(p: Posture) bool {
    const locked = p.approval_mode orelse return false;
    return outcome(locked, .HIGH, false) != .allow or outcome(locked, .HIGH, true) != .allow;
}

/// May only a managed `allow` rule approve a call? True when the locked mode
/// is one whose whole meaning is "a human approves anything above the
/// read-only tier": `strict`, or the stricter `manual`.
pub fn allowRulesMustBeManaged(p: Posture) bool {
    const locked = p.approval_mode orelse return false;
    return std.ascii.eqlIgnoreCase(locked, "strict") or std.ascii.eqlIgnoreCase(locked, "manual");
}

// ── Sandbox posture ───────────────────────────────────────────────────────

const ProfileReach = struct {
    writes: bool,
    outside_workspace: bool,
    shell_network: bool,
    network_tools: bool,
};

fn profileReach(profile: []const u8) ?ProfileReach {
    if (std.ascii.eqlIgnoreCase(profile, "read-only"))
        return .{ .writes = false, .outside_workspace = false, .shell_network = false, .network_tools = true };
    if (std.ascii.eqlIgnoreCase(profile, "workspace-write"))
        return .{ .writes = true, .outside_workspace = false, .shell_network = false, .network_tools = true };
    if (std.ascii.eqlIgnoreCase(profile, "no-network"))
        return .{ .writes = true, .outside_workspace = false, .shell_network = false, .network_tools = false };
    if (std.ascii.eqlIgnoreCase(profile, "danger-full-access") or std.ascii.eqlIgnoreCase(profile, "none"))
        return .{ .writes = true, .outside_workspace = true, .shell_network = true, .network_tools = true };
    return null;
}

/// True when `candidate` reaches nothing `limit` does not.
pub fn profileNoWiderThan(candidate: []const u8, limit: []const u8) bool {
    const c = profileReach(candidate) orelse return false;
    const l = profileReach(limit) orelse return false;
    if (c.writes and !l.writes) return false;
    if (c.outside_workspace and !l.outside_workspace) return false;
    if (c.shell_network and !l.shell_network) return false;
    if (c.network_tools and !l.network_tools) return false;
    return true;
}

/// Judge a request to run under sandbox profile `requested`.
pub fn checkSandboxProfile(p: Posture, requested: []const u8) ModeVerdict {
    const locked = p.sandbox orelse return .allowed;
    const trimmed = std.mem.trim(u8, requested, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, locked)) return .locked_equivalent;
    if (!profileNoWiderThan(trimmed, locked)) return .refused;
    return .allowed;
}

/// Is the set of writable roots pinned? (`--add-dir`,
/// `permissions.additionalDirectories`, `/add-dir`, a hook's
/// `addDirectories`, `sandbox.filesystem.allowRead`/`allowWrite`/`disabled`,
/// `excludedCommands`.)
pub fn sandboxWideningRefused(p: Posture) bool {
    return p.sandbox != null;
}

// ── Any locked key ────────────────────────────────────────────────────────

/// May `/config set` or the `Config` tool write `value` into `key`? Null when
/// it may; otherwise the refusal text (owned), naming the key and the value it
/// is locked to. `what` names the action for the message (`/config set`).
///
/// `approval_mode` and `sandbox` are judged by what they decide, so a
/// tightening goes through; any other locked key may only be "written" with
/// the value it already holds.
pub fn keyWriteRefusal(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    what: []const u8,
    key: []const u8,
    value: []const u8,
) !?[]u8 {
    if (!cfg.isManagedLocked(key)) return null;
    const p = Posture.fromConfig(cfg);
    if (std.mem.eql(u8, key, "approval_mode")) {
        if (checkApprovalMode(p, value) != .refused) return null;
        return try refusalText(allocator, what, key, p.approval_mode orelse cfg.approval_mode);
    }
    if (std.mem.eql(u8, key, "sandbox")) {
        if (checkSandboxProfile(p, value) != .refused) return null;
        return try refusalText(allocator, what, key, p.sandbox orelse cfg.sandbox);
    }
    const current_value = cfg.getFieldValue(allocator, key) catch null;
    defer if (current_value) |v| allocator.free(v);
    const shown = if (current_value) |v| std.mem.trim(u8, v, "\" \t") else "";
    if (current_value != null and std.mem.eql(u8, shown, std.mem.trim(u8, value, "\" \t"))) return null;
    return try refusalText(allocator, what, key, shown);
}

/// May a user's `feature_kill_switches` entry force `target_key` off? Not when
/// the administrator locked that key (to `true`) and did not lock the kill
/// switch list itself: a kill switch only ever turns a feature OFF, so the
/// only lock it can defeat is one that holds the feature on.
pub fn killSwitchMayApply(cfg: *const config_mod.Config, target_key: []const u8) bool {
    if (!cfg.isManagedLocked(target_key)) return true;
    return cfg.isManagedLocked("feature_kill_switches");
}

// ── Messages ──────────────────────────────────────────────────────────────

/// One line naming the refused action, the managed key and its locked value,
/// and what to do. Used for every refusal so they read alike.
pub fn writeRefusal(writer: anytype, what: []const u8, key: []const u8, locked_value: []const u8) !void {
    try writer.print(
        "{s} is refused: `{s}` is locked to \"{s}\" by this machine's managed configuration. " ++
            "Remove the flag or setting, or ask whoever manages zcode on this machine.",
        .{ what, key, locked_value },
    );
}

/// `writeRefusal` into an owned string.
pub fn refusalText(allocator: std.mem.Allocator, what: []const u8, key: []const u8, locked_value: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try writeRefusal(out.writer(), what, key, locked_value);
    return out.toOwnedSlice();
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "under a strict lock, wider modes are refused, equivalents stay locked, tighter ones pass" {
    const p: Posture = .{ .approval_mode = "strict" };
    for ([_][]const u8{ "acceptEdits", "bypassPermissions", "bypass", "tiered-auto", "no-such-mode" }) |m| {
        try testing.expectEqual(ModeVerdict.refused, checkApprovalMode(p, m));
    }
    for ([_][]const u8{ "strict", "STRICT", "default", "auto" }) |m| {
        try testing.expectEqual(ModeVerdict.locked_equivalent, checkApprovalMode(p, m));
    }
    for ([_][]const u8{ "plan", "dontAsk", "manual" }) |m| {
        try testing.expectEqual(ModeVerdict.allowed, checkApprovalMode(p, m));
    }
}

test "with no lock every request is allowed, so an unmanaged machine is unchanged" {
    const p: Posture = .{};
    for ([_][]const u8{ "bypassPermissions", "acceptEdits", "tiered-auto", "strict" }) |m| {
        try testing.expectEqual(ModeVerdict.allowed, checkApprovalMode(p, m));
    }
    try testing.expect(!yoloRefused(p));
    try testing.expect(!approveHighRefused(p));
    try testing.expect(!allowRulesMustBeManaged(p));
    try testing.expect(!sandboxWideningRefused(p));
    try testing.expectEqual(ModeVerdict.allowed, checkSandboxProfile(p, "danger-full-access"));
}

test "yolo is refused under either lock, approve-high under an approval lock" {
    try testing.expect(yoloRefused(.{ .approval_mode = "strict" }));
    try testing.expect(yoloRefused(.{ .approval_mode = "default" }));
    try testing.expect(yoloRefused(.{ .sandbox = "workspace-write" }));
    try testing.expect(!yoloRefused(.{ .approval_mode = "bypassPermissions" }));
    try testing.expect(approveHighRefused(.{ .approval_mode = "strict" }));
    try testing.expect(approveHighRefused(.{ .approval_mode = "tiered-auto" }));
    try testing.expect(!approveHighRefused(.{ .sandbox = "read-only" }));
    try testing.expect(bypassModeRefused(.{ .approval_mode = "default" }));
}

test "only strict and manual locks restrict allow rules to the managed tier" {
    try testing.expect(allowRulesMustBeManaged(.{ .approval_mode = "strict" }));
    try testing.expect(allowRulesMustBeManaged(.{ .approval_mode = "manual" }));
    try testing.expect(!allowRulesMustBeManaged(.{ .approval_mode = "default" }));
    try testing.expect(!allowRulesMustBeManaged(.{ .sandbox = "read-only" }));
}

test "sandbox profiles are ordered by what they reach" {
    const p: Posture = .{ .sandbox = "workspace-write" };
    try testing.expectEqual(ModeVerdict.refused, checkSandboxProfile(p, "danger-full-access"));
    try testing.expectEqual(ModeVerdict.refused, checkSandboxProfile(p, "none"));
    try testing.expectEqual(ModeVerdict.refused, checkSandboxProfile(p, "bogus"));
    try testing.expectEqual(ModeVerdict.allowed, checkSandboxProfile(p, "read-only"));
    try testing.expectEqual(ModeVerdict.allowed, checkSandboxProfile(p, "no-network"));
    try testing.expectEqual(ModeVerdict.locked_equivalent, checkSandboxProfile(p, "workspace-write"));
    // read-only and no-network are incomparable: each reaches something the
    // other does not.
    try testing.expectEqual(ModeVerdict.refused, checkSandboxProfile(.{ .sandbox = "read-only" }, "no-network"));
    try testing.expectEqual(ModeVerdict.refused, checkSandboxProfile(.{ .sandbox = "no-network" }, "read-only"));
}

test "install copies the posture and survives the caller's buffers" {
    defer resetForTest();
    var mode = "strict".*;
    install(.{ .approval_mode = &mode, .sandbox = "workspace-write", .managed = true });
    mode[0] = 'x';
    try testing.expectEqualStrings("strict", current().approval_mode.?);
    try testing.expectEqualStrings("workspace-write", current().sandbox.?);
    try testing.expect(current().managed);
}

test "a kill switch cannot turn off a managed-locked feature unless the list is locked too" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    try cfg.setOwnedString(alloc, &cfg.managed_locked_keys, "cloud_telemetry_opt_in");
    try testing.expect(!killSwitchMayApply(&cfg, "cloud_telemetry_opt_in"));
    try testing.expect(killSwitchMayApply(&cfg, "control_plane_policy_sync"));
    try cfg.setOwnedString(alloc, &cfg.managed_locked_keys, "cloud_telemetry_opt_in,feature_kill_switches");
    try testing.expect(killSwitchMayApply(&cfg, "cloud_telemetry_opt_in"));
}

test "the refusal names the key and the locked value" {
    const alloc = testing.allocator;
    const text = try refusalText(alloc, "--yolo", "approval_mode", "strict");
    defer alloc.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "`approval_mode`") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"strict\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "--yolo is refused") != null);
}
