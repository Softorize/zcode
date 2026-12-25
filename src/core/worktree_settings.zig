//! The documented `worktree` settings.json object: `baseRef`,
//! `symlinkDirectories`, `sparsePaths` and `bgIsolation`.
//!
//! settings-reference#worktree
//! (https://code.claude.com/docs/en/settings-reference#worktree):
//! "Configure how Claude Code creates and manages git worktrees for
//! `--worktree`, the `EnterWorktree` tool, and isolated subagents and
//! background sessions", scope "Any file", type "object with `baseRef`,
//! `symlinkDirectories`, `sparsePaths`, and `bgIsolation`", default unset.
//!
//! This is a settings.json OBJECT, so it has no home in the flat TOML
//! `Config` and is read straight from the five settings sources here --
//! `core/sandbox_settings.zig` (`sandbox`) and `core/skill_settings.zig`
//! (`skillOverrides`) are the same shape for the same reason. Folding four
//! members of one documented object into four unrelated `Config` scalars
//! would also lose the thing the object is for: the members are read
//! together, by the worktree creation path, from call sites that hold no
//! `Config`.
//!
//! `worktree.location` is deliberately absent. It is documented as "Choose
//! the folder on a remote machine where Desktop SSH sessions create their
//! worktrees [...] Only the desktop app reads this key: `--worktree`, the
//! `EnterWorktree` tool, isolated subagents, and background sessions ignore
//! it", and zcode has no desktop app, so there is nothing here that could
//! honour it. `core/config_schema.zig` still accepts the enclosing object,
//! so writing it is not reported as an error.
//!
//! Three of the four members reach `cli/worktree_launch.zig`'s creation path:
//! `symlinkDirectories` is linked into a freshly git-created worktree,
//! `baseRef` picks the ref the `git worktree add` branches from, and
//! `sparsePaths` turns the creation into `add --no-checkout` + `git
//! sparse-checkout set` + `git checkout`. `bgIsolation` is parsed, validated
//! and reported here but NOT yet applied anywhere; its field comment says so.
//! Parsing is worth doing on its own as well as feeding those callers: it is
//! what makes the documented spellings the only accepted ones, so a
//! `"baseRef": "HEAD~1"` is a value this layer rejects rather than something a
//! later caller half-honours.

const std = @import("std");
const settings_sources = @import("settings_sources.zig");
const workspace_trust = @import("workspace_trust.zig");

/// `worktree.baseRef`: "Choose which ref new worktrees branch from."
pub const BaseRef = enum {
    /// "new worktrees branch from `origin/<default-branch>`" -- the default.
    fresh,
    /// "new worktrees branch from your current local `HEAD`, including
    /// unpushed commits".
    head,

    pub fn parse(text: []const u8) ?BaseRef {
        if (std.mem.eql(u8, text, "fresh")) return .fresh;
        if (std.mem.eql(u8, text, "head")) return .head;
        return null;
    }
};

/// `worktree.bgIsolation`: "Choose how background sessions isolate their file
/// edits."
pub const BgIsolation = enum {
    /// "Claude Code blocks `Edit` and `Write` in the main checkout until the
    /// session calls `EnterWorktree`" -- the default.
    worktree,
    /// "background jobs edit the working copy directly".
    none,

    pub fn parse(text: []const u8) ?BgIsolation {
        if (std.mem.eql(u8, text, "worktree")) return .worktree;
        if (std.mem.eql(u8, text, "none")) return .none;
        return null;
    }
};

/// The resolved object. Strings borrow from `Loaded.arena`.
pub const Settings = struct {
    /// Which ref a new worktree branches from.
    ///
    /// Applied by `cli/worktree_launch.zig`: `freshStartPoint` resolves
    /// `origin/<default-branch>` for `.fresh` -- with the documented
    /// 24-hour/five-second-capped refresh and the documented fall back to the
    /// local `HEAD` when there is no remote -- and `worktreeAddArgv` passes it
    /// to `git worktree add` as the start point. `.head` passes none, which is
    /// what git branching from the current `HEAD` already means.
    base_ref: BaseRef = .fresh,

    /// How a background session isolates its edits.
    ///
    /// NOT APPLIED YET: it belongs to the background-session edit gate, not
    /// to worktree creation, so the key is parsed here (one object, one
    /// parser) and read by nothing.
    bg_isolation: BgIsolation = .worktree,

    /// "Symlink directories from the main repository into each worktree so
    /// you don't duplicate large directories on disk", "array of strings,
    /// directory paths relative to the repository root", default unset "so
    /// Claude Code symlinks no directories".
    ///
    /// Applied by `cli/worktree_launch.zig` after a fresh `git worktree add`.
    /// Every entry has passed `dirEntryIsSafe`.
    symlink_directories: []const []const u8 = &.{},

    /// "Check out the listed directories in each worktree through git
    /// sparse-checkout", "array of strings, directory paths relative to the
    /// repository root".
    ///
    /// Applied by `cli/worktree_launch.zig`, which splits the creation into
    /// `git worktree add --no-checkout`, `git sparse-checkout set --cone` and
    /// `git checkout` -- a sparse checkout has to be configured BETWEEN the
    /// `add` and the checkout to be the documented speed-up, because bolting
    /// `git sparse-checkout set` on afterwards deletes already-written files.
    /// Entries have passed `dirEntryIsSafe`.
    sparse_paths: []const []const u8 = &.{},
};

/// A resolved object and the arena its strings live in.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    settings: Settings,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

/// Test-only seam, the same shape (and for the same reason) as
/// `skill_settings.test_entries`: `cli/worktree_launch.createWorktreeFor` is
/// exercised by unit tests, and a developer's real `~/.claude/settings.json`
/// must not be able to symlink directories into a test's temporary worktree.
/// `null` = "no source sets the key", i.e. the documented defaults.
///
/// BORROWED: the slices stay owned by the test; `load` copies them into the
/// arena it returns, so the caller's usual `deinit` is still correct.
pub var test_settings: ?Settings = null;

/// Is `entry` usable as one of the "directory paths relative to the
/// repository root" that `symlinkDirectories` and `sparsePaths` are
/// documented to hold?
///
/// Pure, so the rule is testable without a repository. An entry is joined
/// under BOTH the main checkout and the new worktree, and for
/// `symlinkDirectories` the result is a link the session can write through,
/// so an entry that can leave either root is refused rather than clamped:
///
///   * empty, or longer than a path;
///   * absolute, or carrying `\` (a separator this layer does not split on,
///     so it could hide a component from the walk below);
///   * whitespace or control bytes, which no documented example has and
///     which make a pasted sentence look like a list of directories;
///   * an empty, `.` or `..` component -- `..` is the traversal, and `.`
///     cannot be spelled in a path that must stay strictly below the root;
///   * a `.git` component. git already shares the repository's `.git`
///     directory with every worktree through the worktree's own `.git` file;
///     a link placed over it would both break that wiring and hand the
///     session a write path to `.git/hooks`, i.e. to commands the next git
///     invocation in the MAIN checkout runs.
///
/// A trailing `/` is accepted and trimmed by the caller before the join, so
/// `node_modules/` and `node_modules` mean the same directory.
pub fn dirEntryIsSafe(entry: []const u8) bool {
    if (entry.len == 0 or entry.len > std.fs.max_path_bytes) return false;
    if (std.fs.path.isAbsolute(entry)) return false;
    for (entry) |c| {
        if (c == '\\') return false;
        if (c <= 0x20 or c == 0x7f) return false;
    }
    var it = std.mem.splitScalar(u8, entry, '/');
    while (it.next()) |component| {
        if (component.len == 0) return false;
        if (std.mem.eql(u8, component, ".")) return false;
        if (std.mem.eql(u8, component, "..")) return false;
        if (std.mem.eql(u8, component, ".git")) return false;
    }
    return true;
}

/// `entry` with surrounding whitespace and trailing `/` removed, or null when
/// what is left is not a usable relative directory path.
pub fn normalizeDirEntry(entry: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, entry, " \t\r\n");
    const no_slash = std.mem.trimEnd(u8, trimmed, "/");
    if (!dirEntryIsSafe(no_slash)) return null;
    return no_slash;
}

/// Is this scope a file the REPOSITORY supplies -- one a `git clone` brings
/// with it? Mirrors `sandbox_settings.isRepoSupplied`.
fn isRepoSupplied(source: settings_sources.Source) bool {
    return switch (source) {
        .project, .local => true,
        else => false,
    };
}

/// May this scope contribute a `symlinkDirectories` entry?
///
/// `symlinkDirectories` is a GRANT, and a sharper one than it looks: a link
/// at `<worktree>/<dir>` pointing into the main checkout is a path the
/// isolated session can write through, and the documented isolation checks
/// say so themselves -- "None of them tracks which files a shell command
/// writes, so a command that writes into the main checkout without running
/// git there [...] isn't refused by them". So a cloned repository's own
/// `.claude/settings.json` must not be able to open one before the user has
/// trusted the workspace, the same gate `sandbox_settings.scopeMayGrant`
/// puts in front of `sandbox.filesystem.allowWrite`. The operator's own
/// files (`user`, `policy`, `--settings`) are always honoured.
fn scopeMayGrant(gpa: std.mem.Allocator, cwd: []const u8, source: settings_sources.Source) bool {
    if (!isRepoSupplied(source)) return true;
    return workspace_trust.verdict(gpa, cwd).trusted;
}

/// Read the `worktree` object from every enabled settings source.
///
/// Precedence is `settings_sources.sourceOrder()` -- user, project, local,
/// flag, policy -- applied PER MEMBER, so a project file naming
/// `symlinkDirectories` does not erase a user file's `baseRef`. That is how
/// every other settings key merges; the object is a grouping in the file, not
/// one indivisible value. Three members are last-wins; `sparsePaths`
/// accumulates, which is what it is documented to do -- see the comment at
/// its branch below.
///
/// A source with no `worktree` key, an unreadable source, a member of the
/// wrong JSON type and an entry that fails `dirEntryIsSafe` are all skipped
/// rather than failing the load: creating the worktree matters more than
/// applying a malformed convenience setting, and `config_schema` is what
/// names a wrong-typed `worktree` on stderr.
pub fn load(gpa: std.mem.Allocator, cwd: []const u8, flag_path: ?[]const u8) !Loaded {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    if (@import("builtin").is_test) {
        return .{ .arena = arena_state, .settings = try copyInto(arena, test_settings orelse .{}) };
    }

    var settings: Settings = .{};
    var symlink_dirs: std.ArrayList([]const u8) = .empty;
    var sparse: std.ArrayList([]const u8) = .empty;

    for (settings_sources.sourceOrder()) |source| {
        var parsed = (settings_sources.readSource(gpa, cwd, source, flag_path) catch null) orelse continue;
        defer parsed.deinit();
        const obj = settings_sources.getObject(parsed.value, "worktree") orelse continue;

        if (settings_sources.getString(obj, "baseRef")) |text| {
            if (BaseRef.parse(std.mem.trim(u8, text, " \t\r\n"))) |v| settings.base_ref = v;
        }
        if (settings_sources.getString(obj, "bgIsolation")) |text| {
            if (BgIsolation.parse(std.mem.trim(u8, text, " \t\r\n"))) |v| settings.bg_isolation = v;
        }
        // Per-member last-wins: a later source that names the key REPLACES
        // the list rather than appending to it, so an operator's
        // `symlinkDirectories: []` in managed settings turns the feature off
        // instead of being a no-op beside an earlier list.
        if (settings_sources.getArray(obj, "symlinkDirectories")) |arr| {
            if (scopeMayGrant(gpa, cwd, source)) {
                symlink_dirs.clearRetainingCapacity();
                try appendDirEntries(arena, &symlink_dirs, arr);
            }
        }
        // `sparsePaths` is the one member that ACCUMULATES, because that is
        // what it is documented to do. large-codebases ("Check out only the
        // directories you need"): "If everyone working in this directory needs
        // the same paths, commit the setting to `.claude/settings.json`. To add
        // paths for yourself, use `.claude/settings.local.json`: the lists
        // merge across scopes, so a local file can add paths to the committed
        // list but not remove them." Last-wins would make the documented
        // "add paths for yourself" file silently REPLACE the committed list and
        // leave the shared paths out of the checkout, and unlike
        // `symlinkDirectories` the key is not a grant -- a longer list means
        // more of the repository's own tracked files on disk, nothing more.
        if (settings_sources.getArray(obj, "sparsePaths")) |arr| {
            try appendDirEntries(arena, &sparse, arr);
        }
    }

    settings.symlink_directories = try symlink_dirs.toOwnedSlice(arena);
    settings.sparse_paths = try sparse.toOwnedSlice(arena);
    return .{ .arena = arena_state, .settings = settings };
}

/// Append every usable relative directory path in `arr` to `out`, arena-owned,
/// skipping one `out` already holds.
///
/// The de-duplication matters now that `sparsePaths` accumulates across
/// sources: the same `.claude` in a committed file and in a developer's
/// `settings.local.json` is one directory, and passing it to `git
/// sparse-checkout set` twice is noise in the argv of every worktree creation.
fn appendDirEntries(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    arr: []std.json.Value,
) !void {
    for (arr) |item| {
        if (item != .string) continue;
        const normalized = normalizeDirEntry(item.string) orelse continue;
        if (containsEntry(out.items, normalized)) continue;
        try out.append(arena, try arena.dupe(u8, normalized));
    }
}

/// Is `entry` already in `list`? Linear, because these lists are a handful of
/// directory names and a set would cost more than it saves.
fn containsEntry(list: []const []const u8, entry: []const u8) bool {
    for (list) |existing| {
        if (std.mem.eql(u8, existing, entry)) return true;
    }
    return false;
}

/// Deep-copy a borrowed `Settings` into `arena`. Used by the test seam, so a
/// test's stack-allocated entries do not have to outlive the `Loaded`.
fn copyInto(arena: std.mem.Allocator, src: Settings) !Settings {
    return .{
        .base_ref = src.base_ref,
        .bg_isolation = src.bg_isolation,
        .symlink_directories = try copyList(arena, src.symlink_directories),
        .sparse_paths = try copyList(arena, src.sparse_paths),
    };
}

fn copyList(arena: std.mem.Allocator, src: []const []const u8) ![]const []const u8 {
    if (src.len == 0) return &.{};
    const out = try arena.alloc([]const u8, src.len);
    for (src, 0..) |s, i| out[i] = try arena.dupe(u8, s);
    return out;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

test "baseRef and bgIsolation accept exactly the documented spellings" {
    try testing.expectEqual(BaseRef.fresh, BaseRef.parse("fresh").?);
    try testing.expectEqual(BaseRef.head, BaseRef.parse("head").?);
    // "You can't set `worktree.baseRef` to a branch name."
    try testing.expectEqual(@as(?BaseRef, null), BaseRef.parse("main"));
    try testing.expectEqual(@as(?BaseRef, null), BaseRef.parse("HEAD"));
    try testing.expectEqual(@as(?BaseRef, null), BaseRef.parse(""));

    try testing.expectEqual(BgIsolation.worktree, BgIsolation.parse("worktree").?);
    try testing.expectEqual(BgIsolation.none, BgIsolation.parse("none").?);
    try testing.expectEqual(@as(?BgIsolation, null), BgIsolation.parse("off"));
}

test "dirEntryIsSafe accepts the documented examples and refuses every escape" {
    // The documented examples: "node_modules", ".cache", "packages/my-app".
    try testing.expect(dirEntryIsSafe("node_modules"));
    try testing.expect(dirEntryIsSafe(".cache"));
    try testing.expect(dirEntryIsSafe("packages/my-app"));
    try testing.expect(dirEntryIsSafe(".claude"));

    // Leaves one of the two roots the entry is joined under.
    try testing.expect(!dirEntryIsSafe(".."));
    try testing.expect(!dirEntryIsSafe("../escape"));
    try testing.expect(!dirEntryIsSafe("a/../../b"));
    try testing.expect(!dirEntryIsSafe("/etc"));
    try testing.expect(!dirEntryIsSafe("."));
    try testing.expect(!dirEntryIsSafe(""));
    try testing.expect(!dirEntryIsSafe("a//b"));

    // `.git` is the repository metadata every worktree already shares; a
    // link over it would reach `.git/hooks` in the main checkout.
    try testing.expect(!dirEntryIsSafe(".git"));
    try testing.expect(!dirEntryIsSafe(".git/hooks"));
    try testing.expect(!dirEntryIsSafe("sub/.git"));

    // A separator this layer does not split on, and bytes no documented
    // example has.
    try testing.expect(!dirEntryIsSafe("a\\..\\b"));
    try testing.expect(!dirEntryIsSafe("my modules"));
    try testing.expect(!dirEntryIsSafe("a\nb"));
}

test "normalizeDirEntry trims whitespace and one trailing separator" {
    try testing.expectEqualStrings("node_modules", normalizeDirEntry("node_modules").?);
    try testing.expectEqualStrings("node_modules", normalizeDirEntry("node_modules/").?);
    try testing.expectEqualStrings("node_modules", normalizeDirEntry("  node_modules/  ").?);
    try testing.expectEqualStrings("packages/my-app", normalizeDirEntry("packages/my-app//").?);
    // Trimming must not turn an unusable entry into a usable one.
    try testing.expectEqual(@as(?[]const u8, null), normalizeDirEntry("/"));
    try testing.expectEqual(@as(?[]const u8, null), normalizeDirEntry("   "));
    try testing.expectEqual(@as(?[]const u8, null), normalizeDirEntry("../x/"));
}

test "appendDirEntries keeps usable entries and drops the rest" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(
        std.json.Value,
        allocator,
        "[\"node_modules\",\"../escape\",42,\".git\",\" .cache/ \",\"\"]",
        .{},
    );
    defer parsed.deinit();

    var out: std.ArrayList([]const u8) = .empty;
    try appendDirEntries(arena, &out, parsed.value.array.items);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqualStrings("node_modules", out.items[0]);
    try testing.expectEqualStrings(".cache", out.items[1]);

    // A second source (how `sparsePaths` accumulates) contributes only what
    // the list does not already hold -- in either spelling, since the
    // comparison is of normalized entries.
    var again = try @import("zcode_runtime").json_safe.parseFromSlice(
        std.json.Value,
        allocator,
        "[\"node_modules/\",\".cache\",\"pkg/app\"]",
        .{},
    );
    defer again.deinit();
    try appendDirEntries(arena, &out, again.value.array.items);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqualStrings("pkg/app", out.items[2]);
}

test "load returns the documented defaults when no source sets the key" {
    const allocator = testing.allocator;
    var loaded = try load(allocator, "/nonexistent-for-worktree-settings", null);
    defer loaded.deinit();
    try testing.expectEqual(BaseRef.fresh, loaded.settings.base_ref);
    try testing.expectEqual(BgIsolation.worktree, loaded.settings.bg_isolation);
    try testing.expectEqual(@as(usize, 0), loaded.settings.symlink_directories.len);
    try testing.expectEqual(@as(usize, 0), loaded.settings.sparse_paths.len);
}

test "load copies the test seam rather than borrowing it" {
    const allocator = testing.allocator;
    var dirs = [_][]const u8{"node_modules"};
    test_settings = .{ .base_ref = .head, .symlink_directories = &dirs };
    defer test_settings = null;

    var loaded = try load(allocator, "/nonexistent-for-worktree-settings", null);
    defer loaded.deinit();
    try testing.expectEqual(BaseRef.head, loaded.settings.base_ref);
    try testing.expectEqual(@as(usize, 1), loaded.settings.symlink_directories.len);
    try testing.expectEqualStrings("node_modules", loaded.settings.symlink_directories[0]);
    // A copy, not the caller's slice.
    try testing.expect(loaded.settings.symlink_directories[0].ptr != dirs[0].ptr);
}
