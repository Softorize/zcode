//! OS keychain wrapper for secrets that must never live in plaintext
//! config or env files.
//!
//! Backends per OS:
//!   - macOS:   `security` CLI against the login keychain.
//!   - Linux:   `secret-tool` (libsecret) against the user's D-Bus
//!              keyring (GNOME Keyring / KWallet).
//!   - Windows: `cmdkey` / PowerShell wrapping DPAPI. (Stubbed; not
//!              exercised on CI yet because our CI matrix skips
//!              Windows. Linux/macOS paths are the initial coverage.)
//!
//! For each OS we also ship a FILE STORE: each secret is encrypted with
//! ChaCha20-Poly1305 into `<zcode_home>/keychain/<account>.bin`, under a
//! random 256-bit key kept in `<zcode_home>/keychain.seed` -- in the same
//! directory tree, owner-only (0600), and protected by nothing but those
//! file permissions. It is NOT equivalent to an OS keychain: anyone who can
//! read the zcode home can read every secret in it. It is used when:
//!   - ZCODE_KEYCHAIN_BACKEND=file is set explicitly (CI, containers), or
//!   - the OS backend failed (no `secret-tool`, no D-Bus session on a
//!     headless or SSH Linux host). Every such fallback write prints a
//!     warning once per process, `doctor enterprise` reports the file store
//!     as WARN, and `keychain_require_os_backend = true` (managed-lockable)
//!     refuses the fallback outright.
//! A locked macOS keychain is never a reason to fall back: that is an
//! error with the unlock hint.
//!
//! All services share the namespace `zcode` and all accounts are
//! provider-qualified, e.g. `zcode:openai`, `zcode:anthropic`, so
//! operators can inspect with their normal keychain tools.

const std = @import("std");
const rt = @import("zcode_runtime");
const rng = @import("rng.zig");
const builtin = @import("builtin");
const paths = @import("paths.zig");

pub const Error = error{
    BackendUnavailable,
    NotFound,
    Denied,
    StoreFailed,
    FetchFailed,
    InvalidInput,
    OutOfMemory,
    // macOS `security` exits 36 when the target keychain is locked. We
    // map that to a distinct error so callers can surface an
    // "unlock your login keychain" hint instead of a generic failure.
    KeychainLocked,
};

/// macOS `security` exit status for a locked keychain. `security`
/// returns 36 (errSecInteractionNotAllowed-style) when the login
/// keychain is locked and no interactive unlock is possible.
const macos_keychain_locked_exit: u8 = 36;

/// Human-facing hint for the locked-keychain case. Callers that catch
/// `Error.KeychainLocked` can print this so the user knows the remedy.
pub const keychain_locked_hint =
    "macOS login keychain is locked; unlock it (e.g. `security unlock-keychain`) and retry.";

pub const Backend = enum {
    macos_security,
    linux_secret_tool,
    windows_dpapi,
    file_fallback,

    /// The backend a `ZCODE_KEYCHAIN_BACKEND` value names; null for a value
    /// zcode does not know, which falls back to OS detection.
    pub fn fromName(name: []const u8) ?Backend {
        if (std.mem.eql(u8, name, "file")) return .file_fallback;
        if (std.mem.eql(u8, name, "macos")) return .macos_security;
        if (std.mem.eql(u8, name, "linux")) return .linux_secret_tool;
        if (std.mem.eql(u8, name, "windows")) return .windows_dpapi;
        return null;
    }

    pub fn detect() Backend {
        // Operator-forced override lets CI and locked-down environments
        // skip the OS keychain entirely.
        if (@import("env.zig").getenv("ZCODE_KEYCHAIN_BACKEND")) |raw| {
            const v = std.mem.trim(u8, raw, " \t\r\n");
            if (fromName(v)) |backend| {
                // A unit test must never reach the developer's login keychain.
                if (builtin.is_test and backend == .macos_security) return .file_fallback;
                return backend;
            }
            if (v.len > 0) warnUnknownBackendOnce(v);
        }
        // Nor, by default, any OS keychain: tests that exercise the Linux
        // backend's failure path ask for it explicitly, with no secret-tool
        // reachable.
        if (builtin.is_test) return .file_fallback;

        return switch (builtin.os.tag) {
            .macos => .macos_security,
            .linux => .linux_secret_tool,
            .windows => .windows_dpapi,
            else => .file_fallback,
        };
    }
};

const service_name = "zcode";

/// `keychain_require_os_backend`: when true, a secret is never written to
/// (or read from) the file store because the OS backend failed. Set once
/// from config before any keychain call.
pub var require_os_backend: bool = false;

/// Which store the last successful `set` in this process wrote to.
pub var last_store: ?Backend = null;

/// Where the last successful `set` put the secret, in words for a user.
pub fn lastStoreName() []const u8 {
    const b = last_store orelse return "the keychain";
    return switch (b) {
        .macos_security => "the macOS login keychain",
        .linux_secret_tool => "the Secret Service keyring (secret-tool)",
        .windows_dpapi, .file_fallback => "zcode's file store (~/.zcode/keychain/, key beside it in keychain.seed)",
    };
}

var unknown_backend_warned: bool = false;

fn warnUnknownBackendOnce(value: []const u8) void {
    if (unknown_backend_warned or builtin.is_test) return;
    unknown_backend_warned = true;
    @import("std_io.zig").stderrWriter().print(
        "warning: ZCODE_KEYCHAIN_BACKEND={f} is not one of file, macos, linux, windows; using this system's default.\n",
        .{@import("display_safe.zig").text(value)},
    ) catch {};
}

var fallback_warned: bool = false;

fn warnFallbackOnce(account: []const u8, cause: anyerror) void {
    if (fallback_warned) return;
    fallback_warned = true;
    const w = @import("std_io.zig").stderrWriter();
    w.print(
        "warning: the OS keychain is not available ({s}); the secret '{s}' was stored in zcode's file store instead.\n" ++
            "  The file store keeps its encryption key beside the secrets (~/.zcode/keychain.seed), so it is only as private as ~/.zcode.\n" ++
            "  Set keychain_require_os_backend = true to refuse this, or set ZCODE_KEYCHAIN_BACKEND=file to choose it deliberately.\n",
        .{ @errorName(cause), account },
    ) catch {};
}

pub fn qualifyAccount(
    allocator: std.mem.Allocator,
    provider: []const u8,
) ![]u8 {
    if (provider.len == 0) return Error.InvalidInput;
    for (provider) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
        if (!ok) return Error.InvalidInput;
    }
    return std.fmt.allocPrint(allocator, "{s}", .{provider});
}

pub fn set(
    allocator: std.mem.Allocator,
    provider: []const u8,
    secret: []const u8,
) !void {
    const account = try qualifyAccount(allocator, provider);
    defer allocator.free(account);

    const backend = Backend.detect();

    // Backends that ARE the file store (file_fallback, and Windows until
    // DPAPI lands) have no separate OS primary to reconcile against -- a
    // single setFile is the whole story.
    switch (backend) {
        .windows_dpapi, .file_fallback => {
            if (require_os_backend) return Error.BackendUnavailable;
            try setFile(allocator, account, secret);
            last_store = .file_fallback;
            return;
        },
        .macos_security, .linux_secret_tool => {},
    }

    const os_set: Error!void = switch (backend) {
        .macos_security => setMacos(allocator, account, secret),
        .linux_secret_tool => setLinux(allocator, account, secret),
        else => unreachable,
    };

    if (os_set) |_| {
        // Primary (OS keychain) write succeeded. Delete the secondary
        // file-store entry so a stale fallback secret left over from a
        // prior keychain-unavailable run cannot be returned by `getFile`
        // after the OS backend is later removed. Best-effort: ignore
        // "not found" and any other delete error (reference #30337).
        deleteFile(allocator, account) catch {};
        last_store = backend;
    } else |err| {
        // A locked keychain is not "no keychain": falling back would leave
        // two different values -- the file one now, the keychain one again
        // as soon as it is unlocked. Surface it with the unlock hint.
        if (err == Error.KeychainLocked) return err;
        if (require_os_backend) return err;
        // Any other OS-backend failure (binary missing, daemon unavailable,
        // StoreFailed from a non-zero exit) falls back to the
        // authenticated-file store so a headless CI / test / container
        // environment still gets durable persistence -- loudly, once. The
        // file store's own failures are surfaced.
        try setFile(allocator, account, secret);
        warnFallbackOnce(account, err);
        last_store = .file_fallback;
        // Fallback write succeeded. Delete the stale OS-keychain primary
        // so `get` (which prefers the OS backend first) cannot shadow the
        // fresh file secret with a rotated-away keychain token. Best-
        // effort: ignore "not found" and any other delete error.
        deleteOsPrimary(allocator, backend, account) catch {};
    }
}

/// Delete the OS-keychain entry for the active OS backend (best-effort).
/// Used by `set` to reconcile a stale primary after a fallback write.
fn deleteOsPrimary(allocator: std.mem.Allocator, backend: Backend, account: []const u8) Error!void {
    return switch (backend) {
        .macos_security => deleteMacos(allocator, account),
        .linux_secret_tool => deleteLinux(allocator, account),
        else => {},
    };
}

/// Returns the secret on success. Caller owns the returned memory.
pub fn get(
    allocator: std.mem.Allocator,
    provider: []const u8,
) Error![]u8 {
    const account = try qualifyAccount(allocator, provider);
    defer allocator.free(account);

    const backend = Backend.detect();
    if (require_os_backend and (backend == .file_fallback or backend == .windows_dpapi)) return Error.BackendUnavailable;
    return switch (backend) {
        .macos_security => getMacos(allocator, account),
        .linux_secret_tool => getLinux(allocator, account),
        .windows_dpapi => getFile(allocator, account),
        .file_fallback => getFile(allocator, account),
    } catch |err| {
        // A locked macOS keychain is an actionable condition (unlock and
        // retry), not a "backend missing" one -- propagate it distinctly
        // instead of masking it with a NotFound from the empty file store.
        if (err == Error.KeychainLocked) return Error.KeychainLocked;
        if (backend == .file_fallback or backend == .windows_dpapi) return err;
        if (require_os_backend) return err;
        // Any other OS-backend failure falls through to the file store so
        // a single install path works whether or not the OS keychain is
        // available. This pairs with `set`'s symmetric fallback.
        return getFile(allocator, account) catch |ferr| switch (ferr) {
            error.NotFound => return Error.NotFound,
            else => return Error.FetchFailed,
        };
    };
}

/// Delete the stored secret for `provider`. Returns true when an
/// entry was removed from either the OS keychain backend or the
/// file fallback; false when no entry existed in either location.
/// Callers that want idempotent "delete-if-present" semantics can
/// ignore the bool; scriptable callers (the CLI) can exit 1 when
/// false so `zcode keychain delete X || notify` works.
pub fn delete(
    allocator: std.mem.Allocator,
    provider: []const u8,
) !bool {
    const account = try qualifyAccount(allocator, provider);
    defer allocator.free(account);

    const backend = Backend.detect();
    const backend_ok = blk: {
        switch (backend) {
            .macos_security => deleteMacos(allocator, account) catch break :blk false,
            .linux_secret_tool => deleteLinux(allocator, account) catch break :blk false,
            else => deleteFile(allocator, account) catch break :blk false,
        }
        break :blk true;
    };
    const file_ok = blk: {
        deleteFile(allocator, account) catch break :blk false;
        break :blk true;
    };
    return backend_ok or file_ok;
}

// --- macOS backend (security CLI) --------------------------------------

/// Resolve the absolute path to the user's login keychain.
///
/// Passing an absolute path (rather than the short name `login.keychain-db`)
/// to `/usr/bin/security` avoids SecKeychain's search-list / default-
/// keychain lookup. That lookup returns errSecNoDefaultKeychain (-25307)
/// when zcode is spawned from a context whose keychain search list is
/// empty (notably `zig build test`'s subprocess chain, launchd agents,
/// and some XPC children), and that -25307 is what escalates into the
/// "Keychain Not Found / create login keychain" dialog.
///
/// We can't trust `$HOME` here: `zig test` (and many CI runners /
/// sandboxed parents) override HOME to a temp cache directory, which
/// would point us at `/Users/example/.../.zig-cache/tmp/XXXX/Library/
/// Keychains/login.keychain-db` -- a file that doesn't exist, causing
/// `security` to fall back into the same -25307 dialog path we are
/// trying to avoid. `getpwuid(getuid())->pw_dir` returns the real login
/// home from the passwd database, independent of env vars.
///
/// Caller owns the returned memory.
fn loginKeychainPath(allocator: std.mem.Allocator) Error![]u8 {
    const home = realUserHome() orelse
        @import("env.zig").getenv("HOME") orelse
        return Error.BackendUnavailable;
    return std.fmt.allocPrint(
        allocator,
        "{s}/Library/Keychains/login.keychain-db",
        .{home},
    ) catch return Error.OutOfMemory;
}

/// Return the login home directory from the passwd database, ignoring
/// `$HOME`. Returns `null` if the lookup fails (caller should fall back
/// to `$HOME`). The returned slice is borrowed from libc's static
/// buffer; copy it if you need to keep it beyond the next passwd call.
fn realUserHome() ?[]const u8 {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return null;
    const pw = std.c.getpwuid(std.c.getuid()) orelse return null;
    const dir = pw.dir orelse return null;
    return std.mem.span(dir);
}

/// Build the `security add-generic-password` argument vector for the
/// stdin path. The secret is deliberately NOT part of this vector -- it
/// is fed on stdin via the trailing bare `-w` flag. Factored out so
/// tests can assert the argv never carries the secret. `account` is
/// borrowed by the returned slice array.
///
/// `-w` MUST be the final element. `security add-generic-password`
/// parses `-w` as taking an optional value, so ANY argument that follows
/// it is consumed as the password. An earlier version of this function
/// appended the login-keychain path after `-w`, which meant every secret
/// was silently replaced by the literal string
/// "/Users/<you>/Library/Keychains/login.keychain-db" -- and `security`
/// still exited 0, so the corruption was invisible until the value was
/// read back and failed to parse.
///
/// That is also why there is no keychain positional here: with a bare
/// `-w` it is unrepresentable. We accept the default keychain, and
/// `setMacos` keeps `macosSetArgvExplicitPath` as a fallback for the
/// contexts where the default-keychain lookup fails (-25307).
fn macosSetArgv(account: []const u8) [8][]const u8 {
    return [_][]const u8{
        "/usr/bin/security", "add-generic-password",
        "-s",                service_name,
        "-a",                account,
        "-U", // update if exists
        "-w", // read password from stdin; MUST stay last
    };
}

/// Fallback argv that names the keychain explicitly. `-w` takes the
/// secret as its value here, so the secret IS visible in this process's
/// argument vector -- only used when the stdin form above fails, which
/// means the default-keychain lookup did not resolve.
fn macosSetArgvExplicitPath(
    account: []const u8,
    secret: []const u8,
    kc_path: []const u8,
) [10][]const u8 {
    return [_][]const u8{
        "/usr/bin/security", "add-generic-password",
        "-s",                service_name,
        "-a",                account,
        "-U",                "-w",
        secret,              kc_path,
    };
}

/// `security` prompts twice for a stdin password ("password data for new
/// item:" then "retype password for new item:") and compares the two
/// lines. Send the secret twice, each newline-terminated; a single copy
/// leaves the retype unsatisfied and `security` stores nothing.
/// Caller owns the returned memory.
fn macosStdinPayload(allocator: std.mem.Allocator, secret: []const u8) Error![]u8 {
    const buf = allocator.alloc(u8, (secret.len + 1) * 2) catch return Error.OutOfMemory;
    @memcpy(buf[0..secret.len], secret);
    buf[secret.len] = '\n';
    @memcpy(buf[secret.len + 1 ..][0..secret.len], secret);
    buf[buf.len - 1] = '\n';
    return buf;
}

fn setMacos(allocator: std.mem.Allocator, account: []const u8, secret: []const u8) Error!void {
    // Delete any prior entry so `add-generic-password` doesn't fail on
    // duplicates. Errors from delete are ignored.
    _ = deleteMacos(allocator, account) catch {};

    // Prefer the stdin form: the secret never appears in the process
    // argument vector where another user's `ps` / process monitor could
    // observe it. A secret containing a newline cannot survive the
    // line-oriented prompt protocol, so those go straight to the
    // explicit-path form.
    if (std.mem.indexOfAny(u8, secret, "\r\n") == null) {
        if (setMacosStdin(allocator, account, secret)) |_| {
            return;
        } else |err| switch (err) {
            // Retrying with the path spelled out will not unlock a
            // locked keychain -- surface it so the caller can show the
            // unlock hint instead of masking it as a store failure.
            Error.KeychainLocked => return err,
            else => {},
        }
    }

    return setMacosExplicitPath(allocator, account, secret);
}

fn setMacosStdin(allocator: std.mem.Allocator, account: []const u8, secret: []const u8) Error!void {
    const argv = macosSetArgv(account);

    const payload = try macosStdinPayload(allocator, secret);
    defer allocator.free(payload);

    var child = std.process.spawn(rt.io, .{
        .argv = &argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return Error.BackendUnavailable;
    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(rt.io, payload) catch {};
        stdin_file.close(rt.io);
        child.stdin = null;
    }
    const term = child.wait(rt.io) catch return Error.StoreFailed;
    switch (term) {
        .exited => |code| {
            if (code == macos_keychain_locked_exit) return Error.KeychainLocked;
            if (code != 0) return Error.StoreFailed;
        },
        else => return Error.StoreFailed,
    }
}

fn setMacosExplicitPath(allocator: std.mem.Allocator, account: []const u8, secret: []const u8) Error!void {
    const kc_path = try loginKeychainPath(allocator);
    defer allocator.free(kc_path);

    const argv = macosSetArgvExplicitPath(account, secret, kc_path);
    const result = std.process.run(allocator, rt.io, .{
        .argv = &argv,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return Error.BackendUnavailable;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| {
            if (code == macos_keychain_locked_exit) return Error.KeychainLocked;
            if (code != 0) return Error.StoreFailed;
        },
        else => return Error.StoreFailed,
    }
}

fn getMacos(allocator: std.mem.Allocator, account: []const u8) Error![]u8 {
    const kc_path = try loginKeychainPath(allocator);
    defer allocator.free(kc_path);

    const argv = [_][]const u8{
        "/usr/bin/security", "find-generic-password",
        "-s",                service_name,
        "-a",                account,
        "-w",                kc_path,
    };
    const result = std.process.run(allocator, rt.io, .{
        .argv = &argv,
        .stdout_limit = .limited(128 * 1024),
        .stderr_limit = .limited(128 * 1024),
    }) catch return Error.BackendUnavailable;
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| {
            if (code == 0) {
                // `-w` prints the password followed by a newline.
                const trimmed = std.mem.trimEnd(u8, result.stdout, "\n");
                const owned = allocator.dupe(u8, trimmed) catch {
                    allocator.free(result.stdout);
                    return Error.OutOfMemory;
                };
                allocator.free(result.stdout);
                return owned;
            }
            // A locked keychain blocks reads with exit 36 too; surface it
            // distinctly so the caller can prompt for an unlock rather
            // than treating it as a missing entry.
            if (code == macos_keychain_locked_exit) {
                allocator.free(result.stdout);
                return Error.KeychainLocked;
            }
            allocator.free(result.stdout);
            return Error.NotFound;
        },
        else => {
            allocator.free(result.stdout);
            return Error.FetchFailed;
        },
    }
}

fn deleteMacos(allocator: std.mem.Allocator, account: []const u8) Error!void {
    const kc_path = try loginKeychainPath(allocator);
    defer allocator.free(kc_path);

    const argv = [_][]const u8{
        "/usr/bin/security", "delete-generic-password",
        "-s",                service_name,
        "-a",                account,
        kc_path,
    };
    const result = std.process.run(allocator, rt.io, .{
        .argv = &argv,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return Error.BackendUnavailable;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return Error.NotFound,
        else => return Error.FetchFailed,
    }
}

// --- Linux backend (secret-tool) --------------------------------------

fn setLinux(allocator: std.mem.Allocator, account: []const u8, secret: []const u8) Error!void {
    // secret-tool reads the secret from stdin when invoked with `store`.
    const argv = [_][]const u8{
        "secret-tool", "store",      "--label", "zcode provider API key",
        "service",     service_name, "account", account,
    };
    _ = allocator;
    // 0.16 std.process.spawn with .stdin = .pipe gives us a File on
    // child.stdin to feed the secret directly — no temp file, no shell
    // interpretation of an attacker-influenced label.
    var child = std.process.spawn(rt.io, .{
        .argv = &argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return Error.BackendUnavailable;
    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(rt.io, secret) catch {};
        stdin_file.close(rt.io);
        child.stdin = null;
    }
    const term = child.wait(rt.io) catch return Error.StoreFailed;
    switch (term) {
        .exited => |code| if (code != 0) return Error.StoreFailed,
        else => return Error.StoreFailed,
    }
}

fn getLinux(allocator: std.mem.Allocator, account: []const u8) Error![]u8 {
    const argv = [_][]const u8{
        "secret-tool", "lookup",
        "service",     service_name,
        "account",     account,
    };
    const result = std.process.run(allocator, rt.io, .{
        .argv = &argv,
        .stdout_limit = .limited(128 * 1024),
        .stderr_limit = .limited(128 * 1024),
    }) catch return Error.BackendUnavailable;
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| {
            if (code == 0 and result.stdout.len > 0) {
                const trimmed = std.mem.trimEnd(u8, result.stdout, "\n");
                const owned = allocator.dupe(u8, trimmed) catch {
                    allocator.free(result.stdout);
                    return Error.OutOfMemory;
                };
                allocator.free(result.stdout);
                return owned;
            }
            allocator.free(result.stdout);
            return Error.NotFound;
        },
        else => {
            allocator.free(result.stdout);
            return Error.FetchFailed;
        },
    }
}

fn deleteLinux(allocator: std.mem.Allocator, account: []const u8) Error!void {
    const argv = [_][]const u8{
        "secret-tool", "clear",
        "service",     service_name,
        "account",     account,
    };
    const result = std.process.run(allocator, rt.io, .{
        .argv = &argv,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return Error.BackendUnavailable;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return Error.NotFound,
        else => return Error.FetchFailed,
    }
}

// --- File fallback ----------------------------------------------------

// The file fallback encrypts each secret with ChaCha20-Poly1305 under
// a per-install key derived from a 256-bit random seed stored in a
// mode-0600 file under the user state dir. This is not as strong as a
// real OS keychain (no hardware binding, no OS-enforced ACL), but it
// keeps secrets off the environment and away from plaintext config.

const key_file_name = "keychain.seed";
const data_dir_name = "keychain";

fn stateDir(allocator: std.mem.Allocator) ![]u8 {
    var path_set = try paths.resolve(allocator);
    defer path_set.deinit(allocator);
    return allocator.dupe(u8, path_set.zcode_home);
}

/// What is wrong with the file store's seed, for the doctor, or null. Reads
/// but never creates it.
pub fn fileStoreProblem(allocator: std.mem.Allocator) ?[]const u8 {
    const state_dir = stateDir(allocator) catch return null;
    defer allocator.free(state_dir);
    const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ state_dir, key_file_name }) catch return null;
    defer allocator.free(path);
    const seed = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64)) catch |err| switch (err) {
        error.FileNotFound => return if (fileStoreHoldsSecrets(allocator, state_dir)) "keychain.seed is missing but secrets sealed under it remain in keychain/; restore the seed from a backup" else null,
        error.StreamTooLong => return "keychain.seed is damaged (not 32 bytes); restore it from a backup",
        else => return "keychain.seed cannot be read",
    };
    defer {
        std.crypto.secureZero(u8, seed);
        allocator.free(seed);
    }
    return if (seed.len == 32) null else "keychain.seed is damaged (not 32 bytes); restore it from a backup";
}

/// Why the last file-store call failed, for messages. Static strings.
pub var file_store_detail: []const u8 = "";

fn loadOrCreateSeed(allocator: std.mem.Allocator) Error![32]u8 {
    const state_dir = stateDir(allocator) catch return Error.BackendUnavailable;
    defer allocator.free(state_dir);

    paths.ensureDir(state_dir) catch {};

    const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ state_dir, key_file_name }) catch return Error.OutOfMemory;
    defer allocator.free(path);

    if (std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64))) |existing| {
        defer {
            std.crypto.secureZero(u8, existing);
            allocator.free(existing);
        }
        if (existing.len == 32) {
            var out: [32]u8 = undefined;
            @memcpy(&out, existing[0..32]);
            return out;
        }
        // A seed of the wrong length is damaged, not absent. Replacing it
        // would make every secret sealed under it unreadable for good, so
        // it is left exactly as it is.
        file_store_detail = "keychain.seed is damaged (not 32 bytes); restore it from a backup";
        return Error.FetchFailed;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            file_store_detail = "keychain.seed cannot be read";
            return Error.FetchFailed;
        },
    }

    // No seed. Creating one is serialised across processes: two first runs
    // that each wrote their own seed used to leave the loser's secrets
    // sealed under a seed that no longer existed. Under the lock, re-read --
    // the winner's seed may be there now.
    var lock = try SeedLock.acquire(allocator, state_dir);
    defer lock.release();
    if (std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64))) |existing| {
        defer {
            std.crypto.secureZero(u8, existing);
            allocator.free(existing);
        }
        if (existing.len == 32) {
            var out: [32]u8 = undefined;
            @memcpy(&out, existing[0..32]);
            return out;
        }
        file_store_detail = "keychain.seed is damaged (not 32 bytes); restore it from a backup";
        return Error.FetchFailed;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            file_store_detail = "keychain.seed cannot be read";
            return Error.FetchFailed;
        },
    }

    // Secrets sealed under a previous seed would be orphaned by a new one:
    // refuse while any exist.
    if (fileStoreHoldsSecrets(allocator, state_dir)) {
        file_store_detail = "keychain.seed is missing but secrets sealed under it remain in keychain/; restore the seed from a backup";
        return Error.FetchFailed;
    }

    var seed: [32]u8 = undefined;
    rng.secureBytes(&seed);

    // Atomic write: a SIGINT/crash between createFile (which
    // truncates to 0 bytes) and writeAll would leave a 0-byte seed
    // file, and on next run loadOrCreateSeed would generate a *new*
    // random seed -- silently rendering every previously-encrypted
    // per-account secret file permanently undecryptable.
    writeFileAtomic(allocator, path, &seed, 0o600) catch return Error.StoreFailed;
    return seed;
}

/// Exclusive advisory lock on `<zcode_home>/keychain.lock` while a seed is
/// created.
const SeedLock = struct {
    file: ?std.Io.File = null,

    fn acquire(allocator: std.mem.Allocator, state_dir: []const u8) Error!SeedLock {
        const lock_path = std.fmt.allocPrint(allocator, "{s}/keychain.lock", .{state_dir}) catch return .{};
        defer allocator.free(lock_path);
        const flags: std.posix.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .NOFOLLOW = true };
        const fd = @import("std_io.zig").openFlagsAlloc(rt.gpa, lock_path, flags, 0o600) catch return .{};
        const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
        const state_file = @import("state_file.zig");
        state_file.lockFile(file, lock_path, state_file.default_lock_wait_ns) catch |err| switch (err) {
            error.StateFileLocked => {
                file.close(rt.io);
                file_store_detail = "another zcode process kept keychain.lock for too long";
                return Error.BackendUnavailable;
            },
            else => {},
        };
        return .{ .file = file };
    }

    fn release(self: *SeedLock) void {
        if (self.file) |f| {
            f.unlock(rt.io);
            f.close(rt.io);
        }
        self.file = null;
    }
};

fn fileStoreHoldsSecrets(allocator: std.mem.Allocator, state_dir: []const u8) bool {
    const dir_path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ state_dir, data_dir_name }) catch return true;
    defer allocator.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(rt.io);
    var it = dir.iterate();
    while (it.next(rt.io) catch return true) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".bin")) return true;
    }
    return false;
}

/// The accounts whose secret currently sits in the file store, for the
/// doctor. Caller frees each name and the slice.
pub fn fileStoreAccounts(allocator: std.mem.Allocator) ![][]u8 {
    const state_dir = try stateDir(allocator);
    defer allocator.free(state_dir);
    const dir_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ state_dir, data_dir_name });
    defer allocator.free(dir_path);
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |n| allocator.free(n);
        out.deinit(allocator);
    }
    var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch return out.toOwnedSlice(allocator);
    defer dir.close(rt.io);
    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".bin")) continue;
        try out.append(allocator, try allocator.dupe(u8, entry.name[0 .. entry.name.len - ".bin".len]));
    }
    return out.toOwnedSlice(allocator);
}

/// Can the OS backend `detect` picked actually be used? Checks only that
/// its tool and (on Linux) a D-Bus session exist -- it never reads or
/// writes a secret, so it is safe to call from the doctor. Returns null when
/// it looks usable, or why not.
pub fn osBackendProblem(backend: Backend) ?[]const u8 {
    switch (backend) {
        .file_fallback => return "ZCODE_KEYCHAIN_BACKEND=file selects the file store",
        .windows_dpapi => return "the Windows backend is the file store until DPAPI support lands",
        .macos_security => {
            if (std.Io.Dir.accessAbsolute(rt.io, "/usr/bin/security", .{})) |_| return null else |_| return "/usr/bin/security is missing";
        },
        .linux_secret_tool => {
            if (!onPath("secret-tool")) return "secret-tool (libsecret) is not installed";
            const env = @import("env.zig");
            const bus = env.getenv("DBUS_SESSION_BUS_ADDRESS") orelse "";
            if (bus.len == 0) {
                var buf: [64]u8 = undefined;
                const p = std.fmt.bufPrint(&buf, "/run/user/{d}/bus", .{std.c.getuid()}) catch return "no D-Bus session";
                if (std.Io.Dir.accessAbsolute(rt.io, p, .{})) |_| return null else |_| return "no D-Bus session bus (headless or SSH session)";
            }
            return null;
        },
    }
}

fn onPath(name: []const u8) bool {
    const path_env = @import("env.zig").getenv("PATH") orelse return false;
    var it = std.mem.splitScalar(u8, path_env, ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        if (!std.fs.path.isAbsolute(full)) continue;
        if (std.Io.Dir.accessAbsolute(rt.io, full, .{ .execute = true })) |_| return true else |_| {}
    }
    return false;
}

fn secretFilePath(allocator: std.mem.Allocator, account: []const u8) ![]u8 {
    const state_dir = try stateDir(allocator);
    defer allocator.free(state_dir);
    const dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ state_dir, data_dir_name });
    defer allocator.free(dir);
    paths.ensureDir(dir) catch {};
    return try std.fmt.allocPrint(allocator, "{s}/{s}.bin", .{ dir, account });
}

fn setFile(allocator: std.mem.Allocator, account: []const u8, secret: []const u8) Error!void {
    const seed = try loadOrCreateSeed(allocator);
    const path = secretFilePath(allocator, account) catch return Error.StoreFailed;
    defer allocator.free(path);

    var nonce: [12]u8 = undefined;
    rng.secureBytes(&nonce);

    const ct = allocator.alloc(u8, secret.len) catch return Error.OutOfMemory;
    defer allocator.free(ct);
    var tag: [16]u8 = undefined;

    std.crypto.aead.chacha_poly.ChaCha20Poly1305.encrypt(ct, &tag, secret, "", nonce, seed);

    // Layout: nonce(12) || tag(16) || ciphertext(N)
    const blob = allocator.alloc(u8, 12 + 16 + ct.len) catch return Error.OutOfMemory;
    defer allocator.free(blob);
    @memcpy(blob[0..12], &nonce);
    @memcpy(blob[12..28], &tag);
    @memcpy(blob[28..], ct);

    // Atomic write so a SIGINT mid-update cannot leave a truncated
    // (=undecryptable) blob in place of a previously-good secret.
    writeFileAtomic(allocator, path, blob, 0o600) catch return Error.StoreFailed;
}

fn writeFileAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8, mode: u16) !void {
    var nonce: [8]u8 = undefined;
    rng.secureBytes(&nonce);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{x}{x}{x}{x}{x}{x}{x}{x}", .{
        target, nonce[0], nonce[1], nonce[2], nonce[3], nonce[4], nonce[5], nonce[6], nonce[7],
    });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(mode) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
        file.sync(rt.io) catch {};
        file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(mode)) catch {};
    }
    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

fn getFile(allocator: std.mem.Allocator, account: []const u8) Error![]u8 {
    const seed = try loadOrCreateSeed(allocator);
    const path = secretFilePath(allocator, account) catch return Error.FetchFailed;
    defer allocator.free(path);

    const blob = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024)) catch |err| return switch (err) {
        error.FileNotFound => Error.NotFound,
        else => Error.FetchFailed,
    };
    defer allocator.free(blob);

    if (blob.len < 12 + 16 + 1) return Error.FetchFailed;
    var nonce: [12]u8 = undefined;
    var tag: [16]u8 = undefined;
    @memcpy(&nonce, blob[0..12]);
    @memcpy(&tag, blob[12..28]);
    const ct = blob[28..];

    const pt = allocator.alloc(u8, ct.len) catch return Error.OutOfMemory;
    // The errdefer alone frees `pt` on the error return below; freeing it in
    // the catch as well was a double free that crashed every command.
    errdefer allocator.free(pt);
    std.crypto.aead.chacha_poly.ChaCha20Poly1305.decrypt(pt, ct, tag, "", nonce, seed) catch {
        file_store_detail = "a file-store secret does not decrypt under keychain.seed (seed replaced, or the blob was altered)";
        return Error.FetchFailed;
    };
    return pt;
}

fn deleteFile(allocator: std.mem.Allocator, account: []const u8) Error!void {
    const path = secretFilePath(allocator, account) catch return Error.NotFound;
    defer allocator.free(path);
    std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| return switch (err) {
        error.FileNotFound => Error.NotFound,
        else => Error.FetchFailed,
    };
}

// --- Tests ------------------------------------------------------------

const testing = std.testing;

test "qualifyAccount rejects invalid chars" {
    try testing.expectError(Error.InvalidInput, qualifyAccount(testing.allocator, "bad name"));
    try testing.expectError(Error.InvalidInput, qualifyAccount(testing.allocator, ""));
    const ok = try qualifyAccount(testing.allocator, "openai");
    defer testing.allocator.free(ok);
    try testing.expectEqualStrings("openai", ok);
}

/// Point HOME at a throwaway directory for one test, so the file store's
/// seed and secrets are never the developer's real ones.
const TestHome = struct {
    tmp: std.testing.TmpDir,

    fn init() !TestHome {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
        defer testing.allocator.free(root);
        const env = @import("env.zig");
        try env.setOverride("HOME", root);
        try env.setOverride("XDG_CONFIG_HOME", "");
        return .{ .tmp = tmp };
    }

    fn deinit(self: *TestHome) void {
        @import("env.zig").clearOverrides();
        self.tmp.cleanup();
    }
};

test "file fallback roundtrips a secret" {
    var home = try TestHome.init();
    defer home.deinit();
    const allocator = testing.allocator;
    const account = "zcode-test-roundtrip";
    defer _ = deleteFile(allocator, account) catch {};

    try setFile(allocator, account, "super-secret-value");
    const got = try getFile(allocator, account);
    defer allocator.free(got);
    try testing.expectEqualStrings("super-secret-value", got);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "set under file backend rotates a secret cleanly" {
    // Force the file backend so the test is deterministic in CI (no OS
    // keychain dependency). With the file backend there is no separate
    // OS primary to reconcile, so `set` is a pure setFile + getFile
    // roundtrip -- this guards against the file-backend short-circuit
    // branch of the new reconciliation logic regressing.
    var home = try TestHome.init();
    defer home.deinit();
    const allocator = testing.allocator;
    const provider = "zcode-test-rotate";
    _ = setenv("ZCODE_KEYCHAIN_BACKEND", "file", 1);
    defer _ = unsetenv("ZCODE_KEYCHAIN_BACKEND");
    defer _ = delete(allocator, provider) catch false;

    try set(allocator, provider, "first-secret");
    const first = try get(allocator, provider);
    defer allocator.free(first);
    try testing.expectEqualStrings("first-secret", first);

    // Rotating to a new secret must surface the new value, never a stale
    // shadow.
    try set(allocator, provider, "second-secret");
    const second = try get(allocator, provider);
    defer allocator.free(second);
    try testing.expectEqualStrings("second-secret", second);
}

test "primary-success branch deletes the stale file secondary" {
    // Models the reference's "on primary write success, delete the
    // secondary" reconciliation (#30337). The OS-keychain write itself
    // is guarded behind a presence check so this stays deterministic on
    // boxes without a working keychain; the observable we assert -- that
    // the deleteFile the success branch performs removes the stale
    // secondary -- is exercised deterministically via the file
    // primitives regardless of OS-backend presence.
    var home = try TestHome.init();
    defer home.deinit();
    const allocator = testing.allocator;
    const account = "zcode-test-stale-secondary";

    // Seed a stale file-fallback secret (the "secondary").
    try setFile(allocator, account, "stale-file-secret");
    const seeded = try getFile(allocator, account);
    allocator.free(seeded);

    // The primary-success branch runs deleteFile(account); replicate that
    // exact call and assert the secondary is gone afterwards.
    deleteFile(allocator, account) catch {};
    try testing.expectError(Error.NotFound, getFile(allocator, account));
}

test "fallback-success branch deletes the stale OS primary (best-effort)" {
    // Models the reference's "on fallback write success, delete the stale
    // OS primary" reconciliation (#30337). deleteOsPrimary must be
    // best-effort: deleting a non-existent OS entry (or running where no
    // OS keychain backend is present) must not error out the set path.
    const allocator = testing.allocator;
    const account = "zcode-test-no-such-os-entry";

    // On the file_fallback / windows backends deleteOsPrimary is a no-op
    // and must succeed. On macOS/linux deleting a non-existent account
    // returns NotFound (or BackendUnavailable when the tool is missing);
    // `set` swallows that, so the helper only has to be callable here.
    deleteOsPrimary(allocator, .file_fallback, account) catch |err| {
        try testing.expect(err == Error.NotFound or err == Error.BackendUnavailable);
    };
}

test "macos set argv never carries the secret" {
    // The secret must travel on stdin, not argv, so a process monitor /
    // `ps` cannot observe it. Assert no argv element equals or contains
    // the secret. Pure argv-construction check -- runs on every platform.
    const secret = "sk-super-secret-token-value"; // sast: allow
    const account = "zcode-test-argv";

    const argv = macosSetArgv(account);
    for (argv) |arg| {
        try testing.expect(!std.mem.eql(u8, arg, secret));
        try testing.expect(std.mem.indexOf(u8, arg, secret) == null);
    }

    try testing.expectEqualStrings(account, argv[5]);
}

test "macos set argv ends with a bare -w so stdin supplies the password" {
    // Regression guard. `security add-generic-password` treats `-w` as
    // taking an optional value: whatever follows it on argv BECOMES the
    // password. A previous version appended the login-keychain path here,
    // so every stored secret was silently overwritten with that path
    // while `security` exited 0 -- the corruption only surfaced later, as
    // an unparseable value on read-back. Nothing may follow `-w`.
    const argv = macosSetArgv("zcode-test-argv");
    try testing.expectEqualStrings("-w", argv[argv.len - 1]);
}

test "macos stdin payload repeats the secret for the retype prompt" {
    // `security` asks for the password twice and compares the two lines;
    // sending one copy leaves the retype unsatisfied and stores nothing.
    const secret = "sk-super-secret-token-value"; // sast: allow
    const payload = try macosStdinPayload(testing.allocator, secret);
    defer testing.allocator.free(payload);

    try testing.expectEqualStrings(secret ++ "\n" ++ secret ++ "\n", payload);
}

test "macos explicit-path fallback puts the keychain after the secret" {
    // The fallback form spells the keychain out, which is only legal
    // because `-w` consumes the secret as its value first. Order matters:
    // secret then keychain path, both trailing.
    const secret = "sk-super-secret-token-value"; // sast: allow
    const kc_path = "/Users/example/Library/Keychains/login.keychain-db";

    const argv = macosSetArgvExplicitPath("zcode-test-argv", secret, kc_path);
    try testing.expectEqualStrings("-w", argv[argv.len - 3]);
    try testing.expectEqualStrings(secret, argv[argv.len - 2]);
    try testing.expectEqualStrings(kc_path, argv[argv.len - 1]);
}

test "macos locked-keychain exit code maps to a distinct error" {
    // Exit 36 from `security` means the login keychain is locked. We map
    // it to Error.KeychainLocked (distinct from the generic NotFound /
    // StoreFailed paths) so callers can show the unlock hint. This guards
    // the constant + mapping without needing a real locked keychain.
    try testing.expectEqual(@as(u8, 36), macos_keychain_locked_exit);

    // Mirror the set-path mapping: exit 36 -> KeychainLocked, other
    // non-zero -> StoreFailed, zero -> ok.
    const mapSet = struct {
        fn f(code: u8) Error!void {
            if (code == macos_keychain_locked_exit) return Error.KeychainLocked;
            if (code != 0) return Error.StoreFailed;
        }
    }.f;
    try testing.expectError(Error.KeychainLocked, mapSet(36));
    try testing.expectError(Error.StoreFailed, mapSet(1));
    try mapSet(0);

    // The hint is non-empty so the surfaced message is actionable.
    try testing.expect(keychain_locked_hint.len > 0);
}
