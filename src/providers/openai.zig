const std = @import("std");
const clock = @import("../core/clock.zig");
const std_io = @import("../core/std_io.zig");
const types = @import("../core/types.zig");
const common = @import("common.zig");
/// Request-body strings go through `json_text`, never `std.json.fmt`:
/// `std.json.fmt` serialises a `[]const u8` that is not valid UTF-8 as a
/// JSON array of byte integers, which is an invalid request body (HTTP 400)
/// the moment a tool returns a stray byte. See `core/json_text.zig`.
const json_text = @import("../core/json_text.zig");
const tokenizer = @import("../core/tokenizer.zig");
const circuit_breaker = @import("circuit_breaker.zig");
const parse_helpers = @import("../core/parse_helpers.zig");
const extractors = @import("extractors.zig");
const egress = @import("../core/egress.zig");

/// Which endpoint this adapter is pointed at. Both speak
/// `/v1/chat/completions`, which is why they share every request
/// builder below; what differs is what may be assumed about the peer.
///
///   `.cloud`      -- OpenAI itself, or any provider reached over the
///                    internet. HTTPS is mandatory and an API key is
///                    mandatory.
///   `.compatible` -- a server the operator named: vLLM, llama.cpp,
///                    LM Studio, a gateway. Plaintext http:// is
///                    permitted when the host turns out to be on the
///                    operator's own machine or network (see
///                    `core/private_net.zig`), and no API key is
///                    required, because these servers overwhelmingly
///                    ship without one.
pub const Flavor = enum {
    cloud,
    compatible,

    fn providerName(self: Flavor) []const u8 {
        return switch (self) {
            .cloud => "openai",
            .compatible => "openai-compatible",
        };
    }

    /// The egress policy requests from this flavor are checked against.
    /// Only `.compatible` carries the private-LAN plaintext grant, so
    /// pointing OPENAI_BASE_URL at http:// still refuses -- an operator
    /// has to say which endpoint is the on-prem one.
    fn egressPolicy(self: Flavor) egress.Policy {
        return switch (self) {
            .cloud => .{},
            .compatible => .{ .allow_private_network_plaintext = true },
        };
    }
};

/// WHOSE catalog a `/v1/models` body is, which is a different question
/// from `Flavor` and the one that decides whether a model id may be
/// filtered.
///
///   `.openai_hosted`   -- api.openai.com itself. Its catalog mixes chat
///                         models with embeddings, audio, image and
///                         moderation models, the names are OpenAI's own
///                         and known, and `isLikelyChatModel` can
///                         therefore prune it safely.
///   `.operator_named`  -- any other origin: vLLM, llama.cpp, LM Studio,
///                         Ollama's compat route, an OpenRouter-shaped
///                         gateway, a corporate proxy. The ids are
///                         whatever the operator named their weights, so
///                         no heuristic can place them and every id the
///                         server lists is one it serves.
///
/// bench-r19: this split is the whole bug. The filter used to key off
/// `Flavor`, so pointing the `openai` provider at a vLLM server --
/// `OPENAI_BASE_URL` / `provider_base_url`, which is the documented way
/// to route Claude-Code-shaped tools at a self-hosted endpoint -- ran a
/// hosted-OpenAI name heuristic over the operator's own model ids. A
/// name like `zephyr-9.9-flash` matches no prefix and carries no `/` and
/// no `:`, so a perfectly well-formed one-model vLLM listing filtered
/// down to zero, reported `error.NoModels` as a PARSE failure on every
/// single run, and fell back to advertising `gpt-4.1` for a server that
/// has never served it. The window the server reported
/// (`max_model_len: 262144`) went with it, so the session kept the
/// 200,000-token config default for its compaction threshold, its status
/// line and `modelUsage.contextWindow`.
pub const Catalog = enum { openai_hosted, operator_named };

/// The host part of `url`, lowercase-comparable, with any scheme,
/// userinfo, port and path removed. Empty when there is nothing to take.
fn urlHost(url: []const u8) []const u8 {
    var rest = std.mem.trim(u8, url, " \t\r\n");
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    if (std.mem.indexOfScalar(u8, rest, '/')) |i| rest = rest[0..i];
    // Credentials in the authority, if any, precede the host.
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |i| rest = rest[i + 1 ..];
    // A bracketed IPv6 literal keeps its brackets and cannot have its
    // colons mistaken for a port separator.
    if (std.mem.startsWith(u8, rest, "[")) {
        if (std.mem.indexOfScalar(u8, rest, ']')) |i| return rest[0 .. i + 1];
        return rest;
    }
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |i| rest = rest[0..i];
    return rest;
}

/// Which catalog the endpoint at `base_url` is serving.
///
/// Only OpenAI's own API host counts as hosted. Anything else -- a
/// gateway that proxies OpenAI included -- is operator-named: a proxy is
/// free to expose a renamed or trimmed catalog, and the operator who
/// pointed zcode at it is the one who knows what it serves.
fn catalogFor(base_url: []const u8) Catalog {
    const host = urlHost(base_url);
    if (host.len == 0) return .operator_named;
    if (std.ascii.eqlIgnoreCase(host, "api.openai.com")) return .openai_hosted;
    return .operator_named;
}

/// What an OpenAI-compatible server gets in its Authorization header
/// when no key is configured. vLLM, llama.cpp and LM Studio ignore the
/// header entirely unless started with `--api-key`; sending a fixed
/// placeholder keeps one code path instead of a conditional header, and
/// it is the same string the OpenAI SDK users of these servers pass as
/// their key.
pub const no_key_placeholder = "none";

const OpenAIAdapter = struct {
    flavor: Flavor,
    api_key: ?[]u8,
    base_url: []u8,
    timeout_ms: u32,
    list_models_timeout_ms: ?u32,
    retry_count: u8,
    cb: circuit_breaker.CircuitBreaker,

    /// The deadline for a `/v1/models` GET.
    ///
    /// Normally the generation timeout -- a user asking `/model` or
    /// `zcode models` is willing to wait as long as a turn takes. A caller
    /// that is NOT being waited on (the startup context-window probe) hands
    /// down a shorter one, and it is honoured verbatim: the `.compatible`
    /// floor below exists for weight loading, which a listing never does.
    fn listTimeoutMs(self: *const OpenAIAdapter) u32 {
        return self.list_models_timeout_ms orelse self.timeout_ms;
    }

    /// The credential for the Authorization header, or
    /// `error.MissingApiKey` when this flavor requires one and has none.
    fn credential(self: *const OpenAIAdapter) error{MissingApiKey}![]const u8 {
        if (self.api_key) |key| return key;
        return switch (self.flavor) {
            .cloud => error.MissingApiKey,
            .compatible => no_key_placeholder,
        };
    }
};

pub fn create(allocator: std.mem.Allocator, cfg: types.ProviderConfig) !types.ProviderAdapter {
    return createWithFlavor(allocator, cfg, .cloud);
}

/// The `openai-compatible` provider: same wire protocol, different
/// assumptions about the peer. See `Flavor`.
pub fn createCompatible(allocator: std.mem.Allocator, cfg: types.ProviderConfig) !types.ProviderAdapter {
    return createWithFlavor(allocator, cfg, .compatible);
}

pub fn createWithFlavor(allocator: std.mem.Allocator, cfg: types.ProviderConfig, flavor: Flavor) !types.ProviderAdapter {
    const adapter = try allocator.create(OpenAIAdapter);
    errdefer allocator.destroy(adapter);

    const base_url = if (cfg.base_url) |v|
        try normalizeBaseUrl(allocator, v)
    else switch (flavor) {
        .cloud => try allocator.dupe(u8, "https://api.openai.com"),
        // No sensible default exists for "some server on your network";
        // the operator names it with OPENAI_COMPAT_BASE_URL or
        // provider_base_url. Loopback is the one guess worth making,
        // since every one of these servers binds it by default.
        .compatible => try allocator.dupe(u8, "http://127.0.0.1:8000"),
    };
    errdefer allocator.free(base_url);

    adapter.* = .{
        .flavor = flavor,
        .api_key = if (cfg.api_key) |key| try allocator.dupe(u8, key) else null,
        .base_url = base_url,
        .timeout_ms = switch (flavor) {
            .cloud => cfg.timeout_ms,
            // A self-hosted model loads weights on the first request and
            // generates on hardware nobody sized for latency. Same
            // floor the `local` provider uses, for the same reason.
            .compatible => @max(cfg.timeout_ms, 600_000),
        },
        // Deliberately outside the floor above: a listing loads no weights.
        .list_models_timeout_ms = cfg.list_models_timeout_ms,
        .retry_count = cfg.retry_count,
        .cb = circuit_breaker.CircuitBreaker.init(5, 30),
    };

    return .{
        .name = flavor.providerName(),
        .ctx = adapter,
        .vtable = &vtable,
    };
}

/// Reduce a configured base URL to the form the endpoint builders below
/// expect: an origin (plus any gateway path prefix) with no trailing
/// slash and no trailing `/v1`.
///
/// Every published example of these servers writes the base URL WITH the
/// version segment -- `http://host:8080/v1` is what vLLM prints, what
/// the OpenAI SDK wants, and what `OPENAI_BASE_URL` means to most other
/// tools -- while zcode appends `/v1/chat/completions` itself. Taking
/// the value literally produced `/v1/v1/chat/completions` and a 404 that
/// looked like a broken server, so both spellings have to mean the same
/// thing. A gateway prefix survives: `https://gw/openai/v1` becomes
/// `https://gw/openai`, and the endpoint is `https://gw/openai/v1/...`.
fn normalizeBaseUrl(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var trimmed = std.mem.trim(u8, raw, " \t\r\n");
    while (std.mem.endsWith(u8, trimmed, "/")) trimmed = trimmed[0 .. trimmed.len - 1];
    if (std.mem.endsWith(u8, trimmed, "/v1")) {
        trimmed = trimmed[0 .. trimmed.len - "/v1".len];
        while (std.mem.endsWith(u8, trimmed, "/")) trimmed = trimmed[0 .. trimmed.len - 1];
    }
    return allocator.dupe(u8, trimmed);
}

const vtable = types.ProviderAdapter.VTable{
    .deinit = deinit,
    .listModels = listModels,
    .send = send,
    .stream = stream,
    .healthcheck = healthcheck,
    .stream_live = streamLive,
};

fn deinit(ctx: *anyopaque, allocator: std.mem.Allocator) void {
    const self: *OpenAIAdapter = @ptrCast(@alignCast(ctx));
    if (self.api_key) |key| allocator.free(key);
    allocator.free(self.base_url);
    allocator.destroy(self);
}

/// Has this process already warned that model discovery failed?
///
/// bench-r19: a custom endpoint whose model ids zcode cannot place is the
/// NORMAL case for a self-hosted server, and it used to put a `warn` line
/// on stderr for every single invocation -- so `zcode -p` could not be
/// used in a pipeline without filtering zcode's own noise, and the line
/// cried wolf about a body that had parsed perfectly. A genuine failure
/// (the endpoint is unreachable, or answers something that is not an
/// OpenAI model list) is still worth saying, once, with the reason;
/// repeating it per listing inside one session tells the operator
/// nothing new. Per PROCESS rather than per adapter, because a session
/// builds a fresh adapter for the startup probe, for `/model` and for
/// each `zcode models`, all against the same endpoint.
///
/// Plain `var`, like `agent_runtime.startup_context_window_probed`: the
/// only race two threads can lose here is emitting the warning twice.
var discovery_warning_emitted: bool = false;

/// Reset the once-per-session latch. Tests only.
fn resetDiscoveryWarningForTest() void {
    discovery_warning_emitted = false;
}

fn warnDiscoveryOnce(flavor: Flavor, stage: []const u8, err: anyerror) void {
    if (discovery_warning_emitted) return;
    discovery_warning_emitted = true;
    std.log.warn(
        "{s}: model discovery {s}: {s}; using the configured model and context window instead",
        .{ flavor.providerName(), stage, @errorName(err) },
    );
}

fn listModels(ctx: *anyopaque, allocator: std.mem.Allocator) ![]types.ModelInfo {
    const self: *OpenAIAdapter = @ptrCast(@alignCast(ctx));
    const catalog = catalogFor(self.base_url);

    // `.cloud` with no key cannot discover anything, so it does not try.
    // `.compatible` always tries: these servers answer /v1/models
    // unauthenticated, and it is the only way to learn the model id and
    // the context window the operator actually loaded.
    const key = self.credential() catch return staticModels(allocator, self.flavor, catalog);

    const auth = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{key});
    defer allocator.free(auth);

    const endpoint = try std.fmt.allocPrint(allocator, "{s}/v1/models", .{self.base_url});
    defer allocator.free(endpoint);

    const raw = common.callHttpWithPolicy(allocator, .GET, endpoint, &.{auth}, null, self.listTimeoutMs(), self.flavor.egressPolicy()) catch |err| {
        // Genuine failure: nothing came back at all.
        warnDiscoveryOnce(self.flavor, "failed", err);
        return staticModels(allocator, self.flavor, catalog);
    };
    {
        defer allocator.free(raw);
        if (parseDiscoveredModels(allocator, raw, self.flavor, catalog)) |models| return models else |err| switch (err) {
            // The body WAS an OpenAI model list; it just named nothing
            // this endpoint can be used with. That is a fact about the
            // server, not a failure of discovery, and on an endpoint
            // serving one unknown model it was the common case.
            error.NoModels => std.log.debug(
                "{s}: /v1/models listed no usable model",
                .{self.flavor.providerName()},
            ),
            // Non-JSON, or JSON that is not a model list: an HTML error
            // page from a proxy, a login redirect, a bare `{}`.
            else => warnDiscoveryOnce(self.flavor, "could not parse the /v1/models response", err),
        }
    }

    return staticModels(allocator, self.flavor, catalog);
}

fn send(ctx: *anyopaque, allocator: std.mem.Allocator, request: types.ModelRequest) !types.ModelResponse {
    const self: *OpenAIAdapter = @ptrCast(@alignCast(ctx));

    const key = try self.credential();
    const auth = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{key});
    defer allocator.free(auth);

    var body_buf = std_io.StringBuilder.init(allocator);
    defer body_buf.deinit();

    const tuning = modelTuning(request.model, request.temperature);
    const w = body_buf.writer();
    try w.writeAll("{\"model\":");
    try w.print("{f}", .{json_text.fmt(common.wireModelId(request.model))});
    try w.writeAll(",\"messages\":");
    try common.writeMultiTurnMessages(w, &request);
    try w.print(",\"max_tokens\":{d}", .{request.max_output_tokens});
    try w.print(",\"temperature\":{d:.3}", .{tuning.temperature});
    if (tuning.disable_thinking) {
        try w.writeAll(",\"thinking\":{\"type\":\"disabled\"}");
    }
    try w.writeAll("}");

    // If the user has explicitly set /effort, splice the field into the
    // JSON body just before its closing brace. Only OpenAI's o-series and
    // gpt-5 family accept reasoning_effort today, so we only inject when
    // the model name looks like a reasoning model AND the user has
    // explicitly opted in via /effort (default `.auto` leaves the body
    // untouched so non-reasoning models like gpt-4o don't get hit with
    // a field the API will reject).
    try appendReasoningEffortIfNeeded(&body_buf, request);

    // Inject native tools array into request body for function calling
    common.appendToolsAndChoiceToBody(&body_buf, request.tool_schemas, request.tool_choice);
    common.appendResponseSchemaToBody(&body_buf, request.response_schema, request.response_schema_name);

    const endpoint = try std.fmt.allocPrint(allocator, "{s}/v1/chat/completions", .{self.base_url});
    defer allocator.free(endpoint);

    var retries: u8 = 0;
    while (true) {
        if (retries > 0) try common.checkCancelled();
        if (!self.cb.allowRequest()) return error.CircuitBreakerOpen;

        const raw = common.callHttpJsonForGenerationWithPolicy(allocator, endpoint, &.{auth}, body_buf.items(), self.timeout_ms, self.flavor.egressPolicy()) catch |err| {
            self.cb.recordFailure();
            // The documented contract, not a guess: the failed response's own
            // `x-should-retry` decides whether to come back at all, and
            // `retry-after` decides when (`common.adapterRetryDelayMs`).
            // The error we caught is a plain Zig error and cannot carry
            // the headers, so they come from the per-request stash the
            // transport fills on every >= 400 response.
            const response_headers = common.lastResponseHeaders();
            if (!common.shouldRetryHttpErrorWithHeaders(err, response_headers) or retries >= self.retry_count) return err;
            const delay_ms = common.adapterRetryDelayMs(response_headers, retries, err);
            // repl-ux-04: drive the interactive spinner's escalating retry
            // status line (no-op when no turn reporter is registered, e.g.
            // headless/background calls).
            common.notifyRetryStatus(delay_ms, retries + 1);
            clock.sleepNanos(delay_ms * std.time.ns_per_ms);
            std.log.warn("{s}: request failed ({s}), retry {d}/{d}", .{ self.flavor.providerName(), @errorName(err), retries + 1, self.retry_count });
            retries += 1;
            continue;
        };
        self.cb.recordSuccess();

        // Some openai-compatible endpoints (notably kimi/moonshot)
        // return HTTP 200 with an error envelope when the upstream
        // engine is overloaded:
        //   {"error":{"message":"The engine is currently overloaded,
        //   please try again later"}}
        // Without this guard, extractFirstTextOrDupeRaw would dupe
        // the raw body, see text.len > 0, and exit the retry loop
        // immediately -- the user has to retype every prompt and
        // gets the same error each time. Classify the body before
        // doing any text extraction so we can retry transparently.
        const err_kind = common.classifyErrorBody(allocator, raw);
        if (err_kind == .retryable and retries < self.retry_count) {
            // No headers: this branch is a 200 whose BODY carried the error,
            // so the transport stashed nothing, and a `retry-after`
            // left over from an earlier failed attempt would be stale.
            // The shared schedule (and its jitter) still applies.
            const delay_ms = common.adapterRetryDelayMs(&.{}, retries, null);
            // repl-ux-04: drive the interactive spinner's escalating retry
            // status line (no-op when no turn reporter is registered, e.g.
            // headless/background calls).
            common.notifyRetryStatus(delay_ms, retries + 1);
            std.log.warn(
                "{s}: provider returned retryable error body, retry {d}/{d} after {d}ms",
                .{ self.flavor.providerName(), retries + 1, self.retry_count, delay_ms },
            );
            allocator.free(raw);
            clock.sleepNanos(delay_ms * std.time.ns_per_ms);
            retries += 1;
            continue;
        }

        const text = try common.extractFirstTextOrDupeRaw(allocator, raw);

        // Extract native tool_calls from API response (OpenAI function calling)
        const native_tool_calls = common.extractNativeToolCalls(allocator, raw);
        const truncated = common.isResponseTruncated(allocator, raw);
        const reasoning_text = extractors.extractReasoningText(allocator, raw) catch try allocator.dupe(u8, "");

        if (text.len > 0 or native_tool_calls.len > 0 or retries >= self.retry_count) {
            const usage = common.extractTokenUsage(allocator, raw);
            return .{
                .raw = raw,
                .text = text,
                .usage_input_tokens = usage.input_tokens orelse (tokenizer.estimateText("openai", request.model, request.system_prompt) + tokenizer.estimateText("openai", request.model, request.prompt)),
                .usage_output_tokens = usage.output_tokens orelse tokenizer.estimateText("openai", request.model, text),
                .tool_calls_json = native_tool_calls,
                .truncated = truncated,
                .reasoning_text = reasoning_text,
            };
        }

        allocator.free(raw);
        allocator.free(text);
        if (native_tool_calls.len > 0) allocator.free(native_tool_calls);
        allocator.free(reasoning_text);
        retries += 1;
    }
}

fn stream(ctx: *anyopaque, allocator: std.mem.Allocator, request: types.ModelRequest) ![]const u8 {
    const self: *OpenAIAdapter = @ptrCast(@alignCast(ctx));

    const key = try self.credential();
    const auth = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{key});
    defer allocator.free(auth);

    var body_buf = std_io.StringBuilder.init(allocator);
    defer body_buf.deinit();

    const tuning = modelTuning(request.model, request.temperature);
    const w = body_buf.writer();
    try w.writeAll("{\"model\":");
    try w.print("{f}", .{json_text.fmt(common.wireModelId(request.model))});
    try w.writeAll(",\"messages\":");
    try common.writeMultiTurnMessages(w, &request);
    try w.print(",\"max_tokens\":{d}", .{request.max_output_tokens});
    try w.print(",\"temperature\":{d:.3}", .{tuning.temperature});
    if (tuning.disable_thinking) {
        try w.writeAll(",\"thinking\":{\"type\":\"disabled\"}");
    }
    try w.writeAll(common.openai_stream_body_tail);

    try appendReasoningEffortIfNeeded(&body_buf, request);
    common.appendToolsAndChoiceToBody(&body_buf, request.tool_schemas, request.tool_choice);
    common.appendResponseSchemaToBody(&body_buf, request.response_schema, request.response_schema_name);

    const endpoint = try std.fmt.allocPrint(allocator, "{s}/v1/chat/completions", .{self.base_url});
    defer allocator.free(endpoint);

    return common.callHttpJsonStreamWithPolicy(allocator, endpoint, &.{auth}, body_buf.items(), self.timeout_ms, self.flavor.egressPolicy());
}

fn streamLive(ctx: *anyopaque, allocator: std.mem.Allocator, request: types.ModelRequest, chunk_cb: ?common.StreamChunkCallback) ![]const u8 {
    const self: *OpenAIAdapter = @ptrCast(@alignCast(ctx));

    // The breaker gate `send` has always had. Streaming has no retry loop
    // under it, so without this the breaker could neither open on a dead
    // endpoint nor record the success that closes it again -- and since a
    // headless run streams, that was every request in `-p` mode.
    try common.allowStreamRequest(&self.cb);

    const key = try self.credential();
    const auth = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{key});
    defer allocator.free(auth);

    var body_buf = std_io.StringBuilder.init(allocator);
    defer body_buf.deinit();

    const tuning = modelTuning(request.model, request.temperature);
    const w = body_buf.writer();
    try w.writeAll("{\"model\":");
    try w.print("{f}", .{json_text.fmt(common.wireModelId(request.model))});
    try w.writeAll(",\"messages\":");
    try common.writeMultiTurnMessages(w, &request);
    try w.print(",\"max_tokens\":{d}", .{request.max_output_tokens});
    try w.print(",\"temperature\":{d:.3}", .{tuning.temperature});
    if (tuning.disable_thinking) {
        try w.writeAll(",\"thinking\":{\"type\":\"disabled\"}");
    }
    try w.writeAll(common.openai_stream_body_tail);

    try appendReasoningEffortIfNeeded(&body_buf, request);
    common.appendToolsAndChoiceToBody(&body_buf, request.tool_schemas, request.tool_choice);
    common.appendResponseSchemaToBody(&body_buf, request.response_schema, request.response_schema_name);

    const endpoint = try std.fmt.allocPrint(allocator, "{s}/v1/chat/completions", .{self.base_url});
    defer allocator.free(endpoint);

    return common.recordStreamOutcome(&self.cb, common.callHttpJsonStreamWithCallbackAndPolicy(allocator, endpoint, &.{auth}, body_buf.items(), self.timeout_ms, chunk_cb, self.flavor.egressPolicy()));
}

fn healthcheck(ctx: *anyopaque, allocator: std.mem.Allocator) !void {
    const self: *OpenAIAdapter = @ptrCast(@alignCast(ctx));
    _ = try self.credential();
    const models = try listModels(ctx, allocator);
    defer freeModelInfos(allocator, models);
}

/// What a listing falls back to when discovery could not answer.
///
/// `.openai_hosted` has an honest built-in list: those two ids exist on
/// api.openai.com whatever the listing said. Nowhere else does. An
/// operator-named endpoint serves what the operator loaded, so naming
/// `gpt-4.1` there is not a conservative default but a wrong answer:
/// `/model` offers a model that cannot exist, and -- the way this was
/// actually found -- `core/context_window.zig`'s startup probe gets a
/// catalog that does not contain the session's own model id, so the
/// window the server reported never reaches `cfg.model_context_window`.
/// An empty list leaves `/model` and `zcode models` saying nothing was
/// discovered, which is true.
fn fallbackCatalogIsHonest(flavor: Flavor, catalog: Catalog) bool {
    return flavor == .cloud and catalog == .openai_hosted;
}

const freeModelInfos = common.freeModelInfos;

/// What the cloud provider's own models carry when nothing was
/// discovered.
const default_context_window: usize = 128_000;

/// How many models one `/v1/models` answer may contribute. The tree-wide
/// bound (every adapter carries the same 64) on a listing that is, in
/// principle, as long as the server cares to make it.
const max_discovered_models: usize = 64;

/// The largest context window a `/v1/models` entry is believed to be
/// reporting.
///
/// This number leaves the adapter: `appendModelInfoOwnedWithWindowAuthority`
/// marks it authoritative, `context_window.appendCatalogModel` lets it beat
/// the configured default, `applyToConfig` writes it into
/// `cfg.model_context_window` -- and from there `prompt_engine.getCharBudget`
/// multiplies it by `CHARS_PER_TOKEN` in plain `usize` arithmetic. A body
/// claiming `max_model_len: 5000000000000000000` would therefore panic on the
/// first prompt build under ReleaseSafe and wrap to a nonsense skill-listing
/// budget under ReleaseFast, before the session's first turn.
///
/// 64Mi tokens is three orders of magnitude above the longest window any
/// server really serves (the 10M-token frontier models included), so nothing
/// real is refused; above it the configured window simply stands. It is a
/// sanity bound on a value the endpoint controls, not a product limit.
const max_discovered_context_window: usize = 1 << 26;

fn staticModels(allocator: std.mem.Allocator, flavor: Flavor, catalog: Catalog) ![]types.ModelInfo {
    var out = std.array_list.Managed(types.ModelInfo).init(allocator);
    errdefer common.freeAndDeinitModelList(&out, allocator);
    if (!fallbackCatalogIsHonest(flavor, catalog)) return out.toOwnedSlice();
    try common.appendModelInfoOwned(allocator, &out, "gpt-4.1", "openai", default_context_window);
    try common.appendModelInfoOwned(allocator, &out, "gpt-4.1-mini", "openai", default_context_window);
    return out.toOwnedSlice();
}

/// Read the standard `/v1/models` list shape, tolerantly.
///
/// The only fields this needs are `data` and each entry's `id`, both of
/// which every OpenAI-compatible server publishes. Everything else an
/// entry carries -- vLLM's `root`/`parent`/`permission[]`, llama.cpp's
/// `meta`, a gateway's pricing block -- is ignored rather than refused,
/// and an entry that is unusable (not an object, no string `id`) is
/// skipped rather than failing the whole listing: one malformed row in a
/// hundred must not cost the other ninety-nine.
fn parseDiscoveredModels(
    allocator: std.mem.Allocator,
    json: []const u8,
    flavor: Flavor,
    catalog: Catalog,
) ![]types.ModelInfo {
    var parsed = try parse_helpers.parseJsonBounded(std.json.Value, allocator, json);
    defer parsed.deinit();

    // `{"object":"list","data":[...]}` is the documented shape. A bare
    // top-level array is accepted too: some gateways answer that way,
    // and the entries inside are identical.
    const entries = switch (parsed.value) {
        .array => |items| items.items,
        .object => |obj| blk: {
            const data = obj.get("data") orelse return error.InvalidResponse;
            if (data != .array) return error.InvalidResponse;
            break :blk data.array.items;
        },
        else => return error.InvalidResponse,
    };

    var out = std.array_list.Managed(types.ModelInfo).init(allocator);
    errdefer common.freeAndDeinitModelList(&out, allocator);

    // How the cap is shared out, decided before a single row is kept.
    //
    // bench-r19 fix-up: the name prune applies to `api.openai.com` only,
    // which is right -- but a proxy or gateway fronting OpenAI's real
    // catalog is operator-named, so its listing now arrives unpruned and
    // `max_discovered_models` used to truncate it in SERVER order. OpenAI
    // lists embedding, audio, image, moderation and legacy base models
    // alongside the chat ones, so those took slots and a `gpt-*` id the
    // operator had configured could fall off the end: missing from
    // `zcode models` and `/model`, and missing from the catalog the
    // startup probe matches `cfg.default_model` against, which loses the
    // discovered window -- the very symptom this lane set out to fix.
    //
    // So the cap is selective rather than positional: when it bites, the
    // chat-shaped ids take their slots first, whichever catalog answered,
    // and only the leftovers go to the padding. Under the cap nothing is
    // preferred over anything and the server's own order stands.
    var usable: usize = 0;
    var chat_shaped: usize = 0;
    for (entries) |item| {
        const model_id = discoverableModelId(item, catalog) orelse continue;
        usable += 1;
        if (isLikelyChatModel(model_id)) chat_shaped += 1;
    }
    const chat_slots = @min(chat_shaped, max_discovered_models);
    const other_slots = if (usable <= max_discovered_models)
        max_discovered_models
    else
        max_discovered_models - chat_slots;
    var chat_taken: usize = 0;
    var other_taken: usize = 0;

    for (entries) |item| {
        const model_id = discoverableModelId(item, catalog) orelse continue;
        if (isLikelyChatModel(model_id)) {
            if (chat_taken >= chat_slots) continue;
            chat_taken += 1;
        } else {
            if (other_taken >= other_slots) continue;
            other_taken += 1;
        }

        // A window the server reported is authoritative; the 128k cloud
        // fallback is a guess and must not displace a configured
        // `model_context_window` (see `types.ModelInfo`).
        const reported = discoveredContextWindow(item.object);
        try common.appendModelInfoOwnedWithWindowAuthority(
            allocator,
            &out,
            model_id,
            flavor.providerName(),
            reported orelse default_context_window,
            reported != null,
        );
    }

    if (out.items.len == 0) return error.NoModels;
    return out.toOwnedSlice();
}

/// The model id on one `/v1/models` row, or null when the row carries
/// none this adapter can use: not an object, no `id`, an `id` that is not
/// a string or is blank once trimmed, or -- on OpenAI's OWN catalog -- a
/// name that is not a chat model's.
///
/// An operator-named endpoint's model id is whatever the operator named
/// their weights, so the chat-model heuristic (which exists to prune
/// OpenAI's embedding, audio and image models out of a long HOSTED
/// catalog) cannot be applied to it as a filter. See `Catalog`.
///
/// Factored out because the cap below has to answer "is this row usable,
/// and does it look like a chat model?" twice over the same rows: once to
/// size the two halves of the cap, once to fill them.
fn discoverableModelId(item: std.json.Value, catalog: Catalog) ?[]const u8 {
    if (item != .object) return null;
    const id = item.object.get("id") orelse return null;
    if (id != .string) return null;
    const model_id = std.mem.trim(u8, id.string, " \t\r\n");
    if (model_id.len == 0) return null;
    if (catalog == .openai_hosted and !isLikelyChatModel(model_id)) return null;
    return model_id;
}

/// The context window a `/v1/models` entry advertises.
///
/// vLLM reports `max_model_len`, which is the authoritative number: it is
/// the window the server was actually started with, not the model
/// family's nominal one, and it is routinely smaller (a 262144-token
/// model served with `--max-model-len 32768`). llama.cpp and LM Studio
/// report `context_length`, and a few gateways copy OpenRouter's
/// `context_window`. Without this every discovered model inherited the
/// 128k OpenAI default, so an operator serving a 262144-token model was
/// silently held to 128k and one serving 8k would have overflowed.
///
/// bench-r19: the key list is now the full documented set, and it is
/// ordered SERVED-WINDOW-FIRST, because several servers publish both the
/// window they are running with and the model's nominal one and only the
/// former is a budget:
///
///   * `max_model_len`          -- vLLM, the `--max-model-len` it started with;
///   * `loaded_context_length`  -- LM Studio, the window the loaded copy has;
///   * `context_length`         -- OpenRouter, and llama.cpp-shaped servers;
///   * `context_window`         -- gateways that spell it this way;
///   * `max_context_length`     -- LM Studio, the model's nominal window;
///   * `top_provider.context_length` -- OpenRouter's per-route block;
///   * `meta.n_ctx`             -- llama.cpp, the context it was launched with;
///   * `meta.n_ctx_train`       -- llama.cpp, what the weights were trained at.
///
/// A nominal window is still better than the 128k adapter default, so the
/// nominal keys are read rather than ignored -- they just lose to a
/// served one on the same entry.
fn discoveredContextWindow(entry: std.json.ObjectMap) ?usize {
    const flat = [_][]const u8{
        "max_model_len",
        "loaded_context_length",
        "context_length",
        "context_window",
        "max_context_length",
    };
    for (flat) |key| {
        if (positiveTokenCount(entry.get(key))) |n| return n;
    }
    // Nested shapes. Each is read only when the parent is an object, so
    // a server that puts a string or null there is simply skipped.
    const nested = [_]struct { parent: []const u8, child: []const u8 }{
        .{ .parent = "top_provider", .child = "context_length" },
        .{ .parent = "meta", .child = "n_ctx" },
        .{ .parent = "meta", .child = "n_ctx_train" },
    };
    for (nested) |pair| {
        const parent = entry.get(pair.parent) orelse continue;
        if (parent != .object) continue;
        if (positiveTokenCount(parent.object.get(pair.child))) |n| return n;
    }
    return null;
}

/// A JSON number read as a positive token count, or null when the value
/// is absent, null, a string, negative, zero, or larger than any server
/// can be serving (`max_discovered_context_window`).
///
/// `.float` is accepted when it is integral: a JSON encoder that writes
/// `262144.0` is describing the same window as one that writes `262144`,
/// and refusing it would silently cost the operator their real budget. A
/// fractional value is nonsense for a token count and is refused.
///
/// bench-r19 fix-up: the ceiling is applied to BOTH arms. `.float` was
/// bounded from the start and `.integer` was not, which left the widest
/// route -- a plain JSON integer in the server's own `max_model_len` --
/// as the one that could walk an arbitrary i64 into
/// `cfg.model_context_window` and overflow the prompt builder's
/// `window * CHARS_PER_TOKEN`. Whose number this is decides how far it is
/// trusted: it is the endpoint's, not the operator's, so it gets a bound.
fn positiveTokenCount(value: ?std.json.Value) ?usize {
    const v = value orelse return null;
    const ceiling = max_discovered_context_window;
    switch (v) {
        .integer => |n| {
            if (n <= 0) return null;
            if (n > @as(i64, @intCast(ceiling))) return null;
            return @intCast(n);
        },
        .float => |f| {
            if (!(f >= 1)) return null;
            if (f != @floor(f)) return null;
            if (f > @as(f64, @floatFromInt(ceiling))) return null;
            return @intFromFloat(f);
        },
        // A number too large for an i64 arrives as `.number_string` and
        // is refused with everything else that is not a number.
        else => return null,
    }
}

fn isLikelyChatModel(id: []const u8) bool {
    // OpenAI models.
    if (std.mem.startsWith(u8, id, "gpt-")) return true;
    if (std.mem.startsWith(u8, id, "o1") or std.mem.startsWith(u8, id, "o3") or std.mem.startsWith(u8, id, "o4")) return true;
    if (std.mem.startsWith(u8, id, "chatgpt-")) return true;
    // Common open-source model families (for openai-compatible endpoints).
    if (std.mem.startsWith(u8, id, "qwen")) return true;
    if (std.mem.startsWith(u8, id, "Qwen")) return true;
    if (std.mem.startsWith(u8, id, "llama")) return true;
    if (std.mem.startsWith(u8, id, "Llama")) return true;
    if (std.mem.startsWith(u8, id, "mistral")) return true;
    if (std.mem.startsWith(u8, id, "Mistral")) return true;
    if (std.mem.startsWith(u8, id, "deepseek")) return true;
    if (std.mem.startsWith(u8, id, "DeepSeek")) return true;
    if (std.mem.startsWith(u8, id, "gemma")) return true;
    if (std.mem.startsWith(u8, id, "phi")) return true;
    if (std.mem.startsWith(u8, id, "claude")) return true;
    if (std.mem.startsWith(u8, id, "command")) return true;
    if (std.mem.startsWith(u8, id, "yi-")) return true;
    if (std.mem.startsWith(u8, id, "kimi")) return true;
    if (std.mem.startsWith(u8, id, "codestral")) return true;
    // Fallback: accept any model with a slash (org/model format) or colon (ollama format).
    if (std.mem.indexOfScalar(u8, id, '/') != null) return true;
    if (std.mem.indexOfScalar(u8, id, ':') != null) return true;
    return false;
}

const ModelTuning = struct {
    temperature: f32,
    disable_thinking: bool = false,
};

fn modelTuning(model: []const u8, requested: f32) ModelTuning {
    // Per-model overrides live in src/core/model_tuning.zig so every
    // provider (anthropic, gemini, deepseek, groq, ...) can adopt the
    // same registry instead of scattering "if model == X" branches.
    const tuning = @import("../core/model_tuning.zig");
    return .{
        // `requiredTemperature`, NOT `effectiveTemperature`.
        //
        // bench-r20 briefly routed this through the full resolver, and that was
        // wrong, because this adapter is the transport for every
        // OpenAI-compatible provider and most of its traffic is not an
        // agent-loop round. Compaction, the intent preprocessor, the tool-use
        // summarizer, the hook-exec prompt and the web summarizer each set
        // `.temperature = 0.0` deliberately -- a garbled compaction summary
        // REPLACES real history -- and session titles and side questions pick
        // their own low values. The full resolver places `ZCODE_TEMPERATURE`
        // and the vendor recommendation above the caller's value, so going
        // through it here made `ZCODE_TEMPERATURE=2` resample compaction at
        // 2.0, and made a GLM endpoint summarize at 0.6 with no env var set
        // at all.
        //
        // What this adapter may legitimately decide for an arbitrary caller is
        // the one thing that is not a preference: a value the upstream API
        // REQUIRES, where honouring the caller would be a 400 rather than a
        // different sample. The operator override and the vendor
        // recommendation are resolved by the single call site that genuinely
        // has no temperature of its own -- the agent loop in
        // `agent_runtime.zig`, which calls `effectiveTemperature` and ships
        // the decided value to every adapter.
        .temperature = tuning.requiredTemperature(model, requested),
        .disable_thinking = tuning.lookup(model).disable_thinking,
    };
}

/// Splice a `reasoning_effort` field into an already-serialized JSON
/// body just before its closing brace, when (a) the user has
/// explicitly set /effort and (b) the active model accepts the
/// field. Shared by the non-streaming `send`, the stream-to-buffer
/// `stream`, and the live-streaming `streamLive` paths so all three
/// honor the user's /effort setting -- previously only `send` did,
/// which meant /effort silently did nothing on the default streaming
/// path (pass 43 regression, fixed in pass 48).
fn appendReasoningEffortIfNeeded(body_buf: *std_io.StringBuilder, request: types.ModelRequest) !void {
    if (request.reasoning_effort == .auto) return;
    if (!openaiModelAcceptsReasoningEffort(request.model)) return;
    if (body_buf.items().len == 0 or body_buf.items()[body_buf.items().len - 1] != '}') return;
    body_buf.shrinkRetainingCapacity(body_buf.items().len - 1);
    try body_buf.writer().print(",\"reasoning_effort\":\"{s}\"}}", .{request.reasoning_effort.toString()});
}

/// True when the model name looks like a reasoning-capable OpenAI model
/// that accepts a `reasoning_effort` field in the chat completions body.
/// Conservative allow-list: o1, o3, o4-mini, gpt-5 family. Other models
/// (gpt-4o, gpt-4.1, gpt-3.5) will reject the field with a 400, so we
/// leave them untouched. Matches Claude Code's modelSupportsEffort logic
/// (src/utils/effort.ts) applied to OpenAI's model naming conventions.
fn openaiModelAcceptsReasoningEffort(model: []const u8) bool {
    var buf: [64]u8 = undefined;
    const take = @min(model.len, buf.len);
    var i: usize = 0;
    while (i < take) : (i += 1) {
        buf[i] = std.ascii.toLower(model[i]);
    }
    const lower = buf[0..take];
    if (std.mem.startsWith(u8, lower, "o1")) return true;
    if (std.mem.startsWith(u8, lower, "o3")) return true;
    if (std.mem.startsWith(u8, lower, "o4")) return true;
    if (std.mem.startsWith(u8, lower, "gpt-5")) return true;
    if (std.mem.indexOf(u8, lower, "reason") != null) return true;
    return false;
}

const testing = std.testing;

// --- The openai-compatible flavor -------------------------------------

test "normalizeBaseUrl accepts a base URL with or without the version segment" {
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        // The two spellings that must mean the same endpoint.
        .{ .in = "http://vllm.local:8080/v1", .want = "http://vllm.local:8080" },
        .{ .in = "http://vllm.local:8080", .want = "http://vllm.local:8080" },
        // Trailing slashes, with and without the version segment.
        .{ .in = "http://vllm.local:8080/v1/", .want = "http://vllm.local:8080" },
        .{ .in = "http://vllm.local:8080/", .want = "http://vllm.local:8080" },
        .{ .in = "http://vllm.local:8080/v1///", .want = "http://vllm.local:8080" },
        // Surrounding whitespace, as a shell export or a TOML value can carry.
        .{ .in = "  http://vllm.local:8080/v1\n", .want = "http://vllm.local:8080" },
        // A gateway path prefix survives; only the version segment goes.
        .{ .in = "https://gw.example.com/openai/v1", .want = "https://gw.example.com/openai" },
        .{ .in = "https://api.openai.com/v1", .want = "https://api.openai.com" },
        // `/v1` is stripped only as a whole final segment.
        .{ .in = "http://host:8080/v1beta", .want = "http://host:8080/v1beta" },
        .{ .in = "http://host:8080/myv1", .want = "http://host:8080/myv1" },
    };
    for (cases) |c| {
        const got = try normalizeBaseUrl(testing.allocator, c.in);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c.want, got);
    }
}

test "both base URL spellings build the same chat endpoint" {
    for ([_][]const u8{ "http://vllm.local:8080/v1", "http://vllm.local:8080" }) |configured| {
        var adapter = try createCompatible(testing.allocator, .{
            .name = "openai-compatible",
            .api_key = null,
            .base_url = configured,
            .timeout_ms = 60_000,
            .retry_count = 2,
        });
        defer adapter.deinit(testing.allocator);
        const self: *OpenAIAdapter = @ptrCast(@alignCast(adapter.ctx));

        const endpoint = try std.fmt.allocPrint(testing.allocator, "{s}/v1/chat/completions", .{self.base_url});
        defer testing.allocator.free(endpoint);
        try testing.expectEqualStrings("http://vllm.local:8080/v1/chat/completions", endpoint);
    }
}

test "openai-compatible needs no API key and openai still does" {
    var compatible = try createCompatible(testing.allocator, .{
        .name = "openai-compatible",
        .api_key = null,
        .base_url = "http://127.0.0.1:8000/v1",
        .timeout_ms = 60_000,
        .retry_count = 2,
    });
    defer compatible.deinit(testing.allocator);
    const compatible_self: *OpenAIAdapter = @ptrCast(@alignCast(compatible.ctx));
    try testing.expectEqualStrings(no_key_placeholder, try compatible_self.credential());
    try testing.expectEqualStrings("openai-compatible", compatible.name);

    var cloud = try create(testing.allocator, .{
        .name = "openai",
        .api_key = null,
        .base_url = null,
        .timeout_ms = 60_000,
        .retry_count = 2,
    });
    defer cloud.deinit(testing.allocator);
    const cloud_self: *OpenAIAdapter = @ptrCast(@alignCast(cloud.ctx));
    try testing.expectError(error.MissingApiKey, cloud_self.credential());
    try testing.expectEqualStrings("openai", cloud.name);
}

test "a configured key still wins on the compatible flavor" {
    var adapter = try createCompatible(testing.allocator, .{
        .name = "openai-compatible",
        .api_key = "gateway-token", // sast: allow -- test fixture, not a real key
        .base_url = "https://gw.example.com/v1",
        .timeout_ms = 60_000,
        .retry_count = 2,
    });
    defer adapter.deinit(testing.allocator);
    const self: *OpenAIAdapter = @ptrCast(@alignCast(adapter.ctx));
    try testing.expectEqualStrings("gateway-token", try self.credential());
}

test "only the compatible flavor carries the private-LAN plaintext grant" {
    // The grant is what lets an on-prem endpoint be reached over plain
    // HTTP. It must not leak onto `openai`, or OPENAI_BASE_URL=http://...
    // would silently start working and put the key on the wire.
    try testing.expect(Flavor.compatible.egressPolicy().allow_private_network_plaintext);
    try testing.expect(!Flavor.cloud.egressPolicy().allow_private_network_plaintext);

    const lan = "http://192.168.1.50:8080/v1/chat/completions";
    try testing.expectEqual(egress.Decision.allow, egress.checkUrl(testing.allocator, lan, Flavor.compatible.egressPolicy()));
    try testing.expectEqual(egress.Decision.deny_scheme, egress.checkUrl(testing.allocator, lan, Flavor.cloud.egressPolicy()));

    // Neither flavor reaches a public host in clear.
    const public = "http://api.example.com/v1/chat/completions";
    try testing.expectEqual(egress.Decision.deny_scheme, egress.checkUrl(testing.allocator, public, Flavor.compatible.egressPolicy()));
    try testing.expectEqual(egress.Decision.deny_scheme, egress.checkUrl(testing.allocator, public, Flavor.cloud.egressPolicy()));

    // And HTTPS is unaffected on both.
    const tls = "https://api.openai.com/v1/chat/completions";
    try testing.expectEqual(egress.Decision.allow, egress.checkUrl(testing.allocator, tls, Flavor.compatible.egressPolicy()));
    try testing.expectEqual(egress.Decision.allow, egress.checkUrl(testing.allocator, tls, Flavor.cloud.egressPolicy()));
}

test "discoverContextWindow reads vLLM's max_model_len and its equivalents" {
    const cases = [_]struct { entry: []const u8, want: ?usize }{
        // vLLM: the window the server was started with.
        .{ .entry = "{\"id\":\"glm\",\"max_model_len\":262144}", .want = 262144 },
        // Served smaller than the model's nominal window, which is the
        // case that makes reading this field matter.
        .{ .entry = "{\"id\":\"glm\",\"max_model_len\":32768}", .want = 32768 },
        // llama.cpp / LM Studio.
        .{ .entry = "{\"id\":\"q\",\"context_length\":8192}", .want = 8192 },
        // OpenRouter-style gateways.
        .{ .entry = "{\"id\":\"q\",\"context_window\":16384}", .want = 16384 },
        // Nothing usable -> the caller's default.
        .{ .entry = "{\"id\":\"gpt-4.1\"}", .want = null },
        .{ .entry = "{\"id\":\"q\",\"max_model_len\":null}", .want = null },
        .{ .entry = "{\"id\":\"q\",\"max_model_len\":0}", .want = null },
        .{ .entry = "{\"id\":\"q\",\"max_model_len\":-1}", .want = null },
        .{ .entry = "{\"id\":\"q\",\"max_model_len\":\"262144\"}", .want = null },
    };
    for (cases) |c| {
        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, c.entry, .{});
        defer parsed.deinit();
        try testing.expectEqual(c.want, discoveredContextWindow(parsed.value.object));
    }
}

test "model discovery carries the compatible endpoint's own id and window" {
    // Shaped like a real vLLM /v1/models body. The id is not an OpenAI
    // model name and must survive anyway, and the window has to come
    // from the server rather than the 128k cloud default.
    const body =
        "{\"object\":\"list\",\"data\":[{\"id\":\"my-org/local-model-32b\",\"object\":\"model\"," ++
        "\"owned_by\":\"vllm\",\"max_model_len\":262144}]}";

    const models = try parseDiscoveredModels(testing.allocator, body, .compatible, .operator_named);
    defer common.freeModelInfos(testing.allocator, models);

    try testing.expectEqual(@as(usize, 1), models.len);
    try testing.expectEqualStrings("my-org/local-model-32b", models[0].id);
    try testing.expectEqualStrings("openai-compatible", models[0].provider);
    try testing.expectEqual(@as(usize, 262144), models[0].context_window);
    try testing.expect(models[0].window_is_authoritative);
}

test "a fallback window is not reported as the server's answer" {
    // `window_is_authoritative` is what lets a discovered window
    // overwrite a configured `model_context_window` (see
    // `repl_commands.appendCatalogModel`). The 128k cloud default is a
    // guess the adapter had to put somewhere, not something the server
    // said, so it must not carry that privilege -- otherwise setting
    // `model_context_window` higher for an id that also appears in
    // discovery silently shrinks it back to 128000.
    const body =
        "{\"object\":\"list\",\"data\":[{\"id\":\"no-window-reported\",\"object\":\"model\"}," ++
        "{\"id\":\"with-window\",\"context_length\":8192}]}";

    const models = try parseDiscoveredModels(testing.allocator, body, .compatible, .operator_named);
    defer common.freeModelInfos(testing.allocator, models);

    try testing.expectEqual(@as(usize, 2), models.len);
    try testing.expectEqual(@as(usize, default_context_window), models[0].context_window);
    try testing.expect(!models[0].window_is_authoritative);
    try testing.expectEqual(@as(usize, 8192), models[1].context_window);
    try testing.expect(models[1].window_is_authoritative);
}

test "model discovery keeps filtering OpenAI's own hosted catalog" {
    const body =
        "{\"object\":\"list\",\"data\":[{\"id\":\"gpt-4.1\"}," ++
        // `local-model-32b` is deliberately not an OpenAI-shaped name
        // and carries no `org/model` slash, so the hosted-catalog filter
        // rejects it; see `isLikelyChatModel`.
        "{\"id\":\"text-embedding-3-large\"},{\"id\":\"local-model-32b\"}]}";

    const cloud = try parseDiscoveredModels(testing.allocator, body, .cloud, .openai_hosted);
    defer common.freeModelInfos(testing.allocator, cloud);
    try testing.expectEqual(@as(usize, 1), cloud.len);
    try testing.expectEqualStrings("gpt-4.1", cloud[0].id);
    try testing.expectEqual(@as(usize, default_context_window), cloud[0].context_window);

    // An operator-named endpoint's list is taken as given: the ids are
    // the operator's own and cannot be pattern-matched.
    const compatible = try parseDiscoveredModels(testing.allocator, body, .compatible, .operator_named);
    defer common.freeModelInfos(testing.allocator, compatible);
    try testing.expectEqual(@as(usize, 3), compatible.len);
}

test "staticModels offers no invented models for an operator-named endpoint" {
    const compatible = try staticModels(testing.allocator, .compatible, .operator_named);
    defer common.freeModelInfos(testing.allocator, compatible);
    try testing.expectEqual(@as(usize, 0), compatible.len);

    // bench-r19: the `openai` provider pointed at a self-hosted server
    // is the same situation, and used to fall back to `gpt-4.1` --
    // offering a model the server has never served, and handing the
    // startup context-window probe a catalog without the session's own
    // model in it.
    const cloud_custom = try staticModels(testing.allocator, .cloud, .operator_named);
    defer common.freeModelInfos(testing.allocator, cloud_custom);
    try testing.expectEqual(@as(usize, 0), cloud_custom.len);

    const cloud = try staticModels(testing.allocator, .cloud, .openai_hosted);
    defer common.freeModelInfos(testing.allocator, cloud);
    try testing.expect(cloud.len > 0);
}

// --- bench-r19: OpenAI-compatible model discovery ---------------------
//
// Every body below is hand-written to the shape the server's OWN public
// documentation describes, with invented model ids and windows. None of
// it is a captured response.

test "catalogFor: only OpenAI's own host owns the hosted catalog" {
    // The `.cloud` default, in both spellings `normalizeBaseUrl` yields.
    try testing.expectEqual(Catalog.openai_hosted, catalogFor("https://api.openai.com"));
    try testing.expectEqual(Catalog.openai_hosted, catalogFor("https://api.openai.com/v1"));
    try testing.expectEqual(Catalog.openai_hosted, catalogFor("https://API.OpenAI.com"));

    // Everything an operator can point `OPENAI_BASE_URL` at. A gateway
    // that merely proxies OpenAI counts as operator-named: it is free to
    // rename or trim the catalog it exposes.
    try testing.expectEqual(Catalog.operator_named, catalogFor("http://127.0.0.1:18080"));
    try testing.expectEqual(Catalog.operator_named, catalogFor("http://localhost:8000/v1"));
    try testing.expectEqual(Catalog.operator_named, catalogFor("https://gw.internal/openai"));
    try testing.expectEqual(Catalog.operator_named, catalogFor("https://openrouter.ai/api"));
    try testing.expectEqual(Catalog.operator_named, catalogFor("http://[::1]:8080"));
    try testing.expectEqual(Catalog.operator_named, catalogFor(""));

    // A lookalike host must not inherit the hosted catalog's filter.
    try testing.expectEqual(Catalog.operator_named, catalogFor("https://api.openai.com.evil.test"));
    try testing.expectEqual(Catalog.operator_named, catalogFor("https://not-api.openai.com"));
}

test "urlHost strips scheme, userinfo, port and path" {
    try testing.expectEqualStrings("api.openai.com", urlHost("https://api.openai.com/v1/models"));
    try testing.expectEqualStrings("h.example", urlHost("http://user:pw@h.example:8080/x"));
    try testing.expectEqualStrings("[::1]", urlHost("http://[::1]:8080/v1"));
    try testing.expectEqualStrings("127.0.0.1", urlHost("127.0.0.1:18080"));
    try testing.expectEqualStrings("", urlHost("   "));
}

test "a vLLM listing of one operator-named model survives the openai provider" {
    // THE bench-r19 regression. vLLM's documented `/v1/models` entry
    // carries `root`, `parent`, `permission[]` and `max_model_len`
    // alongside the standard fields, and the id is whatever the operator
    // named their weights. Under the old code this body filtered down to
    // zero models on the `openai` provider -- `isLikelyChatModel` knows
    // no `zephyr-` prefix, and the id has neither `/` nor `:` -- so the
    // adapter reported `error.NoModels`, warned about a "parse failure"
    // on every run, and advertised `gpt-4.1` for a server that has never
    // served it. The 262144-token window went with it.
    const body =
        \\{"object":"list","data":[{"id":"zephyr-9.9-flash","object":"model",
        \\"created":1700000000,"owned_by":"vllm","root":"/model","parent":null,
        \\"max_model_len":262144,"permission":[{"id":"modelperm-abc","object":
        \\"model_permission","created":1700000000,"allow_sampling":true,
        \\"allow_logprobs":true,"allow_view":true,"allow_fine_tuning":false,
        \\"organization":"*","group":null,"is_blocking":false}]}]}
    ;

    for ([_]Flavor{ .cloud, .compatible }) |flavor| {
        const models = try parseDiscoveredModels(testing.allocator, body, flavor, .operator_named);
        defer common.freeModelInfos(testing.allocator, models);
        try testing.expectEqual(@as(usize, 1), models.len);
        try testing.expectEqualStrings("zephyr-9.9-flash", models[0].id);
        try testing.expectEqual(@as(usize, 262_144), models[0].context_window);
        // Authoritative, which is what lets it reach
        // `cfg.model_context_window` past the 200,000 config default.
        try testing.expect(models[0].window_is_authoritative);
    }
}

test "discovery reads the context field each documented server publishes" {
    const cases = [_]struct {
        what: []const u8,
        entry: []const u8,
        want: usize,
    }{
        // vLLM: the `--max-model-len` the server was started with.
        .{ .what = "vllm", .entry =
        \\{"id":"m","object":"model","owned_by":"vllm","max_model_len":32768}
        , .want = 32_768 },
        // LM Studio: the window the loaded copy actually has, which it
        // publishes alongside the model's nominal one. The loaded value
        // is the budget, so it has to win.
        .{ .what = "lmstudio", .entry =
        \\{"id":"m","object":"model","max_context_length":131072,"loaded_context_length":16384}
        , .want = 16_384 },
        // ... and the nominal one alone is still better than a guess.
        .{ .what = "lmstudio nominal only", .entry =
        \\{"id":"m","object":"model","max_context_length":131072}
        , .want = 131_072 },
        // OpenRouter: `context_length`, flat.
        .{ .what = "openrouter", .entry =
        \\{"id":"org/m","object":"model","context_length":200000,"pricing":{"prompt":"0.000003"}}
        , .want = 200_000 },
        // OpenRouter: the per-route block, when the flat field is absent.
        .{ .what = "openrouter top_provider", .entry =
        \\{"id":"org/m","object":"model","top_provider":{"context_length":64000,"is_moderated":false}}
        , .want = 64_000 },
        // llama.cpp: `meta.n_ctx` is the context it was launched with,
        // `meta.n_ctx_train` what the weights were trained at.
        .{ .what = "llama.cpp", .entry =
        \\{"id":"m.gguf","object":"model","owned_by":"llamacpp","meta":{"n_vocab":32000,"n_ctx_train":32768,"n_ctx":8192,"n_embd":4096}}
        , .want = 8_192 },
        .{ .what = "llama.cpp train only", .entry =
        \\{"id":"m.gguf","object":"model","meta":{"n_ctx_train":32768}}
        , .want = 32_768 },
        // A gateway that spells it `context_window`.
        .{ .what = "gateway", .entry =
        \\{"id":"m","context_window":16384}
        , .want = 16_384 },
        // An encoder that writes an integral JSON float.
        .{ .what = "float", .entry =
        \\{"id":"m","max_model_len":262144.0}
        , .want = 262_144 },
    };

    for (cases) |c| {
        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, c.entry, .{});
        defer parsed.deinit();
        const got = discoveredContextWindow(parsed.value.object);
        testing.expectEqual(@as(?usize, c.want), got) catch |err| {
            std.debug.print("case '{s}' got {?d}\n", .{ c.what, got });
            return err;
        };
    }
}

test "a nonsense context field is ignored rather than believed" {
    const bad = [_][]const u8{
        \\{"id":"m","max_model_len":null}
        ,
        \\{"id":"m","max_model_len":"262144"}
        ,
        \\{"id":"m","max_model_len":-1}
        ,
        \\{"id":"m","max_model_len":0}
        ,
        // Fractional is not a token count.
        \\{"id":"m","context_length":1.5}
        ,
        // A nested shape whose parent is not an object.
        \\{"id":"m","meta":"n_ctx=8192"}
        ,
        \\{"id":"m","top_provider":null}
        ,
        // bench-r19 fix-up: a window no server can be serving. The value
        // reaches `cfg.model_context_window` and `prompt_engine`
        // multiplies it by 4 in plain `usize` arithmetic, so believing a
        // body that says 5e18 panics on the first prompt build in
        // ReleaseSafe and wraps to a garbage budget in ReleaseFast. The
        // float arm next door was already bounded; the integer arm was
        // not, and `max_model_len` is server-controlled.
        \\{"id":"m","max_model_len":5000000000000000000}
        ,
        \\{"id":"m","max_model_len":9223372036854775807}
        ,
        \\{"id":"m","context_length":5000000000000000000.0}
        ,
        \\{"id":"m","meta":{"n_ctx":1000000000}}
        ,
        \\{"id":"m","top_provider":{"context_length":4000000000}}
        ,
    };
    for (bad) |entry| {
        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, entry, .{});
        defer parsed.deinit();
        const got = discoveredContextWindow(parsed.value.object);
        testing.expectEqual(@as(?usize, null), got) catch |err| {
            std.debug.print("entry {s} got {?d}\n", .{ entry, got });
            return err;
        };
    }

    // The ceiling is a sanity bound, not a tight one: every window any
    // server really serves is far below it and still believed.
    const sane = [_]struct { entry: []const u8, want: usize }{
        .{ .entry =
        \\{"id":"m","max_model_len":262144}
        , .want = 262_144 },
        // Gemini-class 10M, and the largest value the bound admits.
        .{ .entry =
        \\{"id":"m","max_model_len":10485760}
        , .want = 10_485_760 },
        .{ .entry =
        \\{"id":"m","max_model_len":67108864}
        , .want = max_discovered_context_window },
    };
    for (sane) |c| {
        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, c.entry, .{});
        defer parsed.deinit();
        try testing.expectEqual(@as(?usize, c.want), discoveredContextWindow(parsed.value.object));
    }
}

test "an absurd max_model_len leaves the configured window standing" {
    // The end-to-end shape of the same defect: the entry is kept (the
    // model is real and the operator may well want to run it), but its
    // window falls back to the adapter default and is NOT marked
    // authoritative, so `context_window.appendCatalogModel` keeps the
    // configured number and `cfg.model_context_window` never sees 5e18.
    const body =
        \\{"object":"list","data":[{"id":"served-model","object":"model",
        \\"owned_by":"vllm","max_model_len":5000000000000000000}]}
    ;
    const models = try parseDiscoveredModels(testing.allocator, body, .cloud, .operator_named);
    defer common.freeModelInfos(testing.allocator, models);

    try testing.expectEqual(@as(usize, 1), models.len);
    try testing.expectEqualStrings("served-model", models[0].id);
    try testing.expectEqual(@as(usize, default_context_window), models[0].context_window);
    try testing.expect(!models[0].window_is_authoritative);
}

test "the listing cap drops padding before it drops a chat model" {
    // bench-r19 fix-up. The hosted-catalog name prune now applies to
    // api.openai.com only, which is right -- but a proxy or gateway that
    // fronts OpenAI's real catalog is operator-named, so its ~80-entry
    // listing arrives unpruned and the 64-entry cap used to truncate it
    // in server order. OpenAI lists embeddings, audio, image and
    // moderation models too, so the team's own `gpt-*` id could fall off
    // the end: gone from `zcode models list` and from `/model`, and
    // absent from the catalog the startup probe matches `default_model`
    // against, which is the very symptom this lane set out to fix.
    const alloc = testing.allocator;
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    try body.appendSlice("{\"object\":\"list\",\"data\":[");

    const padding = 50;
    const chat = 20;
    for (0..padding) |i| {
        if (i > 0) try body.appendSlice(",");
        const row = try std.fmt.allocPrint(alloc, "{{\"id\":\"text-embedding-9-{d:0>3}\",\"object\":\"model\"}}", .{i});
        defer alloc.free(row);
        try body.appendSlice(row);
    }
    for (0..chat) |i| {
        const row = try std.fmt.allocPrint(alloc, ",{{\"id\":\"gpt-9.{d}-test\",\"object\":\"model\"}}", .{i});
        defer alloc.free(row);
        try body.appendSlice(row);
    }
    try body.appendSlice("]}");

    const models = try parseDiscoveredModels(alloc, body.items, .cloud, .operator_named);
    defer common.freeModelInfos(alloc, models);

    // Still capped.
    try testing.expectEqual(max_discovered_models, models.len);

    // Every chat-shaped id survived, and the padding gave up the slots.
    var chat_seen: usize = 0;
    for (models) |m| {
        if (std.mem.startsWith(u8, m.id, "gpt-")) chat_seen += 1;
    }
    try testing.expectEqual(@as(usize, chat), chat_seen);

    // Server order is preserved among the entries that were kept: the
    // cap chooses WHICH rows to drop, it does not reshuffle the listing.
    try testing.expectEqualStrings("text-embedding-9-000", models[0].id);
    try testing.expectEqualStrings("gpt-9.0-test", models[max_discovered_models - chat].id);
    try testing.expectEqualStrings("gpt-9.19-test", models[max_discovered_models - 1].id);
}

test "the listing cap leaves a listing that fits in server order" {
    // The common case must be untouched: under the cap, nothing is
    // preferred over anything and the operator's own ordering stands --
    // including a non-chat-shaped id ahead of a chat-shaped one.
    const body =
        \\{"object":"list","data":[{"id":"text-embedding-9-small"},
        \\{"id":"zephyr-9.9-flash","max_model_len":262144},{"id":"gpt-9.9-test"}]}
    ;
    const models = try parseDiscoveredModels(testing.allocator, body, .cloud, .operator_named);
    defer common.freeModelInfos(testing.allocator, models);

    try testing.expectEqual(@as(usize, 3), models.len);
    try testing.expectEqualStrings("text-embedding-9-small", models[0].id);
    try testing.expectEqualStrings("zephyr-9.9-flash", models[1].id);
    try testing.expectEqualStrings("gpt-9.9-test", models[2].id);
}

test "discovery tolerates unknown fields, odd rows and a bare array body" {
    // Unknown top-level and per-entry fields, one row that is not an
    // object, one with no id, one with a non-string id, one with a blank
    // id: the usable rows still come back. A server that adds a field
    // tomorrow must not cost an operator their model list.
    const body =
        \\{"object":"list","next_page":null,"usage":{"tokens":0},"data":[
        \\"not-an-object",
        \\{"object":"model"},
        \\{"id":42},
        \\{"id":"   "},
        \\{"id":"good-a","object":"model","unknown_field":{"nested":[1,2]},"max_model_len":4096},
        \\{"id":"  good-b  ","object":"model"}]}
    ;
    const models = try parseDiscoveredModels(testing.allocator, body, .compatible, .operator_named);
    defer common.freeModelInfos(testing.allocator, models);
    try testing.expectEqual(@as(usize, 2), models.len);
    try testing.expectEqualStrings("good-a", models[0].id);
    try testing.expectEqual(@as(usize, 4096), models[0].context_window);
    // An id is trimmed, not rejected for its padding.
    try testing.expectEqualStrings("good-b", models[1].id);

    // Some gateways answer with the bare array. Same entries, same read.
    const bare =
        \\[{"id":"good-a","max_model_len":4096}]
    ;
    const from_array = try parseDiscoveredModels(testing.allocator, bare, .compatible, .operator_named);
    defer common.freeModelInfos(testing.allocator, from_array);
    try testing.expectEqual(@as(usize, 1), from_array.len);
    try testing.expectEqualStrings("good-a", from_array[0].id);
}

test "an empty or unusable listing is told apart from a broken one" {
    // `error.NoModels` means the body WAS a model list and named nothing
    // usable. `listModels` logs that at debug and stays quiet, because
    // on a one-model endpoint whose id zcode cannot place it was the
    // common case and it warned on every run.
    const empty =
        \\{"object":"list","data":[]}
    ;
    try testing.expectError(error.NoModels, parseDiscoveredModels(testing.allocator, empty, .compatible, .operator_named));

    // Everything below is a genuine failure to parse a model list -- the
    // only case that still warns, and then once per session.
    const broken = [_][]const u8{
        "<html><body>502 Bad Gateway</body></html>",
        \\{"error":{"message":"invalid api key","type":"auth"}}
        ,
        \\{"object":"list","data":{"id":"m"}}
        ,
        \\"a string"
        ,
    };
    for (broken) |body| {
        const result = parseDiscoveredModels(testing.allocator, body, .compatible, .operator_named);
        if (result) |models| {
            common.freeModelInfos(testing.allocator, models);
            std.debug.print("expected a parse error for: {s}\n", .{body});
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expect(err != error.NoModels);
        }
    }
}

test "the discovery warning is emitted at most once per session" {
    resetDiscoveryWarningForTest();
    defer resetDiscoveryWarningForTest();

    try testing.expect(!discovery_warning_emitted);
    warnDiscoveryOnce(.cloud, "failed", error.ConnectionRefused);
    try testing.expect(discovery_warning_emitted);
    // A second, third and fourth listing in the same process -- the
    // startup probe, `/model`, `zcode models` -- say nothing more.
    warnDiscoveryOnce(.cloud, "failed", error.ConnectionRefused);
    warnDiscoveryOnce(.compatible, "could not parse the /v1/models response", error.InvalidResponse);
    warnDiscoveryOnce(.compatible, "failed", error.Timeout);
    try testing.expect(discovery_warning_emitted);
}

test "the hosted catalog's filter never reaches an operator-named endpoint" {
    // The two halves of the split, on one body. An embedding model is
    // pruned from OpenAI's own catalog and KEPT on an operator's, because
    // on an operator's endpoint the name proves nothing: `isLikelyChatModel`
    // is a fact about OpenAI's naming, not about the world.
    const body =
        \\{"object":"list","data":[{"id":"gpt-4.1"},{"id":"text-embedding-3-small"},
        \\{"id":"zephyr-9.9-flash","max_model_len":262144}]}
    ;
    const hosted = try parseDiscoveredModels(testing.allocator, body, .cloud, .openai_hosted);
    defer common.freeModelInfos(testing.allocator, hosted);
    try testing.expectEqual(@as(usize, 1), hosted.len);
    try testing.expectEqualStrings("gpt-4.1", hosted[0].id);

    const operator = try parseDiscoveredModels(testing.allocator, body, .cloud, .operator_named);
    defer common.freeModelInfos(testing.allocator, operator);
    try testing.expectEqual(@as(usize, 3), operator.len);
    try testing.expectEqualStrings("zephyr-9.9-flash", operator[2].id);
    try testing.expectEqual(@as(usize, 262_144), operator[2].context_window);
}

test "a configured base URL decides the catalog, not the provider name" {
    // The `openai` provider with its default base URL is the hosted
    // catalog; the same provider with `provider_base_url` /
    // `OPENAI_BASE_URL` pointed at a server is not. This is the pairing
    // `listModels` makes, asserted on the adapter it would make it from.
    var hosted = try create(testing.allocator, .{
        .name = "openai",
        .api_key = "k", // sast: allow -- test fixture, not a real key
        .base_url = null,
        .timeout_ms = 60_000,
        .retry_count = 2,
    });
    defer hosted.deinit(testing.allocator);
    const hosted_self: *OpenAIAdapter = @ptrCast(@alignCast(hosted.ctx));
    try testing.expectEqual(Catalog.openai_hosted, catalogFor(hosted_self.base_url));

    var custom = try create(testing.allocator, .{
        .name = "openai",
        .api_key = "none", // sast: allow -- test fixture, not a real key
        .base_url = "http://127.0.0.1:18080/v1",
        .timeout_ms = 60_000,
        .retry_count = 2,
    });
    defer custom.deinit(testing.allocator);
    const custom_self: *OpenAIAdapter = @ptrCast(@alignCast(custom.ctx));
    try testing.expectEqual(Catalog.operator_named, catalogFor(custom_self.base_url));
}

test "the compatible flavor's timeout floor survives a short configured timeout" {
    // A self-hosted model loads weights on the first request; a 60s
    // ceiling turns that into a transport error on every cold start.
    var adapter = try createCompatible(testing.allocator, .{
        .name = "openai-compatible",
        .api_key = null,
        .base_url = "http://127.0.0.1:8000",
        .timeout_ms = 5_000,
        .retry_count = 2,
    });
    defer adapter.deinit(testing.allocator);
    const self: *OpenAIAdapter = @ptrCast(@alignCast(adapter.ctx));
    try testing.expect(self.timeout_ms >= 600_000);
    // Unset, a listing shares the generation timeout -- `/model` and
    // `zcode models` are user-initiated and may wait as long as a turn.
    try testing.expectEqual(self.timeout_ms, self.listTimeoutMs());
}

test "a listing deadline is honoured verbatim and never raised to the generation floor" {
    // The startup context-window probe (`core/context_window.zig`) is the
    // caller that needs this: it runs before the first turn, so it cannot
    // inherit the 600_000 ms floor a self-hosted GENERATION needs. A
    // `/v1/models` GET loads no weights.
    var compatible = try createCompatible(testing.allocator, .{
        .name = "openai-compatible",
        .api_key = null,
        .base_url = "http://127.0.0.1:8000",
        .timeout_ms = 60_000,
        .retry_count = 2,
        .list_models_timeout_ms = 5_000,
    });
    defer compatible.deinit(testing.allocator);
    const compat_self: *OpenAIAdapter = @ptrCast(@alignCast(compatible.ctx));
    try testing.expect(compat_self.timeout_ms >= 600_000);
    try testing.expectEqual(@as(u32, 5_000), compat_self.listTimeoutMs());

    // Same on the cloud flavor, which has no floor of its own.
    var cloud = try create(testing.allocator, .{
        .name = "openai",
        .api_key = "k", // sast: allow -- test fixture, not a real key
        .base_url = null,
        .timeout_ms = 600_000,
        .retry_count = 2,
        .list_models_timeout_ms = 5_000,
    });
    defer cloud.deinit(testing.allocator);
    const cloud_self: *OpenAIAdapter = @ptrCast(@alignCast(cloud.ctx));
    try testing.expectEqual(@as(u32, 600_000), cloud_self.timeout_ms);
    try testing.expectEqual(@as(u32, 5_000), cloud_self.listTimeoutMs());
}

test "isLikelyChatModel accepts gpt" {
    try testing.expect(isLikelyChatModel("gpt-4.1"));
}
test "isLikelyChatModel rejects embedding" {
    try testing.expect(!isLikelyChatModel("text-embedding-3-large"));
}
test "modelTuning kimi disables thinking" {
    const t = modelTuning("kimi-k2.5", 0.2);
    try testing.expect(t.disable_thinking);
}
test "modelTuning passthrough" {
    const t = modelTuning("gpt-4.1", 0.7);
    try testing.expectEqual(@as(f32, 0.7), t.temperature);
}
test "modelTuning keeps a caller's explicit temperature; only an API pin overrides it" {
    // This adapter is the transport for EVERY OpenAI-compatible provider, and
    // most of its traffic is not an agent-loop round: compaction, the intent
    // preprocessor, the tool-use summarizer, the hook-exec prompt and the web
    // summarizer all build a `ModelRequest` with `.temperature = 0.0` on
    // purpose, because a garbled summary replaces real history. So the only
    // thing this function may override is a value the upstream API *requires*
    // -- a vendor recommendation and the operator's `ZCODE_TEMPERATURE` are
    // resolved by the one caller that has no temperature of its own, the
    // agent loop (`agent_runtime.zig`), and must not reach back in here.
    const env_mod = @import("../core/env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_TEMPERATURE", "2");

    // A deliberately deterministic internal call stays deterministic.
    try testing.expectEqual(@as(f32, 0.0), modelTuning("gpt-4o", 0.0).temperature);
    // Including against an endpoint whose model carries a vendor recommendation.
    try testing.expectEqual(@as(f32, 0.0), modelTuning("glm-4.6", 0.0).temperature);
    try testing.expectEqual(@as(f32, 0.3), modelTuning("glm-4.6", 0.3).temperature);
    // An API requirement still wins: overriding Moonshot's pin is a 400.
    try testing.expectEqual(@as(f32, 1.0), modelTuning("kimi-k2.6", 0.0).temperature);
    try testing.expectEqual(@as(f32, 0.6), modelTuning("kimi-k2.5", 0.0).temperature);
}
test "modelTuning without an operator override leaves a recommendation to the loop" {
    const env_mod = @import("../core/env.zig");
    defer env_mod.clearOverrides();
    // An empty value is "unset" as far as the resolver is concerned, and it is
    // deterministic in a way that reading the ambient environment is not.
    try env_mod.setOverride("ZCODE_TEMPERATURE", "");
    // GLM recommends 0.6, but compaction asked for 0.0 and means it.
    try testing.expectEqual(@as(f32, 0.0), modelTuning("glm-4.6", 0.0).temperature);
    try testing.expectEqual(@as(f32, 1.0), modelTuning("kimi-k2.6", 0.0).temperature);
}
test "openaiModelAcceptsReasoningEffort accepts o-series and gpt-5" {
    try testing.expect(openaiModelAcceptsReasoningEffort("o1-preview"));
    try testing.expect(openaiModelAcceptsReasoningEffort("o3-mini"));
    try testing.expect(openaiModelAcceptsReasoningEffort("o4-mini"));
    try testing.expect(openaiModelAcceptsReasoningEffort("gpt-5"));
    try testing.expect(!openaiModelAcceptsReasoningEffort("gpt-4o"));
    try testing.expect(!openaiModelAcceptsReasoningEffort("gpt-4.1"));
}

test "appendReasoningEffortIfNeeded splices field for o-series" {
    var body = std_io.StringBuilder.init(testing.allocator);
    defer body.deinit();
    try body.appendSlice("{\"model\":\"o3-mini\",\"temperature\":0.2}");
    const req = types.ModelRequest{
        .model = "o3-mini",
        .prompt = "",
        .max_output_tokens = 1024,
        .reasoning_effort = .high,
    };
    try appendReasoningEffortIfNeeded(&body, req);
    try testing.expect(std.mem.indexOf(u8, body.items(), "\"reasoning_effort\":\"high\"") != null);
    try testing.expectEqual(@as(u8, '}'), body.items()[body.items().len - 1]);
}

test "appendReasoningEffortIfNeeded leaves gpt-4o body untouched" {
    var body = std_io.StringBuilder.init(testing.allocator);
    defer body.deinit();
    const original = "{\"model\":\"gpt-4o\",\"temperature\":0.2}";
    try body.appendSlice(original);
    const req = types.ModelRequest{
        .model = "gpt-4o",
        .prompt = "",
        .max_output_tokens = 1024,
        .reasoning_effort = .high,
    };
    try appendReasoningEffortIfNeeded(&body, req);
    try testing.expectEqualStrings(original, body.items());
}

test "appendReasoningEffortIfNeeded no-op when effort is auto" {
    var body = std_io.StringBuilder.init(testing.allocator);
    defer body.deinit();
    const original = "{\"model\":\"o3-mini\",\"temperature\":0.2}";
    try body.appendSlice(original);
    const req = types.ModelRequest{
        .model = "o3-mini",
        .prompt = "",
        .max_output_tokens = 1024,
        .reasoning_effort = .auto,
    };
    try appendReasoningEffortIfNeeded(&body, req);
    try testing.expectEqualStrings(original, body.items());
}
