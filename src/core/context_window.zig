//! The model catalog's context-window arithmetic, and the one place that
//! writes `cfg.model_context_window`.
//!
//! bench-r17: this used to live inside `src/repl_commands.zig`, which meant
//! the only caller that could reach it was the interactive `/model <id>`
//! switch handler. Every other path -- every `-p` run included -- left
//! `cfg.model_context_window` at the 200,000-token config default
//! (`core/config.zig`), and that number is not cosmetic:
//!
//!   * `src/sdk/output.zig` reports it as `contextWindow` in the headless
//!     `system:init` line, so a consumer reading the init line was told 200k
//!     by a session served 262,144;
//!   * `core/autocompact_threshold.zig` keys the compaction threshold off it,
//!     so auto-compaction fired ~24% early on a self-hosted endpoint that
//!     serves more than the default, and would have overflowed on one that
//!     serves less.
//!
//! Nothing here reaches the network or the REPL. `appendCatalogModel`'s
//! source tiering and `resolveForModel`'s `[1m]` layering are the whole
//! decision, and `applyToConfig` is the one write.

const std = @import("std");
const config_mod = @import("config.zig");
const env = @import("env.zig");
const model_alias = @import("model_alias.zig");

/// Turns the startup probe off. The probe is a `/v1/models` call on the
/// session's own endpoint before the first turn, so an operator whose gateway
/// answers that route slowly (or not at all, while still serving
/// `/chat/completions`) needs a way to skip it. Falsy or unset keeps it on.
pub const DISABLE_DISCOVERY_ENV = "ZCODE_DISABLE_CONTEXT_WINDOW_DISCOVERY";

pub fn discoveryDisabled() bool {
    return env.isTruthy(env.getenv(DISABLE_DISCOVERY_ENV));
}

/// One model the session could run, and the window it would get.
pub const CatalogItem = struct {
    id: []u8,
    context_window: usize,
};

pub fn freeCatalog(allocator: std.mem.Allocator, items: []CatalogItem) void {
    for (items) |item| allocator.free(item.id);
    allocator.free(items);
}

/// Where a catalog entry's context window came from, which is what
/// decides who wins when the same model id arrives twice.
pub const Source = enum {
    /// `model_context_window` from config: one global number attached to
    /// every id the configuration happens to name.
    configured,
    /// The provider's own `/v1/models` (or `/api/tags`) answer, but the
    /// window on it is the ADAPTER's fallback: no server field carried
    /// one. Every adapter has to write something (the Anthropic one
    /// reports 200_000 for every model, the OpenAI one 128_000), and
    /// that guess is not better information than the number the operator
    /// configured, so it does not displace it.
    discovered,
    /// Discovery, and the window came from a field the server reported
    /// for that model: vLLM's `max_model_len`, llama.cpp's
    /// `context_length`. This is the window the model is actually served
    /// with -- routinely smaller than the family's nominal one (a
    /// 262144-token model served with `--max-model-len 32768`) and
    /// routinely larger than the config default (a self-hosted 262144).
    /// It is the one case that outranks `.configured`.
    discovered_authoritative,
};

pub fn appendCatalogModel(
    allocator: std.mem.Allocator,
    list: *std.array_list.Managed(CatalogItem),
    model_id_raw: []const u8,
    context_window: usize,
    source: Source,
) !void {
    const model_id = std.mem.trim(u8, model_id_raw, " \t\r\n");
    if (model_id.len == 0) return;
    for (list.items) |*existing| {
        if (!std.mem.eql(u8, existing.id, model_id)) continue;
        // The active model is seeded from config before discovery runs,
        // so without this the server's own window was always dropped as
        // a duplicate and every discovered model reported the config
        // default instead.
        //
        // Only a window the server actually stated gets that privilege.
        // `applyToConfig` writes whatever wins here straight back into
        // `cfg.model_context_window`, which drives the compaction budget,
        // so letting an adapter's hardcoded fallback win would silently
        // shrink `model_context_window = …` to 200000 (anthropic) or
        // 128000 (openai) for any configured id that also shows up in
        // discovery.
        if (source == .discovered_authoritative and context_window > 0) existing.context_window = context_window;
        return;
    }
    try list.ensureUnusedCapacity(1);
    const dup_id = try allocator.dupe(u8, model_id);
    list.appendAssumeCapacity(.{
        .id = dup_id,
        .context_window = context_window,
    });
}

/// Resolve the context window for `model`, layering the `[1m]` long-context
/// suffix over the catalog (reference getContextWindowForModel,
/// utils/context.ts:51-98). The `[1m]` suffix wins over the catalog/hardcoded
/// default and yields 1,000,000 tokens; it honors the
/// CLAUDE_CODE_DISABLE_1M_CONTEXT switch via model_alias.has1mContext. Otherwise
/// the catalog entry's context_window is used; if the model is absent from the
/// catalog (or its entry is 0) the current window is preserved.
pub fn resolveForModel(model: []const u8, catalog: []const CatalogItem, current_window: usize) usize {
    if (model_alias.has1mContext(model)) return 1_000_000;
    for (catalog) |entry| {
        if (std.mem.eql(u8, entry.id, model)) {
            if (entry.context_window > 0) return entry.context_window;
            return current_window;
        }
    }
    // Model not found in catalog -- keep existing context_window.
    return current_window;
}

/// Write the window `model` resolves to into `cfg`, so the compaction budget
/// and the reported `contextWindow` describe the model this session is really
/// on. A model the catalog does not name leaves the current value alone.
///
/// The one refusal: a window that cannot hold what the config already
/// reserves. `config.validate` rejects
/// `reserved_output_tokens + reserved_reasoning_tokens > model_context_window`
/// at startup, and a discovered window smaller than the reservation would
/// walk the live config into exactly that state behind validation's back --
/// leaving the turn loop with a negative input budget. Keeping the old number
/// in that case is wrong by a little; applying the new one is broken by a lot.
pub fn applyToConfig(cfg: *config_mod.Config, model: []const u8, catalog: []const CatalogItem) void {
    const next = resolveForModel(model, catalog, cfg.model_context_window);
    if (next == cfg.model_context_window) return;
    const reserved = cfg.reserved_output_tokens + cfg.reserved_reasoning_tokens;
    if (next <= reserved) {
        std.log.warn(
            "context window for {s} is {d} tokens, which does not cover the configured reservation of {d}; keeping {d}",
            .{ model, next, reserved, cfg.model_context_window },
        );
        return;
    }
    cfg.model_context_window = next;
}

/// Can this provider's model listing report the window the model is ACTUALLY
/// SERVED with, rather than an adapter-side guess?
///
/// Only the OpenAI-shaped `/v1/models` reader parses a server-reported field
/// (`providers/openai.zig`'s `discoveredContextWindow`: vLLM's
/// `max_model_len`, llama.cpp's `context_length`, a gateway's
/// `context_window`), and only the providers built on it can therefore answer
/// `.discovered_authoritative`. Everywhere else a listing carries the
/// adapter's fallback, which is not better information than the number the
/// operator configured -- so a startup listing there would be a network call
/// that cannot change the answer.
///
/// The gate is therefore an exact list of the adapters that reach
/// `appendModelInfoOwnedWithWindowAuthority` with the bit set, which is the
/// two built on `providers/openai.zig`. It is NOT a hosted-vs-self-hosted
/// split: `openai` is on it because its base URL is routinely pointed at a
/// gateway or a vLLM `/v1` route (`OPENAI_BASE_URL`, `provider_base_url`),
/// and api.openai.com simply reports no window field, so the probe there
/// resolves to the configured number and costs one cached GET.
///
/// Everything else is off it because the call provably cannot change the
/// answer, not because it would be slow:
///
///   * `local`/`ollama` read Ollama's `/api/tags`, which carries no context
///     length at all (`/api/show` does, per model -- a separate feature);
///   * `groq` and `deepseek` stamp their own 128_000 / 64_000 on every id;
///   * `azure` has no listing route and answers from a static table.
///
/// All four land as `.discovered`, which `appendCatalogModel` refuses to let
/// displace `.configured`. Keeping them on the gate bought nothing and cost
/// blocking startup latency -- up to the 600_000 ms floor `local`'s adapter
/// puts on its timeout, against a host that silently drops packets.
pub fn providerReportsServedWindow(provider: []const u8) bool {
    return std.mem.eql(u8, provider, "openai") or
        std.mem.eql(u8, provider, "openai-compatible");
}

/// The probe's own deadline for its `/v1/models` GET, in milliseconds.
///
/// Handed to the adapter as `types.ProviderConfig.list_models_timeout_ms` so
/// it bypasses `providers/openai.zig`'s 600_000 ms `.compatible` floor --
/// that floor is sized for loading weights, and a model listing loads none.
/// Nothing touched the network before the first turn until this probe
/// existed, so its whole cost has to stay inside what a user would not
/// notice: a few seconds, once an hour (`providers/model_cache.zig`), and the
/// failure path is the configured window, which is where this started.
pub const PROBE_TIMEOUT_MS: u32 = 5_000;

const testing = std.testing;

test "context_window: a served window outranks the configured one, an adapter guess does not" {
    const alloc = testing.allocator;
    var catalog = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (catalog.items) |item| alloc.free(item.id);
        catalog.deinit();
    }

    // The measured case: `model_context_window = 200000` in config, a vLLM
    // endpoint reporting `max_model_len: 262144`.
    try appendCatalogModel(alloc, &catalog, "served-model", 200_000, .configured);
    try testing.expectEqual(@as(usize, 200_000), resolveForModel("served-model", catalog.items, 200_000));
    try appendCatalogModel(alloc, &catalog, "served-model", 262_144, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 262_144), resolveForModel("served-model", catalog.items, 200_000));

    // And downward, which is the direction that overflows rather than wastes:
    // the same model served with `--max-model-len 8192`.
    try appendCatalogModel(alloc, &catalog, "served-model", 8_192, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 8_192), resolveForModel("served-model", catalog.items, 200_000));

    // An adapter's own fallback is not information: it must not displace the
    // configured number.
    var guessed = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (guessed.items) |item| alloc.free(item.id);
        guessed.deinit();
    }
    try appendCatalogModel(alloc, &guessed, "claude-sonnet-4-6", 1_000_000, .configured);
    try appendCatalogModel(alloc, &guessed, "claude-sonnet-4-6", 200_000, .discovered);
    try testing.expectEqual(@as(usize, 1_000_000), resolveForModel("claude-sonnet-4-6", guessed.items, 200_000));
}

test "context_window: applyToConfig writes the served window and refuses one it cannot hold" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.model_context_window = 200_000;

    var catalog = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (catalog.items) |item| alloc.free(item.id);
        catalog.deinit();
    }
    try appendCatalogModel(alloc, &catalog, "served-model", 262_144, .discovered_authoritative);

    // A model the catalog does not name leaves the window alone.
    applyToConfig(&cfg, "some-other-model", catalog.items);
    try testing.expectEqual(@as(usize, 200_000), cfg.model_context_window);

    applyToConfig(&cfg, "served-model", catalog.items);
    try testing.expectEqual(@as(usize, 262_144), cfg.model_context_window);

    // A window below the configured reservation is refused rather than
    // applied: `config.validate` rejects that state at startup, so walking
    // the live config into it would leave the turn loop with no input budget.
    var tiny = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (tiny.items) |item| alloc.free(item.id);
        tiny.deinit();
    }
    try appendCatalogModel(alloc, &tiny, "served-model", 8, .discovered_authoritative);
    try testing.expect(cfg.reserved_output_tokens + cfg.reserved_reasoning_tokens > 8);
    applyToConfig(&cfg, "served-model", tiny.items);
    try testing.expectEqual(@as(usize, 262_144), cfg.model_context_window);
}

test "context_window: only the two adapters that can answer authoritatively are probed" {
    // The OpenAI-shaped reader is the only one that parses a server-reported
    // window, so these two are the only providers whose listing can change
    // the answer.
    try testing.expect(providerReportsServedWindow("openai"));
    try testing.expect(providerReportsServedWindow("openai-compatible"));

    // Everything else answers with the ADAPTER's fallback -- authority bit
    // clear -- which `appendCatalogModel` refuses to let displace the
    // configured number. A listing there is a network call that provably
    // cannot move `cfg.model_context_window`, so it must not be made.
    //
    // `local`/`ollama` were the expensive mistake: their adapter floors its
    // timeout at 600_000 ms, so a silently-dropping host turned a startup
    // nicety into a ten-minute stall before the first turn.
    try testing.expect(!providerReportsServedWindow("local"));
    try testing.expect(!providerReportsServedWindow("ollama"));
    try testing.expect(!providerReportsServedWindow("azure"));
    try testing.expect(!providerReportsServedWindow("azure-openai"));
    try testing.expect(!providerReportsServedWindow("groq"));
    try testing.expect(!providerReportsServedWindow("deepseek"));
    try testing.expect(!providerReportsServedWindow("anthropic"));
    try testing.expect(!providerReportsServedWindow("gemini"));
    try testing.expect(!providerReportsServedWindow("openrouter"));
    try testing.expect(!providerReportsServedWindow("mock"));
    try testing.expect(!providerReportsServedWindow(""));
}

test "context_window: the excluded providers are excluded because their listing cannot move the window" {
    // The proof behind the gate above, as arithmetic rather than assertion:
    // a listing whose authority bit is clear arrives as `.discovered`, and
    // `appendCatalogModel` leaves the configured entry standing -- so
    // `applyToConfig` is a no-op no matter what the server said.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.model_context_window = 200_000;

    var catalog = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (catalog.items) |item| alloc.free(item.id);
        catalog.deinit();
    }
    // `local`'s 32_768, `groq`'s 128_000, `deepseek`'s 64_000, `azure`'s
    // 128_000: all adapter-side constants, none of them authoritative.
    try appendCatalogModel(alloc, &catalog, "qwen2.5-coder", 200_000, .configured);
    try appendCatalogModel(alloc, &catalog, "qwen2.5-coder", 32_768, .discovered);
    applyToConfig(&cfg, "qwen2.5-coder", catalog.items);
    try testing.expectEqual(@as(usize, 200_000), cfg.model_context_window);
}

test "context_window: the probe's own deadline is far below the self-hosted generation floor" {
    // `providers/local.zig` and `providers/openai.zig`'s compatible flavor
    // both floor their GENERATION timeout at 600_000 ms, because a
    // self-hosted model loads weights on the first request. A `/v1/models`
    // GET does no such thing, and a startup nicety must not be able to
    // outlast the user's patience -- so the probe hands the adapter a
    // listing deadline of its own instead of inheriting that floor.
    try testing.expect(PROBE_TIMEOUT_MS > 0);
    try testing.expect(PROBE_TIMEOUT_MS <= 10_000);
}
