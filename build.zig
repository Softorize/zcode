const std = @import("std");

const version_stamp = @import("tools/version_stamp.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const app_version_override = b.option([]const u8, "app_version_override", "Override app version string for release builds");
    // Release assets pass -Dstrip=true (scripts/release/build_release_asset.sh).
    // Without it every published binary carried its full DWARF -- the Linux
    // ones as `with debug_info, not stripped` -- which the release audit
    // rejects, so no tag could ever have published. Only the executable is
    // stripped; tests keep their debug info for readable failures.
    const strip = b.option(bool, "strip", "Omit debug info from the zcode executable (release assets)");

    // `readChangelogContent` and `readBaseVersionFromManifest` below read these
    // two files during the *configure* phase, which 0.17 caches. An undeclared
    // read is invisible to that cache, so the next `zig build` would reuse the
    // serialized configuration and bake whatever the files said last time.
    b.dependOnFileContents(b.path("build.zig.zon"));
    b.dependOnFileContents(b.path("CHANGELOG.md"));

    // Bake CHANGELOG.md content into the binary so /release-notes
    // shows curated release notes (not git-log commits) even when
    // the installed binary runs outside the source tree. Mirrors the
    // reference's release-notes command which fetches/caches the
    // changelog from a remote URL; zcode embeds at build time so
    // there's no network dependency and no stale cache.
    const changelog_options = b.addOptions();
    changelog_options.addOption([]const u8, "changelog", readChangelogContent(b));

    // `build_options` is a generated module rather than an Options step
    // because `app_version` carries the git stamp, which cannot be computed
    // during configure without going stale. See `versionSourceFile` and the
    // module doc comment in tools/version_stamp.zig. Its source re-exports
    // `changelog` from `changelog_options`, so `@import("build_options")`
    // keeps exactly the shape src/ already expects.
    const build_options_module = b.createModule(.{
        .root_source_file = versionSourceFile(b, app_version_override),
        .target = target,
        .optimize = optimize,
    });
    build_options_module.addOptions(version_stamp.changelog_module_name, changelog_options);

    const runtime_module = b.createModule(.{
        .root_source_file = b.path("src/core/runtime.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const exe = b.addExecutable(.{
        .name = "zcode",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            // Linux needs explicit libc for getpwuid / getpid / localtime_r
            // used by keychain.zig and session_date.zig. macOS links libc
            // implicitly; setting this unconditionally is a no-op there.
            .link_libc = true,
            .strip = strip,
        }),
    });
    exe.root_module.addImport("build_options", build_options_module);
    exe.root_module.addImport("zcode_runtime", runtime_module);

    b.installArtifact(exe);

    const run_step = b.step("run", "Run zcode");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_step.dependOn(&run_cmd.step);
    run_cmd.addPassthruArgs();

    const main_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .test_runner = .{ .path = b.path("tools/test_runner.zig"), .mode = .simple },
    });
    main_tests.root_module.addImport("build_options", build_options_module);
    main_tests.root_module.addImport("zcode_runtime", runtime_module);
    const run_main_tests = b.addRunArtifact(main_tests);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_main_tests.step);

    // The version stamper is build tooling, so it is not reachable from
    // src/main.zig and its tests need their own compilation. They cover the
    // manifest parse, the version-string shapes, the generated source (quote
    // escaping included), and the git probe against scratch repositories --
    // new commit, dirty/clean flip, linked worktree, no `.git` at all.
    const version_stamp_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/version_stamp.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .test_runner = .{ .path = b.path("tools/test_runner.zig"), .mode = .simple },
    });
    version_stamp_tests.root_module.addImport("zcode_runtime", runtime_module);
    test_step.dependOn(&b.addRunArtifact(version_stamp_tests).step);

    // Fuzz steps. `.github/workflows/fuzz.yml` used to run
    // `zig test src/<target>/fuzz_tests.zig` directly, which roots the module
    // at `src/<target>/` -- so `src/mcp/websocket.zig`'s
    // `@import("../core/std_io.zig")` escaped the module root and the mcp leg
    // of the nightly job failed to compile for ~40 consecutive nights
    // ("import of file outside module path"). A bare `zig test` also never
    // configures the `zcode_runtime` module, which every shim imports.
    // Building through `build.zig` reuses the real module graph and the
    // custom test runner, so the harnesses compile and `rt.io` is installed.
    const fuzz_all_step = b.step("fuzz", "Run every fuzz harness (budget: ZCODE_FUZZ_DURATION_SECONDS)");
    for ([_][]const u8{ "core", "mcp", "tools" }) |fuzz_target| {
        const fuzz_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
            .test_runner = .{ .path = b.path("tools/test_runner.zig"), .mode = .simple },
            // Test names are `<dir>.<file>.test.<name>`, so this selects
            // exactly the harnesses in src/<target>/fuzz_tests.zig.
            .filters = &.{b.fmt("{s}.fuzz_tests.test.", .{fuzz_target})},
        });
        fuzz_tests.root_module.addImport("build_options", build_options_module);
        fuzz_tests.root_module.addImport("zcode_runtime", runtime_module);
        const run_fuzz = b.addRunArtifact(fuzz_tests);
        // The budget is read from the environment by the test runner, so the
        // run must not be cached away when only the budget changed.
        run_fuzz.has_side_effects = true;
        const step_name = b.fmt("fuzz-{s}", .{fuzz_target});
        const fuzz_step = b.step(step_name, b.fmt("Run the {s} fuzz harnesses", .{fuzz_target}));
        fuzz_step.dependOn(&run_fuzz.step);
        fuzz_all_step.dependOn(&run_fuzz.step);
    }

    const integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .test_runner = .{ .path = b.path("tools/test_runner.zig"), .mode = .simple },
    });
    integration_tests.root_module.addImport("zcode_runtime", runtime_module);
    const run_integration = b.addRunArtifact(integration_tests);
    run_integration.step.dependOn(b.getInstallStep());
    const integration_step = b.step("test-integration", "Run integration tests");
    integration_step.dependOn(&run_integration.step);
    test_step.dependOn(&run_integration.step);
}

fn readChangelogContent(b: *std.Build) []const u8 {
    // Cap at 1 MiB so a runaway CHANGELOG can't bloat the binary.
    // The file is intended for human-readable notes; anything over
    // that is almost certainly accidental.
    const fallback = "";
    const bytes = std.Io.Dir.cwd().readFileAlloc(b.graph.io, "CHANGELOG.md", b.allocator, .limited(1 * 1024 * 1024)) catch return fallback;
    return bytes;
}

/// Produce the source file for the generated `build_options` module.
///
/// Two paths, deliberately:
///
///  * **Pinned** (`-Dapp_version_override`, which is what
///    `scripts/release/build_release_asset.sh` and therefore the release and
///    "reproducible build" CI jobs pass): the module is written at configure
///    time from the given string. git is never consulted, so two builds of the
///    same source are byte-identical no matter what the checkout looks like.
///
///  * **Developer build**: `tools/version_stamp.zig` runs in the *make* phase
///    and asks git. It has to be a step rather than a few lines here, because
///    the configure phase is cached and neither HEAD's hash nor the dirty flag
///    can be declared as configure inputs -- see that file's doc comment for
///    the full reasoning. `has_side_effects` makes it run on every build;
///    since the `Compile` step keys on the generated file's contents, a build
///    where the version did not change is still a no-op.
fn versionSourceFile(b: *std.Build, app_version_override: ?[]const u8) std.Build.LazyPath {
    if (pinnedVersion(app_version_override)) |version| {
        const source = version_stamp.renderSource(b.allocator, version) catch @panic("OOM");
        return b.addWriteFiles().add("build_options.zig", source);
    }

    const stamper = b.addExecutable(.{
        .name = "version-stamp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/version_stamp.zig"),
            // A build-time tool: always built for whatever runs the build,
            // even when `-Dtarget` cross-compiles zcode itself.
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });

    const run = b.addRunArtifact(stamper);
    // The base version stays a configure-time value read from the manifest, so
    // the manifest remains the single source of X.Y.Z and a bump re-hashes
    // this step's argv as well.
    run.addArg(b.fmt("--base={s}", .{readBaseVersionFromManifest(b)}));
    run.addArg(b.fmt("--repo={s}", .{b.root.toString(b.allocator) catch @panic("OOM")}));
    const generated = run.addOutputFileArg2("build_options.zig", .{ .prefix = "--out=" });
    run.has_side_effects = true;
    return generated;
}

fn pinnedVersion(app_version_override: ?[]const u8) ?[]const u8 {
    const override = app_version_override orelse return null;
    const trimmed = std.mem.trim(u8, override, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

fn readBaseVersionFromManifest(b: *std.Build) []const u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(b.graph.io, "build.zig.zon", b.allocator, .limited(16 * 1024)) catch
        return version_stamp.fallback_base_version;
    defer b.allocator.free(bytes);

    const parsed = version_stamp.parseManifestVersion(bytes) orelse return version_stamp.fallback_base_version;
    return b.allocator.dupe(u8, parsed) catch version_stamp.fallback_base_version;
}
