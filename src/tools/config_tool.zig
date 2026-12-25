//! Phase 9 Task 8 (tools-07): model-facing ConfigTool.
//!
//! A deferred `Config` tool that lets the model read settings (read-only,
//! auto-allowed) or write them (ask permission on writes), validating against a
//! small allowlist of safe-to-mutate runtime settings.
//!
//! Ported from claude-code-main/src/tools/ConfigTool/ConfigTool.ts: input is
//! `{setting, value?}`; omitting `value` is a read (isReadOnly); a present
//! `value` is a write that must validate against the supported-setting kind
//! (enum option membership, etc.) before applying. We deliberately deviate from
//! the reference's `USER_TYPE==='ant'` gating and expose the tool
//! unconditionally as a deferred tool with a static allowlist. Secrets
//! (api_key, token) are never exposed -- the allowlist is the whole surface.
//!
//! The handler mutates the runtime Config through the same `@constCast`
//! discipline the `/config` REPL path uses (repl_commands.zig). Mutation is kept
//! tiny and explicit: only the keys in `supported` can ever be written, and each
//! write goes through `Config.setOwnedString` / `persistUserConfigField`.

const std = @import("std");
const config_mod = @import("../core/config.zig");
const config_parse = @import("../core/config_parse.zig");
const ui_theme = @import("../core/ui_theme.zig");
const managed_lock = @import("../core/managed_lock.zig");

/// Kind of a supported setting, used to validate a write before applying it.
pub const Kind = enum {
    /// Free-form string (e.g. model name). Any non-empty value is accepted.
    string,
    /// Theme: validated via ui_theme.parseThemeSetting.
    theme,
    /// Enum: value must be one of `options`.
    enumerated,
};

/// One row of the supported-settings allowlist. `options` is only meaningful
/// for `.enumerated`.
pub const Setting = struct {
    /// Model-facing key, as `/config` and the model refer to it.
    key: []const u8,
    kind: Kind,
    options: []const []const u8 = &.{},
    /// The config.toml key this setting persists to, when it differs from the
    /// model-facing `key`. `theme` and `model` are the short names the UI
    /// speaks; `config_parse.applyKeyValue` only knows them as `ui_theme` and
    /// `default_model`. Persisting under the short name wrote a key that could
    /// never be read back: the setting was silently lost on the next launch and
    /// zcode warned "unknown key 'theme' (ignored)" about a line it had written
    /// itself.
    config_key: ?[]const u8 = null,

    /// The key to write into config.toml.
    pub fn configKey(self: Setting) []const u8 {
        return self.config_key orelse self.key;
    }
};

/// The full set of settings the model may read/write. Intentionally tiny: only
/// safe-to-mutate runtime settings the `/config`, `/model`, and `/permissions`
/// REPL commands already surface. No secrets, no api keys, no tokens.
pub const supported = [_]Setting{
    .{ .key = "theme", .kind = .theme, .config_key = "ui_theme" },
    .{ .key = "model", .kind = .string, .config_key = "default_model" },
    // `default` is listed because it is the built-in value
    // (`config.default_approval_mode`): without it the model could read the
    // setting but never put it back after changing it.
    .{ .key = "approval_mode", .kind = .enumerated, .options = &.{ "default", "tiered-auto", "manual", "strict" } },
    .{ .key = "output_style", .kind = .string },
};

/// Look up a supported setting by its model-facing key. Null when unsupported.
pub fn findSetting(key: []const u8) ?Setting {
    for (supported) |s| {
        if (std.mem.eql(u8, s.key, key)) return s;
    }
    return null;
}

/// True when the tool call is a read (no `value` supplied). Mirrors the
/// reference's `isReadOnly` (ConfigTool.ts:90-92): a read is auto-allowed, a
/// write asks. Pure -- the policy classifier and the handler both consult it.
pub fn isReadRequest(value: ?[]const u8) bool {
    return value == null;
}

/// Read the current value of a supported setting out of `cfg`. Returns a slice
/// borrowed from `cfg` (do not free). Null when the key is unsupported.
pub fn readValue(cfg: *const config_mod.Config, key: []const u8) ?[]const u8 {
    if (findSetting(key) == null) return null;
    if (std.mem.eql(u8, key, "theme")) return cfg.ui_theme;
    if (std.mem.eql(u8, key, "model")) return cfg.default_model;
    if (std.mem.eql(u8, key, "approval_mode")) return cfg.approval_mode;
    if (std.mem.eql(u8, key, "output_style")) return cfg.output_style;
    return null;
}

/// Validate a proposed value for a setting WITHOUT mutating anything. Returns an
/// owned error message on failure, or null on success. Pure (allocates only the
/// message), so it is unit-testable. The caller is responsible for the actual
/// mutation only after this returns null.
pub fn validateWrite(allocator: std.mem.Allocator, setting: Setting, value: []const u8) !?[]u8 {
    switch (setting.kind) {
        .string => {
            if (value.len == 0) {
                return try std.fmt.allocPrint(allocator, "error: '{s}' cannot be set to an empty value", .{setting.key});
            }
            return null;
        },
        .theme => {
            if (ui_theme.parseThemeSetting(value) == null) {
                return try std.fmt.allocPrint(
                    allocator,
                    "error: invalid theme '{s}'. Valid: auto, dark, light, dark-daltonized, light-daltonized, dark-ansi, light-ansi",
                    .{value},
                );
            }
            return null;
        },
        .enumerated => {
            for (setting.options) |opt| {
                if (std.ascii.eqlIgnoreCase(opt, value)) return null;
            }
            const joined = try joinOptions(allocator, setting.options);
            defer allocator.free(joined);
            return try std.fmt.allocPrint(
                allocator,
                "error: invalid value '{s}' for '{s}'. Valid: {s}",
                .{ value, setting.key, joined },
            );
        },
    }
}

fn joinOptions(allocator: std.mem.Allocator, options: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (options, 0..) |o, i| {
        total += o.len;
        if (i + 1 < options.len) total += 2; // ", "
    }
    const buf = try allocator.alloc(u8, total);
    var off: usize = 0;
    for (options, 0..) |o, i| {
        @memcpy(buf[off .. off + o.len], o);
        off += o.len;
        if (i + 1 < options.len) {
            buf[off] = ',';
            buf[off + 1] = ' ';
            off += 2;
        }
    }
    return buf;
}

/// Apply a validated write to the runtime Config and persist it. Mutates `cfg`
/// in place via setOwnedString (the same path the REPL uses) and best-effort
/// persists to the user config file. Returns the PREVIOUS value (owned) so the
/// handler can report `previous=<old> new=<v>`. The caller MUST have run
/// validateWrite first; this does not re-validate.
pub fn applyWrite(
    allocator: std.mem.Allocator,
    cfg: *config_mod.Config,
    setting: Setting,
    value: []const u8,
) ![]u8 {
    // Theme is stored canonicalized (e.g. "dark-daltonized"); normalize the
    // input through the theme formatter so the stored value matches what the
    // REPL `/theme` path writes. validateWrite already guaranteed the theme
    // parses, so the orelse branch is unreachable in practice.
    var stored: []const u8 = value;
    var owned_normalized: ?[]u8 = null;
    defer if (owned_normalized) |n| allocator.free(n);

    if (setting.kind == .theme) {
        if (ui_theme.parseThemeSetting(value)) |parsed| {
            stored = ui_theme.formatThemeSetting(parsed);
        }
    } else if (setting.kind == .enumerated) {
        // approval_mode is stored lowercase (config_parse normalization).
        const lowered = try std.ascii.allocLowerString(allocator, value);
        owned_normalized = lowered;
        stored = lowered;
    }

    const target = settingTarget(cfg, setting.key) orelse return error.UnsupportedSetting;
    const previous = try allocator.dupe(u8, target.*);
    try cfg.setOwnedString(allocator, target, stored);

    config_parse.persistUserConfigField(allocator, setting.configKey(), stored) catch |err| {
        // Non-fatal: the in-memory mutation already took effect, matching the
        // REPL path which also degrades gracefully when persistence fails.
        std.log.warn("config tool: failed to persist '{s}': {s}", .{ setting.key, @errorName(err) });
    };

    return previous;
}

/// Resolve the mutable string field in `cfg` backing a supported key.
fn settingTarget(cfg: *config_mod.Config, key: []const u8) ?*[]u8 {
    if (std.mem.eql(u8, key, "theme")) return &cfg.ui_theme;
    if (std.mem.eql(u8, key, "model")) return &cfg.default_model;
    if (std.mem.eql(u8, key, "approval_mode")) return &cfg.approval_mode;
    if (std.mem.eql(u8, key, "output_style")) return &cfg.output_style;
    return null;
}

/// Entry point used by the dispatch handler. `cfg` is the runtime config; when
/// null (no config plumbing at the call site) the handler returns an error blob
/// rather than crashing. `setting` and `value` come from the tool args (value
/// null = read). Returns an owned result string the model reads.
pub fn run(
    allocator: std.mem.Allocator,
    cfg: ?*config_mod.Config,
    setting_key: []const u8,
    value: ?[]const u8,
) ![]u8 {
    if (setting_key.len == 0) {
        return std.fmt.allocPrint(allocator, "error: missing required field 'setting'", .{});
    }

    const setting = findSetting(setting_key) orelse {
        var keys: [supported.len][]const u8 = undefined;
        for (supported, 0..) |s, i| keys[i] = s.key;
        const joined = try joinOptions(allocator, &keys);
        defer allocator.free(joined);
        return std.fmt.allocPrint(
            allocator,
            "error: unsupported setting '{s}'. Supported: {s}",
            .{ setting_key, joined },
        );
    };

    const c = cfg orelse {
        return std.fmt.allocPrint(allocator, "error: config not available in this context", .{});
    };

    // Read path: value omitted.
    if (isReadRequest(value)) {
        const current = readValue(c, setting_key) orelse "";
        return std.fmt.allocPrint(allocator, "setting={s} value={s}", .{ setting_key, current });
    }

    // Write path: validate then apply.
    const v = value.?;
    if (try validateWrite(allocator, setting, v)) |err_msg| {
        // validateWrite owns err_msg; return it directly (the model reads it).
        return err_msg;
    }

    // The model reaches the same posture keys `/config set` does, so it
    // answers to the same managed lock (POLICY-02): a write that would widen
    // a managed-locked key is refused with the key named, and an approval
    // mode that decides the same as the locked one leaves the locked mode in
    // place rather than a look-alike that differs elsewhere.
    if (try managed_lock.keyWriteRefusal(allocator, c, "This Config tool write", setting.configKey(), v)) |text| {
        defer allocator.free(text);
        return std.fmt.allocPrint(allocator, "error: {s}", .{text});
    }
    var effective_value: []const u8 = v;
    if (std.mem.eql(u8, setting.configKey(), "approval_mode")) {
        const posture = managed_lock.Posture.fromConfig(c);
        if (posture.approval_mode) |locked| {
            if (managed_lock.checkApprovalMode(posture, v) == .locked_equivalent) effective_value = locked;
        }
    }

    const previous = try applyWrite(allocator, c, setting, effective_value);
    defer allocator.free(previous);

    const new_value = readValue(c, setting_key) orelse effective_value;
    return std.fmt.allocPrint(
        allocator,
        "setting={s} previous={s} new={s}",
        .{ setting_key, previous, new_value },
    );
}

// --- Tests ---

const testing = std.testing;
const rt = @import("zcode_runtime");

test "every persisted config key round-trips through the parser" {
    // Regression guard. The config tool used to persist under its model-facing
    // key, so `/config set theme light` wrote `theme = light` -- a key
    // applyKeyValue does not recognize. The setting was dropped on the next
    // launch and zcode warned about a line it had written itself, forever.
    // Every key we write must be one the parser accepts.
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    for (supported) |setting| {
        config_parse.applyKeyValue(testing.allocator, &cfg, setting.configKey(), "x") catch |err| {
            std.debug.print("config key '{s}' is not readable by applyKeyValue: {s}\n", .{ setting.configKey(), @errorName(err) });
            return err;
        };
    }
}

test "config read returns current value and is read-only" {
    rt.installForTest();
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    // Read request: value omitted.
    try testing.expect(isReadRequest(null));
    try testing.expect(!isReadRequest("dark"));

    const out = try run(testing.allocator, &cfg, "theme", null);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("setting=theme value=dark", out);
}

test "config write to enum with invalid option errors and does not mutate" {
    rt.installForTest();
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    const before = try testing.allocator.dupe(u8, cfg.approval_mode);
    defer testing.allocator.free(before);

    const out = try run(testing.allocator, &cfg, "approval_mode", "bogus-mode");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "error: invalid value"));
    // Config unchanged.
    try testing.expectEqualStrings(before, cfg.approval_mode);
}

test "config write to invalid theme errors and does not mutate" {
    rt.installForTest();
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    const out = try run(testing.allocator, &cfg, "theme", "neon-pink");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "error: invalid theme"));
    try testing.expectEqualStrings("dark", cfg.ui_theme);
}

test "config valid write updates in-memory config and reports previous+new" {
    rt.installForTest();
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    const out = try run(testing.allocator, &cfg, "theme", "light");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("setting=theme previous=dark new=light", out);
    try testing.expectEqualStrings("light", cfg.ui_theme);
}

test "config valid enum write lowercases and reports previous+new" {
    rt.installForTest();
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    const out = try run(testing.allocator, &cfg, "approval_mode", "Manual");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("setting=approval_mode previous=default new=manual", out);
    try testing.expectEqualStrings("manual", cfg.approval_mode);
}

test "config unsupported setting is rejected and never exposes secrets" {
    rt.installForTest();
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    // provider_api_key is a secret; it must not be a supported key.
    try testing.expect(findSetting("provider_api_key") == null);

    const out = try run(testing.allocator, &cfg, "provider_api_key", null);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "error: unsupported setting"));
}

test "config model write accepts any non-empty string" {
    rt.installForTest();
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    const out = try run(testing.allocator, &cfg, "model", "claude-haiku-4-5");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("setting=model previous=claude-opus-4-6 new=claude-haiku-4-5", out);
    try testing.expectEqualStrings("claude-haiku-4-5", cfg.default_model);

    // Empty value rejected.
    const out2 = try run(testing.allocator, &cfg, "model", "");
    defer testing.allocator.free(out2);
    try testing.expect(std.mem.startsWith(u8, out2, "error: 'model' cannot be set to an empty value"));
}

test "POLICY-02: the Config tool cannot widen a managed-locked approval mode" {
    // With `--approve-high` the model's own `Config` call was auto-approved
    // and switched a managed `strict` session to `tiered-auto`, then
    // persisted it.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    try cfg.setOwnedString(alloc, &cfg.managed_locked_keys, "approval_mode");
    try cfg.setOwnedString(alloc, &cfg.approval_mode, "strict");
    try cfg.setOwnedString(alloc, &cfg.managed_approval_mode, "strict");

    const out = try run(alloc, &cfg, "approval_mode", "tiered-auto");
    defer alloc.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "error: "));
    try testing.expect(std.mem.indexOf(u8, out, "`approval_mode`") != null);
    try testing.expectEqualStrings("strict", cfg.approval_mode);
}
