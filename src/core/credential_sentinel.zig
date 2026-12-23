//! The per-session sentinel: the placeholder a `mask`ed credential is
//! replaced by before a sandboxed command ever sees it.
//!
//! Docs (sandboxing, "Mask credentials"): "When you mask a credential, Claude
//! Code shows sandboxed commands a per-session placeholder called the
//! sentinel, and the sandbox proxy substitutes the real value on outbound
//! requests to hosts you allow." And (sandboxing, "Mask environment
//! variables"): "To mask an environment variable, set `\"mode\": \"mask\"` on
//! its `credentials.envVars` entry. The command and anything it logs never
//! hold the real credential, but its requests still authenticate."
//!
//! WHAT ZCODE IMPLEMENTS, AND WHY THAT IS THE DOCUMENTED OUTCOME. The second
//! half of masking -- the proxy putting the real value back -- needs TLS
//! termination, and the docs are explicit about what happens without it:
//! "Without it, masking fails without exposing anything: the command still
//! sees only the sentinel, but the sentinel reaches the server unchanged and
//! authentication fails." zcode has no TLS-terminating proxy, so that is
//! exactly the arm it lands in, and `claude doctor`'s `TLS termination is
//! unavailable` warning is the documented way an operator finds out.
//!
//! That arm is NOT the same as `deny`, which is what zcode used to fold
//! `mask` into. A denied variable arrives UNSET, so a tool that reads it
//! reports a missing credential; a masked one arrives SET to the sentinel, so
//! a tool that reads it gets as far as the server and fails there. Those are
//! different outcomes for the operator and different information for the
//! model, and the two settings exist to be told apart. What they have in
//! common -- the real credential never reaches the command -- is the part
//! that matters for security, and both honour it.
//!
//! WHY PER SESSION, AND WHY PER NAME. Per session, because the docs say so
//! and because a sentinel that outlived a session would be a stable string an
//! attacker could grep logs for. Per name, because the proxy half of the
//! feature identifies WHICH credential to substitute from the sentinel it
//! sees ("The proxy detects a SigV4 request by the access key's sentinel"),
//! so one shared placeholder would make two masked variables
//! indistinguishable the moment that half exists.
//!
//! The value is deliberately self-describing: anyone who finds
//! `zcode-masked-credential-<name>-<hex>` in a log or an HTTP request is
//! looking at the placeholder, not at a leaked secret, and does not have to
//! guess.

const std = @import("std");
const rng = @import("rng.zig");

/// The fixed prefix every sentinel starts with. Stable across sessions on
/// purpose: it is what makes a sentinel recognisable as one.
pub const prefix = "zcode-masked-credential-";

/// Hex characters of per-session entropy appended to each sentinel.
const session_hex_len = 24;

var session_hex: [session_hex_len]u8 = undefined;
var session_ready: bool = false;

/// This session's random suffix, generated once on first use.
///
/// Not generated at startup: a session that masks nothing should not touch
/// the CSPRNG at all, and `sandbox_settings.load` runs long before anything
/// knows whether a `mask` entry exists.
pub fn sessionSuffix() []const u8 {
    if (!session_ready) {
        var raw: [session_hex_len / 2]u8 = undefined;
        rng.secureBytes(&raw);
        // Hand-rolled rather than `std.fmt`: the buffer is returned WHOLE, so
        // a formatter that wrote fewer bytes than it holds would hand the
        // caller undefined memory as part of a string that ends up in a child
        // process's environment. Two characters per byte, every byte, with no
        // error path.
        const digits = "0123456789abcdef";
        for (raw, 0..) |b, i| {
            session_hex[i * 2] = digits[b >> 4];
            session_hex[i * 2 + 1] = digits[b & 0x0f];
        }
        session_ready = true;
    }
    return &session_hex;
}

/// Install a fixed suffix. Tests only, so an assertion can name the whole
/// sentinel instead of matching a prefix.
pub fn installSuffixForTesting(hex: []const u8) void {
    @memset(&session_hex, '0');
    const n = @min(hex.len, session_hex.len);
    @memcpy(session_hex[0..n], hex[0..n]);
    session_ready = true;
}

/// Forget the session suffix, so the next `sessionSuffix` generates a fresh
/// one. Tests only.
pub fn resetForTesting() void {
    session_ready = false;
}

/// The sentinel for one masked variable. Caller owns the memory.
pub fn forName(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}{s}-{s}", .{ prefix, name, sessionSuffix() });
}

/// Is `value` a sentinel this module produced? Used by the shell layer to
/// keep a second masking pass from stacking sentinels on top of each other
/// (`buildExecutionPlan` can apply the policy to a map a caller already
/// masked).
pub fn isSentinel(value: []const u8) bool {
    return std.mem.startsWith(u8, value, prefix);
}

const testing = std.testing;

test "a sentinel names its variable and carries the session suffix" {
    installSuffixForTesting("abc123");
    defer resetForTesting();

    const s = try forName(testing.allocator, "NPM_TOKEN");
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("zcode-masked-credential-NPM_TOKEN-abc123000000000000000000", s);
    try testing.expect(isSentinel(s));
}

test "two masked variables get different sentinels" {
    installSuffixForTesting("deadbeef");
    defer resetForTesting();

    const a = try forName(testing.allocator, "GH_TOKEN");
    defer testing.allocator.free(a);
    const b = try forName(testing.allocator, "NPM_TOKEN");
    defer testing.allocator.free(b);
    try testing.expect(!std.mem.eql(u8, a, b));
}

test "a sentinel is never empty, so it is never mistaken for an unset variable" {
    resetForTesting();
    defer resetForTesting();

    const s = try forName(testing.allocator, "X");
    defer testing.allocator.free(s);
    try testing.expect(s.len > prefix.len + 1);
    try testing.expect(!std.mem.eql(u8, s, ""));
    // The suffix is stable within the session.
    const again = try forName(testing.allocator, "X");
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(s, again);
}

test "a real credential value is not a sentinel" {
    try testing.expect(!isSentinel("ghp_realtokenvalue"));
    try testing.expect(!isSentinel(""));
}
