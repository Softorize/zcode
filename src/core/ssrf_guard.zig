const std = @import("std");
const private_net = @import("private_net.zig");

/// SSRF (Server-Side Request Forgery) guard for outbound HTTP tools.
/// Ported from claude-code-main/src/utils/hooks/ssrfGuard.ts and
/// tightened for zcode's WebFetch tool.
///
/// zcode already restricts outbound fetches to http/https and
/// blocks redirect-hop protocol escapes, but that's only half the
/// defense: an attacker-controlled prompt can still point the
/// model at a legitimate http:// URL whose IP lands in a cloud-
/// metadata range and exfiltrate credentials via the fetch body.
/// The usual suspects:
///
///   AWS IMDSv1/v2        http://169.254.169.254/latest/meta-data/...
///   AWS ECS task role    http://169.254.170.2/v2/credentials/...
///   Google Cloud         http://metadata.google.internal/... (→ 169.254.169.254)
///   Alibaba Cloud        http://100.100.100.200/latest/meta-data/...
///   Kubernetes API       private ranges (10.*, 172.16-31.*, 192.168.*)
///
/// Which address ranges count as what is not decided here: it comes
/// from `core/private_net.zig`, so this guard and the plaintext gate in
/// `core/egress.zig` read one table instead of two. What this module
/// adds is the SSRF policy on top of that classification.
///
/// 1. `isBlockedIpv4` / `isBlockedIpv6` — byte-level address checks for
///    literal IP URLs (the easy case).
/// 2. `hostnameIsBlocked` — classifies a host from its spelling alone:
///    every IP-literal form curl accepts, plus the metadata services'
///    names. It does not resolve other names; `egress.checkModelUrl`
///    does that for the model-chosen URLs. Read its own comment.
/// 3. `urlIsBlocked` — all-in-one entry point that extracts the
///    host from an http/https URL and classifies it. WebFetch calls
///    this before spawning curl.
///
/// Loopback (127.0.0.0/8, ::1) is INTENTIONALLY ALLOWED: local
/// dev policy servers are a primary WebFetch use case on
/// enterprise machines, and the reference makes the same
/// trade-off for the same reason.
pub const BlockOptions = struct {
    /// Allow RFC1918 IPv4 and IPv6 unique-local addresses while still
    /// blocking cloud metadata, link-local, CGNAT, unspecified, etc.
    /// This is only for explicitly configured local-provider endpoints
    /// such as Ollama running on another machine in the user's LAN.
    allow_private_networks: bool = false,
};

/// Which ranges are which lives in `core/private_net.zig`, so the
/// block list below and the plaintext gate in `core/egress.zig` cannot
/// drift apart. `blockedFromClass` is the whole mapping: this guard
/// blocks a destination when `private_net` says it is reserved, and also
/// when it is private and the caller has not opted into private
/// networking.
fn blockedFromClass(class: private_net.Class, options: BlockOptions) bool {
    return switch (class) {
        .loopback, .public => false,
        .blocked => true,
        .private => !options.allow_private_networks,
        // A name the resolver could not answer for is left to the
        // transport, which reports its own connection error; see
        // `hostnameIsBlockedWithOptions`.
        .unresolved => false,
    };
}

/// True when `a.b.c.d` is inside an RFC1918 private LAN range.
pub fn isPrivateIpv4(octets: [4]u8) bool {
    return private_net.classifyIpv4(octets) == .private;
}

/// True when `a.b.c.d` is inside any of the cloud-metadata or
/// private ranges we want to block. Takes the four octets as
/// a u8 array so callers can pass either a parsed IP or four
/// integers directly.
///
/// Blocked IPv4:
///   0.0.0.0/8         "this" network
///   10.0.0.0/8        private
///   100.64.0.0/10     CGNAT -- Alibaba metadata lives here (100.100.100.200)
///   169.254.0.0/16    link-local (AWS IMDS, GCP metadata, ECS task role)
///   172.16.0.0/12     private
///   192.168.0.0/16    private
pub fn isBlockedIpv4(octets: [4]u8) bool {
    return isBlockedIpv4WithOptions(octets, .{});
}

pub fn isBlockedIpv4WithOptions(octets: [4]u8, options: BlockOptions) bool {
    return blockedFromClass(private_net.classifyIpv4(octets), options);
}

pub fn isPrivateIpv6(bytes: [16]u8) bool {
    return private_net.classifyIpv6(bytes) == .private;
}

/// True when the IPv6 bytes fall in a blocked range. Accepts a
/// 16-byte address. Handles IPv4-mapped IPv6 (::ffff:a.b.c.d) by
/// delegating to isBlockedIpv4 so `::ffff:169.254.169.254` and
/// its hex form `::ffff:a9fe:a9fe` both get caught.
///
/// Blocked IPv6:
///   ::             unspecified
///   fc00::/7       unique local (fc00..fdff)
///   fe80::/10      link-local (fe80..febf)
///   ::ffff:<v4>    IPv4-mapped with blocked v4 target
pub fn isBlockedIpv6(bytes: [16]u8) bool {
    return isBlockedIpv6WithOptions(bytes, .{});
}

pub fn isBlockedIpv6WithOptions(bytes: [16]u8, options: BlockOptions) bool {
    return blockedFromClass(private_net.classifyIpv6(bytes), options);
}

/// Classify a parsed std.Io.net.IpAddress. Returns true for any of the
/// blocked v4/v6 ranges above. Used by `hostnameIsBlocked` after
/// DNS resolution and by the unit tests.
pub fn isBlockedAddress(addr: std.Io.net.IpAddress) bool {
    return isBlockedAddressWithOptions(addr, .{});
}

pub fn isBlockedAddressWithOptions(addr: std.Io.net.IpAddress, options: BlockOptions) bool {
    return blockedFromClass(private_net.classifyAddress(addr), options);
}

/// Classify `host` and return true when it falls in a blocked range.
///
/// What this decides WITHOUT a resolver, for every transport:
///   - an IP literal in any spelling curl connects to (dotted quad, the
///     `inet_aton` decimal/octal/hex/short forms, an IPv6 literal with a zone
///     id, and the v6 forms that embed a v4 address) -- see
///     `private_net.parseLiteral`;
///   - the cloud metadata services' well-known NAMES (`isMetadataName`),
///     which matter most exactly when a proxy does the resolving and no
///     address is ever seen here.
///
/// A NAME is not resolved here. Doing it for every caller would change what
/// each operator-configured endpoint is judged on, and would add a lookup to
/// the provider request path. The URLs that most need it -- the ones the
/// MODEL chooses (WebFetch, HttpRequest) -- are resolved, checked on every
/// address and pinned by `egress.checkModelUrl`; see there for the proxy
/// limit.
pub fn hostnameIsBlocked(allocator: std.mem.Allocator, host: []const u8) bool {
    return hostnameIsBlockedWithOptions(allocator, host, .{});
}

pub fn hostnameIsBlockedWithOptions(allocator: std.mem.Allocator, host: []const u8, options: BlockOptions) bool {
    _ = allocator;
    if (isMetadataName(host)) return true;
    const class = private_net.classifyLiteral(host) orelse return false;
    return blockedFromClass(class, options);
}

/// The cloud instance-metadata services' fixed NAMES. Each resolves to a
/// link-local metadata address on its own cloud, but a proxy -- or a resolver
/// we never ask -- does that resolution, so the name itself is refused.
/// Case-insensitive, a single trailing dot ignored (`metadata.google.internal.`
/// is the same host to DNS).
const metadata_names = [_][]const u8{
    "metadata.google.internal",
    "metadata.goog",
    "metadata",
    "instance-data",
    "instance-data.ec2.internal",
};

pub fn isMetadataName(host: []const u8) bool {
    var bare = host;
    if (bare.len > 1 and bare[bare.len - 1] == '.') bare = bare[0 .. bare.len - 1];
    for (metadata_names) |name| {
        if (std.ascii.eqlIgnoreCase(bare, name)) return true;
    }
    return false;
}

// There is deliberately no "is this host private" predicate here. The
// plaintext gate needs the ADDRESS it classified, not just a yes, so
// that the connection can be pinned to it; a bool-returning wrapper
// invites exactly the version of the check that throws that away. Ask
// `private_net.resolveTarget` or `private_net.classifyHost`.

/// All-in-one entry point for WebFetch and friends. Given an
/// http:// or https:// URL, extract the host and decide whether
/// the fetch should be blocked. Returns true for any URL whose
/// host resolves into the SSRF deny-list. Non-http(s) URLs return
/// false because the existing scheme whitelist in webFetch
/// handles them separately (don't double-report).
pub fn urlIsBlocked(allocator: std.mem.Allocator, url: []const u8) bool {
    return urlIsBlockedWithOptions(allocator, url, .{});
}

pub fn urlIsBlockedWithOptions(allocator: std.mem.Allocator, url: []const u8, options: BlockOptions) bool {
    const host = extractHost(url) orelse return false;
    if (host.len == 0) return false;
    return hostnameIsBlockedWithOptions(allocator, host, options);
}

/// Extract the host component from an http(s) or ws(s) URL. Accepts
/// either a bracketed IPv6 literal (`[::1]`) or a plain host/IPv4.
/// The result excludes port, path, query, and userinfo.
/// Returns null for anything that isn't clearly http(s)/ws(s) so
/// non-url strings can't accidentally trigger DNS probes.
pub fn extractHost(url: []const u8) ?[]const u8 {
    // Require an http(s) or ws(s) scheme. Case-insensitive so
    // "HTTP://..." still parses like curl would.
    const prefixes = [_][]const u8{ "http://", "https://", "ws://", "wss://" };
    var after: []const u8 = undefined;
    var matched = false;
    for (prefixes) |prefix| {
        if (url.len >= prefix.len and std.ascii.eqlIgnoreCase(url[0..prefix.len], prefix)) {
            after = url[prefix.len..];
            matched = true;
            break;
        }
    }
    if (!matched) return null;

    // Strip userinfo (user:pass@host) if present. The @ can only
    // appear inside the authority section, before the first '/'.
    const authority_end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
    var authority = after[0..authority_end];
    if (std.mem.indexOfScalar(u8, authority, '@')) |at| {
        authority = authority[at + 1 ..];
    }
    if (authority.len == 0) return null;

    // Bracketed IPv6 literal: [::1] or [2001:db8::1]:8080
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        if (close <= 1) return null;
        return authority[1..close];
    }

    // Plain host[:port]
    const colon = std.mem.indexOfScalar(u8, authority, ':');
    if (colon) |c| return authority[0..c];
    return authority;
}

// ── Tests ─────────────────────────────────────────────────────────

const testing = std.testing;

test "isBlockedIpv4 loopback is allowed" {
    try testing.expect(!isBlockedIpv4(.{ 127, 0, 0, 1 }));
    try testing.expect(!isBlockedIpv4(.{ 127, 255, 255, 254 }));
}

test "isBlockedIpv4 AWS IMDS is blocked" {
    try testing.expect(isBlockedIpv4(.{ 169, 254, 169, 254 }));
    // ECS task role endpoint
    try testing.expect(isBlockedIpv4(.{ 169, 254, 170, 2 }));
}

test "isBlockedIpv4 Alibaba Cloud metadata is blocked" {
    try testing.expect(isBlockedIpv4(.{ 100, 100, 100, 200 }));
    // Boundary of CGNAT range
    try testing.expect(isBlockedIpv4(.{ 100, 64, 0, 0 }));
    try testing.expect(isBlockedIpv4(.{ 100, 127, 255, 255 }));
    // Just outside CGNAT
    try testing.expect(!isBlockedIpv4(.{ 100, 63, 255, 255 }));
    try testing.expect(!isBlockedIpv4(.{ 100, 128, 0, 0 }));
}

test "isBlockedIpv4 private ranges are blocked" {
    try testing.expect(isBlockedIpv4(.{ 10, 0, 0, 1 }));
    try testing.expect(isBlockedIpv4(.{ 172, 16, 0, 1 }));
    try testing.expect(isBlockedIpv4(.{ 172, 31, 255, 254 }));
    try testing.expect(isBlockedIpv4(.{ 192, 168, 1, 1 }));
    // Just outside 172.16/12
    try testing.expect(!isBlockedIpv4(.{ 172, 15, 0, 0 }));
    try testing.expect(!isBlockedIpv4(.{ 172, 32, 0, 0 }));
}

test "isBlockedIpv4 public addresses pass through" {
    try testing.expect(!isBlockedIpv4(.{ 1, 1, 1, 1 }));
    try testing.expect(!isBlockedIpv4(.{ 8, 8, 8, 8 }));
    try testing.expect(!isBlockedIpv4(.{ 140, 82, 121, 4 })); // GitHub
}

test "isBlockedIpv4 0.0.0.0/8 is blocked" {
    try testing.expect(isBlockedIpv4(.{ 0, 0, 0, 0 }));
    try testing.expect(isBlockedIpv4(.{ 0, 255, 255, 255 }));
}

test "isBlockedIpv6 ::1 loopback is allowed" {
    const loopback = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    try testing.expect(!isBlockedIpv6(loopback));
}

test "isBlockedIpv6 unspecified :: is blocked" {
    const unspecified: [16]u8 = @splat(0);
    try testing.expect(isBlockedIpv6(unspecified));
}

test "isBlockedIpv6 fc00::/7 unique-local is blocked" {
    var bytes: [16]u8 = @splat(0);
    bytes[0] = 0xfc;
    try testing.expect(isBlockedIpv6(bytes));
    bytes[0] = 0xfd;
    try testing.expect(isBlockedIpv6(bytes));
    // Just outside
    bytes[0] = 0xfb;
    try testing.expect(!isBlockedIpv6(bytes));
    bytes[0] = 0xfe;
    bytes[1] = 0;
    try testing.expect(!isBlockedIpv6(bytes));
}

test "isBlockedIpv6 fe80::/10 link-local is blocked" {
    var bytes: [16]u8 = @splat(0);
    bytes[0] = 0xfe;
    bytes[1] = 0x80;
    try testing.expect(isBlockedIpv6(bytes));
    bytes[1] = 0xbf;
    try testing.expect(isBlockedIpv6(bytes));
    bytes[1] = 0xc0; // outside /10
    try testing.expect(!isBlockedIpv6(bytes));
}

test "isBlockedIpv6 v4-mapped forwards to v4 check" {
    // ::ffff:169.254.169.254 -> mapped AWS IMDS -> blocked
    var mapped = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 169, 254, 169, 254 };
    try testing.expect(isBlockedIpv6(mapped));
    // ::ffff:127.0.0.1 -> mapped loopback -> allowed
    mapped[12] = 127;
    mapped[13] = 0;
    mapped[14] = 0;
    mapped[15] = 1;
    try testing.expect(!isBlockedIpv6(mapped));
    // ::ffff:8.8.8.8 -> public -> allowed
    mapped[12] = 8;
    mapped[13] = 8;
    mapped[14] = 8;
    mapped[15] = 8;
    try testing.expect(!isBlockedIpv6(mapped));
}

test "extractHost from http URL" {
    try testing.expectEqualStrings("example.com", extractHost("http://example.com/path?q=1").?);
    try testing.expectEqualStrings("example.com", extractHost("HTTPS://example.com").?);
    try testing.expectEqualStrings("169.254.169.254", extractHost("http://169.254.169.254/latest/meta-data/").?);
}

test "extractHost strips userinfo" {
    try testing.expectEqualStrings("example.com", extractHost("http://user:pass@example.com/").?);
}

test "extractHost strips port" {
    try testing.expectEqualStrings("example.com", extractHost("http://example.com:8080/path").?);
}

test "extractHost handles bracketed IPv6 literals" {
    try testing.expectEqualStrings("::1", extractHost("http://[::1]:8080/").?);
    try testing.expectEqualStrings("2001:db8::1", extractHost("https://[2001:db8::1]/path").?);
}

test "extractHost returns null for non-http URLs" {
    try testing.expect(extractHost("file:///etc/passwd") == null);
    try testing.expect(extractHost("ftp://example.com/") == null);
    try testing.expect(extractHost("gopher://example.com/") == null);
    try testing.expect(extractHost("not a url at all") == null);
}

test "urlIsBlocked flags IP-literal AWS IMDS URL" {
    try testing.expect(urlIsBlocked(testing.allocator, "http://169.254.169.254/latest/meta-data/iam/security-credentials/"));
}

test "urlIsBlocked flags Alibaba metadata URL" {
    try testing.expect(urlIsBlocked(testing.allocator, "http://100.100.100.200/latest/meta-data/"));
}

test "urlIsBlocked flags ECS task role URL" {
    try testing.expect(urlIsBlocked(testing.allocator, "http://169.254.170.2/v2/credentials/role"));
}

test "urlIsBlocked allows loopback dev servers" {
    try testing.expect(!urlIsBlocked(testing.allocator, "http://127.0.0.1:8080/health"));
    try testing.expect(!urlIsBlocked(testing.allocator, "http://[::1]:8080/"));
}

test "urlIsBlocked flags private IP literals" {
    try testing.expect(urlIsBlocked(testing.allocator, "http://10.0.0.1/"));
    try testing.expect(urlIsBlocked(testing.allocator, "http://192.168.1.1/"));
    try testing.expect(urlIsBlocked(testing.allocator, "http://172.16.0.1/"));
}

test "urlIsBlockedWithOptions allows private LAN but not metadata" {
    const options: BlockOptions = .{ .allow_private_networks = true };
    try testing.expect(!urlIsBlockedWithOptions(testing.allocator, "http://10.0.0.1:11434/", options));
    try testing.expect(!urlIsBlockedWithOptions(testing.allocator, "http://172.16.0.1:11434/", options));
    try testing.expect(!urlIsBlockedWithOptions(testing.allocator, "http://192.168.1.124:11434/", options));
    try testing.expect(urlIsBlockedWithOptions(testing.allocator, "http://169.254.169.254/latest/meta-data/", options));
}

test "EXEC-07: every numeric spelling and embedded form of a blocked address is blocked" {
    const urls = [_][]const u8{
        "https://3232235777/x", // 192.168.1.1 decimal
        "https://0300.0250.1.1/x", // octal
        "https://0xc0a80101/x", // hex
        "https://192.168.257/x", // short form
        "https://0xa9fea9fe/latest/meta-data/", // 169.254.169.254
        "https://0251.0376.0251.0376/latest/meta-data/",
        "https://0/x", // 0.0.0.0
        "https://[fe80::1%25en0]/x", // zone id
        "https://[fd00:ec2::254%25en0]/latest/meta-data/",
        "https://[64:ff9b::c0a8:101]/x", // NAT64
        "https://[::192.168.1.1]/x", // IPv4-compatible
        "https://[2002:a9fe:a9fe::1]/x", // 6to4
        "https://169.254.169.254./x",
        "https://metadata.google.internal/computeMetadata/v1/",
        "https://METADATA.google.internal./computeMetadata/v1/",
        "https://instance-data/latest/meta-data/",
        "https://metadata.goog/",
    };
    for (urls) |url| {
        if (!urlIsBlocked(testing.allocator, url)) {
            std.debug.print("not blocked: {s}\n", .{url});
            return error.TestUnexpectedResult;
        }
    }
    // Public hosts and loopback still pass.
    try testing.expect(!urlIsBlocked(testing.allocator, "https://example.com/x"));
    try testing.expect(!urlIsBlocked(testing.allocator, "https://134744072/x")); // 8.8.8.8
    try testing.expect(!urlIsBlocked(testing.allocator, "http://2130706433:8080/")); // 127.0.0.1
    try testing.expect(!urlIsBlocked(testing.allocator, "https://metadata.example.com/"));
}

test "urlIsBlocked returns false for non-http URLs" {
    // Other schemes are caller's problem -- WebFetch already
    // blocks them via the scheme whitelist. We return false so
    // we don't double-report and confuse the error message.
    try testing.expect(!urlIsBlocked(testing.allocator, "file:///etc/passwd"));
}
