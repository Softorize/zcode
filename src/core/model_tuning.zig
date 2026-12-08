const std = @import("std");
const env = @import("env.zig");

/// Env var an operator sets to pick the sampling temperature for model calls
/// that do not name one of their own -- which, until bench-r20, was the whole
/// agent loop silently inheriting `types.ModelRequest`'s 0.2 struct default.
///
/// Registered in `env_registry.zig`. A value outside [0, 2], or one that is
/// not a number, is ignored rather than clamped: a typo should not quietly
/// resample the agent at some other temperature.
pub const temperature_env = "ZCODE_TEMPERATURE";

/// Per-model wire-shape tuning shared across providers. Each provider's
/// `send` / `stream` / `streamLive` path consults `lookup()` and uses
/// the returned profile to override the user's requested values where
/// the upstream API has strict requirements.
///
/// Mirrors Claude Code's per-model behaviour table but expressed as a
/// flat registry so we don't have to scatter `if (model == "X") ...`
/// branches across each provider file. Adding a new model is a single
/// entry in the table at the bottom of this module.
pub const Profile = struct {
    /// Override for `temperature`. `null` means "pass the user's
    /// requested value through unchanged".
    temperature: ?f32 = null,
    /// Whether `temperature` is a hard API requirement rather than a
    /// recommendation.
    ///
    /// bench-r20 split the two because they answer to different authorities. A
    /// REQUIRED value is a constraint of the upstream API -- Moonshot's
    /// thinking models reject anything but their pinned value -- so it outranks
    /// an operator's `ZCODE_TEMPERATURE`, which would otherwise turn a
    /// deliberate override into a 400. A RECOMMENDED value is the model
    /// vendor's suggested sampling setting, which an operator is entitled to
    /// disagree with.
    temperature_is_required: bool = false,
    /// True when the model expects a `thinking.type = disabled` field
    /// in the request body. Currently honored by the openai-compatible
    /// adapter for Moonshot Kimi.
    disable_thinking: bool = false,
    /// True when the model is known to emit `reasoning_content` chunks
    /// (kimi-k2.6, DeepSeek-R1, Qwen3-thinking, kimi-k2-thinking*). The
    /// agent loop already auto-detects this from the response shape;
    /// this flag lets a provider preemptively size its output budget.
    is_reasoning_model: bool = false,
    /// Suggested floor on max_output_tokens. Reasoning models need
    /// headroom for hidden tokens before content tokens flow.
    min_max_output_tokens: ?usize = null,
};

/// Return the tuning profile for `model_name`. Returns an all-defaults
/// profile (effectively a no-op) when the model is not in the table.
pub fn lookup(model_name: []const u8) Profile {
    // Moonshot Kimi family
    if (std.mem.eql(u8, model_name, "kimi-k2.5")) {
        return .{
            .temperature = 0.6,
            .temperature_is_required = true,
            .disable_thinking = true,
        };
    }
    if (std.mem.eql(u8, model_name, "kimi-k2-thinking") or
        std.mem.eql(u8, model_name, "kimi-k2.6") or
        std.mem.eql(u8, model_name, "kimi-k2-thinking-turbo"))
    {
        return .{
            .temperature = 1.0,
            .temperature_is_required = true,
            .is_reasoning_model = true,
            .min_max_output_tokens = 16384,
        };
    }
    // Zhipu/Z.ai GLM family. The vendor's own guidance for agentic and coding
    // use of the GLM-4.5/4.6 line is ~0.6, and an OpenAI-compatible endpoint
    // serving one of these had no entry here at all -- so it got whatever the
    // caller passed, which for the agent loop was `ModelRequest`'s 0.2 struct
    // default. A recommendation, not an API constraint: `ZCODE_TEMPERATURE`
    // still wins over it.
    if (isGlmFamily(model_name)) {
        return .{ .temperature = 0.6 };
    }
    // OpenAI o-series and gpt-5 family accept a `reasoning_effort`
    // field; their tuning is handled in openai.zig's
    // appendReasoningEffortIfNeeded path. Mark them as reasoning
    // models so providers can size their budgets accordingly.
    if (std.mem.startsWith(u8, model_name, "o1") or
        std.mem.startsWith(u8, model_name, "o3") or
        std.mem.startsWith(u8, model_name, "o4") or
        std.mem.startsWith(u8, model_name, "gpt-5"))
    {
        return .{
            .is_reasoning_model = true,
            .min_max_output_tokens = 8192,
        };
    }
    // DeepSeek-R1 family
    if (std.mem.indexOf(u8, model_name, "deepseek-r1") != null or
        std.mem.indexOf(u8, model_name, "DeepSeek-R1") != null)
    {
        return .{
            .is_reasoning_model = true,
            .min_max_output_tokens = 16384,
        };
    }
    return .{};
}

/// Whether `model_name` names a Zhipu/Z.ai GLM model.
///
/// Matched on the `glm-` stem so the vendor's own ids (`glm-4.6`,
/// `glm-4.5-air`), a HuggingFace-style route (`zai-org/GLM-4.6`) and a
/// self-hosted serving name all land on the same profile. Case-insensitive
/// because the id is whatever the endpoint's `/v1/models` happens to spell.
fn isGlmFamily(model_name: []const u8) bool {
    return std.ascii.findIgnoreCase(model_name, "glm-") != null;
}

/// The temperature for a caller that has NO opinion of its own, in precedence
/// order:
///
///   1. a profile value the upstream API *requires* (`temperature_is_required`),
///   2. the operator's `ZCODE_TEMPERATURE`,
///   3. the model vendor's recommended value from the profile,
///   4. the fallback the caller passed.
///
/// bench-r20 made this the single resolver for the agent loop. Before it, the
/// loop never set `temperature` at all, so every main model call shipped
/// `types.ModelRequest`'s 0.2 struct default -- a value nobody chose for the
/// loop, with no way to change it short of a rebuild -- and the per-model
/// registry only reached the one provider that happened to consult it.
///
/// Steps 2 and 3 are the reason this is NOT what a provider adapter calls.
/// They place the operator and the vendor above `requested`, which is only
/// correct where `requested` is a fallback rather than a decision. The agent
/// loop is that call site, and the only one: every other `ModelRequest` in the
/// tree names a temperature on purpose (compaction and the summarizers at 0.0,
/// a session title at 0.3) and must keep it. An adapter that needs the API's
/// hard pin applied to an arbitrary caller's request wants
/// `requiredTemperature`.
pub fn effectiveTemperature(model_name: []const u8, requested: f32) f32 {
    const profile = lookup(model_name);
    if (profile.temperature_is_required) {
        if (profile.temperature) |pinned| return pinned;
    }
    if (operatorTemperature()) |override| return override;
    return profile.temperature orelse requested;
}

/// `requested`, unless the upstream API *requires* some other value for this
/// model -- in which case the required value, because sending `requested`
/// would be a 400 rather than a different sample.
///
/// This is the only override a provider adapter may apply to a request it did
/// not build: it is a constraint of the wire, not a preference. An operator's
/// `ZCODE_TEMPERATURE` and a vendor's recommendation are preferences, and a
/// caller that passed a deliberate value (every internal single-shot caller in
/// this tree does) outranks both. See `effectiveTemperature`.
pub fn requiredTemperature(model_name: []const u8, requested: f32) f32 {
    const profile = lookup(model_name);
    if (!profile.temperature_is_required) return requested;
    return profile.temperature orelse requested;
}

/// `ZCODE_TEMPERATURE` as a usable temperature, or null when it is unset,
/// empty, unparseable or outside [0, 2].
pub fn operatorTemperature() ?f32 {
    const raw = env.getenv(temperature_env) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const value = std.fmt.parseFloat(f32, trimmed) catch return null;
    if (!std.math.isFinite(value) or value < 0 or value > 2) return null;
    return value;
}

/// Effective max_output_tokens: max(user_requested, profile floor).
/// Reasoning models with a `min_max_output_tokens` floor will get
/// raised to that floor when the user's config underprovisions them.
pub fn effectiveMaxOutputTokens(model_name: []const u8, requested: usize) usize {
    const profile = lookup(model_name);
    if (profile.min_max_output_tokens) |floor| {
        return @max(requested, floor);
    }
    return requested;
}

const testing = std.testing;

test "kimi-k2.6 is pinned to temperature 1.0 and flagged as reasoning" {
    const p = lookup("kimi-k2.6");
    try testing.expectEqual(@as(?f32, 1.0), p.temperature);
    try testing.expect(p.is_reasoning_model);
    try testing.expect(p.min_max_output_tokens != null);
}

test "kimi-k2.5 keeps the older thinking-disabled profile" {
    const p = lookup("kimi-k2.5");
    try testing.expectEqual(@as(?f32, 0.6), p.temperature);
    try testing.expect(p.disable_thinking);
}

test "o3-mini is recognized as a reasoning model" {
    const p = lookup("o3-mini");
    try testing.expect(p.is_reasoning_model);
}

test "unknown model returns all-defaults profile" {
    const p = lookup("gpt-4o");
    try testing.expectEqual(@as(?f32, null), p.temperature);
    try testing.expect(!p.is_reasoning_model);
    try testing.expect(!p.disable_thinking);
    try testing.expectEqual(@as(?usize, null), p.min_max_output_tokens);
}

test "effectiveTemperature passes through when no profile override" {
    try testing.expectEqual(@as(f32, 0.7), effectiveTemperature("gpt-4o", 0.7));
}

test "effectiveTemperature applies kimi-k2.6 pin" {
    try testing.expectEqual(@as(f32, 1.0), effectiveTemperature("kimi-k2.6", 0.2));
}

test "effectiveMaxOutputTokens raises kimi-k2.6 floor" {
    try testing.expectEqual(@as(usize, 16384), effectiveMaxOutputTokens("kimi-k2.6", 4096));
}

test "effectiveMaxOutputTokens leaves higher values untouched" {
    try testing.expectEqual(@as(usize, 32768), effectiveMaxOutputTokens("kimi-k2.6", 32768));
}

// --- bench-r20: the temperature nobody chose --------------------------------

test "bench-r20: the GLM family gets its vendor-recommended temperature" {
    // An OpenAI-compatible endpoint serving GLM had no entry here, so it got
    // whatever the caller passed -- and the agent loop passed nothing, i.e.
    // `types.ModelRequest`'s 0.2 struct default.
    try testing.expectEqual(@as(f32, 0.6), effectiveTemperature("glm-4.6", 0.2));
    try testing.expectEqual(@as(f32, 0.6), effectiveTemperature("zai-org/GLM-4.6", 0.2));
    // An id the profile's comment does not enumerate still matches the stem.
    try testing.expectEqual(@as(f32, 0.6), effectiveTemperature("glm-4.5-flash", 0.2));
    // A recommendation, not an API requirement.
    try testing.expect(!lookup("glm-4.6").temperature_is_required);
    // And it does not catch models that merely contain the letters.
    try testing.expectEqual(@as(?f32, null), lookup("gpt-4o").temperature);
    try testing.expectEqual(@as(?f32, null), lookup("algometric").temperature);
}

test "bench-r20: ZCODE_TEMPERATURE overrides a recommendation but not an API pin" {
    defer env.clearOverrides();
    try env.setOverride(temperature_env, "0.9");

    // A model with no profile: the operator's value is the answer.
    try testing.expectEqual(@as(f32, 0.9), effectiveTemperature("gpt-4o", 0.2));
    // A vendor recommendation yields to it.
    try testing.expectEqual(@as(f32, 0.9), effectiveTemperature("glm-4.6", 0.2));
    // An API requirement does not: kimi-k2.6 rejects anything but 1.0, so
    // honouring the override there would turn a preference into a 400.
    try testing.expectEqual(@as(f32, 1.0), effectiveTemperature("kimi-k2.6", 0.2));
    try testing.expectEqual(@as(f32, 0.6), effectiveTemperature("kimi-k2.5", 0.2));
}

test "bench-r20: an unusable ZCODE_TEMPERATURE is ignored, not clamped" {
    defer env.clearOverrides();
    // A typo must not quietly resample the agent at some other temperature, so
    // every one of these falls back to the value the caller asked for.
    for ([_][]const u8{ "", "  ", "hot", "2.5", "-0.1", "nan", "inf" }) |bad| {
        try env.setOverride(temperature_env, bad);
        try testing.expectEqual(@as(?f32, null), operatorTemperature());
        try testing.expectEqual(@as(f32, 0.35), effectiveTemperature("gpt-4o", 0.35));
    }
    // The bounds themselves are usable.
    try env.setOverride(temperature_env, "0");
    try testing.expectEqual(@as(f32, 0.0), effectiveTemperature("gpt-4o", 0.35));
    try env.setOverride(temperature_env, " 2 ");
    try testing.expectEqual(@as(f32, 2.0), effectiveTemperature("gpt-4o", 0.35));
}

test "requiredTemperature applies an API pin and nothing else" {
    // The provider adapters are the transport for callers that chose their own
    // temperature on purpose -- compaction at 0.0 and the rest -- so the only
    // thing they may override is a value the API rejects alternatives to.
    defer env.clearOverrides();
    try env.setOverride(temperature_env, "2");

    // A caller's deliberate 0.0 survives an operator override...
    try testing.expectEqual(@as(f32, 0.0), requiredTemperature("gpt-4o", 0.0));
    // ...and a vendor recommendation.
    try testing.expectEqual(@as(f32, 0.0), requiredTemperature("glm-4.6", 0.0));
    try testing.expectEqual(@as(f32, 0.3), requiredTemperature("glm-4.6", 0.3));
    // An API requirement is not a preference and still applies.
    try testing.expectEqual(@as(f32, 1.0), requiredTemperature("kimi-k2.6", 0.0));
    try testing.expectEqual(@as(f32, 0.6), requiredTemperature("kimi-k2.5", 0.0));

    // Same answers with no override set at all.
    try env.setOverride(temperature_env, "");
    try testing.expectEqual(@as(f32, 0.0), requiredTemperature("glm-4.6", 0.0));
    try testing.expectEqual(@as(f32, 1.0), requiredTemperature("kimi-k2.6", 0.0));
}

test "bench-r20: ZCODE_TEMPERATURE is listed in the env registry" {
    // Otherwise `zcode --list-env` and `doctor` do not know the knob exists,
    // which is most of the point of adding one.
    const registry = @import("env_registry.zig");
    const table = try registry.renderTable(testing.allocator);
    defer testing.allocator.free(table);
    try testing.expect(std.mem.indexOf(u8, table, temperature_env) != null);
}
