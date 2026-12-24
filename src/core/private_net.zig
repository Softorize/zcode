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

    // The other IPv6 spellings that carry an IPv4 address inside them. A
    // dual-stack host, a NAT64 gateway or a 6to4 relay turns each of these
    // into a packet for the embedded v4 address, so judging them as "some
    // public v6 address" handed `[64:ff9b::c0a8:101]` (192.168.1.1) and
    // `[::a9fe:a9fe]` (169.254.169.254) straight past the guard.
    if (embeddedIpv4(bytes)) |v4| return classifyEmbeddedIpv4(v4);

    if (std.mem.eql(u8, &bytes, &aws_imds_ipv6)) return .blocked;

    // fc00::/7 -- unique local.
    if (bytes[0] == 0xfc or bytes[0] == 0xfd) return .private;
    // fe80::/10 -- link-local. Unlike IPv4's 169.254/16 no metadata
    // service lives here, and it is unroutable off the link by
    // definition.
    if (bytes[0] == 0xfe and bytes[1] >= 0x80 and bytes[1] <= 0xbf) return .private;

    return .public;
}

/// The IPv4 address an IPv6 address embeds, for the forms that deliver to it:
///
///   64:ff9b::/96        NAT64 well-known prefix (RFC 6052)
///   64:ff9b:1::/48      NAT64 local-use prefix (RFC 8215), v4 in the low 32 bits
///   ::/96               IPv4-compatible (deprecated, still routed by some stacks)
///   ::ffff:0:0/96       IPv4-translated (RFC 2765)
///   2002::/16           6to4 (RFC 3056), v4 in bytes 2..5
///
/// `::` and `::1` are excluded from the IPv4-compatible range: they are the
/// unspecified and loopback addresses, classified on their own above.
fn embeddedIpv4(bytes: [16]u8) ?[4]u8 {
    const low: [4]u8 = .{ bytes[12], bytes[13], bytes[14], bytes[15] };
    const nat64 = [_]u8{ 0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 };
    if (std.mem.eql(u8, bytes[0..12], &nat64)) return low;
    const nat64_local = [_]u8{ 0x00, 0x64, 0xff, 0x9b, 0x00, 0x01 };
    if (std.mem.eql(u8, bytes[0..6], &nat64_local)) return low;
    const zero12: [12]u8 = @splat(0);
    if (std.mem.eql(u8, bytes[0..12], &zero12)) {
        // :: and ::1 never reach here (handled first); anything else in
        // ::/96 is an IPv4-compatible address.
        return low;
    }
    const translated = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0, 0 };
    if (std.mem.eql(u8, bytes[0..12], &translated)) return low;
    if (bytes[0] == 0x20 and bytes[1] == 0x02) return .{ bytes[2], bytes[3], bytes[4], bytes[5] };
    return null;
}

/// An embedded IPv4 address is judged by what it embeds, with one change:
/// it is never LOOPBACK. `[::127.0.0.1]` or `[64:ff9b::7f00:1]` leaves this
/// machine through a translator or the v6 route, so granting it the
/// "never reaches a wire" trust loopback gets (plaintext allowed) would be
/// wrong; it is refused instead.
fn classifyEmbeddedIpv4(octets: [4]u8) Class {
    return switch (classifyIpv4(octets)) {
        .loopback => .blocked,
        else => |class| class,
    };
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
///
/// "Literal" means every spelling curl's URL parser turns into an address
/// without asking a resolver, not only the canonical dotted quad: the
/// `inet_aton` forms (`3232235777`, `0300.0250.1.1`, `0xc0a80101`,
/// `192.168.257`) and an IPv6 literal carrying a zone id
/// (`fe80::1%25en0`). curl normalises those to the address they spell and
/// connects there, so a classifier that called them "a name" let every one of
/// them past the SSRF guard over https. See `parseLiteral`.
pub fn classifyLiteral(host: []const u8) ?Class {
    const addr = parseLiteral(host) orelse return null;
    return classifyAddress(addr);
}

/// Parse `host` as an IP address in any spelling a URL host can carry one in.
/// Null when it is a NAME (needs the resolver). The port of the result is 0.
pub fn parseLiteral(host: []const u8) ?std.Io.net.IpAddress {
    var bare = stripTrailingDot(host);
    if (bare.len == 0) return null;
    // A bracketed form reaches here from a config entry, never from
    // `ssrf_guard.extractHost`, which strips the brackets itself.
    if (bare.len >= 2 and bare[0] == '[' and bare[bare.len - 1] == ']') bare = bare[1 .. bare.len - 1];
    // IPv6 zone id: `fe80::1%en0`, or `fe80::1%25en0` as RFC 6874 spells it
    // inside a URL. The zone selects an interface, not a different address,
    // so the classification is the address before it.
    if (std.mem.indexOfScalar(u8, bare, ':') != null) {
        if (std.mem.indexOfScalar(u8, bare, '%')) |pct| bare = bare[0..pct];
    }
    if (bare.len == 0) return null;
    if (std.Io.net.IpAddress.parse(bare, 0)) |addr| {
        return addr;
    } else |_| {}
    if (parseInetAton(bare)) |octets| return .{ .ip4 = .{ .bytes = octets, .port = 0 } };
    return null;
}

/// The `inet_aton` / WHATWG host-parser IPv4 forms: one to four dot-separated
/// parts, each decimal, octal (leading `0`) or hex (`0x`), where the last part
/// fills every remaining byte. `192.168.257` is 192.168.1.1; `3232235777` is
/// the same address; `0` is 0.0.0.0. Anything else (five parts, a non-digit,
/// an out-of-range part) is not an IPv4 literal and stays a name.
pub fn parseInetAton(text: []const u8) ?[4]u8 {
    if (text.len == 0 or text.len > 64) return null;
    var parts: [4]u64 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |part| {
        if (count == 4) return null;
        parts[count] = parseInetAtonPart(part) orelse return null;
        count += 1;
    }
    if (count == 0) return null;
    for (parts[0 .. count - 1]) |p| if (p > 255) return null;
    const last = parts[count - 1];
    const last_bytes: u6 = @intCast(5 - count); // bytes the last part fills
    if (last >= (@as(u64, 1) << (@as(u6, 8) * last_bytes))) return null;
    var value: u32 = 0;
    for (parts[0 .. count - 1], 0..) |p, i| value |= @as(u32, @intCast(p)) << @intCast(8 * (3 - i));
    value |= @intCast(last);
    return .{ @truncate(value >> 24), @truncate(value >> 16), @truncate(value >> 8), @truncate(value) };
}

fn parseInetAtonPart(part: []const u8) ?u64 {
    if (part.len == 0) return null;
    var digits = part;
    var base: u8 = 10;
    if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
        base = 16;
        digits = digits[2..];
        // `0x` alone is 0 to the WHATWG parser, which curl follows.
        if (digits.len == 0) return 0;
    } else if (digits.len >= 2 and digits[0] == '0') {
        base = 8;
        digits = digits[1..];
    }
    if (digits.len > 16) return null;
    // Strict digits only: `std.fmt.parseUnsigned` also takes `_` separators,
    // which curl's host parser does not, so `1_2` must stay a name.
    var value: u64 = 0;
    for (digits) |c| {
        const d: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        if (d >= base) return null;
        value = value * base + d;
    }
    return value;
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

/// The most addresses `resolveAll` keeps. A name with more records than this
/// is judged on every record (the worst one decides), but only the first
/// `max_pinned_addresses` are handed to the transport.
pub const max_pinned_addresses = 8;

/// Every address a NAME resolves to, and the worst class among them.
///
/// For a URL the MODEL chose (WebFetch, HttpRequest). The plaintext grant
/// above picks the most local address and pins that one; an SSRF check has
/// the opposite job -- one record inside a refused range condemns the host,
/// because a resolver that answers with both a public and an internal address
/// lets the transport connect to either -- so it needs all of them, and the
/// transport must then be pinned to exactly the set that was checked (curl
/// `--resolve host:port:a,b,...`), or curl's own lookup is a second, unchecked
/// answer that DNS rebinding controls.
pub const AddressSet = struct {
    class: Class,
    count: u8 = 0,
    texts: [max_pinned_addresses][max_address_text]u8 = undefined,
    lens: [max_pinned_addresses]u8 = @splat(0),

    pub fn address(self: *const AddressSet, i: usize) []const u8 {
        return self.texts[i][0..self.lens[i]];
    }
};

pub fn resolveAll(host: []const u8) AddressSet {
    if (host.len == 0) return .{ .class = .unresolved };
    if (classifyLiteral(host)) |class| return .{ .class = class };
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
    if (@backingInt(rc) != 0) {
        if (isLocalhostName(host)) return .{ .class = .loopback };
        return .{ .class = .unresolved };
    }
    defer if (res) |list| std.c.freeaddrinfo(list);

    var out = AddressSet{ .class = .unresolved };
    var worst_seen: ?Class = null;
    var it: ?*std.c.addrinfo = res;
    while (it) |node| : (it = node.next) {
        const resolved = readSockaddr(node) orelse continue;
        worst_seen = if (worst_seen) |prev| worse(prev, resolved.class) else resolved.class;
        if (out.count == max_pinned_addresses) continue;
        // getaddrinfo lists one entry per socktype/protocol on some libcs;
        // keep each address once.
        var dup = false;
        for (0..out.count) |i| {
            if (std.mem.eql(u8, out.address(i), resolved.text[0..resolved.text_len])) dup = true;
        }
        if (dup) continue;
        out.texts[out.count] = resolved.text;
        out.lens[out.count] = resolved.text_len;
        out.count += 1;
    }
    out.class = worst_seen orelse .unresolved;
    // `localhost` keeps its RFC 6761 meaning even when the resolver hands back
    // something odd.
    if (out.class == .unresolved and isLocalhostName(host)) out.class = .loopback;
    return out;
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

test "classifyLiteral reads every numeric IPv4 spelling curl connects to" {
    // EXEC-07: these used to be "not a literal", which sent them to a
    // resolver the SSRF guard never consulted, so over https each one reached
    // the address it spells: curl's URL parser normalises them itself.
    try testing.expectEqual(Class.loopback, classifyLiteral("0x7f.1").?);
    try testing.expectEqual(Class.loopback, classifyLiteral("0177.0.0.1").?);
    try testing.expectEqual(Class.loopback, classifyLiteral("2130706433").?);
    try testing.expectEqual(Class.private, classifyLiteral("3232235826").?);
    try testing.expectEqual(Class.private, classifyLiteral("3232235777").?);
    try testing.expectEqual(Class.private, classifyLiteral("0300.0250.1.1").?);
    try testing.expectEqual(Class.private, classifyLiteral("0xc0a80101").?);
    try testing.expectEqual(Class.private, classifyLiteral("192.168.257").?);
    try testing.expectEqual(Class.private, classifyLiteral("192.168.1").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("0xa9fea9fe").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("0251.0376.0251.0376").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("0").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("0xa9fea9fe.").?);
    // The bytes those spell, not just their class.
    try testing.expectEqual([4]u8{ 192, 168, 1, 1 }, parseInetAton("192.168.257").?);
    try testing.expectEqual([4]u8{ 192, 168, 1, 1 }, parseInetAton("3232235777").?);
    try testing.expectEqual([4]u8{ 10, 0, 0, 1 }, parseInetAton("10.1").?);
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, parseInetAton("0x").?);
}

test "classifyLiteral leaves names alone, including numeric-looking ones curl would resolve" {
    try testing.expect(classifyLiteral("1.2.3.4.5") == null);
    try testing.expect(classifyLiteral("256.1.1.1") == null);
    try testing.expect(classifyLiteral("192.168.65536") == null);
    try testing.expect(classifyLiteral("08.1.1.1") == null); // 8 is not an octal digit
    try testing.expect(classifyLiteral("1_2.3.4.5") == null);
    try testing.expect(classifyLiteral("0x1g") == null);
    try testing.expect(classifyLiteral("example.com") == null);
    try testing.expect(classifyLiteral("1e3") == null);
}

test "classifyLiteral strips an IPv6 zone id instead of calling the literal a name" {
    try testing.expectEqual(Class.private, classifyLiteral("fe80::1%25en0").?);
    try testing.expectEqual(Class.private, classifyLiteral("fe80::1%en0").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("fd00:ec2::254%25en0").?);
    try testing.expectEqual(Class.loopback, classifyLiteral("[::1]").?);
}

test "classifyIpv6 judges NAT64, IPv4-compatible, translated and 6to4 by the IPv4 inside" {
    try testing.expectEqual(Class.private, classifyLiteral("64:ff9b::c0a8:101").?);
    try testing.expectEqual(Class.private, classifyLiteral("64:ff9b::192.168.1.1").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("64:ff9b::a9fe:a9fe").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("64:ff9b:1::a9fe:a9fe").?);
    try testing.expectEqual(Class.private, classifyLiteral("::192.168.1.1").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("::169.254.169.254").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("::ffff:0:169.254.169.254").?);
    try testing.expectEqual(Class.private, classifyLiteral("2002:c0a8:101::1").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("2002:a9fe:a9fe::").?);
    // An embedded loopback leaves the machine: refused, never "loopback".
    try testing.expectEqual(Class.blocked, classifyLiteral("::127.0.0.1").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("64:ff9b::7f00:1").?);
    // A public v4 inside stays public; ordinary v6 is untouched.
    try testing.expectEqual(Class.public, classifyLiteral("64:ff9b::808:808").?);
    try testing.expectEqual(Class.public, classifyLiteral("2606:4700::1111").?);
    try testing.expectEqual(Class.loopback, classifyLiteral("::1").?);
    try testing.expectEqual(Class.blocked, classifyLiteral("::").?);
}

test "resolveAll keeps every address of a name and the worst class" {
    const set = resolveAll("localhost");
    try testing.expectEqual(Class.loopback, set.class);
    var i: usize = 0;
    while (i < set.count) : (i += 1) {
        try testing.expectEqual(Class.loopback, classifyHost(set.address(i)));
    }
    // A literal needs no resolver and carries nothing to pin.
    const lit = resolveAll("192.168.1.1");
    try testing.expectEqual(Class.private, lit.class);
    try testing.expectEqual(@as(u8, 0), lit.count);
    try testing.expectEqual(Class.unresolved, resolveAll("no-such-host.invalid").class);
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
