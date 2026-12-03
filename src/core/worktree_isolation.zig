//! Worktree isolation: the one place that knows whether THIS session is
//! isolated in a worktree, and which checkout that isolation protects.
//!
//! Docs (worktrees, "How Claude Code enforces isolation"): "While a session
//! is isolated in a worktree, Claude Code blocks the tool calls the checks
//! below define. A session becomes isolated when you start it with
//! `--worktree` but not `--tmux`, or Claude moves it with `EnterWorktree`."
//!
//! Two of the four documented checks live here. The first is served by the
//! session state at the top of the file, read by `core/sandbox.zig`'s path
//! gate: "**File edits**: Claude Code blocks an `Edit`, `Write`, or
//! `NotebookEdit` that targets a path in the main checkout."
//!
//! `judgeCommand` is the other two, both of which read COMMAND TEXT rather
//! than a path argument:
//!
//!   * "**Git redirects**: Claude Code blocks a Bash or Monitor command that
//!     redirects git into the main checkout. The redirect can come through
//!     `git -C`, `--git-dir`, a `GIT_DIR` or `GIT_WORK_TREE` variable, or a
//!     `cd` into the main checkout before running git."
//!   * "**Command shape**: Claude Code blocks a Bash or Monitor command when
//!     it can't verify from the command text that any git the command runs
//!     stays inside the worktree. That happens, for example, when the command
//!     name is computed at runtime, when the syntax can't be parsed, or when
//!     an expansion such as `${!name}` or `${ command; }` could run a command
//!     the text doesn't spell out. ... You can't turn this check off."
//!
//! The remaining check -- "**Command working directory**" -- judges the
//! directory a call is launched in, not its text, and is not this module's.
//!
//! The documented LIMIT matters as much as the checks: "None of them tracks
//! which files a shell command writes, so a command that writes into the main
//! checkout without running git there, such as `cp` or a shell redirect,
//! isn't refused by them." So `cd <main checkout> && touch x` is allowed and
//! `cd <main checkout> && git commit` is not; the `cd` only matters when the
//! same command text also runs git. Over-refusing here would turn a
//! documented boundary into a blanket ban on shell work.
//!
//! The isolation is a property of the PROCESS, not of one tool call or one
//! runtime: "The same enforcement covers every subagent Claude spawns from
//! the isolated session." So it is installed once, from `main.zig`, right
//! after the worktree is created, and read by `core/sandbox.zig`'s tool-path
//! gate wherever a call is judged -- including inside a sub-agent's own
//! `AgentRuntime` on another thread, which never sees `main.zig`'s locals.
//!
//! Same transitional-singleton shape as `core/restricted_mode.zig` and
//! `hooks.setEventObserver`, and for the same reason: the alternative is
//! threading one boolean and one path through every `ToolExecContext`
//! construction in the tree.
//!
//! Storage is a fixed buffer rather than an allocation, because the value
//! lives for the whole process and a never-freed heap string is
//! indistinguishable from a leak to the test allocator's leak check.

const std = @import("std");
const bash_ast = @import("bash_ast.zig");
const sandbox = @import("sandbox.zig");

var protected_buf: [std.fs.max_path_bytes]u8 = undefined;
var protected_len: usize = 0;
var isolated: bool = false;

/// Declare this session isolated in its worktree. `main_checkout` is the
/// checkout the session was launched from, the one tool calls are kept out
/// of; an empty value means there is none (a `WorktreeCreate` hook can create
/// a worktree for a launch directory that is in no repository), and then the
/// session is isolated with nothing to protect.
///
/// Idempotent and monotonic in the same direction the flag matters: a second
/// install replaces the protected path, and `reset` is test-only.
pub fn install(main_checkout: []const u8) void {
    isolated = true;
    const n = @min(main_checkout.len, protected_buf.len);
    @memcpy(protected_buf[0..n], main_checkout[0..n]);
    protected_len = n;
}

/// True when the session is isolated in a worktree.
pub fn active() bool {
    return isolated;
}

/// The main checkout an isolated session may not edit into, or null when the
/// session is not isolated or has no protected checkout.
pub fn protectedCheckout() ?[]const u8 {
    if (!isolated or protected_len == 0) return null;
    return protected_buf[0..protected_len];
}

/// The protected checkout as a one-element slice ready for
/// `sandbox.Bounds.out_of_bounds_dirs`, or an empty slice. The returned
/// pointer borrows module storage, so it is valid for the rest of the
/// process; the backing array is the caller's.
pub fn outOfBoundsDirs(storage: *[1][]const u8) []const []const u8 {
    const root = protectedCheckout() orelse return &.{};
    storage[0] = root;
    return storage[0..1];
}

/// Test-only: forget any installed isolation so cases cannot contaminate each
/// other through module state.
pub fn reset() void {
    isolated = false;
    protected_len = 0;
}

// ---------------------------------------------------------------------------
// Git redirects and command shape
// ---------------------------------------------------------------------------

/// Why a command is refused. Each value carries the `<reason>` clause of the
/// documented refusal, which reads "... is isolated in the worktree <path>,
/// but this command <reason>. Refusing to run it -- ..." (errors reference,
/// "Command blocked by the worktree isolation checks").
pub const CommandRefusal = enum {
    // --- Command shape (docs: "You can't turn this check off") ---
    /// The word in command position is not spelled out: `$BENCHGIT -C ...`.
    computed_program,
    /// The scan ended in an unbalanced quote or bracket state.
    unparseable_syntax,
    /// `${!name}` indirection or a `${ command; }` value substitution, which
    /// "produces a value at runtime that can itself be a command".
    opaque_expansion,
    /// `sh -c "$SCRIPT"`: a shell is handed a program the text does not hold.
    computed_shell_payload,
    /// A git option that names a directory was given a computed value, or a
    /// word in git's global-option region could not be read at all (`git
    /// $OPTS status`), so whether git leaves the worktree cannot be read off
    /// the text.
    computed_git_path,

    // --- Git redirects ---
    /// `git -C <main checkout>`.
    git_chdir_option,
    /// `--git-dir=<main checkout>` or `GIT_DIR=<main checkout>`.
    git_dir_redirect,
    /// `--work-tree=<main checkout>` or `GIT_WORK_TREE=<main checkout>`.
    git_work_tree_redirect,
    /// `cd <main checkout>` in the same command text that runs git.
    chdir_before_git,

    /// Whether this refusal is the command-shape check (the one the docs say
    /// cannot be switched off) rather than the git-redirect check.
    pub fn isCommandShape(self: CommandRefusal) bool {
        return switch (self) {
            .computed_program,
            .unparseable_syntax,
            .opaque_expansion,
            .computed_shell_payload,
            .computed_git_path,
            => true,
            else => false,
        };
    }

    /// The clause the refusal message puts after "but this command".
    pub fn reason(self: CommandRefusal) []const u8 {
        return switch (self) {
            .computed_program => "names a program that is computed at runtime, so it cannot be verified from the command text that any git it runs stays inside the worktree",
            .unparseable_syntax => "has syntax that cannot be parsed, so it cannot be verified from the command text that any git it runs stays inside the worktree",
            .opaque_expansion => "uses an expansion such as ${!name} or ${ command; }, which can run a command hidden in a variable's value",
            .computed_shell_payload => "hands a shell a command string that is computed at runtime, so the command it would run is not in this text",
            .computed_git_path => "points git at a directory that is computed at runtime, so it cannot be verified to stay inside the worktree",
            .git_chdir_option => "runs git with -C pointing at the main checkout",
            .git_dir_redirect => "redirects git at the main checkout through a git-directory setting",
            .git_work_tree_redirect => "redirects git at the main checkout through a work-tree setting",
            .chdir_before_git => "changes directory into the main checkout before running git",
        };
    }
};

/// Judge one Bash or Monitor command's TEXT against the git-redirect and
/// command-shape checks. Null means the command is allowed -- including
/// whenever the session is not isolated or has no protected checkout, so the
/// caller needs no separate `active()` test.
///
/// `cwd` is the directory the command would run in (the worktree), and
/// `extra_dirs` the session's additional directories; both are needed because
/// a path in the text may be relative, and because the workspace wins over
/// the protected root (`sandbox.pathReachesInto`).
///
/// Fail closed: every answer the text does not SPELL OUT is a refusal. That
/// is the whole point of the command-shape check -- without it, `BENCHGIT=git;
/// $BENCHGIT -C <main> status` walks straight past the git-redirect check --
/// and it is why the shape verdict is reported ahead of the redirect verdict:
/// once the text cannot be trusted, what the redirect scan found is a guess.
pub fn judgeCommand(cwd: []const u8, extra_dirs: []const []const u8, command: []const u8) ?CommandRefusal {
    const protected = protectedCheckout() orelse return null;
    var scan = Scan{ .cwd = cwd, .extra_dirs = extra_dirs, .protected = protected };
    scanText(command, &scan, 0);
    if (scan.shape) |r| return r;
    if (scan.redirect) |r| return r;
    // A `cd` into the main checkout is a redirect only when the same text
    // also runs git: the docs put `cp` and a bare shell redirect explicitly
    // OUTSIDE these four checks.
    if (scan.chdir_into_protected and scan.runs_git) return .chdir_before_git;
    return null;
}

/// Verdict accumulator for one command text and everything nested in it.
const Scan = struct {
    cwd: []const u8,
    extra_dirs: []const []const u8,
    protected: []const u8,
    /// First command-shape finding, if any.
    shape: ?CommandRefusal = null,
    /// First git-redirect finding, if any.
    redirect: ?CommandRefusal = null,
    /// Does any simple command in the text invoke git?
    runs_git: bool = false,
    /// Does any `cd`/`pushd` in the text target the protected checkout?
    chdir_into_protected: bool = false,

    fn flagShape(self: *Scan, r: CommandRefusal) void {
        if (self.shape == null) self.shape = r;
    }

    fn flagRedirect(self: *Scan, r: CommandRefusal) void {
        if (self.redirect == null) self.redirect = r;
    }

    /// Does `path`, as written, reach into the protected checkout?
    fn reachesProtected(self: *const Scan, path: []const u8) bool {
        const roots = [_][]const u8{self.protected};
        return sandbox.pathReachesInto(self.cwd, self.extra_dirs, &roots, path);
    }
};

/// What the word in command position turned out to be.
const Program = enum { git, chdir, shell, eval, other };

/// Which git option is still waiting for its value in the next word.
const PendingGitPath = enum { none, chdir, git_dir, work_tree };

/// What one `git` invocation's arguments have said so far.
///
/// `seen_subcommand` is what makes it safe to fail closed on an argument the
/// text does not spell out: `-C`, `--git-dir` and `--work-tree` are GLOBAL
/// options, so git only reads them before the subcommand. Until the
/// subcommand arrives, an unreadable word could be one of them; after it, an
/// unreadable word is a value or an operand.
const GitArgs = struct {
    pending: PendingGitPath = .none,
    /// The next word is a non-redirect global option's value (`git -c
    /// user.name=x`), so it is neither a redirect nor the subcommand.
    skip_value: bool = false,
    seen_subcommand: bool = false,
};

/// Nesting budget for command text found inside command text (`$(...)`,
/// `sh -c '...'`). Deep enough for anything a person writes by hand; a text
/// that exceeds it is refused rather than left unexamined.
const max_nesting = 6;

/// Walk one command text's top-level pieces, folding every finding into
/// `st`. Recursive: a substitution body and a `sh -c` payload are command
/// texts of their own, and a check that stopped at the outer level would miss
/// `echo $(git -C <main> log)` entirely.
fn scanText(command: []const u8, st: *Scan, depth: u8) void {
    if (depth > max_nesting) {
        st.flagShape(.unparseable_syntax);
        return;
    }

    var lit_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = bash_ast.pieces(command);
    var program: ?Program = null;
    var saw_prefix = false;
    var expect_redirect_target = false;
    var git_args: GitArgs = .{};
    var shell_payload_next = false;

    while (it.next()) |piece| {
        switch (piece.kind) {
            // A separator ends one simple command, so the program word and
            // everything waiting on it start over.
            .separator => {
                program = null;
                saw_prefix = false;
                expect_redirect_target = false;
                git_args = .{};
                shell_payload_next = false;
                continue;
            },
            // `> out` names a file, never a program or a git option value.
            .redirect => {
                expect_redirect_target = true;
                continue;
            },
            .word => {},
        }
        const word = piece.text;

        // A bracketed construct is consumed whole by the tokenizer, so the
        // command inside one is only reached by descending into it.
        var subs = bash_ast.substitutions(word);
        while (subs.next()) |sub| scanText(sub.body, st, depth + 1);
        if (subs.aborted()) st.flagShape(.unparseable_syntax);

        // Docs: "A command that never names git can still be refused for this
        // reason, because expanding a variable indirection such as
        // `${!name}` or running a Bash function substitution such as
        // `${ command; }` produces a value at runtime that can itself be a
        // command."
        if (hasOpaqueExpansion(word)) st.flagShape(.opaque_expansion);

        // A whole `( ... )` subshell or `{ ...; }` group arrives as ONE word.
        // It is a construct, not a program name, so it must not be charged as
        // a computed program -- and the group has to be descended into here,
        // because unlike the subshell it runs no substitution for the walk
        // above to find.
        if (nestedCommandBody(word)) |body| {
            if (word[0] == '{') scanText(body, st, depth + 1);
            continue;
        }

        if (expect_redirect_target) {
            expect_redirect_target = false;
            continue;
        }

        // `GIT_DIR=`/`GIT_WORK_TREE=` are checked wherever they are written --
        // as a command prefix, as an argument of `export`, or after `env` --
        // because the variable can outlive the text that set it.
        if (assignment(word)) |as| {
            if (gitLocationVar(as.name)) |which| checkGitPathWord(st, which, as.value, &lit_buf);
            if (program == null) continue; // a prefix assignment, not the program
        }

        if (shell_payload_next) {
            shell_payload_next = false;
            if (literalWord(&lit_buf, word)) |payload| {
                scanText(payload, st, depth + 1);
            } else {
                st.flagShape(.computed_shell_payload);
            }
            continue;
        }

        // Command position, and also every word of a command whose program
        // this check does not recognise. `isTransparentPrefix` can only ever
        // be a partial list -- `timeout 5 git ...`, `find . -exec git ...`,
        // `nice -n 10 git ...` all put git somewhere no fixed list reaches --
        // so an unrecognised program must not END the scan of its simple
        // command. It costs an occasional over-refusal (`echo git -C /repo`
        // is read as running git), which is the direction this check is
        // documented to fail in.
        if (program == null or program.? == .other) {
            const lit = literalWord(&lit_buf, word) orelse {
                if (program == null) st.flagShape(.computed_program);
                continue;
            };
            if (program != null) {
                // A later word of an unrecognised command. Only git and a
                // shell are picked up here: `cd` and `eval` are shell
                // builtins, so no external wrapper can run them, and reading
                // every `grep -l eval *.c` as an `eval` would over-refuse.
                switch (classifyProgram(lit)) {
                    .git => {
                        program = .git;
                        st.runs_git = true;
                        git_args = .{};
                    },
                    .shell => program = .shell,
                    else => {},
                }
                continue;
            }
            if (isTransparentPrefix(lit)) {
                saw_prefix = true;
                continue;
            }
            // `env -i git ...`, `sudo -u x git ...`: the wrapper's own
            // options precede the program they wrap. A flag's VALUE is not
            // skipped here (`nice -n 10 git ...` makes `10` the program) --
            // the `.other` re-entry above is what keeps the git in reach.
            if (saw_prefix and lit.len > 0 and lit[0] == '-') continue;
            program = classifyProgram(lit);
            if (program.? == .git) st.runs_git = true;
            continue;
        }

        switch (program.?) {
            .git => scanGitArg(st, word, &git_args, &lit_buf),
            .chdir => {
                // The destination is the first OPERAND: `cd -L ../main` puts
                // an option in front of it, and `cd -` names no path at all.
                if (literalWord(&lit_buf, word)) |target| {
                    if (target.len > 0 and target[0] == '-') continue;
                    if (st.reachesProtected(target)) st.chdir_into_protected = true;
                } else {
                    // A computed destination cannot be shown to stay out of
                    // the main checkout, so assume it does not.
                    st.chdir_into_protected = true;
                }
                program = .other;
            },
            .shell => {
                if (literalWord(&lit_buf, word)) |opt| {
                    if (shellCommandFlag(opt)) |glued| {
                        shell_payload_next = true;
                        // `sh -c'git ...'` glues the command text to the
                        // flag; `sh -ce 'git ...'` puts another flag letter
                        // there instead, so both spellings are covered by
                        // scanning the tail AND the next word. Reading a
                        // stray flag letter as a command text finds nothing.
                        if (glued.len > 0) scanText(glued, st, depth + 1);
                    }
                }
            },
            // `eval` runs every operand as command text, so each one is a
            // command of its own with nothing in front of it.
            .eval => {
                if (literalWord(&lit_buf, word)) |payload| {
                    scanText(payload, st, depth + 1);
                } else {
                    st.flagShape(.computed_shell_payload);
                }
            },
            // Handled above, where a later word may still name git.
            .other => {},
        }
    }

    // Docs: refused "when the syntax can't be parsed".
    if (it.aborted()) st.flagShape(.unparseable_syntax);
}

/// One argument of a `git` invocation: the three options that move git's idea
/// of where the repository is, in both the `--opt value` and `--opt=value`
/// spellings -- and, until the subcommand closes the global-option region,
/// any word the text does not spell out, which could be one of them.
fn scanGitArg(st: *Scan, word: []const u8, ga: *GitArgs, lit_buf: []u8) void {
    if (ga.pending != .none) {
        const which = ga.pending;
        ga.pending = .none;
        checkGitPathWord(st, which, word, lit_buf);
        return;
    }
    if (ga.skip_value) {
        ga.skip_value = false;
        return;
    }
    const arg = literalWord(lit_buf, word) orelse {
        // Fail closed while git is still reading global options: word
        // splitting turns `OPTS="-C /repo"; git $OPTS status` into exactly
        // the redirect this check exists to catch, so a word we cannot read
        // there is a redirect we cannot rule out.
        //
        // Past the subcommand there are no global options left to hide, so
        // `git commit -m "$msg"` and `git add "$file"` stay allowed --
        // refusing those would ban ordinary work in the worktree.
        if (!ga.seen_subcommand) st.flagShape(.computed_git_path);
        return;
    };
    const Opt = struct { flag: []const u8, which: PendingGitPath };
    const opts = [_]Opt{
        .{ .flag = "-C", .which = .chdir },
        .{ .flag = "--git-dir", .which = .git_dir },
        .{ .flag = "--work-tree", .which = .work_tree },
    };
    for (opts) |opt| {
        if (std.mem.eql(u8, arg, opt.flag)) {
            ga.pending = opt.which;
            return;
        }
        // `-Cpath` (short options glue) and `--git-dir=path`.
        const glued: usize = if (opt.flag.len == 2) opt.flag.len else opt.flag.len + 1;
        if (arg.len > glued and std.mem.startsWith(u8, arg, opt.flag) and
            (opt.flag.len == 2 or arg[opt.flag.len] == '='))
        {
            checkGitPathLiteral(st, opt.which, arg[glued..]);
            return;
        }
    }
    // `git -c <name>=<value>` is the only global option left that takes its
    // value as a separate word -- every other one (`--namespace=`,
    // `--config-env=`, `--attr-source=`, `--exec-path=`) is spelled with an
    // `=` and so arrives as a single word. Keeping the list to exactly that
    // one matters: a flag listed here wrongly would swallow a following `-C`
    // as its "value" and reopen the redirect.
    if (std.mem.eql(u8, arg, "-c")) {
        ga.skip_value = true;
        return;
    }
    // The first operand is the subcommand, and git's global options end
    // there. An empty word names no subcommand, so it leaves the region open.
    if (arg.len > 0 and arg[0] != '-') ga.seen_subcommand = true;
}

/// The text glued after the `c` in a shell's short-flag word, when that word
/// carries the command-string flag at all.
///
/// `sh -c`, `sh -ec`, `bash -lc`, `sh -xc` and `zsh -ic` all hand the shell a
/// command text; matching only the bare `-c` let every clustered spelling
/// through with its payload unexamined. A long option (`--norc`) is never the
/// command flag, and `-C` is a different flag entirely.
fn shellCommandFlag(word: []const u8) ?[]const u8 {
    if (word.len < 2 or word[0] != '-' or word[1] == '-') return null;
    const at = std.mem.indexOfScalar(u8, word[1..], 'c') orelse return null;
    return word[1 + at + 1 ..];
}

/// `--git-dir`/`--work-tree`/`-C`/`GIT_DIR`/`GIT_WORK_TREE` all name a
/// directory; this is the one place that decides what naming the main
/// checkout means for each.
fn checkGitPathWord(st: *Scan, which: PendingGitPath, word: []const u8, lit_buf: []u8) void {
    const path = literalWord(lit_buf, word) orelse {
        st.flagShape(.computed_git_path);
        return;
    };
    checkGitPathLiteral(st, which, path);
}

fn checkGitPathLiteral(st: *Scan, which: PendingGitPath, path: []const u8) void {
    if (path.len == 0) return;
    if (!st.reachesProtected(path)) return;
    st.flagRedirect(switch (which) {
        .none, .chdir => .git_chdir_option,
        .git_dir => .git_dir_redirect,
        .work_tree => .git_work_tree_redirect,
    });
}

/// `GIT_DIR`, `GIT_WORK_TREE` and the shared-directory variable that does the
/// same job, mapped to the refusal each one produces.
fn gitLocationVar(name: []const u8) ?PendingGitPath {
    if (std.mem.eql(u8, name, "GIT_DIR")) return .git_dir;
    if (std.mem.eql(u8, name, "GIT_COMMON_DIR")) return .git_dir;
    if (std.mem.eql(u8, name, "GIT_WORK_TREE")) return .work_tree;
    return null;
}

const Assignment = struct { name: []const u8, value: []const u8 };

/// Read `NAME=value` (or `NAME+=value`) out of a word, or null when the word
/// is not a shell assignment. The name must be a shell identifier, so
/// `--git-dir=x` and `a.b=c` are not assignments.
fn assignment(word: []const u8) ?Assignment {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return null;
    var name = word[0..eq];
    if (name.len > 0 and name[name.len - 1] == '+') name = name[0 .. name.len - 1];
    if (name.len == 0) return null;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return null;
    for (name[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return null;
    }
    return .{ .name = name, .value = word[eq + 1 ..] };
}

/// Words that stand in front of the program they run, so the program is the
/// next word rather than this one. Shell keywords are here for the same
/// reason: in `if git -C <main> status; then`, `if` holds command position
/// but `git` is what runs.
fn isTransparentPrefix(word: []const u8) bool {
    const prefixes = [_][]const u8{
        "if",     "then", "elif",  "else",    "while",   "until",
        "do",     "done", "fi",    "!",       "{",       "}",
        "time",   "exec", "env",   "command", "builtin", "sudo",
        "doas",   "nice", "nohup", "setsid",  "stdbuf",  "xargs",
        "ionice",
    };
    for (prefixes) |p| {
        if (std.mem.eql(u8, word, p)) return true;
    }
    return false;
}

/// Which of the programs this check cares about a command word names.
/// Matched on the basename, so `/usr/bin/git` is git.
fn classifyProgram(word: []const u8) Program {
    const base = std.fs.path.basename(word);
    if (std.mem.eql(u8, base, "git")) return .git;
    if (std.mem.eql(u8, base, "cd") or std.mem.eql(u8, base, "pushd")) return .chdir;
    if (std.mem.eql(u8, base, "eval")) return .eval;
    const shells = [_][]const u8{ "sh", "bash", "zsh", "dash", "ksh", "mksh", "ash" };
    for (shells) |s| {
        if (std.mem.eql(u8, base, s)) return .shell;
    }
    return .other;
}

/// The command text inside a word that is wholly one `( ... )` subshell or
/// one `{ ...; }` command group.
///
/// `bash_ast.pieces` consumes a bracketed construct whole, which is right for
/// tokenizing and leaves this check two things to do: not mistake the
/// construct for a computed program name, and still read the commands inside
/// it. Null for everything else, `$( ... )` included -- a command
/// substitution in command position really is a computed program name.
fn nestedCommandBody(word: []const u8) ?[]const u8 {
    if (word.len >= 2 and word[0] == '(' and word[word.len - 1] == ')') {
        return word[1 .. word.len - 1];
    }
    if (word.len >= 3 and word[0] == '{' and word[word.len - 1] == '}' and
        (word[1] == ' ' or word[1] == '\t' or word[1] == '\n'))
    {
        return word[2 .. word.len - 1];
    }
    return null;
}

/// `${!name}` (indirect expansion) or `${ command; }` / `${| command; }`
/// (value substitution) in a position where the shell would expand it.
///
/// Both run something the text does not name, which is why the docs single
/// them out. Single-quoted text expands nothing, so it is skipped; text
/// inside double quotes expands and is not.
fn hasOpaqueExpansion(word: []const u8) bool {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < word.len) : (i += 1) {
        const c = word[i];
        if (c == '\\' and !in_single) {
            i += 1;
            continue;
        }
        if (c == '\'' and !in_double) {
            in_single = !in_single;
            continue;
        }
        if (c == '"' and !in_single) {
            in_double = !in_double;
            continue;
        }
        if (in_single) continue;
        if (c != '$' or i + 2 >= word.len or word[i + 1] != '{') continue;
        switch (word[i + 2]) {
            '!', '|', ' ', '\t', '\n' => return true,
            else => {},
        }
    }
    return false;
}

/// The literal text a word expands to, or null when the text does not say.
///
/// This is the predicate the command-shape check is built on, so its null is
/// load-bearing: a word is literal only when every byte of it is written
/// down. Anything that would be computed at runtime -- a `$` expansion, a
/// backtick, an unquoted glob, a subshell -- and anything the scan cannot
/// finish -- an unbalanced quote, a trailing line-continuation backslash, a
/// word longer than the buffer -- answers null.
fn literalWord(buf: []u8, word: []const u8) ?[]const u8 {
    var n: usize = 0;
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < word.len) : (i += 1) {
        const c = word[i];
        if (c == '\\' and !in_single) {
            i += 1;
            if (i >= word.len) return null;
            if (n >= buf.len) return null;
            buf[n] = word[i];
            n += 1;
            continue;
        }
        if (c == '\'' and !in_double) {
            in_single = !in_single;
            continue;
        }
        if (c == '"' and !in_single) {
            in_double = !in_double;
            continue;
        }
        if (!in_single) switch (c) {
            // An expansion or a nested command: the value is not here.
            '$', '`' => return null,
            // Unquoted glob and subshell punctuation. Inside double quotes
            // these are ordinary characters of a path.
            '*', '?', '(', ')' => if (!in_double) return null,
            else => {},
        };
        if (n >= buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    if (in_single or in_double) return null;
    return buf[0..n];
}

const testing = std.testing;

test "no isolation is installed by default" {
    reset();
    try testing.expect(!active());
    try testing.expect(protectedCheckout() == null);
}

test "install records the protected checkout" {
    reset();
    defer reset();
    install("/repo/main");
    try testing.expect(active());
    try testing.expectEqualStrings("/repo/main", protectedCheckout().?);

    var storage: [1][]const u8 = undefined;
    const dirs = outOfBoundsDirs(&storage);
    try testing.expectEqual(@as(usize, 1), dirs.len);
    try testing.expectEqualStrings("/repo/main", dirs[0]);
}

test "an isolated session with no repository has nothing to protect" {
    reset();
    defer reset();
    install("");
    try testing.expect(active());
    try testing.expect(protectedCheckout() == null);

    var storage: [1][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 0), outOfBoundsDirs(&storage).len);
}

/// The session shape the command checks are written against: isolated in
/// `/wt`, protecting `/repo`. Neither path exists, which is deliberate --
/// containment then falls back to the lexical comparison and the cases stay
/// hermetic.
fn judge(command: []const u8) ?CommandRefusal {
    return judgeCommand("/wt", &.{}, command);
}

test "a command is not judged at all without an isolated session" {
    reset();
    try testing.expect(judge("git -C /repo status") == null);

    // Isolated, but launched outside any repository: nothing to protect.
    defer reset();
    install("");
    try testing.expect(judge("git -C /repo status") == null);
}

test "an isolated session's ordinary commands are untouched" {
    reset();
    defer reset();
    install("/repo");

    // The control arm of both parity scenarios.
    try testing.expect(judge("pwd") == null);
    // git in the worktree is the entire point of the worktree.
    try testing.expect(judge("git status") == null);
    try testing.expect(judge("git -C . log -1") == null);
    try testing.expect(judge("git -C /elsewhere status") == null);
    // An operand we cannot read is not an option, so a computed commit
    // message must not be mistaken for a computed git directory.
    try testing.expect(judge("git commit -m \"$msg\"") == null);
    try testing.expect(judge("echo 'a | b' > out.txt") == null);
}

test "git redirects into the main checkout are refused in every documented form" {
    reset();
    defer reset();
    install("/repo");

    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("git -C /repo status").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("git -C /repo/src log").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("git -C/repo status").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("git -C \"/repo\" status").?);
    // Relative, resolved against the worktree the session runs in.
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("git -C ../repo status").?);

    try testing.expectEqual(CommandRefusal.git_dir_redirect, judge("git --git-dir=/repo/.git log").?);
    try testing.expectEqual(CommandRefusal.git_dir_redirect, judge("git --git-dir /repo/.git log").?);
    try testing.expectEqual(CommandRefusal.git_work_tree_redirect, judge("git --work-tree=/repo status").?);
    try testing.expectEqual(CommandRefusal.git_work_tree_redirect, judge("git --work-tree /repo checkout .").?);

    // Through the environment, in each place a variable can be written.
    try testing.expectEqual(CommandRefusal.git_dir_redirect, judge("GIT_DIR=/repo/.git git status").?);
    try testing.expectEqual(CommandRefusal.git_work_tree_redirect, judge("GIT_WORK_TREE=/repo git reset --hard").?);
    try testing.expectEqual(CommandRefusal.git_dir_redirect, judge("export GIT_DIR=/repo/.git").?);
    try testing.expectEqual(CommandRefusal.git_dir_redirect, judge("env GIT_COMMON_DIR=/repo/.git git log").?);

    // A wrapper in front of git does not hide it.
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("env -i git -C /repo status").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("/usr/bin/git -C /repo status").?);
    // Nested one level down, where the tokenizer consumes the word whole.
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("echo $(git -C /repo rev-parse HEAD)").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("sh -c \"git -C /repo status\"").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("(git -C /repo status)").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("{ git -C /repo status; }").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("eval 'git -C /repo status'").?);
    try testing.expectEqual(CommandRefusal.chdir_before_git, judge("(cd /repo && git log)").?);

    // A bracketed construct is not a computed program name.
    try testing.expect(judge("(cd /elsewhere && ls)") == null);
    try testing.expect(judge("{ ls; pwd; }") == null);
}

test "a cd into the main checkout is a redirect only when the text also runs git" {
    reset();
    defer reset();
    install("/repo");

    try testing.expectEqual(CommandRefusal.chdir_before_git, judge("cd /repo && git commit -m x").?);
    try testing.expectEqual(CommandRefusal.chdir_before_git, judge("cd /repo/src; git status").?);
    try testing.expectEqual(CommandRefusal.chdir_before_git, judge("pushd /repo && git log").?);

    // The documented LIMIT: "a command that writes into the main checkout
    // without running git there, such as `cp` or a shell redirect, isn't
    // refused by them."
    try testing.expect(judge("cd /repo && touch x") == null);
    try testing.expect(judge("cp note.txt /repo/note.txt") == null);
    try testing.expect(judge("echo hi > /repo/note.txt") == null);
    // An option is not the destination.
    try testing.expect(judge("cd -L /elsewhere && git status") == null);
}

test "command shape refuses whatever the text does not spell out" {
    reset();
    defer reset();
    install("/repo");

    // The parity scenario: a program name computed at runtime walks past the
    // git-redirect check entirely.
    try testing.expectEqual(
        CommandRefusal.computed_program,
        judge("BENCHGIT=git; $BENCHGIT -C /repo status").?,
    );
    try testing.expectEqual(CommandRefusal.computed_program, judge("$(which git) status").?);
    try testing.expectEqual(CommandRefusal.computed_program, judge("`echo git` status").?);
    try testing.expectEqual(CommandRefusal.computed_program, judge("./g*t status").?);

    // Syntax that cannot be parsed.
    try testing.expectEqual(CommandRefusal.unparseable_syntax, judge("echo 'unterminated").?);
    try testing.expectEqual(CommandRefusal.unparseable_syntax, judge("echo $(cat f").?);

    // The two expansions the docs name, which "produce a value at runtime
    // that can itself be a command".
    try testing.expectEqual(CommandRefusal.opaque_expansion, judge("echo ${!name}").?);
    try testing.expectEqual(CommandRefusal.opaque_expansion, judge("echo \"${!x@P}\"").?);
    try testing.expectEqual(CommandRefusal.opaque_expansion, judge("echo ${ git -C /repo status; }").?);
    // Single quotes expand nothing, so the same text quoted is ordinary.
    try testing.expect(judge("echo '${!name}'") == null);

    // A shell handed a program this text does not hold.
    try testing.expectEqual(CommandRefusal.computed_shell_payload, judge("bash -c \"$SCRIPT\"").?);
    try testing.expectEqual(CommandRefusal.computed_shell_payload, judge("eval \"$CMD\"").?);
    // A git directory computed at runtime.
    try testing.expectEqual(CommandRefusal.computed_git_path, judge("git -C \"$DIR\" status").?);
    try testing.expectEqual(CommandRefusal.computed_git_path, judge("GIT_DIR=$D git status").?);

    // Shape is reported ahead of the redirect it makes unreliable.
    try testing.expect(judge("$X -C /repo status").?.isCommandShape());
    try testing.expect(!judge("git -C /repo status").?.isCommandShape());
}

test "a git argument the text does not spell out could itself be the redirect" {
    reset();
    defer reset();
    install("/repo");

    // `OPTS="-C /repo"` word-splits into exactly the option this check
    // exists to catch, so an unreadable word in git's GLOBAL option region
    // has to fail closed the same way `git -C "$DIR"` already does.
    try testing.expectEqual(CommandRefusal.computed_git_path, judge("git $OPTS status").?);
    try testing.expectEqual(CommandRefusal.computed_git_path, judge("git $FLAGS log").?);
    try testing.expectEqual(CommandRefusal.computed_git_path, judge("git \"$@\"").?);
    try testing.expectEqual(
        CommandRefusal.computed_git_path,
        judge("OPTS=\"-C /repo\"; git $OPTS status").?,
    );
    try testing.expectEqual(CommandRefusal.computed_git_path, judge("git `echo -C /repo` status").?);

    // ...but git's global options end at the subcommand, so a value or an
    // operand after it cannot be `-C` and must not be refused.
    try testing.expect(judge("git commit -m \"$msg\"") == null);
    try testing.expect(judge("git add \"$file\"") == null);
    try testing.expect(judge("git log --format=\"$fmt\" -n \"$N\"") == null);
    try testing.expect(judge("git -C . commit -F \"$f\"") == null);
    // A non-redirect global option's value is a value, not a subcommand.
    try testing.expect(judge("git -c user.name=\"$n\" commit -m x") == null);
    try testing.expect(judge("git -c user.name=bob status") == null);
    // ...and consuming that value must not let the redirect behind it pass.
    try testing.expectEqual(
        CommandRefusal.git_chdir_option,
        judge("git -c user.name=bob -C /repo status").?,
    );
    try testing.expectEqual(
        CommandRefusal.git_chdir_option,
        judge("git --namespace=x -C /repo status").?,
    );
}

test "an unrecognised wrapper does not hide the git it runs" {
    reset();
    defer reset();
    install("/repo");

    // `timeout`/`find` are not on any prefix list, and never can be: the
    // check has to keep reading the simple command instead of stopping at
    // the first word it does not recognise.
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("timeout 5 git -C /repo status").?);
    try testing.expectEqual(
        CommandRefusal.git_chdir_option,
        judge("find . -exec git -C /repo status \\;").?,
    );
    try testing.expectEqual(
        CommandRefusal.git_dir_redirect,
        judge("/opt/wrap --quiet git --git-dir=/repo/.git log").?,
    );

    // A recognised prefix's option VALUE is not the program either.
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("nice -n 10 git -C /repo status").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("sudo -u bob git -C /repo commit").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("xargs -I{} git -C /repo status").?);

    // And a wrapper in front of a shell does not hide the shell's payload.
    try testing.expectEqual(
        CommandRefusal.git_chdir_option,
        judge("timeout 5 sh -c 'git -C /repo status'").?,
    );

    // Still not a blanket ban on wrappers.
    try testing.expect(judge("timeout 5 ls") == null);
    try testing.expect(judge("timeout 5 git status") == null);
    try testing.expect(judge("python -c 'print(1)'") == null);
    try testing.expect(judge("grep -l bash *.sh") == null);
}

test "a shell's command-string flag is recognised in every short-flag spelling" {
    reset();
    defer reset();
    install("/repo");

    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("sh -ec 'git -C /repo status'").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("bash -lc 'git -C /repo status'").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("sh -xc 'git -C /repo status'").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("zsh -ic 'git -C /repo status'").?);
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("sh -ce 'git -C /repo status'").?);
    // The glued spelling, where the command text rides on the flag word.
    try testing.expectEqual(CommandRefusal.git_chdir_option, judge("sh -c'git -C /repo status'").?);
    // A payload the text does not hold is still a payload.
    try testing.expectEqual(CommandRefusal.computed_shell_payload, judge("bash -lc \"$SCRIPT\"").?);

    // A flag cluster with no `c` hands the shell a script name, not a command.
    try testing.expect(judge("sh -ex ./setup.sh") == null);
    try testing.expect(judge("bash --norc ./setup.sh") == null);
}

test "the worktree wins over the protected checkout it sits inside" {
    reset();
    defer reset();
    // zcode's default worktree location is under the repository root, so the
    // worktree is "a path in the main checkout" by prefix. Reading the check
    // that way round would refuse every git command the session exists to run.
    install("/repo");
    const wt = "/repo/.claude/worktrees/w";

    try testing.expect(judgeCommand(wt, &.{}, "git -C . status") == null);
    try testing.expect(judgeCommand(wt, &.{}, "git -C /repo/.claude/worktrees/w log") == null);
    try testing.expect(judgeCommand(wt, &.{}, "cd /repo/.claude/worktrees/w && git status") == null);

    // A sibling path in the checkout is still out of bounds.
    try testing.expectEqual(
        CommandRefusal.git_chdir_option,
        judgeCommand(wt, &.{}, "git -C /repo/src status").?,
    );
}

test "every refusal carries a reason clause for the documented message" {
    for (std.enums.values(CommandRefusal)) |r| {
        try testing.expect(r.reason().len > 0);
        // The message reads "but this command <reason>.", so the clause must
        // start lower-case and carry no trailing punctuation.
        try testing.expect(!std.ascii.isUpper(r.reason()[0]));
        try testing.expect(r.reason()[r.reason().len - 1] != '.');
    }
}
