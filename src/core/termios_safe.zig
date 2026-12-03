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

const testing = std.testing;

/// The terminal attributes of `fd`, or null when the kernel refused the
/// request for any reason (not a terminal, closed descriptor, anything else).
pub fn get(fd: std.posix.fd_t) ?std.posix.termios {
    var current: std.posix.termios = undefined;
    while (true) {
        const rc = std.c.tcgetattr(fd, &current);
        if (rc == 0) return current;
        // EINTR is the one failure worth retrying: it says nothing about the
        // descriptor. Every other errno is a refusal the caller absorbs.
        if (std.posix.errno(rc) == .INTR) continue;
        return null;
    }
}

/// Apply `attrs` to `fd`. Returns false when the kernel refused, which the
/// callers read as "the terminal stays in whatever mode it was already in".
pub fn set(fd: std.posix.fd_t, action: std.posix.TCSA, attrs: *const std.posix.termios) bool {
    while (true) {
        const rc = std.c.tcsetattr(fd, action, attrs);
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
    var attrs: std.posix.termios = undefined;
    // The contents do not matter: neither descriptor is a terminal, so both
    // calls must be refused rather than trapping on EBADF or EINVAL --
    // `std.posix.tcsetattr` maps both of those to `unreachable`.
    @memset(std.mem.asBytes(&attrs), 0);

    const fd = try openDevNull();
    defer _ = std.c.close(fd);
    try testing.expect(!set(fd, .NOW, &attrs));
    try testing.expect(!set(-1, .NOW, &attrs));
}
