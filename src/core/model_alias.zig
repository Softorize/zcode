//! Model alias resolution and the `[1m]` long-context suffix.
//!
//! Ported from the reference project's `aliases.ts` and `model.ts`
//! (`parseUserSpecifiedModel`). Resolves bare aliases
//! (`opus`/`sonnet`/`haiku`/`best`/`opusplan`) and the `[1m]` suffix into
//! concrete model IDs at the point the user specifies a model.
//!
//! Reference behavior:
//! - `MODEL_ALIASES = [sonnet, opus, haiku, best, sonnet[1m], opus[1m],
//!   opusplan]` (aliases.ts:1-14).
//! - `parseUserSpecifiedModel`: trim + lowercase, detect `[1m]` via
//!   `has1mContext`, strip it to get the base, switch on the alias
//!   (`opusplan`->sonnet default, `sonnet`->sonnet default, `haiku`->haiku
//!   default, `opus`->opus default, `best`->opus/best), re-append `[1m]` where
//!   the family supports it; non-alias custom names pass through preserving case
//!   (model.ts:445-506).
//! - `MODEL_FAMILY_ALIASES = [sonnet, opus, haiku]` for allowlist wildcards
//!   (aliases.ts:21-25).
//!
//! Design notes:
//! - The default-model strings are zcode's current defaults (config.zig:137 for
//!   opus; repl_commands.zig:6246/6268 for sonnet/opus fallbacks). This module is
//!   the single owner of those strings so Task 7 (allowlist) and Task 8
//!   (context-window) reuse them rather than re-hardcoding.
//! - `opusplan` resolves to the sonnet base here; the dynamic "use Opus while in
//!   plan mode" swap (getRuntimeMainLoopModel, model.ts:145-167) is deferred.
//! - Case: we lowercase ONLY for alias matching. Custom names (e.g. Azure Foundry
//!   deployment IDs, which are case-sensitive) pass through with original case.
//!   The retired-Opus remap honours this too: it matches the published ids
//!   exactly, so a differently cased spelling is a custom name and passes
//!   through (see `legacyRemap`).
//! - Route: alias resolution is provider-agnostic, but the retired-Opus remap
//!   is not -- it is documented only "on the Anthropic API". `resolveOnRoute`
//!   takes a `Route`; the route-free `resolve` never remaps.

const std = @import("std");
const env = @import("env.zig");

/// The `[1m]` long-context suffix, lowercased for matching.
const ONE_M_SUFFIX = "[1m]";

/// Pin an alias to an explicit model id from the environment.
///
/// `ANTHROPIC_DEFAULT_SONNET_MODEL` is documented as the "Model ID that the
/// `sonnet` alias resolves to" (code.claude.com/docs/en/env-vars), with the
/// same for the opus and haiku families, and it is how a gateway or a fleet
/// pins the alias to a deployment id it actually serves. zcode knew the names
/// only as strings to classify in `managed_env.zig`; nothing read them, so the
/// alias always resolved to zcode's own built-in default.
///
/// The `ZCODE_`-namespaced spelling wins when both are set, matching
/// `ZCODE_CUSTOM_HEADERS` / `ANTHROPIC_CUSTOM_HEADERS`.
///
/// The returned slice borrows env storage (libc's or the in-process override
/// map's), exactly like every other `env.getenv` result, and is consumed
/// immediately by `resolve`.
fn pinnedFamilyModel(zcode_name: []const u8, anthropic_name: []const u8) ?[]const u8 {
    const raw = env.getenv(zcode_name) orelse env.getenv(anthropic_name) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    return trimmed;
}

/// zcode's default concrete model IDs per family. Single owner; do not duplicate.
pub fn getDefaultOpusModel() []const u8 {
    return pinnedFamilyModel("ZCODE_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL") orelse
        "claude-opus-4-6";
}

pub fn getDefaultSonnetModel() []const u8 {
    return pinnedFamilyModel("ZCODE_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL") orelse
        "claude-sonnet-4-6";
}

pub fn getDefaultHaikuModel() []const u8 {
    return pinnedFamilyModel("ZCODE_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL") orelse
        "claude-haiku-4-5";
}

/// The environment switch that turns the retired-Opus remap off:
/// "CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP | Set to 1 to prevent automatic
/// remapping of Opus 4 and Opus 4.1 to the current Opus version on the
/// Anthropic API" (code.claude.com/docs/en/env-vars). An operator needs it when
/// a gateway or an archived evaluation has to be pinned to the id it was
/// recorded against.
pub const DISABLE_LEGACY_REMAP_ENV = "CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP";

/// The retired Opus ids the remap covers: the Opus 4 and Opus 4.1 releases,
/// in both the dated spelling and the undated family-version spelling, because
/// an operator pins either one. The Anthropic API no longer serves these, so
/// forwarding one verbatim produces a model-not-found error -- which is the
/// failure the remap exists to prevent.
const LEGACY_OPUS_IDS = [_][]const u8{
    "claude-opus-4-20250514",
    "claude-opus-4-0",
    "claude-opus-4-1-20250805",
    "claude-opus-4-1",
};

/// The routes the remap is documented NOT to run on: "The remap doesn't run on
/// Amazon Bedrock, Google Cloud's Agent Platform, or Microsoft Foundry." Those
/// platforms keep serving the retired ids under their own deployment names, so
/// rewriting an id there would break a pin that works.
const NON_ANTHROPIC_ROUTE_ENV = [_][]const u8{
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
};

/// Where the resolved model string is headed. The remap is documented as
/// rewriting the retired ids "to the current Opus version **on the Anthropic
/// API**", so the route decides whether it may run at all -- and zcode, unlike
/// the reference, routes to `openai`/`openrouter`/`azure`/`local`/`ollama` and
/// friends, where `claude-opus-4-1` is frequently a literal route key or
/// deployment name that is still served. Rewriting it there would break a pin
/// that works, and the only escape would be an env var the user has no reason
/// to know about.
///
/// This is a parameter rather than something the module sniffs out of the
/// environment because the provider is a *config* decision (`default_provider`,
/// or the `provider/model` prefix on `/model`), not an env switch: there is no
/// variable to read. The three `CLAUDE_CODE_USE_*` platform switches stay in
/// `legacyRemapEnabled` because those really are environment-selected routes.
pub const Route = enum {
    /// zcode's `anthropic` provider: the Anthropic Messages API, directly or
    /// through an `ANTHROPIC_BASE_URL` gateway. A gateway is deliberately NOT
    /// excluded -- the docs name exactly three exclusions (Bedrock, Vertex,
    /// Foundry) and a gateway speaks the same ids, so an operator who fronts
    /// one that still serves a retired id uses `DISABLE_LEGACY_REMAP_ENV`.
    anthropic_api,
    /// Any other provider zcode can route to, or no route at all: a model
    /// string being resolved to compare *names* (the `availableModels`
    /// allowlist) rather than to send. Neither may be rewritten, so they share
    /// an arm -- resolution with no known route never remaps, which keeps the
    /// safe answer the default for a new call site.
    not_anthropic_api,

    /// Classify a zcode provider name. Only `anthropic` is the Anthropic API;
    /// every other entry of `Config.isKnownProvider` is someone else's wire,
    /// and an unset or unrecognised name is treated as not-Anthropic because
    /// "we do not know the route" must not license a rewrite.
    pub fn forProvider(provider: []const u8) Route {
        return if (std.mem.eql(u8, provider, "anthropic")) .anthropic_api else .not_anthropic_api;
    }
};

fn legacyRemapEnabled(route: Route) bool {
    if (route != .anthropic_api) return false;
    if (env.isEnvTruthy(DISABLE_LEGACY_REMAP_ENV)) return false;
    for (NON_ANTHROPIC_ROUTE_ENV) |name| {
        if (env.isEnvTruthy(name)) return false;
    }
    return true;
}

/// Returns the current Opus id when `model` is one of the retired Opus ids the
/// remap covers and the remap is in force for `route`; otherwise null (send
/// `model` as the caller spelled it).
///
/// Deliberately NOT applied to what an alias resolves to: with
/// `ANTHROPIC_DEFAULT_OPUS_MODEL` set, the pinned id is the answer to "what
/// does `opus` mean here" and an operator's explicit pin is not a legacy
/// spelling to correct. Only a model string the caller named directly is
/// remapped, which is why `resolveOnRoute` consults this on its non-alias arm
/// alone.
///
/// The match is exact, not case-insensitive: the covered ids are the exact
/// spellings Anthropic published, all lowercase, and this module's standing
/// contract is that a name it does not recognise passes through with its case
/// intact (see the header note on case-sensitive deployment ids). A differently
/// cased spelling is not one of the retired ids, so it is not ours to rewrite.
pub fn legacyRemap(model: []const u8, route: Route) ?[]const u8 {
    if (!legacyRemapEnabled(route)) return null;
    for (LEGACY_OPUS_IDS) |retired| {
        if (!std.mem.eql(u8, model, retired)) continue;
        const current = getDefaultOpusModel();
        // A family pin that names the retired id back is a no-op, not a rewrite.
        if (std.mem.eql(u8, current, model)) return null;
        return current;
    }
    return null;
}

/// The bare aliases the user may type. `best` maps to opus; `opusplan` maps to
/// the sonnet base (plan-mode Opus swap deferred). The `*[1m]` combinations are
/// handled by suffix detection, not as distinct alias tokens.
const Alias = enum { opus, sonnet, haiku, best, opusplan };

/// Family aliases used for allowlist wildcard matching (Task 7 consumes this).
pub const MODEL_FAMILY_ALIASES = [_][]const u8{ "sonnet", "opus", "haiku" };

/// Result of resolving a user-specified model string.
pub const Resolved = struct {
    /// The concrete model ID. Caller owns this slice.
    model: []u8,
    /// True when the resolved model carries the `[1m]` long-context suffix.
    one_m: bool,

    pub fn deinit(self: Resolved, allocator: std.mem.Allocator) void {
        allocator.free(self.model);
    }
};

/// Returns true if `s` ends with the `[1m]` suffix (case-insensitive),
/// ignoring trailing whitespace. Public so a provider adapter can tell a
/// suffixed id apart from a plain one before putting it on the wire.
pub fn endsWithOneM(s: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, s, " \t");
    if (trimmed.len < ONE_M_SUFFIX.len) return false;
    const tail = trimmed[trimmed.len - ONE_M_SUFFIX.len ..];
    return std.ascii.eqlIgnoreCase(tail, ONE_M_SUFFIX);
}

/// Strips a trailing `[1m]` suffix (case-insensitive) and any whitespace around
/// it. Returns the base slice into `s`.
///
/// Public because `[1m]` is a zcode-side session modifier, not part of any
/// model id: the Messages API rejects `claude-sonnet-4-6[1m]` as an unknown
/// model, so every request builder must strip it before emitting `"model"`.
pub fn stripOneM(s: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, s, " \t");
    if (trimmed.len < ONE_M_SUFFIX.len) return trimmed;
    const tail = trimmed[trimmed.len - ONE_M_SUFFIX.len ..];
    if (std.ascii.eqlIgnoreCase(tail, ONE_M_SUFFIX)) {
        return std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - ONE_M_SUFFIX.len], " \t");
    }
    return trimmed;
}

/// Matches a lowercased base string against the alias set. Returns null for
/// non-alias (custom) names.
fn aliasFromBase(base_lower: []const u8) ?Alias {
    if (std.mem.eql(u8, base_lower, "opus")) return .opus;
    if (std.mem.eql(u8, base_lower, "sonnet")) return .sonnet;
    if (std.mem.eql(u8, base_lower, "haiku")) return .haiku;
    if (std.mem.eql(u8, base_lower, "best")) return .best;
    if (std.mem.eql(u8, base_lower, "opusplan")) return .opusplan;
    return null;
}

/// Returns the concrete default model ID for an alias, plus whether its family
/// supports the `[1m]` long-context variant. Only the sonnet and opus families
/// carry `[1m]`; haiku has no 1M variant (reference family-support carry rule).
fn aliasDefault(alias: Alias) struct { model: []const u8, supports_1m: bool } {
    return switch (alias) {
        .opus => .{ .model = getDefaultOpusModel(), .supports_1m = true },
        .sonnet => .{ .model = getDefaultSonnetModel(), .supports_1m = true },
        .haiku => .{ .model = getDefaultHaikuModel(), .supports_1m = false },
        .best => .{ .model = getDefaultOpusModel(), .supports_1m = true },
        // Plan-mode Opus swap deferred: resolve the base to sonnet here.
        .opusplan => .{ .model = getDefaultSonnetModel(), .supports_1m = true },
    };
}

/// Resolve a user-specified model string into a concrete model ID, with no
/// route in hand: aliases and the `[1m]` suffix only, never the retired-Opus
/// remap. This is the entry point for a caller that is resolving a model
/// *name* rather than deciding what to put on a wire -- the `availableModels`
/// allowlist, which must compare the name the operator wrote.
///
/// A caller that does know the route uses `resolveOnRoute`. Keeping the
/// route-free spelling remap-free is deliberate: a new call site that forgets
/// to think about the provider gets the answer that cannot silently rewrite a
/// working pin.
pub fn resolve(allocator: std.mem.Allocator, input: []const u8) !Resolved {
    return resolveOnRoute(allocator, input, .not_anthropic_api);
}

/// Resolve a user-specified model string into a concrete model ID.
///
/// - Trims and detects the `[1m]` suffix.
/// - If the base (lowercased) is a known alias, returns the family default,
///   re-appending `[1m]` only when the family supports it (sonnet/opus).
/// - Otherwise, on `.anthropic_api` only, rewrites a retired Opus id to the
///   current Opus release (see `legacyRemap`).
/// - Otherwise returns the ORIGINAL input (case preserved); the `[1m]` suffix is
///   carried through verbatim on custom names so downstream context-window
///   detection still sees it.
///
/// Caller owns `Resolved.model`.
pub fn resolveOnRoute(allocator: std.mem.Allocator, input: []const u8, route: Route) !Resolved {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");

    const has_1m = endsWithOneM(trimmed);
    const base = stripOneM(trimmed);

    // Lowercase a copy of the base ONLY for alias matching.
    var base_lower = try allocator.alloc(u8, base.len);
    defer allocator.free(base_lower);
    for (base, 0..) |c, i| base_lower[i] = std.ascii.toLower(c);

    if (aliasFromBase(base_lower)) |alias| {
        const def = aliasDefault(alias);
        const carry_1m = has_1m and def.supports_1m;
        const model = if (carry_1m)
            try std.fmt.allocPrint(allocator, "{s}[1m]", .{def.model})
        else
            try allocator.dupe(u8, def.model);
        return .{ .model = model, .one_m = carry_1m };
    }

    // A retired Opus id the user named directly: rewrite it to the current
    // Opus release unless the operator opted out. This sits on the non-alias
    // arm because an alias has already been answered by the family default
    // above, pin included.
    if (legacyRemap(base, route)) |current_opus| {
        const carry_1m = has_1m and modelSupports1M(current_opus);
        const model = if (carry_1m)
            try std.fmt.allocPrint(allocator, "{s}[1m]", .{current_opus})
        else
            try allocator.dupe(u8, current_opus);
        return .{ .model = model, .one_m = carry_1m };
    }

    // Non-alias custom name: return original (case-preserved). Carry [1m] as-is.
    return .{ .model = try allocator.dupe(u8, trimmed), .one_m = has_1m };
}

/// Resolve every entry of a comma-separated model chain, preserving order and
/// the comma spelling. `core/fallback_model.zig` owns the chain's semantics;
/// this is the one place that knows a chain's entries are model strings and so
/// each needs the same alias/remap treatment a lone `--model` value gets.
///
/// "Each entry accepts a model name or alias", so `opus,haiku` has to leave
/// here as two concrete ids: a bare alias reaching the wire is a model no
/// provider serves. Blank entries are dropped. Caller owns the result.
///
/// `route` is the chain's route -- every entry of a chain is tried against the
/// same provider, so one value covers the whole list.
pub fn resolveChain(allocator: std.mem.Allocator, chain: []const u8, route: Route) ![]u8 {
    var out: std.array_list.Managed(u8) = .init(allocator);
    defer out.deinit();

    var rest = chain;
    while (rest.len > 0) {
        const comma = std.mem.indexOfScalar(u8, rest, ',');
        const raw = if (comma) |i| rest[0..i] else rest;
        rest = if (comma) |i| rest[i + 1 ..] else rest[rest.len..];
        const entry = std.mem.trim(u8, raw, " \t\r\n");
        if (entry.len == 0) continue;

        const resolved = try resolveOnRoute(allocator, entry, route);
        defer resolved.deinit(allocator);
        if (out.items.len > 0) try out.append(',');
        try out.appendSlice(resolved.model);
    }

    return out.toOwnedSlice();
}

/// Returns true if the model string carries an active `[1m]` long-context
/// suffix. Honors the `CLAUDE_CODE_DISABLE_1M_CONTEXT` env switch: when truthy,
/// the suffix is ignored. (Used by Task 8 context-window resolution.)
pub fn has1mContext(model: []const u8) bool {
    if (env.isEnvTruthy("CLAUDE_CODE_DISABLE_1M_CONTEXT")) return false;
    return endsWithOneM(model);
}

/// Returns true if the model family supports the 1M context window. Mirrors the
/// reference `modelSupports1M`: canonical name contains `claude-sonnet-4` or
/// `opus-4-6`. Update when new families gain 1M support.
pub fn modelSupports1M(model: []const u8) bool {
    return std.mem.indexOf(u8, model, "claude-sonnet-4") != null or
        std.mem.indexOf(u8, model, "opus-4-6") != null;
}

const testing = std.testing;

test "resolve opus -> default opus, one_m false" {
    const r = try resolve(testing.allocator, "opus");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-6", r.model);
    try testing.expect(!r.one_m);
}

test "resolve sonnet[1m] -> sonnet default with [1m], one_m true" {
    const r = try resolve(testing.allocator, "sonnet[1m]");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-sonnet-4-6[1m]", r.model);
    try testing.expect(r.one_m);
}

test "resolve haiku[1m] -> haiku base, one_m false (haiku has no 1M)" {
    const r = try resolve(testing.allocator, "haiku[1m]");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-haiku-4-5", r.model);
    try testing.expect(!r.one_m);
}

test "resolve best -> opus default" {
    const r = try resolve(testing.allocator, "best");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-6", r.model);
    try testing.expect(!r.one_m);
}

test "resolve opusplan -> sonnet default" {
    const r = try resolve(testing.allocator, "opusplan");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-sonnet-4-6", r.model);
    try testing.expect(!r.one_m);
}

test "resolve full id passes through unchanged" {
    const r = try resolve(testing.allocator, "claude-opus-4-6");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-6", r.model);
    try testing.expect(!r.one_m);
}

test "resolve custom name preserves case" {
    const r = try resolve(testing.allocator, "MyAzureDeployment");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("MyAzureDeployment", r.model);
    try testing.expect(!r.one_m);
}

test "resolve alias is case-insensitive" {
    const r = try resolve(testing.allocator, "OPUS");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-6", r.model);
}

test "resolve uppercase suffix [1M] detected on alias" {
    const r = try resolve(testing.allocator, "Sonnet[1M]");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-sonnet-4-6[1m]", r.model);
    try testing.expect(r.one_m);
}

test "resolve custom name with [1m] carries suffix verbatim" {
    const r = try resolve(testing.allocator, "claude-sonnet-4-6[1m]");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-sonnet-4-6[1m]", r.model);
    try testing.expect(r.one_m);
}

test "resolve trims surrounding whitespace" {
    const r = try resolve(testing.allocator, "  opus  ");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-6", r.model);
}

test "has1mContext true for [1m] suffix" {
    try testing.expect(has1mContext("claude-sonnet-4-6[1m]"));
    try testing.expect(!has1mContext("claude-sonnet-4-6"));
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "has1mContext honors CLAUDE_CODE_DISABLE_1M_CONTEXT" {
    _ = setenv("CLAUDE_CODE_DISABLE_1M_CONTEXT", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_DISABLE_1M_CONTEXT");
    // Even with the [1m] suffix present, the disable switch forces false.
    try testing.expect(!has1mContext("claude-sonnet-4-6[1m]"));
}

test "ANTHROPIC_DEFAULT_SONNET_MODEL decides what the sonnet alias resolves to" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ANTHROPIC_DEFAULT_SONNET_MODEL", "claude-sonnet-4-5-20250929");

    const r = try resolve(testing.allocator, "sonnet");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-sonnet-4-5-20250929", r.model);

    // The other families are untouched by the sonnet pin.
    const o = try resolve(testing.allocator, "opus");
    defer o.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-6", o.model);
}

test "a pinned family model still carries the [1m] suffix" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ANTHROPIC_DEFAULT_SONNET_MODEL", "gateway-sonnet");

    const r = try resolve(testing.allocator, "sonnet[1m]");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("gateway-sonnet[1m]", r.model);
    try testing.expect(r.one_m);
}

test "the ZCODE_ spelling of a family pin wins over the ANTHROPIC_ one" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ANTHROPIC_DEFAULT_HAIKU_MODEL", "from-anthropic");
    try env_mod.setOverride("ZCODE_DEFAULT_HAIKU_MODEL", "from-zcode");

    const r = try resolve(testing.allocator, "haiku");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("from-zcode", r.model);
}

test "an empty family pin falls back to the built-in default" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ANTHROPIC_DEFAULT_SONNET_MODEL", "   ");

    const r = try resolve(testing.allocator, "sonnet");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-sonnet-4-6", r.model);
}

test "a retired Opus 4.1 id is remapped to the current Opus release" {
    const r = try resolveOnRoute(testing.allocator, "claude-opus-4-1-20250805", .anthropic_api);
    defer r.deinit(testing.allocator);
    // The assertion is deliberately not a literal id: the current Opus moves
    // with each release. What must hold is that the retired id did not survive.
    try testing.expectEqualStrings(getDefaultOpusModel(), r.model);
    try testing.expect(!std.mem.eql(u8, "claude-opus-4-1-20250805", r.model));
}

test "every covered retired Opus spelling is remapped" {
    for (LEGACY_OPUS_IDS) |retired| {
        const r = try resolveOnRoute(testing.allocator, retired, .anthropic_api);
        defer r.deinit(testing.allocator);
        try testing.expectEqualStrings(getDefaultOpusModel(), r.model);
    }
}

test "the retired-Opus remap matches exactly, so a cased spelling passes through" {
    // The module's contract is that a name it does not recognise keeps its
    // case (header note: case-sensitive deployment ids). The retired ids are
    // the exact lowercase spellings Anthropic published, so a differently
    // cased string is a custom name on whatever route is configured -- not
    // ours to rewrite.
    const r = try resolveOnRoute(testing.allocator, "CLAUDE-OPUS-4-20250514", .anthropic_api);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("CLAUDE-OPUS-4-20250514", r.model);

    const mixed = try resolveOnRoute(testing.allocator, "Claude-Opus-4-1", .anthropic_api);
    defer mixed.deinit(testing.allocator);
    try testing.expectEqualStrings("Claude-Opus-4-1", mixed.model);
}

test "CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP sends the retired id verbatim" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride(DISABLE_LEGACY_REMAP_ENV, "1");

    const r = try resolveOnRoute(testing.allocator, "claude-opus-4-1-20250805", .anthropic_api);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-1-20250805", r.model);
}

test "the remap does not run on Bedrock, Vertex or Foundry" {
    const env_mod = @import("env.zig");
    for (NON_ANTHROPIC_ROUTE_ENV) |name| {
        defer env_mod.clearOverrides();
        try env_mod.setOverride(name, "1");
        const r = try resolveOnRoute(testing.allocator, "claude-opus-4-1-20250805", .anthropic_api);
        defer r.deinit(testing.allocator);
        try testing.expectEqualStrings("claude-opus-4-1-20250805", r.model);
    }
}

test "Route.forProvider names only anthropic as the Anthropic API" {
    try testing.expectEqual(Route.anthropic_api, Route.forProvider("anthropic"));
    // Every other provider zcode routes to, plus the unknown/unset case.
    const others = [_][]const u8{
        "openai", "gemini",            "deepseek", "groq", "openrouter",
        "azure",  "local",             "ollama",   "mock", "azure-openai",
        "",       "openai-compatible",
    };
    for (others) |p| try testing.expectEqual(Route.not_anthropic_api, Route.forProvider(p));
}

test "a non-Anthropic route keeps a retired Opus id, which may be its route key" {
    // zcode routes to providers the reference does not, and on those
    // `claude-opus-4-1` is frequently a literal route/deployment key that is
    // still served. The remap is documented only "on the Anthropic API", so
    // nothing here may be rewritten -- and the user should not need an env var
    // they have never heard of to keep a working pin.
    for (LEGACY_OPUS_IDS) |retired| {
        const r = try resolveOnRoute(testing.allocator, retired, .not_anthropic_api);
        defer r.deinit(testing.allocator);
        try testing.expectEqualStrings(retired, r.model);
    }

    // And the route-free spelling is the same safe answer.
    const plain = try resolve(testing.allocator, "claude-opus-4-1");
    defer plain.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-1", plain.model);
}

test "an alias still resolves on a non-Anthropic route" {
    // Only the remap is route-scoped: alias resolution is provider-agnostic,
    // because a bare `opus` on any wire is a model nobody serves.
    const r = try resolveOnRoute(testing.allocator, "opus", .not_anthropic_api);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings(getDefaultOpusModel(), r.model);
}

test "an opus family pin is not treated as a legacy id to rewrite" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ANTHROPIC_DEFAULT_OPUS_MODEL", "claude-opus-4-1-20250805");

    // The pin answers "what does `opus` mean here" and must reach the wire.
    const alias = try resolveOnRoute(testing.allocator, "opus", .anthropic_api);
    defer alias.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-1-20250805", alias.model);

    // And the id named directly cannot be rewritten to itself either.
    const direct = try resolveOnRoute(testing.allocator, "claude-opus-4-1-20250805", .anthropic_api);
    defer direct.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-1-20250805", direct.model);
}

test "a current model id is untouched by the remap" {
    const r = try resolveOnRoute(testing.allocator, "claude-sonnet-4-6", .anthropic_api);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-sonnet-4-6", r.model);
}

test "resolveChain resolves every entry and keeps the order" {
    const chain = try resolveChain(testing.allocator, "opus, haiku", .anthropic_api);
    defer testing.allocator.free(chain);
    const expected = try std.fmt.allocPrint(
        testing.allocator,
        "{s},{s}",
        .{ getDefaultOpusModel(), getDefaultHaikuModel() },
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, chain);
}

test "resolveChain drops blank entries and handles the single-entry case" {
    const one = try resolveChain(testing.allocator, " haiku ", .anthropic_api);
    defer testing.allocator.free(one);
    try testing.expectEqualStrings(getDefaultHaikuModel(), one);

    const padded = try resolveChain(testing.allocator, ",haiku,,", .anthropic_api);
    defer testing.allocator.free(padded);
    try testing.expectEqualStrings(getDefaultHaikuModel(), padded);

    const empty = try resolveChain(testing.allocator, " , ", .anthropic_api);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
}

test "resolveChain remaps a retired id inside a chain" {
    const chain = try resolveChain(
        testing.allocator,
        "claude-opus-4-1-20250805,haiku",
        .anthropic_api,
    );
    defer testing.allocator.free(chain);
    try testing.expect(std.mem.indexOf(u8, chain, "claude-opus-4-1-20250805") == null);
    try testing.expect(std.mem.indexOf(u8, chain, getDefaultHaikuModel()) != null);
}

test "resolveChain on a non-Anthropic route leaves a retired id in place" {
    // A `--fallback-model claude-opus-4-1,haiku` chain on an openrouter/azure/
    // local session names keys that route serves; only the alias is resolved.
    const chain = try resolveChain(
        testing.allocator,
        "claude-opus-4-1-20250805,haiku",
        .not_anthropic_api,
    );
    defer testing.allocator.free(chain);
    const expected = try std.fmt.allocPrint(
        testing.allocator,
        "claude-opus-4-1-20250805,{s}",
        .{getDefaultHaikuModel()},
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, chain);
}

test "modelSupports1M matches sonnet-4 and opus-4-6" {
    try testing.expect(modelSupports1M("claude-sonnet-4-6"));
    try testing.expect(modelSupports1M("claude-opus-4-6"));
    try testing.expect(!modelSupports1M("claude-haiku-4-5"));
}
