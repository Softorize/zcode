const std = @import("std");
const builtin = @import("builtin");
const comptime_str = @import("comptime_str.zig");
const rt = @import("zcode_runtime");

pub const PRIMARY_HOME_DIR = ".zcode";
pub const PRIMARY_WORKSPACE_DIR = ".zcode";
pub const PRIMARY_IGNORE_FILE = ".zcodeignore";

pub const PathSet = struct {
    zcode_home: []u8,
    user_config_path: []u8,
    policy_path: []u8,
    permission_rules_path: []u8,
    sessions_dir: []u8,
    logs_dir: []u8,
    mcp_registry_path: []u8,
    keybindings_path: []u8,

    pub fn deinit(self: *PathSet, allocator: std.mem.Allocator) void {
        allocator.free(self.zcode_home);
        allocator.free(self.user_config_path);
        allocator.free(self.policy_path);
        allocator.free(self.permission_rules_path);
        allocator.free(self.sessions_dir);
        allocator.free(self.logs_dir);
        allocator.free(self.mcp_registry_path);
        allocator.free(self.keybindings_path);
    }
};

/// The current user's home directory, owned by the caller.
///
/// `$HOME` when it is set to an absolute path; otherwise the home directory
/// the user database records for the real uid (`getpwuid_r`), which is what
/// a login shell would have exported. When neither gives an answer this
/// fails with `error.HomeDirectoryUnknown` and says so once on stderr.
///
/// It never falls back to a shared directory. It used to: an unset `HOME`
/// became `/tmp`, so `zcode daemon start` (whose child had an empty
/// environment) wrote its bearer token and a fresh audit HMAC key into
/// `/tmp/.zcode` and then read its config from there. On a shared host
/// whoever creates `/tmp/.zcode` first owns that directory. An empty or
/// relative `HOME` was no better: it joined to a `.zcode` relative to the
/// working directory, which is the checkout's own folder.
pub fn homeDirAlloc(allocator: std.mem.Allocator) ![]u8 {
    const env = @import("env.zig");
    // `env.getenv("HOME")` already applies the rule (absolute HOME, else the
    // account's home from the user database), so every other HOME reader in
    // the tree agrees with this one.
    const windows_profile: ?[]const u8 = if (builtin.target.os.tag == .windows) env.getenv("USERPROFILE") else null;
    const chosen = env.getenv("HOME") orelse env.chooseHomeDir(windows_profile, null) orelse {
        if (!home_unknown_reported.swap(true, .monotonic)) {
            std.log.err(
                "HOME is not set to an absolute path and the user database has no home directory for this user. " ++
                    "Set HOME to your home directory; zcode will not fall back to a shared directory such as /tmp.",
                .{},
            );
        }
        return error.HomeDirectoryUnknown;
    };
    return allocator.dupe(u8, chosen);
}

var home_unknown_reported = std.atomic.Value(bool).init(false);

pub fn resolve(allocator: std.mem.Allocator) !PathSet {
    const home = try homeDirAlloc(allocator);
    defer allocator.free(home);

    // Compat-friendly XDG precedence:
    //   1. If ~/.zcode/ already exists, keep using it (don't break
    //      existing installs that have session history there).
    //   2. Else if $XDG_CONFIG_HOME is set, use $XDG_CONFIG_HOME/zcode/.
    //   3. Else fall back to ~/.zcode/ (the legacy default).
    // This mirrors what `gh` and `cargo` do: XDG-friendly for new
    // installs, backwards-compatible for existing ones.
    const legacy_home = try std.fs.path.join(allocator, &.{ home, PRIMARY_HOME_DIR });
    defer allocator.free(legacy_home);

    const zcode_home = blk: {
        const legacy_exists = if (std.Io.Dir.openDirAbsolute(rt.io, legacy_home, .{})) |*d| done: {
            var dir = d.*;
            dir.close(rt.io);
            break :done true;
        } else |_| false;
        if (legacy_exists) break :blk try allocator.dupe(u8, legacy_home);

        if (@import("env.zig").getOwned(allocator, "XDG_CONFIG_HOME")) |xdg| {
            defer allocator.free(xdg);
            if (xdg.len > 0) {
                break :blk try std.fs.path.join(allocator, &.{ xdg, "zcode" });
            }
        } else |_| {}

        break :blk try allocator.dupe(u8, legacy_home);
    };
    errdefer allocator.free(zcode_home);
    // Both inputs are absolute by construction (see `env.normalizeDirVar`);
    // refuse anything else rather than resolve a relative home against the
    // working directory, which is the checkout.
    if (!std.fs.path.isAbsolute(zcode_home)) return error.HomeDirectoryUnknown;
    const user_config_path = try std.fs.path.join(allocator, &.{ zcode_home, "config.toml" });
    errdefer allocator.free(user_config_path);
    const policy_path = try std.fs.path.join(allocator, &.{ zcode_home, "policy", "policy.toml" });
    errdefer allocator.free(policy_path);
    const permission_rules_path = try std.fs.path.join(allocator, &.{ zcode_home, "permissions", "rules.tsv" });
    errdefer allocator.free(permission_rules_path);
    const sessions_dir = try std.fs.path.join(allocator, &.{ zcode_home, "sessions" });
    errdefer allocator.free(sessions_dir);
    const logs_dir = try std.fs.path.join(allocator, &.{ zcode_home, "logs" });
    errdefer allocator.free(logs_dir);
    const mcp_registry_path = try std.fs.path.join(allocator, &.{ zcode_home, "mcp", "servers.json" });
    errdefer allocator.free(mcp_registry_path);
    const keybindings_path = try std.fs.path.join(allocator, &.{ zcode_home, "keybindings.json" });

    return .{
        .zcode_home = zcode_home,
        .user_config_path = user_config_path,
        .policy_path = policy_path,
        .permission_rules_path = permission_rules_path,
        .sessions_dir = sessions_dir,
        .logs_dir = logs_dir,
        .mcp_registry_path = mcp_registry_path,
        .keybindings_path = keybindings_path,
    };
}

/// Resolve `~/.claude`, the reference's user-scope config home -- independent
/// of zcode's own `~/.zcode` / `$XDG_CONFIG_HOME/zcode` home. Every
/// config-layout compatibility fallback ("also read the Claude Code
/// location") shares this single HOME lookup so a machine or repo already
/// configured for Claude Code works with zcode unchanged (see
/// docs: the `wp5a-config-layout` package notes).
pub fn claudeHomeDir(allocator: std.mem.Allocator) ![]u8 {
    const home = try homeDirAlloc(allocator);
    defer allocator.free(home);
    return std.fs.path.join(allocator, &.{ home, ".claude" });
}

/// Join a relative path onto `~/.claude` (e.g. "settings.json", "commands",
/// "agents/reviewer.md"). Caller owns the returned slice.
pub fn claudeHomePathAlloc(allocator: std.mem.Allocator, rel: []const u8) ![]u8 {
    const home = try claudeHomeDir(allocator);
    defer allocator.free(home);
    return std.fs.path.join(allocator, &.{ home, rel });
}

/// permissions-settings-006: is the `ZCODE_MANAGED_SETTINGS_JSON` fixture
/// override honored? Only in a test build. The managed settings file answers
/// `permissions.disableBypassPermissionsMode` -- the kill switch for
/// permission bypass -- and the principal it governs owns the environment the
/// binary runs in. `ZCODE_MANAGED_SETTINGS_JSON=/nonexistent zcode -y` would
/// otherwise point the admin tier at a file that does not exist, leaving only
/// the user's own writable `{zcode_home}/policy/settings.json` in the merge
/// and switching the kill switch off without editing any settings.json at
/// all. A kill switch must not be relocatable by the principal it governs.
/// Tests flip this to false to exercise the shipped-binary path.
pub var managed_settings_env_override_enabled: bool = @import("builtin").is_test;

/// config-layout-missed-149: the reference's OS-standard enterprise
/// managed-settings.json install path -- an admin-owned, unprivileged-user-
/// unwritable location distinct from zcode's own user-writable
/// `{zcode_home}/policy/settings.json` (which `settings_sources.zig`'s
/// `.policy` source already reads, and which a non-admin user can freely
/// edit -- defeating the point of a managed tier the user themselves cannot
/// override). Returns null on a platform with no defined reference path
/// (only macOS/Linux/Windows are, per the reference's own deployment docs).
///
/// Two independent fail-closed rules guard `ZCODE_MANAGED_SETTINGS_JSON`, and
/// BOTH apply. They were written by separate hardening lanes against separate
/// bypasses, and neither subsumes the other's test:
///
///  1. OUTER (permissions-settings-006): the override is honored in TEST
///     BUILDS ONLY -- see `managed_settings_env_override_enabled`. A shipped
///     binary never consults the variable and always reads the fixed
///     admin-owned OS path. This is what closes
///     `ZCODE_MANAGED_SETTINGS_JSON=/nonexistent zcode -y` on a host with NO
///     managed file deployed, where rule 2 alone would allow the override,
///     leave the admin tier pointed at a missing file, and hand the merge to
///     the user's own writable `{zcode_home}/policy/settings.json` -- turning
///     `permissions.disableBypassPermissionsMode` off without editing any
///     settings.json at all.
///
///  2. INNER (permissions-settings-003): even where the override IS permitted,
///     a DEPLOYED administrator-owned file wins over it, so the variable can
///     never redirect a live policy tier at a file the governed user wrote nor
///     void it with `ZCODE_MANAGED_SETTINGS_JSON=/dev/null`. Same rule, and
///     the same deployed-file predicate, as
///     `config_parse.resolveManagedConfigPath`'s `ZCODE_MANAGED_CONFIG`.
///
/// Composed, a release binary gets the strictest of the two and the CI /
/// fleet-rehearsal fixtures keep the hook they need.
pub fn managedSettingsJsonPath(allocator: std.mem.Allocator) !?[]u8 {
    if (!managed_settings_env_override_enabled) {
        // Shipped build: the fixed administrator-owned path, full stop. The
        // environment is not consulted, so there is nothing to relocate.
        const d = defaultManagedSettingsJsonPath() orelse return null;
        return try allocator.dupe(u8, d);
    }
    // Fixture hook on (test build): rule 2 still governs the override.
    return managedSettingsJsonPathWithDefault(allocator, defaultManagedSettingsJsonPath());
}

/// `managedSettingsJsonPath`'s inner rule with the administrator-owned default
/// injected so the override decision is testable without touching the fixed
/// absolute system path. Fails closed exactly like
/// `config_parse.resolveManagedConfigPathWithDefault`: a deployed managed file
/// wins over the environment variable.
pub fn managedSettingsJsonPathWithDefault(allocator: std.mem.Allocator, default_path: ?[]const u8) !?[]u8 {
    if (@import("env.zig").getenv("ZCODE_MANAGED_SETTINGS_JSON")) |p| {
        const trimmed = std.mem.trim(u8, p, " \t\r\n");
        if (trimmed.len > 0 and !managedFileDeployed(default_path)) {
            return try allocator.dupe(u8, trimmed);
        }
    }
    return if (default_path) |d| try allocator.dupe(u8, d) else null;
}

/// The OS-standard, administrator-owned managed-settings.json path, or null
/// on a platform the reference defines none for.
pub fn defaultManagedSettingsJsonPath() ?[]const u8 {
    return switch (@import("builtin").os.tag) {
        .macos => "/Library/Application Support/ClaudeCode/managed-settings.json",
        .linux => "/etc/claude-code/managed-settings.json",
        .windows => "C:\\Program Files\\ClaudeCode\\managed-settings.json",
        else => null,
    };
}

/// True when an administrator has actually deployed a managed-settings file.
/// Duplicated from `config_parse.managedFileDeployed` rather than imported so
/// this low-level module keeps no dependency on the config layer; the rule is
/// identical and both sides carry their own regression test.
fn managedFileDeployed(default_path: ?[]const u8) bool {
    const deployed = default_path orelse return false;
    std.Io.Dir.cwd().access(rt.io, deployed, .{}) catch return false;
    return true;
}

pub fn workspaceConfigPath(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    return workspacePathAlloc(allocator, cwd, "config.toml");
}

pub fn workspacePathAlloc(allocator: std.mem.Allocator, cwd: []const u8, rel_inside_home: []const u8) ![]u8 {
    const home_name = try workspaceDirNameAlloc(allocator, cwd);
    defer allocator.free(home_name);
    return std.fs.path.join(allocator, &.{ cwd, home_name, rel_inside_home });
}

pub fn workspaceRelativePathAlloc(allocator: std.mem.Allocator, cwd: []const u8, rel_inside_home: []const u8) ![]u8 {
    const home_name = try workspaceDirNameAlloc(allocator, cwd);
    defer allocator.free(home_name);
    return std.fs.path.join(allocator, &.{ home_name, rel_inside_home });
}

pub fn workspaceIgnorePath(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ cwd, PRIMARY_IGNORE_FILE });
}

/// File name of a project-scope MCP config (`.mcp.json`). Used by the scoped
/// config loader's parent-directory traversal. Mirrors the reference's
/// `.mcp.json` project file name.
pub const mcpJsonName = ".mcp.json";

/// Absolute path to the enterprise managed MCP config file. When this file
/// exists, enterprise scope takes exclusive control of the MCP server list
/// (`config.ts:1071-1084`). The location mirrors a system-managed-settings
/// path: `/Library/Application Support/zcode` on macOS, `/etc/zcode`
/// elsewhere on POSIX. Returns an allocator-owned absolute path.
pub fn enterpriseMcpPath(allocator: std.mem.Allocator) ![]u8 {
    const base = switch (builtin.os.tag) {
        .macos => "/Library/Application Support/zcode",
        else => "/etc/zcode",
    };
    return std.fs.path.join(allocator, &.{ base, "managed-mcp.json" });
}

pub fn workspaceDirNameAlloc(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    _ = cwd;
    return allocator.dupe(u8, PRIMARY_WORKSPACE_DIR);
}

/// Cap on a sanitized per-project session-directory slug before a stable
/// hash suffix is appended (sessions-storage-02), matching Claude Code's own
/// `MAX_SANITIZED_LENGTH` in `sessionStoragePortable.ts`.
pub const MAX_SANITIZED_PROJECT_SLUG_LEN: usize = 200;

/// Derive a filesystem-safe per-project directory slug from an absolute
/// `cwd`, mirroring Claude Code's `sanitizePath`: every byte outside
/// `[a-zA-Z0-9]` becomes `-`, and a slug longer than
/// `MAX_SANITIZED_PROJECT_SLUG_LEN` is truncated with a stable FNV-1a hash
/// suffix (computed over the FULL sanitized string, not just the truncated
/// prefix) so two long paths sharing a 200-char prefix never collide.
/// Empty `cwd` maps to `"unknown"` -- sessions-storage-02's
/// `Store.projectDirForCwd` uses this for sessions with no known origin
/// rather than silently dropping them. Mirrors (in spirit, not literal
/// implementation) the simpler per-project key `core/kairos_lock.projectKey`
/// already uses for the KAIROS lock directory. Caller owns the result.
///
/// OPS-14: a path with any non-ASCII byte additionally gets a hash of the RAW
/// path appended. Every byte outside `[a-zA-Z0-9]` maps to `-`, so before this
/// `/w/проект` and `/w/данные` (or `Müller`/`Möller`, `café`/`cafè`) shared one
/// bucket, and `--continue` in one resumed the other's conversation. A pure
/// ASCII path keeps exactly the name it always had (and Claude Code gives it),
/// so no existing ASCII bucket moves. A non-ASCII path's old bucket name is
/// `legacyProjectSlug`; the session store still reads it, but only accepts the
/// sessions in it whose recorded working directory is this project.
pub fn projectSlug(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    if (cwd.len == 0) return allocator.dupe(u8, "unknown");
    if (!needsRawPathHash(cwd)) return legacyProjectSlug(allocator, cwd);

    const sanitized = try sanitizeProjectBytes(allocator, cwd);
    defer allocator.free(sanitized);
    const base = sanitized[0..@min(sanitized.len, MAX_SANITIZED_PROJECT_SLUG_LEN)];
    return std.fmt.allocPrint(allocator, "{s}-{x}", .{ base, fnv1a64(cwd) });
}

/// The bucket name `projectSlug` produced before OPS-14, for every path. For
/// an ASCII path it is still the current name; for a non-ASCII path it is the
/// shared, possibly colliding bucket older builds wrote to. Caller owns it.
pub fn legacyProjectSlug(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    if (cwd.len == 0) return allocator.dupe(u8, "unknown");

    const sanitized = try sanitizeProjectBytes(allocator, cwd);
    defer allocator.free(sanitized);

    if (sanitized.len <= MAX_SANITIZED_PROJECT_SLUG_LEN) {
        return allocator.dupe(u8, sanitized);
    }
    return std.fmt.allocPrint(allocator, "{s}-{x}", .{ sanitized[0..MAX_SANITIZED_PROJECT_SLUG_LEN], fnv1a64(sanitized) });
}

/// True when two different paths could produce the same `legacyProjectSlug`
/// for a reason other than ASCII punctuation (which Claude Code shares, and
/// which stays as it is): i.e. the path has a byte outside 7-bit ASCII.
fn needsRawPathHash(cwd: []const u8) bool {
    for (cwd) |c| {
        if (c >= 0x80) return true;
    }
    return false;
}

fn sanitizeProjectBytes(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const sanitized = try allocator.alloc(u8, cwd.len);
    for (cwd, 0..) |c, i| {
        const is_alnum = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9');
        sanitized[i] = if (is_alnum) c else '-';
    }
    return sanitized;
}

fn fnv1a64(bytes: []const u8) u64 {
    var hash: u64 = 0xcbf29ce484222325; // FNV-1a offset basis
    for (bytes) |b| {
        hash ^= b;
        hash *%= 0x100000001b3; // FNV-1a prime
    }
    return hash;
}

/// `CLAUDE_CODE_PROJECT_DIR_NAME`: the operator's chosen name for the
/// `projects/<name>` directory this session's files live under, in place of one
/// derived from the working-directory path.
///
/// Documented as "set together with `CLAUDE_CONFIG_DIR` to choose the
/// `projects/` directory name Claude Code stores that session's transcripts and
/// auto memory under, in place of one derived from the working directory path
/// ... reads it only from the environment you start `claude` from, never from a
/// settings file `env` block". Both seams that build such a path consult this:
/// `session/store.projectDirForCwd` (transcripts) and
/// `core/memory.memoryDirPathForCwd` (auto memory). The "never from a settings
/// `env` block" half is enforced in `main.zig`'s `appliesLateSafely`.
///
/// What it is FOR is a multi-tenant or per-job runner: the derived slug is a
/// sanitised absolute path, so a caller that wants to collect a run's
/// transcripts afterwards has to reconstruct that sanitisation from the outside
/// and gets it wrong the moment the checkout moves. Naming the directory makes
/// the location something the launcher already knows.
///
/// **It must name a directory, not a path.** The value is interpolated into
/// `<zcode_home>/projects/<name>/...`, so a separator or a `..` in it would
/// move the session's files outside the `projects/` tree entirely -- including
/// over `<zcode_home>`'s own config, credential and policy files one level up.
/// Nothing in this variable's documented purpose needs a path, so anything that
/// is not a single plain component is refused and the derived slug is used
/// instead: that way an invalid value degrades to the ordinary behaviour rather
/// than writing somewhere surprising. A control byte is refused on the same
/// footing -- it cannot help, and it makes the resulting path unquotable in
/// every log line and shell command that later mentions it.
///
/// Returns a slice borrowed from `core/env.zig`'s override map or the process
/// environment, both of which outlive any path built from it.
pub fn projectDirNameOverride() ?[]const u8 {
    const env = @import("env.zig");
    const raw = env.getenv("ZCODE_PROJECT_DIR_NAME") orelse
        env.getenv("CLAUDE_CODE_PROJECT_DIR_NAME") orelse return null;
    const name = std.mem.trim(u8, raw, " \t\r\n");
    if (!projectDirNameIsSafe(name)) {
        if (name.len != 0) std.log.warn(
            "CLAUDE_CODE_PROJECT_DIR_NAME: ignoring {d}-byte value -- it must be a single directory name, " ++
                "with no '/' or '\\', no '.'/'..' and no control characters",
            .{name.len},
        );
        return null;
    }
    return name;
}

/// A single plain directory component: no separators, no `.`/`..`, no control
/// bytes, and within the one-component length every filesystem of interest
/// enforces (255 bytes). See `projectDirNameOverride`.
fn projectDirNameIsSafe(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == '\\') return false;
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

/// Create `path` and any missing parents.
///
/// A directory inside zcode's own state -- any path with a `.zcode`
/// component, or under `$XDG_CONFIG_HOME/zcode` -- is created owner-only
/// (0700): it holds transcripts, prompt history, tool output and keys, and
/// even its file NAMES say which repositories and sessions a user has. Every
/// other directory keeps the process umask's default. An existing directory
/// is never re-moded here; `tightenStateDirs` does that once per start.
pub fn ensureDir(path: []const u8) !void {
    const created = if (isPrivateStatePath(path))
        std.Io.Dir.cwd().createDirPathStatus(rt.io, path, std.Io.File.Permissions.fromMode(0o700))
    else
        std.Io.Dir.cwd().createDirPathStatus(rt.io, path, .default_dir);
    _ = created catch |err| switch (err) {
        error.PathAlreadyExists => {},
        // 0.16 std.Io.Dir.createDirPath returns NotDir when an existing
        // path component is a symlink, even when the symlink target IS
        // a directory (e.g. /tmp -> private/tmp on macOS). Treat
        // accessible-as-directory as success.
        error.NotDir => {
            var probe = std.Io.Dir.cwd().openDir(rt.io, path, .{}) catch return err;
            probe.close(rt.io);
        },
        else => return err,
    };
}

/// Does `path` lie inside zcode's private state? True for any path with a
/// `.zcode` component (the home store and a workspace's own `.zcode/`), and
/// for `$XDG_CONFIG_HOME/zcode` and below, which `resolve` uses as the home
/// on XDG-first installs.
pub fn isPrivateStatePath(path: []const u8) bool {
    var it = std.mem.splitAny(u8, path, "/\\");
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, PRIMARY_HOME_DIR)) return true;
    }
    if (@import("env.zig").getenv("XDG_CONFIG_HOME")) |xdg_raw| {
        const xdg = std.mem.trimEnd(u8, xdg_raw, "/");
        if (xdg.len > 0 and std.mem.startsWith(u8, path, xdg)) {
            const rest = path[xdg.len..];
            if (std.mem.eql(u8, rest, "/zcode") or std.mem.startsWith(u8, rest, "/zcode/")) return true;
        }
    }
    return false;
}

/// Make zcode's state directory owner-only, cheaply, on every start.
///
/// * `zcode_home` already 0700 (every start after the first): its direct
///   children are checked -- one readdir, one stat each -- and any directory
///   another module created with default permissions is tightened. Nothing
///   deeper is walked: under an owner-only home nothing is reachable by
///   anyone else anyway.
/// * `zcode_home` group/world accessible (an install last run by 0.12.117 or
///   earlier, or one someone loosened): the whole tree is tightened ONCE --
///   directories to 0700, files to drop every group/world bit -- and the
///   home itself last, so an interrupted pass simply runs again.
///
/// Never follows a symlink: every directory is opened `O_NOFOLLOW` relative
/// to its already-open parent and every file is re-moded through its own
/// descriptor, so a link planted in the tree cannot redirect a chmod outside
/// it. A symlinked home is left alone. Best-effort: nothing here can fail a
/// command.
pub fn tightenStateDirs(zcode_home: []const u8) void {
    if (@import("builtin").os.tag == .windows) return;
    if (zcode_home.len == 0) return;
    var home = std.Io.Dir.cwd().openDir(rt.io, zcode_home, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer home.close(rt.io);
    const st = home.stat(rt.io) catch return;
    const mode = st.permissions.toMode();
    if ((mode & 0o077) != 0) {
        tightenTree(home, 0);
        home.setPermissions(rt.io, std.Io.File.Permissions.fromMode((mode & 0o7700) | 0o700)) catch {};
        return;
    }
    var it = home.iterate();
    while (it.next(rt.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        var child = home.openDir(rt.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer child.close(rt.io);
        tightenOne(child);
    }
}

const tighten_max_depth = 12;

fn tightenOne(dir: std.Io.Dir) void {
    const st = dir.stat(rt.io) catch return;
    const mode = st.permissions.toMode();
    if ((mode & 0o077) == 0) return;
    dir.setPermissions(rt.io, std.Io.File.Permissions.fromMode((mode & 0o7700) | 0o700)) catch {};
}

fn tightenTree(dir: std.Io.Dir, depth: usize) void {
    if (depth > tighten_max_depth) return;
    var it = dir.iterate();
    while (it.next(rt.io) catch null) |entry| {
        switch (entry.kind) {
            .directory => {
                var child = dir.openDir(rt.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
                defer child.close(rt.io);
                tightenTree(child, depth + 1);
                tightenOne(child);
            },
            .file => {
                const f = dir.openFile(rt.io, entry.name, .{ .follow_symlinks = false }) catch continue;
                defer f.close(rt.io);
                const st = f.stat(rt.io) catch continue;
                if (st.kind != .file) continue;
                const mode = st.permissions.toMode();
                if ((mode & 0o077) == 0) continue;
                // A file somebody else could WRITE keeps its mode: closing it
                // here would erase the only sign that its content may not be
                // the user's, which is what `doctor` and the readers that
                // refuse such a file (HMAC key, JWKS cache, policy) look at.
                // The directories above it are closed either way.
                if ((mode & 0o022) != 0) continue;
                f.setPermissions(rt.io, std.Io.File.Permissions.fromMode(mode & 0o7700)) catch {};
            },
            // Symlinks, sockets, FIFOs: never followed, never opened.
            else => {},
        }
    }
}

const testing = std.testing;
test "workspaceDirNameAlloc returns dir" {
    const alloc = testing.allocator;
    const name = try workspaceDirNameAlloc(alloc, "/p");
    defer alloc.free(name);
    try testing.expectEqualStrings(PRIMARY_WORKSPACE_DIR, name);
}

test "a missing HOME falls back to the account's home, never to a shared directory" {
    // NET-07: an unset HOME used to become "/tmp", so the daemon child (which
    // was started with an empty environment) kept its bearer token, audit HMAC
    // key, sessions and config in a world-shared `/tmp/.zcode`. An empty or
    // relative HOME joined to a `.zcode` next to the working directory.
    const choose = @import("env.zig").chooseHomeDir;
    try testing.expectEqualStrings("/home/a", choose("/home/a", "/home/b").?);
    try testing.expectEqualStrings("/home/b", choose(null, "/home/b").?);
    try testing.expectEqualStrings("/home/b", choose("", "/home/b").?);
    try testing.expectEqualStrings("/home/b", choose("relative/home", "/home/b").?);
    // Neither source has an answer: no directory at all, so callers stop.
    try testing.expect(choose(null, null) == null);
    try testing.expect(choose("", "") == null);
    try testing.expect(choose(null, "not/absolute") == null);
}

test "an empty or relative HOME or XDG_CONFIG_HOME never puts the zcode home in the checkout" {
    // OPS-09: HOME="" joined to the relative `.zcode`, so a run wrote its
    // keychain seed, session key, audit HMAC key and transcripts into the
    // current repo. A relative XDG_CONFIG_HOME did the same.
    const alloc = testing.allocator;
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    for ([_][]const u8{ "", ".", "relative/home", "./x" }) |bad| {
        try env_mod.setOverride("HOME", bad);
        if (env_mod.getenv("HOME")) |home| {
            try testing.expect(std.fs.path.isAbsolute(home));
            try testing.expectEqualStrings(env_mod.accountHomeDir().?, home);
        }
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);
    try env_mod.setOverride("HOME", home);
    for ([_][]const u8{ "", "rel/config", "." }) |bad| {
        try env_mod.setOverride("XDG_CONFIG_HOME", bad);
        try testing.expect(env_mod.getenv("XDG_CONFIG_HOME") == null);
        var set = try resolve(alloc);
        defer set.deinit(alloc);
        try testing.expect(std.fs.path.isAbsolute(set.zcode_home));
        try testing.expect(std.mem.startsWith(u8, set.zcode_home, home));
        try testing.expect(std.fs.path.isAbsolute(set.sessions_dir));
    }
    // An absolute XDG_CONFIG_HOME still relocates a fresh install.
    const xdg = try std.fs.path.join(alloc, &.{ home, "xdg" });
    defer alloc.free(xdg);
    try env_mod.setOverride("XDG_CONFIG_HOME", xdg);
    var set = try resolve(alloc);
    defer set.deinit(alloc);
    try testing.expect(std.mem.startsWith(u8, set.zcode_home, xdg));
}

test "homeDirAlloc uses the user database when HOME is empty" {
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = testing.allocator;
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    const account_home = env_mod.accountHomeDir() orelse return error.SkipZigTest;

    // An override shadows the real HOME for every getenv caller; empty is the
    // closest a test can get to unset without touching the process env.
    try env_mod.setOverride("HOME", "");
    const home = try homeDirAlloc(alloc);
    defer alloc.free(home);
    try testing.expectEqualStrings(account_home, home);
    try testing.expect(!std.mem.eql(u8, home, "/tmp"));
}

test "claudeHomePathAlloc joins onto HOME/.claude" {
    const alloc = testing.allocator;
    const home = try @import("env.zig").getOwned(alloc, "HOME");
    defer alloc.free(home);

    const settings = try claudeHomePathAlloc(alloc, "settings.json");
    defer alloc.free(settings);

    const expected = try std.fs.path.join(alloc, &.{ home, ".claude", "settings.json" });
    defer alloc.free(expected);
    try testing.expectEqualStrings(expected, settings);
}

test "a deployed managed-settings.json beats ZCODE_MANAGED_SETTINGS_JSON" {
    const alloc = testing.allocator;
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "deployed.json", .data = "{}" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "forged.json", .data = "{}" });
    const deployed = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "deployed.json");
    defer alloc.free(deployed);
    const forged = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "forged.json");
    defer alloc.free(forged);
    const absent = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(deployed).?, "not-deployed.json" });
    defer alloc.free(absent);

    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", forged);

    // An administrator-owned file is deployed, so the user's environment
    // cannot redirect the policy tier at a file they wrote (nor void it with
    // `ZCODE_MANAGED_SETTINGS_JSON=/dev/null`).
    const resolved = try managedSettingsJsonPathWithDefault(alloc, deployed);
    defer if (resolved) |p| alloc.free(p);
    try testing.expectEqualStrings(deployed, resolved.?);

    // Nothing deployed: the override still works, for CI and fleet-rehearsal
    // fixtures, because there is no policy to subvert.
    const unmanaged = try managedSettingsJsonPathWithDefault(alloc, absent);
    defer if (unmanaged) |p| alloc.free(p);
    try testing.expectEqualStrings(forged, unmanaged.?);
}

// config-layout-missed-149: OS-standard enterprise managed-settings.json path.
test "managedSettingsJsonPath resolves a platform default on macOS/Linux/Windows" {
    const alloc = testing.allocator;
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    const path = try managedSettingsJsonPath(alloc);
    defer if (path) |p| alloc.free(p);

    switch (@import("builtin").os.tag) {
        .macos => try testing.expectEqualStrings("/Library/Application Support/ClaudeCode/managed-settings.json", path.?),
        .linux => try testing.expectEqualStrings("/etc/claude-code/managed-settings.json", path.?),
        .windows => try testing.expectEqualStrings("C:\\Program Files\\ClaudeCode\\managed-settings.json", path.?),
        else => try testing.expect(path == null),
    }
}

test "managedSettingsJsonPath honors the ZCODE_MANAGED_SETTINGS_JSON test override" {
    const alloc = testing.allocator;
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", "/tmp/fake-managed-settings.json");

    const path = (try managedSettingsJsonPath(alloc)).?;
    defer alloc.free(path);
    try testing.expectEqualStrings("/tmp/fake-managed-settings.json", path);
}

test "permissions-settings-006: a shipped binary ignores ZCODE_MANAGED_SETTINGS_JSON" {
    const alloc = testing.allocator;
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", "/nonexistent/relocated-managed-settings.json");

    // This file answers `permissions.disableBypassPermissionsMode` -- the
    // managed kill switch for permission bypass -- and the principal it
    // governs owns the environment the binary runs in.
    // `ZCODE_MANAGED_SETTINGS_JSON=/nonexistent zcode -y` would otherwise
    // point the admin tier at a missing file and leave only the user's own
    // writable `{zcode_home}/policy/settings.json` in the merge, turning the
    // switch off without editing any settings.json at all. Reproduce the
    // shipped build, where the fixture hook is off.
    managed_settings_env_override_enabled = false;
    defer managed_settings_env_override_enabled = true;

    const path = try managedSettingsJsonPath(alloc);
    defer if (path) |p| alloc.free(p);
    switch (@import("builtin").os.tag) {
        .macos => try testing.expectEqualStrings("/Library/Application Support/ClaudeCode/managed-settings.json", path.?),
        .linux => try testing.expectEqualStrings("/etc/claude-code/managed-settings.json", path.?),
        .windows => try testing.expectEqualStrings("C:\\Program Files\\ClaudeCode\\managed-settings.json", path.?),
        else => try testing.expect(path == null),
    }
}

test "projectSlug sanitizes non-alnum bytes and handles empty/long input" {
    const alloc = testing.allocator;

    const empty = try projectSlug(alloc, "");
    defer alloc.free(empty);
    try testing.expectEqualStrings("unknown", empty);

    const simple = try projectSlug(alloc, "/Users/dev/zig-code");
    defer alloc.free(simple);
    try testing.expectEqualStrings("-Users-dev-zig-code", simple);

    // Two different long paths sharing the same 200-char prefix must
    // produce different slugs (via the hash suffix), not collide.
    const prefix = "/Users/dev/" ++ (comptime_str.repeat("x", 200));
    const a = try projectSlug(alloc, prefix ++ "/project-a");
    defer alloc.free(a);
    const b = try projectSlug(alloc, prefix ++ "/project-b");
    defer alloc.free(b);
    try testing.expect(!std.mem.eql(u8, a, b));
    try testing.expect(a.len > MAX_SANITIZED_PROJECT_SLUG_LEN);
}

test "OPS-14: distinct non-ASCII project paths get distinct buckets; ASCII names do not move" {
    const alloc = testing.allocator;
    const pairs = [_][2][]const u8{
        .{ "/w/\xd0\xbf\xd1\x80\xd0\xbe\xd0\xb5\xd0\xba\xd1\x82", "/w/\xd0\xb4\xd0\xb0\xd0\xbd\xd0\xbd\xd1\x8b\xd0\xb5" }, // проект / данные
        .{ "/home/M\xc3\xbcller", "/home/M\xc3\xb6ller" }, // Müller / Möller
        .{ "/srv/caf\xc3\xa9", "/srv/caf\xc3\xa8" }, // café / cafè
    };
    for (pairs) |pair| {
        const a = try projectSlug(alloc, pair[0]);
        defer alloc.free(a);
        const b = try projectSlug(alloc, pair[1]);
        defer alloc.free(b);
        try testing.expect(!std.mem.eql(u8, a, b));
        // Stable: the same path always maps to the same bucket.
        const a2 = try projectSlug(alloc, pair[0]);
        defer alloc.free(a2);
        try testing.expectEqualStrings(a, a2);
        // ...and the old, shared name is still derivable for the read-side
        // fallback.
        const la = try legacyProjectSlug(alloc, pair[0]);
        defer alloc.free(la);
        const lb = try legacyProjectSlug(alloc, pair[1]);
        defer alloc.free(lb);
        try testing.expectEqualStrings(la, lb);
        try testing.expect(std.mem.startsWith(u8, a, la));
    }

    // A pure-ASCII path keeps its exact, Claude Code compatible name,
    // punctuation collisions included (the reference shares them).
    for ([_][]const u8{ "/Users/dev/zig-code", "/a.b", "/a_b", "/x/" ++ comptime_str.repeat("y", 300) }) |p| {
        const now = try projectSlug(alloc, p);
        defer alloc.free(now);
        const old = try legacyProjectSlug(alloc, p);
        defer alloc.free(old);
        try testing.expectEqualStrings(old, now);
    }
    const ab = try projectSlug(alloc, "/a.b");
    defer alloc.free(ab);
    try testing.expectEqualStrings("-a-b", ab);

    // A long non-ASCII path stays bounded and distinct.
    const long_prefix = "/w/" ++ comptime_str.repeat("\xd0\xb6", 150);
    const la = try projectSlug(alloc, long_prefix ++ "/a");
    defer alloc.free(la);
    const lb = try projectSlug(alloc, long_prefix ++ "/b");
    defer alloc.free(lb);
    try testing.expect(!std.mem.eql(u8, la, lb));
    try testing.expect(la.len <= MAX_SANITIZED_PROJECT_SLUG_LEN + 17);
}

test "CLAUDE_CODE_PROJECT_DIR_NAME names the projects/ directory, under either spelling" {
    const env = @import("env.zig");
    defer env.clearOverrides();

    // The regression: nothing in the tree read this variable, so both seams
    // that build `<zcode_home>/projects/<name>/...` -- transcripts
    // (`session/store.projectDirForCwd`) and auto memory
    // (`core/memory.memoryDirPathForCwd`) -- used a path-derived slug
    // unconditionally and the documented variable did nothing.
    env.clearOverrides();
    try testing.expect(projectDirNameOverride() == null);

    try env.setOverride("CLAUDE_CODE_PROJECT_DIR_NAME", "tenant-a");
    try testing.expectEqualStrings("tenant-a", projectDirNameOverride().?);

    // Surrounding whitespace is an export artefact, not part of the name.
    try env.setOverride("CLAUDE_CODE_PROJECT_DIR_NAME", "  tenant-a\n");
    try testing.expectEqualStrings("tenant-a", projectDirNameOverride().?);

    // The zcode-spelled alias wins, per `core/env.zig`'s dual-name convention.
    try env.setOverride("ZCODE_PROJECT_DIR_NAME", "tenant-z");
    try testing.expectEqualStrings("tenant-z", projectDirNameOverride().?);
}

test "a project dir name that is not a single component is refused, not interpolated" {
    const env = @import("env.zig");
    defer env.clearOverrides();

    // The value is interpolated into `<zcode_home>/projects/<name>/...`, so a
    // separator or a `..` would move this session's transcript and auto memory
    // out of the `projects/` tree -- one level up is `<zcode_home>` itself,
    // which holds the config, the credential store and the policy file. An
    // invalid value degrades to the derived slug rather than writing
    // somewhere surprising.
    const refused = [_][]const u8{
        "",
        "   ",
        ".",
        "..",
        "../escape",
        "a/b",
        "a\\b",
        "/absolute",
        "trailing/",
        "nul\x00byte",
        "newline\nname",
    };
    for (refused) |value| {
        env.clearOverrides();
        try env.setOverride("CLAUDE_CODE_PROJECT_DIR_NAME", value);
        try testing.expect(projectDirNameOverride() == null);
    }

    // A name longer than one path component can be is refused too, so the
    // failure is a readable fallback rather than ENAMETOOLONG from somewhere
    // deep in a write.
    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_PROJECT_DIR_NAME", comptime_str.repeat("n", 256));
    try testing.expect(projectDirNameOverride() == null);

    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_PROJECT_DIR_NAME", comptime_str.repeat("n", 255));
    try testing.expect(projectDirNameOverride() != null);

    // A dotted name that is neither `.` nor `..` is an ordinary directory.
    env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_PROJECT_DIR_NAME", ".hidden-tenant");
    try testing.expectEqualStrings(".hidden-tenant", projectDirNameOverride().?);
}
