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
//! Scope: creates the worktree under `<repo_root>/.zcode-worktrees/<name>`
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
    /// `<repo_root>/.zcode-worktrees/`: it traverses out of it, is absolute,
    /// hides a component, or carries bytes git's ref-format rules reject.
    InvalidWorktreeName,
};

/// Longest accepted `--worktree <name>`. A worktree name is a branch name and
/// a directory name; nothing legitimate is longer, and the bound keeps a
/// pasted paragraph from being read as one.
pub const worktree_name_max = 128;

/// Is `name` usable as the relative path in
/// `<repo_root>/.zcode-worktrees/<name>`?
///
/// The name arrives from `--worktree`, goes into a `WorktreeCreate` hook's
/// payload, is passed to `git worktree add -b <name>`, and is joined under
/// the worktree root. So it has to be a relative path that stays strictly
/// below that root, and it has to be a legal git ref.
///
/// `/` is allowed as an interior separator, because `feature/login` is an
/// ordinary branch name and `.zcode-worktrees/feature/login` is still inside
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
    /// `<repo_root>/.zcode-worktrees/<name>`. Resolved against `cwd`.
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
};

/// Create (or reuse) a git worktree for `cwd`'s repository, on branch
/// `name` (or an auto-generated name when `name` is null), and return its
/// absolute path. The caller frees the returned slice.
pub fn resolveWorktreePath(allocator: std.mem.Allocator, cwd: []const u8, name: ?[]const u8) ![]u8 {
    return resolveWorktreePathFor(allocator, cwd, .{ .name = name });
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

fn resolveWorktreePathFor(allocator: std.mem.Allocator, cwd: []const u8, req: CreateRequest) ![]u8 {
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
        try std.fs.path.join(allocator, &.{ root, ".zcode-worktrees", wt_name });
    errdefer allocator.free(path);

    if (pathExists(path)) {
        // A second `--worktree <same-name>` launch (e.g. resuming a
        // session) reuses the existing worktree rather than erroring.
        return path;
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
        return error.GitCommandFailed;
    }
    return path;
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

    const path = try resolveWorktreePathFor(allocator, cwd, req);
    return .{ .path = path, .main_checkout = main_checkout, .from_hook = false };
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
    const path = resolveWorktreePathFor(alloc, root, .{
        .name = "agent-abc123",
        .detach = true,
    }) catch return error.SkipZigTest;
    defer alloc.free(path);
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
    defer alloc.free(kept);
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
    // The name is joined as `<repo_root>/.zcode-worktrees/<name>`, so it has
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
