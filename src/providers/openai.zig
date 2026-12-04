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

fn listModels(ctx: *anyopaque, allocator: std.mem.Allocator) ![]types.ModelInfo {
    const self: *OpenAIAdapter = @ptrCast(@alignCast(ctx));

    // `.cloud` with no key cannot discover anything, so it does not try.
    // `.compatible` always tries: these servers answer /v1/models
    // unauthenticated, and it is the only way to learn the model id and
    // the context window the operator actually loaded.
    const key = self.credential() catch return staticModels(allocator, self.flavor);

    const auth = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{key});
    defer allocator.free(auth);

    const endpoint = try std.fmt.allocPrint(allocator, "{s}/v1/models", .{self.base_url});
    defer allocator.free(endpoint);

    const raw = common.callHttpWithPolicy(allocator, .GET, endpoint, &.{auth}, null, self.listTimeoutMs(), self.flavor.egressPolicy()) catch |err| {
        std.log.warn("{s}: model discovery failed: {s}", .{ self.flavor.providerName(), @errorName(err) });
        return staticModels(allocator, self.flavor);
    };
    {
        defer allocator.free(raw);
        if (parseDiscoveredModels(allocator, raw, self.flavor)) |models| return models else |err| {
            std.log.warn("{s}: model discovery parse failed ({s}); falling back to built-in list", .{ self.flavor.providerName(), @errorName(err) });
        }
    }

    return staticModels(allocator, self.flavor);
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
            const delay_ms = common.adapterRetryDelayMs(response_headers, retries);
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
            const delay_ms = common.adapterRetryDelayMs(&.{}, retries);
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

const freeModelInfos = common.freeModelInfos;

/// What the cloud provider's own models carry when nothing was
/// discovered.
const default_context_window: usize = 128_000;

fn staticModels(allocator: std.mem.Allocator, flavor: Flavor) ![]types.ModelInfo {
    var out = std.array_list.Managed(types.ModelInfo).init(allocator);
    errdefer common.freeAndDeinitModelList(&out, allocator);
    // A compatible endpoint serves whatever the operator loaded, so
    // there is no honest built-in list: guessing `gpt-4.1` would offer a
    // model that cannot exist there. An empty list leaves `/model` and
    // `zcode models` saying nothing was discovered, which is true.
    if (flavor == .compatible) return out.toOwnedSlice();
    try common.appendModelInfoOwned(allocator, &out, "gpt-4.1", "openai", default_context_window);
    try common.appendModelInfoOwned(allocator, &out, "gpt-4.1-mini", "openai", default_context_window);
    return out.toOwnedSlice();
}

fn parseDiscoveredModels(allocator: std.mem.Allocator, json: []const u8, flavor: Flavor) ![]types.ModelInfo {
    var parsed = try parse_helpers.parseJsonBounded(std.json.Value, allocator, json);
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidResponse;
    const data = parsed.value.object.get("data") orelse return error.InvalidResponse;
    if (data != .array) return error.InvalidResponse;

    var out = std.array_list.Managed(types.ModelInfo).init(allocator);
    errdefer common.freeAndDeinitModelList(&out, allocator);

    for (data.array.items) |item| {
        if (item != .object) continue;
        const id = item.object.get("id") orelse continue;
        if (id != .string) continue;
        // A compatible endpoint's model id is whatever the operator
        // named their weights, so the chat-model heuristic -- which
        // exists to filter OpenAI's embedding and audio models out of a
        // long catalog -- cannot be applied to it. These servers serve
        // one or two models and they are the ones to use.
        if (flavor == .cloud and !isLikelyChatModel(id.string)) continue;

        // A window the server reported is authoritative; the 128k cloud
        // fallback is a guess and must not displace a configured
        // `model_context_window` (see `types.ModelInfo`).
        const reported = discoveredContextWindow(item.object);
        try common.appendModelInfoOwnedWithWindowAuthority(
            allocator,
            &out,
            id.string,
            flavor.providerName(),
            reported orelse default_context_window,
            reported != null,
        );
        if (out.items.len >= 64) break;
    }

    if (out.items.len == 0) return error.NoModels;
    return out.toOwnedSlice();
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
fn discoveredContextWindow(entry: std.json.ObjectMap) ?usize {
    const keys = [_][]const u8{ "max_model_len", "context_length", "context_window" };
    for (keys) |key| {
        const value = entry.get(key) orelse continue;
        if (value != .integer) continue;
        if (value.integer <= 0) continue;
        return @intCast(value.integer);
    }
    return null;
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
    const profile = @import("../core/model_tuning.zig").lookup(model);
    return .{
        .temperature = profile.temperature orelse requested,
        .disable_thinking = profile.disable_thinking,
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
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, c.entry, .{});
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

    const models = try parseDiscoveredModels(testing.allocator, body, .compatible);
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

    const models = try parseDiscoveredModels(testing.allocator, body, .compatible);
    defer common.freeModelInfos(testing.allocator, models);

    try testing.expectEqual(@as(usize, 2), models.len);
    try testing.expectEqual(@as(usize, default_context_window), models[0].context_window);
    try testing.expect(!models[0].window_is_authoritative);
    try testing.expectEqual(@as(usize, 8192), models[1].context_window);
    try testing.expect(models[1].window_is_authoritative);
}

test "model discovery keeps filtering OpenAI's catalog on the cloud flavor" {
    const body =
        "{\"object\":\"list\",\"data\":[{\"id\":\"gpt-4.1\"}," ++
        // `local-model-32b` is deliberately not an OpenAI-shaped name
        // and carries no `org/model` slash, so the cloud filter rejects
        // it; see `isLikelyChatModel`.
        "{\"id\":\"text-embedding-3-large\"},{\"id\":\"local-model-32b\"}]}";

    const cloud = try parseDiscoveredModels(testing.allocator, body, .cloud);
    defer common.freeModelInfos(testing.allocator, cloud);
    try testing.expectEqual(@as(usize, 1), cloud.len);
    try testing.expectEqualStrings("gpt-4.1", cloud[0].id);
    try testing.expectEqual(@as(usize, default_context_window), cloud[0].context_window);

    // The compatible flavor takes the list as given: the operator's
    // model ids are not OpenAI's and cannot be pattern-matched.
    const compatible = try parseDiscoveredModels(testing.allocator, body, .compatible);
    defer common.freeModelInfos(testing.allocator, compatible);
    try testing.expectEqual(@as(usize, 3), compatible.len);
}

test "staticModels offers no invented models for a compatible endpoint" {
    const compatible = try staticModels(testing.allocator, .compatible);
    defer common.freeModelInfos(testing.allocator, compatible);
    try testing.expectEqual(@as(usize, 0), compatible.len);

    const cloud = try staticModels(testing.allocator, .cloud);
    defer common.freeModelInfos(testing.allocator, cloud);
    try testing.expect(cloud.len > 0);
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
