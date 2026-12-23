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
const autocompact_threshold = @import("autocompact_threshold.zig");

/// Turns the startup probe off. The probe is a `/v1/models` call on the
/// session's own endpoint before the first turn, so an operator whose gateway
/// answers that route slowly (or not at all, while still serving
/// `/chat/completions`) needs a way to skip it. Falsy or unset keeps it on.
pub const DISABLE_DISCOVERY_ENV = "ZCODE_DISABLE_CONTEXT_WINDOW_DISCOVERY";

pub fn discoveryDisabled() bool {
    return env.isTruthy(env.getenv(DISABLE_DISCOVERY_ENV));
}

/// "Override the context window size Claude Code assumes for the active
/// model. ... Use this when routing to a model through `ANTHROPIC_BASE_URL`
/// whose context window does not match the built-in size for its name"
/// (code.claude.com/docs/en/env-vars).
///
/// It is the only answer to the case nothing else can reach: a gateway or a
/// self-hosted endpoint that serves a SMALLER window than the id suggests and
/// reports nothing on `/v1/models`. Discovery cannot see such a limit --
/// "Claude Code can't detect a lower limit that the gateway or the server
/// behind it enforces" -- so without this reader a fleet behind one either
/// compacts far too late or sends a request the endpoint refuses.
pub const MAX_CONTEXT_TOKENS_ENV = "CLAUDE_CODE_MAX_CONTEXT_TOKENS";

/// The window `CLAUDE_CODE_MAX_CONTEXT_TOKENS` declares, or null when it is
/// unset, blank, not a number, or zero. A nonsense value is ignored rather
/// than fatal: it is ambient environment, not a command line, and the
/// documented fallback for an unusable value is the window the session would
/// otherwise have had.
pub fn declaredWindowFromEnv() ?usize {
    const raw = env.getenv(MAX_CONTEXT_TOKENS_ENV) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const parsed = std.fmt.parseInt(usize, trimmed, 10) catch return null;
    if (parsed == 0) return null;
    return parsed;
}

/// The Claude model-version stems zcode knows, as they appear inside a model
/// id. Recognition is what decides whether `CLAUDE_CODE_MAX_CONTEXT_TOKENS`
/// applies on its own, and the docs define it by what the id RESOLVES to:
/// "an ID that contains a Claude model name that Claude Code knows, such as
/// `anthropic/claude-opus-4-8`, `us.anthropic.claude-...-v1:0`, or the dated
/// `claude-sonnet-4-5@20250929`, resolves to that model"
/// (model-config, "Which IDs CLAUDE_CODE_MAX_CONTEXT_TOKENS applies to").
///
/// So the test is a substring one, not a prefix one -- a provider prefix, a
/// date suffix and a `v1:0` tail all leave the model name intact in the
/// middle. And it is a test against KNOWN names rather than against
/// `claude-`: the docs' own example of an id the variable applies to on its
/// own is `claude-sonnet-latest`, which starts with `claude-` and names no
/// model zcode knows.
///
/// Family-version granularity (`claude-opus-4`, not `claude-opus-4-6`)
/// because a gateway routinely extends the version with a release date, and
/// because a family version zcode does NOT know -- a model newer than this
/// build -- must stay unrecognised: that is the case the docs answer with
/// "run `claude update`", and the one where an operator's declared window is
/// the only correct number. The spellings are the ones the tree's own
/// catalogs name: `providers/anthropic.zig`'s advertised list,
/// `model_alias.zig`'s family defaults and retired-Opus remap, and
/// `model_fallback_suggestion.zig`'s chain.
const KNOWN_MODEL_STEMS = [_][]const u8{
    "claude-opus-4",
    "claude-opus-5",
    "claude-sonnet-4",
    "claude-sonnet-5",
    "claude-haiku-4",
    "claude-haiku-5",
    "claude-fable-5",
    "claude-3-opus",
    "claude-3-sonnet",
    "claude-3-haiku",
    "claude-3-5-sonnet",
    "claude-3-5-haiku",
    "claude-3-7-sonnet",
};

/// Does `model` resolve to a Claude model zcode knows?
///
/// Case-insensitive, because a provider's or gateway's spelling of a model id
/// is not ours to normalise (see `model_alias.zig`'s case note) and the docs
/// read `[1m]` "in any casing" for the neighbouring test.
pub fn recognizesModelId(model: []const u8) bool {
    const base = std.mem.trim(u8, model_alias.stripOneM(model), " \t\r\n");
    if (base.len == 0) return false;
    // A bare family alias names a model by definition: `model_alias.resolve`
    // turns it into one. Callers normally resolve before reaching here, so
    // this is the belt for one that did not.
    for (model_alias.MODEL_FAMILY_ALIASES) |alias| {
        if (std.ascii.eqlIgnoreCase(base, alias)) return true;
    }
    for (KNOWN_MODEL_STEMS) |stem| {
        if (std.ascii.findIgnoreCase(base, stem) != null) return true;
    }
    return false;
}

/// The declared window, when `CLAUDE_CODE_MAX_CONTEXT_TOKENS` applies to
/// `model` on its own -- otherwise null.
///
/// The docs split the variable three ways ("Which IDs
/// `CLAUDE_CODE_MAX_CONTEXT_TOKENS` applies to"):
///
///   * an id zcode does not recognise, with no `[1m]`: "the variable applies
///     on its own and proactive compaction continues at the declared window";
///   * an id zcode does not recognise WITH `[1m]`, in any casing: a 1M window
///     is assumed and "a value under 1M in the variable doesn't apply on its
///     own"; setting `CLAUDE_CODE_DISABLE_1M_CONTEXT=1` then "sizes the ID
///     like the same ID without `[1m]`, so `CLAUDE_CODE_MAX_CONTEXT_TOKENS`
///     applies". `model_alias.has1mContext` already answers that pair --
///     `resolveForModel`'s `[1m]` arm returns 1M ahead of this call and goes
///     silent once the disable switch is set -- so nothing here repeats it.
///   * an id that resolves to a model zcode knows: the variable "takes effect
///     only when you also set `DISABLE_COMPACT`, which disables all
///     compaction". For a recognised id zcode already knows the real window,
///     so an environment value that shrinks or stretches it is only safe once
///     nothing is deciding when to compact from that number -- which is
///     exactly what `DISABLE_COMPACT` guarantees
///     (`autocompact_threshold.compactionDisabledByEnv`). Without it the
///     variable is ignored and the model's own window stands.
pub fn declaredWindowFor(model: []const u8) ?usize {
    const declared = declaredWindowFromEnv() orelse return null;
    if (recognizesModelId(model) and !autocompact_threshold.compactionDisabledByEnv()) return null;
    return declared;
}

/// One model the session could run, and the window it would get.
pub const CatalogItem = struct {
    id: []u8,
    context_window: usize,
    /// Where `context_window` came from, kept so a later duplicate can be
    /// ranked against it rather than blindly overwriting it. Defaults to
    /// `.configured` so an item built by hand behaves as it always did.
    source: Source = .configured,
};

pub fn freeCatalog(allocator: std.mem.Allocator, items: []CatalogItem) void {
    for (items) |item| allocator.free(item.id);
    allocator.free(items);
}

/// Where a catalog entry's context window came from, which is what
/// decides who wins when the same model id arrives twice.
pub const Source = enum {
    /// `model_context_window` from config: one global number attached to
    /// every id the configuration happens to name. This is the tier the
    /// 200,000-token DEFAULT lands in, so it is not evidence about the
    /// endpoint and a window the server reported beats it.
    configured,
    /// The same number, but a human wrote it: `model_context_window = …`
    /// is present in a config file (`config.model_context_window_explicit`).
    ///
    /// bench-r19: the top tier. An operator who states the window is
    /// usually describing a limit discovery cannot see -- a proxy's own
    /// ceiling, a KV-cache budget, a deliberate margin under what the
    /// weights allow -- which is exactly the case the docs give
    /// `CLAUDE_CODE_MAX_CONTEXT_TOKENS` for ("Claude Code can't detect a
    /// lower limit that the gateway or the server behind it enforces").
    /// So `.discovered_authoritative` must not overwrite it, in either
    /// direction: a server advertising MORE than the operator allowed is
    /// the dangerous case, not the helpful one.
    configured_explicit,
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
        //
        // bench-r19: and not over `.configured_explicit`, which is a
        // number a human typed rather than the built-in default. The rule
        // is written so the ANSWER DOES NOT DEPEND ON ARRIVAL ORDER --
        // every caller happens to seed the configured tiers before
        // discovery today, and a future one that does not must not get a
        // different window.
        if (context_window == 0) return;
        switch (source) {
            // A number a human typed beats everything except another
            // such number: the first explicit mention of an id is the one
            // that named it. Only `model_context_window` reaches this
            // tier (via `configuredSource`), so in practice the repeats
            // are the same global number arriving for a second id.
            .configured_explicit => if (existing.source == .configured_explicit) return,
            // A window the server stated replaces anything weaker, and
            // replaces an earlier server-stated one too: two listings in
            // one catalog build (the active provider's, then a
            // cross-provider pass) mean the later read is the current
            // one. See the 262144-then-8192 case in the tests.
            .discovered_authoritative => if (existing.source == .configured_explicit) return,
            // Neither a repeat of the configured default nor an adapter's
            // own guess is new information about this id.
            .configured, .discovered => return,
        }
        existing.context_window = context_window;
        existing.source = source;
        return;
    }
    try list.ensureUnusedCapacity(1);
    const dup_id = try allocator.dupe(u8, model_id);
    list.appendAssumeCapacity(.{
        .id = dup_id,
        .context_window = context_window,
        .source = source,
    });
}

/// The tier `cfg.model_context_window` enters a catalog at: the top one
/// when a config file actually names it, the ordinary configured tier
/// when it is the built-in default. Every caller that seeds a catalog
/// with the configured window goes through this rather than writing
/// `.configured` by hand, so the two cannot drift apart.
pub fn configuredSource(cfg: *const config_mod.Config) Source {
    return if (cfg.model_context_window_explicit) .configured_explicit else .configured;
}

/// Resolve the context window for `model`, layering the `[1m]` long-context
/// suffix over the catalog (reference getContextWindowForModel,
/// utils/context.ts:51-98). The `[1m]` suffix wins over the catalog/hardcoded
/// default and yields 1,000,000 tokens; it honors the
/// CLAUDE_CODE_DISABLE_1M_CONTEXT switch via model_alias.has1mContext.
///
/// Then `CLAUDE_CODE_MAX_CONTEXT_TOKENS`, where it applies (see
/// `declaredWindowFor`). It sits ABOVE the catalog, including the
/// `discovered_authoritative` tier, because it is the operator stating the
/// window their endpoint really serves for an id zcode cannot place -- the
/// case the docs give it ("Claude Code can't detect a lower limit that the
/// gateway or the server behind it enforces"), which a listing by definition
/// did not report. An explicit declaration outranks an inferred number.
///
/// Otherwise the catalog entry's context_window is used; if the model is
/// absent from the catalog (or its entry is 0) the current window is
/// preserved.
pub fn resolveForModel(model: []const u8, catalog: []const CatalogItem, current_window: usize) usize {
    if (model_alias.has1mContext(model)) return 1_000_000;
    if (declaredWindowFor(model)) |declared| return declared;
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

/// Pin every environment input this module's window arithmetic reads to
/// "unset", so a declared-window assertion does not depend on the environment
/// the test runner inherited (or on what an earlier test left behind).
fn pinWindowEnvUnsetForTest() !void {
    try env.setOverride(MAX_CONTEXT_TOKENS_ENV, "");
    try env.setOverride("CLAUDE_CODE_DISABLE_1M_CONTEXT", "");
    // `declaredWindowFor`'s recognised-id arm is gated on `DISABLE_COMPACT`,
    // so a developer who exports it must not change what these tests measure.
    try env.setOverride(autocompact_threshold.ENV_DISABLE_COMPACT, "");
}

test "context_window: recognition is by known model name, not by a claude- prefix" {
    // The ids the docs give as resolving to a model Claude Code knows: a
    // provider prefix, a Bedrock-shaped id, and a dated Agent Platform id.
    try testing.expect(recognizesModelId("claude-opus-4-6"));
    try testing.expect(recognizesModelId("anthropic/claude-opus-4-8"));
    try testing.expect(recognizesModelId("us.anthropic.claude-sonnet-4-5-20250929-v1:0"));
    try testing.expect(recognizesModelId("claude-sonnet-4-5@20250929"));
    // Casing is the provider's business, not ours.
    try testing.expect(recognizesModelId("Claude-Sonnet-4-6"));
    // The `[1m]` suffix is stripped before the test, so the same id with and
    // without it is the same model.
    try testing.expect(recognizesModelId("claude-opus-4-6[1m]"));

    // The docs' own example of an id the variable applies to ON ITS OWN. It
    // starts with `claude-` and names no model zcode knows, which is why a
    // prefix test would get this wrong.
    try testing.expect(!recognizesModelId("claude-sonnet-latest"));
    // A gateway alias, and a family version newer than this build.
    try testing.expect(!recognizesModelId("bench-gateway-model-v1"));
    try testing.expect(!recognizesModelId("my-gateway-opus"));
    try testing.expect(!recognizesModelId("claude-opus-9"));
    try testing.expect(!recognizesModelId(""));
}

test "context_window: CLAUDE_CODE_MAX_CONTEXT_TOKENS corrects the window an unrecognised id assumes" {
    try pinWindowEnvUnsetForTest();
    defer env.clearOverrides();

    const alloc = testing.allocator;
    var catalog = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (catalog.items) |item| alloc.free(item.id);
        catalog.deinit();
    }
    // The measured case: a gateway-shaped id behind `ANTHROPIC_BASE_URL`,
    // seeded into the catalog with the configured 200,000 as every startup
    // path does, against an endpoint that really serves 100,000.
    try appendCatalogModel(alloc, &catalog, "bench-gateway-model-v1", 200_000, .configured);
    try testing.expectEqual(@as(usize, 200_000), resolveForModel("bench-gateway-model-v1", catalog.items, 200_000));

    try env.setOverride(MAX_CONTEXT_TOKENS_ENV, "100000");
    try testing.expectEqual(@as(usize, 100_000), resolveForModel("bench-gateway-model-v1", catalog.items, 200_000));
    // With no catalog at all -- the provider whose listing reports no window,
    // which is the case the variable exists for.
    try testing.expectEqual(@as(usize, 100_000), resolveForModel("bench-gateway-model-v1", &.{}, 200_000));

    // It outranks a SERVED window too: an operator declaring the window is
    // more specific evidence than a listing, and the limit the docs describe
    // ("a lower limit that the gateway or the server behind it enforces") is
    // exactly the one no listing reported.
    try appendCatalogModel(alloc, &catalog, "bench-gateway-model-v1", 262_144, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 100_000), resolveForModel("bench-gateway-model-v1", catalog.items, 200_000));

    // An id that resolves to a model zcode knows keeps that model's window:
    // the docs gate that arm behind `DISABLE_COMPACT`, which is not set here.
    var known = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (known.items) |item| alloc.free(item.id);
        known.deinit();
    }
    try appendCatalogModel(alloc, &known, "claude-sonnet-4-6", 200_000, .configured);
    try testing.expectEqual(@as(usize, 200_000), resolveForModel("claude-sonnet-4-6", known.items, 200_000));
    // ...and takes the declared window once it is: "takes effect only when you
    // also set DISABLE_COMPACT, which disables all compaction".
    try env.setOverride(autocompact_threshold.ENV_DISABLE_COMPACT, "1");
    try testing.expectEqual(@as(usize, 100_000), resolveForModel("claude-sonnet-4-6", known.items, 200_000));
    try env.setOverride(autocompact_threshold.ENV_DISABLE_COMPACT, "");

    // An unusable value is ignored rather than fatal: the window falls back
    // to what the session would otherwise have had, which by now is the
    // served 262,144 appended just above.
    try env.setOverride(MAX_CONTEXT_TOKENS_ENV, "not-a-number");
    try testing.expectEqual(@as(usize, 262_144), resolveForModel("bench-gateway-model-v1", catalog.items, 200_000));
    try env.setOverride(MAX_CONTEXT_TOKENS_ENV, "0");
    try testing.expectEqual(@as(usize, 262_144), resolveForModel("bench-gateway-model-v1", catalog.items, 200_000));
    try env.setOverride(MAX_CONTEXT_TOKENS_ENV, "");
    try testing.expectEqual(@as(usize, 262_144), resolveForModel("bench-gateway-model-v1", catalog.items, 200_000));
}

test "context_window: an unrecognised [1m] id assumes 1M until 1M context is turned off" {
    try pinWindowEnvUnsetForTest();
    defer env.clearOverrides();

    try env.setOverride(MAX_CONTEXT_TOKENS_ENV, "400000");
    // "If Claude Code doesn't recognize the ID and the ID contains [1m] ...
    // Claude Code assumes a 1M window for it. A value under 1M in the
    // variable doesn't apply on its own."
    try testing.expectEqual(@as(usize, 1_000_000), resolveForModel("my-gateway-opus[1m]", &.{}, 200_000));

    // "To correct the window while keeping proactive compaction, also set
    // CLAUDE_CODE_DISABLE_1M_CONTEXT=1. With that variable set, Claude Code
    // sizes the ID like the same ID without [1m], so
    // CLAUDE_CODE_MAX_CONTEXT_TOKENS applies."
    try env.setOverride("CLAUDE_CODE_DISABLE_1M_CONTEXT", "1");
    try testing.expectEqual(@as(usize, 400_000), resolveForModel("my-gateway-opus[1m]", &.{}, 200_000));
}

test "context_window: a served window outranks the configured one, an adapter guess does not" {
    try pinWindowEnvUnsetForTest();
    defer env.clearOverrides();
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
    try pinWindowEnvUnsetForTest();
    defer env.clearOverrides();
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
    try pinWindowEnvUnsetForTest();
    defer env.clearOverrides();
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

test "context_window: a window the operator typed outranks the one the server reports" {
    // bench-r19. `appendCatalogModel` lets a server-reported window
    // overwrite the configured one, which is right for the 200,000-token
    // DEFAULT -- a self-hosted endpoint serving 262,144 should not be
    // held to it. It is wrong for a number a human wrote: an operator
    // who sets `model_context_window` is usually naming a limit
    // discovery cannot see (a proxy ceiling, a KV-cache budget), and the
    // dangerous direction is a server advertising MORE than they allowed.
    try pinWindowEnvUnsetForTest();
    defer env.clearOverrides();
    const alloc = testing.allocator;

    // The default tier: discovery wins, which is the round-17 behaviour
    // and the reason the probe exists.
    var defaulted = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (defaulted.items) |item| alloc.free(item.id);
        defaulted.deinit();
    }
    try appendCatalogModel(alloc, &defaulted, "served-model", 200_000, .configured);
    try appendCatalogModel(alloc, &defaulted, "served-model", 262_144, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 262_144), resolveForModel("served-model", defaulted.items, 200_000));

    // The explicit tier: the operator's number stands, in both
    // directions.
    var explicit = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (explicit.items) |item| alloc.free(item.id);
        explicit.deinit();
    }
    try appendCatalogModel(alloc, &explicit, "served-model", 32_000, .configured_explicit);
    try appendCatalogModel(alloc, &explicit, "served-model", 262_144, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 32_000), resolveForModel("served-model", explicit.items, 200_000));
    try appendCatalogModel(alloc, &explicit, "served-model", 8_192, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 32_000), resolveForModel("served-model", explicit.items, 200_000));
    try testing.expectEqual(Source.configured_explicit, explicit.items[0].source);

    // A model only discovery knows about is unaffected: the explicit
    // number was attached to an id, not to the session.
    try appendCatalogModel(alloc, &explicit, "other-model", 262_144, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 262_144), resolveForModel("other-model", explicit.items, 200_000));

    // Order-independence: the explicit tier wins whichever side arrives
    // first, so a caller that lists before it seeds the config gets the
    // same window as one that seeds first.
    var reversed = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (reversed.items) |item| alloc.free(item.id);
        reversed.deinit();
    }
    try appendCatalogModel(alloc, &reversed, "served-model", 262_144, .discovered_authoritative);
    try appendCatalogModel(alloc, &reversed, "served-model", 32_000, .configured_explicit);
    try testing.expectEqual(@as(usize, 32_000), resolveForModel("served-model", reversed.items, 200_000));

    // And the explicit tier beats the configured DEFAULT when the two
    // arrive for the same id, which is what a seed built before
    // `config_parse` saw the key followed by one built after it means.
    var per_id = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (per_id.items) |item| alloc.free(item.id);
        per_id.deinit();
    }
    try appendCatalogModel(alloc, &per_id, "served-model", 200_000, .configured);
    try appendCatalogModel(alloc, &per_id, "served-model", 262_144, .configured_explicit);
    try testing.expectEqual(@as(usize, 262_144), resolveForModel("served-model", per_id.items, 200_000));
}

test "context_window: configuredSource reads the explicit bit, not the value" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    // A freshly built Config carries the built-in default, which is not
    // a statement about anybody's endpoint.
    try testing.expect(!cfg.model_context_window_explicit);
    try testing.expectEqual(Source.configured, configuredSource(&cfg));

    // Setting the SAME number explicitly is still explicit: the operator
    // pinning 200,000 for a server that advertises 262,144 means it.
    cfg.model_context_window_explicit = true;
    try testing.expectEqual(Source.configured_explicit, configuredSource(&cfg));
}

test "context_window: applyToConfig leaves an explicitly configured window alone" {
    try pinWindowEnvUnsetForTest();
    defer env.clearOverrides();
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.model_context_window = 32_000;
    cfg.model_context_window_explicit = true;

    var catalog = std.array_list.Managed(CatalogItem).init(alloc);
    defer {
        for (catalog.items) |item| alloc.free(item.id);
        catalog.deinit();
    }
    // Seeded exactly as the startup probe seeds it.
    try appendCatalogModel(alloc, &catalog, "served-model", cfg.model_context_window, configuredSource(&cfg));
    try appendCatalogModel(alloc, &catalog, "served-model", 262_144, .discovered_authoritative);

    applyToConfig(&cfg, "served-model", catalog.items);
    try testing.expectEqual(@as(usize, 32_000), cfg.model_context_window);
}
