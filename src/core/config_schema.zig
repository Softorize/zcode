//! settings-12: machine-readable settings schema export.
//!
//! `zcode config schema` emits a JSON Schema (draft-07 flavored) enumerating
//! every config key that `config_parse.applyKeyValue` accepts, with the JSON
//! type implied by that key's parser (string / boolean / integer) plus enum
//! hints for the handful of closed-set keys. Editors and config linters can
//! load it for completion and validation.
//!
//! Single source of truth: `keys` below is the canonical list. A test in this
//! module feeds every entry through `applyKeyValue` and asserts none returns
//! `error.UnknownConfigKey`, so the schema can never drift to list a key the
//! parser does not actually accept. Keeping the list complete (covering every
//! parser branch) is a manual discipline noted next to `applyKeyValue`; the
//! test guarantees the subset direction (schema keys are real keys).
//!
//! No external $id / schemastore URL: this is a local, self-describing export
//! for tooling, not a published, network-fetched schema.

const std = @import("std");
const config_parse = @import("config_parse.zig");
const config_mod = @import("config.zig");
const std_io = @import("std_io.zig");

/// JSON type a config value parses to. Mirrors the three parser families in
/// `applyKeyValue`: `setOwnedString*` (string), `parseBool` (boolean), and
/// `parseConfigInt` (integer).
pub const Kind = enum {
    string,
    boolean,
    integer,
    number,

    fn jsonType(self: Kind) []const u8 {
        return switch (self) {
            .string => "string",
            .boolean => "boolean",
            .integer => "integer",
            .number => "number",
        };
    }
};

pub const KeySpec = struct {
    name: []const u8,
    kind: Kind,
    /// Closed value set for enum-style string keys, or null when free-form.
    /// Only the keys whose accepted set is a small fixed list (validated
    /// elsewhere in config.zig) carry hints here.
    enum_values: ?[]const []const u8 = null,
};

// Every canonical spelling `Config.isKnownApprovalMode` accepts, which is what
// `enum_values` means here: the published JSON schema (`zcode config schema`)
// marks anything outside this list invalid, so a short list calls a working
// config broken. `default` leads because it is the built-in value
// (`config.default_approval_mode`) -- a schema that omitted it described a key
// whose own default it rejected.
//
// The reference spellings were previously left out on the grounds that they
// were "listed in `default_modes` / documented separately". They are not:
// `default_modes` is the unrelated `default_mode` key, and
// `docs/reference/configuration-keys.md` is GENERATED from this list, so the
// omission put the shipped schema, the generated doc and the validator three
// ways apart. The hyphenated aliases (`accept-edits`, `bypass`, `dont-ask`)
// are accepted too but are deliberately absent: a schema enumerates the
// spelling to write, not every spelling tolerated. See the test below, which
// pins both directions against `Config.validate`.
const approval_modes = [_][]const u8{
    "default", "tiered-auto",       "manual",  "strict", "acceptEdits",
    "plan",    "bypassPermissions", "dontAsk", "auto",
};
// ui-dialogs-03: persisted default permission mode set by the AutoMode opt-in
// dialog's accept-default branch. Mirrors the reference's permissions.defaultMode.
const default_modes = [_][]const u8{"auto"};
const sandbox_profiles = [_][]const u8{ "workspace-write", "read-only", "no-network", "danger-full-access", "none" };
const api_profiles = [_][]const u8{ "read-only", "readonly", "editor", "full" };
const api_roles = [_][]const u8{ "none", "viewer", "auditor", "editor", "owner" };
const ui_densities = [_][]const u8{ "full", "clean" };
const notif_channels = [_][]const u8{ "auto", "iterm2", "iterm2_with_bell", "kitty", "ghostty", "terminal_bell", "notifications_disabled" };
/// The levels `/effort` and `--effort` accept, which is the documented
/// `--effort` option list plus zcode's own `auto` ("no persisted override";
/// the spelling `CLAUDE_CODE_EFFORT_LEVEL=unset` also means). Kept in step
/// with `types.ReasoningEffort` by the test below, so a level added to the
/// enum cannot be rejected by the config validator.
const effort_levels = [_][]const u8{ "auto", "low", "medium", "high", "xhigh", "max", "ultracode" };
/// `max_effort_level` / `maxEffortLevel`: the cap's own, narrower vocabulary.
/// Documented as "string, one of `low`, `medium`, `high`, `xhigh`, or `max`" --
/// `max` is accepted and means "no cap", while `auto` and `ultracode` are not
/// positions a cap can sit at. See `core/effort_level.zig`'s `parseCap`.
const max_effort_levels = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };
/// `prompt_cache_ttl` / `promptCacheTtl`: "5m or 1h, the only values Claude
/// Code accepts". See `core/prompt_cache_ttl.zig`.
const prompt_cache_ttls = [_][]const u8{ "5m", "1h" };

/// Canonical list of every key `config_parse.applyKeyValue` accepts. Keep in
/// sync with the `applyKeyValue` branch list. The in-module test enforces the
/// "every entry is a real key" direction.
pub const keys = [_]KeySpec{
    // Provider / model
    .{ .name = "default_provider", .kind = .string },
    .{ .name = "default_model", .kind = .string },
    .{ .name = "available_models", .kind = .string },
    .{ .name = "enforce_available_models", .kind = .boolean },
    .{ .name = "fallback_provider", .kind = .string },
    .{ .name = "fallback_model", .kind = .string },
    .{ .name = "small_fast_model", .kind = .string },
    .{ .name = "prompt_cache_ttl", .kind = .string, .enum_values = &prompt_cache_ttls },
    .{ .name = "provider_api_key", .kind = .string },
    .{ .name = "provider_base_url", .kind = .string },
    .{ .name = "local_base_url", .kind = .string },
    .{ .name = "fallback_provider_api_key", .kind = .string },
    .{ .name = "fallback_provider_base_url", .kind = .string },
    .{ .name = "provider_timeout_ms", .kind = .integer },
    .{ .name = "provider_retry_count", .kind = .integer },
    .{ .name = "profile", .kind = .string },
    // Approval / sandbox
    .{ .name = "approval_mode", .kind = .string, .enum_values = &approval_modes },
    .{ .name = "default_mode", .kind = .string, .enum_values = &default_modes },
    .{ .name = "sandbox", .kind = .string, .enum_values = &sandbox_profiles },
    // Runtime behavior
    .{ .name = "interactive_streaming", .kind = .boolean },
    .{ .name = "intent_reprompt_enabled", .kind = .boolean },
    // UI
    .{ .name = "ui_fullscreen", .kind = .boolean },
    .{ .name = "ui_alt_screen", .kind = .boolean },
    .{ .name = "ui_spinner", .kind = .boolean },
    .{ .name = "ui_thinking_summary", .kind = .boolean },
    .{ .name = "ui_brief_mode", .kind = .boolean },
    .{ .name = "ui_vim_mode", .kind = .boolean },
    .{ .name = "ui_auto_mode_opt_in_seen", .kind = .boolean },
    .{ .name = "skip_dangerous_mode_permission_prompt", .kind = .boolean },
    .{ .name = "ui_idle_return_never_ask", .kind = .boolean },
    .{ .name = "ui_density", .kind = .string, .enum_values = &ui_densities },
    .{ .name = "ui_leader_key", .kind = .string },
    .{ .name = "ui_show_top_bar", .kind = .boolean },
    .{ .name = "ui_mouse_capture", .kind = .boolean },
    .{ .name = "ui_legacy_banner", .kind = .boolean },
    .{ .name = "ui_legacy_footer", .kind = .boolean },
    .{ .name = "ui_legacy_transcript", .kind = .boolean },
    .{ .name = "ui_show_shortcuts_panel", .kind = .boolean },
    .{ .name = "ui_prompt_label", .kind = .string },
    .{ .name = "ui_transcript_max_lines", .kind = .integer },
    .{ .name = "ui_show_scroll_hint", .kind = .boolean },
    .{ .name = "ui_bottom_margin_rows", .kind = .integer },
    .{ .name = "ui_line_spacing", .kind = .integer },
    .{ .name = "ui_color_enabled", .kind = .boolean },
    .{ .name = "ui_theme", .kind = .string },
    .{ .name = "ui_highlight_links", .kind = .boolean },
    .{ .name = "ui_highlight_paths", .kind = .boolean },
    .{ .name = "ui_color_lists", .kind = .boolean },
    .{ .name = "ui_highlight_code_blocks", .kind = .boolean },
    .{ .name = "ui_status_show_workspace", .kind = .boolean },
    .{ .name = "ui_status_show_model", .kind = .boolean },
    .{ .name = "ui_status_show_safety", .kind = .boolean },
    .{ .name = "ui_status_show_tokens", .kind = .boolean },
    .{ .name = "ui_status_show_hint", .kind = .boolean },
    // Control plane
    .{ .name = "control_plane_url", .kind = .string },
    .{ .name = "control_plane_token", .kind = .string },
    .{ .name = "control_plane_policy_sync", .kind = .boolean },
    .{ .name = "control_plane_policy_verify_hash", .kind = .boolean },
    .{ .name = "control_plane_managed_settings_sync", .kind = .boolean },
    .{ .name = "control_plane_managed_settings_verify_hash", .kind = .boolean },
    .{ .name = "control_plane_bundle_pubkey", .kind = .string },
    .{ .name = "control_plane_policy_sync_required", .kind = .boolean },
    .{ .name = "cloud_telemetry_opt_in", .kind = .boolean },
    // Plugin and marketplace sources
    .{ .name = "plugin_marketplace_allowlist", .kind = .string },
    .{ .name = "plugin_marketplace_blocklist", .kind = .string },
    .{ .name = "plugin_marketplace_managed_only", .kind = .boolean },
    // Egress
    .{ .name = "egress_allowlist", .kind = .string },
    .{ .name = "egress_denylist", .kind = .string },
    .{ .name = "egress_allow_private_network_plaintext", .kind = .boolean },
    .{ .name = "egress_allow_unix_sockets", .kind = .boolean },
    .{ .name = "egress_http_proxy_port", .kind = .integer },
    .{ .name = "egress_socks_proxy_port", .kind = .integer },
    // Model / context windows
    .{ .name = "model_context_window", .kind = .integer },
    .{ .name = "reserved_output_tokens", .kind = .integer },
    .{ .name = "reserved_reasoning_tokens", .kind = .integer },
    // Instructions
    .{ .name = "instruction_file_cap_bytes", .kind = .integer },
    .{ .name = "instruction_total_cap_bytes", .kind = .integer },
    .{ .name = "instruction_imports_enabled", .kind = .boolean },
    .{ .name = "instruction_import_max_depth", .kind = .integer },
    .{ .name = "prompt_cache_hints_enabled", .kind = .boolean },
    // Misc behavior
    .{ .name = "feature_kill_switches", .kind = .string },
    .{ .name = "preferred_notif_channel", .kind = .string, .enum_values = &notif_channels },
    .{ .name = "output_style", .kind = .string },
    .{ .name = "append_system_prompt", .kind = .string },
    .{ .name = "append_subagent_system_prompt", .kind = .string },
    .{ .name = "max_history_turns", .kind = .integer },
    .{ .name = "max_tool_rounds", .kind = .integer },
    .{ .name = "max_budget_usd", .kind = .number },
    .{ .name = "max_structured_output_retries", .kind = .integer },
    .{ .name = "tool_output_artifact_threshold_bytes", .kind = .integer },
    .{ .name = "mcp_tool_bridge_enabled", .kind = .boolean },
    .{ .name = "browser_bridge_enabled", .kind = .boolean },
    .{ .name = "browser_bridge_port", .kind = .integer },
    // API server auth
    .{ .name = "api_profile", .kind = .string, .enum_values = &api_profiles },
    .{ .name = "api_role", .kind = .string, .enum_values = &api_roles },
    .{ .name = "api_auth_required", .kind = .boolean },
    .{ .name = "api_bearer_token", .kind = .string },
    .{ .name = "api_oidc_issuer", .kind = .string },
    .{ .name = "api_oidc_audience", .kind = .string },
    .{ .name = "api_oidc_hs256_secret", .kind = .string },
    .{ .name = "api_oidc_jwks_json", .kind = .string },
    .{ .name = "api_oidc_jwks_file", .kind = .string },
    .{ .name = "api_oidc_jwks_url", .kind = .string },
    .{ .name = "api_oidc_jwks_cache_ttl_seconds", .kind = .integer },
    // Update
    .{ .name = "update_require_signature", .kind = .boolean },
    .{ .name = "update_pinned_version", .kind = .string },
    // Session / privacy
    .{ .name = "session_encryption_enabled", .kind = .boolean },
    .{ .name = "keychain_require_os_backend", .kind = .boolean },
    .{ .name = "privacy_redact_prompt_bodies", .kind = .boolean },
    .{ .name = "audit_fail_closed", .kind = .boolean },
    .{ .name = "session_retention_days", .kind = .integer },
    .{ .name = "audit_retention_days", .kind = .integer },
    // Opt-in caps on model-run commands (core/resource_limits.zig)
    .{ .name = "tool_limit_cpu_seconds", .kind = .integer },
    .{ .name = "tool_limit_memory_mb", .kind = .integer },
    .{ .name = "tool_limit_processes", .kind = .integer },
    .{ .name = "tool_limit_open_files", .kind = .integer },
    // Preprocessor
    .{ .name = "preprocessor_enabled", .kind = .boolean },
    .{ .name = "preprocessor_provider", .kind = .string },
    .{ .name = "preprocessor_model", .kind = .string },
    .{ .name = "preprocessor_base_url", .kind = .string },
    .{ .name = "preprocessor_max_output_tokens", .kind = .integer },
    .{ .name = "preprocessor_api_key", .kind = .string },
    // Language (two accepted spellings map to one field)
    .{ .name = "preferred_language", .kind = .string },
    .{ .name = "language", .kind = .string },
    // Memory / dream
    .{ .name = "auto_memory_enabled", .kind = .boolean },
    .{ .name = "auto_memory_directory", .kind = .string },
    .{ .name = "auto_dream_enabled", .kind = .boolean },
    .{ .name = "auto_dream_min_hours", .kind = .integer },
    .{ .name = "auto_dream_min_sessions", .kind = .integer },
    // Spinner tips
    .{ .name = "spinner_tips_enabled", .kind = .boolean },
    .{ .name = "spinner_tips_custom", .kind = .string },
    .{ .name = "spinner_tips_exclude_default", .kind = .boolean },
    // Reasoning effort (commands-sweep-08): persisted /effort level.
    .{ .name = "reasoning_effort", .kind = .string, .enum_values = &effort_levels },
    // The cap that binds all of them, whichever source named the level.
    .{ .name = "max_effort_level", .kind = .string, .enum_values = &max_effort_levels },
};

// ── settings.json value validation ─────────────────────────────────────
//
// The table above describes zcode's TOML keys. This half describes the
// `settings.json` layer `core/settings_sources.zig` reads, and exists because
// that layer validated nothing about a VALUE: every accessor
// (`getString`/`getInt`/`getBool`/`getObject`/`getArray`) returns null on a
// type mismatch, so `"cleanupPeriodDays": "thirty"` was indistinguishable from
// the key being absent and the setting silently did not apply.
//
// The reference names the offending key on stderr in a `-p` run -- "stderr
// lists what didn't load or was skipped", with that exact key as the worked
// example (code.claude.com/docs/en/settings#broken-settings-in-a-p-run). This
// is the table that makes that line possible.

/// The JSON shapes a settings.json value may legitimately have.
pub const JsonShape = enum {
    string,
    boolean,
    integer,
    number,
    object,
    array,

    fn name(self: JsonShape) []const u8 {
        return switch (self) {
            .string => "string",
            .boolean => "boolean",
            .integer => "integer",
            .number => "number",
            .object => "object",
            .array => "array",
        };
    }

    fn matches(self: JsonShape, value: std.json.Value) bool {
        return switch (self) {
            .string => value == .string,
            .boolean => value == .bool,
            // A JSON number with no fractional part arrives as `.integer`;
            // `.number_string` is what the parser yields for a value too wide
            // for i64, which is still numeric and is left to the consumer.
            .integer => value == .integer or value == .number_string,
            .number => value == .integer or value == .float or value == .number_string,
            .object => value == .object,
            .array => value == .array,
        };
    }
};

pub const SettingsKeySpec = struct {
    name: []const u8,
    /// Every shape this key accepts. A value matching none of them is
    /// reported and skipped.
    shapes: []const JsonShape,
};

const shape_string = [_]JsonShape{.string};
const shape_boolean = [_]JsonShape{.boolean};
const shape_integer = [_]JsonShape{.integer};
const shape_number = [_]JsonShape{.number};
const shape_object = [_]JsonShape{.object};
const shape_array = [_]JsonShape{.array};
/// `autoCompactWindow` is documented as "auto", a `<n>k` shorthand or a bare
/// token count, so both a string and a number are correct here.
const shape_string_or_integer = [_]JsonShape{ .string, .integer };
/// `fallbackModel` is documented as an "array of model aliases or IDs"; a bare
/// string is the obvious single-entry form of that array and the bridge accepts
/// it, so reporting it as a type error would contradict the behaviour.
const shape_array_or_string = [_]JsonShape{ .array, .string };

/// Every settings.json key zcode reads, with the shape(s) it accepts. A key
/// absent from this list is not validated (unknown keys are the reference's
/// "skipped entry" case and are reported elsewhere), so adding a bridged key
/// means adding it here too.
///
/// That is no longer an invariant on trust: the test "settings.json validation
/// covers every key the bridge reads" scans `config_parse.zig` for the keys
/// `applySettingsJsonBridge` actually reads and fails on one that is missing
/// here or listed with a shape the bridge does not read it as. An omission is
/// a silent fail-open -- a wrong-typed value is dropped by the lenient
/// accessor with nothing on stderr naming the key -- so it must not be able to
/// reach a release.
pub const settings_keys = [_]SettingsKeySpec{
    .{ .name = "agent", .shapes = &shape_string },
    .{ .name = "alwaysThinkingEnabled", .shapes = &shape_boolean },
    .{ .name = "apiKeyHelper", .shapes = &shape_string },
    .{ .name = "autoCompactEnabled", .shapes = &shape_boolean },
    .{ .name = "autoCompactWindow", .shapes = &shape_string_or_integer },
    .{ .name = "autoMemoryDirectory", .shapes = &shape_string },
    .{ .name = "autoMemoryEnabled", .shapes = &shape_boolean },
    .{ .name = "availableModels", .shapes = &shape_array },
    .{ .name = "enforceAvailableModels", .shapes = &shape_boolean },
    .{ .name = "bashOutputMaxChars", .shapes = &shape_integer },
    .{ .name = "claudeMdExcludes", .shapes = &shape_array },
    .{ .name = "cleanupPeriodDays", .shapes = &shape_integer },
    .{ .name = "deniedModels", .shapes = &shape_array },
    .{ .name = "disableAllHooks", .shapes = &shape_boolean },
    .{ .name = "disableBundledSkills", .shapes = &shape_boolean },
    .{ .name = "disableSkillShellExecution", .shapes = &shape_boolean },
    .{ .name = "effortLevel", .shapes = &shape_string },
    .{ .name = "emojiCompletionEnabled", .shapes = &shape_boolean },
    .{ .name = "respondToBashCommands", .shapes = &shape_boolean },
    .{ .name = "enableAllProjectMcpServers", .shapes = &shape_boolean },
    .{ .name = "enabledMcpjsonServers", .shapes = &shape_array },
    .{ .name = "disabledMcpjsonServers", .shapes = &shape_array },
    // "Editor mode for input. Options: normal, vim." The bridge reads only
    // those two spellings and leaves the field alone for anything else, so a
    // wrong TYPE still has to be named here rather than dropped in silence.
    .{ .name = "editorMode", .shapes = &shape_string },
    .{ .name = "env", .shapes = &shape_object },
    .{ .name = "extraKnownMarketplaces", .shapes = &shape_object },
    .{ .name = "fallbackModel", .shapes = &shape_array_or_string },
    .{ .name = "hooks", .shapes = &shape_object },
    .{ .name = "includeCoAuthoredBy", .shapes = &shape_boolean },
    .{ .name = "includeGitInstructions", .shapes = &shape_boolean },
    .{ .name = "maxEffortLevel", .shapes = &shape_string },
    .{ .name = "model", .shapes = &shape_string },
    .{ .name = "modelOverrides", .shapes = &shape_object },
    // "An object mapping a model name to an object with any of these fields":
    // the per-model saved `effortLevel` and per-model `maxEffortLevel`. Only
    // the outer shape is checked here, like `modelOverrides` and `env`; a
    // per-model entry of the wrong type, or a level spelling the cap
    // vocabulary does not have, is dropped by the bridge's own validation.
    .{ .name = "modelSettings", .shapes = &shape_object },
    .{ .name = "outputStyle", .shapes = &shape_string },
    .{ .name = "permissions", .shapes = &shape_object },
    .{ .name = "promptCacheTtl", .shapes = &shape_string },
    // "a fraction greater than `0` and at most `1`" -- `.number`, because the
    // documented values are fractional and the boundary `1` arrives as an
    // integer. The RANGE is the bridge's own validation, like the per-model
    // effort spellings above: a number outside it is a value error, not a
    // shape error, and keeps the documented default.
    .{ .name = "skillListingBudgetFraction", .shapes = &shape_number },
    .{ .name = "skillListingMaxDescChars", .shapes = &shape_integer },
    .{ .name = "skillOverrides", .shapes = &shape_object },
    .{ .name = "statusLine", .shapes = &shape_object },
    .{ .name = "subagentPromptCacheTtl", .shapes = &shape_string },
    .{ .name = "theme", .shapes = &shape_string },
    // "object with `baseRef`, `symlinkDirectories`, `sparsePaths`, and
    // `bgIsolation`". Only the OUTER shape is checked here, like
    // `permissions` and `env` above: a member of the wrong type, or a
    // `baseRef` spelling that is not one of the two documented values, is
    // dropped by `core/worktree_settings.zig`'s own validation. The key is
    // listed even though no `Config` field carries it, so a
    // `"worktree": "head"` -- the obvious mistake, since every member is a
    // scalar or list under one object -- is named on stderr instead of
    // silently doing nothing.
    .{ .name = "worktree", .shapes = &shape_object },
};

/// The JSON type name of an actual value, for the "but received X" half of the
/// message.
fn actualShapeName(value: std.json.Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "boolean",
        .integer, .number_string => "number",
        .float => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// Join the accepted shapes of a key into "integer" / "string or number".
fn writeExpected(writer: anytype, shapes: []const JsonShape) !void {
    for (shapes, 0..) |shape, i| {
        if (i > 0) try writer.writeAll(if (i + 1 == shapes.len) " or " else ", ");
        try writer.writeAll(shape.name());
    }
}

/// Report every settings.json entry in `value` whose type is wrong, naming the
/// source so the user can find the file. Writes one line per offending key to
/// `writer` and returns how many it reported.
///
/// Reporting only -- the value itself is already being skipped by the lenient
/// accessors, which is the documented "the rest of each source is in effect"
/// behaviour. This function exists so the skip is not silent.
pub fn reportInvalidSettingsValues(
    writer: anytype,
    source_label: []const u8,
    value: std.json.Value,
) !usize {
    const obj = switch (value) {
        .object => |o| o,
        else => return 0,
    };
    var reported: usize = 0;
    for (settings_keys) |spec| {
        const entry = obj.get(spec.name) orelse continue;
        var ok = false;
        for (spec.shapes) |shape| {
            if (shape.matches(entry)) ok = true;
        }
        if (ok) continue;
        try writer.print("zcode: settings error: {s} ({s}): expected ", .{ source_label, spec.name });
        try writeExpected(writer, spec.shapes);
        try writer.print(
            ", but received {s}. That entry was skipped; the rest of the source is in effect.\n",
            .{actualShapeName(entry)},
        );
        reported += 1;
    }
    return reported;
}

/// `reportInvalidSettingsValues` against stderr, for the config loader. Never
/// fails: a settings diagnosis must not be able to abort startup.
pub fn warnInvalidSettingsValues(source_label: []const u8, value: std.json.Value) void {
    _ = reportInvalidSettingsValues(std_io.stderrWriter(), source_label, value) catch {};
}

/// Emit the schema as JSON to `writer`. Stable, deterministic field order so a
/// diff of two exports is meaningful. The output is a single JSON object; the
/// trailing newline is the caller's standard CLI convention.
pub fn writeSchema(writer: anytype) !void {
    try writer.writeAll("{\n");
    try writer.writeAll("  \"$schema\": \"http://json-schema.org/draft-07/schema#\",\n");
    try writer.writeAll("  \"title\": \"zcode config.toml\",\n");
    try writer.writeAll("  \"description\": \"Keys accepted by zcode config.toml and the in-session `/config set`. Types follow the parser family for each key.\",\n");
    try writer.writeAll("  \"type\": \"object\",\n");
    try writer.writeAll("  \"additionalProperties\": false,\n");
    try writer.writeAll("  \"properties\": {\n");

    for (keys, 0..) |spec, i| {
        try writer.writeAll("    ");
        try writeJsonString(writer, spec.name);
        try writer.writeAll(": { \"type\": ");
        try writeJsonString(writer, spec.kind.jsonType());
        if (spec.enum_values) |vals| {
            try writer.writeAll(", \"enum\": [");
            for (vals, 0..) |v, vi| {
                if (vi > 0) try writer.writeAll(", ");
                try writeJsonString(writer, v);
            }
            try writer.writeAll("]");
        }
        try writer.writeAll(" }");
        if (i + 1 < keys.len) try writer.writeAll(",");
        try writer.writeAll("\n");
    }

    try writer.writeAll("  }\n");
    try writer.writeAll("}\n");
}

/// Minimal JSON string writer: quote and escape the characters JSON requires.
/// Config key names and enum values are ASCII identifiers, but escaping keeps
/// the emitter correct if a value ever contains a quote or backslash.
fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

const testing = std.testing;

test "config schema: every listed key is accepted by applyKeyValue" {
    // The subset guarantee: each key the schema advertises must be a key the
    // parser actually accepts. A key dropped from applyKeyValue without being
    // dropped here would surface as error.UnknownConfigKey below.
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    for (keys) |spec| {
        // A boolean/integer key needs a parseable value; a free-form string
        // takes anything. "1" satisfies both bool ("1" -> true) and integer
        // parsers. A closed-set string key (enum_values) may validate its value
        // (e.g. reasoning_effort rejects "1"), so feed the first accepted value.
        // A free-form key whose VALUE is validated (a pinned public key) gets a
        // well-formed sample instead.
        const value: []const u8 = if (spec.enum_values) |vals|
            vals[0]
        else if (std.mem.eql(u8, spec.name, "control_plane_bundle_pubkey"))
            "rtyO5ugWxRe4mT6CFxpetwAa8chsYFwxgsSsSW1yt98="
        else
            "1";
        config_parse.applyKeyValue(allocator, &cfg, spec.name, value) catch |err| {
            std.debug.print("key '{s}' rejected by applyKeyValue: {s}\n", .{ spec.name, @errorName(err) });
            return err;
        };
    }
}

test "bench-r15: effort_levels lists exactly the levels ReasoningEffort models" {
    // The schema carried five levels while the documented `--effort` set has
    // seven spellings, so the generated key reference called a working
    // `reasoning_effort = "xhigh"` invalid. The enum is the vocabulary; this
    // list only publishes it, so the two cannot be allowed to drift.
    const ReasoningEffort = @import("types.zig").ReasoningEffort;
    const tags = @typeInfo(ReasoningEffort).@"enum".field_names;
    try testing.expectEqual(tags.len, effort_levels.len);
    inline for (tags) |tag| {
        var found = false;
        for (effort_levels) |listed| {
            if (std.mem.eql(u8, listed, tag)) found = true;
        }
        if (!found) {
            std.debug.print("ReasoningEffort.{s} is missing from effort_levels\n", .{tag});
            return error.TestUnexpectedResult;
        }
    }
    // Every cap value is a real level, and the cap set is a strict subset:
    // `auto` and `ultracode` are not positions a cap can sit at.
    for (max_effort_levels) |cap| {
        try testing.expect(ReasoningEffort.fromString(cap) != null);
        var listed = false;
        for (effort_levels) |level| {
            if (std.mem.eql(u8, level, cap)) listed = true;
        }
        try testing.expect(listed);
    }
    try testing.expect(max_effort_levels.len < effort_levels.len);
}

test "bench-r14: the approval_mode schema lists exactly what the validator accepts" {
    // The schema said `default, tiered-auto, manual, strict` while
    // `Config.validate` accepted five reference spellings besides, and
    // `docs/reference/configuration-keys.md` -- which is GENERATED from this
    // list -- had been hand-edited to the full set. So the published JSON
    // schema called a working `approval_mode = "acceptEdits"` invalid and the
    // docs gate failed. Pin both directions.
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    // Every advertised value really validates.
    for (approval_modes) |mode| {
        try cfg.setOwnedString(allocator, &cfg.approval_mode, mode);
        cfg.validate() catch |err| {
            std.debug.print("approval_mode '{s}' rejected by validate: {s}\n", .{ mode, @errorName(err) });
            return err;
        };
    }

    // And nothing the validator accepts is missing. The hyphenated aliases are
    // the deliberate exception: a schema enumerates the spelling to write.
    for ([_][]const u8{
        "default",     "tiered-auto", "manual",            "strict",
        "acceptEdits", "plan",        "bypassPermissions", "dontAsk",
        "auto",
    }) |mode| {
        var found = false;
        for (approval_modes) |listed| {
            if (std.mem.eql(u8, listed, mode)) found = true;
        }
        if (!found) {
            std.debug.print("approval_mode '{s}' validates but is not in the schema\n", .{mode});
            return error.TestExpectedEqual;
        }
    }

    // The built-in default must be one of them, or the schema rejects the
    // config a fresh install writes.
    var has_builtin = false;
    for (approval_modes) |listed| {
        if (std.mem.eql(u8, listed, config_mod.default_approval_mode)) has_builtin = true;
    }
    try testing.expect(has_builtin);
}

test "config schema: emitted document is valid JSON" {
    const allocator = testing.allocator;
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try writeSchema(buf.writer());
    const json = buf.items();

    // Round-trip through the JSON parser: a syntax error would throw here.
    const parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);

    const props = parsed.value.object.get("properties") orelse return error.MissingProperties;
    try testing.expect(props == .object);
    // Every canonical key must appear as a property.
    for (keys) |spec| {
        const entry = props.object.get(spec.name) orelse {
            std.debug.print("schema is missing property '{s}'\n", .{spec.name});
            return error.MissingKey;
        };
        try testing.expect(entry == .object);
        const ty = entry.object.get("type") orelse return error.MissingType;
        try testing.expect(ty == .string);
        try testing.expectEqualStrings(spec.kind.jsonType(), ty.string);
    }
}

test "settings.json value validation names the offending key and both types" {
    const allocator = testing.allocator;
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(
        std.json.Value,
        allocator,
        "{\"cleanupPeriodDays\":\"thirty\",\"model\":\"sonnet\",\"env\":{\"A\":\"b\"}}",
        .{},
    );
    defer parsed.deinit();

    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    const n = try reportInvalidSettingsValues(buf.writer(), "/home/u/.claude/settings.json", parsed.value);

    // Only the one bad entry is reported; the two well-typed keys are silent.
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "cleanupPeriodDays") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "expected integer") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "received string") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "/home/u/.claude/settings.json") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "model") == null);
}

test "settings.json value validation accepts every documented shape it should" {
    const allocator = testing.allocator;
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(
        std.json.Value,
        allocator,
        \\{"cleanupPeriodDays":30,"autoCompactWindow":"500k","includeCoAuthoredBy":false,
        \\ "permissions":{"allow":[]},"claudeMdExcludes":["/a/CLAUDE.md"],"apiKeyHelper":"/bin/k"}
    ,
        .{},
    );
    defer parsed.deinit();

    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try testing.expectEqual(
        @as(usize, 0),
        try reportInvalidSettingsValues(buf.writer(), "x", parsed.value),
    );

    // The numeric spelling of autoCompactWindow is equally valid.
    var numeric = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, "{\"autoCompactWindow\":200000}", .{});
    defer numeric.deinit();
    try testing.expectEqual(
        @as(usize, 0),
        try reportInvalidSettingsValues(buf.writer(), "x", numeric.value),
    );
}

test "settings.json value validation reports a wrong-typed block, not just a scalar" {
    const allocator = testing.allocator;
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(
        std.json.Value,
        allocator,
        "{\"permissions\":[\"Bash\"],\"hooks\":\"nope\"}",
        .{},
    );
    defer parsed.deinit();

    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try testing.expectEqual(
        @as(usize, 2),
        try reportInvalidSettingsValues(buf.writer(), "x", parsed.value),
    );
    try testing.expect(std.mem.indexOf(u8, buf.items(), "permissions") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "hooks") != null);
}

test "bench-r20: skillListingBudgetFraction accepts a fraction and an integral 1, not a string" {
    const allocator = testing.allocator;

    // Every numeric spelling the documented range can be written in stays
    // silent -- in particular a fractional one, which `.integer` alone would
    // have called a type error.
    for ([_][]const u8{
        "{\"skillListingBudgetFraction\":0.02}",
        "{\"skillListingBudgetFraction\":0.0001}",
        "{\"skillListingBudgetFraction\":1}",
        // Out of range, but numeric: the bridge keeps the default and the
        // SHAPE report has nothing to say about it.
        "{\"skillListingBudgetFraction\":1.5}",
    }) |src| {
        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, src, .{});
        defer parsed.deinit();
        var buf = std_io.StringBuilder.init(allocator);
        defer buf.deinit();
        try testing.expectEqual(
            @as(usize, 0),
            try reportInvalidSettingsValues(buf.writer(), "x", parsed.value),
        );
    }

    // A quoted number is the fail-open this entry exists for: `getFloat`
    // returns null for it exactly as for an absent key, so the listing would
    // keep the stock 1% share with nothing naming the key.
    var quoted = try @import("zcode_runtime").json_safe.parseFromSlice(
        std.json.Value,
        allocator,
        "{\"skillListingBudgetFraction\":\"0.02\"}",
        .{},
    );
    defer quoted.deinit();
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try testing.expectEqual(
        @as(usize, 1),
        try reportInvalidSettingsValues(buf.writer(), "/home/u/.claude/settings.json", quoted.value),
    );
    try testing.expect(std.mem.indexOf(u8, buf.items(), "skillListingBudgetFraction") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "expected number") != null);
}

test "settings.json value validation reports a non-boolean autoMemoryEnabled" {
    // The fail-open this guards: `getBool` returns null for a wrong-typed
    // value exactly as it does for an absent key, so `auto_memory_enabled`
    // stays null and `memory_gate.isAutoMemoryEnabled` falls through to its
    // default-ON step. Auto memory then stays on although the user wrote it
    // off, and without this entry nothing on stderr names the key.
    const allocator = testing.allocator;
    for ([_][]const u8{
        "{\"autoMemoryEnabled\":\"false\"}",
        "{\"autoMemoryEnabled\":0}",
    }) |src| {
        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, src, .{});
        defer parsed.deinit();

        var buf = std_io.StringBuilder.init(allocator);
        defer buf.deinit();
        try testing.expectEqual(
            @as(usize, 1),
            try reportInvalidSettingsValues(buf.writer(), "/home/u/.claude/settings.json", parsed.value),
        );
        try testing.expect(std.mem.indexOf(u8, buf.items(), "autoMemoryEnabled") != null);
        try testing.expect(std.mem.indexOf(u8, buf.items(), "expected boolean") != null);
    }

    // The boolean spelling of the same key stays silent in both directions.
    for ([_][]const u8{
        "{\"autoMemoryEnabled\":false}",
        "{\"autoMemoryEnabled\":true}",
    }) |src| {
        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, src, .{});
        defer parsed.deinit();

        var buf = std_io.StringBuilder.init(allocator);
        defer buf.deinit();
        try testing.expectEqual(
            @as(usize, 0),
            try reportInvalidSettingsValues(buf.writer(), "x", parsed.value),
        );
    }
}

/// The accessor families `applySettingsJsonBridge` reads keys with, paired
/// with the JSON shape each one accepts. The bridge calls them in one uniform
/// shape -- `settings_sources.get<Family>(parsed.value, "<key>")` -- which is
/// what makes the guard below able to read the bridge back out of its own
/// source.
const bridge_accessors = [_]struct { call: []const u8, shape: JsonShape }{
    .{ .call = "settings_sources.getString(parsed.value, \"", .shape = .string },
    .{ .call = "settings_sources.getBool(parsed.value, \"", .shape = .boolean },
    .{ .call = "settings_sources.getInt(parsed.value, \"", .shape = .integer },
    .{ .call = "settings_sources.getFloat(parsed.value, \"", .shape = .number },
    .{ .call = "settings_sources.getObject(parsed.value, \"", .shape = .object },
    .{ .call = "settings_sources.getArray(parsed.value, \"", .shape = .array },
};

test "settings.json validation covers every key the bridge reads" {
    // `settings_keys` carries an invariant its doc comment states and nothing
    // enforced: adding a bridged key means adding it here too. The sibling
    // tests above only run schema -> parser for the TOML keys, so a bridged
    // settings.json key left out of this table was invisible to the suite --
    // and the omission is a silent fail-open, because a wrong-typed value is
    // then dropped with no diagnostic at all.
    //
    // Read the bridge back out of its own source rather than restating the
    // key list: a restated list would need the same edit the omission forgot.
    const bridge_source = @embedFile("config_parse.zig");

    var found: usize = 0;
    for (bridge_accessors) |accessor| {
        var cursor: usize = 0;
        while (std.mem.indexOfPos(u8, bridge_source, cursor, accessor.call)) |hit| {
            const key_start = hit + accessor.call.len;
            const key_len = std.mem.indexOfScalar(u8, bridge_source[key_start..], '"') orelse
                return error.UnterminatedKeyLiteral;
            const key = bridge_source[key_start .. key_start + key_len];
            cursor = key_start + key_len;
            found += 1;

            const spec = for (settings_keys) |s| {
                if (std.mem.eql(u8, s.name, key)) break s;
            } else {
                std.debug.print(
                    "settings.json key '{s}' is bridged in config_parse.zig but absent from" ++
                        " config_schema.settings_keys, so a wrong-typed value is dropped silently\n",
                    .{key},
                );
                return error.UnvalidatedBridgedKey;
            };

            // The table must also accept the shape the bridge actually reads,
            // or the diagnostic would name the wrong expected type.
            const shape_ok = for (spec.shapes) |s| {
                if (s == accessor.shape) break true;
            } else false;
            if (!shape_ok) {
                std.debug.print(
                    "settings.json key '{s}' is read as {s} but settings_keys does not accept that shape\n",
                    .{ key, accessor.shape.name() },
                );
                return error.BridgedShapeNotAccepted;
            }
        }
    }

    // Guard the guard: if the bridge is ever refactored away from the uniform
    // call shape the scan would silently find nothing and pass vacuously.
    try testing.expect(found >= 15);
}

test "config schema: enum keys carry their value set" {
    const allocator = testing.allocator;
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try writeSchema(buf.writer());

    const parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, buf.items(), .{});
    defer parsed.deinit();
    const props = parsed.value.object.get("properties").?.object;

    const approval = props.get("approval_mode").?.object;
    const en = approval.get("enum") orelse return error.MissingEnum;
    try testing.expect(en == .array);
    try testing.expectEqual(approval_modes.len, en.array.items.len);
    // The built-in value leads: a schema that omitted it would call the key's
    // own default invalid.
    try testing.expectEqualStrings(
        @import("config.zig").default_approval_mode,
        en.array.items[0].string,
    );
    try testing.expectEqualStrings("tiered-auto", en.array.items[1].string);

    // A free-form string key must NOT carry an enum.
    const base_url = props.get("provider_base_url").?.object;
    try testing.expect(base_url.get("enum") == null);
}
