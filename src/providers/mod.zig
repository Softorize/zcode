const std = @import("std");
const types = @import("../core/types.zig");
const model_cache = @import("../core/model_cache.zig");
const openai = @import("openai.zig");
const deepseek = @import("deepseek.zig");
const anthropic = @import("anthropic.zig");
const gemini = @import("gemini.zig");
const local = @import("local.zig");
const groq = @import("groq.zig");
const openrouter = @import("openrouter.zig");
const azure = @import("azure.zig");
const mock = @import("mock.zig");
const credential_helper = @import("../core/credential_helper.zig");

// Test-only. The transport time-budget regression tests spawn a loopback HTTP
// stand-in and a real curl, so they live in their own file rather than inside
// `common.zig`; this reference is what pulls them into `zig build test`, which
// collects tests by import graph from `src/main.zig`.
// Test-only, same reason: the retry table and the request-body validity
// contract are only observable from the far side of a socket -- how many
// requests one failure cost, and whether a strict server accepts the body.
test {
    _ = @import("transport_timeout_tests.zig");
    _ = @import("retry_policy_tests.zig");
}

pub const AdapterOverrides = struct {
    api_key: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
    /// A shorter deadline for the model listing alone; see
    /// `types.ProviderConfig.list_models_timeout_ms`. Unlike `timeout_ms`
    /// this has no default: unset means "a listing may take as long as a
    /// turn", which is right for every caller the user is waiting on.
    list_models_timeout_ms: ?u32 = null,
    retry_count: ?u8 = null,
};

pub fn createAdapter(
    allocator: std.mem.Allocator,
    provider_name: []const u8,
    base_url_override: ?[]const u8,
) !types.ProviderAdapter {
    return createAdapterWithOverrides(allocator, provider_name, .{
        .base_url = base_url_override,
    });
}

pub fn createAdapterWithOverrides(
    allocator: std.mem.Allocator,
    provider_name: []const u8,
    overrides: AdapterOverrides,
) !types.ProviderAdapter {
    var cfg = try makeProviderConfig(allocator, provider_name, overrides);
    defer cfg.deinit(allocator);

    if (std.mem.eql(u8, provider_name, "openai")) {
        return openai.create(allocator, cfg.toTypes());
    }
    if (std.mem.eql(u8, provider_name, "anthropic")) {
        return anthropic.create(allocator, cfg.toTypes());
    }
    if (std.mem.eql(u8, provider_name, "gemini")) {
        return gemini.create(allocator, cfg.toTypes());
    }
    if (std.mem.eql(u8, provider_name, "local") or std.mem.eql(u8, provider_name, "ollama")) {
        return local.create(allocator, cfg.toTypes());
    }
    if (std.mem.eql(u8, provider_name, "openai-compatible")) {
        // Same wire protocol as `openai`, different assumptions about
        // the peer: no API key required, and plaintext http:// allowed
        // when the host resolves onto the operator's own network. See
        // `providers/openai.zig`'s `Flavor`.
        return openai.createCompatible(allocator, cfg.toTypes());
    }
    if (std.mem.eql(u8, provider_name, "deepseek")) {
        return deepseek.create(allocator, cfg.toTypes());
    }
    if (std.mem.eql(u8, provider_name, "groq")) {
        return groq.create(allocator, cfg.toTypes());
    }
    if (std.mem.eql(u8, provider_name, "openrouter")) {
        return openrouter.create(allocator, cfg.toTypes());
    }
    if (std.mem.eql(u8, provider_name, "azure") or std.mem.eql(u8, provider_name, "azure-openai")) {
        return azure.create(allocator, cfg.toTypes());
    }
    if (std.mem.eql(u8, provider_name, "mock")) {
        return mock.create(allocator, cfg.toTypes());
    }

    return error.UnsupportedProvider;
}

/// Like adapter.listModels but with a 1-hour disk cache in ~/.zcode/models_cache.json.
/// Falls back to a live API call on cache miss/expiry, then saves the result.
pub fn listModelsCached(allocator: std.mem.Allocator, adapter: *types.ProviderAdapter, provider_name: []const u8) ![]types.ModelInfo {
    if (model_cache.loadCached(allocator, provider_name)) |cached| return cached;
    const models = try adapter.listModels(allocator);
    model_cache.saveCache(allocator, provider_name, models);
    return models;
}

/// The environment variable that overrides a provider's base URL, or
/// null for a provider that has none. One table, read both by
/// `makeProviderConfig` when building an adapter and by `zcode doctor`
/// when explaining which URL a run would actually use.
pub fn baseUrlEnvName(provider_name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, provider_name, "openai")) return "OPENAI_BASE_URL";
    if (std.mem.eql(u8, provider_name, "openai-compatible")) return "OPENAI_COMPAT_BASE_URL";
    if (std.mem.eql(u8, provider_name, "deepseek")) return "DEEPSEEK_BASE_URL";
    if (std.mem.eql(u8, provider_name, "anthropic")) return "ANTHROPIC_BASE_URL";
    if (std.mem.eql(u8, provider_name, "gemini")) return "GEMINI_BASE_URL";
    if (std.mem.eql(u8, provider_name, "local") or std.mem.eql(u8, provider_name, "ollama")) return "OLLAMA_BASE_URL";
    if (std.mem.eql(u8, provider_name, "groq")) return "GROQ_BASE_URL";
    if (std.mem.eql(u8, provider_name, "openrouter")) return "OPENROUTER_BASE_URL";
    return null;
}

pub fn freeModelInfos(allocator: std.mem.Allocator, models: []types.ModelInfo) void {
    for (models) |model| {
        allocator.free(model.id);
        allocator.free(model.provider);
    }
    allocator.free(models);
}

const ProviderConfigOwned = struct {
    name: []u8,
    api_key: ?[]u8,
    base_url: ?[]u8,
    timeout_ms: u32,
    list_models_timeout_ms: ?u32 = null,
    retry_count: u8,
    auth_scheme: types.AuthScheme = .api_key,

    pub fn deinit(self: *ProviderConfigOwned, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.api_key) |v| allocator.free(v);
        if (self.base_url) |v| allocator.free(v);
    }

    pub fn toTypes(self: *const ProviderConfigOwned) types.ProviderConfig {
        return .{
            .name = self.name,
            .api_key = if (self.api_key) |v| v else null,
            .base_url = if (self.base_url) |v| v else null,
            .timeout_ms = self.timeout_ms,
            .list_models_timeout_ms = self.list_models_timeout_ms,
            .retry_count = self.retry_count,
            .auth_scheme = self.auth_scheme,
        };
    }
};

/// Read a credential from the environment, treating an EMPTY value as unset.
///
/// `env.getOwned` returns `""` for `ANTHROPIC_API_KEY=` (exported but blank),
/// which is not a credential: it cannot authenticate anything, and taking it
/// as one skipped every fallback below -- the credential helper, then the OS
/// keychain -- and sent an empty `x-api-key` header instead. Blanking a
/// variable is the documented way to say "use the helper rather than this
/// key", so an empty export has to read as absent.
fn envCredential(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    const owned = @import("../core/env.zig").getOwned(allocator, name) catch return null;
    if (std.mem.trim(u8, owned, " \t\r\n").len == 0) {
        allocator.free(owned);
        return null;
    }
    return owned;
}

fn makeProviderConfig(allocator: std.mem.Allocator, provider_name: []const u8, overrides: AdapterOverrides) !ProviderConfigOwned {
    const name = try allocator.dupe(u8, provider_name);

    var api_key: ?[]u8 = null;
    var auth_scheme: types.AuthScheme = .api_key;
    if (std.mem.eql(u8, provider_name, "openai")) {
        api_key = envCredential(allocator, "OPENAI_API_KEY");
    } else if (std.mem.eql(u8, provider_name, "openai-compatible")) {
        api_key = envCredential(allocator, "OPENAI_COMPAT_API_KEY");
    } else if (std.mem.eql(u8, provider_name, "deepseek")) {
        api_key = envCredential(allocator, "DEEPSEEK_API_KEY");
    } else if (std.mem.eql(u8, provider_name, "anthropic")) {
        api_key = envCredential(allocator, "ANTHROPIC_API_KEY");
        // ANTHROPIC_AUTH_TOKEN: an OAuth / gateway bearer token rather than an
        // API key. Previously this name appeared in exactly one place in the
        // tree -- managed_env's strip list -- so a gateway minting short-lived
        // bearer tokens had no supported path at all. ANTHROPIC_API_KEY still
        // wins when both are set (an explicit key is the more specific intent).
        if (api_key == null) {
            if (envCredential(allocator, "ANTHROPIC_AUTH_TOKEN")) |tok| {
                api_key = tok;
                auth_scheme = .bearer;
            }
        }
    } else if (std.mem.eql(u8, provider_name, "gemini")) {
        api_key = envCredential(allocator, "GEMINI_API_KEY");
    } else if (std.mem.eql(u8, provider_name, "groq")) {
        api_key = envCredential(allocator, "GROQ_API_KEY");
    } else if (std.mem.eql(u8, provider_name, "openrouter")) {
        api_key = envCredential(allocator, "OPENROUTER_API_KEY");
    } else if (std.mem.eql(u8, provider_name, "azure") or std.mem.eql(u8, provider_name, "azure-openai")) {
        api_key = envCredential(allocator, "AZURE_OPENAI_API_KEY");
    }

    // Credential-helper fallback: a command whose stdout is the credential,
    // configured via ZCODE_API_KEY_HELPER. This is the only source that can
    // produce a SHORT-LIVED credential -- the env vars above and the keychain
    // below both hold a long-lived static secret, which left every deployment
    // behind a token-minting gateway (or on SSO-backed cloud credentials) with
    // no supported path. It sits ahead of the keychain deliberately: a freshly
    // minted token beats a possibly-stale stored one. The command comes from
    // `ZCODE_API_KEY_HELPER` or from a user-authority settings.json scope --
    // see `credential_helper.HELPER_SETTINGS_SOURCES` for why a repository
    // file is still never one of them.
    if (api_key == null and overrides.api_key == null) {
        if (credential_helper.fetch(allocator)) |from_helper| {
            api_key = from_helper;
        }
    }

    // OS keychain fallback: if no env var is set and no explicit
    // override is incoming, look the key up in the platform keychain.
    // Enterprise deployments can provision secrets there once and
    // avoid keeping them in shell env or TOML config. Env still wins
    // (set by dev tooling, CI, etc.); keychain only backfills.
    if (api_key == null and overrides.api_key == null) {
        if (@import("../core/keychain.zig").get(allocator, provider_name)) |from_kc| {
            api_key = from_kc;
        } else |_| {}
    }

    var env_base_url = if (baseUrlEnvName(provider_name)) |env_name|
        @import("../core/env.zig").getOwned(allocator, env_name) catch null
    else
        null;

    const default_base_url = if (std.mem.eql(u8, provider_name, "deepseek"))
        "https://api.deepseek.com"
    else
        null;

    if (overrides.api_key) |v| {
        if (api_key) |existing| allocator.free(existing);
        api_key = try allocator.dupe(u8, v);
    }

    var base_url: ?[]u8 = null;
    if (overrides.base_url) |v| {
        base_url = try allocator.dupe(u8, v);
    } else if (env_base_url) |v| {
        base_url = v;
        env_base_url = null;
    } else if (default_base_url) |v| {
        base_url = try allocator.dupe(u8, v);
    }
    defer if (env_base_url) |v| allocator.free(v);

    return .{
        .name = name,
        .api_key = api_key,
        .base_url = base_url,
        .timeout_ms = overrides.timeout_ms orelse 60_000,
        // No default: see `AdapterOverrides.list_models_timeout_ms`.
        .list_models_timeout_ms = overrides.list_models_timeout_ms,
        .retry_count = overrides.retry_count orelse 2,
        // An explicit override replaces the credential, so it also replaces the
        // scheme: an injected key is an API key, not the bearer token
        // ANTHROPIC_AUTH_TOKEN would have supplied.
        .auth_scheme = if (overrides.api_key != null) .api_key else auth_scheme,
    };
}

const testing = std.testing;
test "createAdapter rejects unknown" {
    try testing.expectError(error.UnsupportedProvider, createAdapter(testing.allocator, "nope", null));
}

test "baseUrlEnvName covers every provider that has an override" {
    try testing.expectEqualStrings("OPENAI_BASE_URL", baseUrlEnvName("openai").?);
    try testing.expectEqualStrings("OPENAI_COMPAT_BASE_URL", baseUrlEnvName("openai-compatible").?);
    try testing.expectEqualStrings("ANTHROPIC_BASE_URL", baseUrlEnvName("anthropic").?);
    try testing.expectEqualStrings("DEEPSEEK_BASE_URL", baseUrlEnvName("deepseek").?);
    try testing.expectEqualStrings("GEMINI_BASE_URL", baseUrlEnvName("gemini").?);
    try testing.expectEqualStrings("OLLAMA_BASE_URL", baseUrlEnvName("local").?);
    try testing.expectEqualStrings("OLLAMA_BASE_URL", baseUrlEnvName("ollama").?);
    try testing.expectEqualStrings("GROQ_BASE_URL", baseUrlEnvName("groq").?);
    try testing.expectEqualStrings("OPENROUTER_BASE_URL", baseUrlEnvName("openrouter").?);
    try testing.expect(baseUrlEnvName("azure") == null);
    try testing.expect(baseUrlEnvName("mock") == null);
}

test "openai-compatible builds the compatible flavor, not the cloud one" {
    var adapter = try createAdapter(testing.allocator, "openai-compatible", "http://127.0.0.1:8000/v1");
    defer adapter.deinit(testing.allocator);
    try testing.expectEqualStrings("openai-compatible", adapter.name);

    var cloud = try createAdapter(testing.allocator, "openai", null);
    defer cloud.deinit(testing.allocator);
    try testing.expectEqualStrings("openai", cloud.name);
}

test "a listing deadline override reaches the adapter config, and stays unset otherwise" {
    // The startup context-window probe (`core/context_window.zig`) is the one
    // caller that sets it: it runs before the first turn and must not inherit
    // the 600_000 ms floor the self-hosted adapters put on a GENERATION.
    var probe = try makeProviderConfig(testing.allocator, "openai-compatible", .{
        .timeout_ms = 60_000,
        .list_models_timeout_ms = 5_000,
    });
    defer probe.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 60_000), probe.timeout_ms);
    try testing.expectEqual(@as(?u32, 5_000), probe.toTypes().list_models_timeout_ms);

    // Every other caller leaves it unset, so `/model` and `zcode models` keep
    // the adapter's own timeout: those are user-initiated and may wait.
    var plain = try makeProviderConfig(testing.allocator, "openai-compatible", .{});
    defer plain.deinit(testing.allocator);
    try testing.expectEqual(@as(?u32, null), plain.toTypes().list_models_timeout_ms);
}
