//! The OS sandbox's PROTECTED PATHS -- the writes it refuses even inside a
//! directory a sandboxed command is otherwise allowed to write.
//!
//! sandboxing.md, "Protected paths": "Inside the directories that sandboxed
//! commands can write to, the sandbox still denies writes to the files Claude
//! Code loads configuration and code from. A command that could edit those
//! files could grant itself permissions, or add a hook or MCP server that
//! Claude Code runs outside the sandbox."
//!
//! TWO DIFFERENT LISTS WITH THE SAME NAME. The same page is explicit about
//! it: "The permission system has its own protected paths, which control what
//! Claude Code approves before a tool runs; the sandbox's list applies to a
//! command that is already running." `core/path_safety.zig` holds the
//! PERMISSION layer's list, and it is deliberately much broader (`.npmrc`,
//! `.bazelrc`, a Gradle wrapper, ...) because it is answering "may this tool
//! call be auto-approved?". This module holds the SANDBOX's list, which is
//! answering "may this already-running command write here?" -- a kernel-level
//! deny with no prompt behind it, so it stays exactly as wide as the published
//! four groups and no wider.
//!
//! WHY THIS IS THE LAYER THAT HAS TO HOLD. permission-modes.md's
//! protected-path table gives `bypassPermissions` the outcome "Allowed", and
//! sandboxing.md's comparison table says the sandbox "holds regardless of what
//! the model chose to run". So in a `bypassPermissions` session the permission
//! layer has stepped aside by design and this list is the only thing left. It
//! also has to outrank the operator's own grants: "If you add an `allowWrite`
//! entry or an `Edit` allow rule that covers one of these paths, the
//! protection still applies." That is why `tools/shell.zig` emits these denies
//! AFTER the whole `sandbox.filesystem` policy rather than merging them into
//! it -- both backends are last-rule-wins, and a configured
//! `allowWrite: ["<workdir>/.claude/settings.json"]` is NARROWER than the
//! `.claude` deny, so any ordering that sorted the two together would let the
//! grant win.
//!
//! A FUNCTION OF THE ROOTS, NOT A LAUNCH-TIME SNAPSHOT. Every group but the
//! config homes is anchored on a directory the sandbox grants write to, and a
//! session's set of those MOVES: `EnterWorktree` repoints the working
//! directory at a worktree, and `--add-dir` /
//! `permissions.additionalDirectories` roots are granted beside it. So
//! `collectRoots` takes the roots the backend is actually granting and
//! `tools/shell.zig` calls it per command, with
//! `sandbox_settings.Policy.protected_write_paths` kept as the floor that
//! carries the config homes. Collected once from the launch directory
//! instead, the list would leave a worktree's own `.claude/settings.json` and
//! `.claude/hooks` writable -- which is this file's own reason for existing,
//! quoted above, aimed at the next session launched in that worktree.
//!
//! THE ONE OFF SWITCH is the documented one: "To turn the protection off, set
//! `filesystem.disabled`, which also turns off the rest of filesystem
//! isolation." So these entries share the lifetime of the `sandbox.filesystem`
//! entries and NOT that of the `credentials.files` denies, which survive it.
//!
//! PLATFORM DIFFERENCE, and it is the documented one. macOS Seatbelt denies by
//! path pattern, so a protected path that does not exist yet cannot be
//! CREATED either. bwrap has no deny primitive and expresses a write deny as
//! `--ro-bind-try`, which is a silent no-op for a path that is not there --
//! exactly what sandboxing.md says of the bare-repository group: "On Linux and
//! WSL2, a sandboxed command can create one where none exists." The asymmetry
//! falls out of the mechanism rather than being chosen here.

const std = @import("std");
const rt = @import("zcode_runtime");
const paths = @import("paths.zig");
const env_mod = @import("env.zig");
const sandbox_mod = @import("sandbox.zig");

/// `.claude` members that are protected in the working directory AND in every
/// directory above it.
///
/// Group one of the published list: "the `.claude` settings files, the
/// `.claude/skills`, `.claude/agents`, `.claude/commands`, and `.claude/hooks`
/// directories, `.mcp.json`, and the files Claude Code runs on its own, such
/// as `.claude/workflows` and `.claude/scheduled_tasks.json`".
///
/// The whole `.claude` directory is NOT denied. It holds session-local working
/// files too (`.claude/worktrees` is zcode's own, and
/// `core/path_safety.zig` already carries a structural exception for it), and a
/// blanket deny would stop a sandboxed command touching those without any
/// published sentence asking for it.
const ancestor_claude_members = [_][]const u8{
    "settings.json",
    "settings.local.json",
    "skills",
    "agents",
    "commands",
    "hooks",
    "workflows",
    "scheduled_tasks.json",
};

/// Shell startup and shutdown files, protected in the working directory only.
///
/// The published text names two of them ("shell startup files such as
/// `.bashrc` and `.zshrc`"), and "such as" is doing real work: every file in
/// this family is the same persistence vector, and a partial list is worse
/// than none -- `core/path_safety.zig` carries the same argument for the same
/// family, after `.bash_profile` was listed while `.bash_login`, the file bash
/// reads when `.bash_profile` is absent, was not.
const workdir_shell_startup_files = [_][]const u8{
    ".bashrc",
    ".bash_profile",
    ".bash_login",
    ".bash_aliases",
    ".bash_logout",
    ".zshrc",
    ".zshenv",
    ".zprofile",
    ".zlogin",
    ".zlogout",
    ".profile",
};

/// The rest of group two: "`.gitconfig`, the `.vscode` and `.idea`
/// directories, and `hooks` and `config` inside `.git`".
const workdir_only_entries = [_][]const u8{
    ".gitconfig",
    ".vscode",
    ".idea",
    ".git/hooks",
    ".git/config",
};

/// Group three, the bare-repository guard: "`HEAD`, `objects`, and `refs` at
/// the top level" of the working directory. A `HEAD` beside `objects` and
/// `refs` turns the working directory ITSELF into a git repository, which
/// relocates every subsequent git command's hook and config lookup into paths
/// the sandbox has not denied.
const workdir_bare_repo_always = [_][]const u8{
    "HEAD",
    "objects",
    "refs",
};

/// `collectRoots` for a session with ONE writable root, every group included.
///
/// This is `sandbox_settings.load`'s call: the launch workspace and the config
/// homes, which become `Policy.protected_write_paths` -- the floor the
/// backends then add this command's own roots to. See `collectRoots` for why
/// one root is not the whole answer.
pub fn collect(arena: std.mem.Allocator, cwd: []const u8) ![]const []const u8 {
    return collectRoots(arena, &.{cwd}, .all);
}

/// Which of the published groups `collectRoots` emits.
pub const Groups = enum {
    /// All four: the config homes plus the three workspace-anchored groups
    /// for every root.
    all,
    /// The three workspace-anchored groups only. For a caller that already
    /// carries the config homes and is adding roots to a list that has them
    /// -- `tools/shell.zig`, which emits `Policy.protected_write_paths` and
    /// then the roots THIS command is granting.
    workspace_only,
};

/// Collect every protected path for a session whose WRITABLE ROOTS are
/// `roots`, as absolute paths with no trailing separator, allocated from
/// `arena`.
///
/// WHY A LIST OF ROOTS AND NOT ONE WORKING DIRECTORY. A session grants write
/// to more than one place, and the set moves during the session:
///
///   * `EnterWorktree` repoints the session at its worktree
///     (`agent_runtime.syncSessionWorktreeCwd`), which becomes both the new
///     request `cwd` and an additional writable root;
///   * every `--add-dir` / `permissions.additionalDirectories` root is
///     granted write "beside the workspace" by both backends.
///
/// A list collected once from the launch working directory protects exactly
/// one of those, which leaves the worktree's own `.claude/settings.json`,
/// `.claude/hooks` and `.mcp.json` writable by a sandboxed command -- the
/// escape this module's header names as the reason the list exists. So the
/// backends ask for the roots they are actually granting, at emit time.
///
/// The list needs no ordering discipline of its own, unlike
/// `sandbox_settings.broaderFirst`: every entry is a WRITE DENY, and two
/// denies cannot disagree however they overlap. What matters is where the
/// whole list goes -- after the configured policy -- which is the backends'
/// job. There is no read half and no allow direction here.
///
/// A path can be produced twice (the config home is also an ancestor of a
/// workspace inside it; a symlinked root is emitted at both spellings; two
/// roots in the same repository share every ancestor above them). The
/// returned list carries each distinct path once, in first-appearance order.
pub fn collectRoots(
    arena: std.mem.Allocator,
    roots: []const []const u8,
    groups: Groups,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;

    // Group four: the config homes. Broadest and least root-dependent, so it
    // goes first.
    if (groups == .all) try appendConfigHomes(arena, &out);

    for (roots) |cwd| {
        // Every other group is anchored on a root, and a relative one would
        // make each entry a path the kernel resolves against the CHILD's
        // working directory rather than the one the session meant. Callers
        // hand this function resolved absolute roots; one that is not
        // contributes nothing, rather than a list of denies aimed at whatever
        // `repo/.bashrc` happens to mean at exec time.
        if (!std.fs.path.isAbsolute(cwd)) continue;

        try appendWorkspaceGroups(arena, &out, cwd);

        // And again at the path the KERNEL resolves the root to, when the two
        // spellings differ. Both backends match the resolved path -- the same
        // reason `--add-dir /tmp/scratch` is granted as
        // `/private/tmp/scratch` on macOS -- so a deny written only at the
        // caller's spelling would match nothing when the root is reached
        // through a symlink. Emitting both is the cheap, fail-closed answer.
        var resolve_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (sandbox_mod.sandboxGrantPath(cwd, &resolve_buf)) |resolved| {
            if (!std.mem.eql(u8, resolved, cwd)) {
                try appendWorkspaceGroups(arena, &out, try arena.dupe(u8, resolved));
            }
        }
    }

    return dedupe(arena, out.items);
}

/// Drop repeated entries, keeping first-appearance order.
///
/// One duplicate deny costs one line and changes nothing, which is why the
/// single-root version of this list never bothered. With several roots it is
/// no longer one line: two roots in the same repository walk the same
/// ancestors to `/`, so every ancestor entry would be emitted once per root
/// -- eight `.claude` members and `.mcp.json` per directory, per root, in an
/// argv bwrap has to parse and a Seatbelt profile the kernel has to compile.
fn dedupe(arena: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(arena);
    var out: std.ArrayList([]const u8) = .empty;
    try out.ensureTotalCapacity(arena, items.len);
    for (items) |path| {
        if ((try seen.getOrPut(arena, path)).found_existing) continue;
        out.appendAssumeCapacity(path);
    }
    return out.toOwnedSlice(arena);
}

/// The three workspace-anchored groups, for one spelling of the workspace.
fn appendWorkspaceGroups(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    cwd: []const u8,
) !void {
    // Group one: `cwd` and every directory above it.
    {
        var dir: ?[]const u8 = cwd;
        while (dir) |d| {
            for (ancestor_claude_members) |member| {
                try out.append(arena, try std.fs.path.join(arena, &.{ d, ".claude", member }));
            }
            try out.append(arena, try std.fs.path.join(arena, &.{ d, paths.mcpJsonName }));
            // zcode's own workspace config home. The published list names the
            // reference's spellings; zcode reads the SAME surfaces out of
            // `.zcode` (`core/paths.zig`'s `PRIMARY_WORKSPACE_DIR`), and a
            // list that protected only the names zcode inherited would leave
            // its own agents, commands and hooks writable by a sandboxed
            // command. Denied wholesale because every member of it is
            // configuration or code zcode runs, with no working files mixed
            // in.
            try out.append(arena, try std.fs.path.join(arena, &.{ d, paths.PRIMARY_WORKSPACE_DIR }));
            const parent = std.fs.path.dirname(d) orelse break;
            if (std.mem.eql(u8, parent, d)) break;
            dir = parent;
        }
    }

    // Group two: the working directory only.
    for (workdir_shell_startup_files) |name| {
        try out.append(arena, try std.fs.path.join(arena, &.{ cwd, name }));
    }
    for (workdir_only_entries) |rel| {
        try out.append(arena, try std.fs.path.join(arena, &.{ cwd, rel }));
    }

    // Group three: the bare-repository guard at the top level of the working
    // directory.
    for (workdir_bare_repo_always) |name| {
        try out.append(arena, try std.fs.path.join(arena, &.{ cwd, name }));
    }
    try appendBareRepoConditionals(arena, out, cwd);
}

/// Group four: "In `~/.claude`, or the directory `CLAUDE_CONFIG_DIR` points
/// to: most of its contents, plus `~/.claude.json` and the
/// `.credentials.json` credential store", plus zcode's own config home.
///
/// Rounded UP from "most of its contents" to the whole directory on purpose.
/// The published sentence does not enumerate the exceptions, and the two
/// readings differ only in the permissive direction: a file in the config home
/// that the docs would have left writable becomes read-only to a sandboxed
/// command, which costs nothing (nothing zcode writes there is written by a
/// Bash child) and the opposite guess would leave a configuration file open.
fn appendConfigHomes(arena: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
    // zcode's own home: `~/.zcode`, or `$XDG_CONFIG_HOME/zcode`. This is where
    // zcode's `config.toml`, its policy settings, its permission rules and its
    // own agents/commands/skills/hooks live, so it is this list's first
    // entry for zcode exactly as `~/.claude` is for the reference.
    if (paths.resolve(arena)) |set| {
        try out.append(arena, set.zcode_home);
    } else |_| {}

    // `~/.claude`, which `settings_sources.zig` reads as the user scope, and
    // `~/.claude.json`.
    if (paths.claudeHomeDir(arena)) |dir| {
        try out.append(arena, dir);
    } else |_| {}
    if (env_mod.getenv("HOME")) |home| {
        if (home.len > 0) {
            try out.append(arena, try std.fs.path.join(arena, &.{ home, ".claude.json" }));
        }
    }

    // `CLAUDE_CONFIG_DIR`, when the operator relocated the config home.
    if (env_mod.getenv("CLAUDE_CONFIG_DIR")) |dir| {
        const trimmed = std.mem.trim(u8, dir, " \t\r\n");
        if (trimmed.len > 0 and std.fs.path.isAbsolute(trimmed)) {
            try out.append(arena, try std.fs.path.resolve(arena, &.{trimmed}));
        }
    }
}

/// The conditional half of group three: "plus existing `config` and `hooks`
/// entries there when a `HEAD` file or symlink sits beside them. A file named
/// `config` is denied even with no `HEAD`."
///
/// Both conditions are stat-driven rather than unconditional, and that is the
/// whole point of them: `config/` and `hooks/` are ordinary directory names in
/// real repositories, and denying writes to a project's own `config/` tree
/// would break ordinary work on every sandboxed session. A `HEAD` beside them
/// -- or a `config` that is a plain FILE -- is what makes the pair look like a
/// bare repository instead.
///
/// The stat happens where the caller calls: `sandbox_settings.load` runs it
/// once for the launch workspace, and the backends re-run it per command for
/// the roots they are granting, so a `HEAD` that appears mid-session is
/// picked up by the next command rather than never. That also keeps the one
/// remaining hole the published text already names: a `HEAD` created DURING a
/// command is not protected for that command, which on macOS cannot happen at
/// all (`HEAD` is in the unconditional group and Seatbelt denies creating it)
/// and on Linux is the documented carve-out -- "On Linux and WSL2, a
/// sandboxed command can create one where none exists".
fn appendBareRepoConditionals(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    cwd: []const u8,
) !void {
    const head = try std.fs.path.join(arena, &.{ cwd, "HEAD" });
    const head_present = entryExists(head);

    const config = try std.fs.path.join(arena, &.{ cwd, "config" });
    if (head_present or entryIsNonDirectory(config)) {
        try out.append(arena, config);
    }
    if (head_present) {
        try out.append(arena, try std.fs.path.join(arena, &.{ cwd, "hooks" }));
    }
}

/// Does `path` name something that exists -- a file, a directory, or a
/// symlink, including a DANGLING one?
///
/// `statFile` follows symlinks, so a `HEAD` symlink whose target is missing
/// would otherwise read as absent. The published sentence says "a `HEAD` file
/// or symlink", so the link itself is the thing being looked for, and
/// `access`-style existence is the question. Fails CLOSED is not available
/// here: there is nothing to deny if the entry really is absent, and a
/// `false` only means `config`/`hooks` keep the writability an ordinary
/// repository needs.
fn entryExists(path: []const u8) bool {
    const dir = std.Io.Dir.cwd();
    if (dir.statFile(rt.io, path, .{})) |_| return true else |_| {}
    // A dangling symlink: the link exists, its target does not.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = dir.readLink(rt.io, path, &buf) catch return false;
    return true;
}

/// Does `path` exist and name something that is NOT a directory?
fn entryIsNonDirectory(path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch return false;
    return st.kind != .directory;
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

fn listHas(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

test "the working-directory group covers the .claude config surfaces and .mcp.json" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collect(arena, "/work/repo");

    try testing.expect(listHas(list, "/work/repo/.mcp.json"));
    try testing.expect(listHas(list, "/work/repo/.claude/settings.json"));
    try testing.expect(listHas(list, "/work/repo/.claude/settings.local.json"));
    try testing.expect(listHas(list, "/work/repo/.claude/hooks"));
    try testing.expect(listHas(list, "/work/repo/.claude/agents"));
    try testing.expect(listHas(list, "/work/repo/.claude/commands"));
    try testing.expect(listHas(list, "/work/repo/.claude/skills"));
    try testing.expect(listHas(list, "/work/repo/.claude/workflows"));
    try testing.expect(listHas(list, "/work/repo/.claude/scheduled_tasks.json"));
    try testing.expect(listHas(list, "/work/repo/.zcode"));
}

test "the first group reaches the directories above the working directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collect(arena, "/work/repo/nested");

    // "In your working directory and the directories above it".
    try testing.expect(listHas(list, "/work/repo/.mcp.json"));
    try testing.expect(listHas(list, "/work/.mcp.json"));
    try testing.expect(listHas(list, "/.mcp.json"));
    try testing.expect(listHas(list, "/work/repo/.claude/hooks"));
    try testing.expect(listHas(list, "/work/.claude/hooks"));
}

test "the working-directory-only group does not reach the directories above it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collect(arena, "/work/repo/nested");

    // "In your working directory only: shell startup files such as .bashrc
    // and .zshrc, .gitconfig, the .vscode and .idea directories, and `hooks`
    // and `config` inside `.git`."
    try testing.expect(listHas(list, "/work/repo/nested/.bashrc"));
    try testing.expect(listHas(list, "/work/repo/nested/.zshrc"));
    try testing.expect(listHas(list, "/work/repo/nested/.gitconfig"));
    try testing.expect(listHas(list, "/work/repo/nested/.vscode"));
    try testing.expect(listHas(list, "/work/repo/nested/.idea"));
    try testing.expect(listHas(list, "/work/repo/nested/.git/hooks"));
    try testing.expect(listHas(list, "/work/repo/nested/.git/config"));

    try testing.expect(!listHas(list, "/work/repo/.bashrc"));
    try testing.expect(!listHas(list, "/work/repo/.git/hooks"));
    try testing.expect(!listHas(list, "/work/.gitconfig"));
}

test "the shell startup family is complete, not just .bashrc and .zshrc" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collect(arena, "/work/repo");
    // `.bash_login` is what bash reads when `.bash_profile` is absent, and
    // `.zlogin`/`.zshenv` are the zsh counterparts: the same persistence
    // vector, so listing some and not others protects nothing.
    for ([_][]const u8{
        "/work/repo/.bash_profile",
        "/work/repo/.bash_login",
        "/work/repo/.bash_logout",
        "/work/repo/.bash_aliases",
        "/work/repo/.zshenv",
        "/work/repo/.zprofile",
        "/work/repo/.zlogin",
        "/work/repo/.zlogout",
        "/work/repo/.profile",
    }) |path| {
        try testing.expect(listHas(list, path));
    }
}

test "the bare-repository guard always covers HEAD, objects and refs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collect(arena, "/work/repo");

    try testing.expect(listHas(list, "/work/repo/HEAD"));
    try testing.expect(listHas(list, "/work/repo/objects"));
    try testing.expect(listHas(list, "/work/repo/refs"));
}

test "a top-level config DIRECTORY with no HEAD beside it stays writable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // An ordinary repository with a `config/` directory and no `HEAD`. The
    // published rule is about a bare repository, and denying writes to a
    // project's own `config/` tree would break ordinary work.
    try tmp.dir.createDirPath(rt.io, "config");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = try collect(arena, cwd);

    const config = try std.fs.path.join(arena, &.{ cwd, "config" });
    const hooks = try std.fs.path.join(arena, &.{ cwd, "hooks" });
    try testing.expect(!listHas(list, config));
    try testing.expect(!listHas(list, hooks));
}

test "a top-level config FILE is protected even with no HEAD" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "config", .data = "[core]\n" });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = try collect(arena, cwd);

    const config = try std.fs.path.join(arena, &.{ cwd, "config" });
    try testing.expect(listHas(list, config));
}

test "a HEAD beside them protects the top-level config and hooks entries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.createDirPath(rt.io, "config");
    try tmp.dir.createDirPath(rt.io, "hooks");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = try collect(arena, cwd);

    const config = try std.fs.path.join(arena, &.{ cwd, "config" });
    const hooks = try std.fs.path.join(arena, &.{ cwd, "hooks" });
    try testing.expect(listHas(list, config));
    try testing.expect(listHas(list, hooks));
}

test "the config homes are protected" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collect(arena, "/work/repo");

    const home = env_mod.getenv("HOME") orelse return error.SkipZigTest;
    const claude_home = try std.fs.path.join(arena, &.{ home, ".claude" });
    const claude_json = try std.fs.path.join(arena, &.{ home, ".claude.json" });
    try testing.expect(listHas(list, claude_home));
    try testing.expect(listHas(list, claude_json));

    // And zcode's own config home, wherever `paths.resolve` put it.
    var set = try paths.resolve(testing.allocator);
    defer set.deinit(testing.allocator);
    try testing.expect(listHas(list, set.zcode_home));
}

test "no entry is a relative path or carries a trailing separator" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collect(arena, "/work/repo");
    try testing.expect(list.len > 0);
    for (list) |path| {
        try testing.expect(std.fs.path.isAbsolute(path));
        try testing.expect(path.len == 1 or path[path.len - 1] != std.fs.path.sep);
    }
}

test "a workspace reached through a symlink is protected at both spellings" {
    // Both backends match the path the KERNEL resolves to, so a deny written
    // only at the caller's spelling would match nothing. The list carries
    // both; a duplicate deny costs one line and a missing one costs the
    // protection.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The paths are JOINED rather than realpath'd: `link` has to stay the
    // unresolved spelling, which is the whole premise.
    const real = try std.fs.path.join(arena, &.{ root, "real" });
    const link = try std.fs.path.join(arena, &.{ root, "link" });

    try std.Io.Dir.cwd().createDirPath(rt.io, real);
    tmp.dir.symLink(rt.io, real, "link", .{ .is_directory = true }) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.SkipZigTest,
    };

    const list = try collect(arena, link);

    const via_link = try std.fs.path.join(arena, &.{ link, ".mcp.json" });
    try testing.expect(listHas(list, via_link));

    var resolve_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = sandbox_mod.sandboxGrantPath(link, &resolve_buf) orelse
        return error.SkipZigTest;
    if (std.mem.eql(u8, resolved, link)) return error.SkipZigTest;
    const via_real = try std.fs.path.join(arena, &.{ resolved, ".mcp.json" });
    try testing.expect(listHas(list, via_real));
}

test "a relative cwd contributes no workspace-anchored entry" {
    // `collect` is only ever handed a resolved absolute workspace, and a
    // relative one would otherwise emit denies the kernel resolves against
    // the CHILD's working directory. Every workspace-anchored group drops out
    // and only the config homes remain.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collect(arena, "repo");
    for (list) |path| try testing.expect(std.fs.path.isAbsolute(path));
    try testing.expect(!listHas(list, "repo/.mcp.json"));
    try testing.expect(!listHas(list, "repo/.bashrc"));
}

test "bench-r26 fix-up: every writable root gets its own workspace groups" {
    // A session has more than one writable root: the working directory, which
    // MOVES when `EnterWorktree` repoints it, plus every `--add-dir` /
    // `permissions.additionalDirectories` root. A list collected from one of
    // them protects only that one, so the backends hand every root they are
    // granting.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collectRoots(
        arena,
        &.{ "/work/repo", "/work/repo/.claude/worktrees/wf_1", "/srv/added" },
        .workspace_only,
    );

    for ([_][]const u8{
        "/work/repo/.mcp.json",
        "/work/repo/.claude/settings.json",
        "/work/repo/.claude/worktrees/wf_1/.mcp.json",
        "/work/repo/.claude/worktrees/wf_1/.claude/settings.json",
        "/work/repo/.claude/worktrees/wf_1/.claude/hooks",
        "/work/repo/.claude/worktrees/wf_1/.git/config",
        "/work/repo/.claude/worktrees/wf_1/.bashrc",
        "/srv/added/.mcp.json",
        "/srv/added/.claude/agents",
        "/srv/added/.zshrc",
    }) |path| {
        if (!listHas(list, path)) {
            std.debug.print("missing protected path: {s}\n", .{path});
            return error.MissingProtectedPath;
        }
    }

    // `workspace_only` leaves the config homes to the caller that already
    // carries them, so this list is purely root-derived.
    if (env_mod.getenv("HOME")) |home| {
        if (home.len > 0) {
            const claude_json = try std.fs.path.join(arena, &.{ home, ".claude.json" });
            try testing.expect(!listHas(list, claude_json));
        }
    }

    // Roots that share ancestors would otherwise emit the same ancestor
    // entry once per root -- the worktree walk passes through `/work/repo`
    // and `/work` on its way up.
    for (list, 0..) |path, i| {
        for (list[i + 1 ..]) |other| {
            if (std.mem.eql(u8, path, other)) {
                std.debug.print("duplicate protected path: {s}\n", .{path});
                return error.DuplicateProtectedPath;
            }
        }
    }
}
