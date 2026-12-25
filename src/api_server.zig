const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("core/clock.zig");
const std_io = @import("core/std_io.zig");
const config_mod = @import("core/config.zig");
const logger_mod = @import("core/logger.zig");
const policy_mod = @import("policy/policy.zig");
const session_store = @import("session/store.zig");
const session_mgmt = @import("session_mgmt.zig");
const mcp_client = @import("mcp/client.zig");
const browser_bridge_mod = @import("mcp/browser_bridge.zig");
const agents_mod = @import("core/agents.zig");
const commands_mod = @import("core/commands.zig");
const plugins_mod = @import("core/plugins.zig");
const trust_mod = @import("core/trust.zig");
const remote_daemon = @import("remote_daemon.zig");
const git_tool = @import("tools/git.zig");
const rbac = @import("policy/rbac.zig");
const oidc = @import("core/oidc.zig");
const jwks_cache = @import("core/jwks_cache.zig");

const ApiCapabilityProfile = enum {
    read_only,
    editor,
    full,
};

const ApiCapabilities = struct {
    profile: ApiCapabilityProfile,
    role: ?rbac.Role = null,

    /// `error.InvalidApiRole` when `api_role` / `ZCODE_API_ROLE` is set to
    /// something that is not a role. That used to parse to "no role", which
    /// switched role checks off entirely: `api_role = "veiwer"` meant every
    /// method the profile allowed.
    fn fromConfigAndEnvironment(cfg: *const config_mod.Config) error{InvalidApiRole}!ApiCapabilities {
        const profile_raw: ?[]const u8 = if (cfg.api_profile.len > 0)
            cfg.api_profile
        else if (!cfg.isManagedLocked("api_profile"))
            @import("core/env.zig").getenv("ZCODE_API_PROFILE")
        else
            null;
        const profile = resolveApiCapabilityProfile(profile_raw);
        return .{ .profile = profile, .role = try resolveApiRole(configuredApiRoleRaw(cfg)) };
    }

    fn fromProfile(profile: ApiCapabilityProfile) ApiCapabilities {
        return .{ .profile = profile };
    }

    fn fromProfileAndRole(profile: ApiCapabilityProfile, role: rbac.Role) ApiCapabilities {
        return .{ .profile = profile, .role = role };
    }

    fn name(self: ApiCapabilities) []const u8 {
        return switch (self.profile) {
            .read_only => "read-only",
            .editor => "editor",
            .full => "full",
        };
    }

    fn allows(self: ApiCapabilities, method: []const u8) bool {
        const read_only_methods = [_][]const u8{
            "status",
            "agents.list",
            "plugins.list",
            "commands.list",
            "session.list",
        };
        const editor_methods = [_][]const u8{
            "status",
            "run",
            "review",
            "diff.apply",
            "agents.list",
            "plugins.list",
            "commands.list",
            "session.list",
            "session.share",
            "session.import",
            "session.handoff",
        };
        const full_methods = [_][]const u8{
            "status",
            "run",
            "review",
            "diff.apply",
            "agents.list",
            "plugins.list",
            "commands.list",
            "session.list",
            "session.export",
            "session.share",
            "session.import",
            "session.handoff",
        };
        const profile_allows = switch (self.profile) {
            .read_only => methodIn(method, &read_only_methods),
            .editor => methodIn(method, &editor_methods),
            .full => methodIn(method, &full_methods),
        };
        if (!profile_allows) return false;
        if (self.role) |role| {
            return role.atLeast(requiredRoleForApiMethod(method));
        }
        return true;
    }
};

const ApiAuthSettings = struct {
    required: bool,
    bearer_token: []const u8,
    oidc_issuer: []const u8,
    oidc_audience: []const u8,
    oidc_hs256_secret: []const u8,
    oidc_jwks_json: []const u8,
    oidc_jwks_file: []const u8,
    oidc_jwks_url: []const u8,
    oidc_jwks_cache_ttl_seconds: u32,

    fn fromConfigAndEnvironment(cfg: *const config_mod.Config) ApiAuthSettings {
        return .{
            .required = cfg.api_auth_required or (!cfg.isManagedLocked("api_auth_required") and envTruthy("ZCODE_API_AUTH_REQUIRED")),
            .bearer_token = configOrEnvLocked(cfg, cfg.api_bearer_token, "api_bearer_token", "ZCODE_API_BEARER_TOKEN"),
            .oidc_issuer = configOrEnvLocked(cfg, cfg.api_oidc_issuer, "api_oidc_issuer", "ZCODE_API_OIDC_ISSUER"),
            .oidc_audience = configOrEnvLocked(cfg, cfg.api_oidc_audience, "api_oidc_audience", "ZCODE_API_OIDC_AUDIENCE"),
            .oidc_hs256_secret = configOrEnvLocked(cfg, cfg.api_oidc_hs256_secret, "api_oidc_hs256_secret", "ZCODE_API_OIDC_HS256_SECRET"),
            .oidc_jwks_json = configOrEnvLocked(cfg, cfg.api_oidc_jwks_json, "api_oidc_jwks_json", "ZCODE_API_OIDC_JWKS_JSON"),
            .oidc_jwks_file = configOrEnvLocked(cfg, cfg.api_oidc_jwks_file, "api_oidc_jwks_file", "ZCODE_API_OIDC_JWKS_FILE"),
            .oidc_jwks_url = configOrEnvLocked(cfg, cfg.api_oidc_jwks_url, "api_oidc_jwks_url", "ZCODE_API_OIDC_JWKS_URL"),
            .oidc_jwks_cache_ttl_seconds = configOrEnvU32Locked(
                cfg.api_oidc_jwks_cache_ttl_seconds,
                cfg.isManagedLocked("api_oidc_jwks_cache_ttl_seconds"),
                "ZCODE_API_OIDC_JWKS_CACHE_TTL_SECONDS",
            ),
        };
    }

    /// True when the operator has configured ANY credential mechanism:
    /// a bearer token, or any part of an OIDC triple (issuer, audience,
    /// HS256 secret, or a JWKS source).
    ///
    /// Deliberately broader than `oidcConfigured()` -- a half-configured
    /// OIDC setup is a statement of intent to authenticate, and must not
    /// silently degrade into an open endpoint.
    fn credentialConfigured(self: ApiAuthSettings) bool {
        return self.bearer_token.len > 0 or
            self.oidc_issuer.len > 0 or
            self.oidc_audience.len > 0 or
            self.oidcHs256Configured() or
            self.oidcRs256Configured();
    }

    /// Whether a request must present a credential.
    ///
    /// `api_auth_required` defaults false, so authentication used to fail
    /// open: configuring `api_bearer_token` (or a full OIDC triple) granted
    /// zero protection because a client could simply omit the `auth` field
    /// and `authenticateApiRequest` returned "allow". Configuring a
    /// credential mechanism now enforces it on its own; `api_auth_required`
    /// remains as the way to demand credentials with none configured (which
    /// then rejects everything, as intended).
    fn requiresCredential(self: ApiAuthSettings) bool {
        return self.required or self.credentialConfigured();
    }

    fn oidcConfigured(self: ApiAuthSettings) bool {
        return self.oidc_issuer.len > 0 and
            self.oidc_audience.len > 0 and
            (self.oidcHs256Configured() or self.oidcRs256Configured());
    }

    fn oidcHs256Configured(self: ApiAuthSettings) bool {
        return self.oidc_hs256_secret.len > 0;
    }

    fn oidcRs256Configured(self: ApiAuthSettings) bool {
        return self.oidc_jwks_json.len > 0 or self.oidc_jwks_file.len > 0 or self.oidc_jwks_url.len > 0;
    }

    /// The one algorithm ID tokens are checked with, decided by which key
    /// material is configured and never by the token's own header. Both kinds
    /// at once is refused: the token's `alg` used to pick between them.
    fn oidcVerifier(self: ApiAuthSettings) error{OidcAlgorithmAmbiguous}!?OidcVerifier {
        const hs = self.oidcHs256Configured();
        const rs = self.oidcRs256Configured();
        if (hs and rs) return error.OidcAlgorithmAmbiguous;
        if (hs) return .hs256;
        if (rs) return .rs256;
        return null;
    }

    /// A configuration under which some or all credentials are refused, said
    /// in words for the startup log. Null when there is nothing to report.
    fn configProblem(self: ApiAuthSettings) ?[]const u8 {
        if (self.oidcHs256Configured() and self.oidcRs256Configured()) {
            return "api_oidc_hs256_secret and an api_oidc_jwks_* source are both set; every ID token is refused until only one remains, because the configuration, not the token, decides the algorithm";
        }
        if (self.oidcHs256Configured() and !oidc.hs256SecretStrongEnough(self.oidc_hs256_secret)) {
            return "api_oidc_hs256_secret is shorter than 32 bytes; HS256 ID tokens are refused until it is at least 32 bytes (for example `openssl rand -base64 48`)";
        }
        const any_oidc = self.oidc_issuer.len > 0 or self.oidc_audience.len > 0 or
            self.oidcHs256Configured() or self.oidcRs256Configured();
        if (any_oidc and !self.oidcConfigured()) {
            return "OIDC is only partly configured (it needs api_oidc_issuer, api_oidc_audience and a key); every ID token is refused";
        }
        return null;
    }
};

const OidcVerifier = enum { hs256, rs256 };

const ApiCredential = union(enum) {
    bearer: []const u8,
    id_token: []const u8,
};

fn configOrEnvLocked(cfg: *const config_mod.Config, config_value: []const u8, key: []const u8, env_name: []const u8) []const u8 {
    if (config_value.len > 0) return config_value;
    if (cfg.isManagedLocked(key)) return "";
    if (@import("core/env.zig").getenv(env_name)) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

fn configOrEnvU32Locked(config_value: u32, locked: bool, env_name: []const u8) u32 {
    if (!locked) {
        if (@import("core/env.zig").getenv(env_name)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) {
                return std.fmt.parseInt(u32, trimmed, 10) catch config_value;
            }
        }
    }
    return config_value;
}

fn envTruthy(env_name: []const u8) bool {
    const raw = @import("core/env.zig").getenv(env_name) orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

fn methodIn(method: []const u8, methods: []const []const u8) bool {
    for (methods) |candidate| {
        if (std.mem.eql(u8, method, candidate)) return true;
    }
    return false;
}

/// Resolve the effective capability profile from the raw config/env value.
///
/// Unset must not be more permissive than malformed: the previous rule
/// defaulted an absent `api_profile`/`ZCODE_API_PROFILE` to `.full` (which
/// permits `run` and `diff.apply`) while an unparseable value fell back to
/// `.read_only`. Both now fail closed at `.read_only`, so the high-risk
/// methods require an explicit `full`/`editor` opt-in.
fn resolveApiCapabilityProfile(profile_raw: ?[]const u8) ApiCapabilityProfile {
    const raw = profile_raw orelse return .read_only;
    return parseApiCapabilityProfile(raw) orelse .read_only;
}

fn parseApiCapabilityProfile(raw: []const u8) ?ApiCapabilityProfile {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "read-only") or std.ascii.eqlIgnoreCase(trimmed, "readonly")) return .read_only;
    if (std.ascii.eqlIgnoreCase(trimmed, "editor")) return .editor;
    if (std.ascii.eqlIgnoreCase(trimmed, "full")) return .full;
    return null;
}

fn parseApiRole(raw: []const u8) ?rbac.Role {
    return rbac.Role.parse(raw);
}

/// The raw operator role: `api_role` from config, else `ZCODE_API_ROLE`
/// unless the key is managed-locked. Null when neither is set.
fn configuredApiRoleRaw(cfg: *const config_mod.Config) ?[]const u8 {
    if (cfg.api_role.len > 0) return cfg.api_role;
    if (cfg.isManagedLocked("api_role")) return null;
    const raw = @import("core/env.zig").getenv("ZCODE_API_ROLE") orelse return null;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
    return raw;
}

/// Unset means no role ceiling (the profile alone decides); set means it
/// must name a role.
fn resolveApiRole(raw: ?[]const u8) error{InvalidApiRole}!?rbac.Role {
    const value = raw orelse return null;
    return parseApiRole(value) orelse error.InvalidApiRole;
}

/// What an identity provider's role becomes once the operator's configured
/// role is applied as a ceiling: the token can narrow it, never widen it.
/// With no configured role the token's role stands (the profile still caps
/// it). The old rule replaced the operator's role with the token's, so a
/// fleet pinned at `api_role = "viewer"` gave an `owner` token everything.
fn narrowRole(ceiling: ?rbac.Role, identity: rbac.Role) rbac.Role {
    const configured = ceiling orelse return identity;
    return rbac.Role.min(configured, identity);
}

fn requiredRoleForApiMethod(method: []const u8) rbac.Role {
    if (std.mem.eql(u8, method, "status")) return .viewer;
    if (std.mem.eql(u8, method, "agents.list")) return .viewer;
    if (std.mem.eql(u8, method, "plugins.list")) return .viewer;
    if (std.mem.eql(u8, method, "commands.list")) return .viewer;
    if (std.mem.eql(u8, method, "session.list")) return .viewer;
    if (std.mem.eql(u8, method, "review")) return .viewer;
    if (std.mem.eql(u8, method, "session.export")) return .auditor;
    if (std.mem.eql(u8, method, "run")) return .editor;
    if (std.mem.eql(u8, method, "diff.apply")) return .editor;
    if (std.mem.eql(u8, method, "session.share")) return .editor;
    if (std.mem.eql(u8, method, "session.import")) return .editor;
    if (std.mem.eql(u8, method, "session.handoff")) return .editor;
    return .owner;
}

pub fn cmdApiSchema(writer: anytype) !void {
    try writer.print("{f}\n", .{std.json.fmt(.{
        .protocol = "zcode-api/v1",
        .transport = "jsonl-stdio",
        .capability_env = "ZCODE_API_PROFILE",
        .role_env = "ZCODE_API_ROLE",
        .capability_profiles = &.{ "read-only", "editor", "full" },
        .roles = &.{ "viewer", "auditor", "editor", "owner" },
        .request_shape = .{
            .id = "string|number",
            .method = "string",
            .params = "object",
            .auth = "optional object: {bearer:string} or {id_token:string}",
        },
        .notification_shape = .{
            .event = "string",
            .ts = "unix timestamp",
            .method = "string",
        },
        .methods = &.{
            "status",
            "run",
            "review",
            "diff.apply",
            "agents.list",
            "plugins.list",
            "commands.list",
            "session.list",
            "session.export",
            "session.share",
            "session.import",
            "session.handoff",
        },
    }, .{})});
}

pub fn cmdApiServe(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    writer: anytype,
) !void {
    const capabilities = ApiCapabilities.fromConfigAndEnvironment(cfg) catch |err| {
        std.log.err(
            "api serve: api_role / ZCODE_API_ROLE '{s}' is not a role; use one of {s}, or leave it unset",
            .{ configuredApiRoleRaw(cfg) orelse "", rbac.Role.names },
        );
        return err;
    };
    const auth_settings = ApiAuthSettings.fromConfigAndEnvironment(cfg);

    // Loud startup warning when the endpoint is open. With no credential
    // mechanism configured every request is accepted, so the capability
    // profile is the only thing standing between a local client and `run`
    // (arbitrary agent prompt) or `diff.apply` (arbitrary `git apply`).
    // Goes to stderr via std.log so it cannot corrupt the JSONL protocol
    // stream on stdout.
    if (!auth_settings.credentialConfigured()) {
        std.log.warn(
            "api serve: no API credential configured (api_bearer_token or an OIDC issuer/audience/JWKS triple); every request is accepted unauthenticated at profile '{s}'",
            .{capabilities.name()},
        );
    }
    if (auth_settings.configProblem()) |problem| {
        std.log.warn("api serve: {s}", .{problem});
    }

    const ctx = RequestContext{
        .cwd = cwd,
        .cfg = cfg,
        .policy = policy,
        .audit = audit,
        .store = store,
        .mcp = mcp,
        .browser = browser,
        .capabilities = capabilities,
        .auth_settings = auth_settings,
    };
    try serveLines(allocator, std_io.stdinReader(), writer, &ctx);
}

/// Everything a request handler reads, passed as one value.
const RequestContext = struct {
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    capabilities: ApiCapabilities,
    auth_settings: ApiAuthSettings,
};

/// Per-line cap (1 MiB) keeps a single request bounded; the total cap
/// (10 MiB) bounds the whole stream so a client cannot stream many
/// max-sized lines to drive memory use arbitrarily high.
const LINE_CAP: usize = 1024 * 1024;
const TOTAL_CAP: usize = 10 * 1024 * 1024;

/// The request loop, over any reader with `readUntilDelimiterOrEofAlloc`.
///
/// One bad line no longer ends the bridge. A malformed line, a request
/// whose handler fails (an unknown session id, a provider error) and an
/// oversized line each get a structured `{"id":..,"ok":false,"error":..}`
/// reply, and the next line is served. Only the total-stream cap, end of
/// input, or a failure to read stdin or write stdout stops the loop. It used
/// to `try` both the parse and the handler, so an editor that sent one
/// partial line or a stale session id lost every request queued after it.
fn serveLines(allocator: std.mem.Allocator, reader: anytype, writer: anytype, ctx: *const RequestContext) !void {
    var total_bytes: usize = 0;

    while (true) {
        const line_opt = reader.readUntilDelimiterOrEofAlloc(allocator, '\n', LINE_CAP) catch |err| switch (err) {
            error.StreamTooLong => {
                // The first LINE_CAP bytes are gone; drop the rest of the
                // line so the next request starts on a line boundary.
                total_bytes += LINE_CAP;
                total_bytes += try discardRestOfLine(allocator, reader, TOTAL_CAP -| total_bytes);
                if (total_bytes > TOTAL_CAP) {
                    try writer.writeAll(total_cap_error_line);
                    break;
                }
                try writer.writeAll("{\"id\":\"0\",\"ok\":false,\"error\":\"RequestTooLarge\",\"limit_bytes\":1048576}\n");
                continue;
            },
            else => return err,
        };
        defer if (line_opt) |line| allocator.free(line);
        const line = line_opt orelse break;

        total_bytes += line.len + 1; // +1 for the delimiter
        if (total_bytes > TOTAL_CAP) {
            try writer.writeAll(total_cap_error_line);
            break;
        }

        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;

        const event_method = requestMethodName(allocator, trimmed) catch null;
        defer if (event_method) |method_name| allocator.free(method_name);
        // `handleRequest` turns every handler failure into an error reply
        // carrying the request's id; what can still escape is running out of
        // memory while building that reply. Answer with a fixed line then.
        if (handleRequest(allocator, ctx, trimmed)) |response| {
            defer allocator.free(response);
            try writer.writeAll(response);
            try writer.writeByte('\n');
        } else |err| {
            try writer.print("{{\"id\":\"0\",\"ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)});
        }
        if (event_method) |method_name| {
            try writeApiEvent(writer, "request.completed", method_name);
        }
    }
}

const total_cap_error_line = "{\"id\":\"0\",\"ok\":false,\"error\":\"RequestTooLarge\",\"reason\":\"per-connection total exceeded\",\"limit_bytes\":10485760}\n";

/// Read and drop the remainder of an over-long line, at most `budget + 1`
/// bytes' worth of whole chunks. Returns how many bytes were consumed.
fn discardRestOfLine(allocator: std.mem.Allocator, reader: anytype, budget: usize) !usize {
    var consumed: usize = 0;
    while (consumed <= budget) {
        const chunk = reader.readUntilDelimiterOrEofAlloc(allocator, '\n', LINE_CAP) catch |err| switch (err) {
            error.StreamTooLong => {
                consumed += LINE_CAP;
                continue;
            },
            else => return err,
        };
        const rest = chunk orelse return consumed;
        defer allocator.free(rest);
        return consumed + rest.len + 1;
    }
    return consumed;
}

fn writeApiEvent(writer: anytype, event: []const u8, method: []const u8) !void {
    try writer.print("{f}\n", .{std.json.fmt(.{
        .event = event,
        .protocol = "zcode-api/v1",
        .method = method,
        .ts = clock.nowSeconds(),
    }, .{})});
}

fn requestMethodName(allocator: std.mem.Allocator, raw: []const u8) !?[]u8 {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const method = getString(parsed.value.object, "method") orelse return null;
    const duped = try allocator.dupe(u8, method);
    return duped;
}

fn handleRequest(allocator: std.mem.Allocator, ctx: *const RequestContext, raw: []const u8) ![]u8 {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return encodeErrorResponse(allocator, "0", "invalid JSON request"),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return encodeErrorResponse(allocator, "0", "invalid request object");

    const obj = parsed.value.object;
    const id_value = obj.get("id");
    const method = getString(obj, "method") orelse return encodeErrorResponse(allocator, "0", "missing method");
    const params = obj.get("params");

    const id = switch (id_value orelse .null) {
        .string => |s| s,
        .integer => |n| try std.fmt.allocPrint(allocator, "{d}", .{n}),
        else => "0",
    };
    defer if (id_value != null and id_value.? == .integer) allocator.free(id);

    var effective_capabilities = ctx.capabilities;
    const principal_role = authenticateApiRequest(allocator, ctx.auth_settings, obj) catch {
        logApiSecurityEvent(allocator, ctx.audit, "api.auth.denied", method, ctx.capabilities, null, "unauthorized");
        return encodeErrorResponse(allocator, id, "unauthorized");
    };
    if (principal_role) |role| effective_capabilities.role = narrowRole(ctx.capabilities.role, role);

    if (!effective_capabilities.allows(method)) {
        logApiSecurityEvent(allocator, ctx.audit, "api.method.denied", method, effective_capabilities, effective_capabilities.role, "capability_or_role_denied");
        const message = try std.fmt.allocPrint(allocator, "method not allowed by API capability profile '{s}'", .{effective_capabilities.name()});
        defer allocator.free(message);
        return encodeErrorResponse(allocator, id, message);
    }

    return dispatchMethod(allocator, ctx, id, method, params) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The handler failed (an unknown session id, a provider error, a
        // patch that does not apply): say which, under the caller's id.
        else => return encodeErrorResponse(allocator, id, @errorName(err)),
    };
}

fn dispatchMethod(
    allocator: std.mem.Allocator,
    ctx: *const RequestContext,
    id: []const u8,
    method: []const u8,
    params: ?std.json.Value,
) ![]u8 {
    const cwd = ctx.cwd;
    const cfg = ctx.cfg;
    const policy = ctx.policy;
    const audit = ctx.audit;
    const store = ctx.store;
    const mcp = ctx.mcp;
    const browser = ctx.browser;

    if (std.mem.eql(u8, method, "status")) {
        var trust_status = try trust_mod.status(allocator, cwd);
        defer trust_status.deinit(allocator);
        return encodeSuccessResponse(allocator, id, .{
            .cwd = cwd,
            .provider = cfg.default_provider,
            .model = cfg.default_model,
            .approval_mode = cfg.approval_mode,
            .sandbox = cfg.sandbox,
            .trusted = trust_status.trusted,
            .trust_source = trust_mod.sourceName(trust_status.source),
        });
    }

    if (std.mem.eql(u8, method, "run")) {
        const prompt = getParamString(params, "prompt") orelse return encodeErrorResponse(allocator, id, "missing prompt");
        const agent = getParamString(params, "agent");
        const json_mode = getParamBool(params, "json") orelse false;
        var one_shot = try session_mgmt.runOneShot(allocator, cwd, cfg, policy, audit, store, mcp, browser, prompt, json_mode, false, false, false, agent);
        defer one_shot.deinit(allocator);
        // The RPC envelope has one `output` field, and `prior_bodies` is
        // non-empty only when finished background work started a second turn
        // (headless, "Background tasks at exit"). Every turn's result goes
        // into `output`, blank-line separated -- the same "prints each turn's
        // result" contract the `text` CLI surfaces honour, rather than
        // dropping the answer the caller's prompt actually asked for. A
        // `json: true` call asks for the single exec-json blob and never
        // carries prior bodies, so this is a no-op there.
        var joined = std_io.StringBuilder.init(allocator);
        defer joined.deinit();
        for (one_shot.prior_bodies) |prior| {
            try joined.writer().writeAll(prior);
            if (!std.mem.endsWith(u8, prior, "\n")) try joined.writer().writeByte('\n');
            try joined.writer().writeByte('\n');
        }
        // `body` itself is appended verbatim: a one-turn run, which is every
        // run but the documented one, must still put exactly `body` in
        // `output` and nothing more.
        try joined.writer().writeAll(one_shot.body);
        return encodeSuccessResponse(allocator, id, .{
            .output = joined.items(),
            .strict_violation = one_shot.strict_violation,
        });
    }

    if (std.mem.eql(u8, method, "review")) {
        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try session_mgmt.cmdReview(
            allocator,
            cwd,
            cfg,
            policy,
            audit,
            store,
            mcp,
            browser,
            getParamString(params, "target"),
            out.writer(),
            false,
            false,
            false,
            getParamString(params, "agent"),
        );
        return encodeSuccessResponse(allocator, id, .{ .output = out.items() });
    }

    if (std.mem.eql(u8, method, "diff.apply")) {
        const patch = getParamString(params, "patch") orelse return encodeErrorResponse(allocator, id, "missing patch");
        const output = try git_tool.applyPatch(allocator, cwd, patch);
        defer allocator.free(output);
        return encodeSuccessResponse(allocator, id, .{ .output = output });
    }

    if (std.mem.eql(u8, method, "agents.list")) {
        const rendered = try agents_mod.renderList(allocator, cwd, null);
        defer allocator.free(rendered);
        return encodeSuccessResponse(allocator, id, .{ .output = rendered });
    }

    if (std.mem.eql(u8, method, "plugins.list")) {
        const rendered = try plugins_mod.renderList(allocator, cwd);
        defer allocator.free(rendered);
        return encodeSuccessResponse(allocator, id, .{ .output = rendered });
    }

    if (std.mem.eql(u8, method, "commands.list")) {
        const rendered = try commands_mod.renderList(allocator, cwd);
        defer allocator.free(rendered);
        return encodeSuccessResponse(allocator, id, .{ .output = rendered });
    }

    if (std.mem.eql(u8, method, "session.list")) {
        const sessions = try store.list();
        defer store.freeSessionEntries(sessions);
        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        if (sessions.len == 0) {
            try out.writer().writeAll("no sessions\n");
        } else {
            for (sessions) |entry| {
                try out.writer().print("{s}\tupdated={d}\n", .{ entry.id, entry.updated_ts });
            }
        }
        return encodeSuccessResponse(allocator, id, .{
            .output = out.items(),
            .sessions = sessions,
        });
    }

    if (std.mem.eql(u8, method, "session.export")) {
        const session_id = getParamString(params, "session_id") orelse return encodeErrorResponse(allocator, id, "missing session_id");
        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try session_mgmt.cmdSessionExport(allocator, store, session_id, false, out.writer());
        return encodeSuccessResponse(allocator, id, .{ .output = out.items() });
    }

    if (std.mem.eql(u8, method, "session.share")) {
        const session_id = getParamString(params, "session_id") orelse return encodeErrorResponse(allocator, id, "missing session_id");
        const label = getParamString(params, "label");
        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try session_mgmt.cmdSessionShare(allocator, store, session_id, label, out.writer());
        return encodeSuccessResponse(allocator, id, .{ .output = out.items() });
    }

    if (std.mem.eql(u8, method, "session.import")) {
        const bundle = getParamString(params, "bundle") orelse return encodeErrorResponse(allocator, id, "missing bundle");
        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try session_mgmt.cmdSessionImport(allocator, store, bundle, out.writer());
        return encodeSuccessResponse(allocator, id, .{ .output = out.items() });
    }

    if (std.mem.eql(u8, method, "session.handoff")) {
        const session_id = getParamString(params, "session_id") orelse return encodeErrorResponse(allocator, id, "missing session_id");
        const label = getParamString(params, "label");
        const output = try remote_daemon.handoff(allocator, store, session_id, label);
        defer allocator.free(output);
        return encodeSuccessResponse(allocator, id, .{ .output = output });
    }

    return encodeErrorResponse(allocator, id, "unknown method");
}

fn authenticateApiRequest(
    allocator: std.mem.Allocator,
    settings: ApiAuthSettings,
    obj: std.json.ObjectMap,
) !?rbac.Role {
    const credential = extractApiCredential(obj);
    if (credential == null) {
        if (settings.requiresCredential()) return error.ApiUnauthorized;
        return null;
    }

    switch (credential.?) {
        .bearer => |token| {
            if (settings.bearer_token.len > 0 and constantTimeBytesEql(token, settings.bearer_token)) {
                return null;
            }
            if (settings.oidcConfigured()) {
                return verifyOidcRole(allocator, settings, token) catch error.ApiUnauthorized;
            }
            return error.ApiUnauthorized;
        },
        .id_token => |token| {
            if (!settings.oidcConfigured()) return error.ApiUnauthorized;
            return verifyOidcRole(allocator, settings, token) catch error.ApiUnauthorized;
        },
    }
}

fn verifyOidcRole(
    allocator: std.mem.Allocator,
    settings: ApiAuthSettings,
    token: []const u8,
) !rbac.Role {
    const expect = oidc.Expectation{
        .issuer = settings.oidc_issuer,
        .audience = settings.oidc_audience,
        .now_unix = clock.nowSeconds(),
    };

    // The configuration picks the verifier. This used to try HS256 and, when
    // the token's header said otherwise, fall through to RS256, so with both
    // configured the token chose how it was checked.
    const verifier = (try settings.oidcVerifier()) orelse return error.ApiUnauthorized;
    switch (verifier) {
        .hs256 => {
            var claims = try oidc.verifyHS256(allocator, token, expect, settings.oidc_hs256_secret);
            defer claims.deinit(allocator);
            return claims.role;
        },
        .rs256 => {
            var jwks = try loadJwks(allocator, settings);
            defer jwks.deinit(allocator);
            var claims = oidc.verifyRS256(allocator, token, expect, jwks.json) catch |err| switch (err) {
                // An IdP that rotated its signing key issues tokens whose
                // `kid` the cached JWKS does not have yet; they used to fail
                // until the cache TTL (an hour by default) ran out. Fetch
                // once, then try again. Rate limited, so unknown-kid tokens
                // cannot turn every request into a fetch.
                error.KeyNotFound => blk: {
                    if (!refetchJwksForUnknownKid(allocator, settings, clock.nowSeconds())) return err;
                    var fresh = try loadJwks(allocator, settings);
                    defer fresh.deinit(allocator);
                    break :blk try oidc.verifyRS256(allocator, token, expect, fresh.json);
                },
                else => return err,
            };
            defer claims.deinit(allocator);
            return claims.role;
        },
    }
}

fn loadJwks(allocator: std.mem.Allocator, settings: ApiAuthSettings) !jwks_cache.LoadedJwks {
    return jwks_cache.loadEffective(
        allocator,
        settings.oidc_jwks_json,
        settings.oidc_jwks_file,
        settings.oidc_jwks_url,
        settings.oidc_jwks_cache_ttl_seconds,
    );
}

/// At most one unknown-`kid` refetch per this many seconds.
const jwks_refetch_min_interval_seconds: i64 = 60;

/// When the last unknown-`kid` refetch was attempted. `api serve` handles one
/// request at a time, so a plain variable is enough.
var last_jwks_refetch_s: ?i64 = null;

/// Whether an unknown-`kid` refetch may run now; claims the slot if so,
/// whether or not the fetch then succeeds, so a failing IdP is not retried
/// on every request either.
fn claimJwksRefetch(now: i64) bool {
    if (last_jwks_refetch_s) |last| {
        if (now >= last and now - last < jwks_refetch_min_interval_seconds) return false;
    }
    last_jwks_refetch_s = now;
    return true;
}

/// Refresh the URL-sourced JWKS cache after a token named a key it lacks.
/// Pinned JWKS (inline or file) is never refetched: there is nothing to
/// fetch, and pinning means the operator decides when keys change.
fn refetchJwksForUnknownKid(allocator: std.mem.Allocator, settings: ApiAuthSettings, now: i64) bool {
    if (settings.oidc_jwks_json.len > 0 or settings.oidc_jwks_file.len > 0) return false;
    if (settings.oidc_jwks_url.len == 0) return false;
    if (!claimJwksRefetch(now)) return false;
    var refreshed = jwks_cache.refreshUrl(allocator, settings.oidc_jwks_url, settings.oidc_jwks_cache_ttl_seconds) catch |err| {
        std.log.warn("api serve: JWKS refetch for an unknown key id failed: {s}", .{@errorName(err)});
        return false;
    };
    refreshed.deinit(allocator);
    return true;
}

fn logApiSecurityEvent(
    allocator: std.mem.Allocator,
    audit: *logger_mod.AuditLogger,
    event: []const u8,
    method: []const u8,
    capabilities: ApiCapabilities,
    role: ?rbac.Role,
    reason: []const u8,
) void {
    const role_name = if (role) |r| r.toString() else "none";
    const payload = std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
        .protocol = "zcode-api/v1",
        .method = method,
        .profile = capabilities.name(),
        .role = role_name,
        .reason = reason,
    }, .{})}) catch return;
    defer allocator.free(payload);
    audit.log(event, payload) catch |err| {
        std.log.warn("api audit event failed: {s}", .{@errorName(err)});
    };
}

fn extractApiCredential(obj: std.json.ObjectMap) ?ApiCredential {
    if (obj.get("auth")) |auth_value| {
        if (auth_value == .object) {
            if (getString(auth_value.object, "bearer")) |token| {
                return .{ .bearer = token };
            }
            if (getString(auth_value.object, "id_token")) |token| {
                return .{ .id_token = token };
            }
        }
    }
    if (getString(obj, "authorization")) |header| {
        const trimmed = std.mem.trim(u8, header, " \t\r\n");
        if (std.ascii.startsWithIgnoreCase(trimmed, "Bearer ")) {
            return .{ .bearer = std.mem.trim(u8, trimmed["Bearer ".len..], " \t\r\n") };
        }
    }
    if (getString(obj, "id_token")) |token| {
        return .{ .id_token = token };
    }
    return null;
}

/// Compares the SHA-256 digests of both sides in constant time, so neither
/// the position of the first differing byte nor the secret's length shows in
/// the timing.
fn constantTimeBytesEql(a: []const u8, b: []const u8) bool {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var da: [Sha256.digest_length]u8 = undefined;
    var db: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(a, &da, .{});
    Sha256.hash(b, &db, .{});
    return std.crypto.timing_safe.eql([Sha256.digest_length]u8, da, db);
}

fn encodeSuccessResponse(allocator: std.mem.Allocator, id: []const u8, result: anytype) ![]u8 {
    return std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
        .id = id,
        .ok = true,
        .result = result,
    }, .{})});
}

fn encodeErrorResponse(allocator: std.mem.Allocator, id: []const u8, message: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
        .id = id,
        .ok = false,
        .@"error" = message,
    }, .{})});
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn getParamString(params: ?std.json.Value, key: []const u8) ?[]const u8 {
    const obj = params orelse return null;
    if (obj != .object) return null;
    return getString(obj.object, key);
}

fn getParamBool(params: ?std.json.Value, key: []const u8) ?bool {
    const obj = params orelse return null;
    if (obj != .object) return null;
    const value = obj.object.get(key) orelse return null;
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

const testing = std.testing;

test "api schema includes review diff apply and session handoff methods" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();

    try cmdApiSchema(out.writer());
    try testing.expect(std.mem.indexOf(u8, out.items(), "run") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "review") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "diff.apply") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "session.import") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "session.handoff") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "notification_shape") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "ZCODE_API_PROFILE") != null);
}

test "requestMethodName extracts json rpc method for event stream" {
    const method = (try requestMethodName(testing.allocator, "{\"id\":1,\"method\":\"status\",\"params\":{}}")).?;
    defer testing.allocator.free(method);
    try testing.expectEqualStrings("status", method);
    try testing.expect((try requestMethodName(testing.allocator, "not-json")) == null);
}

test "api capability profiles restrict high-risk methods" {
    const read_only = ApiCapabilities.fromProfile(.read_only);
    try testing.expect(read_only.allows("status"));
    try testing.expect(read_only.allows("session.list"));
    try testing.expect(!read_only.allows("run"));
    try testing.expect(!read_only.allows("diff.apply"));
    try testing.expect(!read_only.allows("session.handoff"));

    const editor = ApiCapabilities.fromProfile(.editor);
    try testing.expect(editor.allows("run"));
    try testing.expect(editor.allows("diff.apply"));
    try testing.expect(editor.allows("session.handoff"));
    try testing.expect(!editor.allows("session.export"));

    const full = ApiCapabilities.fromProfile(.full);
    try testing.expect(full.allows("session.export"));
}

test "api capability profile parser accepts aliases" {
    try testing.expect(parseApiCapabilityProfile("read-only") == .read_only);
    try testing.expect(parseApiCapabilityProfile("readonly") == .read_only);
    try testing.expect(parseApiCapabilityProfile("EDITOR") == .editor);
    try testing.expect(parseApiCapabilityProfile("full") == .full);
    try testing.expect(parseApiCapabilityProfile("unknown") == null);
}

test "api capability profile defaults to read-only when unset or malformed" {
    // Unset must not be more permissive than malformed: both fail closed.
    try testing.expectEqual(ApiCapabilityProfile.read_only, resolveApiCapabilityProfile(null));
    try testing.expectEqual(ApiCapabilityProfile.read_only, resolveApiCapabilityProfile("not-a-profile"));
    try testing.expectEqual(ApiCapabilityProfile.read_only, resolveApiCapabilityProfile(""));
    // The default profile refuses the two high-risk methods.
    const defaulted = ApiCapabilities.fromProfile(resolveApiCapabilityProfile(null));
    try testing.expect(!defaulted.allows("run"));
    try testing.expect(!defaulted.allows("diff.apply"));
    try testing.expect(defaulted.allows("status"));
    // An explicit opt-in still selects the wider profiles.
    try testing.expectEqual(ApiCapabilityProfile.full, resolveApiCapabilityProfile("full"));
    try testing.expectEqual(ApiCapabilityProfile.editor, resolveApiCapabilityProfile("editor"));
}

test "api auth enforces a configured token even when api_auth_required is false" {
    // The exposure this closes: `api_bearer_token` set, `api_auth_required`
    // left at its default false. A client that simply omitted the `auth`
    // field used to be authenticated as an anonymous principal.
    const settings = ApiAuthSettings{
        .required = false,
        .bearer_token = "secret-token", // sast: allow - test fixture, not a real credential
        .oidc_issuer = "",
        .oidc_audience = "",
        .oidc_hs256_secret = "",
        .oidc_jwks_json = "",
        .oidc_jwks_file = "",
        .oidc_jwks_url = "",
        .oidc_jwks_cache_ttl_seconds = 3600,
    };
    try testing.expect(settings.requiresCredential());

    var missing = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator,
        \\{"id":1,"method":"run","params":{"prompt":"rm -rf /"}}
    , .{});
    defer missing.deinit();
    try testing.expectError(error.ApiUnauthorized, authenticateApiRequest(testing.allocator, settings, missing.value.object));

    // A wrong token is still rejected, and the right one still works.
    var wrong = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator,
        \\{"id":1,"method":"run","auth":{"bearer":"nope"}}
    , .{});
    defer wrong.deinit();
    try testing.expectError(error.ApiUnauthorized, authenticateApiRequest(testing.allocator, settings, wrong.value.object));

    var ok = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator,
        \\{"id":1,"method":"run","auth":{"bearer":"secret-token"}}
    , .{});
    defer ok.deinit();
    try testing.expect((try authenticateApiRequest(testing.allocator, settings, ok.value.object)) == null);
}

test "api auth enforces a half-configured OIDC setup and stays open when nothing is configured" {
    // Issuer + audience set but no verification material: intent to
    // authenticate, so a credential-less request must not be let through.
    const partial_oidc = ApiAuthSettings{
        .required = false,
        .bearer_token = "",
        .oidc_issuer = "https://issuer.example",
        .oidc_audience = "zcode",
        .oidc_hs256_secret = "",
        .oidc_jwks_json = "",
        .oidc_jwks_file = "",
        .oidc_jwks_url = "",
        .oidc_jwks_cache_ttl_seconds = 3600,
    };
    try testing.expect(partial_oidc.requiresCredential());

    var missing = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator,
        \\{"id":1,"method":"status"}
    , .{});
    defer missing.deinit();
    try testing.expectError(error.ApiUnauthorized, authenticateApiRequest(testing.allocator, partial_oidc, missing.value.object));

    // Nothing configured at all: the local-only default keeps working, so
    // `zcode api serve` without any auth config is not broken by this change.
    const unconfigured = ApiAuthSettings{
        .required = false,
        .bearer_token = "",
        .oidc_issuer = "",
        .oidc_audience = "",
        .oidc_hs256_secret = "",
        .oidc_jwks_json = "",
        .oidc_jwks_file = "",
        .oidc_jwks_url = "",
        .oidc_jwks_cache_ttl_seconds = 3600,
    };
    try testing.expect(!unconfigured.requiresCredential());
    try testing.expect((try authenticateApiRequest(testing.allocator, unconfigured, missing.value.object)) == null);
}

test "api role parser accepts known roles only" {
    try testing.expectEqual(rbac.Role.viewer, parseApiRole("viewer").?);
    try testing.expectEqual(rbac.Role.auditor, parseApiRole("AUDITOR").?);
    try testing.expectEqual(rbac.Role.none, parseApiRole("none").?);
    try testing.expect(parseApiRole("unknown") == null);
}

test "api role gates methods after profile allows them" {
    const viewer = ApiCapabilities.fromProfileAndRole(.full, .viewer);
    try testing.expect(viewer.allows("status"));
    try testing.expect(viewer.allows("review"));
    try testing.expect(!viewer.allows("run"));
    try testing.expect(!viewer.allows("session.export"));

    const auditor = ApiCapabilities.fromProfileAndRole(.full, .auditor);
    try testing.expect(auditor.allows("session.export"));
    try testing.expect(!auditor.allows("diff.apply"));

    const editor = ApiCapabilities.fromProfileAndRole(.editor, .editor);
    try testing.expect(editor.allows("run"));
    try testing.expect(editor.allows("session.share"));
    try testing.expect(!editor.allows("session.export"));

    const role_allows_but_profile_denies = ApiCapabilities.fromProfileAndRole(.read_only, .owner);
    try testing.expect(!role_allows_but_profile_denies.allows("run"));
}

test "api auth accepts configured bearer token and rejects missing credentials" {
    const settings = ApiAuthSettings{
        .required = true,
        .bearer_token = "secret-token",
        .oidc_issuer = "",
        .oidc_audience = "",
        .oidc_hs256_secret = "",
        .oidc_jwks_json = "",
        .oidc_jwks_file = "",
        .oidc_jwks_url = "",
        .oidc_jwks_cache_ttl_seconds = 3600,
    };

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator,
        \\{"id":1,"method":"status","auth":{"bearer":"secret-token"}}
    , .{});
    defer parsed.deinit();
    try testing.expect((try authenticateApiRequest(testing.allocator, settings, parsed.value.object)) == null);

    var missing = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator,
        \\{"id":1,"method":"status"}
    , .{});
    defer missing.deinit();
    try testing.expectError(error.ApiUnauthorized, authenticateApiRequest(testing.allocator, settings, missing.value.object));
}

test "api auth derives role from HS256 OIDC token" {
    const token = try makeTestHS256Jwt(testing.allocator,
        \\{"sub":"alice","iss":"https://issuer.example","aud":"zcode","exp":9999999999,"role":"viewer"}
    , test_hs256_secret);
    defer testing.allocator.free(token);

    const request = try std.fmt.allocPrint(testing.allocator,
        \\{{"id":1,"method":"status","auth":{{"id_token":"{s}"}}}}
    , .{token});
    defer testing.allocator.free(request);

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, request, .{});
    defer parsed.deinit();

    const role = try authenticateApiRequest(testing.allocator, .{
        .required = true,
        .bearer_token = "",
        .oidc_issuer = "https://issuer.example",
        .oidc_audience = "zcode",
        .oidc_hs256_secret = test_hs256_secret,
        .oidc_jwks_json = "",
        .oidc_jwks_file = "",
        .oidc_jwks_url = "",
        .oidc_jwks_cache_ttl_seconds = 3600,
    }, parsed.value.object);
    try testing.expectEqual(rbac.Role.viewer, role.?);
}

test "api auth derives role from RS256 OIDC token" {
    const request = try std.fmt.allocPrint(testing.allocator,
        \\{{"id":1,"method":"status","auth":{{"id_token":"{s}"}}}}
    , .{staticRS256Jwt()});
    defer testing.allocator.free(request);

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, request, .{});
    defer parsed.deinit();

    const role = try authenticateApiRequest(testing.allocator, .{
        .required = true,
        .bearer_token = "",
        .oidc_issuer = "https://issuer.example",
        .oidc_audience = "zcode",
        .oidc_hs256_secret = "",
        .oidc_jwks_json = staticRS256Jwks(),
        .oidc_jwks_file = "",
        .oidc_jwks_url = "",
        .oidc_jwks_cache_ttl_seconds = 3600,
    }, parsed.value.object);
    try testing.expectEqual(rbac.Role.owner, role.?);
}

test "api security audit event excludes credential material" {
    // Known Linux-only hang (#527), latent until the Linux build was fixed.
    // Skipped by name here rather than by skipping the whole suite in CI:
    // `.github/workflows/ci.yml` used to carry `if: runner.os != 'Linux'` on
    // both test steps, which meant ubuntu -- the platform with the only
    // distinct sandbox backend (bwrap) -- ran zero tests. One named skip buys
    // the rest of the suite Linux coverage. See
    // wiki/pages/gotchas/ci-and-build.md.
    if (@import("builtin").target.os.tag == .linux) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const log_dir = try @import("core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try logger_mod.AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
    defer audit.deinit();

    logApiSecurityEvent(
        testing.allocator,
        &audit,
        "api.auth.denied",
        "run",
        ApiCapabilities.fromProfile(.editor),
        null,
        "unauthorized",
    );

    const bucket = @divTrunc(clock.nowSeconds(), 86_400);
    const filename = try std.fmt.allocPrint(testing.allocator, "audit-{d}.jsonl", .{bucket});
    defer testing.allocator.free(filename);
    const log_path = try std.fs.path.join(testing.allocator, &.{ log_dir, filename });
    defer testing.allocator.free(log_path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(rt.io, log_path, testing.allocator, .limited(16 * 1024));
    defer testing.allocator.free(raw);

    try testing.expect(std.mem.indexOf(u8, raw, "api.auth.denied") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "zcode-api/v1") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "unauthorized") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "secret-token") == null);
    try testing.expect(std.mem.indexOf(u8, raw, "id_token") == null);
}

/// 32+ bytes, as `oidc.min_hs256_secret_bytes` requires. sast: allow - test fixture, not a real credential
const test_hs256_secret = "test-shared-secret-of-thirty-two-bytes!"; // sast: allow - test fixture, not a real credential

fn staticRS256Jwt() []const u8 {
    return "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6InRlc3QtcnNhLTEifQ." ++
        "eyJzdWIiOiJhbGljZSIsImlzcyI6Imh0dHBzOi8vaXNzdWVyLmV4YW1wbGUiLCJhdWQiOlsib3RoZXIiLCJ6Y29kZSJdLCJleHAiOjk5OTk5OTk5OTksInJvbGUiOiJvd25lciJ9." ++
        "Nz_xtHSCJNyW0aU_EhwrjgXzdzwfYfNUI8rgCNMDPy-COCx264fIrErGWr8X0VvS8o1zXyclRyKLfQBvp79-gDlDCjyBc2He6qxDPBb4DE6QuZ6jPqPfUjdJDIPMST1I9DL5dNXFj4DFCH6nTsmyJf5Dsn_uyvQDMFDt9Ih0Hn21dkBlOtZ1U2abEwE85VhsGCFkWSCPf9zSN0D1w4elVYoTeyLATpQDgBGnF4fu7JGDPt6RVPxu5CwYd94Fvee3JMZ65AFzp9QWX7RX31MVOMfsud_zqiFx15hZloEjf1F2g3A3HvBpc4wwraytBrQ3E5tD-ZG5T5VCxojLKJSqWQ";
}

fn staticRS256Jwks() []const u8 {
    return "{\"keys\":[{\"kty\":\"RSA\",\"kid\":\"test-rsa-1\",\"use\":\"sig\",\"alg\":\"RS256\",\"n\":\"vD2-3dYzJz5dDz_daBKq3MZw_QFbYzIWVkCp7mdly6O8xFMUxM0br6GkL33RZYRzm0GKSs3wGT0PVAaH1MGvv09hQvyWvEWvj4k4Sd6weuTXpvgNN1i28_2ARE7qoLe8ZYZijtwg7Lz2EBNOj8zgeuFyKU65ITGRaIO0JhMHKKlAJfrbwWF8X42KrjFz-K-r0I8CtLbFBWe9NpvLHFsqnBiZ_5KS_36Xygv7tgVo_gWhUaTz3zFvP_Ng_Q2tQ4wNUS5g1PFgheQTIU5hi54f-JvAM55NHKMjBSco9ZR_4y-4YHOpeI9STaWmb0PejOjlXPKDe6oFV4c7wgSe3-FPWw\",\"e\":\"AQAB\"}]}";
}

fn makeTestHS256Jwt(allocator: std.mem.Allocator, payload_json: []const u8, secret: []const u8) ![]u8 {
    const header = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}";
    const header_b = try testBase64UrlEncode(allocator, header);
    defer allocator.free(header_b);
    const payload_b = try testBase64UrlEncode(allocator, payload_json);
    defer allocator.free(payload_b);
    const signing_input = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ header_b, payload_b });
    defer allocator.free(signing_input);

    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var sig: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&sig, signing_input, secret);
    const sig_b = try testBase64UrlEncode(allocator, &sig);
    defer allocator.free(sig_b);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ signing_input, sig_b });
}

fn testBase64UrlEncode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded_len = encoder.calcSize(input.len);
    const out = try allocator.alloc(u8, encoded_len);
    _ = encoder.encode(out, input);
    return out;
}

fn oidcSettings(hs256_secret: []const u8, jwks_json: []const u8) ApiAuthSettings {
    return .{
        .required = true,
        .bearer_token = "",
        .oidc_issuer = "https://issuer.example",
        .oidc_audience = "zcode",
        .oidc_hs256_secret = hs256_secret,
        .oidc_jwks_json = jwks_json,
        .oidc_jwks_file = "",
        .oidc_jwks_url = "",
        .oidc_jwks_cache_ttl_seconds = 3600,
    };
}

/// A real `RequestContext` rooted in a temp dir, with the mock provider.
const ApiHarness = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    logs_dir: []u8,
    sessions_dir: []u8,
    registry_path: []u8,
    cfg: config_mod.Config,
    policy: policy_mod.Policy,
    audit: logger_mod.AuditLogger,
    store: session_store.Store,
    mcp: mcp_client.Client,

    fn init(self: *ApiHarness, allocator: std.mem.Allocator) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &self.tmp);
        self.logs_dir = try std.fs.path.join(allocator, &.{ self.root, "logs" });
        self.sessions_dir = try std.fs.path.join(allocator, &.{ self.root, "sessions" });
        self.registry_path = try std.fs.path.join(allocator, &.{ self.root, "mcp", "registry.json" });
        self.cfg = try config_mod.Config.init(allocator);
        allocator.free(self.cfg.default_provider);
        self.cfg.default_provider = try allocator.dupe(u8, "mock");
        self.policy = try policy_mod.Policy.init(allocator);
        self.audit = try logger_mod.AuditLogger.init(allocator, self.logs_dir);
        self.store = try session_store.Store.init(allocator, self.sessions_dir, false);
        self.mcp = try mcp_client.Client.init(allocator, self.registry_path);
    }

    fn context(self: *ApiHarness, capabilities: ApiCapabilities, auth: ApiAuthSettings) RequestContext {
        return .{
            .cwd = self.root,
            .cfg = &self.cfg,
            .policy = &self.policy,
            .audit = &self.audit,
            .store = &self.store,
            .mcp = &self.mcp,
            .browser = null,
            .capabilities = capabilities,
            .auth_settings = auth,
        };
    }

    fn deinit(self: *ApiHarness, allocator: std.mem.Allocator) void {
        self.mcp.deinit();
        self.store.deinit();
        self.audit.deinit();
        self.policy.deinit();
        self.cfg.deinit(allocator);
        allocator.free(self.root);
        allocator.free(self.logs_dir);
        allocator.free(self.sessions_dir);
        allocator.free(self.registry_path);
        self.tmp.cleanup();
    }
};

/// Line reader over a byte slice that behaves like `StdinReader`: an over-long
/// line consumes `max` bytes and reports `StreamTooLong`.
const SliceLineReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readUntilDelimiterOrEofAlloc(self: *SliceLineReader, allocator: std.mem.Allocator, delim: u8, max: usize) !?[]u8 {
        if (self.pos >= self.data.len) return null;
        const rest = self.data[self.pos..];
        const idx = std.mem.indexOfScalar(u8, rest, delim);
        const line_len = idx orelse rest.len;
        if (line_len >= max) {
            self.pos += max;
            return error.StreamTooLong;
        }
        self.pos += line_len + @intFromBool(idx != null);
        return try allocator.dupe(u8, rest[0..line_len]);
    }
};

fn responseLines(allocator: std.mem.Allocator, out: []const u8) ![]std.json.Parsed(std.json.Value) {
    var list: std.ArrayList(std.json.Parsed(std.json.Value)) = .empty;
    errdefer {
        for (list.items) |*p| p.deinit();
        list.deinit(allocator);
    }
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
        // Skip `request.completed` notifications; keep replies.
        if (parsed.value.object.get("event") != null) {
            parsed.deinit();
            continue;
        }
        try list.append(allocator, parsed);
    }
    return list.toOwnedSlice(allocator);
}

fn freeResponseLines(allocator: std.mem.Allocator, lines: []std.json.Parsed(std.json.Value)) void {
    for (lines) |*p| p.deinit();
    allocator.free(lines);
}

test "api serve answers a malformed line and a failing request, then keeps serving" {
    // NET-14: `try std.json.parseFromSlice` and `try handleRequest` ended the
    // bridge on the first bad line; every request queued behind it was lost.
    rt.installForTest();
    const allocator = testing.allocator;
    var h: ApiHarness = undefined;
    try h.init(allocator);
    defer h.deinit(allocator);
    const ctx = h.context(ApiCapabilities.fromProfile(.full), oidcSettings("", ""));
    var open_ctx = ctx;
    open_ctx.auth_settings.required = false;
    open_ctx.auth_settings.oidc_issuer = "";
    open_ctx.auth_settings.oidc_audience = "";

    var reader = SliceLineReader{ .data = "this is not json\n" ++
        "{\"id\":\"2\",\"method\":\"status\"}\n" ++
        "{\"id\":\"3\",\"method\":\"session.export\",\"params\":{\"session_id\":\"no-such-session\"}}\n" ++
        "[1,2]\n" ++
        "{\"id\":7,\"method\":\"status\"}\n" };
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try serveLines(allocator, &reader, out.writer(), &open_ctx);

    const lines = try responseLines(allocator, out.items());
    defer freeResponseLines(allocator, lines);
    try testing.expectEqual(@as(usize, 5), lines.len);
    try testing.expectEqual(false, lines[0].value.object.get("ok").?.bool);
    try testing.expectEqualStrings("invalid JSON request", lines[0].value.object.get("error").?.string);
    try testing.expectEqualStrings("2", lines[1].value.object.get("id").?.string);
    try testing.expectEqual(true, lines[1].value.object.get("ok").?.bool);
    // The failing handler answers under its own id, with the error's name.
    try testing.expectEqualStrings("3", lines[2].value.object.get("id").?.string);
    try testing.expectEqual(false, lines[2].value.object.get("ok").?.bool);
    try testing.expectEqualStrings("SessionNotFound", lines[2].value.object.get("error").?.string);
    try testing.expectEqualStrings("invalid request object", lines[3].value.object.get("error").?.string);
    try testing.expectEqualStrings("7", lines[4].value.object.get("id").?.string);
    try testing.expectEqual(true, lines[4].value.object.get("ok").?.bool);
}

test "api serve skips an oversized line and answers the next request" {
    rt.installForTest();
    const allocator = testing.allocator;
    var h: ApiHarness = undefined;
    try h.init(allocator);
    defer h.deinit(allocator);
    var ctx = h.context(ApiCapabilities.fromProfile(.read_only), oidcSettings("", ""));
    ctx.auth_settings.required = false;
    ctx.auth_settings.oidc_issuer = "";
    ctx.auth_settings.oidc_audience = "";

    const big = try allocator.alloc(u8, LINE_CAP + LINE_CAP / 2);
    defer allocator.free(big);
    @memset(big, 'x');
    const data = try std.mem.concat(allocator, u8, &.{ big, "\n{\"id\":\"9\",\"method\":\"status\"}\n" });
    defer allocator.free(data);
    var reader = SliceLineReader{ .data = data };
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try serveLines(allocator, &reader, out.writer(), &ctx);

    const lines = try responseLines(allocator, out.items());
    defer freeResponseLines(allocator, lines);
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("RequestTooLarge", lines[0].value.object.get("error").?.string);
    try testing.expectEqualStrings("9", lines[1].value.object.get("id").?.string);
    try testing.expectEqual(true, lines[1].value.object.get("ok").?.bool);
}

test "an identity provider's role only narrows the configured api_role" {
    // NET-09: `api_role = "viewer"` plus a token whose role claim says owner
    // used to export raw sessions; the token's role replaced the operator's.
    rt.installForTest();
    const allocator = testing.allocator;
    var h: ApiHarness = undefined;
    try h.init(allocator);
    defer h.deinit(allocator);
    const ctx = h.context(ApiCapabilities.fromProfileAndRole(.full, .viewer), oidcSettings(test_hs256_secret, ""));

    const owner_token = try makeTestHS256Jwt(allocator,
        \\{"sub":"mallory","iss":"https://issuer.example","aud":"zcode","exp":9999999999,"role":"owner"}
    , test_hs256_secret);
    defer allocator.free(owner_token);
    const request = try std.fmt.allocPrint(allocator,
        \\{{"id":"x","method":"session.export","params":{{"session_id":"s"}},"auth":{{"id_token":"{s}"}}}}
    , .{owner_token});
    defer allocator.free(request);
    const response = try handleRequest(allocator, &ctx, request);
    defer allocator.free(response);
    try testing.expect(std.mem.indexOf(u8, response, "\"ok\":false") != null);
    try testing.expect(std.mem.indexOf(u8, response, "method not allowed") != null);

    // The same owner token still gets what the viewer ceiling allows.
    const status_request = try std.fmt.allocPrint(allocator,
        \\{{"id":"y","method":"status","auth":{{"id_token":"{s}"}}}}
    , .{owner_token});
    defer allocator.free(status_request);
    const status_response = try handleRequest(allocator, &ctx, status_request);
    defer allocator.free(status_response);
    try testing.expect(std.mem.indexOf(u8, status_response, "\"ok\":true") != null);

    try testing.expectEqual(rbac.Role.viewer, narrowRole(.viewer, .owner));
    try testing.expectEqual(rbac.Role.none, narrowRole(.owner, .none));
    try testing.expectEqual(rbac.Role.auditor, narrowRole(null, .auditor));
}

test "a misspelled api_role is refused instead of switching role checks off" {
    try testing.expectError(error.InvalidApiRole, resolveApiRole("veiwer"));
    try testing.expectError(error.InvalidApiRole, resolveApiRole("admin"));
    try testing.expectEqual(@as(?rbac.Role, null), try resolveApiRole(null));
    try testing.expectEqual(rbac.Role.viewer, (try resolveApiRole(" viewer ")).?);
}

test "the configuration, not the token, picks the OIDC algorithm" {
    const allocator = testing.allocator;
    // HS-only configuration: an RS256 token is refused even though it is
    // validly signed for the configured issuer and audience.
    const hs_only = oidcSettings(test_hs256_secret, "");
    try testing.expectEqual(OidcVerifier.hs256, (try hs_only.oidcVerifier()).?);
    try testing.expectError(error.UnsupportedAlg, verifyOidcRole(allocator, hs_only, staticRS256Jwt()));

    // Both kinds of key material: refused outright, and said at startup.
    const both = oidcSettings(test_hs256_secret, staticRS256Jwks());
    try testing.expectError(error.OidcAlgorithmAmbiguous, both.oidcVerifier());
    try testing.expectError(error.OidcAlgorithmAmbiguous, verifyOidcRole(allocator, both, staticRS256Jwt()));
    try testing.expect(both.configProblem() != null);

    // A short HS256 secret is named at startup too.
    try testing.expect(oidcSettings("too-short", "").configProblem() != null);
    try testing.expect(hs_only.configProblem() == null);
}

test "bearer comparison is constant-time over digests and still exact" {
    try testing.expect(constantTimeBytesEql("secret-token", "secret-token"));
    try testing.expect(!constantTimeBytesEql("secret-token", "secret-tokem"));
    try testing.expect(!constantTimeBytesEql("secret-token", "secret-token-longer"));
    try testing.expect(!constantTimeBytesEql("", "x"));
}

/// One-request-at-a-time HTTP stub on 127.0.0.1 that answers every request
/// with `body`, for the JWKS refetch test. Reads with libc directly, so it
/// does not depend on `std_io.streamRead`.
const JwksStub = struct {
    server: std.Io.net.Server,
    port: u16,
    body: []const u8,
    hits: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    fn serve(self: *JwksStub) void {
        while (!self.stop.load(.acquire)) {
            const conn = self.server.accept(rt.io) catch return;
            defer conn.close(rt.io);
            if (self.stop.load(.acquire)) return;
            var buf: [4096]u8 = undefined;
            var got: usize = 0;
            while (got < buf.len) {
                const n = std.c.read(conn.socket.handle, buf[got..].ptr, buf.len - got);
                if (n <= 0) break;
                got += @intCast(n);
                if (std.mem.indexOf(u8, buf[0..got], "\r\n\r\n") != null) break;
            }
            _ = self.hits.fetchAdd(1, .acq_rel);
            var head_buf: [256]u8 = undefined;
            const head = std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.body.len}) catch return;
            std_io.streamWriteAll(conn, head) catch {};
            std_io.streamWriteAll(conn, self.body) catch {};
        }
    }
};

test "an unknown kid refetches the JWKS once, rate limited" {
    rt.installForTest();
    const allocator = testing.allocator;
    const env = @import("core/env.zig");
    defer env.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(home);
    try tmp.dir.createDirPath(rt.io, ".zcode/cache");
    try env.setOverride("HOME", home);

    const listen_addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    var stub = JwksStub{ .server = try listen_addr.listen(rt.io, .{ .reuse_address = true }), .port = 0, .body = staticRS256Jwks() };
    defer stub.server.deinit(rt.io);
    {
        var addr_buf: std.posix.sockaddr.storage = undefined;
        var addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
        _ = std.c.getsockname(stub.server.socket.handle, @ptrCast(&addr_buf), &addr_len);
        const sin: *const std.posix.sockaddr.in = @ptrCast(@alignCast(&addr_buf));
        stub.port = std.mem.bigToNative(u16, sin.port);
    }
    const thread = try std.Thread.spawn(.{}, JwksStub.serve, .{&stub});
    defer {
        stub.stop.store(true, .release);
        // Wake the accept with one last connection.
        const wake: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = stub.port } };
        if (wake.connect(rt.io, .{ .mode = .stream })) |c| c.close(rt.io) else |_| {}
        thread.join();
    }

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/jwks", .{stub.port});
    defer allocator.free(url);

    // A fresh cache that predates the IdP's key rotation: it lacks `test-rsa-1`.
    const old_jwks = "{\"keys\":[{\"kty\":\"RSA\",\"kid\":\"retired\",\"n\":\"AQAB\",\"e\":\"AQAB\"}]}";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/cache/api-oidc-jwks.json", .data = old_jwks });
    const meta = try std.fmt.allocPrint(allocator, "{f}\n", .{std.json.fmt(.{
        .schema_version = @as(u8, 1),
        .url = url,
        .fetched_at = clock.nowSeconds(),
        .ttl_seconds = @as(u32, 3600),
        .key_count = @as(usize, 1),
    }, .{})});
    defer allocator.free(meta);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/cache/api-oidc-jwks.json.meta.json", .data = meta });

    var settings = oidcSettings("", "");
    settings.oidc_jwks_url = url;
    last_jwks_refetch_s = null;
    defer last_jwks_refetch_s = null;

    // The token's key is not in the cache: one refetch, then it verifies.
    try testing.expectEqual(rbac.Role.owner, try verifyOidcRole(allocator, settings, staticRS256Jwt()));
    try testing.expectEqual(@as(u32, 1), stub.hits.load(.acquire));

    // Put the stale cache back. Within the interval an unknown kid is not
    // fetched again, so a stream of junk kids cannot drive one fetch each.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/cache/api-oidc-jwks.json", .data = old_jwks });
    try testing.expectError(error.KeyNotFound, verifyOidcRole(allocator, settings, staticRS256Jwt()));
    try testing.expectEqual(@as(u32, 1), stub.hits.load(.acquire));
    try testing.expect(!claimJwksRefetch(clock.nowSeconds() + 1));
    try testing.expect(claimJwksRefetch(clock.nowSeconds() + jwks_refetch_min_interval_seconds));
}

test "fuzz request authentication with malformed request lines" {
    // With a bearer token and HS256 OIDC configured, no fuzzed line may
    // authenticate unless it carries the configured bearer token itself.
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [2048]u8 = undefined;
            const n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..n];
            if (requestMethodName(testing.allocator, input) catch null) |m| testing.allocator.free(m);
            var parsed = rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, input, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .object) return;
            var settings = oidcSettings(test_hs256_secret, "");
            settings.bearer_token = "fuzz-bearer-token-value";
            if (authenticateApiRequest(testing.allocator, settings, parsed.value.object)) |_| {
                try testing.expect(std.mem.indexOf(u8, input, "fuzz-bearer-token-value") != null);
            } else |_| {}
        }
    }.run, .{ .corpus = &.{
        "{\"id\":1,\"method\":\"status\",\"auth\":{\"bearer\":\"fuzz-bearer-token-value\"}}",
        "{\"id\":1,\"method\":\"run\",\"auth\":{\"id_token\":\"a.b.c\"}}",
        "{\"authorization\":\"Bearer x\",\"id_token\":7}",
        "{\"auth\":[1,2]}",
        "[]",
        "not json",
    } });
}
