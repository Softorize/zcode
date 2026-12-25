const std = @import("std");
const std_io = @import("std_io.zig");
const config_mod = @import("config.zig");
const managed_lock = @import("managed_lock.zig");

pub const Gate = struct {
    name: []const u8,
    enabled: bool,
};

const known_gates = [_]Gate{
    .{ .name = "mcp_tool_bridge", .enabled = true },
    .{ .name = "browser_bridge", .enabled = false },
    .{ .name = "preprocessor", .enabled = false },
    .{ .name = "prompt_cache_hints", .enabled = true },
    .{ .name = "instruction_imports", .enabled = true },
    .{ .name = "cloud_telemetry", .enabled = false },
    .{ .name = "control_plane_policy_sync", .enabled = false },
    .{ .name = "control_plane_managed_settings_sync", .enabled = false },
};

/// A kill switch only ever turns a feature OFF, which is also what a user
/// reaching for `feature_kill_switches` in their own config would use to
/// defeat a managed lock that holds a feature ON: `cloud_telemetry_opt_in =
/// true` (remote audit shipping) or `control_plane_policy_sync = true`. So a
/// switch is skipped for a key the managed config locked, unless the managed
/// config locked the kill-switch list as well -- then the administrator wrote
/// both and the switch is theirs. `core/managed_lock.zig` holds the rule.
pub fn applyKillSwitches(cfg: *config_mod.Config) void {
    inline for (gate_targets) |target| {
        if (killSwitchApplies(cfg, target)) @field(cfg, target.field_name) = false;
    }
}

fn killSwitchApplies(cfg: *const config_mod.Config, target: GateTarget) bool {
    if (!isKilled(cfg.feature_kill_switches, target.gate)) return false;
    if (managed_lock.killSwitchMayApply(cfg, target.config_key)) return true;
    std_io.stderrWriter().print(
        "zcode: warning: ignoring feature_kill_switches entry '{s}': `{s}` is locked by this machine's managed configuration.\n",
        .{ target.gate, target.config_key },
    ) catch {};
    return false;
}

/// Each gate, the config key a managed file locks it by, and the field the
/// switch clears. One table, so the lock check cannot miss a gate.
const GateTarget = struct {
    gate: []const u8,
    config_key: []const u8,
    field_name: []const u8,
};

const gate_targets = [_]GateTarget{
    .{ .gate = "mcp_tool_bridge", .config_key = "mcp_tool_bridge_enabled", .field_name = "mcp_tool_bridge_enabled" },
    .{ .gate = "browser_bridge", .config_key = "browser_bridge_enabled", .field_name = "browser_bridge_enabled" },
    .{ .gate = "preprocessor", .config_key = "preprocessor_enabled", .field_name = "preprocessor_enabled" },
    .{ .gate = "prompt_cache_hints", .config_key = "prompt_cache_hints_enabled", .field_name = "prompt_cache_hints_enabled" },
    .{ .gate = "instruction_imports", .config_key = "instruction_imports_enabled", .field_name = "instruction_imports_enabled" },
    .{ .gate = "cloud_telemetry", .config_key = "cloud_telemetry_opt_in", .field_name = "cloud_telemetry_opt_in" },
    .{ .gate = "control_plane_policy_sync", .config_key = "control_plane_policy_sync", .field_name = "control_plane_policy_sync" },
    .{ .gate = "control_plane_managed_settings_sync", .config_key = "control_plane_managed_settings_sync", .field_name = "control_plane_managed_settings_sync" },
};

pub fn renderEffective(allocator: std.mem.Allocator, cfg: *const config_mod.Config) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const writer = out.writer();

    try writer.writeAll("feature gates:\n");
    try writer.print("  kill_switches: {s}\n", .{if (std.mem.trim(u8, cfg.feature_kill_switches, " \t\r\n").len > 0) cfg.feature_kill_switches else "(none)"});
    try writer.writeAll("  precedence: managed config > user/workspace config; kill switches force features off after merge\n\n");

    for (known_gates) |gate| {
        const enabled = effectiveGateEnabled(cfg, gate.name);
        const killed = isKilled(cfg.feature_kill_switches, gate.name);
        try writer.print("  - {s}: {s}", .{ gate.name, if (enabled) "enabled" else "disabled" });
        if (killed) {
            try writer.writeAll(" (forced off by feature_kill_switches)");
        }
        try writer.writeByte('\n');
    }

    return out.toOwnedSlice();
}

pub fn effectiveGateEnabled(cfg: *const config_mod.Config, name: []const u8) bool {
    if (std.mem.eql(u8, name, "mcp_tool_bridge")) return cfg.mcp_tool_bridge_enabled;
    if (std.mem.eql(u8, name, "browser_bridge")) return cfg.browser_bridge_enabled;
    if (std.mem.eql(u8, name, "preprocessor")) return cfg.preprocessor_enabled;
    if (std.mem.eql(u8, name, "prompt_cache_hints")) return cfg.prompt_cache_hints_enabled;
    if (std.mem.eql(u8, name, "instruction_imports")) return cfg.instruction_imports_enabled;
    if (std.mem.eql(u8, name, "cloud_telemetry")) return cfg.cloud_telemetry_opt_in;
    if (std.mem.eql(u8, name, "control_plane_policy_sync")) return cfg.control_plane_policy_sync;
    if (std.mem.eql(u8, name, "control_plane_managed_settings_sync")) return cfg.control_plane_managed_settings_sync;
    return false;
}

pub fn isKilled(raw_list: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, raw_list, ", \t\r\n");
    while (it.next()) |raw| {
        if (std.ascii.eqlIgnoreCase(raw, name)) return true;
    }
    return false;
}

const testing = std.testing;

test "isKilled parses comma and whitespace separated gates" {
    try testing.expect(isKilled("browser_bridge, preprocessor prompt_cache_hints", "browser_bridge"));
    try testing.expect(isKilled("browser_bridge, preprocessor prompt_cache_hints", "preprocessor"));
    try testing.expect(isKilled("browser_bridge, preprocessor prompt_cache_hints", "prompt_cache_hints"));
    try testing.expect(!isKilled("browser_bridge,preprocessor", "mcp_tool_bridge"));
}

test "applyKillSwitches forces configured gates off" {
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    try cfg.setOwnedString(testing.allocator, &cfg.feature_kill_switches, "mcp_tool_bridge,cloud_telemetry");
    cfg.cloud_telemetry_opt_in = true;
    cfg.mcp_tool_bridge_enabled = true;

    applyKillSwitches(&cfg);

    try testing.expect(!cfg.cloud_telemetry_opt_in);
    try testing.expect(!cfg.mcp_tool_bridge_enabled);
}

test "a user kill switch cannot turn off a managed-locked feature" {
    // POLICY-05: managed `cloud_telemetry_opt_in = true` and
    // `control_plane_policy_sync = true` were switched off by a user's
    // `feature_kill_switches`, which `load` applies after the managed merge.
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    try cfg.setOwnedString(testing.allocator, &cfg.feature_kill_switches, "cloud_telemetry,control_plane_policy_sync,browser_bridge");
    try cfg.setOwnedString(testing.allocator, &cfg.managed_locked_keys, "cloud_telemetry_opt_in,control_plane_policy_sync");
    cfg.cloud_telemetry_opt_in = true;
    cfg.control_plane_policy_sync = true;
    cfg.browser_bridge_enabled = true;

    applyKillSwitches(&cfg);

    try testing.expect(cfg.cloud_telemetry_opt_in);
    try testing.expect(cfg.control_plane_policy_sync);
    // A gate the administrator did not lock still obeys the switch.
    try testing.expect(!cfg.browser_bridge_enabled);
}

test "a managed kill-switch list is the administrator's own and applies" {
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    try cfg.setOwnedString(testing.allocator, &cfg.feature_kill_switches, "cloud_telemetry");
    try cfg.setOwnedString(testing.allocator, &cfg.managed_locked_keys, "cloud_telemetry_opt_in,feature_kill_switches");
    cfg.cloud_telemetry_opt_in = true;
    applyKillSwitches(&cfg);
    try testing.expect(!cfg.cloud_telemetry_opt_in);
}
