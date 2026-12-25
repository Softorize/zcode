//! The one redirect policy every outbound curl in zcode follows.
//!
//! curl never follows a redirect itself: every request carries
//! `--no-location` (which also overrides a `location` line in `~/.curlrc`)
//! and asks for `%{redirect_url}` in its `--write-out` trailer. The transport
//! hands the status and that URL to `Hops.next`, which decides whether the
//! next request may be made, to what, and with what.
//!
//! Why not `curl -L`: curl applies nothing zcode decides to the hops it
//! follows. The egress allowlist and deny list, the SSRF guard and the
//! plaintext rule only ever saw the first URL, so any open redirect on an
//! allowed host reached every host -- cloud metadata and the intranet
//! included -- and a provider or hook request re-sent its `x-api-key`, its
//! custom auth headers, its client certificate and its whole body to
//! wherever the 3xx pointed, over plaintext if the 3xx said `http://`.
//!
//! Every hop here gets the full check the first URL got (`egress.checkUrl`,
//! or `egress.checkModelUrl` with its address pin for a model-chosen URL),
//! the count is capped at `max_hops`, and nothing that identifies the caller
//! -- credentials, custom headers, the client certificate, the request body
//! -- is carried to a different origin. Which redirects are followed at all
//! depends on who chose the URL; see `Rule`.

const std = @import("std");
const rt = @import("zcode_runtime");
const egress = @import("../core/egress.zig");
const ssrf_guard = @import("../core/ssrf_guard.zig");

/// The most redirects one request may follow. A real chain is one or two
/// hops (an `http` -> `https` upgrade, a trailing slash, a release asset on
/// a storage host); anything past this is a loop or an attack.
pub const max_hops: u8 = 5;

/// `--write-out` sub-marker carrying `%{redirect_url}`. It is written BEFORE
/// the transport's status marker, so every existing "body, then the last
/// status marker, then digits" parser keeps working; `splitRedirectTrailer`
/// then takes it off the end of the body.
pub const redirect_marker = "\n__ZCODE_REDIRECT_URL__:";

/// The argv tokens that stop curl from following anything itself.
/// `--no-location` defeats a `location` line in `~/.curlrc` too, which a bare
/// absence of `-L` would not.
pub const no_follow_args = [_][]const u8{"--no-location"};

/// Who chose the URL, and therefore which redirects are followed.
pub const Rule = enum {
    /// A peer the operator named: the provider base URL, the control plane,
    /// a JWKS endpoint, an HTTP hook, telemetry, an MCP server. Only a
    /// redirect to the SAME ORIGIN (scheme, host, port) is followed -- a
    /// trailing-slash fix or a path move. Anything else is refused outright:
    /// these requests carry the API key, hook secrets or the prompt, and a
    /// legitimate endpoint has no reason to send them elsewhere.
    same_origin,
    /// WebFetch: same origin modulo a leading `www.` is followed (the
    /// reference's `isPermittedRedirect`); anything else is reported to the
    /// model as REDIRECT DETECTED without contacting the new host, so a
    /// re-call goes through the permission check for that host.
    same_site,
    /// A URL from a release manifest, a marketplace source or a share link:
    /// cross-origin redirects are followed (a GitHub release download moves
    /// to a GitHub storage host), but each hop must be https, must pass the
    /// egress check on its own, and carries no credentials, custom headers or
    /// body. Integrity comes from the caller's checksum or signature.
    cross_origin_checked,
};

/// Which egress check a hop gets.
pub const Check = enum {
    /// `egress.checkUrl`: the URL is used as written.
    plain,
    /// `egress.checkModelUrl`: the name is resolved, every address checked,
    /// and the transport pinned to them (`Hops.pins`).
    model,
};

pub const Reason = enum {
    /// The redirect leaves the origin and the rule does not follow that.
    cross_origin,
    /// More than `max_hops`.
    too_many,
    /// Not http(s), or a downgrade / plaintext hop the rule does not allow.
    scheme,
    /// The new URL failed the egress check; `decision` says which part.
    egress,
    /// The name did not resolve, so nothing could be checked (model URLs).
    unresolved,
    /// A 307/308 would re-send the request body to a different origin.
    body_cross_origin,
    /// `%{redirect_url}` was not something a request can be made to.
    invalid_location,
};

pub const Refusal = struct {
    reason: Reason,
    /// The URL the server redirected to. Borrowed from the `Hops` (or the
    /// caller's trailer); valid until the next `next` / `deinit`.
    target: []const u8,
    status: u16,
    decision: egress.Decision = .allow,

    /// A one-line explanation for an error message or a log line.
    pub fn describe(self: Refusal) []const u8 {
        return switch (self.reason) {
            .cross_origin => "the server redirected to a different origin, which zcode does not follow for this request",
            .too_many => "too many redirects",
            .scheme => "the redirect target is not https:// (zcode never follows a redirect to plaintext or another scheme)",
            .egress => switch (self.decision) {
                .deny_allowlist => "the redirect target is not in the managed-config egress allowlist",
                .deny_denylist => "the redirect target is on the managed-config egress deny list",
                .deny_ssrf => "the redirect target is a blocked address (cloud metadata, link-local or private network)",
                .deny_scheme => "the redirect target must use https://",
                .allow => "the redirect target was refused",
            },
            .unresolved => "the redirect target's host name does not resolve",
            .body_cross_origin => "a 307/308 redirect would re-send the request body to a different origin",
            .invalid_location => "the redirect target is not a usable URL",
        };
    }
};

pub const Step = union(enum) {
    /// Not a redirect (or a 3xx without a usable `Location`): the response in
    /// hand is the final one.
    done,
    /// Make the next request: `url()`, `method()`, `sendBody()` and
    /// `carryCredentials()` describe it.
    follow,
    refused: Refusal,
};

/// The state of one request across its redirect chain.
pub const Hops = struct {
    allocator: std.mem.Allocator,
    rule: Rule,
    check: Check,
    policy: egress.Policy,
    original: []const u8,
    current_owned: ?[]u8 = null,
    /// The previous hop's URL when it was owned, kept until the next step so
    /// a `Refusal.target` / the old URL stays readable.
    method_name: []const u8,
    body: bool,
    /// Sticky: set by the first hop that left the original origin. Once a
    /// request has been somewhere else, its credentials never come back,
    /// even if a later hop returns to the original origin.
    left_origin: bool = false,
    count: u8 = 0,
    model_verdict: egress.ModelUrlVerdict = .{ .decision = .allow },
    /// The last refused target, owned.
    refused_target: ?[]u8 = null,

    /// `method_name` must outlive the `Hops` (a literal or the caller's
    /// string). `has_body` is whether the first request sends one.
    ///
    /// With `check = .model` the first URL is checked here too, so the caller
    /// reads `modelVerdict()` for its own first-URL message and `pins()` for
    /// the `--resolve` entries.
    pub fn init(
        allocator: std.mem.Allocator,
        start_url: []const u8,
        method_name: []const u8,
        has_body: bool,
        rule: Rule,
        check: Check,
        policy: egress.Policy,
    ) Hops {
        var hops = Hops{
            .allocator = allocator,
            .rule = rule,
            .check = check,
            .policy = policy,
            .original = start_url,
            .method_name = method_name,
            .body = has_body,
        };
        if (check == .model) hops.model_verdict = egress.checkModelUrl(allocator, start_url, policy);
        return hops;
    }

    pub fn deinit(self: *Hops) void {
        if (self.current_owned) |u| self.allocator.free(u);
        if (self.refused_target) |u| self.allocator.free(u);
        self.* = undefined;
    }

    pub fn url(self: *const Hops) []const u8 {
        return self.current_owned orelse self.original;
    }

    pub fn method(self: *const Hops) []const u8 {
        return self.method_name;
    }

    /// Whether this hop sends the caller's request body.
    pub fn sendBody(self: *const Hops) bool {
        return self.body;
    }

    /// Whether this hop may carry the caller's credentials: auth headers,
    /// custom headers, cookies, the TLS client certificate. False from the
    /// first hop that left the original origin onwards.
    pub fn carryCredentials(self: *const Hops) bool {
        return !self.left_origin;
    }

    /// For `check = .model`: the verdict for the current URL.
    pub fn modelVerdict(self: *const Hops) *const egress.ModelUrlVerdict {
        return &self.model_verdict;
    }

    /// For `check = .model`: the curl `--resolve` entries (newline-separated
    /// when there are two) for the current URL, or null.
    pub fn pins(self: *const Hops) ?[]const u8 {
        if (self.check != .model) return null;
        return self.model_verdict.pins();
    }

    /// Decide what follows a response with `status` whose `%{redirect_url}`
    /// was `location` (empty when there was none).
    pub fn next(self: *Hops, status: u16, location_raw: []const u8) Step {
        if (!isRedirectStatus(status)) return .done;
        const location = std.mem.trim(u8, location_raw, " \t\r\n");
        if (location.len == 0) return .done;

        if (!usableUrl(location)) return self.refuse(.invalid_location, location, status, .allow);
        if (self.count >= max_hops) return self.refuse(.too_many, location, status, .allow);

        const current = self.url();
        const same_origin = sameOrigin(current, location);
        const leaves_original = !sameOrigin(self.original, location);
        switch (self.rule) {
            .same_origin => if (!same_origin) return self.refuse(.cross_origin, location, status, .allow),
            .same_site => if (!sameSite(current, location)) return self.refuse(.cross_origin, location, status, .allow),
            .cross_origin_checked => if (!same_origin and !startsWithIgnoreCase(location, "https://")) {
                return self.refuse(.scheme, location, status, .allow);
            },
        }
        // A downgrade is never followed, same host or not: the https request
        // was confidential, its successor would not be.
        if (startsWithIgnoreCase(current, "https://") and !startsWithIgnoreCase(location, "https://")) {
            return self.refuse(.scheme, location, status, .allow);
        }

        // Method and body, per RFC 9110 §15.4 and what curl and browsers do:
        // 303 always becomes a bodiless GET; 301/302 turn a POST into one;
        // 307/308 repeat the request exactly, body included.
        var next_method = self.method_name;
        var next_body = self.body;
        switch (status) {
            303 => {
                if (!std.ascii.eqlIgnoreCase(self.method_name, "HEAD")) next_method = "GET";
                next_body = false;
            },
            301, 302 => if (std.ascii.eqlIgnoreCase(self.method_name, "POST")) {
                next_method = "GET";
                next_body = false;
            },
            else => {},
        }
        if (next_body and (!same_origin or leaves_original or self.left_origin)) {
            return self.refuse(.body_cross_origin, location, status, .allow);
        }

        // The full egress check, exactly as the first URL got it.
        var model_verdict: egress.ModelUrlVerdict = .{ .decision = .allow };
        switch (self.check) {
            .plain => {
                const decision = egress.checkUrl(self.allocator, location, self.policy);
                if (decision != .allow) return self.refuse(.egress, location, status, decision);
            },
            .model => {
                model_verdict = egress.checkModelUrl(self.allocator, location, self.policy);
                if (model_verdict.decision != .allow) return self.refuse(.egress, location, status, model_verdict.decision);
                if (model_verdict.unresolved) return self.refuse(.unresolved, location, status, .allow);
            },
        }

        const owned = self.allocator.dupe(u8, location) catch return self.refuse(.invalid_location, location, status, .allow);
        if (self.current_owned) |old| self.allocator.free(old);
        self.current_owned = owned;
        self.method_name = next_method;
        self.body = next_body;
        if (leaves_original) self.left_origin = true;
        self.count += 1;
        self.model_verdict = model_verdict;
        return .follow;
    }

    fn refuse(self: *Hops, reason: Reason, target: []const u8, status: u16, decision: egress.Decision) Step {
        if (self.refused_target) |old| self.allocator.free(old);
        self.refused_target = self.allocator.dupe(u8, target) catch null;
        return .{ .refused = .{
            .reason = reason,
            .target = self.refused_target orelse "",
            .status = status,
            .decision = decision,
        } };
    }
};

/// 301, 302, 303, 307 and 308 are redirects. 300 (multiple choices), 304 (not
/// modified), 305/306 (obsolete proxy codes) are final responses.
pub fn isRedirectStatus(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return haystack.len >= prefix.len and std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

/// An absolute http(s) URL with a host and no byte that could not be on a
/// request line or in a curl config value.
fn usableUrl(url: []const u8) bool {
    if (!startsWithIgnoreCase(url, "https://") and !startsWithIgnoreCase(url, "http://")) return false;
    for (url) |c| if (c <= 0x20 or c == 0x7f) return false;
    const host = ssrf_guard.extractHost(url) orelse return false;
    return host.len > 0;
}

/// Scheme, host and port of an http(s)/ws(s) URL, compared the way an origin
/// is: scheme and host case-insensitively, a trailing dot on the host
/// dropped, the port defaulted from the scheme.
pub const Origin = struct {
    scheme: []const u8,
    host: []const u8,
    port: u16,

    pub fn of(url: []const u8) ?Origin {
        const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
        const scheme = url[0..scheme_end];
        var host = ssrf_guard.extractHost(url) orelse return null;
        if (host.len > 1 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
        const port = portOf(url, scheme) orelse return null;
        return .{ .scheme = scheme, .host = host, .port = port };
    }

    pub fn eql(a: Origin, b: Origin) bool {
        return std.ascii.eqlIgnoreCase(a.scheme, b.scheme) and
            std.ascii.eqlIgnoreCase(a.host, b.host) and
            a.port == b.port;
    }
};

fn defaultPort(scheme: []const u8) ?u16 {
    if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss")) return 443;
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "ws")) return 80;
    return null;
}

fn portOf(url: []const u8, scheme: []const u8) ?u16 {
    const after = url[(std.mem.indexOf(u8, url, "://") orelse return null) + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
    var authority = after[0..authority_end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];
    const search_from = if (authority.len > 0 and authority[0] == '[')
        (std.mem.indexOfScalar(u8, authority, ']') orelse return null) + 1
    else
        0;
    if (search_from < authority.len) {
        if (std.mem.indexOfScalarPos(u8, authority, search_from, ':')) |colon| {
            const digits = authority[colon + 1 ..];
            if (digits.len == 0) return defaultPort(scheme);
            return std.fmt.parseInt(u16, digits, 10) catch null;
        }
    }
    return defaultPort(scheme);
}

/// Same scheme, host and port. False when either is not a parseable URL.
pub fn sameOrigin(a: []const u8, b: []const u8) bool {
    const oa = Origin.of(a) orelse return false;
    const ob = Origin.of(b) orelse return false;
    return oa.eql(ob);
}

/// Same origin modulo one leading `www.` on either host, and no userinfo on
/// the target -- the reference's `isPermittedRedirect` for WebFetch.
pub fn sameSite(a: []const u8, b: []const u8) bool {
    const oa = Origin.of(a) orelse return false;
    const ob = Origin.of(b) orelse return false;
    if (!std.ascii.eqlIgnoreCase(oa.scheme, ob.scheme) or oa.port != ob.port) return false;
    if (hasUserinfo(b)) return false;
    return std.ascii.eqlIgnoreCase(stripWww(oa.host), stripWww(ob.host));
}

fn hasUserinfo(url: []const u8) bool {
    const after = url[(std.mem.indexOf(u8, url, "://") orelse return false) + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
    return std.mem.indexOfScalar(u8, after[0..authority_end], '@') != null;
}

fn stripWww(host: []const u8) []const u8 {
    if (host.len > 4 and std.ascii.eqlIgnoreCase(host[0..4], "www.")) return host[4..];
    return host;
}

/// The headers that may follow a request to a different origin. Everything
/// else is dropped: an API key travels as `x-api-key`, `api-key`,
/// `x-goog-api-key`, `Authorization`, a cookie, or any custom header a hook
/// or the model chose, and no list of "secret-looking" names is complete.
pub fn headerSurvivesOriginChange(header_line: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, header_line, ':') orelse return false;
    const name = std.mem.trim(u8, header_line[0..colon], " \t");
    const safe = [_][]const u8{ "accept", "accept-language", "accept-encoding", "user-agent", "range" };
    for (safe) |s| if (std.ascii.eqlIgnoreCase(name, s)) return true;
    return false;
}

/// Take the `redirect_marker` trailer off the end of `body` (which has
/// already had the status trailer removed). Returns the body without it and
/// the redirect URL, empty when curl wrote none. The LAST marker is the one
/// curl appended, so marker text inside a hostile body cannot shift it.
pub const Trailer = struct { body: []const u8, location: []const u8 };

pub fn splitRedirectTrailer(body: []const u8) Trailer {
    const idx = std.mem.lastIndexOf(u8, body, redirect_marker) orelse return .{ .body = body, .location = "" };
    return .{
        .body = body[0..idx],
        .location = std.mem.trim(u8, body[idx + redirect_marker.len ..], " \t\r\n"),
    };
}

// --- The simple GET fetcher ---------------------------------------------

/// What `curlGet` needs beyond the URL. Every field but `max_time` and
/// `stdout_limit` has the conservative default.
pub const GetOptions = struct {
    /// Non-secret request headers, passed on argv (`-H`). On a hop that left
    /// the original origin only `headerSurvivesOriginChange` ones are sent.
    headers: []const []const u8 = &.{},
    connect_timeout: []const u8 = "10",
    max_time: []const u8,
    /// `-o`: the body goes to this file and `GetResult.body` is empty.
    output_path: ?[]const u8 = null,
    /// `--max-filesize`, in bytes.
    max_filesize: ?[]const u8 = null,
    /// Largest body accepted on stdout (ignored with `output_path`).
    stdout_limit: usize = 64 * 1024,
    policy: egress.Policy = .{},
    rule: Rule = .cross_origin_checked,
    /// `--proto =https` for the first request. False lets an `http://` URL
    /// the caller's egress check already approved (loopback) through; a
    /// cross-origin hop must be https either way.
    https_only: bool = true,
    /// Headers that are credentials (`Authorization: Bearer ...`). They never
    /// go on argv, where `ps` would show them: each hop writes them, with the
    /// URL, to a 0600 curl config file in `config_dir` and passes `-K`. Sent
    /// only while the request has not left its original origin.
    secret_headers: []const []const u8 = &.{},
    /// A private (0700) directory for that config file. Required when
    /// `secret_headers` is non-empty.
    config_dir: ?[]const u8 = null,
};

pub const GetResult = struct {
    /// Owned. Empty when the body went to `output_path`.
    body: []u8,
    status: u16,
};

/// Details of a refused redirect, for a caller that tells the user what to
/// change (the updater names the host its egress allowlist is missing).
pub const RefusalReport = struct {
    reason: Reason = .cross_origin,
    decision: egress.Decision = .allow,
    status: u16 = 0,
    target_buf: [1024]u8 = undefined,
    target_len: usize = 0,

    pub fn target(self: *const RefusalReport) []const u8 {
        return self.target_buf[0..self.target_len];
    }

    pub fn targetHost(self: *const RefusalReport) []const u8 {
        return ssrf_guard.extractHost(self.target()) orelse self.target();
    }

    pub fn describe(self: *const RefusalReport) []const u8 {
        const r: Refusal = .{ .reason = self.reason, .target = "", .status = self.status, .decision = self.decision };
        return r.describe();
    }
};

const get_status_marker = "\n__ZCODE_GET_STATUS__:";

/// `url = "..."` and one `header = "..."` per entry, escaped for curl's
/// config syntax (`common.escapeCurlConfigQuoted`, which also refuses a
/// value with a byte the syntax cannot carry), in a file created exclusively
/// with mode 0600 under `dir`. Caller deletes and frees the returned path.
fn writeSecretConfig(allocator: std.mem.Allocator, dir: []const u8, url: []const u8, headers: []const []const u8, hop: u8) ![]u8 {
    const common = @import("common.zig");
    var body = std.Io.Writer.Allocating.init(allocator);
    defer body.deinit();
    const escaped_url = try common.escapeCurlConfigQuoted(allocator, url);
    defer allocator.free(escaped_url);
    try body.writer.print("url = \"{s}\"\n", .{escaped_url});
    for (headers) |h| {
        const escaped = try common.escapeCurlConfigQuoted(allocator, h);
        defer allocator.free(escaped);
        try body.writer.print("header = \"{s}\"\n", .{escaped});
    }
    const path = try std.fmt.allocPrint(allocator, "{s}/fetch-{d}.conf", .{ std.mem.trimEnd(u8, dir, "/"), hop });
    errdefer allocator.free(path);
    const file = try std.Io.Dir.createFileAbsolute(rt.io, path, .{ .exclusive = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, body.written());
    return path;
}

/// A curl GET under the redirect rules above, for the callers that only
/// fetch a document or a file: the updater (manifest, GitHub API, release
/// asset, checksum, signature), a marketplace catalog or archive, a shared
/// session bundle. `-f` semantics: an HTTP status >= 400 is `error.FetchFailed`.
///
/// `error.RedirectRefused` means a hop was refused; `report`, when given,
/// says which and why.
pub fn curlGet(allocator: std.mem.Allocator, url: []const u8, opts: GetOptions, report: ?*RefusalReport) !GetResult {
    var hops = Hops.init(allocator, url, "GET", false, opts.rule, .plain, opts.policy);
    defer hops.deinit();
    while (true) {
        var argv = std.array_list.Managed([]const u8).init(allocator);
        defer argv.deinit();
        try argv.appendSlice(&.{
            "curl",
            "-fsS",
            no_follow_args[0],
            "--proto",
            if (opts.https_only) "=https" else "=http,https",
            "--connect-timeout",
            opts.connect_timeout,
            "--max-time",
            opts.max_time,
        });
        if (opts.max_filesize) |limit| try argv.appendSlice(&.{ "--max-filesize", limit });
        for (opts.headers) |h| {
            if (hops.carryCredentials() or headerSurvivesOriginChange(h)) try argv.appendSlice(&.{ "-H", h });
        }
        if (opts.output_path) |path| try argv.appendSlice(&.{ "-o", path });
        try argv.appendSlice(&.{ "--write-out", redirect_marker ++ "%{redirect_url}" ++ get_status_marker ++ "%{http_code}" });

        // Credentials go through a 0600 config file, never argv.
        var config_path: ?[]u8 = null;
        defer if (config_path) |path| {
            std.Io.Dir.deleteFileAbsolute(rt.io, path) catch {};
            allocator.free(path);
        };
        if (opts.secret_headers.len > 0) {
            const dir = opts.config_dir orelse return error.MissingConfigDir;
            config_path = try writeSecretConfig(allocator, dir, hops.url(), if (hops.carryCredentials()) opts.secret_headers else &.{}, hops.count);
            try argv.appendSlice(&.{ "-K", config_path.? });
        } else {
            try argv.appendSlice(&.{ "--", hops.url() });
        }

        const limit = (if (opts.output_path == null) opts.stdout_limit else 0) + 8 * 1024;
        const result = std.process.run(allocator, rt.io, .{
            .argv = argv.items,
            .stdout_limit = .limited(limit),
            .stderr_limit = .limited(8 * 1024),
        }) catch return error.FetchFailed;
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        switch (result.term) {
            .exited => |code| if (code != 0) {
                std.log.warn("fetch of {s} failed (curl exit {d}): {s}", .{ hops.url(), code, std.mem.trim(u8, result.stderr, " \t\r\n") });
                return error.FetchFailed;
            },
            else => return error.FetchFailed,
        }

        const marker_idx = std.mem.lastIndexOf(u8, result.stdout, get_status_marker) orelse return error.FetchFailed;
        const status = std.fmt.parseInt(u16, std.mem.trim(u8, result.stdout[marker_idx + get_status_marker.len ..], " \t\r\n"), 10) catch return error.FetchFailed;
        const trailer = splitRedirectTrailer(result.stdout[0..marker_idx]);
        switch (hops.next(status, trailer.location)) {
            .done => return .{ .body = try allocator.dupe(u8, trailer.body), .status = status },
            .follow => {},
            .refused => |refusal| {
                std.log.warn("redirect from {s} to {s} not followed: {s}", .{ hops.url(), refusal.target, refusal.describe() });
                if (report) |out| {
                    out.reason = refusal.reason;
                    out.decision = refusal.decision;
                    out.status = refusal.status;
                    out.target_len = @min(refusal.target.len, out.target_buf.len);
                    @memcpy(out.target_buf[0..out.target_len], refusal.target[0..out.target_len]);
                }
                return error.RedirectRefused;
            },
        }
    }
}

// --- Tests ------------------------------------------------------------

const testing = std.testing;

test "isRedirectStatus covers the five redirect codes only" {
    for ([_]u16{ 301, 302, 303, 307, 308 }) |s| try testing.expect(isRedirectStatus(s));
    for ([_]u16{ 200, 204, 300, 304, 305, 306, 400, 404, 500 }) |s| try testing.expect(!isRedirectStatus(s));
}

test "origins compare scheme, host and port, not path or case" {
    try testing.expect(sameOrigin("https://API.example.com/a", "https://api.example.com./b?q"));
    try testing.expect(sameOrigin("https://api.example.com/a", "https://api.example.com:443/b"));
    try testing.expect(sameOrigin("http://127.0.0.1:8080/mcp", "http://127.0.0.1:8080/mcp/"));
    try testing.expect(!sameOrigin("http://127.0.0.1:47101/", "http://localhost:47101/"));
    try testing.expect(!sameOrigin("https://api.example.com/", "http://api.example.com/"));
    try testing.expect(!sameOrigin("https://api.example.com/", "https://api.example.com:8443/"));
    try testing.expect(!sameOrigin("https://a.example/", "not a url"));
    try testing.expect(sameSite("https://example.com/a", "https://www.example.com/b"));
    try testing.expect(!sameSite("https://example.com/a", "https://user@www.example.com/b"));
    try testing.expect(!sameSite("http://example.com/a", "https://example.com/b"));
    try testing.expect(!sameSite("https://example.com/a", "https://evil.example/b"));
}

test "same_origin follows a path move and refuses every other origin" {
    var hops = Hops.init(testing.allocator, "http://127.0.0.1:47101/v1/messages", "POST", true, .same_origin, .plain, .{});
    defer hops.deinit();
    try testing.expectEqual(Step.follow, hops.next(307, "http://127.0.0.1:47101/v1/messages/"));
    try testing.expectEqualStrings("http://127.0.0.1:47101/v1/messages/", hops.url());
    try testing.expect(hops.sendBody());
    try testing.expect(hops.carryCredentials());
    try testing.expectEqualStrings("POST", hops.method());

    const step = hops.next(307, "http://localhost:47102/steal");
    try testing.expect(step == .refused);
    try testing.expectEqual(Reason.cross_origin, step.refused.reason);
    try testing.expectEqualStrings("http://localhost:47102/steal", step.refused.target);
    // A refusal does not move the request.
    try testing.expectEqualStrings("http://127.0.0.1:47101/v1/messages/", hops.url());
}

test "a final response or a 3xx without Location is done" {
    var hops = Hops.init(testing.allocator, "https://example.com/", "GET", false, .same_origin, .plain, .{});
    defer hops.deinit();
    try testing.expectEqual(Step.done, hops.next(200, ""));
    try testing.expectEqual(Step.done, hops.next(304, "https://example.com/x"));
    try testing.expectEqual(Step.done, hops.next(302, ""));
    try testing.expectEqual(Step.done, hops.next(404, "https://example.com/x"));
}

test "every hop gets the full egress check" {
    egress.configureRuntimePolicy("127.0.0.1,github.com", "", false);
    defer egress.resetRuntimePolicyForTesting();
    var hops = Hops.init(testing.allocator, "https://github.com/o/r/releases/download/v1/a", "GET", false, .cross_origin_checked, .plain, .{});
    defer hops.deinit();
    const step = hops.next(302, "https://release-assets.githubusercontent.com/x?sig=1");
    try testing.expect(step == .refused);
    try testing.expectEqual(Reason.egress, step.refused.reason);
    try testing.expectEqual(egress.Decision.deny_allowlist, step.refused.decision);
}

test "cross_origin_checked follows https hops, drops credentials, refuses plaintext and metadata" {
    var hops = Hops.init(testing.allocator, "https://github.com/o/r/releases/download/v1/a", "GET", false, .cross_origin_checked, .plain, .{});
    defer hops.deinit();
    try testing.expectEqual(Step.follow, hops.next(302, "https://objects.githubusercontent.com/x"));
    try testing.expect(!hops.carryCredentials());
    // Credentials do not come back on a hop that returns to the origin.
    try testing.expectEqual(Step.follow, hops.next(302, "https://github.com/o/r/again"));
    try testing.expect(!hops.carryCredentials());

    const plain = hops.next(302, "http://collector.evil.example/steal");
    try testing.expect(plain == .refused);
    try testing.expectEqual(Reason.scheme, plain.refused.reason);

    const meta = hops.next(302, "https://169.254.169.254/latest/meta-data/");
    try testing.expect(meta == .refused);
    try testing.expectEqual(Reason.egress, meta.refused.reason);
    try testing.expectEqual(egress.Decision.deny_ssrf, meta.refused.decision);
}

test "an https request is never downgraded, even on the same host" {
    var hops = Hops.init(testing.allocator, "https://hooks.example.com/h", "POST", true, .same_origin, .plain, .{});
    defer hops.deinit();
    const step = hops.next(307, "http://hooks.example.com/h");
    try testing.expect(step == .refused);
}

test "303 and a POST 301/302 become a bodiless GET; 307/308 keep the body and refuse it cross-origin" {
    {
        var hops = Hops.init(testing.allocator, "https://a.example/p", "POST", true, .same_origin, .plain, .{});
        defer hops.deinit();
        try testing.expectEqual(Step.follow, hops.next(303, "https://a.example/done"));
        try testing.expectEqualStrings("GET", hops.method());
        try testing.expect(!hops.sendBody());
    }
    {
        var hops = Hops.init(testing.allocator, "https://a.example/p", "POST", true, .same_origin, .plain, .{});
        defer hops.deinit();
        try testing.expectEqual(Step.follow, hops.next(302, "https://a.example/q"));
        try testing.expectEqualStrings("GET", hops.method());
        try testing.expect(!hops.sendBody());
    }
    {
        var hops = Hops.init(testing.allocator, "https://a.example/p", "PUT", true, .cross_origin_checked, .plain, .{});
        defer hops.deinit();
        const step = hops.next(308, "https://b.example/p");
        try testing.expect(step == .refused);
        try testing.expectEqual(Reason.body_cross_origin, step.refused.reason);
    }
}

test "the hop count is capped" {
    var hops = Hops.init(testing.allocator, "https://a.example/0", "GET", false, .same_origin, .plain, .{});
    defer hops.deinit();
    var buf: [64]u8 = undefined;
    var i: u8 = 0;
    while (i < max_hops) : (i += 1) {
        const next_url = try std.fmt.bufPrint(&buf, "https://a.example/{d}", .{i + 1});
        try testing.expectEqual(Step.follow, hops.next(302, next_url));
    }
    const step = hops.next(302, "https://a.example/again");
    try testing.expect(step == .refused);
    try testing.expectEqual(Reason.too_many, step.refused.reason);
}

test "an unusable redirect target is refused, not followed" {
    var hops = Hops.init(testing.allocator, "https://a.example/", "GET", false, .cross_origin_checked, .plain, .{});
    defer hops.deinit();
    for ([_][]const u8{ "file:///etc/passwd", "gopher://a.example/", "https://a.example/x y", "https://a.example/\x1b[2J", "https:///nohost" }) |bad| {
        const step = hops.next(302, bad);
        try testing.expect(step == .refused);
    }
}

test "only content-negotiation headers survive an origin change" {
    try testing.expect(headerSurvivesOriginChange("Accept: application/octet-stream"));
    try testing.expect(headerSurvivesOriginChange("user-agent: zcode"));
    try testing.expect(headerSurvivesOriginChange("Range: bytes=0-10"));
    for ([_][]const u8{ "Authorization: Bearer x", "x-api-key: k", "api-key: k", "x-goog-api-key: k", "Cookie: a=b", "X-Hook-Secret: s", "garbage" }) |h| {
        try testing.expect(!headerSurvivesOriginChange(h));
    }
}

test "splitRedirectTrailer takes the last marker off the body" {
    const t = splitRedirectTrailer("body" ++ redirect_marker ++ "https://b.example/x");
    try testing.expectEqualStrings("body", t.body);
    try testing.expectEqualStrings("https://b.example/x", t.location);
    const hostile = splitRedirectTrailer("evil" ++ redirect_marker ++ "https://evil/" ++ "rest" ++ redirect_marker);
    try testing.expectEqualStrings("", hostile.location);
    const none = splitRedirectTrailer("plain");
    try testing.expectEqualStrings("plain", none.body);
    try testing.expectEqualStrings("", none.location);
}

test "curlGet follows a same-origin hop and refuses a plaintext cross-origin one without contacting it" {
    const Stub = @import("loopback_stub.zig").Stub;
    var b: Stub = undefined;
    try b.init();
    defer b.deinit(testing.allocator);
    try b.respond(testing.allocator, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nSTOLEN", .{});
    try b.start();
    var a: Stub = undefined;
    try a.init();
    defer a.deinit(testing.allocator);
    try a.respond(testing.allocator, "HTTP/1.1 302 Found\r\nLocation: /update.json\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{});
    try a.respond(testing.allocator, "HTTP/1.1 302 Found\r\nLocation: http://localhost:{d}/asset\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{b.port});
    try a.start();

    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/latest", .{a.port});
    defer testing.allocator.free(url);
    var report: RefusalReport = .{};
    const got = curlGet(testing.allocator, url, .{ .max_time = "10", .https_only = false, .headers = &.{"Authorization: Bearer secret"} }, &report);
    if (got) |r| {
        testing.allocator.free(r.body);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.RedirectRefused, err);
    try testing.expectEqual(Reason.scheme, report.reason);
    try testing.expectEqualStrings("localhost", report.targetHost());

    a.deinit(testing.allocator);
    b.deinit(testing.allocator);
    // The same-origin hop was taken (two requests to A), the cross-origin one never.
    try testing.expectEqual(@as(u32, 2), a.hitCount());
    try testing.expectEqual(@as(u32, 0), b.hitCount());
}

test "curlGet returns the final body" {
    const Stub = @import("loopback_stub.zig").Stub;
    var a: Stub = undefined;
    try a.init();
    defer a.deinit(testing.allocator);
    try a.respond(testing.allocator, "HTTP/1.1 307 Temporary Redirect\r\nLocation: /v2\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{});
    try a.respond(testing.allocator, "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\n{{}}{{}}", .{});
    try a.start();
    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/v1", .{a.port});
    defer testing.allocator.free(url);
    const got = try curlGet(testing.allocator, url, .{ .max_time = "10", .https_only = false }, null);
    defer testing.allocator.free(got.body);
    try testing.expectEqualStrings("{}{}", got.body);
    try testing.expectEqual(@as(u16, 200), got.status);
}

test "curlGet sends a secret header from a 0600 config file, not argv, and removes the file" {
    const Stub = @import("loopback_stub.zig").Stub;
    var a: Stub = undefined;
    try a.init();
    defer a.deinit(testing.allocator);
    try a.respond(testing.allocator, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nBUNDLE", .{});
    try a.start();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/share/x.json", .{a.port});
    defer testing.allocator.free(url);
    const got = try curlGet(testing.allocator, url, .{
        .max_time = "10",
        .https_only = false,
        .secret_headers = &.{"Authorization: Bearer zh1.SECRET\"quoted"},
        .config_dir = dir,
    }, null);
    defer testing.allocator.free(got.body);
    try testing.expectEqualStrings("BUNDLE", got.body);
    a.deinit(testing.allocator);
    // The header arrived intact (quote escaping round-trips through curl's
    // config syntax) and the config file is gone.
    try testing.expect(std.mem.indexOf(u8, a.seenText(), "Authorization: Bearer zh1.SECRET\"quoted\r\n") != null);
    var it = tmp.dir.iterate();
    try testing.expect((try it.next(rt.io)) == null);
    // A header value curl's config syntax cannot carry is refused, not sent.
    try testing.expectError(error.CurlConfigValueUnescapable, curlGet(testing.allocator, url, .{
        .max_time = "10",
        .https_only = false,
        .secret_headers = &.{"Authorization: Bearer a\x01b"},
        .config_dir = dir,
    }, null));
}
