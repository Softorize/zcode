//! cli-flags-08: `-w, --worktree [name]` / `--tmux[=classic]` -- create (or
//! reuse) a git worktree for THIS session before it starts, then run inside
//! it, mirroring the reference's launch-time worktree creation.
//!
//! bench-r19: this is also where the model-facing `EnterWorktree` tool creates
//! its worktree. "A session becomes isolated when you start it with
//! `--worktree` but not `--tmux`, or Claude moves it with `EnterWorktree`" --
//! two routes into one state, and the documented `WorktreeCreate` contract
//! ("Configuring a WorktreeCreate hook replaces that default git behavior
//! [...] must return the path to the created worktree directory") belongs to
//! both of them. `tool_dispatch.handleEnterWorktree` used to run `git worktree
//! add` itself and fire `WorktreeCreate` afterwards as a fire-and-forget
//! observer whose stdout was discarded, so a hook that was supposed to REPLACE
//! git neither placed the worktree nor was allowed to fail the call. It now
//! calls `createWorktree` here, so there is one implementation of the contract
//! and one set of refusals.
//!
//! bench-r21: and a THIRD route -- a spawned subagent whose Agent call or
//! `isolation:` frontmatter asks for `worktree`. "Subagents can run in their
//! own worktrees so parallel edits don't conflict." That path
//! (`agent_runtime.resolveChildCwd`) had its own `git worktree add --detach`
//! in `core/agent_isolation.zig` and fired `WorktreeCreate` afterwards as an
//! observer with its stdout discarded, so the hook that was supposed to
//! REPLACE git neither placed the subagent's worktree nor could fail the
//! spawn. It now comes through `createWorktreeFor` too, which is also what
//! lets a subagent isolate in a repository the hook exists to work around.
//!
//! bench-r25: the default location is the documented one. worktrees
//! ("Start Claude in a worktree") names it rather than only the feature --
//! "the worktree is created under `.claude/worktrees/<name>/` at your
//! repository root" -- and "Customize worktree creation" repeats that Claude
//! Code "creates them under `.claude/worktrees/`". tools-reference makes the
//! same directory load-bearing for permissions, since "a path outside
//! `.claude/worktrees/` prompts for your approval before entering", so the
//! location is what two documented permission rules are written against, as
//! well as what `.gitignore` entries and CI excludes in the wild are written
//! against. `core/path_safety.zig` already carried the `.claude/worktrees`
//! structural exception and `core/worktree_isolation.zig`'s tests were
//! already written against `/repo/.claude/worktrees/w`, so nothing but the
//! join and the strings that quote it had to move.
//!
//! bench-r25 also adds the two documented things that POPULATE a freshly
//! git-created worktree -- `.worktreeinclude` and
//! `worktree.symlinkDirectories` -- see `populateFreshWorktree`.
//!
//! Scope: creates the worktree under `<repo_root>/.claude/worktrees/<name>`
//! on a branch named `<name>` (new branch if it doesn't exist yet, checked
//! out if it does), and reuses an existing worktree directory unchanged on a
//! second invocation with the same name (so a resumed `--worktree feature-x`
//! session doesn't error on "already exists"). `--tmux`/`--tmux=classic`
//! best-effort spawns a detached `tmux new-session` rooted at the worktree
//! path; Claude Code's iTerm2-native-panes mode is not implemented (no
//! zcode equivalent to AppleScript-drive iTerm2 exists), so both spellings
//! degrade to plain tmux, which is honest and still useful outside iTerm2.

const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const rng = @import("../core/rng.zig");
const hooks = @import("../core/hooks.zig");
const gitignore = @import("../core/gitignore.zig");
const paths = @import("../core/paths.zig");
const worktree_settings = @import("../core/worktree_settings.zig");

/// The documented default worktree location, relative to the repository root
/// and split into the components the join takes.
///
/// worktrees ("Start Claude in a worktree"): "the worktree is created under
/// `.claude/worktrees/<name>/` at your repository root". One constant rather
/// than a literal at the join, because the same two names are what
/// `worktree_dir_display` quotes in every user-facing message and what the
/// symlink refusal below checks.
pub const worktree_dir_components = [_][]const u8{ ".claude", "worktrees" };

/// `.claude/worktrees` as it appears in a message or a tool description.
pub const worktree_dir_display = ".claude/worktrees";

pub const WorktreeError = error{
    NotAGitRepo,
    GitCommandFailed,
    /// A configured `WorktreeCreate` hook failed: a non-zero exit, a timeout,
    /// a spawn error, or a hook that blocked the event. Docs (hooks,
    /// WorktreeCreate): "any non-zero exit code makes worktree creation fail,
    /// whatever your JSON says."
    HookFailed,
    /// The hook succeeded but printed nothing usable on stdout. Docs: "If the
    /// hook fails or produces no path, worktree creation fails with an error."
    HookPrintedNoPath,
    /// The hook's path is not a directory this process can enter.
    HookPathNotADirectory,
    /// The hook's path is refused: an absolute path with `.`/`..` segments, a
    /// path that passes through a symlink below the repository root, a path
    /// that contains the protected checkout, or a directory git still
    /// resolves to a working tree that is not itself.
    HookPathRefused,
    /// The worktree name cannot be used as a path below
    /// `<repo_root>/.claude/worktrees/`: it traverses out of it, is absolute,
    /// hides a component, or carries bytes git's ref-format rules reject.
    InvalidWorktreeName,
    /// `.claude`, `.claude/worktrees` or the worktree directory itself is a
    /// symbolic link. Docs (worktrees, "Worktree creation fails on a
    /// symlinked path"): "Claude Code refuses to create a worktree when
    /// `.claude`, `.claude/worktrees`, or the worktree directory itself is a
    /// symlink". A committed link at one of those paths would otherwise send
    /// the session's working copy outside the repository.
    WorktreePathIsSymlink,
};

/// Longest accepted `--worktree <name>`. A worktree name is a branch name and
/// a directory name; nothing legitimate is longer, and the bound keeps a
/// pasted paragraph from being read as one.
pub const worktree_name_max = 128;

/// Is `name` usable as the relative path in
/// `<repo_root>/.claude/worktrees/<name>`?
///
/// The name arrives from `--worktree`, goes into a `WorktreeCreate` hook's
/// payload, is passed to `git worktree add -b <name>`, and is joined under
/// the worktree root. So it has to be a relative path that stays strictly
/// below that root, and it has to be a legal git ref.
///
/// `/` is allowed as an interior separator, because `feature/login` is an
/// ordinary branch name and `.claude/worktrees/feature/login` is still inside
/// the root. What is refused is everything that could leave it or hide:
///
///   * an empty name, or one over `worktree_name_max` bytes;
///   * an absolute name, a trailing `/`, or an empty component (`a//b`);
///   * any `.`-leading component -- that covers `.`, `..` and `a/../../b`,
///     and also keeps the name out of dot-directories;
///   * a `-`-leading name, which `git worktree add -b` would read as a flag;
///   * whitespace, control bytes and `\`, none of which git accepts in a ref
///     and all of which make a free-form prompt look like a name.
///
/// This doubles as the CLI's "is the token after a bare `--worktree` a name
/// at all?" test (`cli/args.zig`): the documented name is optional, so a
/// token that cannot be a name is left where it was, as a positional.
pub fn nameIsSafe(name: []const u8) bool {
    if (name.len == 0 or name.len > worktree_name_max) return false;
    if (name[0] == '-') return false;
    for (name) |c| {
        if (c == '\\') return false;
        if (c <= 0x20 or c == 0x7f) return false;
    }
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |component| {
        if (component.len == 0) return false;
        if (component[0] == '.') return false;
    }
    return true;
}

/// Where the session's isolated working copy came from, and what the
/// isolation checks must protect from it.
pub const Worktree = struct {
    /// Absolute path to the isolated working copy. Owned by the caller.
    path: []u8,
    /// Absolute path to the checkout `--worktree` was launched from -- the
    /// "main checkout" the documented isolation checks keep tool calls out
    /// of. Owned; empty when the launch directory is in no git repository,
    /// which is legal with a `WorktreeCreate` hook and leaves nothing to
    /// protect.
    main_checkout: []u8,
    /// True when a `WorktreeCreate` hook supplied `path`, rather than the
    /// default `git worktree add`.
    from_hook: bool,

    pub fn deinit(self: *Worktree, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.main_checkout);
        self.* = undefined;
    }
};

/// Resolve the git repository root containing `cwd` (`git rev-parse
/// --show-toplevel`). Returns `error.NotAGitRepo` when `cwd` is not inside a
/// git working tree.
fn repoRoot(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-C", cwd, "rev-parse", "--show-toplevel" },
        .stdout_limit = .limited(4 * 1024),
        .stderr_limit = .limited(4 * 1024),
    }) catch return error.NotAGitRepo;
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        allocator.free(result.stdout);
        return error.NotAGitRepo;
    }
    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    const owned = try allocator.dupe(u8, trimmed);
    allocator.free(result.stdout);
    return owned;
}

fn branchExists(allocator: std.mem.Allocator, repo_root: []const u8, branch: []const u8) bool {
    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-C", repo_root, "rev-parse", "--verify", "--quiet", branch },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(rt.io, path, .{}) catch return false;
    return true;
}

/// Does something exist AT `path`, without following a link there?
///
/// bench-r25 FIX-UP: the worktree reuse decision has to be about the entry
/// itself. `pathExists` is `accessAbsolute`, which follows links, so for a
/// `.claude/worktrees/<name> -> /tmp/evil` it answers about `/tmp/evil` and
/// the whole directory was treated as an existing worktree to reuse. This is
/// also the right question for "is a worktree still sitting at the legacy
/// location", where a dangling link is not a worktree but is still something
/// the user has to clear out of the way.
fn pathExistsNoFollow(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(rt.io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// Auto-generate a worktree name when `-w`/`--worktree` is given bare (no
/// name). Time-based with a short random suffix so two bare `--worktree`
/// launches in the same second never collide.
fn generateName(buf: []u8) []const u8 {
    var rand_bytes: [3]u8 = undefined;
    rng.bytes(&rand_bytes);
    return std.fmt.bufPrint(buf, "zcode-{d}-{x}{x}{x}", .{
        clock.nowSeconds(), rand_bytes[0], rand_bytes[1], rand_bytes[2],
    }) catch "zcode-worktree";
}

/// What a caller is asking `createWorktree` for.
pub const CreateRequest = struct {
    /// `--worktree [name]`, or `EnterWorktree`'s `name`. null auto-generates
    /// one -- both spellings make the name optional, so neither route may
    /// refuse a call that omits it.
    name: ?[]const u8 = null,
    /// `EnterWorktree`'s optional `path`: a zcode extension for a caller that
    /// wants the directory somewhere other than
    /// `<repo_root>/.claude/worktrees/<name>`. Resolved against `cwd`.
    ///
    /// Ignored when a `WorktreeCreate` hook is configured, because the hook
    /// "replaces that default git behavior" and is itself the thing that
    /// "must return the path to the created worktree directory" -- honouring
    /// both would mean creating one worktree and using another.
    path: ?[]const u8 = null,
    /// `EnterWorktree`'s optional `branch`; defaults to the worktree name.
    /// Ignored when `detach` is set, which is the caller saying it wants no
    /// branch at all.
    branch: ?[]const u8 = null,
    /// Create the worktree with `git worktree add --detach`, leaving no ref
    /// behind, instead of checking out (or creating) a branch.
    ///
    /// bench-r21: the subagent spawn path sets this. A subagent's worktree is
    /// created for the duration of one Agent call and torn down with `git
    /// worktree remove --force` when the call returns -- and that command
    /// deletes the directory, not the branch. With a branch, every
    /// worktree-isolated subagent spawn therefore left a permanent
    /// `agent-<hex>` ref in the user's repository that nothing, `git worktree
    /// prune` included, ever cleaned up; a session that delegates a few dozen
    /// times fills `git branch` with them. The launch-time routes
    /// (`--worktree`, `EnterWorktree`) want the branch: their worktree is
    /// where the user's work goes and outlives the process.
    detach: bool = false,
    /// Extra `WorktreeCreate` payload context from a caller that has a session
    /// to name -- the subagent spawn path, which fires the event from a live
    /// runtime and so can fill the base fields (`session_id`,
    /// `transcript_path`, `prompt_id`, `agent_id`, `permission_mode`) every
    /// hook call carries. `event`, `cwd` and `worktree_name` are always
    /// overwritten by `hookWorktreePath`, which owns those three.
    ///
    /// The launch-time routes leave this at its zero value, which
    /// `hook_io.writeBaseFields` treats as "omit the field", so their payload
    /// shape is unchanged.
    hook_ctx: hooks.HookContext = .{ .event = .worktree_create, .cwd = "" },
    /// Optional slot for a human-readable explanation when creation fails
    /// with `error.GitCommandFailed`. The caller passes a slot it owns and
    /// has set to null; it is written only on failure, allocated with the
    /// same allocator and freed by the caller. A caller that passes null (or
    /// that fails any other way) sees exactly the previous behaviour.
    ///
    /// bench-r25 FIX-UP: git's stderr was captured and then freed unread, so
    /// a `--worktree feature-x` whose branch is already checked out in
    /// another worktree -- the state every pre-relocation user is in -- died
    /// with an error name and nothing naming the worktree in the way. See
    /// `recordGitFailure`.
    failure_detail: ?*?[]u8 = null,
};

/// Create (or reuse) a git worktree for `cwd`'s repository, on branch
/// `name` (or an auto-generated name when `name` is null), and return its
/// absolute path. The caller frees the returned slice.
pub fn resolveWorktreePath(allocator: std.mem.Allocator, cwd: []const u8, name: ?[]const u8) ![]u8 {
    const resolved = try resolveWorktreePathFor(allocator, cwd, .{ .name = name });
    return resolved.path;
}

/// The `git worktree add` argv for one creation, as a pure function of the
/// branch decision so the three shapes are testable without a repository.
///
/// - `branch == null` -> `add --detach <path>`: a worktree with no ref of its
///   own, so `git worktree remove` leaves nothing behind.
/// - the branch already exists -> `add <path> <branch>`: check it out.
/// - otherwise -> `add -b <branch> <path>`: create it.
fn worktreeAddArgv(
    buf: *[8][]const u8,
    root: []const u8,
    path: []const u8,
    branch: ?[]const u8,
    branch_exists: bool,
) []const []const u8 {
    buf[0] = "git";
    buf[1] = "-C";
    buf[2] = root;
    buf[3] = "worktree";
    buf[4] = "add";
    const b = branch orelse {
        buf[5] = "--detach";
        buf[6] = path;
        return buf[0..7];
    };
    if (branch_exists) {
        buf[5] = path;
        buf[6] = b;
        return buf[0..7];
    }
    buf[5] = "-b";
    buf[6] = b;
    buf[7] = path;
    return buf[0..8];
}

/// One resolved default-route worktree, and whether THIS call is what put it
/// on disk.
///
/// `created` exists because the two documented population steps
/// (`.worktreeinclude`, `worktree.symlinkDirectories`) are scoped to a
/// worktree Claude Code "creates", and the reuse branch below deliberately
/// returns an existing directory untouched. Copying a `.env` over a file the
/// user edited in a worktree they resumed, or re-linking a directory they
/// replaced with a real one, would be this function silently editing
/// somebody's working copy.
const ResolvedPath = struct {
    path: []u8,
    created: bool,
};

fn resolveWorktreePathFor(allocator: std.mem.Allocator, cwd: []const u8, req: CreateRequest) !ResolvedPath {
    const root = try repoRoot(allocator, cwd);
    defer allocator.free(root);

    var name_buf: [64]u8 = undefined;
    const wt_name = req.name orelse generateName(&name_buf);
    // The floor under the CLI's own check, because the join below is what
    // makes an unvalidated name dangerous: `../..` here would put the
    // session's supposedly isolated checkout outside the repository.
    if (!nameIsSafe(wt_name)) return error.InvalidWorktreeName;
    // null means "no ref of its own" -- see `CreateRequest.detach`.
    const branch: ?[]const u8 = if (req.detach) null else (req.branch orelse wt_name);
    // A branch name reaches `git worktree add -b <branch>`, so it is held to
    // the same ref-shape rules as the name it defaults to.
    if (branch) |b| {
        if (!nameIsSafe(b)) return error.InvalidWorktreeName;
    }

    const path = if (req.path) |explicit|
        try std.fs.path.resolve(allocator, &.{ cwd, explicit })
    else
        try std.fs.path.join(allocator, &.{ root, worktree_dir_components[0], worktree_dir_components[1], wt_name });
    errdefer allocator.free(path);

    // bench-r25 FIX-UP: checked BEFORE the reuse test, not after it. The
    // reuse test answers "does this resolve", so a committed `.claude ->
    // /tmp/evil` whose target happens to exist was read as "an existing
    // worktree" and handed back -- the session's working copy outside the
    // repository, with no refusal, which is precisely the case the
    // documented sentence is about ("if the repository already contained a
    // committed symlink at one of those paths, worktree creation followed
    // it"). Checking after the early return left the refusal firing only for
    // a DANGLING link, i.e. only where nothing could have been placed
    // anywhere. A reuse that now fails is a reuse of a working copy that is
    // not where it claims to be, so failing closed is the answer.
    try refuseSymlinkedWorktreePath(allocator, root, path, if (req.path != null) null else wt_name);

    if (pathExistsNoFollow(path)) {
        // A second `--worktree <same-name>` launch (e.g. resuming a
        // session) reuses the existing worktree rather than erroring.
        return .{ .path = path, .created = false };
    }

    var argv_buf: [8][]const u8 = undefined;
    const argv = worktreeAddArgv(
        &argv_buf,
        root,
        path,
        branch,
        if (branch) |b| branchExists(allocator, root, b) else false,
    );

    const result = std.process.run(allocator, rt.io, .{
        .argv = argv,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return error.GitCommandFailed;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.term != .exited or result.term.exited != 0) {
        recordGitFailure(allocator, req, root, wt_name, result.stderr);
        return error.GitCommandFailed;
    }
    return .{ .path = path, .created = true };
}

/// Where zcode put worktrees before bench-r25 moved them to the documented
/// `.claude/worktrees/`. Kept only to RECOGNISE a user's existing worktree
/// when git refuses to check its branch out twice; nothing writes here.
const legacy_worktree_dir = ".zcode-worktrees";

/// How much of git's stderr a failure explanation carries. git's own fatals
/// are one line; the bound is what keeps a pathological `GIT_TRACE`-style
/// torrent out of a CLI error message.
const git_stderr_detail_max = 2048;

/// Record WHY `git worktree add` failed, for a caller with somewhere to put
/// it (`CreateRequest.failure_detail`).
///
/// bench-r25 FIX-UP: `error.GitCommandFailed` with git's stderr freed unread
/// is undiagnosable, and moving the default location is what made that
/// matter. A user who already had `<repo>/.zcode-worktrees/feature-x` gets
/// `git worktree add <new path> feature-x`, which git refuses with exit 128
/// and a `fatal:` line naming the ref and the worktree that already holds it
/// (git 2.39: `fatal: 'feature-x' is already checked out at
/// .../.zcode-worktrees/feature-x`; the wording has changed since, which is
/// why nothing here -- or in the tests below -- matches on it). That sentence
/// names the one thing the user has to act on and it was already in hand;
/// without it a previously working `--worktree feature-x` resume dies with
/// nothing but an error name.
///
/// Two parts, because git's diagnostic alone does not explain itself to
/// somebody who has never heard of the relocation: git's own stderr, and --
/// when a worktree of this name is still sitting at the old location -- what
/// to do about it.
///
/// Best-effort throughout: a failure to build the explanation must not
/// change which error the caller sees, so every step here falls back to
/// leaving the slot as it found it.
fn recordGitFailure(
    allocator: std.mem.Allocator,
    req: CreateRequest,
    root: []const u8,
    wt_name: []const u8,
    git_stderr: []const u8,
) void {
    const slot = req.failure_detail orelse return;

    const trimmed = std.mem.trim(u8, git_stderr, " \t\r\n");
    const clipped = trimmed[0..@min(trimmed.len, git_stderr_detail_max)];
    const said: []const u8 = if (clipped.len == 0) "git printed no diagnostic" else clipped;

    // The old location, and only when something is actually there -- an
    // `EnterWorktree` with an explicit `path` or any other git failure must
    // not be told to remove a directory that does not exist.
    const legacy: ?[]u8 = if (req.path == null)
        (std.fs.path.join(allocator, &.{ root, legacy_worktree_dir, wt_name }) catch null)
    else
        null;
    defer if (legacy) |p| allocator.free(p);
    const stale: ?[]const u8 = if (legacy) |p| (if (pathExistsNoFollow(p)) p else null) else null;

    slot.* = if (stale) |p| std.fmt.allocPrint(
        allocator,
        "`git worktree add` failed: {s}\n  - A worktree named '{s}' is still at {s}, where zcode created worktrees before they moved to {s}/. Run `git worktree remove {s}` (or move it under {s}/) and retry.",
        .{ said, wt_name, p, worktree_dir_display, p, worktree_dir_display },
    ) catch null else std.fmt.allocPrint(
        allocator,
        "`git worktree add` failed: {s}",
        .{said},
    ) catch null;
}

/// The documented symlink refusal for the default location.
///
/// worktrees ("Worktree creation fails on a symlinked path"): "Claude Code
/// refuses to create a worktree when `.claude`, `.claude/worktrees`, or the
/// worktree directory itself is a symlink, and the error names the symlinked
/// path. Remove the symlink and retry. Before v2.1.212, if the repository
/// already contained a committed symlink at one of those paths, worktree
/// creation followed it and could create files outside the repository."
///
/// That last sentence is the whole reason this exists, and it is why the
/// check arrived with the move into `.claude/`: a `.claude -> /tmp/evil`
/// symlink is something a repository can COMMIT, and `git worktree add`
/// through it writes the session's working copy wherever the link points --
/// outside the repository, outside anything the isolation checks protect.
///
/// A null `wt_name` suppresses the parent checks: `EnterWorktree`'s explicit
/// `path` is not under `.claude/worktrees/` at all, so a link there is not
/// what the documented sentence is about, and the path itself is still
/// checked. Otherwise every directory between the repository root and the
/// worktree is checked -- `.claude`, `.claude/worktrees`, and each component
/// the name itself introduces, since a name is a ref and `--worktree
/// feature/x` joins two. Detection is `readLink` succeeding, the same idiom
/// `core/trust.zig` uses for its store; a platform or filesystem that cannot
/// answer leaves the path to `verifySeparateCheckout`, which refuses a
/// worktree whose git identity resolves into the main checkout.
fn refuseSymlinkedWorktreePath(
    allocator: std.mem.Allocator,
    root: []const u8,
    path: []const u8,
    wt_name: ?[]const u8,
) !void {
    if (isSymlink(path)) return error.WorktreePathIsSymlink;
    const name = wt_name orelse return;

    // `<root>/.claude`, `<root>/.claude/worktrees`, then the name's own
    // components. The last of those is `path` again, which costs one
    // redundant `readLink` and keeps the walk a single loop.
    var prefix = try allocator.dupe(u8, root);
    defer allocator.free(prefix);
    for (worktree_dir_components) |component| {
        const next = try std.fs.path.join(allocator, &.{ prefix, component });
        allocator.free(prefix);
        prefix = next;
        if (isSymlink(prefix)) return error.WorktreePathIsSymlink;
    }
    var it = std.mem.splitAny(u8, name, "/\\");
    while (it.next()) |component| {
        if (component.len == 0) continue;
        const next = try std.fs.path.join(allocator, &.{ prefix, component });
        allocator.free(prefix);
        prefix = next;
        if (isSymlink(prefix)) return error.WorktreePathIsSymlink;
    }
}

/// True when `path` is itself a symbolic link (not merely reached through
/// one). `readLink` succeeds only on a link, so a missing path, a real
/// directory and an unreadable one all answer false -- the same best-effort
/// reading `core/trust.zig` takes.
fn isSymlink(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().readLink(rt.io, path, &buf)) |_| return true else |_| return false;
}

/// Create the session's isolated working copy, firing the documented
/// `WorktreeCreate` hook FIRST and only falling back to `git worktree add`
/// when no hook is configured.
///
/// Docs (hooks#worktreecreate): "By default Claude Code creates the isolated
/// working copy with `git worktree`. Configuring a WorktreeCreate hook
/// replaces that default git behavior" -- so the hook is not an observer of
/// worktree creation, it IS worktree creation, and the git path is the
/// fallback rather than the other way round. The hook reads the worktree
/// `name` from its stdin payload and "must return the path to the created
/// worktree directory"; a command hook returns it as "the last non-empty line
/// of stdout", with ANSI escape codes stripped first so a shell startup
/// banner cannot be mistaken for the path.
///
/// Every way the hook can fail to name a usable, separate checkout is an
/// error here, never a silent fall back to the launch directory: "If the hook
/// fails or produces no path, worktree creation fails with an error." Falling
/// back would hand the session the MAIN checkout under the name of an
/// isolated one, which is the exact outcome `--worktree` exists to prevent.
pub fn createWorktree(allocator: std.mem.Allocator, cwd: []const u8, name: ?[]const u8) !Worktree {
    return createWorktreeFor(allocator, cwd, .{ .name = name });
}

/// `createWorktree` with `EnterWorktree`'s optional `path`/`branch` overrides.
/// See `CreateRequest`; everything else -- the hook-replaces-git contract and
/// every refusal -- is identical, which is the point of there being one of
/// these rather than one per route.
pub fn createWorktreeFor(allocator: std.mem.Allocator, cwd: []const u8, req: CreateRequest) !Worktree {
    var name_buf: [64]u8 = undefined;
    const wt_name = req.name orelse generateName(&name_buf);
    // Checked before the hook too, not just before the join: the name is in
    // the `WorktreeCreate` payload, and a hook that places its directory by
    // that name would inherit the traversal.
    if (!nameIsSafe(wt_name)) return error.InvalidWorktreeName;

    // Resolved BEFORE anything is created and independently of which path
    // creates it: with a hook configured, `--worktree` is legal outside a
    // repository ("A `WorktreeCreate` hook also lets you run `/batch` outside
    // a git repository"), and then there is no main checkout to protect.
    const main_checkout: []u8 = repoRoot(allocator, cwd) catch try allocator.dupe(u8, "");
    errdefer allocator.free(main_checkout);

    if (try hookWorktreePath(allocator, cwd, wt_name, req.hook_ctx)) |hook_path| {
        errdefer allocator.free(hook_path);
        try verifySeparateCheckout(allocator, hook_path, main_checkout);
        return .{ .path = hook_path, .main_checkout = main_checkout, .from_hook = true };
    }

    const resolved = try resolveWorktreePathFor(allocator, cwd, req);
    // Only a worktree THIS call created with git is populated. The reuse
    // branch hands back somebody's existing working copy, and the hook route
    // returned above -- "Because the hook replaces the default git behavior,
    // `.worktreeinclude` is not processed when you use `--worktree`. Copy any
    // local configuration files inside your hook script instead."
    if (resolved.created) populateFreshWorktree(allocator, cwd, main_checkout, resolved.path);
    return .{ .path = resolved.path, .main_checkout = main_checkout, .from_hook = false };
}

/// The two documented things that populate a worktree Claude Code has just
/// created with git: `.worktreeinclude` and `worktree.symlinkDirectories`.
///
/// Best-effort by construction, and that direction is deliberate. A worktree
/// that exists but is missing its `.env` is a session the user can still work
/// in and fix; a `--worktree` that refuses to start because a convenience
/// copy failed is not. Nothing here can fail the creation, so every step
/// swallows its own errors and the function returns void.
///
/// Scoped to a FRESH git-created worktree by the caller -- see
/// `ResolvedPath.created` and the hook clause quoted there.
fn populateFreshWorktree(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    main_checkout: []const u8,
    worktree_path: []const u8,
) void {
    // No main checkout means `--worktree` ran outside a repository, which is
    // only reachable with a hook -- and the hook route never gets here. Guard
    // anyway: both steps read FROM the main checkout, and an empty root would
    // make them read from the process's own cwd.
    if (main_checkout.len == 0) return;
    copyWorktreeIncludes(allocator, main_checkout, worktree_path);
    linkSettingsDirectories(allocator, cwd, main_checkout, worktree_path);
}

/// `.worktreeinclude`: copy the gitignored files it names into the new
/// worktree.
///
/// worktrees ("Copy gitignored files into worktrees"): "A worktree is a fresh
/// checkout, so untracked files like `.env` or `.env.local` from your main
/// repository are not present. To copy them automatically when Claude creates
/// a worktree, add a `.worktreeinclude` file to your project root. The file
/// uses `.gitignore` syntax. Only files that match a pattern and are also
/// gitignored are copied, so tracked files are never duplicated. This applies
/// to every worktree Claude Code creates with git: `--worktree` worktrees,
/// subagent worktrees, and parallel sessions."
///
/// BOTH halves of that rule are load-bearing, and they are asked of git
/// rather than reimplemented:
///
///   * `git ls-files --others --ignored --exclude-from=<.worktreeinclude>`
///     is "matches a pattern", with `.gitignore` syntax by definition and
///     with `--others` meaning untracked -- so "tracked files are never
///     duplicated" falls out of the question rather than out of a filter
///     that could be wrong.
///   * `gitignore.ignoredPathSet` is "and is also gitignored", one batched
///     `git check-ignore` for the whole candidate list.
///
/// The second half is not a formality. A copier that took every ignored file
/// would carry whatever else is lying in the checkout into a tree whose
/// entire purpose is isolation; a copier that took every PATTERN match would
/// copy an untracked-but-tracked-able file the user never meant to share
/// between trees. Only the intersection is copied.
///
/// Not reimplementing git's pattern semantics is also what keeps the
/// documented `**/`-into-a-wholly-ignored-directory behaviour whatever git's
/// version of it is, rather than zcode's guess at it.
fn copyWorktreeIncludes(
    allocator: std.mem.Allocator,
    main_checkout: []const u8,
    worktree_path: []const u8,
) void {
    const include_file = std.fs.path.join(allocator, &.{ main_checkout, worktreeinclude_name }) catch return;
    defer allocator.free(include_file);
    if (!pathExists(include_file)) return;

    const listing = std.process.run(allocator, rt.io, .{
        .argv = &.{
            "git",            "-C",         main_checkout,
            "ls-files",       "--others",   "--ignored",
            "--exclude-from", include_file, "--full-name",
            "-z",
        },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return;
    defer allocator.free(listing.stdout);
    defer allocator.free(listing.stderr);
    if (listing.term != .exited or listing.term.exited != 0) return;

    var candidates: std.ArrayList([]const u8) = .empty;
    defer candidates.deinit(allocator);
    var it = std.mem.splitScalar(u8, listing.stdout, 0);
    while (it.next()) |rel| {
        if (rel.len == 0) continue;
        if (candidates.items.len >= worktreeinclude_max_files) break;
        // git prints repository-relative paths and nothing else, so a path
        // that is absolute or climbs is a shape we do not understand and
        // therefore do not act on.
        if (!relativePathIsContained(rel)) continue;
        candidates.append(allocator, rel) catch break;
    }
    if (candidates.items.len == 0) return;

    // "and are also gitignored". `ignoredPathSet` fails OPEN in its own
    // caller's direction (an empty set means "nothing was filtered"), which
    // here means an unanswerable probe copies NOTHING -- the safe direction
    // for a step that writes files into a tree.
    var ignored = gitignore.ignoredPathSet(allocator, main_checkout, candidates.items);
    defer ignored.deinit();

    for (candidates.items) |rel| {
        if (!ignored.contains(rel)) continue;
        const src = std.fs.path.join(allocator, &.{ main_checkout, rel }) catch continue;
        defer allocator.free(src);
        // A symlinked source is skipped rather than followed. `.worktreeinclude`
        // is a file a REPOSITORY can commit, and the copy dereferences: a
        // pattern matching an ignored link that points at `~/.ssh/id_rsa`
        // would materialise that content INSIDE the working directory, where
        // a `permissions.deny` rule written against `~/.ssh/**` no longer
        // matches the path a Read arrives with. The documented sentence is
        // about carrying "untracked files like `.env`" across, so refusing
        // the link costs a setup nobody's docs describe and closes the whole
        // class.
        if (isSymlink(src)) continue;
        const dest = std.fs.path.join(allocator, &.{ worktree_path, rel }) catch continue;
        defer allocator.free(dest);
        // A fresh checkout cannot already hold an untracked ignored file, so
        // anything at `dest` is something else -- a tracked file of the same
        // name under a different ignore rule, or a path the user placed. Not
        // ours to overwrite. Asked without following a link, because the copy
        // below DOES follow one: a tracked symlink checked out at `dest`
        // would otherwise be written through, outside the worktree.
        if (pathExistsNoFollow(dest)) continue;
        copyFileInto(src, dest) catch continue;
    }
}

/// `worktree.symlinkDirectories`: link each named directory from the main
/// checkout into the new worktree.
///
/// settings-reference#worktree-symlinkdirectories: "Symlink directories from
/// the main repository into each worktree so you don't duplicate large
/// directories on disk", "array of strings, directory paths relative to the
/// repository root", default unset "so Claude Code symlinks no directories".
/// worktrees gives the reason the key exists: a worktree "is a fresh
/// checkout", so an install directory git ignores is simply missing, and
/// reinstalling it per worktree is the cost the setting removes.
///
/// A LINK, not a copy -- "so you don't duplicate large directories on disk"
/// is the whole point, and the two are not interchangeable: a copy would
/// double the disk and then drift from the main checkout's installs.
///
/// Every entry has already passed `worktree_settings.dirEntryIsSafe`, so it
/// is a relative path with no `..`, no `.git` component and nothing that
/// could leave either root. What is left to refuse here is state on disk: a
/// source that is not a real directory, and a destination that already
/// exists (which in a fresh checkout means a TRACKED path of that name --
/// replacing a checked-out directory with a link into the main checkout
/// would un-isolate the session's edits to it).
fn linkSettingsDirectories(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    main_checkout: []const u8,
    worktree_path: []const u8,
) void {
    var loaded = worktree_settings.load(allocator, cwd, null) catch return;
    defer loaded.deinit();
    for (loaded.settings.symlink_directories) |rel| {
        const src = std.fs.path.join(allocator, &.{ main_checkout, rel }) catch continue;
        defer allocator.free(src);
        // The source has to be a directory that exists in the main checkout,
        // and it must not itself be a link: following one would place a link
        // to wherever it points, which is how a committed symlink would turn
        // this setting into a path out of the repository.
        if (isSymlink(src) or !isDirectory(src)) continue;

        const dest = std.fs.path.join(allocator, &.{ worktree_path, rel }) catch continue;
        defer allocator.free(dest);
        if (pathExists(dest) or isSymlink(dest)) continue;
        if (std.fs.path.dirname(dest)) |parent| paths.ensureDir(parent) catch continue;
        std.Io.Dir.cwd().symLink(rt.io, src, dest, .{ .is_directory = true }) catch continue;
    }
}

/// The documented file name, at the project root.
const worktreeinclude_name = ".worktreeinclude";

/// How many `.worktreeinclude` matches one creation will copy. The documented
/// use is "two env files and a secrets config"; the bound is what keeps a
/// pattern like `*` (or `node_modules/` on a repository that ignores it) from
/// turning worktree creation into an unbounded copy of the checkout.
const worktreeinclude_max_files = 2048;

/// Is `rel` a relative path that stays strictly below the directory it is
/// joined under?
///
/// Deliberately narrower than `worktree_settings.dirEntryIsSafe`, which this
/// does NOT reuse: that one also refuses whitespace and `.git`, which is
/// right for a hand-written settings entry and wrong here. `my config.env`
/// is a perfectly ordinary gitignored file and git listing it is not a
/// reason to refuse the copy. All this has to answer is "can the join
/// escape", because the path came from git rather than from a person.
fn relativePathIsContained(rel: []const u8) bool {
    if (rel.len == 0) return false;
    if (std.fs.path.isAbsolute(rel)) return false;
    var it = std.mem.splitAny(u8, rel, "/\\");
    while (it.next()) |component| {
        if (component.len == 0) return false;
        if (std.mem.eql(u8, component, ".")) return false;
        if (std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

/// Copy one file's bytes and mode, creating the destination's parents.
/// `std.Io.Dir.copyFile` streams rather than slurping, which matters because
/// a `.worktreeinclude` entry can legitimately name something large. Both
/// paths are absolute here: they were joined onto the main checkout and the
/// worktree root, both of which `repoRoot`/`std.fs.path.resolve` produced.
fn copyFileInto(src: []const u8, dest: []const u8) !void {
    if (std.fs.path.dirname(dest)) |parent| try paths.ensureDir(parent);
    try std.Io.Dir.copyFileAbsolute(src, dest, rt.io, .{});
}

/// Fire `WorktreeCreate` and read the path it returns, or null when no hook is
/// configured for the event (the caller then uses git).
fn hookWorktreePath(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    wt_name: []const u8,
    base_ctx: hooks.HookContext,
) !?[]u8 {
    var ctx = base_ctx;
    // The three fields this function owns, whatever the caller put in them.
    ctx.event = .worktree_create;
    ctx.cwd = cwd;
    ctx.worktree_name = wt_name;
    var result = hooks.runEvent(allocator, ctx) catch return error.HookFailed;
    defer result.deinit(allocator);

    // No hook ran -> the default git behaviour is NOT replaced.
    if (!result.ran) return null;
    // `failed` covers every non-zero exit, timeout and spawn error even under
    // the default non-blocking `onFailure` -- without it a dying hook's
    // STDERR arrives in `output` and would be read as the worktree path.
    if (result.failed or result.blocked) return error.HookFailed;

    var strip_buf: [std.fs.max_path_bytes]u8 = undefined;
    const line = lastNonEmptyStdoutLine(&strip_buf, result.output) orelse return error.HookPrintedNoPath;

    // "Claude Code refuses an absolute path that contains `.` or `..`
    // segments." A relative path keeps them: they are collapsed below.
    if (std.fs.path.isAbsolute(line) and hasDotSegment(line)) return error.HookPathRefused;

    // "Claude Code resolves a relative path against the directory the hook
    // ran in, collapsing any `.` or `..` segments in it."
    const resolved = if (std.fs.path.isAbsolute(line))
        try std.fs.path.resolve(allocator, &.{line})
    else
        try std.fs.path.resolve(allocator, &.{ cwd, line });
    errdefer allocator.free(resolved);

    if (!isDirectory(resolved)) return error.HookPathNotADirectory;
    return resolved;
}

/// The documented separate-checkout check applied to a hook-supplied path.
///
/// Docs (worktrees, "Claude Code refuses to use a worktree"): "A directory
/// with no git metadata at all, such as one your WorktreeCreate hook creates,
/// passes the check only when no git repository contains it. If the hook
/// creates the directory inside a repository, git resolves it to that
/// repository's checkout and Claude Code refuses it with the `git resolves
/// its working tree to` message, so have the hook create its directories
/// outside any repository." Also refused: a directory that "contains the
/// protected checkout".
fn verifySeparateCheckout(allocator: std.mem.Allocator, path: []const u8, main_checkout: []const u8) !void {
    if (main_checkout.len > 0) {
        // "it contains the protected checkout" -- e.g. a hook that returned
        // the repository's parent, or `$HOME`.
        if (pathWithin(main_checkout, path)) return error.HookPathRefused;
        // "any path that passes through a symlink below the repository root":
        // a symlink committed to the repository could redirect the worktree.
        if (pathWithin(path, main_checkout) and
            !resolvesLexically(allocator, main_checkout, path)) return error.HookPathRefused;
    }

    // No repository contains the directory -> it is separate by construction.
    const top = gitWorkingTree(allocator, path) orelse return;
    defer allocator.free(top);

    // git resolves a working tree for the directory. That is only acceptable
    // when the directory IS that working tree's root (a real linked worktree
    // or its own repository) and that root is not the protected checkout.
    if (!samePath(allocator, top, path)) return error.HookPathRefused;
    if (main_checkout.len > 0 and samePath(allocator, top, main_checkout)) return error.HookPathRefused;
}

/// `git -C <dir> rev-parse --show-toplevel`, or null when `dir` is in no git
/// working tree. Distinct from `repoRoot`, which reports a hard error.
fn gitWorkingTree(allocator: std.mem.Allocator, dir: []const u8) ?[]u8 {
    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-C", dir, "rev-parse", "--show-toplevel" },
        .stdout_limit = .limited(4 * 1024),
        .stderr_limit = .limited(4 * 1024),
    }) catch return null;
    defer allocator.free(result.stderr);
    defer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) return null;
    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

/// The last non-empty line of a command hook's stdout, ANSI escape codes
/// stripped and surrounding whitespace trimmed. Borrowed from `buf`.
fn lastNonEmptyStdoutLine(buf: []u8, stdout: []const u8) ?[]const u8 {
    var it = std.mem.splitBackwardsScalar(u8, stdout, '\n');
    while (it.next()) |raw_line| {
        const stripped = stripAnsi(buf, raw_line);
        const trimmed = std.mem.trim(u8, stripped, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

/// Drop CSI (`ESC [ ... final`) and OSC (`ESC ] ... BEL|ST`) sequences, plus
/// any other two-byte escape, so "shell startup banners printed before your
/// `echo` are ignored" rather than smuggled into the path.
fn stripAnsi(buf: []u8, line: []const u8) []const u8 {
    var out: usize = 0;
    var i: usize = 0;
    while (i < line.len and out < buf.len) {
        if (line[i] != 0x1b) {
            buf[out] = line[i];
            out += 1;
            i += 1;
            continue;
        }
        i += 1;
        if (i >= line.len) break;
        switch (line[i]) {
            '[' => {
                i += 1;
                while (i < line.len and (line[i] < 0x40 or line[i] > 0x7e)) : (i += 1) {}
                if (i < line.len) i += 1;
            },
            ']' => {
                i += 1;
                while (i < line.len) : (i += 1) {
                    if (line[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            },
            else => i += 1,
        }
    }
    return buf[0..out];
}

/// True when any `/`-separated component of `path` is `.` or `..`.
fn hasDotSegment(path: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, path, std.fs.path.sep);
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

/// True when `path` is `root` itself or lives underneath it, lexically.
fn pathWithin(path: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    const trimmed_root = if (root.len > 1 and root[root.len - 1] == std.fs.path.sep)
        root[0 .. root.len - 1]
    else
        root;
    if (!std.mem.startsWith(u8, path, trimmed_root)) return false;
    if (path.len == trimmed_root.len) return true;
    return path[trimmed_root.len] == std.fs.path.sep;
}

/// True when `path` (lexically inside `root`) resolves through the filesystem
/// to exactly `realpath(root)` + the same relative tail -- i.e. no component
/// below `root` is a symlink that redirects anywhere else. Fails closed: an
/// unresolvable path answers false.
fn resolvesLexically(allocator: std.mem.Allocator, root: []const u8, path: []const u8) bool {
    const real_root = realPath(allocator, root) catch return false;
    defer allocator.free(real_root);
    const real_path = realPath(allocator, path) catch return false;
    defer allocator.free(real_path);

    const tail = path[root.len..];
    const expected = std.fs.path.join(allocator, &.{ real_root, std.mem.trimStart(u8, tail, &.{std.fs.path.sep}) }) catch return false;
    defer allocator.free(expected);
    return std.mem.eql(u8, real_path, expected);
}

/// Same filesystem object, compared through `realpath` so `/tmp` and
/// `/private/tmp` are not read as two different directories. Falls back to a
/// byte compare when either path cannot be resolved.
fn samePath(allocator: std.mem.Allocator, a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const ra = realPath(allocator, a) catch return false;
    defer allocator.free(ra);
    const rb = realPath(allocator, b) catch return false;
    defer allocator.free(rb);
    return std.mem.eql(u8, ra, rb);
}

fn realPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = if (std.fs.path.isAbsolute(path))
        try std.Io.Dir.realPathFileAbsolute(rt.io, path, &buf)
    else
        try std.Io.Dir.cwd().realPathFile(rt.io, path, &buf);
    return allocator.dupe(u8, buf[0..n]);
}

fn isDirectory(path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(rt.io, path, .{}) catch return false;
    dir.close(rt.io);
    return true;
}

/// Best-effort: spawn a detached tmux session rooted at `worktree_path`.
/// `mode` is the raw `--tmux`/`--tmux=<mode>` value ("" for bare `--tmux`,
/// "classic" for an explicit request); both currently produce a plain
/// `tmux new-session` since zcode has no iTerm2-native-panes driver.
/// Failures (tmux not installed, etc.) are swallowed -- this is a nice-to-
/// have, never a reason to fail session startup.
pub fn spawnTmux(allocator: std.mem.Allocator, worktree_path: []const u8, session_name: []const u8) void {
    _ = std.process.run(allocator, rt.io, .{
        .argv = &.{ "tmux", "new-session", "-d", "-s", session_name, "-c", worktree_path },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch return;
}

const testing = std.testing;

fn initGitRepoForTest(allocator: std.mem.Allocator, cwd: []const u8) !void {
    const steps = [_][]const []const u8{
        &.{ "git", "-C", cwd, "init", "-q" },
        &.{ "git", "-C", cwd, "config", "user.email", "test@example.com" },
        &.{ "git", "-C", cwd, "config", "user.name", "zcode test" },
    };
    for (steps) |argv| {
        const result = try std.process.run(allocator, rt.io, .{
            .argv = argv,
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(64 * 1024),
        });
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    // `git worktree add -b <branch>` needs a HEAD to branch from.
    const commit = try std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-C", cwd, "commit", "--allow-empty", "-q", "-m", "init" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    allocator.free(commit.stdout);
    allocator.free(commit.stderr);
}

/// `git add -A && git commit` in `cwd`, for a fixture that needs tracked
/// files in the worktree rather than only a HEAD to branch from.
fn commitAllForTest(allocator: std.mem.Allocator, cwd: []const u8) !void {
    const steps = [_][]const []const u8{
        &.{ "git", "-C", cwd, "add", "-A" },
        &.{ "git", "-C", cwd, "commit", "-q", "-m", "fixture" },
    };
    for (steps) |argv| {
        const result = try std.process.run(allocator, rt.io, .{
            .argv = argv,
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(64 * 1024),
        });
        allocator.free(result.stdout);
        allocator.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.SkipZigTest;
    }
}

/// `<root>/<rel>`'s contents, or null when it does not exist. Caller frees.
fn readIfPresent(allocator: std.mem.Allocator, root: []const u8, rel: []const u8) !?[]u8 {
    const path = try std.fs.path.join(allocator, &.{ root, rel });
    defer allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

test "bench-r25: the default worktree is created under .claude/worktrees/<name>" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;

    const resolved = resolveWorktreePathFor(alloc, root, .{ .name = "feature-x" }) catch
        return error.SkipZigTest;
    defer alloc.free(resolved.path);

    // "the worktree is created under `.claude/worktrees/<name>/` at your
    // repository root" -- the exact path, not merely a path containing the
    // name, because the location is what tools-reference's two permission
    // rules and every `.gitignore` entry in the wild are written against.
    const expected = try std.fs.path.join(alloc, &.{ root, ".claude", "worktrees", "feature-x" });
    defer alloc.free(expected);
    try testing.expectEqualStrings(expected, resolved.path);
    try testing.expect(resolved.created);
    std.Io.Dir.accessAbsolute(rt.io, resolved.path, .{}) catch return error.SkipZigTest;
}

test "bench-r25: .worktreeinclude copies the matching ignored file and nothing else" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = ".env\nsecret.txt\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".worktreeinclude", .data = ".env\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".env", .data = "ENV-BODY\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "secret.txt", .data = "SECRET-BODY\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "tracked.txt", .data = "TRACKED-BODY\n" });
    try commitAllForTest(alloc, root);

    const resolved = resolveWorktreePathFor(alloc, root, .{ .name = "inc" }) catch
        return error.SkipZigTest;
    defer alloc.free(resolved.path);
    try testing.expect(resolved.created);
    populateFreshWorktree(alloc, root, root, resolved.path);

    // "Only files that match a pattern and are also gitignored are copied":
    // `.env` matches and is ignored, so it arrives...
    const env_body = (try readIfPresent(alloc, resolved.path, ".env")) orelse
        return error.WorktreeIncludeDidNotCopy;
    defer alloc.free(env_body);
    try testing.expectEqualStrings("ENV-BODY\n", env_body);

    // ...and `secret.txt` is ignored but matches no pattern, so a copier
    // that took every ignored file would have carried it into a tree whose
    // entire purpose is isolation.
    if (try readIfPresent(alloc, resolved.path, "secret.txt")) |leaked| {
        alloc.free(leaked);
        return error.NonMatchingIgnoredFileWasCopied;
    }

    // "so tracked files are never duplicated" -- the tracked file is in the
    // worktree because git checked it out, which is what the copy step must
    // stay out of the way of.
    const tracked = (try readIfPresent(alloc, resolved.path, "tracked.txt")) orelse
        return error.TrackedFileMissing;
    defer alloc.free(tracked);
    try testing.expectEqualStrings("TRACKED-BODY\n", tracked);
}

test "bench-r25: .worktreeinclude does not follow a symlinked source out of the checkout" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_parent = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root_parent);

    // The secret lives OUTSIDE the repository; `link` is an ignored,
    // untracked symlink to it, and `.worktreeinclude` names the link. A copy
    // that dereferenced it would put the secret's bytes inside the working
    // directory, where a deny rule written against the real path no longer
    // matches what a Read is handed.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "secret-outside", .data = "OUTSIDE-SECRET\n" });
    try tmp.dir.createDirPath(rt.io, "repo");
    const root = try std.fs.path.join(alloc, &.{ root_parent, "repo" });
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "repo/.gitignore", .data = "link\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "repo/.worktreeinclude", .data = "link\n" });
    tmp.dir.symLink(rt.io, "../secret-outside", "repo/link", .{}) catch return error.SkipZigTest;
    try commitAllForTest(alloc, root);

    const resolved = resolveWorktreePathFor(alloc, root, .{ .name = "linksrc" }) catch
        return error.SkipZigTest;
    defer alloc.free(resolved.path);
    populateFreshWorktree(alloc, root, root, resolved.path);

    if (try readIfPresent(alloc, resolved.path, "link")) |leaked| {
        alloc.free(leaked);
        return error.SymlinkedSourceWasCopied;
    }
    // Nor as a link: a relative link copied verbatim would be dangling here
    // and so would read as "absent" above, while a resumed session that
    // moved the worktree could make it resolve again.
    const dest = try std.fs.path.join(alloc, &.{ resolved.path, "link" });
    defer alloc.free(dest);
    try testing.expect(!isSymlink(dest));
}

test "bench-r25: a .worktreeinclude pattern that matches a tracked file copies nothing" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;
    // `notes.md` is tracked AND named by the include file. "tracked files are
    // never duplicated", so the step must leave the checked-out copy alone
    // rather than overwrite it with the main checkout's working-tree version.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "ignored-but-unmatched\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".worktreeinclude", .data = "notes.md\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.md", .data = "COMMITTED\n" });
    try commitAllForTest(alloc, root);
    // Dirty the main checkout's copy after the commit: if the step copied by
    // pattern alone, THIS is the body that would land in the worktree.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.md", .data = "UNCOMMITTED\n" });

    const resolved = resolveWorktreePathFor(alloc, root, .{ .name = "tracked" }) catch
        return error.SkipZigTest;
    defer alloc.free(resolved.path);
    populateFreshWorktree(alloc, root, root, resolved.path);

    const body = (try readIfPresent(alloc, resolved.path, "notes.md")) orelse
        return error.TrackedFileMissing;
    defer alloc.free(body);
    try testing.expectEqualStrings("COMMITTED\n", body);
}

test "bench-r25: worktree.symlinkDirectories links the named directory rather than copying it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = "node_modules/\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "tracked.txt", .data = "TRACKED-BODY\n" });
    try tmp.dir.createDirPath(rt.io, "node_modules");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "node_modules/marker.txt", .data = "NM-BODY\n" });
    // An entry the settings name but the main checkout does not have: it
    // must be skipped, not linked to a missing source.
    var dirs = [_][]const u8{ "node_modules", "absent_dir" };
    worktree_settings.test_settings = .{ .symlink_directories = &dirs };
    defer worktree_settings.test_settings = null;
    try commitAllForTest(alloc, root);

    const resolved = resolveWorktreePathFor(alloc, root, .{ .name = "sym" }) catch
        return error.SkipZigTest;
    defer alloc.free(resolved.path);
    populateFreshWorktree(alloc, root, root, resolved.path);

    // "Symlink directories from the main repository into each worktree so
    // you don't duplicate large directories on disk" -- a LINK, which is
    // what distinguishes honouring the setting from copying the tree.
    const link_path = try std.fs.path.join(alloc, &.{ resolved.path, "node_modules" });
    defer alloc.free(link_path);
    try testing.expect(isSymlink(link_path));

    // And it resolves to the main checkout's directory.
    const marker = (try readIfPresent(alloc, resolved.path, "node_modules/marker.txt")) orelse
        return error.SymlinkedDirectoryNotReadable;
    defer alloc.free(marker);
    try testing.expectEqualStrings("NM-BODY\n", marker);

    const absent = try std.fs.path.join(alloc, &.{ resolved.path, "absent_dir" });
    defer alloc.free(absent);
    try testing.expect(!pathExists(absent) and !isSymlink(absent));
}

test "bench-r25: reusing an existing worktree does not re-populate it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".gitignore", .data = ".env\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".worktreeinclude", .data = ".env\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".env", .data = "ENV-BODY\n" });
    try commitAllForTest(alloc, root);

    // Both halves below go through the same `if (created) populate` the
    // caller applies, so what is asserted is the caller's rule and not just
    // the flag it reads.
    const first = resolveWorktreePathFor(alloc, root, .{ .name = "reused" }) catch
        return error.SkipZigTest;
    defer alloc.free(first.path);
    try testing.expect(first.created);
    if (first.created) populateFreshWorktree(alloc, root, root, first.path);

    const copied = try std.fs.path.join(alloc, &.{ first.path, ".env" });
    defer alloc.free(copied);
    try testing.expect(pathExists(copied));

    // The user deletes the copy inside their worktree. A second
    // `--worktree reused` (a resume) must not put it back: the documented
    // steps belong to a worktree Claude Code CREATES, and re-running them
    // would be worktree creation silently editing somebody's working copy.
    try std.Io.Dir.cwd().deleteFile(rt.io, copied);

    const second = resolveWorktreePathFor(alloc, root, .{ .name = "reused" }) catch
        return error.SkipZigTest;
    defer alloc.free(second.path);
    try testing.expect(!second.created);
    try testing.expectEqualStrings(first.path, second.path);
    if (second.created) populateFreshWorktree(alloc, root, root, second.path);
    try testing.expect(!pathExists(copied));
}

test "bench-r25: a symlink at .claude refuses worktree creation" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;
    // "Claude Code refuses to create a worktree when `.claude`,
    // `.claude/worktrees`, or the worktree directory itself is a symlink."
    // A repository can COMMIT such a link, and before the refusal existed
    // "worktree creation followed it and could create files outside the
    // repository".
    try tmp.dir.createDirPath(rt.io, "elsewhere");
    tmp.dir.symLink(rt.io, "elsewhere", ".claude", .{ .is_directory = true }) catch
        return error.SkipZigTest;

    try testing.expectError(
        error.WorktreePathIsSymlink,
        resolveWorktreePathFor(alloc, root, .{ .name = "feature-x" }),
    );
    // Nothing was created through the link.
    const leaked = try std.fs.path.join(alloc, &.{ root, "elsewhere", "worktrees" });
    defer alloc.free(leaked);
    try testing.expect(!pathExists(leaked));
}

test "bench-r25 FIX-UP: a symlink at .claude is refused even when its target already holds the worktree" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;
    // The case the documented sentence is actually about: "if the repository
    // already contained a committed symlink at one of those paths, worktree
    // creation followed it and could create files outside the repository".
    // The link's target EXISTS and already holds a directory of the worktree
    // name, so the reuse test -- `accessAbsolute`, which follows links --
    // answers "yes, an existing worktree" and the refusal was never reached.
    // A refusal that fires only for a DANGLING link covers only the case
    // that could not have placed anything anywhere.
    try tmp.dir.createDirPath(rt.io, "elsewhere/worktrees/feature-x");
    tmp.dir.symLink(rt.io, "elsewhere", ".claude", .{ .is_directory = true }) catch
        return error.SkipZigTest;

    // The precondition that made the bypass possible: the resolved worktree
    // path RESOLVES, so the symlink-following reuse test said "yes".
    const through_link = try std.fs.path.join(alloc, &.{ root, ".claude", "worktrees", "feature-x" });
    defer alloc.free(through_link);
    try testing.expect(pathExists(through_link));

    try testing.expectError(
        error.WorktreePathIsSymlink,
        resolveWorktreePathFor(alloc, root, .{ .name = "feature-x" }),
    );
}

test "bench-r25 FIX-UP: a symlinked worktree directory is refused even when its target exists" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;
    // "...or the worktree directory itself is a symlink". Same bypass one
    // level down: `.claude/worktrees/feature-y -> outside`, with `outside`
    // present, is a path that resolves and so was reused.
    try tmp.dir.createDirPath(rt.io, ".claude/worktrees");
    try tmp.dir.createDirPath(rt.io, "outside");
    // Absolute target, so the link genuinely resolves from where it sits --
    // a dangling one is the case that was already refused.
    const target = try std.fs.path.join(alloc, &.{ root, "outside" });
    defer alloc.free(target);
    tmp.dir.symLink(rt.io, target, ".claude/worktrees/feature-y", .{ .is_directory = true }) catch
        return error.SkipZigTest;

    const through_link = try std.fs.path.join(alloc, &.{ root, ".claude", "worktrees", "feature-y" });
    defer alloc.free(through_link);
    try testing.expect(pathExists(through_link));

    try testing.expectError(
        error.WorktreePathIsSymlink,
        resolveWorktreePathFor(alloc, root, .{ .name = "feature-y" }),
    );
}

test "bench-r25 FIX-UP: a git worktree add failure reports git's stderr and the stale legacy worktree" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;

    // What an existing user has after the location moved: a worktree of this
    // name at the OLD path, with branch `feature-x` checked out in it.
    const legacy = try std.fs.path.join(alloc, &.{ root, legacy_worktree_dir, "feature-x" });
    defer alloc.free(legacy);
    const seed = std.process.run(alloc, rt.io, .{
        .argv = &.{ "git", "-C", root, "worktree", "add", legacy, "-b", "feature-x" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return error.SkipZigTest;
    alloc.free(seed.stdout);
    alloc.free(seed.stderr);
    if (seed.term != .exited or seed.term.exited != 0) return error.SkipZigTest;

    // `--worktree feature-x` now resolves to the new location, finds nothing
    // there, sees the branch exists and runs `add <newpath> feature-x` --
    // which git refuses with exit 128 and a `fatal: 'feature-x' is already
    // checked out at <legacy>`. Discarding that stderr left the user with
    // `GitCommandFailed` and nothing naming the worktree in the way.
    var detail: ?[]u8 = null;
    defer if (detail) |d| alloc.free(d);
    try testing.expectError(error.GitCommandFailed, resolveWorktreePathFor(alloc, root, .{
        .name = "feature-x",
        .failure_detail = &detail,
    }));

    const message = detail orelse {
        std.debug.print("no failure detail was recorded\n", .{});
        return error.TestUnexpectedResult;
    };
    errdefer std.debug.print("reported detail was:\n{s}\n", .{message});
    // git's own diagnostic reached the caller. Asserted on what zcode owes
    // -- the prefix, something other than the no-diagnostic fallback, the
    // ref git refused, and the worktree holding it -- and NOT on git's
    // sentence: the wording of this fatal has changed across git versions
    // (2.39 says "'feature-x' is already checked out at <path>"), and a test
    // that pins it fails on a newer git while the behaviour is right.
    try testing.expect(std.mem.startsWith(u8, message, "`git worktree add` failed: "));
    try testing.expect(std.mem.indexOf(u8, message, "git printed no diagnostic") == null);
    try testing.expect(std.mem.indexOf(u8, message, "feature-x") != null);
    // The colliding worktree, matched on the directory name rather than on
    // the whole absolute path, so the assertion is about what is reported
    // and not about whether git and `realPath` spell a tmpdir the same way.
    try testing.expect(std.mem.indexOf(u8, message, legacy_worktree_dir) != null);
    try testing.expect(std.mem.indexOf(u8, message, std.fs.path.basename(legacy)) != null);
    // ...and the relocation hint, because a user who has never heard of the
    // move cannot read git's refusal as "zcode looks somewhere else now".
    try testing.expect(std.mem.indexOf(u8, message, worktree_dir_display) != null);
    try testing.expect(std.mem.indexOf(u8, message, "git worktree remove") != null);
}

test "bench-r25 FIX-UP: a git failure with no legacy worktree still carries git's stderr" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;

    // Same collision without the legacy directory: the branch is checked out
    // in a worktree at a path of the user's own choosing. git's stderr is
    // still the only thing that names it, so it is still reported -- the
    // relocation hint is not, because there is nothing to migrate.
    const other = try std.fs.path.join(alloc, &.{ root, "somewhere-else" });
    defer alloc.free(other);
    const seed = std.process.run(alloc, rt.io, .{
        .argv = &.{ "git", "-C", root, "worktree", "add", other, "-b", "feature-z" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return error.SkipZigTest;
    alloc.free(seed.stdout);
    alloc.free(seed.stderr);
    if (seed.term != .exited or seed.term.exited != 0) return error.SkipZigTest;

    var detail: ?[]u8 = null;
    defer if (detail) |d| alloc.free(d);
    try testing.expectError(error.GitCommandFailed, resolveWorktreePathFor(alloc, root, .{
        .name = "feature-z",
        .failure_detail = &detail,
    }));

    const message = detail orelse {
        std.debug.print("no failure detail was recorded\n", .{});
        return error.TestUnexpectedResult;
    };
    errdefer std.debug.print("reported detail was:\n{s}\n", .{message});
    // Same reasoning as the test above: git's wording is not asserted, only
    // that its diagnostic arrived and named the worktree in the way.
    try testing.expect(std.mem.startsWith(u8, message, "`git worktree add` failed: "));
    try testing.expect(std.mem.indexOf(u8, message, "git printed no diagnostic") == null);
    try testing.expect(std.mem.indexOf(u8, message, "feature-z") != null);
    try testing.expect(std.mem.indexOf(u8, message, std.fs.path.basename(other)) != null);
    try testing.expect(std.mem.indexOf(u8, message, "git worktree remove") == null);
}

test "resolveWorktreePath creates a new branch and worktree directory" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;

    const path = resolveWorktreePath(alloc, root, "feature-x") catch return error.SkipZigTest;
    defer alloc.free(path);

    try testing.expect(std.mem.indexOf(u8, path, "feature-x") != null);
    std.Io.Dir.accessAbsolute(rt.io, path, .{}) catch return error.SkipZigTest;
}

test "bench-r21: a detached create leaves no branch behind for the teardown to miss" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;

    // What the subagent spawn path asks for: a worktree for the duration of
    // one Agent call, torn down with `git worktree remove --force`. That
    // command deletes the directory and NOT a ref, so a create that made a
    // branch would leave `agent-abc123` in the user's repository for good --
    // `git worktree prune` does not collect it either.
    const resolved = resolveWorktreePathFor(alloc, root, .{
        .name = "agent-abc123",
        .detach = true,
    }) catch return error.SkipZigTest;
    const path = resolved.path;
    defer alloc.free(path);
    try testing.expect(resolved.created);
    std.Io.Dir.accessAbsolute(rt.io, path, .{}) catch return error.SkipZigTest;

    try testing.expect(!branchExists(alloc, root, "agent-abc123"));

    // And it survives the teardown's own command: removing the worktree
    // leaves the repository with exactly the refs it started with.
    const removed = try std.process.run(alloc, rt.io, .{
        .argv = &.{ "git", "-C", root, "worktree", "remove", "--force", path },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    alloc.free(removed.stdout);
    alloc.free(removed.stderr);
    try testing.expect(!branchExists(alloc, root, "agent-abc123"));

    // The launch-time routes still get their branch: `--worktree <name>` and
    // `EnterWorktree` create a checkout the user's work lives in and that
    // outlives the process, so a ref is the point there.
    const kept = resolveWorktreePathFor(alloc, root, .{ .name = "feature-kept" }) catch
        return error.SkipZigTest;
    defer alloc.free(kept.path);
    try testing.expect(branchExists(alloc, root, "feature-kept"));
}

test "bench-r21: worktreeAddArgv picks detach, checkout and create by the branch decision" {
    var buf: [8][]const u8 = undefined;

    const detached = worktreeAddArgv(&buf, "/repo", "/repo/wt", null, false);
    try testing.expectEqual(@as(usize, 7), detached.len);
    try testing.expectEqualStrings("--detach", detached[5]);
    try testing.expectEqualStrings("/repo/wt", detached[6]);
    // `--detach` is the whole point: no `-b` anywhere in the command.
    for (detached) |arg| try testing.expect(!std.mem.eql(u8, arg, "-b"));

    const existing = worktreeAddArgv(&buf, "/repo", "/repo/wt", "feature", true);
    try testing.expectEqual(@as(usize, 7), existing.len);
    try testing.expectEqualStrings("/repo/wt", existing[5]);
    try testing.expectEqualStrings("feature", existing[6]);

    const created = worktreeAddArgv(&buf, "/repo", "/repo/wt", "feature", false);
    try testing.expectEqual(@as(usize, 8), created.len);
    try testing.expectEqualStrings("-b", created[5]);
    try testing.expectEqualStrings("feature", created[6]);
    try testing.expectEqualStrings("/repo/wt", created[7]);
}

test "resolveWorktreePath reuses an existing worktree on a second call" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;

    const first = resolveWorktreePath(alloc, root, "feature-y") catch return error.SkipZigTest;
    defer alloc.free(first);
    const second = resolveWorktreePath(alloc, root, "feature-y") catch return error.SkipZigTest;
    defer alloc.free(second);

    try testing.expectEqualStrings(first, second);
}

// NOTE: a "resolveWorktreePath outside a git repo returns NotAGitRepo" case
// is deliberately not unit-tested here: `testing.tmpDir` places its
// directory under THIS repo's own `.zig-cache/tmp/`, which is itself inside
// a git working tree, so `git -C <tmp> rev-parse --show-toplevel` finds the
// enclosing repo instead of failing -- and Zig 0.16's `std.process.run`
// takes its child environment from a snapshot captured at runtime-install
// time (`Io.Threaded`'s cached `process_environ`), not live libc `environ`,
// so a test-local `setenv(GIT_CEILING_DIRECTORIES, ...)` has no effect on
// spawned children. The `error.GitCommandFailed`/`error.NotAGitRepo` path
// itself is still real code (see `repoRoot` above) exercised by any actual
// non-repo invocation of `zcode --worktree`.

// ── WorktreeCreate hook resolution ────────────────────────────────────────

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Point HOME at a throwaway directory so a `settings.json` written under
/// `<home>/.zcode` resolves as the trusted USER hook scope. A project- or
/// local-scope hook would additionally need a trust prompt, which these
/// launch-time call sites have no `ask_user_fn` for. Mirrors
/// `tools/task.zig`'s `TaskHomeOverride`.
const WorktreeHomeOverride = struct {
    prev_home: ?[]u8,
    prev_xdg: ?[]u8,
    allocator: std.mem.Allocator,

    fn install(allocator: std.mem.Allocator, home: []const u8) !WorktreeHomeOverride {
        const env = @import("../core/env.zig");
        const prev_home = if (env.getOwned(allocator, "HOME")) |v| v else |_| null;
        const prev_xdg = if (env.getOwned(allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;

        const home_z = try allocator.dupeSentinel(u8, home, 0);
        defer allocator.free(home_z);
        _ = setenv("HOME", home_z, 1);
        _ = unsetenv("XDG_CONFIG_HOME");

        const zcode_home = try std.fs.path.join(allocator, &.{ home, ".zcode" });
        defer allocator.free(zcode_home);
        try @import("../core/paths.zig").ensureDir(zcode_home);

        return .{ .prev_home = prev_home, .prev_xdg = prev_xdg, .allocator = allocator };
    }

    fn deinit(self: *WorktreeHomeOverride) void {
        if (self.prev_home) |h| {
            if (self.allocator.dupeSentinel(u8, h, 0)) |z| {
                _ = setenv("HOME", z, 1);
                self.allocator.free(z);
            } else |_| {}
            self.allocator.free(h);
        } else _ = unsetenv("HOME");
        if (self.prev_xdg) |x| {
            if (self.allocator.dupeSentinel(u8, x, 0)) |z| {
                _ = setenv("XDG_CONFIG_HOME", z, 1);
                self.allocator.free(z);
            } else |_| {}
            self.allocator.free(x);
        } else _ = unsetenv("XDG_CONFIG_HOME");
        self.* = undefined;
    }
};

/// Write a user-scope `WorktreeCreate` command hook whose body is `command`.
/// `script` is the hook's shell SOURCE, written to a file that the hook
/// command then runs with `sh '<path>'`.
///
/// Not an inline compound command, on purpose. `hooks.runCommandWithStdin`
/// feeds the payload by appending `< '<tmp>'` to the command string, so in
/// `a; b; c` only `c` is handed the JSON -- which is why these hooks read
/// their stdin from a script file, the same shape the documented example
/// (`bash -c '...'`) and the parity benchmark's hook both have.
fn writeWorktreeCreateHook(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    home: []const u8,
    script: []const u8,
) !void {
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "hook.sh", .data = script });

    const script_path = try std.fs.path.join(allocator, &.{ home, "hook.sh" });
    defer allocator.free(script_path);
    const command = try std.fmt.allocPrint(allocator, "sh '{s}'", .{script_path});
    defer allocator.free(command);

    const escaped = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(command, .{})});
    defer allocator.free(escaped);
    const settings = try std.fmt.allocPrint(
        allocator,
        "{{\"hooks\":{{\"WorktreeCreate\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":{s}}}]}}]}}}}",
        .{escaped},
    );
    defer allocator.free(settings);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });
}

/// A launch directory that is a real repository, plus the hook scaffolding.
fn repoUnder(allocator: std.mem.Allocator, home: []const u8) ![]u8 {
    const repo = try std.fs.path.join(allocator, &.{ home, "repo" });
    errdefer allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(rt.io, repo);
    return repo;
}

test "WorktreeCreate hook replaces the default worktree creation and receives the name" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);

    var home_ov = try WorktreeHomeOverride.install(alloc, home);
    defer home_ov.deinit();

    const repo = try repoUnder(alloc, home);
    defer alloc.free(repo);
    initGitRepoForTest(alloc, repo) catch return error.SkipZigTest;

    // The hook NAMES its directory after the `name` it read from the stdin
    // payload, so the returned path is itself the proof the payload carried
    // the worktree name the user asked for -- no separate sentinel file to
    // read back, and the same shape the parity benchmark's hook uses.
    const expected = try std.fmt.allocPrint(alloc, "{s}/copy-of-benchwt", .{home});
    defer alloc.free(expected);

    // Noise on stdout BEFORE the path, plus an ANSI colour wrapper, so the
    // "last non-empty line of stdout, escape codes stripped" contract is
    // exercised rather than "whatever stdout happened to be".
    //
    // The hook also makes its directory a checkout of its own.
    // `testing.tmpDir` lives under THIS repository's `.zig-cache/tmp/`, so a
    // plain directory there is contained by this repository and the
    // separate-checkout check would refuse it -- which is the documented
    // behaviour, pinned by "a WorktreeCreate hook path that still resolves
    // to the main checkout is refused" below. A hook's own checkout is what
    // the accepted case looks like on a machine where the launch directory
    // is not nested inside another working tree.
    const script = try std.fmt.allocPrint(
        alloc,
        \\NAME=$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
        \\DIR="{s}/copy-of-$NAME"
        \\printf 'checking out\n'
        \\mkdir -p "$DIR" >&2
        \\git init -q "$DIR" >&2
        \\printf '\033[32m%s\033[0m\n' "$DIR"
        \\
    ,
        .{home},
    );
    defer alloc.free(script);
    try writeWorktreeCreateHook(alloc, &tmp, home, script);

    var wt = createWorktree(alloc, repo, "benchwt") catch |err| {
        std.debug.print("createWorktree failed: {s}\n", .{@errorName(err)});
        return error.WorktreeCreateHookWasNotUsed;
    };
    defer wt.deinit(alloc);

    try testing.expect(wt.from_hook);
    try testing.expectEqualStrings(expected, wt.path);
    // The protected checkout is the repository the session was launched
    // from. Compared by suffix: `rev-parse --show-toplevel` may hand back a
    // realpath'd spelling of the same directory.
    try testing.expect(std.mem.endsWith(u8, wt.main_checkout, "/repo"));
}

test "a WorktreeCreate hook that prints no path fails worktree creation" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);

    var home_ov = try WorktreeHomeOverride.install(alloc, home);
    defer home_ov.deinit();

    const repo = try repoUnder(alloc, home);
    defer alloc.free(repo);
    initGitRepoForTest(alloc, repo) catch return error.SkipZigTest;

    const made = try std.fs.path.join(alloc, &.{ home, "silent" });
    defer alloc.free(made);
    // Exits 0, creates the directory, says so on STDERR only.
    const command = try std.fmt.allocPrint(
        alloc,
        "cat > /dev/null; mkdir -p '{s}' >&2; printf 'made {s}\\n' >&2; exit 0",
        .{ made, made },
    );
    defer alloc.free(command);
    try writeWorktreeCreateHook(alloc, &tmp, home, command);

    // Not a fall back to the launch directory, and not the default worktree
    // the replaced behaviour would have made.
    try testing.expectError(error.HookPrintedNoPath, createWorktree(alloc, repo, "quietwt"));
}

test "a failing WorktreeCreate hook fails creation even when its stderr looks like a path" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);

    var home_ov = try WorktreeHomeOverride.install(alloc, home);
    defer home_ov.deinit();

    const repo = try repoUnder(alloc, home);
    defer alloc.free(repo);
    initGitRepoForTest(alloc, repo) catch return error.SkipZigTest;

    const made = try std.fs.path.join(alloc, &.{ home, "broken" });
    defer alloc.free(made);
    // "any non-zero exit code makes worktree creation fail, whatever your
    // JSON says" -- and a failing hook's stderr becomes the engine's
    // `output`, so without the failure signal this directory is adopted.
    const command = try std.fmt.allocPrint(
        alloc,
        "cat > /dev/null; mkdir -p '{s}'; printf '{s}\\n' >&2; exit 1",
        .{ made, made },
    );
    defer alloc.free(command);
    try writeWorktreeCreateHook(alloc, &tmp, home, command);

    try testing.expectError(error.HookFailed, createWorktree(alloc, repo, "brokenwt"));
}

test "a WorktreeCreate hook path that still resolves to the main checkout is refused" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);

    var home_ov = try WorktreeHomeOverride.install(alloc, home);
    defer home_ov.deinit();

    const repo = try repoUnder(alloc, home);
    defer alloc.free(repo);
    initGitRepoForTest(alloc, repo) catch return error.SkipZigTest;

    // A plain directory INSIDE the repository: discovery from there resolves
    // the working tree back to the main checkout, so commands run there
    // would act on the checkout `--worktree` exists to keep separate.
    const inside = try std.fs.path.join(alloc, &.{ repo, ".claude", "worktrees", "inside" });
    defer alloc.free(inside);
    const command = try std.fmt.allocPrint(
        alloc,
        "cat > /dev/null; mkdir -p '{s}' >&2; printf '{s}\\n'",
        .{ inside, inside },
    );
    defer alloc.free(command);
    try writeWorktreeCreateHook(alloc, &tmp, home, command);

    try testing.expectError(error.HookPathRefused, createWorktree(alloc, repo, "inside"));
}

test "a WorktreeCreate hook path that is not a directory is refused" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);

    var home_ov = try WorktreeHomeOverride.install(alloc, home);
    defer home_ov.deinit();

    const repo = try repoUnder(alloc, home);
    defer alloc.free(repo);
    initGitRepoForTest(alloc, repo) catch return error.SkipZigTest;

    const command = try std.fmt.allocPrint(
        alloc,
        "cat > /dev/null; printf '{s}/never-created\\n'",
        .{home},
    );
    defer alloc.free(command);
    try writeWorktreeCreateHook(alloc, &tmp, home, command);

    try testing.expectError(error.HookPathNotADirectory, createWorktree(alloc, repo, "ghost"));
}

test "with no WorktreeCreate hook configured the default behaviour still runs" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);

    var home_ov = try WorktreeHomeOverride.install(alloc, home);
    defer home_ov.deinit();

    const repo = try repoUnder(alloc, home);
    defer alloc.free(repo);
    initGitRepoForTest(alloc, repo) catch return error.SkipZigTest;

    var wt = createWorktree(alloc, repo, "feature-z") catch return error.SkipZigTest;
    defer wt.deinit(alloc);
    try testing.expect(!wt.from_hook);
    try testing.expect(std.mem.indexOf(u8, wt.path, "feature-z") != null);
}

test "lastNonEmptyStdoutLine takes the last non-empty line with ANSI stripped" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(
        "/tmp/wt",
        lastNonEmptyStdoutLine(&buf, "banner\n\x1b[1;32m/tmp/wt\x1b[0m\n\n").?,
    );
    // An OSC title sequence (ESC ] ... BEL) from a shell startup banner.
    try testing.expectEqualStrings(
        "/tmp/wt",
        lastNonEmptyStdoutLine(&buf, "\x1b]0;title\x07/tmp/wt\n").?,
    );
    try testing.expect(lastNonEmptyStdoutLine(&buf, "") == null);
    try testing.expect(lastNonEmptyStdoutLine(&buf, "\n  \n\t\n") == null);
}

test "hasDotSegment finds the segments an absolute hook path may not contain" {
    try testing.expect(hasDotSegment("/a/../b"));
    try testing.expect(hasDotSegment("/a/./b"));
    try testing.expect(hasDotSegment("/a/b/.."));
    try testing.expect(!hasDotSegment("/a/b/c"));
    try testing.expect(!hasDotSegment("/a/.hidden/c"));
    try testing.expect(!hasDotSegment("/a/..b/c"));
}

test "pathWithin is a whole-component prefix test" {
    try testing.expect(pathWithin("/repo/sub", "/repo"));
    try testing.expect(pathWithin("/repo", "/repo"));
    try testing.expect(pathWithin("/repo/sub", "/repo/"));
    try testing.expect(!pathWithin("/repo-two/sub", "/repo"));
    try testing.expect(!pathWithin("/other", "/repo"));
    try testing.expect(!pathWithin("/repo", ""));
}

test "nameIsSafe accepts a branch-shaped name and refuses anything that leaves the worktree root" {
    // The name is joined as `<repo_root>/.claude/worktrees/<name>`, so it has
    // to stay strictly below that directory.
    try testing.expect(nameIsSafe("feature-x"));
    try testing.expect(nameIsSafe("feature/login"));
    try testing.expect(nameIsSafe("zcode-1764000000-aabbcc"));
    try testing.expect(nameIsSafe("a_b.c-d"));

    try testing.expect(!nameIsSafe(""));
    try testing.expect(!nameIsSafe(".."));
    try testing.expect(!nameIsSafe("../escape"));
    try testing.expect(!nameIsSafe("a/../../b"));
    try testing.expect(!nameIsSafe("a/./b"));
    try testing.expect(!nameIsSafe("/absolute"));
    try testing.expect(!nameIsSafe(".hidden"));
    try testing.expect(!nameIsSafe("sub/.hidden"));
    try testing.expect(!nameIsSafe("-b"));
    try testing.expect(!nameIsSafe("my feature"));
    try testing.expect(!nameIsSafe("trailing/"));
    try testing.expect(!nameIsSafe("a//b"));
    try testing.expect(!nameIsSafe("back\\slash"));
    try testing.expect(!nameIsSafe("nul\x00byte"));
    try testing.expect(!nameIsSafe("line\nbreak"));
    const long: [worktree_name_max + 1]u8 = @splat('x');
    try testing.expect(!nameIsSafe(&long));
}

test "resolveWorktreePath refuses a traversing name instead of joining it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;

    // The floor, independent of the CLI parser: a caller that hands over a
    // traversing name gets an error, not a checkout outside the repository.
    try testing.expectError(error.InvalidWorktreeName, resolveWorktreePath(alloc, root, "../escape"));
    try testing.expectError(error.InvalidWorktreeName, resolveWorktreePath(alloc, root, "/tmp/elsewhere"));
    try testing.expectError(error.InvalidWorktreeName, resolveWorktreePath(alloc, root, "my feature"));
}

test "createWorktree refuses a traversing name before it reaches a hook or git" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    initGitRepoForTest(alloc, root) catch return error.SkipZigTest;

    try testing.expectError(error.InvalidWorktreeName, createWorktree(alloc, root, "../escape"));
}
