//! Comptime string helpers.
//!
//! Zig 0.17 removed the array-multiplication operator (`a ** b`) in favour of
//! `@splat`. `@splat` covers the array case (`[_]u8{0} ** 32` becomes
//! `@splat(0)` once the result type is known) but has no answer for repeating
//! a *multi-byte* string literal, nor for the single-byte case where the
//! result has to stay a string literal so it can take part in `++` or be used
//! as a comptime format string.
//!
//! `repeat` is that answer, and it is the only place in the tree that needs to
//! know the trick. It returns a sentinel-terminated pointer-to-array -- the
//! same shape a string literal has -- so call sites keep working unchanged:
//!
//!     "x" ** 400                  ->  comptime_str.repeat("x", 400)
//!     "  " ++ ("-" ** 28) ++ "\n" ->  "  " ++ comptime_str.repeat("-", 28) ++ "\n"
//!
//! The repeated bytes live in a container-level `const` inside a generated
//! type, which guarantees static storage; returning `&buf` from a plain
//! function body would be a pointer to a comptime var and would not survive
//! escaping to runtime.

const std = @import("std");

/// Backing storage for `repeat`. One instantiation per (string, count) pair,
/// deduplicated by the compiler's generic-type cache.
fn Repeated(comptime s: []const u8, comptime n: usize) type {
    return struct {
        pub const value: [s.len * n:0]u8 = v: {
            // One backwards branch per repetition; the default 1000 is far
            // too low for the 5000- and 10000-wide repeats in the tests.
            @setEvalBranchQuota(@max(1000, n * 8));
            var buf: [s.len * n:0]u8 = undefined;
            for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
            buf[s.len * n] = 0;
            break :v buf;
        };
    };
}

/// `s` repeated `n` times, as a NUL-terminated string literal.
pub fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n:0]u8 {
    return &Repeated(s, n).value;
}

test "repeat produces the concatenation" {
    try std.testing.expectEqualStrings("", repeat("ab", 0));
    try std.testing.expectEqualStrings("ab", repeat("ab", 1));
    try std.testing.expectEqualStrings("ababab", repeat("ab", 3));
    try std.testing.expectEqualStrings("xxxx", repeat("x", 4));
}

test "repeat survives escaping to runtime" {
    const long = repeat("x", 400);
    const slice: []const u8 = long;
    try std.testing.expectEqual(@as(usize, 400), slice.len);
    for (slice) |c| try std.testing.expectEqual(@as(u8, 'x'), c);
}

test "repeat composes with ++ and with comptime format strings" {
    try std.testing.expectEqualStrings("a---b", "a" ++ repeat("-", 3) ++ "b");
    var buf: [32]u8 = undefined;
    const out = try std.fmt.bufPrint(&buf, "[" ++ repeat("=", 4) ++ "] {s}", .{"ok"});
    try std.testing.expectEqualStrings("[====] ok", out);
}
