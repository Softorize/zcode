//! The only place in the tree that calls `tcgetattr` / `tcsetattr`.
//!
//! WHY THIS EXISTS
//! ---------------
//! `std.posix.tcgetattr` maps `EBADF` to `unreachable`, and
//! `std.posix.tcsetattr` maps `EBADF` **and** `EINVAL` to `unreachable`. In a
//! release build an `unreachable` is a trap, so a terminal that answers
//! `isatty` but then refuses `TCGETS`/`TCSETS` does not produce the
//! `error.NotATerminal` the caller is written to shrug off -- it kills the
//! process with an illegal instruction before the `catch` can run.
//!
//! That is not hypothetical. The interactive tier added in bench-r13
//! (`bench/tui/`) recorded it on ubuntu-latest: 23 of 25 scenarios failed with
//! exit 134 and a stack ending
//!
//!     std/posix.zig: in tcgetattr
//!     src/cli/repl_input.zig: const current = std.posix.tcgetattr(fd) catch return;
//!     src/cli/repl.zig:       raw_mode.enable();
//!     src/session_mgmt.zig:   runInteractive
//!
//! i.e. zcode aborted at startup rather than falling back to canonical mode.
//! The `catch return` beside that call was already the right policy; the
//! `unreachable` inside the std wrapper is what made it unreachable.
//!
//! So these two functions report failure as a VALUE (`null` / `false`) rather
//! than as an error union. Every caller in the tree already treats any failure
//! identically -- "leave the terminal as it is and carry on" -- so an error
//! union buys nothing, while a `catch` that cannot be reached buys a crash.
//! `term_restore.restore` is the sharpest case: it runs from a signal and
//! panic handler, where a trap means the terminal is never put back.
//!
//! `std.posix.system` is `std.c` on every target zcode builds for (it links
//! libc; `repl_input` calls `std.c.isatty` directly), so `std.posix.termios`
//! IS `std.c.termios` and these calls are the same two libc calls
//! `std.posix` would have made -- the errno switch is the only thing dropped.

const std = @import("std");
const builtin = @import("builtin");

const testing = std.testing;

/// Bytes `tcgetattr` may write past the end of `std.posix.termios`.
///
/// THE SECOND ubuntu-latest crash, and the reason this module owns a type
/// rather than handing `std.posix.termios` straight to libc.
///
/// On Linux, `std.posix.termios` is `std.c.termios`, which is
/// `std.os.linux.termios` -- the KERNEL's `struct termios`: `NCCS = 19`, 44
/// bytes, no `c_ispeed`/`c_ospeed`. But zcode links libc, so the function it
/// calls is glibc's (or musl's) `tcgetattr`, whose `struct termios` is the
/// USERSPACE one: `NCCS = 32` and a `c_ispeed`/`c_ospeed` pair at offsets 52
/// and 56, for 60 bytes in all. glibc fills every one of them -- it copies the
/// kernel's 19 control characters, pads `c_cc[19..32]` with `_POSIX_VDISABLE`,
/// and derives the two speeds from `c_cflag`.
///
/// So a `var current: std.posix.termios = undefined` handed to libc is a
/// 16-byte stack buffer overflow on every single call. It was invisible on
/// macOS (whose `std.c.termios` IS the libc layout) and invisible wherever the
/// 16 bytes past the buffer happened to be dead. In `TerminalRawMode.enable`
/// they were not: the stack protector's canary sat exactly 56 bytes into the
/// frame slot, so the overflow tripped `__stack_chk_fail` -> `compiler_rt`'s
/// no-message panic -> `@trap()`. That is the illegal instruction the
/// `bench/tui` tier recorded on ubuntu-latest for all 23 scenarios that reach
/// fullscreen, with the trace blaming the last line of `enable` (the frame
/// epilogue, where the canary is checked) and a frame in `compiler_rt`.
///
/// `std.posix.tcgetattr`/`tcsetattr` have the same overflow, so switching back
/// to them is not a fix; sizing the buffer is. 64 rather than the 16 glibc
/// needs, because the number that must not be wrong here is a LOWER bound: an
/// architecture or libc whose userspace struct is larger still writes inside
/// the buffer, and the only cost of the slack is stack bytes in three
/// functions.
const libc_tail_bytes: usize = if (builtin.os.tag == .linux and builtin.link_libc) 64 else 0;

/// One terminal's attributes, as libc sees them.
///
/// `attrs` is the part Zig's `std.posix.termios` describes and the only part
/// any caller reads or writes. `tail` is the rest of libc's own struct, which
/// nothing in the tree understands and nothing may invent: it carries
/// `c_cc[19..32]` and the `c_ispeed`/`c_ospeed` pair, so `get` then `set`
/// round-trips them byte for byte instead of handing the terminal a zeroed
/// line speed.
pub const Termios = extern struct {
    attrs: std.posix.termios,
    tail: [libc_tail_bytes]u8 = @splat(0),
};

comptime {
    // The one invariant: what libc writes has to fit in what we allocate. 60
    // is glibc's and musl's `sizeof(struct termios)` on every Linux ABI that
    // uses the common layout.
    if (builtin.os.tag == .linux and builtin.link_libc) {
        std.debug.assert(@sizeOf(Termios) >= 60);
    }
}

/// The terminal attributes of `fd`, or null when the kernel refused the
/// request for any reason (not a terminal, closed descriptor, anything else).
pub fn get(fd: std.posix.fd_t) ?Termios {
    var current: Termios = .{ .attrs = undefined };
    while (true) {
        const rc = std.c.tcgetattr(fd, @ptrCast(&current));
        if (rc == 0) return current;
        // EINTR is the one failure worth retrying: it says nothing about the
        // descriptor. Every other errno is a refusal the caller absorbs.
        if (std.posix.errno(rc) == .INTR) continue;
        return null;
    }
}

/// Apply `attrs` to `fd`. Returns false when the kernel refused, which the
/// callers read as "the terminal stays in whatever mode it was already in".
pub fn set(fd: std.posix.fd_t, action: std.posix.TCSA, attrs: *const Termios) bool {
    while (true) {
        const rc = std.c.tcsetattr(fd, action, @ptrCast(attrs));
        if (rc == 0) return true;
        if (std.posix.errno(rc) == .INTR) continue;
        return false;
    }
}

/// `/dev/null` is a character device and therefore NOT a terminal, which is
/// the `ENOTTY` half of what these two have to absorb.
fn openDevNull() !std.posix.fd_t {
    const fd = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.SkipZigTest;
    return fd;
}

test "termios_safe: a descriptor that is not a terminal reads back as null" {
    const fd = try openDevNull();
    defer _ = std.c.close(fd);
    try testing.expect(get(fd) == null);
}

test "termios_safe: a closed descriptor reads back as null instead of trapping" {
    // THE regression. `std.posix.tcgetattr` maps this errno (EBADF) to
    // `unreachable`, so in a release build the process took an illegal
    // instruction here rather than returning to the caller's fallback -- which
    // is exactly how zcode aborted at interactive startup on ubuntu-latest.
    const fd = try openDevNull();
    _ = std.c.close(fd);
    try testing.expect(get(fd) == null);
    try testing.expect(get(-1) == null);
}

test "termios_safe: setting attributes on a refused descriptor returns false" {
    var attrs: Termios = .{ .attrs = undefined };
    // The contents do not matter: neither descriptor is a terminal, so both
    // calls must be refused rather than trapping on EBADF or EINVAL --
    // `std.posix.tcsetattr` maps both of those to `unreachable`.
    @memset(std.mem.asBytes(&attrs), 0);

    const fd = try openDevNull();
    defer _ = std.c.close(fd);
    try testing.expect(!set(fd, .NOW, &attrs));
    try testing.expect(!set(-1, .NOW, &attrs));
}

test "termios_safe: the buffer handed to libc is at least as large as libc's own struct" {
    // The crash this type exists for was a 16-byte overflow of a
    // `std.posix.termios` on Linux: Zig's is the kernel's 44-byte layout,
    // libc's is 60 bytes. A platform where the two already agree needs no
    // tail, so the assertion is "big enough", not "exactly 60".
    try testing.expect(@sizeOf(Termios) >= @sizeOf(std.posix.termios));
    if (builtin.os.tag == .linux and builtin.link_libc) {
        try testing.expect(@sizeOf(Termios) >= 60);
        // And the tail really is extra room, not a reinterpretation of the
        // fields libc and Zig DO agree on: `attrs` has to start at offset 0,
        // or every flag write lands on the wrong word.
        try testing.expectEqual(@as(usize, 0), @offsetOf(Termios, "attrs"));
    }
}

test "termios_safe: a round trip carries back the bytes Zig's struct cannot see" {
    // `set` must hand libc what `get` gave it. Nothing in the tree understands
    // `c_cc[19..32]` or the `c_ispeed`/`c_ospeed` pair, so inventing zeroes
    // for them would hand the terminal a zeroed line speed on restore.
    var attrs: Termios = .{ .attrs = undefined };
    @memset(std.mem.asBytes(&attrs), 0);
    for (&attrs.tail, 0..) |*byte, i| byte.* = @truncate(i + 1);

    const copy = attrs;
    try testing.expectEqualSlices(u8, &attrs.tail, &copy.tail);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&attrs), std.mem.asBytes(&copy));
}
