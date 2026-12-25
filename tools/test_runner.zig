//! Custom test runner that installs `core/runtime.zig` singletons
//! (`rt.io` and `rt.gpa`) before each test so test code can call
//! file/process IO without hitting `undefined`.
//!
//! Modeled on Zig 0.16's compiler/test_runner.zig but pared down
//! for our needs: terminal mode only, no listen server.
//!
//! It does implement `std.testing.fuzz` (the root module must, or every
//! `fuzz_tests.zig` harness fails to link): the seed corpus is always
//! replayed, and when `ZCODE_FUZZ_DURATION_SECONDS` is set the runner keeps
//! feeding generated inputs to each harness until that budget is spent. See
//! `src/core/fuzz_budget.zig` and `.github/workflows/fuzz.yml`.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("zcode_runtime");

const fuzz_budget = rt.fuzz_budget;

/// Monotonic deadline for the *current* test's generated-input phase, in
/// nanoseconds on the `.awake` clock. Zero means "replay the corpus and
/// return", which is what a plain `zig build test` does.
var fuzz_slice_deadline_ns: u64 = 0;

/// Seed for the current test's input generator. Printed on failure so a CI
/// crash can be replayed with `ZCODE_FUZZ_SEED=<n>`.
var fuzz_seed: u64 = 0;

/// Largest generated input handed to a harness. The in-tree harnesses all
/// read into a 4 KiB buffer, so anything beyond that is only consumed as
/// `Smith` length prefixes.
const fuzz_input_max = 4096;

fn awakeNanos() u64 {
    const ts = std.Io.Timestamp.now(rt.io, .awake);
    return @intCast(ts.toNanoseconds());
}

/// `std.testing.fuzz` dispatches here (it calls `@import("root").fuzz`).
///
/// Phase 1 always runs: every corpus entry is fed to the harness, so the
/// curated regression inputs are exercised by an ordinary `zig build test`.
/// Phase 2 runs only under a budget, generating pseudo-random inputs until
/// this test's slice of the deadline passes.
pub fn fuzz(
    context: anytype,
    comptime testOne: anytype,
    options: std.testing.FuzzInputOptions,
) anyerror!void {
    for (options.corpus) |input| {
        var smith: std.testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }

    if (fuzz_slice_deadline_ns == 0) return;

    var prng: std.Random.DefaultPrng = .init(fuzz_seed);
    const rand = prng.random();
    var buf: [fuzz_input_max]u8 = undefined;
    var iterations: u64 = 0;

    while (awakeNanos() < fuzz_slice_deadline_ns) {
        const len = rand.uintAtMost(usize, buf.len);
        rand.bytes(buf[0..len]);
        var smith: std.testing.Smith = .{ .in = buf[0..len] };
        testOne(context, &smith) catch |err| {
            std.debug.print(
                "FUZZ: failed after {d} generated inputs; replay with ZCODE_FUZZ_SEED={d}\n",
                .{ iterations, fuzz_seed },
            );
            return err;
        };
        iterations += 1;
    }

    std.debug.print("FUZZ: {d} generated inputs (seed {d})\n", .{ iterations, fuzz_seed });
}

/// Read an environment variable from the block `main` was handed. libc is
/// linked for every test module in `build.zig`, so `std.c.getenv` is
/// available; `std.posix.getenv` was removed in 0.16.
fn getenv(name: [*:0]const u8) ?[]const u8 {
    const ptr = std.c.getenv(name) orelse return null;
    return std.mem.span(ptr);
}

/// No test may read or write the real user's state. Before the first test
/// runs, the runner points every user-state location zcode consults at a
/// throwaway directory, and it puts those values back before EVERY test:
/// over a hundred tests end with `defer unsetenv("HOME")` (or the keychain
/// backend), and without the re-assert the next test would fall back to the
/// passwd home, the shared `/tmp/.zcode`, or the OS keychain.
///
/// What a developer's own `~/.claude/settings.json` (`disableAllHooks`) or
/// trust store (`trust allow` on the checkout) used to do to the suite --
/// three `core.hooks_snapshot` and four `mcp.client` tests failed only on
/// machines with that state -- is exactly what this closes.
const Sandbox = struct {
    root: [:0]const u8,
    home: [:0]const u8,

    /// Variables set to a sandbox value before every test.
    fn setList(s: *const Sandbox) [3][2][*:0]const u8 {
        return .{
            .{ "HOME", s.home.ptr },
            // Windows resolves the profile from USERPROFILE; harmless on POSIX.
            .{ "USERPROFILE", s.home.ptr },
            // Never the login keychain / Secret Service / DPAPI from a test.
            .{ "ZCODE_KEYCHAIN_BACKEND", "file" },
        };
    }

    /// Variables removed before every test. The XDG base directories are
    /// cleared rather than pointed into the sandbox: unset, every one of them
    /// falls back under `$HOME` (`~/.zcode`, `~/.local/state`, ...), which is
    /// both inside the sandbox and the layout tests that override only HOME
    /// (`test_helpers.HomeOverride`, an `env.setOverride("HOME", ...)`)
    /// expect. The rest relocate user state away from HOME.
    const unset_list = [_][*:0]const u8{
        "XDG_CONFIG_HOME",
        "XDG_STATE_HOME",
        "XDG_DATA_HOME",
        "XDG_CACHE_HOME",
        "CLAUDE_CONFIG_DIR",
        "ZCODE_SESSIONS_DIR",
        "ZCODE_MANAGED_CONFIG",
        "ZCODE_MANAGED_SETTINGS_JSON",
        "ZCODE_MEMORY_PATH_OVERRIDE",
    };

    fn apply(s: *const Sandbox) void {
        for (s.setList()) |kv| _ = setenv(kv[0], kv[1], 1);
        for (unset_list) |name| _ = unsetenv(name);
    }
};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

fn sandboxFatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("test_runner: cannot isolate tests from the real home: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

fn sandboxSubdir(root: []const u8, name: []const u8) [:0]const u8 {
    const path = std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}/{s}", .{ root, name }, 0) catch
        sandboxFatal("out of memory", .{});
    if (std.c.mkdir(path.ptr, 0o700) != 0) sandboxFatal("mkdir {s} failed", .{path});
    return path;
}

fn createSandbox() Sandbox {
    if (builtin.os.tag == .windows) {
        // No mkdtemp/setenv in the Windows CRT; the suite is not run there
        // (see .github/workflows). Refuse rather than run unisolated.
        sandboxFatal("unsupported on Windows", .{});
    }
    const base = getenv("TMPDIR") orelse "/tmp";
    const trimmed = std.mem.trimEnd(u8, base, "/");
    const template = std.fmt.allocPrintSentinel(
        std.heap.page_allocator,
        "{s}/zcode-test-home-XXXXXX",
        .{if (trimmed.len == 0) "/tmp" else trimmed},
        0,
    ) catch sandboxFatal("out of memory", .{});
    const made = mkdtemp(template.ptr) orelse sandboxFatal("mkdtemp {s} failed", .{template});

    // Canonical path (macOS: /var -> /private/var) so tests that compare a
    // resolved path against HOME see the same spelling.
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_ptr = std.c.realpath(made, &real_buf) orelse sandboxFatal("realpath {s} failed", .{std.mem.span(made)});
    const root = std.heap.page_allocator.dupeSentinel(u8, std.mem.span(real_ptr), 0) catch
        sandboxFatal("out of memory", .{});

    const sandbox: Sandbox = .{
        .root = root,
        .home = sandboxSubdir(root, "home"),
    };
    sandbox.apply();

    // Self-check: the variable every path helper reads now names the
    // sandbox, and it is not the account's real home from the passwd
    // database (which is what code that ignores HOME would reach).
    const home_now = getenv("HOME") orelse sandboxFatal("HOME did not stick", .{});
    if (!std.mem.eql(u8, home_now, sandbox.home)) sandboxFatal("HOME is {s}, wanted {s}", .{ home_now, sandbox.home });
    if (std.c.getpwuid(std.c.getuid())) |pw| {
        if (pw.dir) |dir| {
            if (std.mem.eql(u8, std.mem.span(dir), home_now)) sandboxFatal("HOME equals the passwd home {s}", .{home_now});
        }
    }
    return sandbox;
}

/// A private copy of the (sandboxed) process environment for
/// `std.testing.environ` / `std.testing.io`, so a child spawned through them
/// inherits the sandbox HOME, not the one the binary was started with. A copy,
/// because `setenv` may reallocate libc's own `environ` array.
fn snapshotEnviron(fallback: std.process.Environ) std.process.Environ {
    if (std.process.Environ.Block != std.process.Environ.PosixBlock) return fallback;
    const gpa = std.heap.page_allocator;
    var count: usize = 0;
    while (std.c.environ[count] != null) count += 1;
    const slice = gpa.allocSentinel(?[*:0]const u8, count, null) catch sandboxFatal("out of memory", .{});
    for (0..count) |i| {
        const entry = std.mem.span(std.c.environ[i].?);
        slice[i] = (gpa.dupeSentinel(u8, entry, 0) catch sandboxFatal("out of memory", .{})).ptr;
    }
    return .{ .block = .{ .slice = slice } };
}

pub fn main(init: std.process.Init.Minimal) void {
    // Ubuntu's default umask makes new files group-writable, which the
    // integrity checks under test rightly refuse to trust.
    if (@import("builtin").target.os.tag != .windows and @import("builtin").link_libc) _ = std.c.umask(0o022);
    // Isolate before anything (including the IO backends below) reads the
    // environment.
    const sandbox = createSandbox();
    const environ = snapshotEnviron(init.environ);

    // 0.17: `std.testing.allocator_instance` is a `SafeAllocator` left
    // `undefined` for the runner to initialise -- in 0.16 it was a
    // `DebugAllocator` with a default `.init` value, so a runner that never
    // touched it still got a working `std.testing.allocator`. Skipping this
    // now segfaults inside `SafeAllocator.alloc` on the first test
    // allocation. `io_instance` has always been the runner's job; wiring it
    // up here is what makes `std.testing.tmpDir` safe.
    //
    // Initialised once for the whole run rather than per test, matching what
    // this runner did under 0.16. Upstream's terminal runner re-inits per
    // test to attribute leaks; adopting that is a deliberate behaviour change
    // and not part of the 0.17 migration.
    std.testing.allocator_instance = .init(std.heap.page_allocator, .{});
    std.testing.io_instance = .init(std.testing.allocator, .{
        .argv0 = .init(init.args),
        .environ = environ,
    });
    std.testing.environ = environ;

    rt.installForTest();

    const test_fns = builtin.test_functions;
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;

    // Resolve the fuzz budget once. Unset (the normal `zig build test` case)
    // leaves every slice at zero, so `fuzz` only replays the seed corpus and
    // the run costs nothing extra.
    const budget_seconds = fuzz_budget.parseDurationSeconds(getenv(fuzz_budget.duration_env_var));
    const seed_base = fuzz_budget.parseSeed(getenv(fuzz_budget.seed_env_var)) orelse
        @as(u64, @bitCast(@as(i64, @truncate(std.Io.Timestamp.now(rt.io, .real).toNanoseconds()))));
    const budget_deadline_ns: u64 = if (budget_seconds == 0)
        0
    else
        awakeNanos() + budget_seconds * std.time.ns_per_s;
    if (budget_seconds != 0) {
        std.debug.print(
            "FUZZ: budget {d}s across {d} test(s), seed base {d}\n",
            .{ budget_seconds, test_fns.len, seed_base },
        );
    }

    for (test_fns, 0..) |t, i| {
        // Hand this test its share of whatever budget is left. Slicing by the
        // number of tests still to run means the run cannot overshoot the
        // requested budget, whatever mix of fuzz and ordinary tests the
        // binary holds.
        if (budget_deadline_ns != 0) {
            const now = awakeNanos();
            const remaining = if (budget_deadline_ns > now) budget_deadline_ns - now else 0;
            const slice = fuzz_budget.sliceNanos(remaining, test_fns.len - i);
            fuzz_slice_deadline_ns = if (slice == 0) 0 else now + slice;
            fuzz_seed = seed_base +% i;
        }

        sandbox.apply();
        std.debug.print("RUN: {s}\n", .{t.name});
        t.func() catch |err| switch (err) {
            error.SkipZigTest => {
                skipped += 1;
                continue;
            },
            else => {
                failed += 1;
                std.debug.print("FAIL: {s}: {s}\n", .{ t.name, @errorName(err) });
                continue;
            },
        };
        passed += 1;
    }

    std.debug.print("\n{d} passed, {d} skipped, {d} failed\n", .{ passed, skipped, failed });
    if (getenv("ZCODE_TEST_KEEP_HOME") == null) {
        std.Io.Dir.cwd().deleteTree(rt.io, sandbox.root) catch {};
    } else {
        std.debug.print("test home kept at {s}\n", .{sandbox.root});
    }
    if (failed > 0) std.process.exit(1);
}
