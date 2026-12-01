//! Where an outbound host actually lives: loopback, a private LAN, the
//! public internet, or a range that must never be a provider endpoint.
//!
//! This is the one place in the tree that answers "is this host on the
//! user's own machine or their own network?", and it answers it from the
//! RESOLVED ADDRESS, never from the spelling of the host. That distinction
//! is the whole point. A string test is trivially defeated:
//!
//!   http://192.168.1.50@attacker.example   authority is attacker.example
//!   http://localhost.attacker.example      a public A record
//!   http://my-nas.local                    may resolve anywhere at all
//!   http://0x7f.1 / http://2130706433      forms libc accepts and our
//!                                          IP-literal parser does not
//!
//! so every decision below comes from either an IP literal we parsed
//! ourselves or from `getaddrinfo` -- the same resolver curl will use for
//! the connection -- and when a name resolves to several addresses, the
//! WORST one decides. A name with one private and one public record is
//! public.
//!
//! Callers:
//!   * `core/egress.zig` gates plaintext http:// / ws:// on this. An
//!     operator who points an `openai-compatible` base URL at
//!     http://vllm.local:8080/v1 gets through; http://api.example.com
//!     does not, and neither does a `.local` name that resolves onto the
//!     public internet.
//!   * `core/ssrf_guard.zig` maps the same classification onto its
//!     block list, so there is a single table of ranges rather than two
//!     that drift.
//!
//! A host often resolves to SEVERAL addresses, and on a home or office
//! network with IPv6 that routinely means a private address and a
//! globally routable one for the same machine: one RFC1918 A record plus
//! several AAAA records out of the prefix the ISP delegated is the
//! ordinary shape, not an unusual one. Refusing such a host would refuse
//! the ordinary case; allowing it on the strength of the private record
//! while curl picks whichever address it likes would authorise a
//! connection we never classified. So `resolveTarget` does both: it
//! picks the most local address the host has and reports it, and the
//! transport pins the connection to exactly that address (curl
//! `--resolve`). The authorisation and the connection are then about the
//! same address, and nothing is left to Happy Eyeballs.
//!
//! A host with any refused address (a metadata endpoint) is refused
//! outright, private records or not.
//!
//! Pinning also narrows DNS rebinding on this path: the address checked
//! is the address connected to, within one process. A record that
//! changes between two separate requests is still a different request.

const std = @import("std");
const builtin = @import("builtin");

pub const Class = enum {
    /// 127.0.0.0/8, ::1 -- this machine.
    loopback,
    /// A private LAN the operator controls: RFC1918, IPv6 unique-local
    /// (fc00::/7) and IPv6 link-local (fe80::/10).
    private,
    /// Routable on the internet.
    public,
    /// A range no provider endpoint may be: the cloud metadata services
    /// and the unusable/special ranges they hide in. Refused even when
    /// private networking is opted into.
    blocked,
    /// Not an IP literal and the system resolver returned nothing. Fails
    /// closed everywhere: an unknown address is not a private one.
    unresolved,

    /// True when plaintext http:// / ws:// may be spoken to a host of
    /// this class. Loopback never leaves the machine; a private LAN is a
    /// deliberate operator choice (see `egress.Policy`). Everything else
    /// would put an Authorization header and the prompt body on a wire
    /// someone else can read.
    pub fn allowsPlaintext(self: Class) bool {
        return switch (self) {
            .loopback, .private => true,
            .public, .blocked, .unresolved => false,
        };
    }

    /// A short phrase for an error or `zcode doctor` line.
    pub fn describe(self: Class) []const u8 {
        return switch (self) {
            .loopback => "loopback (this machine)",
            .private => "a private network address",
            .public => "a public internet address",
            .blocked => "a reserved/cloud-metadata address",
            .unresolved => "a name that does not resolve",
        };
    }
};

/// Order on "how bad": a host is only as trustworthy as its worst address.
fn severity(class: Class) u8 {
    return switch (class) {
        .loopback => 0,
        .private => 1,
        .public => 2,
        .unresolved => 3,
        .blocked => 4,
    };
}

fn worse(a: Class, b: Class) Class {
    return if (severity(b) > severity(a)) b else a;
}

/// AWS's IPv6 instance metadata endpoint, `fd00:ec2::254`. It sits inside
/// fc00::/7, so without naming it the unique-local range would hand out
/// the one address the whole metadata block exists to refuse.
const aws_imds_ipv6 = [16]u8{ 0xfd, 0x00, 0x0e, 0xc2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0x54 };

pub fn classifyIpv4(octets: [4]u8) Class {
    const a = octets[0];
    const b = octets[1];

    // 127.0.0.0/8 -- loopback.
    if (a == 127) return .loopback;

    // 0.0.0.0/8 -- "this network"; 0.0.0.0 reaches a local listener.
    if (a == 0) return .blocked;
    // 169.254.0.0/16 -- IPv4 link-local. This is where AWS IMDS
    // (169.254.169.254), the ECS task-role endpoint (169.254.170.2) and
    // GCP's metadata name live, so the range stays refused even though
    // "link-local" is otherwise a LAN concept. An mDNS host on a real
    // network gets its address from DHCP and lands in RFC1918.
    if (a == 169 and b == 254) return .blocked;
    // 100.64.0.0/10 -- CGNAT, which is also where Alibaba Cloud's
    // metadata service (100.100.100.200) lives.
    if (a == 100 and b >= 64 and b <= 127) return .blocked;

    // RFC1918.
    if (a == 10) return .private;
    if (a == 172 and b >= 16 and b <= 31) return .private;
    if (a == 192 and b == 168) return .private;

    return .public;
}

pub fn classifyIpv6(bytes: [16]u8) Class {
    const loopback = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    if (std.mem.eql(u8, &bytes, &loopback)) return .loopback;

    const all_zero: [16]u8 = @splat(0);
    if (std.mem.eql(u8, &bytes, &all_zero)) return .blocked;

    // IPv4-mapped (::ffff:a.b.c.d, and its hex spelling ::ffff:a9fe:a9fe)
    // is the v4 address wearing a hat.
    const mapped_prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (std.mem.eql(u8, bytes[0..12], &mapped_prefix)) {
        return classifyIpv4(.{ bytes[12], bytes[13], bytes[14], bytes[15] });
    }

    if (std.mem.eql(u8, &bytes, &aws_imds_ipv6)) return .blocked;

    // fc00::/7 -- unique local.
    if (bytes[0] == 0xfc or bytes[0] == 0xfd) return .private;
    // fe80::/10 -- link-local. Unlike IPv4's 169.254/16 no metadata
    // service lives here, and it is unroutable off the link by
    // definition.
    if (bytes[0] == 0xfe and bytes[1] >= 0x80 and bytes[1] <= 0xbf) return .private;

    return .public;
}

pub fn classifyAddress(addr: std.Io.net.IpAddress) Class {
    return switch (addr) {
        .ip4 => |ip4| classifyIpv4(ip4.bytes),
        .ip6 => |ip6| classifyIpv6(ip6.bytes),
    };
}

/// Classify `host` when -- and only when -- it is an IP literal we can
/// parse. Returns null for anything that needs the resolver, so a caller
/// that must not touch the network can tell the two apart.
///
/// A single trailing dot is accepted on a literal: `192.168.1.50.` is the
/// root-anchored spelling of the same address, and libc resolves it to
/// exactly that, so refusing it here would only disagree with the
/// connection we are about to make.
pub fn classifyLiteral(host: []const u8) ?Class {
    const bare = stripTrailingDot(host);
    if (bare.len == 0) return null;
    if (std.Io.net.IpAddress.parse(bare, 0)) |addr| {
        return classifyAddress(addr);
    } else |_| {}
    return null;
}

/// True for the one host NAME whose meaning does not come from the
/// resolver: RFC 6761 reserves `localhost` (and its root-anchored
/// spelling) for loopback, so a caller that must not trust a lookup can
/// still accept it. Every other name needs `resolveTarget`.
pub fn isLocalhostName(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(stripTrailingDot(host), "localhost");
}

fn stripTrailingDot(host: []const u8) []const u8 {
    if (host.len > 1 and host[host.len - 1] == '.') return host[0 .. host.len - 1];
    return host;
}

/// The longest host `resolveTarget` will even attempt. Matches the DNS
/// limit; anything longer cannot be a name and is not an address.
pub const max_host_len = 253;

/// Enough for the longest textual address this module writes: an IPv6
/// address in full uncompressed form, `ffff:` seven times plus `ffff`,
/// is 39 bytes.
pub const max_address_text = 40;

/// Where a host lives, and -- when it is a name that resolves onto the
/// user's own machine or network -- which of its addresses the
/// connection must use.
pub const Target = struct {
    class: Class,
    address_buf: [max_address_text]u8 = @splat(0),
    address_len: u8 = 0,

    /// The address to pin the connection to, or null when there is
    /// nothing to pin: the host was already an IP literal (curl will
    /// connect to it and nothing else), or plaintext is not permitted
    /// here at all.
    pub fn pinnedAddress(self: *const Target) ?[]const u8 {
        if (self.address_len == 0) return null;
        return self.address_buf[0..self.address_len];
    }
};

/// Decide where `host` really is. IP literals are answered without
/// touching the network; every other host goes through the system
/// resolver, which is how an mDNS `.local` name on the user's own
/// network is told apart from a public A record that merely looks local.
///
/// The system resolver is used deliberately: it is the same one curl
/// will use, and on macOS and Linux it is the only thing that resolves
/// `.local` at all (`std.Io.net.IpAddress.resolve` parses literals and
/// issues no query, whatever its name suggests).
pub fn resolveTarget(host: []const u8) Target {
    if (host.len == 0) return .{ .class = .unresolved };
    if (classifyLiteral(host)) |class| return .{ .class = class };

    const resolved = resolveByName(host);
    if (resolved.class != .unresolved) return resolved;

    // The resolver could not answer. `localhost` is the one name whose
    // meaning does not depend on it -- RFC 6761 reserves it for loopback
    // whatever the resolver says -- and calling it unresolved would
    // refuse plaintext to the most common local endpoint there is. Every
    // other name stays unresolved, which fails closed.
    if (isLocalhostName(host)) return .{ .class = .loopback };
    return .{ .class = .unresolved };
}

/// The class of the address a connection to `host` would actually use.
pub fn classifyHost(host: []const u8) Class {
    return resolveTarget(host).class;
}

/// True when plaintext http:// may be spoken to `host`, judged on the
/// address a connection to it would use.
pub fn plaintextAllowed(host: []const u8) bool {
    return classifyHost(host).allowsPlaintext();
}

/// How much we would rather connect to one permitted address than
/// another. Loopback before LAN, IPv4 before IPv6 (the LAN endpoints
/// this exists for -- vLLM, llama.cpp, LM Studio, Ollama -- bind v4 by
/// default), and IPv6 link-local last because reaching it needs a scope
/// id this module does not carry.
fn preference(class: Class, is_ipv6: bool, link_local: bool) u8 {
    if (class == .loopback) return if (is_ipv6) 1 else 0;
    if (class == .private) {
        if (!is_ipv6) return 2;
        return if (link_local) 4 else 3;
    }
    return 255;
}

fn resolveByName(host: []const u8) Target {
    if (!builtin.link_libc) return .{ .class = .unresolved };
    if (host.len > max_host_len) return .{ .class = .unresolved };
    if (std.mem.indexOfScalar(u8, host, 0) != null) return .{ .class = .unresolved };

    var name_buf: [max_host_len + 1]u8 = undefined;
    @memcpy(name_buf[0..host.len], host);
    name_buf[host.len] = 0;

    const hints: std.c.addrinfo = .{
        .flags = .{},
        .family = std.c.AF.UNSPEC,
        .socktype = std.c.SOCK.STREAM,
        .protocol = 0,
        .addrlen = 0,
        .canonname = null,
        .addr = null,
        .next = null,
    };

    var res: ?*std.c.addrinfo = null;
    const rc = std.c.getaddrinfo(name_buf[0..host.len :0].ptr, null, &hints, &res);
    if (@backingInt(rc) != 0) return .{ .class = .unresolved };
    defer if (res) |list| std.c.freeaddrinfo(list);

    var best = Target{ .class = .unresolved };
    var best_pref: u8 = 255;
    var worst_seen: ?Class = null;

    var it: ?*std.c.addrinfo = res;
    while (it) |node| : (it = node.next) {
        const resolved = readSockaddr(node) orelse continue;
        worst_seen = if (worst_seen) |prev| worse(prev, resolved.class) else resolved.class;

        const pref = preference(resolved.class, resolved.is_ipv6, resolved.link_local);
        if (pref < best_pref) {
            best_pref = pref;
            best = .{ .class = resolved.class, .address_buf = resolved.text, .address_len = resolved.text_len };
        }
    }

    const worst = worst_seen orelse return .{ .class = .unresolved };
    // One refused address condemns the host: a name that answers with a
    // metadata endpoint is not a LAN endpoint that happens to have an
    // extra record.
    if (worst == .blocked) return .{ .class = .blocked };
    if (best_pref == 255) return .{ .class = worst };
    return best;
}

const ResolvedAddress = struct {
    class: Class,
    is_ipv6: bool,
    link_local: bool,
    text: [max_address_text]u8,
    text_len: u8,
};

fn readSockaddr(node: *const std.c.addrinfo) ?ResolvedAddress {
    const sa = node.addr orelse return null;
    var out = ResolvedAddress{
        .class = .unresolved,
        .is_ipv6 = false,
        .link_local = false,
        .text = @splat(0),
        .text_len = 0,
    };
    if (node.family == std.c.AF.INET) {
        if (node.addrlen < @sizeOf(std.c.sockaddr.in)) return null;
        const in: *const std.c.sockaddr.in = @ptrCast(@alignCast(sa));
        // `addr` holds the address in network byte order, which is
        // already the octets a.b.c.d in order.
        const octets: [4]u8 = @bitCast(in.addr);
        out.class = classifyIpv4(octets);
        const text = std.fmt.bufPrint(&out.text, "{d}.{d}.{d}.{d}", .{
            octets[0], octets[1], octets[2], octets[3],
        }) catch return null;
        out.text_len = @intCast(text.len);
        return out;
    }
    if (node.family == std.c.AF.INET6) {
        if (node.addrlen < @sizeOf(std.c.sockaddr.in6)) return null;
        const in6: *const std.c.sockaddr.in6 = @ptrCast(@alignCast(sa));
        const bytes = in6.addr;
        out.class = classifyIpv6(bytes);
        out.is_ipv6 = true;
        out.link_local = bytes[0] == 0xfe and bytes[1] >= 0x80 and bytes[1] <= 0xbf;
        out.text_len = @intCast(writeIpv6(&out.text, bytes).len);
        return out;
    }
    return null;
}

/// Write `bytes` as eight uncompressed hex groups. Uncompressed rather
/// than canonical on purpose: it is unambiguous, needs no zero-run
/// bookkeeping, and every consumer here is curl's `--resolve`, which
/// takes either form.
fn writeIpv6(buf: *[max_address_text]u8, bytes: [16]u8) []const u8 {
    var w: usize = 0;
    var group: usize = 0;
    while (group < 8) : (group += 1) {
        if (group > 0) {
            buf[w] = ':';
            w += 1;
        }
        const value = (@as(u16, bytes[group * 2]) << 8) | bytes[group * 2 + 1];
        const written = std.fmt.bufPrint(buf[w..], "{x}", .{value}) catch return buf[0..w];
        w += written.len;
    }
    return buf[0..w];
}

// --- Tests ------------------------------------------------------------
//
// The literal tests are the security-relevant ones: they pin which
// spellings this module will and will not accept as private, including
// every form that has historically been used to walk past a host-string
// check. The resolver-backed cases are covered through `egress.zig`,
// which is where the decision is actually made.

const testing = std.testing;

test "classifyIpv4 separates loopback, private, public and refused ranges" {
    try testing.expectEqual(Class.loopback, classifyIpv4(.{ 127, 0, 0, 1 }));
    try testing.expectEqual(Class.loopback, classifyIpv4(.{ 127, 255, 255, 254 }));

    try testing.expectEqual(Class.private, classifyIpv4(.{ 10, 0, 0, 1 }));
    try testing.expectEqual(Class.private, classifyIpv4(.{ 172, 16, 0, 1 }));
    try testing.expectEqual(Class.private, classifyIpv4(.{ 172, 31, 255, 254 }));
    try testing.expectEqual(Class.private, classifyIpv4(.{ 192, 168, 1, 50 }));

    // Just outside 172.16/12 is public, not private.
    try testing.expectEqual(Class.public, classifyIpv4(.{ 172, 15, 255, 255 }));
    try testing.expectEqual(Class.public, classifyIpv4(.{ 172, 32, 0, 0 }));
    try testing.expectEqual(Class.public, classifyIpv4(.{ 8, 8, 8, 8 }));
    try testing.expectEqual(Class.public, classifyIpv4(.{ 140, 82, 121, 4 }));
    // 192.169/16 is NOT private -- only 192.168/16 is.
    try testing.expectEqual(Class.public, classifyIpv4(.{ 192, 169, 1, 50 }));
}

test "classifyIpv4 refuses the cloud metadata ranges even though they look local" {
    // AWS IMDS, the ECS task-role endpoint and the rest of IPv4
    // link-local.
    try testing.expectEqual(Class.blocked, classifyIpv4(.{ 169, 254, 169, 254 }));
    try testing.expectEqual(Class.blocked, classifyIpv4(.{ 169, 254, 170, 2 }));
    try testing.expectEqual(Class.blocked, classifyIpv4(.{ 169, 254, 0, 1 }));
    // Alibaba Cloud metadata, inside CGNAT.
    try testing.expectEqual(Class.blocked, classifyIpv4(.{ 100, 100, 100, 200 }));
    try testing.expectEqual(Class.blocked, classifyIpv4(.{ 100, 64, 0, 0 }));
    try testing.expectEqual(Class.blocked, classifyIpv4(.{ 100, 127, 255, 255 }));
    try testing.expectEqual(Class.public, classifyIpv4(.{ 100, 63, 255, 255 }));
    try testing.expectEqual(Class.public, classifyIpv4(.{ 100, 128, 0, 0 }));
    // 0.0.0.0/8.
    try testing.expectEqual(Class.blocked, classifyIpv4(.{ 0, 0, 0, 0 }));
    try testing.expectEqual(Class.blocked, classifyIpv4(.{ 0, 1, 2, 3 }));
}

test "classifyIpv6 separates loopback, unique-local, link-local and public" {
    var bytes: [16]u8 = @splat(0);
    bytes[15] = 1;
    try testing.expectEqual(Class.loopback, classifyIpv6(bytes));

    bytes = @splat(0);
    try testing.expectEqual(Class.blocked, classifyIpv6(bytes));

    bytes[0] = 0xfc;
    try testing.expectEqual(Class.private, classifyIpv6(bytes));
    bytes[0] = 0xfd;
    try testing.expectEqual(Class.private, classifyIpv6(bytes));
    bytes[0] = 0xfb;
    try testing.expectEqual(Class.public, classifyIpv6(bytes));

    bytes = @splat(0);
    bytes[0] = 0xfe;
    bytes[1] = 0x80;
    try testing.expectEqual(Class.private, classifyIpv6(bytes));
    bytes[1] = 0xbf;
    try testing.expectEqual(Class.private, classifyIpv6(bytes));
    bytes[1] = 0xc0; // outside fe80::/10
    try testing.expectEqual(Class.public, classifyIpv6(bytes));
}

test "classifyIpv6 refuses the AWS IPv6 metadata address inside unique-local" {
    try testing.expectEqual(Class.blocked, classifyIpv6(aws_imds_ipv6));
    // The address next door in the same /64 is an ordinary ULA.
    var neighbour = aws_imds_ipv6;
    neighbour[15] = 0x55;
    try testing.expectEqual(Class.private, classifyIpv6(neighbour));
}

test "classifyIpv6 follows an IPv4-mapped address to its v4 class" {
    var mapped = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 192, 168, 1, 50 };
    try testing.expectEqual(Class.private, classifyIpv6(mapped));
    mapped[12] = 127;
    mapped[13] = 0;
    mapped[14] = 0;
    mapped[15] = 1;
    try testing.expectEqual(Class.loopback, classifyIpv6(mapped));
    // ::ffff:169.254.169.254 -- mapped AWS IMDS stays refused.
    mapped[12] = 169;
    mapped[13] = 254;
    mapped[14] = 169;
    mapped[15] = 254;
    try testing.expectEqual(Class.blocked, classifyIpv6(mapped));
    mapped[12] = 8;
    mapped[13] = 8;
    mapped[14] = 8;
    mapped[15] = 8;
    try testing.expectEqual(Class.public, classifyIpv6(mapped));
}

test "classifyLiteral accepts the canonical spellings" {
    try testing.expectEqual(Class.private, classifyLiteral("192.168.1.50").?);
    try testing.expectEqual(Class.loopback, classifyLiteral("127.0.0.1").?);
    try testing.expectEqual(Class.loopback, classifyLiteral("::1").?);
    try testing.expectEqual(Class.private, classifyLiteral("fd12:3456::1").?);
    try testing.expectEqual(Class.private, classifyLiteral("::ffff:192.168.1.50").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("169.254.169.254").?);
    try testing.expectEqual(Class.public, classifyLiteral("8.8.8.8").?);
}

test "classifyLiteral accepts a root-anchored literal, matching what libc resolves" {
    try testing.expectEqual(Class.private, classifyLiteral("192.168.1.50.").?);
    try testing.expectEqual(Class.loopback, classifyLiteral("127.0.0.1.").?);
}

test "classifyLiteral declines the non-canonical IPv4 forms libc would accept" {
    // Forms that `inet_aton`-style parsers expand but ours does not:
    // 0x7f.1 and 2130706433 are both 127.0.0.1 to libc, and
    // 3232235826 is 192.168.1.50. They are NOT reported as loopback or
    // private here -- they are reported as "not a literal", which sends
    // them to the resolver, where libc expands them and we classify
    // whatever address comes back. Either way the answer comes from an
    // address, never from the spelling.
    try testing.expect(classifyLiteral("0x7f.1") == null);
    try testing.expect(classifyLiteral("0177.0.0.1") == null);
    try testing.expect(classifyLiteral("2130706433") == null);
    try testing.expect(classifyLiteral("3232235826") == null);
    try testing.expect(classifyLiteral("192.168.1") == null);
}

test "classifyLiteral declines host NAMES that merely look like addresses" {
    // The classic string-check bypasses. None of these is a literal, so
    // none of them can be classified without resolving.
    try testing.expect(classifyLiteral("192.168.1.50.evil.example") == null);
    try testing.expect(classifyLiteral("127.0.0.1.evil.example") == null);
    try testing.expect(classifyLiteral("localhost.evil.example") == null);
    try testing.expect(classifyLiteral("vllm.local") == null);
    try testing.expect(classifyLiteral("") == null);
}

test "worse picks the least trustworthy class" {
    try testing.expectEqual(Class.public, worse(.private, .public));
    try testing.expectEqual(Class.public, worse(.public, .loopback));
    try testing.expectEqual(Class.blocked, worse(.public, .blocked));
    try testing.expectEqual(Class.unresolved, worse(.private, .unresolved));
    try testing.expectEqual(Class.blocked, worse(.unresolved, .blocked));
    try testing.expectEqual(Class.private, worse(.loopback, .private));
}

test "allowsPlaintext only covers loopback and private" {
    try testing.expect(Class.loopback.allowsPlaintext());
    try testing.expect(Class.private.allowsPlaintext());
    try testing.expect(!Class.public.allowsPlaintext());
    try testing.expect(!Class.blocked.allowsPlaintext());
    try testing.expect(!Class.unresolved.allowsPlaintext());
}

test "classifyHost resolves localhost to loopback" {
    try testing.expectEqual(Class.loopback, classifyHost("localhost"));
    try testing.expectEqual(Class.loopback, classifyHost("localhost."));
    try testing.expectEqual(Class.loopback, classifyHost("LOCALHOST"));
}

test "classifyHost refuses a name that cannot resolve" {
    // A name under .invalid is guaranteed by RFC 2606 never to resolve,
    // so this is stable offline and on any network.
    try testing.expectEqual(Class.unresolved, classifyHost("no-such-host.invalid"));
    try testing.expect(!plaintextAllowed("no-such-host.invalid"));
}

test "classifyHost answers IP literals without the resolver" {
    try testing.expectEqual(Class.private, classifyHost("192.168.1.50"));
    try testing.expectEqual(Class.blocked, classifyHost("169.254.169.254"));
    try testing.expectEqual(Class.public, classifyHost("8.8.8.8"));
}

test "an IP literal target carries no pin -- there is nothing to redirect" {
    const target = resolveTarget("192.168.1.50");
    try testing.expectEqual(Class.private, target.class);
    try testing.expect(target.pinnedAddress() == null);
}

test "localhost resolves to a loopback address and pins it" {
    const target = resolveTarget("localhost");
    try testing.expectEqual(Class.loopback, target.class);
    // The resolver answers for localhost on any sane machine, so a pin
    // is expected; if a host's resolver is broken the RFC 6761 fallback
    // still classifies it loopback with no pin, and both are correct.
    if (target.pinnedAddress()) |addr| {
        try testing.expect(std.mem.eql(u8, addr, "127.0.0.1") or
            std.mem.eql(u8, addr, "0:0:0:0:0:0:0:1"));
    }
}

test "preference puts loopback before LAN and IPv4 before IPv6" {
    try testing.expect(preference(.loopback, false, false) < preference(.loopback, true, false));
    try testing.expect(preference(.loopback, true, false) < preference(.private, false, false));
    try testing.expect(preference(.private, false, false) < preference(.private, true, false));
    // Link-local last among the permitted classes.
    try testing.expect(preference(.private, true, false) < preference(.private, true, true));
    // Nothing public or refused is ever preferred.
    try testing.expectEqual(@as(u8, 255), preference(.public, false, false));
    try testing.expectEqual(@as(u8, 255), preference(.blocked, false, false));
}

test "writeIpv6 writes eight uncompressed groups" {
    var buf: [max_address_text]u8 = @splat(0);
    var bytes: [16]u8 = @splat(0);
    bytes[15] = 1;
    try testing.expectEqualStrings("0:0:0:0:0:0:0:1", writeIpv6(&buf, bytes));

    bytes = .{ 0xfd, 0x00, 0x90, 0xd3, 0xcf, 0x28, 0xf3, 0x02, 0x66, 0x56, 0x7d, 0x3b, 0x9d, 0xb2, 0x5a, 0x8a };
    try testing.expectEqualStrings("fd00:90d3:cf28:f302:6656:7d3b:9db2:5a8a", writeIpv6(&buf, bytes));
}
