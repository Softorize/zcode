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
///
/// `.git/commondir` is the same entry as `config` under another name. git
/// reads a `commondir` file in ANY git directory, not only a linked
/// worktree's, and then takes `config` (and `hooks`) from the directory it
/// names: one line of text redirects every later git command to a config the
/// sandbox never denied, `core.fsmonitor` included. An ordinary repository
/// has no such file, so denying it costs nothing.
const workdir_only_entries = [_][]const u8{
    ".gitconfig",
    ".vscode",
    ".idea",
    ".git/hooks",
    ".git/config",
    ".git/commondir",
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

    // A linked worktree's `.git` is a FILE (`gitdir: <path>`), and rewriting
    // it points every later git command at a directory the sandbox never
    // denied. The members above name paths under a `.git` DIRECTORY and so
    // match nothing here; the file itself and the `commondir` in the git
    // directory it names are what carry the config.
    const dot_git = try std.fs.path.join(arena, &.{ cwd, ".git" });
    if (entryIsNonDirectory(dot_git)) {
        try out.append(arena, dot_git);
        if (try linkedGitDir(arena, cwd)) |git_dir| {
            try out.append(arena, try std.fs.path.join(arena, &.{ git_dir, "commondir" }));
        }
    }

    // Group three: the bare-repository guard at the top level of the working
    // directory.
    for (workdir_bare_repo_always) |name| {
        try out.append(arena, try std.fs.path.join(arena, &.{ cwd, name }));
    }
    try appendBareRepoConditionals(arena, out, cwd);
}

/// The directories whose own NAME a sandboxed command may not create or
/// replace, for a session whose writable roots are `roots`. Which of them it
/// may not take away either is `collectUnremovable`'s answer.
///
/// Every member above is denied by path, and a path is a string the kernel
/// matches at the moment of the write. Renaming the directory that holds the
/// members is a write to that directory's name, not to any member, so
/// `mv .git _g; echo ... >> _g/config; mv _g .git` rebuilt `.git/config` past
/// every deny on it, and the same with `.claude`. The cure is to deny the
/// container node itself while leaving what is inside it writable:
///
///   * `.git` at each root. A commit, a checkout, a stash, a gc and a
///     `worktree add` only ever write inside it.
///   * `.claude` at each root and every directory above it, which is where
///     group one's members live.
///   * the git directory a linked worktree's `.git` file names, whose
///     `commondir` is protected.
///
/// Seatbelt turns this into a create-and-data deny on the node alone, which
/// refuses a rename, symlink or hard link INTO the name, a `mkdir` where none
/// exists, and a rewrite of a worktree's `.git` file, while leaving every
/// write inside the directory alone. bwrap cannot deny creation at all; see
/// `collectPinnedDirs` for what it does instead.
///
/// The one cost: where `.claude` or `.git` does not exist yet at a root, a
/// sandboxed command cannot create it. `git init` at a root already failed,
/// since `.git/hooks` and `.git/config` are protected; a `.claude` has to be
/// made outside the sandbox (zcode's own `EnterWorktree` does that).
pub fn collectContainers(
    arena: std.mem.Allocator,
    roots: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (roots) |root| {
        if (!std.fs.path.isAbsolute(root)) continue;
        try appendContainers(arena, &out, root);
        var resolve_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (sandbox_mod.sandboxGrantPath(root, &resolve_buf)) |resolved| {
            if (!std.mem.eql(u8, resolved, root)) {
                try appendContainers(arena, &out, try arena.dupe(u8, resolved));
            }
        }
    }
    return dedupe(arena, out.items);
}

fn appendContainers(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    root: []const u8,
) !void {
    try out.append(arena, try std.fs.path.join(arena, &.{ root, ".git" }));
    var dir: ?[]const u8 = root;
    while (dir) |d| {
        try out.append(arena, try std.fs.path.join(arena, &.{ d, ".claude" }));
        dir = parentDir(d);
    }
    if (try linkedGitDir(arena, root)) |git_dir| try out.append(arena, git_dir);
}

/// The directories a sandboxed command may not rename or remove, though it
/// may write inside them:
///
///   * every root and every directory above one. A root is protected by path
///     too, so renaming it away and back with new contents walks past every
///     deny under it exactly as renaming `.git` did. The launch working
///     directory cannot be renamed anyway (its parent is not writable), but a
///     root inside another root can -- a worktree under `.claude/worktrees`,
///     an `--add-dir` inside the workspace -- and so can any directory
///     between the two. Denying the chain up to `/` is simpler than working
///     out which links are writable; a deny no root reaches is a no-op.
///   * `.git` at each root and a linked worktree's git directory, which hold
///     the config and hooks.
///   * a `.claude` that holds a protected member NOW. Taking one away takes
///     its `settings.json` with it, and with it the project's own deny
///     rules -- a command granting itself permissions, which is what the
///     list exists to stop. A `.claude` with nothing protected in it may go:
///     `git stash -u` and `git clean` remove an untracked one, the
///     create-deny in `collectContainers` stops a planted one coming back,
///     and on macOS no member can appear in it during the command.
pub fn collectUnremovable(
    arena: std.mem.Allocator,
    roots: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (roots) |root| {
        if (!std.fs.path.isAbsolute(root)) continue;
        try appendUnremovable(arena, &out, root);
        var resolve_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (sandbox_mod.sandboxGrantPath(root, &resolve_buf)) |resolved| {
            if (!std.mem.eql(u8, resolved, root)) {
                try appendUnremovable(arena, &out, try arena.dupe(u8, resolved));
            }
        }
    }
    return dedupe(arena, out.items);
}

fn appendUnremovable(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    root: []const u8,
) !void {
    try appendSelfAndAncestors(arena, out, root);
    try out.append(arena, try std.fs.path.join(arena, &.{ root, ".git" }));
    if (try linkedGitDir(arena, root)) |git_dir| try out.append(arena, git_dir);
    var dir: ?[]const u8 = root;
    while (dir) |d| {
        const claude = try std.fs.path.join(arena, &.{ d, ".claude" });
        if (try holdsProtectedMember(arena, claude)) try out.append(arena, claude);
        dir = parentDir(d);
    }
}

/// Does the `.claude` directory at `claude` hold any of group one's members?
fn holdsProtectedMember(arena: std.mem.Allocator, claude: []const u8) !bool {
    for (ancestor_claude_members) |member| {
        if (entryExists(try std.fs.path.join(arena, &.{ claude, member }))) return true;
    }
    return false;
}

fn appendSelfAndAncestors(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    root: []const u8,
) !void {
    var dir: ?[]const u8 = root;
    while (dir) |d| {
        // `/` itself: nothing renames it, and an entry for it is noise.
        if (parentDir(d) == null) break;
        try out.append(arena, d);
        dir = parentDir(d);
    }
}

/// The bwrap half of `collectUnremovable`: the directories to bind onto
/// themselves, read-write, so that each is a mount point and
/// `rename(2)`/`rmdir(2)` refuse it with `EBUSY`.
///
/// bwrap has no deny primitive, and a read-only bind on `.git` would stop
/// every commit. A read-write bind of a directory onto itself changes
/// nothing a command can read or write and makes the directory immovable,
/// which is the whole requirement. It also moves the read-only members with
/// it no longer: before, `mv .git _g` carried the `.git/config` mount away
/// with the directory and left the name `.git` free for a fresh one.
///
/// `roots` are the RESOLVED writable roots, as bound. Only a directory that
/// exists and lies strictly INSIDE a root is returned. A bind of anything
/// else would make writable a directory the sandbox had left read-only,
/// which is why the ancestors above the outermost root (that
/// `collectUnremovable` names on macOS) are left out; and an outermost root
/// is already a mount point of its own from the bind that grants it. A root
/// inside another one is not -- the outer root's bind, made after it, covers
/// it -- so it is returned. Sorted so that a directory comes before
/// everything under it: bwrap applies binds in order, and a later bind of an
/// outer directory would cover an inner one.
pub fn collectPinnedDirs(
    arena: std.mem.Allocator,
    roots: []const []const u8,
) ![]const []const u8 {
    var candidates: std.ArrayList([]const u8) = .empty;
    for (roots) |root| {
        if (!std.fs.path.isAbsolute(root)) continue;
        try appendUnremovable(arena, &candidates, root);
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (try dedupe(arena, candidates.items)) |path| {
        if (!strictlyInsideAnyRoot(path, roots)) continue;
        const st = std.Io.Dir.cwd().statFile(rt.io, path, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .directory) continue;
        try out.append(arena, path);
    }
    std.mem.sort([]const u8, out.items, {}, shallowerFirst);
    return out.items;
}

fn shallowerFirst(_: void, a: []const u8, b: []const u8) bool {
    const da = std.mem.count(u8, a, "/");
    const db = std.mem.count(u8, b, "/");
    if (da != db) return da < db;
    return std.mem.lessThan(u8, a, b);
}

fn strictlyInsideAnyRoot(path: []const u8, roots: []const []const u8) bool {
    for (roots) |root| {
        if (!std.fs.path.isAbsolute(root)) continue;
        if (path.len > root.len and std.mem.startsWith(u8, path, root) and
            (path[root.len] == '/' or std.mem.eql(u8, root, "/"))) return true;
    }
    return false;
}

fn parentDir(path: []const u8) ?[]const u8 {
    const parent = std.fs.path.dirname(path) orelse return null;
    if (std.mem.eql(u8, parent, path)) return null;
    return parent;
}

/// The git directory a linked worktree's `<root>/.git` file names, as an
/// absolute path, or null when `.git` is not such a file.
///
/// Read with a small cap and no error: the file is one line, and a `.git`
/// that cannot be read is one whose git directory zcode cannot protect
/// anyway -- the file itself is still denied by the caller.
fn linkedGitDir(arena: std.mem.Allocator, root: []const u8) !?[]const u8 {
    const dot_git = try std.fs.path.join(arena, &.{ root, ".git" });
    const st = std.Io.Dir.cwd().statFile(rt.io, dot_git, .{ .follow_symlinks = false }) catch return null;
    if (st.kind != .file) return null;
    var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const bytes = std.Io.Dir.cwd().readFile(rt.io, dot_git, &buf) catch return null;
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, bytes, prefix)) return null;
    const target = std.mem.trim(u8, bytes[prefix.len..], " \t\r\n");
    if (target.len == 0) return null;
    return try std.fs.path.resolve(arena, &.{ root, target });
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

test "the directories holding protected members are containers, at every root" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collectContainers(arena, &.{ "/work/repo", "/work/repo/.claude/worktrees/wf_1" });
    for ([_][]const u8{
        "/work/repo/.git",
        "/work/repo/.claude",
        // `.claude` members are protected above the root too.
        "/work/.claude",
        "/work/repo/.claude/worktrees/wf_1/.git",
        "/work/repo/.claude/worktrees/wf_1/.claude",
    }) |path| {
        if (!listHas(list, path)) {
            std.debug.print("missing container: {s}\n", .{path});
            return error.MissingContainer;
        }
    }
    // A container is the node alone: nothing under `.git` is listed, so a
    // commit can still write there.
    for (list) |path| try testing.expect(std.mem.indexOf(u8, path, "/.git/") == null);
}

test "every root and every directory above it is unremovable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const list = try collectUnremovable(arena, &.{ "/work/repo", "/work/repo/.claude/worktrees/wf_1" });
    for ([_][]const u8{
        "/work/repo",
        "/work",
        "/work/repo/.claude/worktrees/wf_1",
        // The links between an outer root and an inner one: renaming one of
        // them carries the inner root away with it.
        "/work/repo/.claude/worktrees",
        "/work/repo/.claude",
    }) |path| {
        if (!listHas(list, path)) {
            std.debug.print("missing unremovable: {s}\n", .{path});
            return error.MissingUnremovable;
        }
    }
    try testing.expect(!listHas(list, "/"));
}

test ".git/commondir is protected: git takes config from wherever it points" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const list = try collect(arena_state.allocator(), "/work/repo");
    try testing.expect(listHas(list, "/work/repo/.git/commondir"));
}

test "a linked worktree's .git file and its git directory's commondir are protected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(rt.io, "main/.git/worktrees/wt");
    try tmp.dir.createDirPath(rt.io, "wt");
    const git_dir = try std.fs.path.join(arena, &.{ root, "main/.git/worktrees/wt" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "wt/.git", .data = try std.fmt.allocPrint(arena, "gitdir: {s}\n", .{git_dir}) });
    const wt = try std.fs.path.join(arena, &.{ root, "wt" });

    const list = try collect(arena, wt);
    try testing.expect(listHas(list, try std.fs.path.join(arena, &.{ wt, ".git" })));
    try testing.expect(listHas(list, try std.fs.path.join(arena, &.{ git_dir, "commondir" })));

    // And the git directory itself is a container: renaming it away and
    // making a new one is the same rebuild as `mv .git _g`.
    const containers = try collectContainers(arena, &.{wt});
    try testing.expect(listHas(containers, git_dir));

    // A relative `gitdir:` is taken relative to the worktree.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "wt/.git", .data = "gitdir: ../main/.git/worktrees/wt\n" });
    const relative = try collect(arena, wt);
    try testing.expect(listHas(relative, try std.fs.path.join(arena, &.{ git_dir, "commondir" })));
}

test "bwrap pins only existing directories inside a root, outermost first" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(rt.io, "repo/.git/hooks");
    try tmp.dir.createDirPath(rt.io, "repo/.claude/worktrees/wf_1");
    try tmp.dir.createDirPath(rt.io, "repo/.claude/hooks");
    const repo = try std.fs.path.join(arena, &.{ root, "repo" });
    const wf_1 = try std.fs.path.join(arena, &.{ root, "repo/.claude/worktrees/wf_1" });

    const list = try collectPinnedDirs(arena, &.{ wf_1, repo });
    // `repo` itself is not here: its own bind already makes it a mount
    // point. `wf_1` is, because `repo`'s bind covers the one that granted it.
    const expected = [_][]const u8{
        try std.fs.path.join(arena, &.{ repo, ".claude" }),
        try std.fs.path.join(arena, &.{ repo, ".git" }),
        try std.fs.path.join(arena, &.{ repo, ".claude/worktrees" }),
        wf_1,
    };
    try testing.expectEqual(expected.len, list.len);
    for (expected, list) |want, got| try testing.expectEqualStrings(want, got);

    // Nothing above the outermost root: a read-write bind there would make a
    // read-only directory writable.
    for (list) |path| try testing.expect(std.mem.startsWith(u8, path, repo));
    // And no container that does not exist (`wf_1/.git`, `wf_1/.claude`):
    // `--bind-try` would skip it, but a missing entry is also the honest list.
}

test "a .claude is unremovable only while it holds a protected member" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const claude = try std.fs.path.join(arena, &.{ root, ".claude" });

    // Only working files in it: `git stash -u` may remove it, and nothing
    // planted can be renamed back in (that is `collectContainers`' deny).
    try tmp.dir.createDirPath(rt.io, ".claude/worktrees");
    try testing.expect(!listHas(try collectUnremovable(arena, &.{root}), claude));
    try testing.expect(listHas(try collectContainers(arena, &.{root}), claude));

    // A settings file in it: moving the directory away would drop the
    // project's own deny rules.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.json", .data = "{}" });
    try testing.expect(listHas(try collectUnremovable(arena, &.{root}), claude));
    // `.git` is held either way.
    try testing.expect(listHas(try collectUnremovable(arena, &.{root}), try std.fs.path.join(arena, &.{ root, ".git" })));
}
