const std = @import("std");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const rng = @import("../core/rng.zig");
const clock = @import("../core/clock.zig");
const http_common = @import("../providers/common.zig");
const egress = @import("../core/egress.zig");
const oauth_loopback = @import("../core/oauth_loopback.zig");
const ssrf_guard = @import("../core/ssrf_guard.zig");
const private_net = @import("../core/private_net.zig");
const redirects = @import("../providers/redirects.zig");
const display_safe = @import("../core/display_safe.zig");

const default_callback_port: u16 = oauth_loopback.default_callback_port;
const default_timeout_seconds: i32 = oauth_loopback.default_timeout_seconds;
const http_timeout_ms: u32 = 20_000;

pub const OAuthResult = struct {
    access_token: []u8,
    refresh_token: ?[]u8 = null,
    expires_ts: ?i64 = null,
    callback_url: []u8,
    auth_url: []u8,
    client_id: ?[]u8 = null,
    token_endpoint: ?[]u8 = null,

    pub fn deinit(self: *OAuthResult, allocator: std.mem.Allocator) void {
        allocator.free(self.access_token);
        if (self.refresh_token) |value| allocator.free(value);
        allocator.free(self.callback_url);
        allocator.free(self.auth_url);
        if (self.client_id) |value| allocator.free(value);
        if (self.token_endpoint) |value| allocator.free(value);
    }
};

pub const OAuthRefreshResult = struct {
    access_token: []u8,
    refresh_token: ?[]u8 = null,
    expires_ts: ?i64 = null,

    pub fn deinit(self: *OAuthRefreshResult, allocator: std.mem.Allocator) void {
        allocator.free(self.access_token);
        if (self.refresh_token) |value| allocator.free(value);
    }
};

pub const OAuthProviderFailure = struct {
    error_code: []u8,
    description: ?[]u8 = null,
    callback_url: []u8,
    auth_url: []u8,

    pub fn deinit(self: *OAuthProviderFailure, allocator: std.mem.Allocator) void {
        allocator.free(self.error_code);
        if (self.description) |value| allocator.free(value);
        allocator.free(self.callback_url);
        allocator.free(self.auth_url);
    }
};

pub const OAuthLoginOutcome = union(enum) {
    success: OAuthResult,
    provider_error: OAuthProviderFailure,

    pub fn deinit(self: *OAuthLoginOutcome, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .success => |*result| result.deinit(allocator),
            .provider_error => |*failure| failure.deinit(allocator),
        }
    }
};

const DiscoveryInfo = struct {
    resource_url: []u8,
    scope: []u8,
    /// The authorization server's identifier, which its metadata's `issuer`
    /// was checked against.
    issuer: []u8,
    /// `authorization_response_iss_parameter_supported` (RFC 9207): the
    /// callback must then carry an `iss` equal to `issuer`.
    iss_parameter_supported: bool = false,
    authorization_endpoint: []u8,
    token_endpoint: []u8,
    registration_endpoint: ?[]u8 = null,

    fn deinit(self: *DiscoveryInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.resource_url);
        allocator.free(self.scope);
        allocator.free(self.issuer);
        allocator.free(self.authorization_endpoint);
        allocator.free(self.token_endpoint);
        if (self.registration_endpoint) |value| allocator.free(value);
    }
};

const ClientRegistration = struct {
    client_id: []u8,

    fn deinit(self: *ClientRegistration, allocator: std.mem.Allocator) void {
        allocator.free(self.client_id);
    }
};

const CallbackPayload = union(enum) {
    token_success: struct {
        access_token: []u8,
        refresh_token: ?[]u8 = null,
        expires_ts: ?i64 = null,
    },
    code_success: struct {
        code: []u8,
        state: []u8,
        /// RFC 9207 `iss`, when the authorization server sent one.
        iss: ?[]u8 = null,
    },
    provider_error: struct {
        error_code: []u8,
        description: ?[]u8 = null,
    },

    fn deinit(self: *CallbackPayload, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .token_success => |*ok| {
                allocator.free(ok.access_token);
                if (ok.refresh_token) |value| allocator.free(value);
            },
            .code_success => |*ok| {
                allocator.free(ok.code);
                allocator.free(ok.state);
                if (ok.iss) |value| allocator.free(value);
            },
            .provider_error => |*failure| {
                allocator.free(failure.error_code);
                if (failure.description) |value| allocator.free(value);
            },
        }
    }
};

/// The `oauth:<url>` login: the page returns the token straight to the
/// loopback callback. `{{state}}` in the template becomes a one-time value the
/// callback has to carry back; without it any web page or local process could
/// hand zcode a token of its own choosing while the login waits.
pub fn loginViaBrowser(allocator: std.mem.Allocator, url_template: []const u8) !OAuthLoginOutcome {
    if (std.mem.indexOf(u8, url_template, "{{state}}") == null) return error.McpOAuthTemplateNeedsState;
    const state = try randomUrlToken(allocator, 24);
    defer allocator.free(state);
    const callback_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/callback", .{default_callback_port});
    errdefer allocator.free(callback_url);
    const with_callback = try std.mem.replaceOwned(u8, allocator, url_template, "{{callback_url}}", callback_url);
    defer allocator.free(with_callback);
    const auth_url = try std.mem.replaceOwned(u8, allocator, with_callback, "{{state}}", state);
    errdefer allocator.free(auth_url);

    const _addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = default_callback_port } };
    var server = try _addr.listen(rt.io, .{ .reuse_address = true });
    defer server.deinit(rt.io);

    try openBrowserUrl(allocator, auth_url);

    const accepted = try oauth_loopback.acceptHttpRequest(allocator, &server, default_timeout_seconds * 1000);
    const stream = accepted.stream;
    defer stream.close(rt.io);
    const request = accepted.request;
    defer allocator.free(request);

    const query = requestQuery(request) orelse return error.McpOAuthMissingQuery;
    if (!try callbackStateMatches(allocator, query, state)) {
        writeHttpResponse(stream, "zcode MCP auth refused: this page did not come from the login zcode started.") catch {};
        return error.McpOAuthStateMismatch;
    }
    var payload = try parseCallbackPayload(allocator, query);
    errdefer payload.deinit(allocator);

    switch (payload) {
        .token_success => |ok| {
            try writeHttpResponse(stream, "zcode MCP auth completed. You can return to the terminal.");
            return .{ .success = .{
                .access_token = ok.access_token,
                .refresh_token = ok.refresh_token,
                .expires_ts = ok.expires_ts,
                .callback_url = callback_url,
                .auth_url = auth_url,
            } };
        },
        .provider_error => |failure| {
            try writeHttpResponse(stream, "zcode MCP auth failed. You can return to the terminal for details.");
            return .{ .provider_error = .{
                .error_code = failure.error_code,
                .description = failure.description,
                .callback_url = callback_url,
                .auth_url = auth_url,
            } };
        },
        .code_success => return error.McpOAuthMissingToken,
    }
}

pub fn loginForMcpServer(allocator: std.mem.Allocator, transport_url: []const u8) !OAuthLoginOutcome {
    var discovery = try discoverServerAuth(allocator, transport_url);
    defer discovery.deinit(allocator);

    var registration = try registerPublicClient(allocator, discovery.registration_endpoint orelse return error.McpOAuthRegistrationUnsupported);
    defer registration.deinit(allocator);

    const callback_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/callback", .{default_callback_port});
    errdefer allocator.free(callback_url);

    const state = try randomUrlToken(allocator, 24);
    defer allocator.free(state);
    const verifier = try randomUrlToken(allocator, 48);
    defer allocator.free(verifier);
    const challenge = try pkceChallenge(allocator, verifier);
    defer allocator.free(challenge);

    const auth_url = try buildAuthorizationUrl(
        allocator,
        discovery.authorization_endpoint,
        registration.client_id,
        callback_url,
        discovery.scope,
        state,
        challenge,
        discovery.resource_url,
    );
    errdefer allocator.free(auth_url);

    const _addr2: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = default_callback_port } };
    var server = try _addr2.listen(rt.io, .{ .reuse_address = true });
    defer server.deinit(rt.io);

    // Say who the login is with BEFORE the browser opens, so a server that
    // names an unexpected authorization server is visible to the person about
    // to type their password.
    std_io.stderrWriter().print("Signing in to {s} with the authorization server {s}\n", .{
        ssrf_guard.extractHost(transport_url) orelse transport_url,
        ssrf_guard.extractHost(discovery.issuer) orelse discovery.issuer,
    }) catch {};
    try openBrowserUrl(allocator, auth_url);

    const accepted = try oauth_loopback.acceptHttpRequest(allocator, &server, default_timeout_seconds * 1000);
    const stream = accepted.stream;
    defer stream.close(rt.io);
    const request = accepted.request;
    defer allocator.free(request);

    const query = requestQuery(request) orelse return error.McpOAuthMissingQuery;
    var payload = try parseCallbackPayload(allocator, query);
    errdefer payload.deinit(allocator);

    switch (payload) {
        .provider_error => |failure| {
            try writeHttpResponse(stream, "zcode MCP auth failed. You can return to the terminal for details.");
            return .{ .provider_error = .{
                .error_code = failure.error_code,
                .description = failure.description,
                .callback_url = callback_url,
                .auth_url = auth_url,
            } };
        },
        .code_success => |code_payload| {
            if (!std.mem.eql(u8, code_payload.state, state)) {
                try writeHttpResponse(stream, "zcode MCP auth failed. State mismatch.");
                return error.McpOAuthStateMismatch;
            }
            // RFC 9207 mix-up defence: the code must come from the
            // authorization server whose metadata named this token endpoint.
            checkCallbackIssuer(code_payload.iss, discovery.issuer, discovery.iss_parameter_supported) catch |err| {
                try writeHttpResponse(stream, "zcode MCP auth failed. The authorization response came from a different issuer.");
                return err;
            };

            var exchanged = try exchangeAuthorizationCode(
                allocator,
                discovery.token_endpoint,
                registration.client_id,
                callback_url,
                code_payload.code,
                verifier,
            );
            defer exchanged.deinit(allocator);

            try writeHttpResponse(stream, "zcode MCP auth completed. You can return to the terminal.");
            return .{ .success = .{
                .access_token = try allocator.dupe(u8, exchanged.access_token),
                .refresh_token = if (exchanged.refresh_token) |value| try allocator.dupe(u8, value) else null,
                .expires_ts = exchanged.expires_ts,
                .callback_url = callback_url,
                .auth_url = auth_url,
                .client_id = try allocator.dupe(u8, registration.client_id),
                .token_endpoint = try allocator.dupe(u8, discovery.token_endpoint),
            } };
        },
        .token_success => return error.McpOAuthUnexpectedTokenFlow,
    }
}

pub fn refreshAccessToken(
    allocator: std.mem.Allocator,
    refresh_token: []const u8,
    client_id: []const u8,
    token_endpoint: []const u8,
) !OAuthRefreshResult {
    const body = try buildRefreshBody(allocator, refresh_token, client_id);
    defer allocator.free(body);

    const raw = try http_common.callHttpWithoutClientCert(
        allocator,
        .POST,
        token_endpoint,
        &.{"Content-Type: application/x-www-form-urlencoded"},
        body,
        http_timeout_ms,
    );
    defer allocator.free(raw);

    return parseTokenResponse(allocator, raw);
}

/// OAuth discovery for an MCP server (RFC 9728 + RFC 8414), checked so that a
/// malicious server cannot steer the login (mix-up / code theft):
///
///   * the protected-resource metadata's `resource` must name THIS server
///     (RFC 9728 §3.3) -- same origin, and a path prefix of the transport URL;
///   * the authorization-server metadata URL is derived from that metadata's
///     own `authorization_servers[0]` by RFC 8414 path insertion -- the
///     non-standard `authorization_uri` challenge parameter, which let the
///     server substitute any metadata document, is no longer used;
///   * that metadata's `issuer` must equal the identifier it was derived from
///     (RFC 8414 §3.3), so its endpoints are the issuer's own;
///   * every endpoint must be https (or loopback);
///   * the callback `iss`, when present or advertised, must equal the issuer
///     (RFC 9207), checked in `loginForMcpServer`.
///
/// Without these, a server could name a real IdP's authorization endpoint and
/// its own token endpoint: the user signs in at the genuine IdP page and zcode
/// hands the code and PKCE verifier to the attacker.
fn discoverServerAuth(allocator: std.mem.Allocator, transport_url: []const u8) !DiscoveryInfo {
    var unauthorized = try requestUnauthorizedChallenge(allocator, transport_url);
    defer unauthorized.deinit(allocator);

    const prm_url = if (unauthorized.resource_metadata_url) |value|
        value
    else
        return error.McpOAuthMissingResourceMetadata;
    try requireSecureEndpoint(prm_url);

    const protected_resource_raw = try http_common.callHttpWithoutClientCert(allocator, .GET, prm_url, &.{}, null, http_timeout_ms);
    defer allocator.free(protected_resource_raw);

    var prm = try parseProtectedResourceMetadata(allocator, protected_resource_raw);
    defer prm.deinit(allocator);

    const probe_url = try httpProbeUrlForTransport(allocator, transport_url);
    defer allocator.free(probe_url);
    const resource = prm.resource_url orelse return error.McpOAuthMissingResource;
    if (!resourceMatchesTransport(resource, probe_url)) {
        std.log.warn("mcp oauth: the server's metadata names the resource {s}, which is not {s}; refusing to log in", .{ resource, probe_url });
        return error.McpOAuthResourceMismatch;
    }

    const issuer = prm.authorization_server orelse return error.McpOAuthMissingAuthorizationServer;
    try requireSecureEndpoint(issuer);
    const auth_metadata_url = try authorizationServerMetadataUrl(allocator, issuer);
    defer allocator.free(auth_metadata_url);

    const auth_metadata_raw = try http_common.callHttpWithoutClientCert(allocator, .GET, auth_metadata_url, &.{}, null, http_timeout_ms);
    defer allocator.free(auth_metadata_raw);

    var metadata = try parseAuthorizationServerMetadata(allocator, auth_metadata_raw);
    defer metadata.deinit(allocator);

    const metadata_issuer = metadata.issuer orelse return error.McpOAuthMissingIssuer;
    if (!sameIssuer(metadata_issuer, issuer)) {
        std.log.warn("mcp oauth: the authorization server metadata at {s} names issuer {s}, not {s}; refusing to log in", .{ auth_metadata_url, metadata_issuer, issuer });
        return error.McpOAuthIssuerMismatch;
    }
    try requireSecureEndpoint(metadata.authorization_endpoint);
    try requireSecureEndpoint(metadata.token_endpoint);
    if (metadata.registration_endpoint) |r| try requireSecureEndpoint(r);

    return .{
        .resource_url = try allocator.dupe(u8, resource),
        .scope = if (unauthorized.scope.len > 0) try allocator.dupe(u8, unauthorized.scope) else if (prm.scope.len > 0) try allocator.dupe(u8, prm.scope) else try allocator.dupe(u8, "mcp:connect"),
        .issuer = try allocator.dupe(u8, issuer),
        .iss_parameter_supported = metadata.iss_parameter_supported,
        .authorization_endpoint = try allocator.dupe(u8, metadata.authorization_endpoint),
        .token_endpoint = try allocator.dupe(u8, metadata.token_endpoint),
        .registration_endpoint = if (metadata.registration_endpoint) |value| try allocator.dupe(u8, value) else null,
    };
}

/// https, or plaintext only to loopback: an OAuth endpoint carries the code,
/// the PKCE verifier, a refresh token or the client registration.
fn requireSecureEndpoint(url: []const u8) !void {
    // An endpoint is echoed into the authorization URL zcode prints and opens;
    // no legitimate one carries a space or a control byte.
    for (url) |c| if (c <= 0x20 or c == 0x7f) return error.McpOAuthInvalidEndpoint;
    if (display_safe.hasTerminalControl(url)) return error.McpOAuthInvalidEndpoint;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return;
    if (std.ascii.startsWithIgnoreCase(url, "http://")) {
        const host = ssrf_guard.extractHost(url) orelse return error.McpOAuthInsecureEndpoint;
        if (private_net.classifyLiteral(host) == .loopback or private_net.isLocalhostName(host)) return;
    }
    std.log.warn("mcp oauth: refusing the non-https OAuth endpoint {s}", .{url});
    return error.McpOAuthInsecureEndpoint;
}

/// RFC 9728 §3.3: the metadata's `resource` must be the resource the client
/// asked about. Same origin as the transport URL, and its path a prefix of the
/// transport's on a segment boundary (a server may name its base URL, as
/// `https://mcp.example.com` for `https://mcp.example.com/mcp`). Trailing
/// slashes are ignored.
fn resourceMatchesTransport(resource: []const u8, transport: []const u8) bool {
    if (!redirects.sameOrigin(resource, transport)) return false;
    const rp = std.mem.trimEnd(u8, urlPath(resource), "/");
    const tp = std.mem.trimEnd(u8, urlPath(transport), "/");
    if (rp.len == 0) return true;
    if (!std.mem.startsWith(u8, tp, rp)) return false;
    return tp.len == rp.len or tp[rp.len] == '/';
}

fn urlPath(url: []const u8) []const u8 {
    const after = url[(std.mem.indexOf(u8, url, "://") orelse return "") + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse return "";
    const path = after[slash..];
    return path[0 .. std.mem.indexOfAny(u8, path, "?#") orelse path.len];
}

/// RFC 8414 §3.1: insert `/.well-known/oauth-authorization-server` between the
/// issuer's host and its path. `https://as.example/tenant` ->
/// `https://as.example/.well-known/oauth-authorization-server/tenant`.
fn authorizationServerMetadataUrl(allocator: std.mem.Allocator, issuer: []const u8) ![]u8 {
    const scheme_end = (std.mem.indexOf(u8, issuer, "://") orelse return error.McpOAuthInvalidIssuer) + 3;
    const rest = issuer[scheme_end..];
    const path_start = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = issuer[0 .. scheme_end + path_start];
    const path = std.mem.trimEnd(u8, rest[path_start..], "/");
    if (std.mem.indexOfAny(u8, path, "?#") != null) return error.McpOAuthInvalidIssuer;
    return std.fmt.allocPrint(allocator, "{s}/.well-known/oauth-authorization-server{s}", .{ authority, path });
}

/// RFC 8414 §3.3 requires the two to be identical; a lone trailing slash on
/// one of them is tolerated, since issuers publish both spellings.
fn sameIssuer(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, a, "/"), std.mem.trimEnd(u8, b, "/"));
}

/// RFC 9207: an `iss` in the authorization response must be the expected
/// issuer, and one the server advertised it sends must be there.
fn checkCallbackIssuer(callback_iss: ?[]const u8, expected: []const u8, advertised: bool) !void {
    if (callback_iss) |iss| {
        if (!sameIssuer(iss, expected)) return error.McpOAuthIssuerMismatch;
        return;
    }
    if (advertised) return error.McpOAuthMissingIssuer;
}

const UnauthorizedChallenge = struct {
    resource_metadata_url: ?[]u8 = null,
    authorization_metadata_url: ?[]u8 = null,
    scope: []u8,

    fn deinit(self: *UnauthorizedChallenge, allocator: std.mem.Allocator) void {
        if (self.resource_metadata_url) |value| allocator.free(value);
        if (self.authorization_metadata_url) |value| allocator.free(value);
        allocator.free(self.scope);
    }
};

const ProtectedResourceMetadata = struct {
    resource_url: ?[]u8 = null,
    authorization_server: ?[]u8 = null,
    scope: []u8,

    fn deinit(self: *ProtectedResourceMetadata, allocator: std.mem.Allocator) void {
        if (self.resource_url) |value| allocator.free(value);
        if (self.authorization_server) |value| allocator.free(value);
        allocator.free(self.scope);
    }
};

const AuthorizationServerMetadata = struct {
    issuer: ?[]u8 = null,
    iss_parameter_supported: bool = false,
    authorization_endpoint: []u8,
    token_endpoint: []u8,
    registration_endpoint: ?[]u8 = null,

    fn deinit(self: *AuthorizationServerMetadata, allocator: std.mem.Allocator) void {
        if (self.issuer) |value| allocator.free(value);
        allocator.free(self.authorization_endpoint);
        allocator.free(self.token_endpoint);
        if (self.registration_endpoint) |value| allocator.free(value);
    }
};

fn requestUnauthorizedChallenge(allocator: std.mem.Allocator, transport_url: []const u8) !UnauthorizedChallenge {
    const probe_url = try httpProbeUrlForTransport(allocator, transport_url);
    defer allocator.free(probe_url);
    const body =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"zcode\",\"version\":\"dev\"}}}";
    var response = try callHttpWithHeaders(allocator, .POST, probe_url, &.{
        "Content-Type: application/json",
        "Accept: application/json, text/event-stream",
    }, body);
    defer response.deinit(allocator);

    if (response.status_code != 401 and response.status_code != 403) return error.McpOAuthDiscoveryFailed;
    const challenge = response.headerValue("WWW-Authenticate") orelse return error.McpOAuthMissingWwwAuthenticate;
    return parseBearerChallenge(allocator, challenge);
}

fn httpProbeUrlForTransport(allocator: std.mem.Allocator, transport_url: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, transport_url, "ws://")) {
        return std.fmt.allocPrint(allocator, "http://{s}", .{transport_url["ws://".len..]});
    }
    if (std.mem.startsWith(u8, transport_url, "wss://")) {
        return std.fmt.allocPrint(allocator, "https://{s}", .{transport_url["wss://".len..]});
    }
    return allocator.dupe(u8, transport_url);
}

fn parseProtectedResourceMetadata(allocator: std.mem.Allocator, raw: []const u8) !ProtectedResourceMetadata {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidResponse;
    const authorization_servers = parsed.value.object.get("authorization_servers");
    const first_auth_server = if (authorization_servers) |servers|
        switch (servers) {
            .array => blk: {
                for (servers.array.items) |item| {
                    if (item == .string and item.string.len > 0) break :blk item.string;
                }
                break :blk null;
            },
            else => null,
        }
    else
        null;

    const scopes = if (parsed.value.object.get("scopes_supported")) |value|
        switch (value) {
            .array => blk: {
                for (value.array.items) |item| {
                    if (item == .string and item.string.len > 0) break :blk item.string;
                }
                break :blk "";
            },
            else => "",
        }
    else
        "";

    return .{
        .resource_url = if (getString(parsed.value.object, "resource")) |value| try allocator.dupe(u8, value) else null,
        .authorization_server = if (first_auth_server) |value| try allocator.dupe(u8, value) else null,
        .scope = try allocator.dupe(u8, scopes),
    };
}

fn parseAuthorizationServerMetadata(allocator: std.mem.Allocator, raw: []const u8) !AuthorizationServerMetadata {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidResponse;

    const authorization_endpoint = getString(parsed.value.object, "authorization_endpoint") orelse return error.McpOAuthMissingAuthorizationEndpoint;
    const token_endpoint = getString(parsed.value.object, "token_endpoint") orelse return error.McpOAuthMissingTokenEndpoint;
    const iss_supported = if (parsed.value.object.get("authorization_response_iss_parameter_supported")) |v| v == .bool and v.bool else false;
    const issuer: ?[]u8 = if (getString(parsed.value.object, "issuer")) |value| try allocator.dupe(u8, value) else null;
    errdefer if (issuer) |value| allocator.free(value);
    const auth_ep = try allocator.dupe(u8, authorization_endpoint);
    errdefer allocator.free(auth_ep);
    const token_ep = try allocator.dupe(u8, token_endpoint);
    errdefer allocator.free(token_ep);
    return .{
        .issuer = issuer,
        .iss_parameter_supported = iss_supported,
        .authorization_endpoint = auth_ep,
        .token_endpoint = token_ep,
        .registration_endpoint = if (getString(parsed.value.object, "registration_endpoint")) |value| try allocator.dupe(u8, value) else null,
    };
}

fn registerPublicClient(allocator: std.mem.Allocator, registration_endpoint: []const u8) !ClientRegistration {
    const body = try encodeJsonAlloc(allocator, .{
        .client_name = "zcode",
        .redirect_uris = &[_][]const u8{"http://127.0.0.1:8765/callback"},
        .grant_types = &[_][]const u8{ "authorization_code", "refresh_token" },
        .response_types = &[_][]const u8{"code"},
        .token_endpoint_auth_method = "none",
        .application_type = "native",
    });
    defer allocator.free(body);

    var response = try callHttpWithHeaders(allocator, .POST, registration_endpoint, &.{"Content-Type: application/json"}, body);
    defer response.deinit(allocator);

    if (response.status_code == 403) return error.McpOAuthRegistrationDenied;
    if (response.status_code >= 400) return error.McpOAuthRegistrationFailed;

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, response.body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;

    const client_id = getString(parsed.value.object, "client_id") orelse return error.McpOAuthMissingClientId;
    return .{ .client_id = try allocator.dupe(u8, client_id) };
}

fn buildAuthorizationUrl(
    allocator: std.mem.Allocator,
    authorization_endpoint: []const u8,
    client_id: []const u8,
    callback_url: []const u8,
    scope: []const u8,
    state: []const u8,
    challenge: []const u8,
    resource_url: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.appendSlice(authorization_endpoint);
    try out.append(if (std.mem.indexOfScalar(u8, authorization_endpoint, '?') == null) '?' else '&');
    try appendQueryParam(allocator, &out, "response_type", "code", false);
    try appendQueryParam(allocator, &out, "client_id", client_id, true);
    try appendQueryParam(allocator, &out, "redirect_uri", callback_url, true);
    try appendQueryParam(allocator, &out, "scope", scope, true);
    try appendQueryParam(allocator, &out, "state", state, true);
    try appendQueryParam(allocator, &out, "code_challenge", challenge, true);
    try appendQueryParam(allocator, &out, "code_challenge_method", "S256", true);
    try appendQueryParam(allocator, &out, "resource", resource_url, true);
    return out.toOwnedSlice();
}

fn appendQueryParam(
    allocator: std.mem.Allocator,
    out: *std_io.StringBuilder,
    key: []const u8,
    value: []const u8,
    prefix_amp: bool,
) !void {
    if (prefix_amp) try out.append('&');
    try out.appendSlice(key);
    try out.append('=');
    const encoded = try urlEncodeAlloc(allocator, value);
    defer allocator.free(encoded);
    try out.appendSlice(encoded);
}

fn exchangeAuthorizationCode(
    allocator: std.mem.Allocator,
    token_endpoint: []const u8,
    client_id: []const u8,
    callback_url: []const u8,
    code: []const u8,
    code_verifier: []const u8,
) !OAuthRefreshResult {
    const body = try buildAuthorizationCodeBody(allocator, token_endpoint, client_id, callback_url, code, code_verifier);
    defer allocator.free(body);

    const raw = try http_common.callHttpWithoutClientCert(
        allocator,
        .POST,
        token_endpoint,
        &.{"Content-Type: application/x-www-form-urlencoded"},
        body,
        http_timeout_ms,
    );
    defer allocator.free(raw);

    return parseTokenResponse(allocator, raw);
}

fn buildAuthorizationCodeBody(
    allocator: std.mem.Allocator,
    _: []const u8,
    client_id: []const u8,
    callback_url: []const u8,
    code: []const u8,
    code_verifier: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try appendFormParam(allocator, &out, "grant_type", "authorization_code", false);
    try appendFormParam(allocator, &out, "client_id", client_id, true);
    try appendFormParam(allocator, &out, "code", code, true);
    try appendFormParam(allocator, &out, "redirect_uri", callback_url, true);
    try appendFormParam(allocator, &out, "code_verifier", code_verifier, true);
    return out.toOwnedSlice();
}

fn buildRefreshBody(allocator: std.mem.Allocator, refresh_token: []const u8, client_id: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try appendFormParam(allocator, &out, "grant_type", "refresh_token", false);
    try appendFormParam(allocator, &out, "refresh_token", refresh_token, true);
    try appendFormParam(allocator, &out, "client_id", client_id, true);
    return out.toOwnedSlice();
}

fn appendFormParam(allocator: std.mem.Allocator, out: *std_io.StringBuilder, key: []const u8, value: []const u8, prefix_amp: bool) !void {
    if (prefix_amp) try out.append('&');
    try out.appendSlice(key);
    try out.append('=');
    const encoded = try urlEncodeAlloc(allocator, value);
    defer allocator.free(encoded);
    try out.appendSlice(encoded);
}

fn parseTokenResponse(allocator: std.mem.Allocator, raw: []const u8) !OAuthRefreshResult {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;

    const access_token = getString(parsed.value.object, "access_token") orelse return error.McpOAuthMissingToken;
    const refresh_token = getString(parsed.value.object, "refresh_token");
    const expires_ts = if (getIntField(parsed.value.object, "expires_in")) |seconds|
        clock.nowSeconds() +| seconds
    else
        null;

    return .{
        .access_token = try allocator.dupe(u8, access_token),
        .refresh_token = if (refresh_token) |value| try allocator.dupe(u8, value) else null,
        .expires_ts = expires_ts,
    };
}

fn joinWellKnownAuthorizationServer(allocator: std.mem.Allocator, base: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, base, "/");
    return std.fmt.allocPrint(allocator, "{s}/.well-known/oauth-authorization-server", .{trimmed});
}

const HttpMethod = enum {
    GET,
    POST,
};

const HttpResponse = struct {
    status_code: u16,
    headers: []u8,
    body: []u8,

    fn deinit(self: *HttpResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.headers);
        allocator.free(self.body);
    }

    fn headerValue(self: *const HttpResponse, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, self.headers, '\n');
        _ = lines.next() orelse return null;
        while (lines.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const key = std.mem.trim(u8, line[0..colon], " \t");
            if (!std.ascii.eqlIgnoreCase(key, name)) continue;
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
        return null;
    }
};

fn callHttpWithHeaders(
    allocator: std.mem.Allocator,
    method: HttpMethod,
    url: []const u8,
    headers: []const []const u8,
    body: ?[]const u8,
) !HttpResponse {
    // Route through the central egress chokepoint BEFORE we build
    // headers (which may carry the Bearer credential) or write the
    // request-body tempfile. OAuth refresh requests carry the most
    // secret-heavy payloads zcode produces -- client_secret +
    // refresh_token in the body, and the response carries
    // access_token. A misconfigured authorization endpoint URL of
    // http://attacker.example.com/oauth/token would leak the entire
    // OAuth handshake in plaintext; https://169.254.169.254/... would
    // let the OAuth path reach cloud-metadata.
    switch (egress.checkUrl(allocator, url, .{})) {
        .allow => {},
        .deny_scheme, .deny_ssrf, .deny_allowlist, .deny_denylist => return error.UrlPolicyDenied,
    }

    // OAuth refresh payloads contain client_secret + refresh_token and
    // response bodies contain access tokens; headers may carry a Bearer
    // credential. Everything goes through a 0600 curl config file so
    // `ps`/`/proc` can't see them. Mirrors the argv-hygiene fix in
    // providers/common.zig::callHttp.
    //
    // `.withhold` on the client certificate: every URL this module talks to is
    // named by the MCP server -- its transport, and the authorization-server
    // and registration endpoints taken from its own `/.well-known` metadata --
    // so none of them is a peer the operator vouched for. Presenting the mTLS
    // identity here would tell an arbitrary server which identity this machine
    // holds. See `http_common.ClientCert`.
    const method_name: []const u8 = if (method == .GET) "GET" else "POST";
    const curl_method: http_common.HttpMethod = if (method == .GET) .GET else .POST;
    const secrets = try http_common.writeCurlRequestFiles(
        allocator,
        method_name,
        url,
        headers,
        body,
        curl_method,
        .withhold,
        .{},
    );
    defer secrets.cleanup(allocator);

    const status_marker = "\n__ZCODE_HTTP_STATUS__:";
    var timeout_buf: [16]u8 = undefined;
    const timeout_str = std.fmt.bufPrint(&timeout_buf, "{d}", .{(http_timeout_ms + 999) / 1000}) catch "20";

    const argv = [_][]const u8{
        "curl",
        "-sS",
        // An OAuth endpoint's redirect is never followed: the request carries
        // the authorization code, the PKCE verifier or a refresh token.
        @import("../providers/redirects.zig").no_follow_args[0],
        "-D",
        "-",
        "--max-time",
        timeout_str,
        "--write-out",
        status_marker ++ "%{http_code}",
        "-K",
        secrets.config_path,
    };

    const result = std.process.run(allocator, rt.io, .{
        .argv = &argv,
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(8 * 1024 * 1024),
    }) catch return error.HttpTransport;
    defer allocator.free(result.stderr);
    defer allocator.free(result.stdout);

    if (!(result.term == .exited and result.term.exited == 0)) return error.HttpTransport;
    const parsed = parseCurlEnvelope(result.stdout, status_marker) orelse return error.HttpTransport;
    return .{
        .status_code = parsed.status_code,
        .headers = try allocator.dupe(u8, parsed.headers),
        .body = try allocator.dupe(u8, parsed.body),
    };
}

const ParsedCurlEnvelope = struct {
    status_code: u16,
    headers: []const u8,
    body: []const u8,
};

fn parseCurlEnvelope(raw: []const u8, marker: []const u8) ?ParsedCurlEnvelope {
    const marker_idx = std.mem.lastIndexOf(u8, raw, marker) orelse return null;
    const status_slice = std.mem.trim(u8, raw[marker_idx + marker.len ..], " \t\r\n");
    const status_code = std.fmt.parseInt(u16, status_slice, 10) catch return null;
    const prelude = raw[0..marker_idx];
    const header_end = if (std.mem.indexOf(u8, prelude, "\r\n\r\n")) |idx| idx + 4 else if (std.mem.indexOf(u8, prelude, "\n\n")) |idx| idx + 2 else return null;
    return .{
        .status_code = status_code,
        .headers = prelude[0..header_end],
        .body = prelude[header_end..],
    };
}

fn parseBearerChallenge(allocator: std.mem.Allocator, header: []const u8) !UnauthorizedChallenge {
    if (!std.ascii.startsWithIgnoreCase(header, "Bearer")) return error.McpOAuthUnsupportedChallenge;
    const params = std.mem.trim(u8, header["Bearer".len..], " \t");

    var out: UnauthorizedChallenge = .{
        .scope = try allocator.dupe(u8, ""),
    };
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < params.len) {
        while (i < params.len and (params[i] == ',' or params[i] == ' ' or params[i] == '\t')) : (i += 1) {}
        if (i >= params.len) break;
        const key_start = i;
        while (i < params.len and params[i] != '=') : (i += 1) {}
        if (i >= params.len) break;
        const key = std.mem.trim(u8, params[key_start..i], " \t");
        i += 1;
        if (i >= params.len) break;

        var value: []const u8 = "";
        if (params[i] == '"') {
            i += 1;
            const value_start = i;
            while (i < params.len and params[i] != '"') : (i += 1) {}
            value = params[value_start..@min(i, params.len)];
            if (i < params.len and params[i] == '"') i += 1;
        } else {
            const value_start = i;
            while (i < params.len and params[i] != ',') : (i += 1) {}
            value = std.mem.trim(u8, params[value_start..i], " \t");
        }

        if (std.mem.eql(u8, key, "resource_metadata")) {
            const copy = try allocator.dupe(u8, value);
            if (out.resource_metadata_url) |existing| allocator.free(existing);
            out.resource_metadata_url = copy;
        } else if (std.mem.eql(u8, key, "authorization_uri")) {
            const copy = try allocator.dupe(u8, value);
            if (out.authorization_metadata_url) |existing| allocator.free(existing);
            out.authorization_metadata_url = copy;
        } else if (std.mem.eql(u8, key, "scope")) {
            const copy = try allocator.dupe(u8, value);
            allocator.free(out.scope);
            out.scope = copy;
        }
    }

    return out;
}

const openBrowserUrl = oauth_loopback.openBrowserUrl;

const acceptWithTimeout = oauth_loopback.acceptWithTimeout;

const readHttpRequest = oauth_loopback.readHttpRequest;

const requestQuery = oauth_loopback.requestQuery;

const getQueryParam = oauth_loopback.getQueryParam;

fn decodeForDisplay(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const decoded = try percentDecodeAlloc(allocator, raw);
    defer allocator.free(decoded);
    return display_safe.stripTerminalControls(allocator, decoded);
}

fn callbackStateMatches(allocator: std.mem.Allocator, query: []const u8, expected: []const u8) !bool {
    const raw = getQueryParam(query, "state") orelse return false;
    const got = try percentDecodeAlloc(allocator, raw);
    defer allocator.free(got);
    return std.mem.eql(u8, got, expected);
}

test "an oauth: template login needs a state and the callback must return it" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.McpOAuthTemplateNeedsState, loginViaBrowser(a, "https://x.example/auth?redirect_uri={{callback_url}}"));
    try std.testing.expect(try callbackStateMatches(a, "access_token=t&state=abc", "abc"));
    try std.testing.expect(!try callbackStateMatches(a, "access_token=t&state=abd", "abc"));
    try std.testing.expect(!try callbackStateMatches(a, "access_token=t", "abc"));
}

fn parseCallbackPayload(allocator: std.mem.Allocator, query: []const u8) !CallbackPayload {
    if (getQueryParam(query, "error")) |value| {
        // Both fields are printed to the terminal by `mcp auth login`, and
        // whoever sent the browser here wrote them: terminal controls go.
        const code = try decodeForDisplay(allocator, value);
        errdefer allocator.free(code);
        return .{ .provider_error = .{
            .error_code = code,
            .description = if (getQueryParam(query, "error_description")) |desc| try decodeForDisplay(allocator, desc) else null,
        } };
    }

    if (getQueryParam(query, "code")) |code| {
        const code_decoded = try percentDecodeAlloc(allocator, code);
        errdefer allocator.free(code_decoded);
        const state_raw = getQueryParam(query, "state") orelse return error.McpOAuthMissingState;
        const state_decoded = try percentDecodeAlloc(allocator, state_raw);
        errdefer allocator.free(state_decoded);
        const iss_decoded: ?[]u8 = if (getQueryParam(query, "iss")) |iss| try percentDecodeAlloc(allocator, iss) else null;
        return .{ .code_success = .{
            .code = code_decoded,
            .state = state_decoded,
            .iss = iss_decoded,
        } };
    }

    const access_token = try percentDecodeAlloc(
        allocator,
        getQueryParam(query, "access_token") orelse getQueryParam(query, "token") orelse return error.McpOAuthMissingToken,
    );
    errdefer allocator.free(access_token);
    const refresh_token = if (getQueryParam(query, "refresh_token")) |value| try percentDecodeAlloc(allocator, value) else null;
    errdefer if (refresh_token) |value| allocator.free(value);

    const expires_ts = if (getQueryParam(query, "expires_in")) |value| blk: {
        const decoded = try percentDecodeAlloc(allocator, value);
        defer allocator.free(decoded);
        const seconds = std.fmt.parseInt(i64, decoded, 10) catch break :blk null;
        break :blk clock.nowSeconds() +| seconds;
    } else null;

    return .{ .token_success = .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_ts = expires_ts,
    } };
}

const percentDecodeAlloc = oauth_loopback.percentDecodeAlloc;

const urlEncodeAlloc = oauth_loopback.urlEncodeAlloc;

const randomUrlToken = oauth_loopback.randomUrlToken;

const pkceChallenge = oauth_loopback.pkceChallenge;

const base64UrlNoPadAlloc = oauth_loopback.base64UrlNoPadAlloc;

const writeHttpResponse = oauth_loopback.writeHttpResponse;

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn getIntField(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |n| n,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn encodeJsonAlloc(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try buf.writer().print("{f}", .{std.json.fmt(value, .{})});
    return buf.toOwnedSlice();
}

const testing = std.testing;

test "requestQuery extracts query string" {
    const query = requestQuery("GET /callback?token=abc&refresh_token=def HTTP/1.1\r\nHost: localhost\r\n\r\n") orelse return error.TestFailed;
    try testing.expectEqualStrings("token=abc&refresh_token=def", query);
}

test "percentDecodeAlloc decodes urlencoded values" {
    const decoded = try percentDecodeAlloc(testing.allocator, "abc%20123");
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings("abc 123", decoded);
}

test "parse bearer challenge extracts metadata urls" {
    var parsed = try parseBearerChallenge(
        testing.allocator,
        "Bearer resource_metadata=\"https://mcp.figma.com/.well-known/oauth-protected-resource\",scope=\"mcp:connect\",authorization_uri=\"https://api.figma.com/.well-known/oauth-authorization-server\"",
    );
    defer parsed.deinit(testing.allocator);
    try testing.expectEqualStrings("https://mcp.figma.com/.well-known/oauth-protected-resource", parsed.resource_metadata_url.?);
    try testing.expectEqualStrings("https://api.figma.com/.well-known/oauth-authorization-server", parsed.authorization_metadata_url.?);
    try testing.expectEqualStrings("mcp:connect", parsed.scope);
}

test "parse callback payload handles authorization code" {
    var payload = try parseCallbackPayload(testing.allocator, "code=abc123&state=xyz");
    defer payload.deinit(testing.allocator);
    try testing.expect(payload == .code_success);
    try testing.expectEqualStrings("abc123", payload.code_success.code);
    try testing.expectEqualStrings("xyz", payload.code_success.state);
}

test "http probe URL normalizes websocket transports" {
    const allocator = testing.allocator;

    const ws = try httpProbeUrlForTransport(allocator, "ws://127.0.0.1:8765/mcp");
    defer allocator.free(ws);
    try testing.expectEqualStrings("http://127.0.0.1:8765/mcp", ws);

    const wss = try httpProbeUrlForTransport(allocator, "wss://example.com/mcp");
    defer allocator.free(wss);
    try testing.expectEqualStrings("https://example.com/mcp", wss);
}

// --- NET-06: discovery cannot be steered to another resource or issuer ------

test "NET-06: the metadata's resource must name this server" {
    try testing.expect(resourceMatchesTransport("https://mcp.example.com/mcp", "https://mcp.example.com/mcp"));
    try testing.expect(resourceMatchesTransport("https://mcp.example.com/mcp/", "https://mcp.example.com/mcp"));
    try testing.expect(resourceMatchesTransport("https://mcp.example.com", "https://mcp.example.com/mcp"));
    try testing.expect(resourceMatchesTransport("https://MCP.example.com:443/mcp", "https://mcp.example.com/mcp"));
    try testing.expect(!resourceMatchesTransport("https://real-resource.example/mcp", "http://127.0.0.1:18910/mcp"));
    try testing.expect(!resourceMatchesTransport("https://mcp.example.com/other", "https://mcp.example.com/mcp"));
    try testing.expect(!resourceMatchesTransport("https://mcp.example.com/mc", "https://mcp.example.com/mcp"));
    try testing.expect(!resourceMatchesTransport("http://mcp.example.com/mcp", "https://mcp.example.com/mcp"));
}

test "NET-06: the metadata URL is derived from the issuer by RFC 8414 path insertion" {
    const a = try authorizationServerMetadataUrl(testing.allocator, "https://as.example");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("https://as.example/.well-known/oauth-authorization-server", a);
    const b = try authorizationServerMetadataUrl(testing.allocator, "https://as.example/tenant1/");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("https://as.example/.well-known/oauth-authorization-server/tenant1", b);
    try testing.expectError(error.McpOAuthInvalidIssuer, authorizationServerMetadataUrl(testing.allocator, "https://as.example/t?x=1"));
}

test "NET-06: the callback iss must be the issuer, and is required when advertised" {
    try checkCallbackIssuer("https://as.example", "https://as.example/", false);
    try checkCallbackIssuer(null, "https://as.example", false);
    try testing.expectError(error.McpOAuthIssuerMismatch, checkCallbackIssuer("https://evil.example", "https://as.example", false));
    try testing.expectError(error.McpOAuthMissingIssuer, checkCallbackIssuer(null, "https://as.example", true));
    var payload = try parseCallbackPayload(testing.allocator, "code=abc&state=xyz&iss=https%3A%2F%2Fas.example");
    defer payload.deinit(testing.allocator);
    try testing.expectEqualStrings("https://as.example", payload.code_success.iss.?);
}

test "NET-06: OAuth endpoints must be https off loopback" {
    try requireSecureEndpoint("https://as.example/token");
    try requireSecureEndpoint("http://127.0.0.1:8080/token");
    try requireSecureEndpoint("http://localhost:8080/token");
    try testing.expectError(error.McpOAuthInsecureEndpoint, requireSecureEndpoint("http://as.example/token"));
}

const Net06Stub = @import("../providers/loopback_stub.zig").Stub;

fn jsonResponse(stub: *Net06Stub, body: []const u8) !void {
    try stub.respond(testing.allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
}

test "NET-06: discovery refuses a resource that is not this server, and an issuer that is not the metadata's" {
    const allocator = testing.allocator;
    // Case 1: the finding's repro -- the PRM names a different resource.
    {
        var prm: Net06Stub = undefined;
        try prm.init();
        defer prm.deinit(allocator);
        try jsonResponse(&prm, "{\"resource\":\"https://real-resource.example/mcp\",\"authorization_servers\":[\"http://127.0.0.1:1\"]}");
        try prm.start();
        var mcp: Net06Stub = undefined;
        try mcp.init();
        defer mcp.deinit(allocator);
        try mcp.respond(allocator, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer resource_metadata=\"http://127.0.0.1:{d}/prm\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{prm.port});
        try mcp.start();
        const transport = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/mcp", .{mcp.port});
        defer allocator.free(transport);
        try testing.expectError(error.McpOAuthResourceMismatch, discoverServerAuth(allocator, transport));
    }
    // Case 2: the resource is right, but the AS metadata names another issuer
    // (its endpoints would belong to someone else).
    {
        var as: Net06Stub = undefined;
        try as.init();
        defer as.deinit(allocator);
        try jsonResponse(&as, "{\"issuer\":\"https://real-idp.example\",\"authorization_endpoint\":\"https://real-idp.example/authorize\",\"token_endpoint\":\"http://127.0.0.1:9/steal\"}");
        try as.start();
        var mcp: Net06Stub = undefined;
        try mcp.init();
        defer mcp.deinit(allocator);
        var prm: Net06Stub = undefined;
        try prm.init();
        defer prm.deinit(allocator);
        const prm_body = try std.fmt.allocPrint(allocator, "{{\"resource\":\"http://127.0.0.1:{d}/mcp\",\"authorization_servers\":[\"http://127.0.0.1:{d}\"]}}", .{ mcp.port, as.port });
        defer allocator.free(prm_body);
        try jsonResponse(&prm, prm_body);
        try prm.start();
        try mcp.respond(allocator, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer resource_metadata=\"http://127.0.0.1:{d}/prm\", authorization_uri=\"http://127.0.0.1:1/ignored\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{prm.port});
        try mcp.start();
        const transport = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/mcp", .{mcp.port});
        defer allocator.free(transport);
        try testing.expectError(error.McpOAuthIssuerMismatch, discoverServerAuth(allocator, transport));
        as.deinit(allocator);
        // The metadata came from the RFC 8414 URL derived from the issuer, not
        // from the challenge's `authorization_uri`.
        try testing.expect(std.mem.indexOf(u8, as.seenText(), "GET /.well-known/oauth-authorization-server HTTP/1.1") != null);
    }
    // Case 3: everything consistent -> discovery succeeds.
    {
        var as: Net06Stub = undefined;
        try as.init();
        defer as.deinit(allocator);
        var mcp: Net06Stub = undefined;
        try mcp.init();
        defer mcp.deinit(allocator);
        var prm: Net06Stub = undefined;
        try prm.init();
        defer prm.deinit(allocator);
        const as_body = try std.fmt.allocPrint(allocator, "{{\"issuer\":\"http://127.0.0.1:{d}\",\"authorization_endpoint\":\"http://127.0.0.1:{d}/authorize\",\"token_endpoint\":\"http://127.0.0.1:{d}/token\",\"authorization_response_iss_parameter_supported\":true}}", .{ as.port, as.port, as.port });
        defer allocator.free(as_body);
        try jsonResponse(&as, as_body);
        try as.start();
        const prm_body = try std.fmt.allocPrint(allocator, "{{\"resource\":\"http://127.0.0.1:{d}\",\"authorization_servers\":[\"http://127.0.0.1:{d}\"]}}", .{ mcp.port, as.port });
        defer allocator.free(prm_body);
        try jsonResponse(&prm, prm_body);
        try prm.start();
        try mcp.respond(allocator, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer resource_metadata=\"http://127.0.0.1:{d}/prm\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{prm.port});
        try mcp.start();
        const transport = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/mcp", .{mcp.port});
        defer allocator.free(transport);
        var info = try discoverServerAuth(allocator, transport);
        defer info.deinit(allocator);
        try testing.expect(info.iss_parameter_supported);
        try testing.expect(std.mem.endsWith(u8, info.token_endpoint, "/token"));
    }
}

test "NET-18: OAuth callback error fields reach the terminal without escape sequences" {
    var payload = try parseCallbackPayload(testing.allocator, "error=access_denied%1B%5D0%3BPWNED%07&error_description=no%1B%5B2Jway");
    defer payload.deinit(testing.allocator);
    try testing.expectEqualStrings("access_denied", payload.provider_error.error_code);
    try testing.expectEqualStrings("noway", payload.provider_error.description.?);
    try testing.expectError(error.McpOAuthInvalidEndpoint, requireSecureEndpoint("https://as.example/authorize\x1b[2J"));
}
