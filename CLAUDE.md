# Project Instructions

## Toolchain
**Zig 0.17.1 required** (`minimum_zig_version = "0.17.1"` in `build.zig.zon`). 0.16 will not build the tree: the build system was reworked (`b.args` is gone) and the `**` operator was removed. Verify with `zig version` before assuming a toolchain problem — Homebrew's `zig` may still be on 0.16.x, in which case install 0.17.1 from <https://ziglang.org/download/> (or `zigup`/`zvm`) and put it first on `PATH`. Full `zig build test` takes about 65s; `zig build -Doptimize=ReleaseSafe` about 4m45s on x86_64 macOS.

For a sub-second whole-tree type check that skips codegen, see the "How to iterate quickly" section of `docs/MIGRATION_0.17.md`.

## Boot pattern (0.16)
`src/main.zig` uses Juicy Main: `pub fn main(init: std.process.Init) !void`. `init.io`, `init.gpa`, `init.environ_map`, and `init.minimal.args.vector` are all available without re-deriving from the process.

## Runtime singleton (transitional)
`src/core/runtime.zig` exposes `pub var io: std.Io` and `pub var gpa: Allocator`, installed once from main via `rt.install(init)`. Tests call `rt.installForTest()` from `tools/test_runner.zig` (custom test runner wired in `build.zig`) so file/process IO works without going through `main`.

The runtime is exposed as a named module `zcode_runtime` so the test runner (in `tools/`) can import it without crossing module paths. **All source imports use `@import("zcode_runtime")`, not relative paths.**

Stage 4 of the 0.16 migration plan will retire this singleton by threading `io` explicitly through ~1285 call sites — until then, every shim (`core/clock.zig`, `core/rng.zig`, `core/std_io.zig`) reads from `rt.io`.

## Reuse points (do not reinvent)
- `core/std_io.zig` — the only place that builds `std.Io.Writer/Reader` from stdout/stderr/stdin. Includes the `StringBuilder` facade backed by `std.Io.Writer.Allocating`.
- `core/clock.zig` — wraps `std.Io.Timestamp.now`. Use `clock.nowNanos()` / `clock.nowMillis()` instead of `std.time.*`.
- `core/rng.zig` — wraps `std.Io.random / randomSecure`. Use `rng.bytes()` / `rng.secureBytes()` instead of `std.crypto.random.*`.
- `core/test_helpers.zig` — `tmpDirCwd` / `tmpDirPath` resolve a `testing.TmpDir` to a real absolute path. **Do not pass `"."` or `"repo"` as cwd to code that walks the filesystem — it's relative to the test process CWD, not the tmp dir.**

## Custom test runner
Tests run under `tools/test_runner.zig` (configured via `build.zig` `test_runner` option). Before any test runs it creates a throwaway home under `$TMPDIR` and points `HOME`, `USERPROFILE` and `XDG_STATE_HOME`/`XDG_DATA_HOME`/`XDG_CACHE_HOME` at it, sets `ZCODE_KEYCHAIN_BACKEND=file`, and clears `XDG_CONFIG_HOME`, `CLAUDE_CONFIG_DIR`, `ZCODE_SESSIONS_DIR`, `ZCODE_MANAGED_CONFIG`, `ZCODE_MANAGED_SETTINGS_JSON` and `ZCODE_MEMORY_PATH_OVERRIDE`; it re-applies all of that before every test (many tests `defer unsetenv("HOME")`), refuses to run if `HOME` would still be the passwd home, and deletes the home afterwards (`ZCODE_TEST_KEEP_HOME=1` keeps it). No test reads or writes the developer's real state. It installs `rt.io`/`rt.gpa`, prints `RUN: <name>` before each test for hang diagnostics, and implements `testing.fuzz`: the seed corpus is always replayed, and with `ZCODE_FUZZ_DURATION_SECONDS` set it keeps generating inputs until that budget is spent (`src/core/fuzz_budget.zig` holds the arithmetic; `zig build fuzz-core|fuzz-mcp|fuzz-tools` are the per-target steps `.github/workflows/fuzz.yml` calls).

**Never build a fuzz harness with a bare `zig test src/<dir>/fuzz_tests.zig`.** That roots the module at `src/<dir>/`, so every `@import("../core/...")` is an "import of file outside module path" error, and the `zcode_runtime` module is never configured. Go through `zig build`.

## Before you push
`CONTRIBUTING.md`'s "Pre-push checks" section is the full gate set, in the order CI runs it. `scripts/ci/check_ci_gates.sh` is the meta-gate that fails when a documented gate script is missing, unwired, skipped per-OS, or pinned to the wrong Zig version.

## 0.17 gotchas hit during migration
Full detail and the migration rules live in `docs/MIGRATION_0.17.md`. The short list:

- **`**` is gone.** Array repeat becomes `@splat` (the result type must be known — annotate the `var`/`const` if it isn't). String repeat has no builtin: use `core/comptime_str.zig`'s `repeat("x", 400)`, which is the single place in the tree that knows the comptime trick. The parse error reads `binary operator '*' has whitespace on one side, but not the other`, which is misleading — it is not a formatting complaint.
- **Run `zig fmt` before hand-editing.** 0.17's formatter does deprecation fixups: it rewrote `@intFromEnum` → `@backingInt` and `@enumFromInt(x)` → `@fromBackingInt(@intCast(x))` tree-wide.
- **`b.args` is gone** (configurer/maker split). `if (b.args) |a| run_cmd.addArgs(a);` → `run_cmd.addPassthruArgs();`. Overriding the *build* runner is no longer possible; the **test** runner option on `addTest` is unchanged.
- **`std.testing.allocator_instance` is `undefined`** and must be initialised by the test runner — it is a `SafeAllocator` now, not a defaulted `DebugAllocator`. Miss it and every test segfaults in `SafeAllocator.alloc`. `tools/test_runner.zig` also initialises `testing.io_instance` and `testing.environ`, and takes `std.process.Init.Minimal` to get `args`/`environ`.
- **`@typeInfo` is struct-of-arrays.** `std.meta.fields(T)` is a `@compileError`; use `@typeInfo(T).@"struct"` and iterate `field_names` / `field_types` together (or `field_values` for enums).
- `std.EnumSet(T).initEmpty()` → `.empty`; `initFull()` → `.full`.
- `Allocator.dupeZ(T, m)` → `Allocator.dupeSentinel(T, m, 0)`.
- `std.ascii.indexOfIgnoreCase` → `findIgnoreCase`.
- **`uri.getHost(&buf)` → `std.Io.net.HostName.fromUri(uri, &buf)`, and it now validates.** Behaviour change: a malformed or over-long host used to be `unreachable`, and is now `error.InvalidHostName` / `error.NameTooLong`.
- `rsa.PKCS1v1_5Signature.verify` takes the signature by pointer (`&sig`).
- Deprecated but still working, so on borrowed time: `std.fmt.allocPrint(gpa, …)` (→ `gpa.print`), `std.mem.indexOf*` (→ `find*`), `std.heap.DebugAllocator` (→ `SafeAllocator`), `@import("builtin").os` (→ `.target.os`), `std.builtin` (→ `std.lang`).

## 0.16 gotchas hit during migration
- `Child.kill(io)` reaps the child internally. Do **not** call `wait()` after — it asserts `id != null` and panics.
- `readFileAlloc(.limited(N))` returns `error.StreamTooLong`, not `error.FileTooBig`.
- `readPositionalAll(file, io, buf, 0)` in a loop reads byte 0 forever. Track offset across iterations. For pipes use `readStreaming(io, &.{&buf})` since pread is ESPIPE on pipes.
- `std.process.Child.init` is gone; use `std.process.run(allocator, io, opts)` (one-shot) or `std.process.spawn(io, opts)` (long-lived).
- `std.process.getEnvMap(alloc)` is gone; use `std.process.Environ.Map.init(alloc)` (empty) or accept `init.environ_map`.
- `Environ.Map.remove` is gone; use `swapRemove`.
- `Child.Cwd` is a union: pass `.{ .path = "..." }`, not a raw string.
- `Io.Timeout.duration` wraps `Io.Clock.Duration` which has `{ .raw, .clock }` fields.
- `std.fs.path.relative` now takes `(gpa, cwd, environ_map, from, to)` — 5 args.
- File ObjectMap.put after parse: take `&parsed.value.object` by pointer (a value copy desyncs entries pointer on realloc).

## Version Bumping
**Bump the patch number in `build.zig.zon` (`.version = "X.Y.Z"`) for every change.** `build.zig` reads that value and appends the git short-hash automatically, so the user-facing version is always `X.Y.Z+<hash>` (plus `.dirty` on a modified tree) with no manual hash work.

Do not hand-write a version anywhere else, and do not reach for `-Dapp_version_override` to work around a stale stamp — the stamp is no longer stale. The git part is produced by `tools/version_stamp.zig`, which `build.zig` runs as a **make-phase** step with `has_side_effects = true`, so it re-reads git on every `zig build`; the manifest stays the single source of `X.Y.Z`. It cannot be computed in `build.zig` itself: 0.17 caches the configure phase, and neither HEAD's hash nor the dirty flag can be declared as a configure input (`b.dependOnFileContents` covers `build.zig.zon` and `CHANGELOG.md`, which can). That file's doc comment has the full reasoning; read it before changing `versionSourceFile` in `build.zig`. `-Dapp_version_override` is the release/reproducible-build path and must keep bypassing git entirely.

## Install After Build
**ALWAYS build the release binary and install it on the user's machine after every change:**
``` 
zig build -Doptimize=ReleaseFast
rm -f ~/.local/bin/zcode && cp zig-out/bin/zcode ~/.local/bin/zcode
```
The user expects the latest version to be running locally after every task.

**macOS footgun:** `cp` overwriting the existing binary IN PLACE can invalidate its ad-hoc code signature, so the next run is SIGKILLed ("Killed: 9", exit 137) with zero output -- even for `zcode version`. Always `rm -f` the destination first (or install via a temp file + `mv`) so a fresh inode gets the valid signature.
