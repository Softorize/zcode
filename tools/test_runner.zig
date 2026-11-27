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

pub fn main(init: std.process.Init.Minimal) void {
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
        .environ = init.environ,
    });
    std.testing.environ = init.environ;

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
    if (failed > 0) std.process.exit(1);
}
