//! `modelOverrides`: the provider model id an Anthropic model id maps to.
//!
//! Documented as "Map Anthropic model IDs to provider-specific model IDs, such
//! as Amazon Bedrock inference profile ARNs. Each model picker entry then uses
//! its mapped value when calling the provider API." The use is governance: an
//! administrator routes each model version to one inference profile,
//! deployment or region so the spend lands on the right account.
//!
//! Two consequences shape this module:
//!
//!   * **The mapping is a WIRE concern only.** Everything the operator sees
//!     and types -- `/model`, `--model`, the picker, the status line, a session
//!     record -- keeps the Anthropic spelling, because that is the name the
//!     mapping is keyed by and the name a second machine with a different map
//!     has to resolve too. Only the `model` field of the request body changes.
//!     That is why the lookup happens in the provider adapter's body writer
//!     rather than at config load, where it would rewrite `cfg.default_model`
//!     and make the key unfindable on the next lookup.
//!   * **The match is exact, on the stripped id.** The key space is Anthropic
//!     model ids, so an alias (`sonnet`) has already become an id by the time
//!     this runs, and zcode's `[1m]` session modifier -- which is not part of
//!     any model id the API knows -- has already been removed. Matching a
//!     prefix or a substring instead would let `claude-sonnet-4-5` silently
//!     capture `claude-sonnet-4-5-20250929`, which is precisely the
//!     per-version routing the key exists to make explicit.
//!
//! An id with no entry is sent verbatim, so an empty or partial map is never a
//! reason for a request to fail.
//!
//! **The map has to be a process-wide floor, not only a request field.** A
//! governance key that applies to some requests and not others is worse than
//! one that applies to none: the turn bills to the mapped inference profile
//! while a background request bills to the unmapped id, or is rejected
//! outright by a deployment that only accepts profile ARNs. `ModelRequest`
//! carries the map for the one funnel that has `cfg` in scope
//! (`agent_history.callModel`, i.e. every main-loop and subagent request), but
//! several helper paths build their own `ModelRequest` and hand it straight to
//! `adapter.send`: auto-compaction's LLM summarizer (on by default, and routed
//! by `small_fast_model.fromConfig` to the ACTIVE model when nothing else is
//! configured -- exactly the id the map is keyed on), the preprocessor, the
//! tool-use summary, `prompt`/`agent` hook execution, the web-fetch secondary
//! summary and `zcode models test`. So `main` installs the merged map here
//! once (`configureRuntimeMap`) and `apply` falls back to it, the same shape
//! `core/egress.zig` uses for fleet egress policy. A new request builder is
//! then covered by construction rather than by remembering to fill a field.
//!
//! Threading the map down to each of those instead was considered and
//! rejected: `core/hooks.zig`, which dispatches prompt/agent hooks, has no
//! `Config` in scope anywhere in its call chain, so that route cannot close
//! the last gap however many builders it does reach.
//!
//! The lookup order costs nothing in a real process -- both sources are the
//! same merged `Config` map there, so the fallback only ever decides requests
//! that carry nothing. It matters only to a test, which can inject a map on
//! one request without installing anything.

const std = @import("std");
const types = @import("types.zig");

/// The merged `modelOverrides` map for this process, installed by `main` from
/// the loaded config. Empty until then, so a unit test or an embedder that
/// never calls `main` behaves exactly as before.
var runtime_map: []const types.ModelOverride = &.{};

/// Install the process-wide map. The slice and both strings in every entry
/// must outlive every request this process sends; `main` passes
/// `cfg.model_overrides.items`, which is appended to only during
/// `config_parse.load` and is stable for the session afterwards.
pub fn configureRuntimeMap(map: []const types.ModelOverride) void {
    runtime_map = map;
}

pub fn resetRuntimeMapForTesting() void {
    runtime_map = &.{};
}

/// The provider id `model_id` maps to, or `model_id` itself when neither the
/// request's own map nor the process-wide one has an entry for it. Borrowed
/// from whichever of the three the caller owns.
pub fn apply(overrides: []const types.ModelOverride, model_id: []const u8) []const u8 {
    if (lookup(overrides, model_id)) |mapped| return mapped;
    if (lookup(runtime_map, model_id)) |mapped| return mapped;
    return model_id;
}

fn lookup(overrides: []const types.ModelOverride, model_id: []const u8) ?[]const u8 {
    for (overrides) |entry| {
        if (!std.mem.eql(u8, entry.model_id, model_id)) continue;
        // An entry mapping to an empty string says nothing about which
        // profile to use; treating it as one would send `"model":""` and
        // earn a 400 instead of the request the operator asked for. It is
        // not a reason to consult the next map either -- the operator named
        // this id, just not a target for it.
        if (entry.provider_model_id.len == 0) return model_id;
        return entry.provider_model_id;
    }
    return null;
}

const testing = std.testing;

test "apply maps a listed id and leaves an unlisted one alone" {
    const map = [_]types.ModelOverride{
        .{ .model_id = "claude-sonnet-4-5-20250929", .provider_model_id = "arn:aws:bedrock:us-east-1::inference-profile/sonnet" },
        .{ .model_id = "claude-haiku-4-5", .provider_model_id = "haiku-deployment-eu" },
    };

    try testing.expectEqualStrings(
        "arn:aws:bedrock:us-east-1::inference-profile/sonnet",
        apply(&map, "claude-sonnet-4-5-20250929"),
    );
    try testing.expectEqualStrings("haiku-deployment-eu", apply(&map, "claude-haiku-4-5"));
    try testing.expectEqualStrings("claude-opus-4-1", apply(&map, "claude-opus-4-1"));
}

test "apply is exact, so one version never captures another" {
    const map = [_]types.ModelOverride{
        .{ .model_id = "claude-sonnet-4-5", .provider_model_id = "profile-undated" },
    };

    // The dated id is a DIFFERENT model version with its own routing; a
    // prefix match here would bill it to the undated profile.
    try testing.expectEqualStrings(
        "claude-sonnet-4-5-20250929",
        apply(&map, "claude-sonnet-4-5-20250929"),
    );
    try testing.expectEqualStrings("profile-undated", apply(&map, "claude-sonnet-4-5"));
}

test "apply ignores an empty mapping and an empty map" {
    const blank = [_]types.ModelOverride{
        .{ .model_id = "claude-sonnet-4-5", .provider_model_id = "" },
    };
    try testing.expectEqualStrings("claude-sonnet-4-5", apply(&blank, "claude-sonnet-4-5"));
    try testing.expectEqualStrings("claude-sonnet-4-5", apply(&.{}, "claude-sonnet-4-5"));
}

test "the installed map decides a request that carries none" {
    const fleet = [_]types.ModelOverride{
        .{ .model_id = "claude-sonnet-4-5-20250929", .provider_model_id = "arn:fleet:sonnet" },
    };
    configureRuntimeMap(&fleet);
    defer resetRuntimeMapForTesting();

    // This is every helper request builder: `.model_overrides` left at its
    // `&.{}` default because the builder has no `cfg` to fill it from.
    try testing.expectEqualStrings("arn:fleet:sonnet", apply(&.{}, "claude-sonnet-4-5-20250929"));
    // Still exact, and still verbatim for an id the fleet map does not name.
    try testing.expectEqualStrings("claude-opus-4-1", apply(&.{}, "claude-opus-4-1"));
}

test "a request's own map outranks the installed one" {
    const fleet = [_]types.ModelOverride{
        .{ .model_id = "claude-sonnet-4-5", .provider_model_id = "arn:fleet:sonnet" },
        .{ .model_id = "claude-haiku-4-5", .provider_model_id = "arn:fleet:haiku" },
    };
    configureRuntimeMap(&fleet);
    defer resetRuntimeMapForTesting();

    const on_request = [_]types.ModelOverride{
        .{ .model_id = "claude-sonnet-4-5", .provider_model_id = "arn:request:sonnet" },
    };
    try testing.expectEqualStrings("arn:request:sonnet", apply(&on_request, "claude-sonnet-4-5"));
    // An id the request's map is silent about still falls through, so a
    // partial request map cannot hide the rest of the fleet policy.
    try testing.expectEqualStrings("arn:fleet:haiku", apply(&on_request, "claude-haiku-4-5"));
}

test "resetRuntimeMapForTesting leaves no map behind" {
    const fleet = [_]types.ModelOverride{
        .{ .model_id = "claude-sonnet-4-5", .provider_model_id = "arn:fleet:sonnet" },
    };
    configureRuntimeMap(&fleet);
    resetRuntimeMapForTesting();
    try testing.expectEqualStrings("claude-sonnet-4-5", apply(&.{}, "claude-sonnet-4-5"));
}
