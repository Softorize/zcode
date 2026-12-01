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

const std = @import("std");
const types = @import("types.zig");

/// The provider id `model_id` maps to, or `model_id` itself when the map has
/// no entry for it. Borrowed from whichever of the two the caller owns.
pub fn apply(overrides: []const types.ModelOverride, model_id: []const u8) []const u8 {
    for (overrides) |entry| {
        if (!std.mem.eql(u8, entry.model_id, model_id)) continue;
        // An entry mapping to an empty string says nothing about which
        // profile to use; treating it as one would send `"model":""` and
        // earn a 400 instead of the request the operator asked for.
        if (entry.provider_model_id.len == 0) return model_id;
        return entry.provider_model_id;
    }
    return model_id;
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
