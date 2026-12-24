//! The policy step of every run: build the effective tool policy
//! (`blocked_tool`, `blocked_shell_pattern`, `allow_network`,
//! `block_destructive_shell`, `default_approval_mode`) from its tiers, and
//! install the managed plugin-source policy.
//!
//! Tiers, in the order they are folded in (`policy.LayerMode` has the rules):
//!
//!   1. Administrator: `policy.toml` beside `managed.toml`
//!      (`/etc/zcode/policy.toml`, `/Library/Application Support/zcode/
//!      policy.toml`). Root-owned, same rules as `managed.toml`: a `.sha256`
//!      sidecar is verified when present, parsing is strict, and a file that
//!      is present but unusable stops the run (fail closed). A floor.
//!   2. Control plane: the bundle `control_plane_policy_sync` fetches, cached
//!      per user and re-verified on every load. A floor when its signature
//!      verifies against the managed `control_plane_bundle_pubkey`; otherwise
//!      it may only add restrictions. An outage warns and uses the last
//!      verified bundle; `control_plane_policy_sync_required = true` refuses to
//!      run instead.
//!   3. User: `<zcode_home>/policy/policy.toml`. May add restrictions and may
//!      loosen built-in defaults, never what a floor pinned.
//!
//! `zcode doctor enterprise` must still run when any of this is broken -- it
//! is the tool that explains why -- so it asks for `tolerate_errors` and reads
//! what happened from `report`.

const std = @import("std");
const std_io = @import("../core/std_io.zig");
const policy_mod = @import("policy.zig");
const config_mod = @import("../core/config.zig");
const config_parse = @import("../core/config_parse.zig");
const control_plane = @import("../core/control_plane.zig");
const file_integrity = @import("../core/file_integrity.zig");
const security = @import("../core/security.zig");

pub const Options = struct {
    /// Report a broken tier (in `report`) and keep going instead of exiting.
    /// Only `zcode doctor enterprise` asks for this.
    tolerate_errors: bool = false,
};

pub const TierStatus = enum { absent, loaded, failed };

pub const TierReport = struct {
    status: TierStatus = .absent,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    err_name: []const u8 = "",

    pub fn path(self: *const TierReport) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn setPath(self: *TierReport, p: []const u8) void {
        const n = @min(p.len, self.path_buf.len);
        @memcpy(self.path_buf[0..n], p[0..n]);
        self.path_len = n;
    }
};

pub const Report = struct {
    admin: TierReport = .{},
    user: TierReport = .{},
    /// The run would have refused to start (`control_plane_policy_sync_required`
    /// with no fresh bundle), but `tolerate_errors` kept it going.
    sync_required_failed: bool = false,
};

/// What the last `loadForRun` in this process saw.
pub var report: Report = .{};

/// Build the effective policy for this run. Exits the process (status 2) on a
/// fail-closed condition unless `opts.tolerate_errors` is set. Caller owns the
/// returned policy.
pub fn loadForRun(allocator: std.mem.Allocator, loaded_cfg: *const config_mod.LoadedConfig, opts: Options) !policy_mod.Policy {
    const cfg = &loaded_cfg.config;
    report = .{};

    try security.configureManagedSourcePolicy(cfg.plugin_marketplace_allowlist, cfg.plugin_marketplace_blocklist, cfg.plugin_marketplace_managed_only);

    var effective = try policy_mod.Policy.init(allocator);
    errdefer effective.deinit();

    // 1. Administrator floor.
    if (config_parse.resolveAdminPolicyPath(allocator) catch null) |admin_path| {
        defer allocator.free(admin_path);
        report.admin.setPath(admin_path);
        if (loadLayer(allocator, admin_path)) |maybe_layer| {
            if (maybe_layer) |layer_value| {
                var layer = layer_value;
                defer layer.deinit();
                try effective.absorb(&layer, .floor);
                report.admin.status = .loaded;
            }
        } else |err| {
            report.admin.status = .failed;
            report.admin.err_name = @errorName(err);
            const stderr = std_io.stderrWriter();
            try stderr.print("error: the administrator policy at {s} cannot be applied: {s}\n", .{ admin_path, describeError(err) });
            try stderr.writeAll(
                "  - zcode does not run without the administrator's policy (fail closed).\n" ++
                    "  - Ask whoever manages this machine to fix the file; `zcode doctor enterprise` shows the same problem.\n",
            );
            if (!opts.tolerate_errors) std.process.exit(2);
        }
    }

    // 2. Control-plane bundle.
    try applyControlPlaneTier(allocator, loaded_cfg, &effective, opts);

    // 3. The user's own file.
    report.user.setPath(loaded_cfg.paths.policy_path);
    if (loadLayer(allocator, loaded_cfg.paths.policy_path)) |maybe_layer| {
        if (maybe_layer) |layer_value| {
            var layer = layer_value;
            defer layer.deinit();
            try effective.absorb(&layer, .user);
            report.user.status = .loaded;
        }
    } else |err| {
        report.user.status = .failed;
        report.user.err_name = @errorName(err);
        try printUserTierError(err, loaded_cfg.paths.policy_path);
        if (!opts.tolerate_errors) std.process.exit(2);
    }

    return effective;
}

fn applyControlPlaneTier(
    allocator: std.mem.Allocator,
    loaded_cfg: *const config_mod.LoadedConfig,
    effective: *policy_mod.Policy,
    opts: Options,
) !void {
    const cfg = &loaded_cfg.config;
    const rep = &control_plane.policy_report;
    rep.* = .{};
    if (!cfg.control_plane_policy_sync) return;
    const stderr = std_io.stderrWriter();

    if (!cfg.isManagedLocked("control_plane_policy_sync")) {
        // Sync carries the administrator's policy, so only the administrator
        // turns it on. A user or repository asking for it would also choose
        // where the user's control-plane token is sent.
        rep.ignored_unmanaged = true;
        try stderr.writeAll("zcode: warning: ignoring control_plane_policy_sync: control-plane policy sync is configured only in managed config (managed.toml or managed.d/*.toml).\n");
        return;
    }

    var outcome: control_plane.SyncOutcome = if (cfg.control_plane_url.len == 0 or !cfg.isManagedLocked("control_plane_url")) blk: {
        var o = control_plane.SyncOutcome{};
        o.problem = try allocator.dupe(u8, "control_plane_url is not set in managed config");
        break :blk o;
    } else blk: {
        const cache_path = try control_plane.cachePathFor(allocator, loaded_cfg.paths.zcode_home, .policy);
        defer allocator.free(cache_path);
        break :blk control_plane.syncBundle(
            allocator,
            .policy,
            control_plane.settingsFromConfig(cfg, cfg.control_plane_policy_verify_hash),
            cache_path,
            validatePolicyPayload,
        );
    };
    defer outcome.deinit(allocator);
    rep.record(&outcome);

    if (cfg.control_plane_policy_sync_required and !outcome.synced) {
        report.sync_required_failed = true;
        try stderr.print(
            "error: control_plane_policy_sync_required is set and the policy bundle could not be synced: {s}.\n",
            .{outcome.problem orelse "no bundle was received"},
        );
        try stderr.print(
            "  - zcode does not run without a freshly verified policy on this machine (fail closed).\n" ++
                "  - Reconnect to {s} (network or VPN) and retry, or ask whoever manages this machine.\n" ++
                "  - `zcode doctor enterprise`, `zcode version` and `zcode config path` still run.\n",
            .{if (cfg.control_plane_url.len > 0) cfg.control_plane_url else "the control plane"},
        );
        if (!opts.tolerate_errors) std.process.exit(2);
    } else if (outcome.problem) |problem| {
        if (outcome.bundle) |b| {
            try stderr.print("zcode: warning: control-plane policy sync: {s}. Using the last verified bundle (version {d}).\n", .{ problem, b.version orelse 0 });
        } else {
            try stderr.print("zcode: warning: control-plane policy sync: {s}. No verified bundle is cached, so only the administrator and user policy files apply.\n", .{problem});
        }
    }

    const bundle = outcome.bundle orelse return;
    var layer = try policy_mod.Policy.init(allocator);
    defer layer.deinit();
    // Already validated before it was cached; a cache written by an older
    // zcode that this one cannot parse is reported, not applied.
    layer.loadFromBytes(bundle.payload) catch |err| {
        try stderr.print("zcode: warning: the cached control-plane policy bundle does not parse ({s}); it was not applied.\n", .{@errorName(err)});
        return;
    };
    layer.validate() catch |err| {
        try stderr.print("zcode: warning: the cached control-plane policy bundle is not valid ({s}); it was not applied.\n", .{@errorName(err)});
        return;
    };
    try effective.absorb(&layer, switch (bundle.authority) {
        .signed => .floor,
        .unsigned => .restrict_only,
    });
}

fn validatePolicyPayload(allocator: std.mem.Allocator, payload: []const u8) bool {
    var layer = policy_mod.Policy.init(allocator) catch return false;
    defer layer.deinit();
    layer.loadFromBytes(payload) catch return false;
    layer.validate() catch return false;
    return true;
}

/// One policy file: its `.sha256` sidecar is verified when present, then it is
/// parsed and validated. Null when the file does not exist. Any other problem
/// is an error the caller reports.
pub fn loadLayer(allocator: std.mem.Allocator, path: []const u8) !?policy_mod.Policy {
    _ = try file_integrity.verifySha256Sidecar(allocator, path);
    var layer = try policy_mod.Policy.init(allocator);
    errdefer layer.deinit();
    if (!try layer.loadFromFile(path)) {
        layer.deinit();
        return null;
    }
    try layer.validate();
    return layer;
}

/// One line saying what is wrong with a policy file, for any tier.
pub fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidPolicyBool => "boolean values must be true/false/yes/no/1/0",
        error.InvalidPolicyValue => "key/value contains a control byte",
        error.InvalidPolicyKey => "empty policy key",
        error.UnknownPolicyKey => "unknown key. Expected default_approval_mode, allow_network, block_destructive_shell, blocked_tool, or blocked_shell_pattern",
        error.InvalidApprovalMode => "default_approval_mode must be tiered-auto, manual, strict, acceptEdits, plan, dontAsk, or auto (bypassPermissions is not settable from the policy file)",
        error.InvalidBlockedTool => "blocked_tool is empty or names an unknown tool",
        error.InvalidBlockedShellPattern => "blocked_shell_pattern must not be empty",
        error.Sha256SidecarMismatch, error.InvalidSha256Sidecar => "its .sha256 sidecar does not match the file",
        error.UntrustedSha256SidecarPermissions => "its .sha256 sidecar is group- or world-writable",
        error.AccessDenied, error.PermissionDenied => "permission denied reading it",
        error.StreamTooLong, error.FileTooBig => "it exceeds the 512 KiB policy size limit",
        error.FileNotFound => "its .sha256 sidecar exists but the policy file does not",
        else => @errorName(err),
    };
}

/// The user tier keeps the wording `zcode` has always used for it.
fn printUserTierError(err: anyerror, path: []const u8) !void {
    const stderr = std_io.stderrWriter();
    switch (err) {
        error.Sha256SidecarMismatch, error.InvalidSha256Sidecar, error.UntrustedSha256SidecarPermissions => {
            try stderr.print("error: policy integrity check failed for {s}: {s}\n", .{ path, @errorName(err) });
            try stderr.writeAll("  - Fix the .sha256 sidecar or remove it if this policy is intentionally unsigned.\n");
        },
        else => try stderr.print("error: policy error in {s}: {s}.\n", .{ path, describeError(err) }),
    }
}

const testing = std.testing;
const rt = @import("zcode_runtime");

test "POLICY-06: the administrator policy is a floor the user's file cannot lower" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "admin.toml", .data = "blocked_tool = \"WebFetch\"\nallow_network = false\nblock_destructive_shell = true\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "user.toml", .data = "allow_network = true\nblock_destructive_shell = false\nblocked_tool = \"Write\"\n" });
    const admin_path = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "admin.toml");
    defer allocator.free(admin_path);
    const user_path = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "user.toml");
    defer allocator.free(user_path);

    var effective = try policy_mod.Policy.init(allocator);
    defer effective.deinit();
    var admin = (try loadLayer(allocator, admin_path)).?;
    defer admin.deinit();
    var user = (try loadLayer(allocator, user_path)).?;
    defer user.deinit();
    try effective.absorb(&admin, .floor);
    try effective.absorb(&user, .user);

    // The admin's restrictions hold, and the user's extra block still applies.
    try testing.expect(effective.classifyTool("WebFetch", "url=https://docs.python.org/3/") == .BLOCKED);
    try testing.expect(effective.classifyTool("Write", "") == .BLOCKED);
    try testing.expect(!effective.allow_network);
    try testing.expect(effective.block_destructive_shell);

    // Control: with no admin tier, the same user file does loosen the defaults
    // (that is the user's own business on an unmanaged machine).
    var alone = try policy_mod.Policy.init(allocator);
    defer alone.deinit();
    try alone.absorb(&user, .user);
    try testing.expect(alone.allow_network);
    try testing.expect(!alone.block_destructive_shell);
}

test "an unvouched control-plane bundle adds restrictions but loosens nothing" {
    const allocator = testing.allocator;
    var bundle = try policy_mod.Policy.init(allocator);
    defer bundle.deinit();
    try bundle.loadFromBytes("block_destructive_shell = false\nallow_network = false\ndefault_approval_mode = manual\nblocked_tool = \"Bash\"\n");
    try bundle.validate();

    var effective = try policy_mod.Policy.init(allocator);
    defer effective.deinit();
    try effective.absorb(&bundle, .restrict_only);
    try testing.expect(effective.block_destructive_shell);
    try testing.expect(!effective.allow_network);
    try testing.expectEqualStrings("tiered-auto", effective.default_approval_mode);
    try testing.expect(effective.classifyTool("Bash", "command=ls") == .BLOCKED);

    // ...and what it did restrict, the user's file cannot undo.
    var user = try policy_mod.Policy.init(allocator);
    defer user.deinit();
    try user.loadFromBytes("allow_network = true\n");
    try effective.absorb(&user, .user);
    try testing.expect(!effective.allow_network);
}

test "a broken or tampered policy file is an error, not an empty policy" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "typo.toml", .data = "blocked_tol = \"WebFetch\"\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "signed.toml", .data = "blocked_tool = \"WebFetch\"\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "signed.toml.sha256", .data = "0000000000000000000000000000000000000000000000000000000000000000\n" });
    const typo = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "typo.toml");
    defer allocator.free(typo);
    const signed = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "signed.toml");
    defer allocator.free(signed);
    const missing = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(typo).?, "absent.toml" });
    defer allocator.free(missing);

    try testing.expectError(error.UnknownPolicyKey, loadLayer(allocator, typo));
    try testing.expectError(error.Sha256SidecarMismatch, loadLayer(allocator, signed));
    try testing.expect((try loadLayer(allocator, missing)) == null);
}
