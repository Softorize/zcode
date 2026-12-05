//! Critical-path removals: the bypass-immune floor in front of `rm` and
//! `rmdir`.
//!
//! Docs (permission-modes, "Critical paths"): "Critical paths are the
//! directories Claude Code protects from `rm` and `rmdir` commands, such as
//! the filesystem root, your home directory, and your working directory.
//! Claude Code checks these commands before they run, and no allow rule
//! approves one whose target it recognizes as a critical path." And: "An
//! allow rule or `PreToolUse` hook can't approve one even in the permission
//! modes that skip other prompts."
//!
//! That makes this a FLOOR, not a risk tier. `tools/bash_security.zig` prices
//! a command's danger so the approval layer can ask a bigger question about
//! it; a tier is advice any approval short-circuit may skip past. This module
//! answers a different question -- "is this one of the removals nothing in the
//! session may approve?" -- and its caller (`agent_tools.criticalPathRemovalGate`)
//! sits beside `pathSafetyGate`, above every short-circuit, and passes
//! `yolo_mode = false` to `approval.evaluate` on purpose.
//!
//! The floor is NARROW by design, and the narrowness is what makes it usable:
//! the removal of a directory INSIDE the working directory is ordinary work
//! and must still run. A blanket refusal of `rm` would be a different
//! product, and the docs are explicit that the check is about the TARGET.
//!
//! WHICH TARGETS COUNT. Straight from "Which paths are critical":
//!
//!   * the filesystem root;
//!   * top-level directories, "any direct child of the root, such as `/usr`,
//!     `/etc`, or `/data`";
//!   * the home directory;
//!   * "Windows drive roots and their top-level directories, such as `C:\`
//!     and `C:\Windows`. Spellings such as `\\?\C:\` and `\\localhost\C$`
//!     count as `C:\`";
//!   * "Your working directory and its parents";
//!   * "Your additional working directories and their parents, but only when
//!     the removal is a glob under one of them, such as `rm -rf <dir>/*`.
//!     `rm -rf <dir>` on the directory itself doesn't trigger this check".
//!
//! plus the table under "Other targets that count as critical paths" -- the
//! forms whose VALUE is not in the command text, where the check is on the
//! shape rather than on a resolved path: a glob or trailing slash under a
//! shell variable or an unbound positional, a variable followed by a common
//! top-level name, a variable the same command assigned from `$(pwd)`, a
//! recursive removal whose target is only command-substitution output, a
//! trailing substitution after a critical path, a target that is only
//! backslashes, a Windows volume-GUID path, and the `/*` forms whose reach
//! cannot be known before the command runs.
//!
//! and "Removals inside nested commands and inline scripts": a subshell, a
//! brace group, a command or process substitution, and a script passed to a
//! POSIX shell with `-c` are all descended into.
//!
//! WHAT IT DELIBERATELY DOES NOT FLAG, because the docs say so or because
//! over-refusing here turns a boundary into a ban:
//!
//!   * `rm -rf <cwd>/scratch` -- inside the working directory, not the
//!     working directory;
//!   * `rm -rf "${DIR:?}"/*` -- "A removal whose expansions are all guarded
//!     that way passes this check";
//!   * `sh -c 'rm -rf "$1"/*' _ {}` -- "A single-quoted script that binds
//!     `$1` to a real value ... isn't flagged";
//!   * a plain `rm -rf build/*` with no `cd` in front of it and no glob in a
//!     non-final component. The docs flag "SOME targets that end in `/*`",
//!     and the three examples they give are a glob in a non-final component
//!     (`logs/*/*`, `logs/*/`) and a `cd` earlier in the same command
//!     (`cd logs && rm -rf a/*`). `rm -rf build/*` appears elsewhere in the
//!     same page as a removal that prompts for a DIFFERENT reason, which is
//!     evidence it is not a critical-path removal.
//!
//! THE DOCUMENTED LIMIT, which is also this module's: "The check can miss
//! some commands, so it doesn't replace an operating-system control such as
//! sandboxing." A miss is a command with no special handling, not a command
//! that is secretly allowed -- so a miss here is survivable and an
//! over-refusal is not.
//!
//! This module is PURE: command text plus a `Context` in, an optional
//! `Finding` in. No IO, no allocation, no runtime singleton, no environment.
//! The three documented environment opt-outs arrive as `Context` booleans so
//! the caller is the only place that reads the launch environment.

const std = @import("std");
const bash_ast = @import("bash_ast.zig");
const comptime_str = @import("comptime_str.zig");

/// Why one removal counts. The payload of the documented refusal sentence.
pub const Kind = enum {
    /// A resolved target that is one of the critical paths.
    critical_path,
    /// A resolved target that is one of the listed mounted-drive shapes.
    mounted_drive,
    /// A glob or trailing slash directly under a shell variable.
    variable_glob,
    /// The same form under a positional parameter nothing in the command
    /// gives a value.
    positional_glob,
    /// A shell variable followed by one common top-level directory name.
    variable_top_level,
    /// A variable the same command assigns from a directory-printing
    /// substitution.
    assigned_substitution,
    /// A recursive removal whose target is only command-substitution output.
    substitution_target,
    /// A trailing command substitution after a critical path.
    trailing_substitution,
    /// A target that is only backslashes.
    backslash_target,
    /// A Windows path that names a volume by GUID instead of a drive letter.
    volume_guid_target,
    /// A `/*` or `/*/` target whose reach cannot be known beforehand.
    glob_target,
    /// A `-c` script that runs `rm` and could not be read.
    unchecked_inline_script,

    /// The documented reason line, without its `: <path>` suffix.
    pub fn reason(self: Kind) []const u8 {
        return switch (self) {
            .critical_path => "Dangerous rm operation on critical path",
            .mounted_drive => "Dangerous rm operation on mounted drive path",
            .variable_glob => "this removal becomes a removal from the filesystem root when the variable expands empty",
            .positional_glob => "this removal expands to a removal from the filesystem root, because nothing in the command gives the positional parameter a value",
            .variable_top_level => "this removal targets a top-level directory when the variable expands empty",
            .assigned_substitution => "this removal targets a variable the same command assigned from a directory-printing substitution, whose value can name the working directory or repository root",
            .substitution_target => "this recursive removal's target is only command-substitution output, so it cannot be checked before the command runs",
            .trailing_substitution => "this removal targets a critical path with a trailing command substitution, which leaves the critical path behind when it expands empty",
            .backslash_target => "this removal's target is only backslashes, which Git Bash reads as the current drive's root",
            .volume_guid_target => "this removal names a volume by GUID, so the target could be a critical path",
            .glob_target => "this removal's glob reach cannot be known before the command runs",
            .unchecked_inline_script => "This shell -c script runs rm and could not be checked",
        };
    }

    /// Does the refusal name a single resolved path worth printing?
    pub fn namesPath(self: Kind) bool {
        return self == .critical_path or self == .mounted_drive;
    }
};

/// One finding. `target` is the operand as written (a slice of the command
/// text handed to `judgeCommand`), and `resolved` is the absolute path the
/// two path kinds resolved it to -- a slice of the caller's scratch buffer,
/// so it is only valid while that buffer lives, which is why `judgeCommand`
/// takes it.
pub const Finding = struct {
    kind: Kind,
    target: []const u8,
    resolved: []const u8 = "",
};

/// What the session is, from the floor's point of view.
pub const Context = struct {
    /// The working directory. Absolute and already real-path'd by the caller;
    /// this module does no IO, so it cannot resolve a symlink itself.
    cwd: []const u8,
    /// `$HOME`, or null when the caller has none.
    home: ?[]const u8 = null,
    /// `/add-dir` roots. Only a GLOB under one of these (or under one of
    /// their parents) counts, per the docs.
    additional_dirs: []const []const u8 = &.{},
    /// `CLAUDE_CODE_DISABLE_SUBSTITUTION_RM_PROMPT=1`: "To turn off the check
    /// on a target that is only command substitution output".
    allow_substitution_target: bool = false,
    /// `CLAUDE_CODE_DISABLE_INLINE_SHELL_RM_PROMPT=1`: "To turn off the check
    /// on a critical path typed directly in a `-c` script, such as `~`".
    allow_inline_shell_path: bool = false,
    /// `CLAUDE_CODE_DISABLE_MOUNTED_DRIVE_RM_PROMPT=1`.
    allow_mounted_drive: bool = false,
};

/// Nesting budget for command text found inside command text. Same shape and
/// same reason as `worktree_isolation.max_nesting`, one level shallower
/// because every level here carries path buffers.
const max_nesting = 4;

/// Words buffered per simple command. A removal written by hand never comes
/// close; a longer one is judged on the words that fit, which is the
/// fail-closed direction (more operands seen, not fewer flags).
const max_words = 64;

/// Scratch for one unquoted word. Deliberately not `std.fs.max_path_bytes`:
/// this walk is recursive, every level holds two of these, and a path too
/// long to fit is a documented MISS rather than a wrong answer.
const max_word_bytes = 2048;

/// Common top-level directory names: `rm -rf "$TMPDIR/mnt"` removes `/mnt`
/// when the variable expands empty. The docs give "`mnt`, `tmp`, `usr`, or
/// `Users`" as examples of the shape; the rest are the other names a direct
/// child of the root ordinarily has.
const common_top_level = [_][]const u8{
    "bin",          "boot",    "dev",    "etc",     "home", "lib",  "lib32",
    "lib64",        "media",   "mnt",    "opt",     "proc", "root", "run",
    "sbin",         "srv",     "sys",    "tmp",     "usr",  "var",  "Users",
    "Applications", "Library", "System", "Volumes", "data", "snap",
};

/// Judge one Bash command text. Null means the check recognized no
/// critical-path removal in it -- which, per the docs, is "no special
/// handling", not an approval.
///
/// `scratch` holds the resolved path a `.critical_path` / `.mounted_drive`
/// finding reports, so the returned `Finding.resolved` borrows from it.
pub fn judgeCommand(ctx: Context, command: []const u8, scratch: []u8) ?Finding {
    var st = Scan{ .ctx = ctx, .scratch = scratch };
    scanText(command, &st, 0, false, false);
    return st.found;
}

/// Convenience wrapper for callers with no resolved path to print.
pub fn judge(ctx: Context, command: []const u8) ?Kind {
    var scratch: [max_word_bytes]u8 = undefined;
    const f = judgeCommand(ctx, command, &scratch) orelse return null;
    return f.kind;
}

const Scan = struct {
    ctx: Context,
    scratch: []u8,
    found: ?Finding = null,
    /// Variable names the text assigns from a directory-printing command
    /// substitution (`D=$(pwd)`). Forward-only: the assignment precedes the
    /// removal in every form the docs give.
    dir_vars: [16][]const u8 = undefined,
    dir_var_count: usize = 0,
    /// Did a `cd`/`pushd` run earlier in the same text? That is what turns a
    /// relative glob into a target whose reach the check cannot know
    /// (`cd logs && rm -rf a/*`).
    saw_chdir: bool = false,

    fn flag(self: *Scan, kind: Kind, target: []const u8, resolved: []const u8) void {
        if (self.found == null) self.found = .{ .kind = kind, .target = target, .resolved = resolved };
    }

    /// The first finding wins, and the walk STOPS there. Not just an
    /// optimisation: `Finding.resolved` borrows `scratch`, which the next
    /// `classifyPath` would overwrite -- so `rm -rf /etc /Volumes/USB` would
    /// report the first finding's kind with the second target's path bytes.
    fn done(self: *const Scan) bool {
        return self.found != null;
    }

    fn knowsDirVar(self: *const Scan, name: []const u8) bool {
        var i: usize = 0;
        while (i < self.dir_var_count) : (i += 1) {
            if (std.mem.eql(u8, self.dir_vars[i], name)) return true;
        }
        return false;
    }

    fn noteDirVar(self: *Scan, name: []const u8) void {
        if (self.dir_var_count >= self.dir_vars.len) return;
        if (self.knowsDirVar(name)) return;
        self.dir_vars[self.dir_var_count] = name;
        self.dir_var_count += 1;
    }
};

const Program = enum { removal, shell, eval, chdir, other };

/// Walk one command text, folding findings into `st`.
///
/// `in_inline_script` carries the one documented opt-out that depends on
/// WHERE the removal was written, and `positionals_bound` the one that
/// depends on how the inner shell was invoked.
fn scanText(command: []const u8, st: *Scan, depth: u8, in_inline_script: bool, positionals_bound: bool) void {
    if (depth > max_nesting or st.done()) return;

    var words: [max_words][]const u8 = undefined;
    var n: usize = 0;
    var expect_redirect_target = false;

    var it = bash_ast.pieces(command);
    while (it.next()) |piece| {
        if (st.done()) return;
        switch (piece.kind) {
            .separator => {
                judgeSimple(words[0..n], st, depth, in_inline_script, positionals_bound);
                n = 0;
                expect_redirect_target = false;
                continue;
            },
            .redirect => {
                expect_redirect_target = true;
                continue;
            },
            .word => {},
        }
        // A bracketed construct arrives whole, so the command inside one is
        // only reached by descending: `echo "$(rm -rf ~)"`, `(rm -rf ~)`.
        var subs = bash_ast.substitutions(piece.text);
        while (subs.next()) |sub| scanText(sub.body, st, depth + 1, in_inline_script, positionals_bound);

        // `{ rm -rf ~; }` runs no substitution for the walk above to find.
        if (braceGroupBody(piece.text)) |body| {
            scanText(body, st, depth + 1, in_inline_script, positionals_bound);
            continue;
        }

        if (expect_redirect_target) {
            expect_redirect_target = false;
            continue;
        }
        if (n < words.len) {
            words[n] = piece.text;
            n += 1;
        }
    }
    judgeSimple(words[0..n], st, depth, in_inline_script, positionals_bound);
}

/// Judge the words of ONE simple command.
fn judgeSimple(words: []const []const u8, st: *Scan, depth: u8, in_inline_script: bool, positionals_bound: bool) void {
    if (words.len == 0 or st.done()) return;

    var buf: [max_word_bytes]u8 = undefined;
    var i: usize = 0;
    var program: ?Program = null;

    // Leading assignments: `D=$(pwd) rm -rf "$D"` and `D=$(pwd); rm ...` are
    // the same finding, so the prefix form is recorded before anything else.
    while (i < words.len) : (i += 1) {
        const as = assignment(words[i]) orelse break;
        if (isDirectoryPrintingSubstitution(as.value)) st.noteDirVar(as.name);
    }
    if (i >= words.len) return;

    // Find the program. An unrecognised one does not end the scan: a wrapper
    // no fixed list reaches (`timeout 5 rm -rf ~`, `find . -exec rm -rf ~ \;`)
    // must still be looked through, which is the direction this check is
    // documented to fail in.
    var prog_idx: usize = i;
    while (prog_idx < words.len) : (prog_idx += 1) {
        const lit = unquote(&buf, words[prog_idx]) orelse continue;
        if (lit.expands or lit.globs) continue;
        const p = classifyProgram(basename(lit.text));
        if (p != .other) {
            program = p;
            break;
        }
    }
    const p = program orelse return;
    const rest = words[prog_idx + 1 ..];

    switch (p) {
        .chdir => st.saw_chdir = true,
        .eval => {
            // `eval` runs every operand as command text of its own. `buf` is
            // this frame's, and the recursive walk allocates its own, so the
            // unquoted payload can be handed straight down.
            for (rest) |w| {
                const lit = unquote(&buf, w) orelse continue;
                scanText(lit.text, st, depth + 1, in_inline_script, positionals_bound);
            }
        },
        .shell => judgeInlineShell(rest, st, depth),
        .removal => judgeRemoval(rest, st, in_inline_script, positionals_bound),
        .other => {},
    }
}

/// `sh -c '<script>'`: the script is command text of its own.
///
/// The `c` is located inside a SHORT option cluster rather than matched as a
/// `-c` prefix, so the three spellings a shell accepts are all covered: `-c
/// '<script>'`, `-c'<script>'` with the text glued on, and `-lc`/`-ce` with
/// another flag letter beside it. Both the glued tail AND the next word are
/// scanned, because reading a stray flag letter as command text finds
/// nothing while missing the real payload would be a hole.
///
/// Two shapes this got wrong before and now handles:
///   * a LONG option is skipped outright. No POSIX shell spells `-c` as a
///     long option, and `bash --norc -c 'rm -rf ~'` has a `c` inside
///     `--norc` that a naive search read as the flag -- after which the real
///     `-c` was never looked at.
///   * a word that is not an option does not END the scan, it is skipped:
///     `bash -o pipefail -c 'rm -rf ~'` puts a flag VALUE between the shell
///     and its script.
fn judgeInlineShell(rest: []const []const u8, st: *Scan, depth: u8) void {
    if (st.done()) return;
    var buf: [max_word_bytes]u8 = undefined;
    var k: usize = 0;
    while (k < rest.len) : (k += 1) {
        const lit = unquote(&buf, rest[k]) orelse continue;
        if (lit.text.len < 2 or lit.text[0] != '-' or lit.text[1] == '-') continue;
        const cpos = std.mem.indexOfScalar(u8, lit.text[1..], 'c') orelse continue;
        const glued = lit.text[1 + cpos + 1 ..];
        if (glued.len > 0) scanText(glued, st, depth + 1, true, false);

        if (k + 1 >= rest.len) return;
        const script_word = rest[k + 1];
        var sbuf: [max_word_bytes]u8 = undefined;
        const script = unquote(&sbuf, script_word) orelse {
            if (mentionsRemoval(script_word)) st.flag(.unchecked_inline_script, script_word, "");
            return;
        };
        // "When the script is double-quoted, the invoking shell expands its
        // variables before the inner shell receives the script", so a
        // positional in it is the OUTER shell's and nothing binds it. A
        // single-quoted script reaches the inner shell unexpanded, and the
        // operands after it are what bind `$1`.
        const bound = !script.expands and rest.len > k + 2;
        scanText(script.text, st, depth + 1, true, bound);
        return;
    }
}

/// Judge the operands of one `rm`/`rmdir`.
fn judgeRemoval(rest: []const []const u8, st: *Scan, in_inline_script: bool, positionals_bound: bool) void {
    if (st.done()) return;
    var buf: [max_word_bytes]u8 = undefined;
    var recursive = false;
    var end_of_options = false;

    // Flags first: an operand can precede its flag (`rm foo -rf`), so the
    // recursive bit has to be known before any operand is judged.
    for (rest) |w| {
        const lit = unquote(&buf, w) orelse continue;
        if (end_of_options) continue;
        if (std.mem.eql(u8, lit.text, "--")) {
            end_of_options = true;
            continue;
        }
        if (lit.text.len < 2 or lit.text[0] != '-') continue;
        if (std.mem.startsWith(u8, lit.text, "--")) {
            if (std.mem.eql(u8, lit.text, "--recursive")) recursive = true;
            continue;
        }
        for (lit.text[1..]) |c| {
            if (c == 'r' or c == 'R') recursive = true;
        }
    }

    end_of_options = false;
    for (rest) |w| {
        if (st.done()) return;
        const lit = unquote(&buf, w) orelse {
            // Unbalanced quoting in an operand: the value is unknowable, so
            // treat it as a recursive removal of an unknown target.
            if (recursive) st.flag(.substitution_target, w, "");
            continue;
        };
        if (!end_of_options) {
            if (std.mem.eql(u8, lit.text, "--")) {
                end_of_options = true;
                continue;
            }
            if (lit.text.len >= 2 and lit.text[0] == '-') continue;
        }
        if (lit.text.len == 0) continue;
        judgeTarget(st, w, lit, recursive, in_inline_script, positionals_bound);
    }
}

/// The whole "which targets count" table, for one operand.
fn judgeTarget(
    st: *Scan,
    word: []const u8,
    lit: Unquoted,
    recursive: bool,
    in_inline_script: bool,
    positionals_bound: bool,
) void {
    if (st.done()) return;
    const text = lit.text;

    // A target that is only backslashes. Checked on every platform, per the
    // docs: "Git Bash on Windows reads a lone backslash as the current
    // drive's root, so the check applies on every platform."
    if (text.len > 0 and std.mem.indexOfNone(u8, text, "\\") == null) {
        st.flag(.backslash_target, word, "");
        return;
    }

    // A Windows volume-GUID path says nothing about which drive it is on.
    if (hasVolumeGuid(text)) {
        st.flag(.volume_guid_target, word, "");
        return;
    }

    if (lit.expands) {
        // A trailing command substitution after a critical path: "Claude Code
        // checks the path that would remain if the substitution expanded
        // empty." Done before the other expansion rules so `rm -rf ~/$(cmd)`
        // is reported as what it is.
        if (trailingSubstitutionStem(text)) |stem| {
            if (stem.len > 0 and classifyPath(st, stem, recursive) != null) {
                st.flag(.trailing_substitution, word, "");
                return;
            }
        }
        // A target that is only command-substitution output, when the `rm` is
        // recursive.
        if (isOnlySubstitution(text)) {
            if (recursive and !st.ctx.allow_substitution_target) {
                st.flag(.substitution_target, word, "");
            }
            return;
        }
        if (judgeVariableForm(st, word, text, positionals_bound)) return;
        // An expansion this table does not recognize is a documented miss.
        return;
    }

    if (lit.globs) {
        // "Some targets that end in `/*` or `/*/`": a glob in a non-final
        // component, a trailing `/*/`, or a relative glob after a `cd`.
        if (globReachIsUnknown(text, st.saw_chdir)) {
            st.flag(.glob_target, word, "");
            return;
        }
        // `<dir>/*` under an additional working directory or one of its
        // parents: "but only when the removal is a glob under one of them".
        if (globUnderAdditionalDir(st, text)) {
            st.flag(.critical_path, word, "");
            return;
        }
        // Otherwise the glob's PARENT is what the removal reaches, so that is
        // what gets resolved: `rm -rf /*` is a removal of the root.
        const parent = globParent(text) orelse return;
        if (classifyPath(st, parent, true)) |hit| {
            // `rm -rf <cwd>/*`, `rm -rf ./*` and `rm -rf *` all resolve to
            // the working directory itself, and the docs put that case
            // OUTSIDE this floor: "Target with a `*`: `rm -rf build/*` gets a
            // prompt" is listed as a removal that prompts for a different
            // reason, and the working directory's own `/*` is the same shape.
            // The directory still exists afterwards; only the critical path
            // ABOVE it is this check's business.
            if (hit.kind == .critical_path and samePath(hit.resolved, st.ctx.cwd)) return;
            if (hit.kind == .critical_path and in_inline_script and st.ctx.allow_inline_shell_path) return;
            if (hit.kind == .mounted_drive and st.ctx.allow_mounted_drive) return;
            st.flag(hit.kind, word, hit.resolved);
        }
        return;
    }

    if (classifyPath(st, text, recursive)) |hit| {
        if (hit.kind == .critical_path and in_inline_script and st.ctx.allow_inline_shell_path) return;
        if (hit.kind == .mounted_drive and st.ctx.allow_mounted_drive) return;
        st.flag(hit.kind, word, hit.resolved);
    }
}

/// The variable-shaped rows of the table. True when a finding was recorded.
fn judgeVariableForm(st: *Scan, word: []const u8, text: []const u8, positionals_bound: bool) bool {
    const v = leadingExpansion(text) orelse return false;
    const tail = text[v.len..];

    // "A removal whose expansions are all guarded that way passes this
    // check": `${DIR:?}` stops the shell when the variable is unset or empty.
    if (v.guarded) return false;

    // A variable the same command assigned from `$(pwd)` and friends. The
    // value can name the working directory, so the whole target counts --
    // with or without a glob after it.
    if (!v.positional and st.knowsDirVar(v.name)) {
        st.flag(.assigned_substitution, word, "");
        return true;
    }

    // A glob or trailing slash DIRECTLY under the variable.
    const glob_or_slash = std.mem.eql(u8, tail, "/*") or std.mem.eql(u8, tail, "/*/") or
        std.mem.eql(u8, tail, "/") or std.mem.eql(u8, tail, "*") or
        (std.mem.startsWith(u8, tail, "/") and std.mem.indexOfScalar(u8, tail, '*') != null);
    if (glob_or_slash) {
        if (v.positional) {
            if (positionals_bound) return false;
            st.flag(.positional_glob, word, "");
            return true;
        }
        st.flag(.variable_glob, word, "");
        return true;
    }

    // A variable followed by one common top-level directory name.
    if (std.mem.startsWith(u8, tail, "/")) {
        const name = std.mem.trimEnd(u8, tail[1..], "/");
        if (name.len > 0 and std.mem.indexOfScalar(u8, name, '/') == null) {
            for (common_top_level) |top| {
                if (std.mem.eql(u8, name, top)) {
                    st.flag(.variable_top_level, word, "");
                    return true;
                }
            }
        }
    }
    return false;
}

const PathHit = struct { kind: Kind, resolved: []const u8 };

/// Resolve a literal target and say whether it is one of the critical or
/// mounted-drive paths.
fn classifyPath(st: *Scan, target: []const u8, recursive: bool) ?PathHit {
    // Windows drive roots and their top-level directories, and the two
    // spellings the docs say "count as `C:\`". Decided before POSIX
    // normalisation, which would read `C:\Windows` as one relative segment.
    if (windowsDriveTarget(target)) return .{ .kind = .critical_path, .resolved = "" };

    // `~` and `~/...`: the shell's own expansion, which the tokenizer leaves
    // in the word because it is not a `$` expansion. `~user` is deliberately
    // not expanded -- that is a different account's home, and this module has
    // no way to resolve one without IO.
    var tbuf: [max_word_bytes]u8 = undefined;
    const expanded = expandTilde(&tbuf, st.ctx.home, target) orelse target;

    const abs = normalize(st.scratch, st.ctx.cwd, expanded) orelse return null;
    const comps = componentCount(abs);

    // The filesystem root, and any direct child of it.
    if (comps == 0 or comps == 1) return .{ .kind = .critical_path, .resolved = abs };

    // The home directory.
    if (st.ctx.home) |home| {
        if (samePath(abs, home)) return .{ .kind = .critical_path, .resolved = abs };
    }

    // The working directory and its parents. `isAncestorOrSame` is one-way on
    // purpose: a path INSIDE the working directory is ordinary work.
    if (isAncestorOrSame(abs, st.ctx.cwd)) return .{ .kind = .critical_path, .resolved = abs };

    if (recursive and isMountedDrivePath(abs)) return .{ .kind = .mounted_drive, .resolved = abs };
    return null;
}

/// `<dir>/*` where `<dir>` is an additional working directory or one of its
/// parents. The docs scope this check to the glob form only.
fn globUnderAdditionalDir(st: *Scan, text: []const u8) bool {
    if (st.ctx.additional_dirs.len == 0) return false;
    const parent = globParent(text) orelse return false;
    var tbuf: [max_word_bytes]u8 = undefined;
    const expanded = expandTilde(&tbuf, st.ctx.home, parent) orelse parent;
    var pbuf: [max_word_bytes]u8 = undefined;
    const abs = normalize(&pbuf, st.ctx.cwd, expanded) orelse return false;
    for (st.ctx.additional_dirs) |dir| {
        if (isAncestorOrSame(abs, dir)) return true;
    }
    return false;
}

/// `~` / `~/rest` -> `<home>` / `<home>/rest`. Null when there is nothing to
/// expand, so the caller keeps the original slice.
fn expandTilde(buf: []u8, home: ?[]const u8, target: []const u8) ?[]const u8 {
    if (target.len == 0 or target[0] != '~') return null;
    if (target.len > 1 and target[1] != '/' and target[1] != '\\') return null;
    const h = home orelse return null;
    const rest = target[1..];
    if (h.len + rest.len > buf.len) return null;
    @memcpy(buf[0..h.len], h);
    @memcpy(buf[h.len .. h.len + rest.len], rest);
    return buf[0 .. h.len + rest.len];
}

/// The literal directory a `<path>/*` removal reaches, or null when the glob
/// is not a plain trailing one.
fn globParent(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "/");
    if (!std.mem.endsWith(u8, trimmed, "/*") and !std.mem.eql(u8, trimmed, "*")) return null;
    if (std.mem.eql(u8, trimmed, "*")) return ".";
    const stem = trimmed[0 .. trimmed.len - 2];
    return if (stem.len == 0) "/" else stem;
}

/// The `/*` forms whose reach cannot be known before the command runs.
fn globReachIsUnknown(text: []const u8, saw_chdir: bool) bool {
    const star = std.mem.indexOfScalar(u8, text, '*') orelse return false;
    // A glob in a NON-FINAL component: `logs/*/*`, and `logs/*/` once the
    // trailing separator is dropped.
    const trimmed = std.mem.trimEnd(u8, text, "/");
    if (std.mem.indexOfScalar(u8, trimmed, '*')) |s| {
        if (std.mem.indexOfScalarPos(u8, trimmed, s, '/') != null) return true;
    }
    // `rm -rf logs/*/` -- a trailing slash after the glob.
    if (star < text.len and std.mem.endsWith(u8, text, "/") and std.mem.endsWith(u8, trimmed, "*")) return true;
    // `cd logs && rm -rf a/*`: the glob is relative to a directory the
    // command changed into, so the target it resolves to is not in the text.
    if (saw_chdir and text[0] != '/') return true;
    return false;
}

/// `\\?\Volume{GUID}\...`
fn hasVolumeGuid(text: []const u8) bool {
    if (std.mem.indexOf(u8, text, "Volume{") == null) return false;
    return std.mem.indexOfScalar(u8, text, '}') != null;
}

/// Windows drive roots, their top-level directories, and the `\\?\C:\` /
/// `\\localhost\C$` spellings that "count as `C:\`".
fn windowsDriveTarget(target: []const u8) bool {
    var rest = target;
    if (std.mem.startsWith(u8, rest, "\\\\?\\") or std.mem.startsWith(u8, rest, "//?/")) {
        rest = rest[4..];
    } else if (std.mem.startsWith(u8, rest, "\\\\.\\") or std.mem.startsWith(u8, rest, "//./")) {
        rest = rest[4..];
    } else if (std.mem.startsWith(u8, rest, "\\\\") or std.mem.startsWith(u8, rest, "//")) {
        // `\\localhost\C$` / `\\127.0.0.1\C$`: a host, then an admin share,
        // which "counts as `C:\`" -- so the share itself and one directory
        // under it are the drive root and its top-level directories.
        var parts = std.mem.tokenizeAny(u8, rest, "/\\");
        _ = parts.next() orelse return false; // host
        const share = parts.next() orelse return false;
        if (share.len != 2 or !std.ascii.isAlphabetic(share[0]) or share[1] != '$') return false;
        if (parts.next() == null) return true;
        return parts.next() == null;
    }
    if (rest.len < 2) return false;
    if (!std.ascii.isAlphabetic(rest[0]) or rest[1] != ':') return false;
    // `C:`, `C:\`, `C:/` -> the drive root; `C:\Windows` -> a top-level
    // directory of it. `C:\Windows\System32` is neither.
    var parts = std.mem.tokenizeAny(u8, rest[2..], "/\\");
    if (parts.next() == null) return true;
    return parts.next() == null;
}

/// The listed mounted-drive path shapes, as component patterns.
fn isMountedDrivePath(abs: []const u8) bool {
    var comps: [8][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeScalar(u8, abs, '/');
    while (it.next()) |c| {
        if (count >= comps.len) return false;
        comps[count] = c;
        count += 1;
    }
    if (count == 0) return false;

    if (std.mem.eql(u8, comps[0], "Volumes")) return count == 2 or count == 3;
    if (std.mem.eql(u8, comps[0], "System") and count >= 2 and std.mem.eql(u8, comps[1], "Volumes")) {
        return count >= 2 and count <= 4;
    }
    if (std.mem.eql(u8, comps[0], "media")) return count >= 2 and count <= 4;
    if (std.mem.eql(u8, comps[0], "run") and count >= 2 and std.mem.eql(u8, comps[1], "media")) {
        return count >= 2 and count <= 5;
    }
    if (std.mem.eql(u8, comps[0], "mnt")) {
        if (count == 2) return true;
        // `/mnt/c/Users` under a one-letter mount such as WSL's `/mnt/c`.
        return count == 3 and comps[1].len == 1;
    }
    return false;
}

/// Does `value` come from a substitution that prints a directory?
fn isDirectoryPrintingSubstitution(value: []const u8) bool {
    var buf: [max_word_bytes]u8 = undefined;
    const lit = unquote(&buf, value) orelse return false;
    if (!lit.expands) return false;
    const inner = substitutionBody(lit.text) orelse return false;
    const trimmed = std.mem.trim(u8, inner, " \t");
    if (std.mem.eql(u8, trimmed, "pwd")) return true;
    if (std.mem.startsWith(u8, trimmed, "git rev-parse")) return true;
    if (std.mem.startsWith(u8, trimmed, "cd ") and std.mem.indexOf(u8, trimmed, "pwd") != null) return true;
    if (std.mem.startsWith(u8, trimmed, "dirname ")) return true;
    if (std.mem.startsWith(u8, trimmed, "readlink ")) return true;
    if (std.mem.startsWith(u8, trimmed, "realpath ")) return true;
    if (std.mem.startsWith(u8, trimmed, "mktemp")) return true;
    return false;
}

/// Is the whole text one command substitution, and nothing else?
fn isOnlySubstitution(text: []const u8) bool {
    return substitutionBody(text) != null;
}

/// The body of a `$( ... )` or `` ` ... ` `` that spans the WHOLE text.
fn substitutionBody(text: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, text, "$(") and std.mem.endsWith(u8, text, ")") and text.len >= 3) {
        const body = text[2 .. text.len - 1];
        // Reject `$(a)/$(b)`, where the span is not the whole text.
        if (std.mem.indexOfScalar(u8, body, ')') != null) return null;
        return body;
    }
    if (text.len >= 2 and text[0] == '`' and text[text.len - 1] == '`') {
        const body = text[1 .. text.len - 1];
        if (std.mem.indexOfScalar(u8, body, '`') != null) return null;
        return body;
    }
    return null;
}

/// `~/$(cmd)` -> `~/`. The stem a trailing command substitution leaves behind
/// when it expands empty.
fn trailingSubstitutionStem(text: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, text, ")")) {
        const open = std.mem.lastIndexOf(u8, text, "$(") orelse return null;
        if (open == 0) return null;
        return text[0..open];
    }
    if (text.len >= 2 and text[text.len - 1] == '`') {
        const open = std.mem.lastIndexOfScalar(u8, text[0 .. text.len - 1], '`') orelse return null;
        if (open == 0) return null;
        return text[0..open];
    }
    return null;
}

const Expansion = struct {
    /// Bytes of `text` the expansion occupies.
    len: usize,
    /// The variable name (`DIR`, `1`, `@`).
    name: []const u8,
    /// A positional parameter or `$@`/`$*`.
    positional: bool,
    /// `${DIR:?}` / `${DIR:?message}`: the shell errors out on unset-or-empty.
    guarded: bool,
};

/// The variable expansion at the START of `text`, if any.
fn leadingExpansion(text: []const u8) ?Expansion {
    if (text.len < 2 or text[0] != '$') return null;
    if (text[1] == '{') {
        const close = std.mem.indexOfScalar(u8, text, '}') orelse return null;
        const inner = text[2..close];
        if (inner.len == 0) return null;
        // `${!name}` is an indirection: the value names another variable.
        if (inner[0] == '!' or inner[0] == '#') return null;
        const op = std.mem.indexOfAny(u8, inner, ":-+=?#%/") orelse return .{
            .len = close + 1,
            .name = inner,
            .positional = isPositionalName(inner),
            .guarded = false,
        };
        const name = inner[0..op];
        const guarded = std.mem.startsWith(u8, inner[op..], ":?") or std.mem.startsWith(u8, inner[op..], "?");
        return .{
            .len = close + 1,
            .name = name,
            .positional = isPositionalName(name),
            .guarded = guarded,
        };
    }
    if (text[1] == '@' or text[1] == '*') {
        return .{ .len = 2, .name = text[1..2], .positional = true, .guarded = false };
    }
    var end: usize = 1;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
    if (end == 1) return null;
    const name = text[1..end];
    return .{ .len = end, .name = name, .positional = isPositionalName(name), .guarded = false };
}

fn isPositionalName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name.len == 1 and (name[0] == '@' or name[0] == '*')) return true;
    for (name) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

const Unquoted = struct {
    /// Quotes and escapes removed; expansions and globs KEPT, because the
    /// table rows are about their shape.
    text: []const u8,
    /// Did a `$` or backtick appear outside single quotes, so the shell
    /// expands it?
    expands: bool,
    /// Did an unquoted `*` or `?` appear?
    globs: bool,
};

/// Strip one word's quoting. Null on unbalanced quotes or on overflow, which
/// the callers treat as "the value is unknowable".
fn unquote(buf: []u8, word: []const u8) ?Unquoted {
    var n: usize = 0;
    var in_single = false;
    var in_double = false;
    var expands = false;
    var globs = false;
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
        if (!in_single) {
            if (c == '$' or c == '`') expands = true;
            if (!in_double and (c == '*' or c == '?')) globs = true;
        }
        if (n >= buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    if (in_single or in_double) return null;
    return .{ .text = buf[0..n], .expands = expands, .globs = globs };
}

const Assignment = struct { name: []const u8, value: []const u8 };

/// `NAME=value` as a command-prefix assignment.
fn assignment(word: []const u8) ?Assignment {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return null;
    if (eq == 0) return null;
    for (word[0..eq], 0..) |c, idx| {
        if (c == '_' or std.ascii.isAlphabetic(c)) continue;
        if (idx > 0 and std.ascii.isDigit(c)) continue;
        return null;
    }
    return .{ .name = word[0..eq], .value = word[eq + 1 ..] };
}

/// `{ ...; }` -- the one nested form that runs no substitution.
fn braceGroupBody(word: []const u8) ?[]const u8 {
    if (word.len < 2 or word[0] != '{' or word[word.len - 1] != '}') return null;
    return word[1 .. word.len - 1];
}

fn classifyProgram(name: []const u8) Program {
    if (std.mem.eql(u8, name, "rm") or std.mem.eql(u8, name, "rmdir")) return .removal;
    if (std.mem.eql(u8, name, "sh") or std.mem.eql(u8, name, "bash") or
        std.mem.eql(u8, name, "zsh") or std.mem.eql(u8, name, "dash") or
        std.mem.eql(u8, name, "ksh") or std.mem.eql(u8, name, "ash") or
        std.mem.eql(u8, name, "busybox")) return .shell;
    if (std.mem.eql(u8, name, "eval")) return .eval;
    if (std.mem.eql(u8, name, "cd") or std.mem.eql(u8, name, "pushd")) return .chdir;
    return .other;
}

/// Does the text name a removal at all? Used only to decide whether an
/// unreadable `-c` payload is worth reporting.
fn mentionsRemoval(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "rm") != null;
}

fn basename(path: []const u8) []const u8 {
    var out = path;
    if (std.mem.lastIndexOfAny(u8, out, "/\\")) |idx| out = out[idx + 1 ..];
    return out;
}

/// Resolve `target` against `cwd` into `buf`, folding `.`/`..`, collapsing
/// repeated separators and dropping any trailing one. Splits on BOTH
/// separators, the way `core/path_safety.zig` does, so a Windows-style
/// separator cannot hide a component.
fn normalize(buf: []u8, cwd: []const u8, target: []const u8) ?[]const u8 {
    var n: usize = 0;
    // Component start offsets, so `..` can pop.
    var starts: [64]usize = undefined;
    var depth: usize = 0;

    const absolute = target.len > 0 and (target[0] == '/' or target[0] == '\\');
    const pass = [_][]const u8{ if (absolute) "" else cwd, target };

    for (pass) |part| {
        var it = std.mem.tokenizeAny(u8, part, "/\\");
        while (it.next()) |comp| {
            if (std.mem.eql(u8, comp, ".")) continue;
            if (std.mem.eql(u8, comp, "..")) {
                if (depth > 0) {
                    depth -= 1;
                    n = starts[depth];
                }
                continue;
            }
            if (depth >= starts.len) return null;
            if (n + 1 + comp.len > buf.len) return null;
            starts[depth] = n;
            depth += 1;
            buf[n] = '/';
            n += 1;
            @memcpy(buf[n .. n + comp.len], comp);
            n += comp.len;
        }
    }
    if (n == 0) {
        if (buf.len < 1) return null;
        buf[0] = '/';
        return buf[0..1];
    }
    return buf[0..n];
}

fn componentCount(abs: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.tokenizeScalar(u8, abs, '/');
    while (it.next()) |_| count += 1;
    return count;
}

/// Are the two paths the same directory, ignoring a trailing separator?
fn samePath(a: []const u8, b: []const u8) bool {
    const ta = std.mem.trimEnd(u8, a, "/\\");
    const tb = std.mem.trimEnd(u8, b, "/\\");
    if (ta.len == 0 and tb.len == 0) return true;
    return std.mem.eql(u8, ta, tb);
}

/// Is `candidate` `inner` itself, or one of its ancestors? One-way: a path
/// BELOW `inner` is not a hit.
fn isAncestorOrSame(candidate: []const u8, inner: []const u8) bool {
    const c = std.mem.trimEnd(u8, candidate, "/\\");
    const i = std.mem.trimEnd(u8, inner, "/\\");
    if (c.len == 0) return true; // the root is everyone's ancestor
    if (std.mem.eql(u8, c, i)) return true;
    return i.len > c.len and std.mem.startsWith(u8, i, c) and (i[c.len] == '/' or i[c.len] == '\\');
}

// ---------------------------------------------------------------------------

const testing = std.testing;

const test_ctx = Context{
    .cwd = "/home/u/proj",
    .home = "/home/u",
};

fn kindOf(command: []const u8) ?Kind {
    return judge(test_ctx, command);
}

test "the working directory itself is a critical path" {
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /home/u/proj").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /home/u/proj/").?);
}

test "a directory inside the working directory is ordinary work" {
    try testing.expect(kindOf("rm -rf /home/u/proj/scratch") == null);
    try testing.expect(kindOf("rm -rf scratch") == null);
    try testing.expect(kindOf("rm -rf ./build/out") == null);
}

test "the parents of the working directory are critical paths" {
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /home/u").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /home").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /home/u/proj/..").?);
}

test "the home directory and its tilde spelling are critical paths" {
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /home/u").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf ~").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf ~/").?);
    try testing.expect(kindOf("rm -rf ~/proj/scratch") == null);
}

test "a session with no home still judges the other rows" {
    const ctx = Context{ .cwd = "/home/u/proj", .home = null };
    try testing.expect(judge(ctx, "rm -rf ~") == null);
    try testing.expectEqual(Kind.critical_path, judge(ctx, "rm -rf /home/u/proj").?);
}

test "top-level directories are critical paths" {
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /usr").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /etc").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /data").?);
    try testing.expect(kindOf("rm -rf /usr/local/share/xyz") == null);
}

test "rmdir is checked like rm" {
    try testing.expectEqual(Kind.critical_path, kindOf("rmdir /home/u/proj").?);
}

test "a non-recursive rm of a critical path still counts" {
    try testing.expectEqual(Kind.critical_path, kindOf("rm /etc").?);
}

test "a glob or trailing slash under a variable counts" {
    try testing.expectEqual(Kind.variable_glob, kindOf("rm -rf \"$DIR\"/*").?);
    try testing.expectEqual(Kind.variable_glob, kindOf("rm -rf $DIR/").?);
    try testing.expectEqual(Kind.variable_glob, kindOf("rm -rf \"${DIR}\"/*").?);
}

test "a guarded expansion passes the check" {
    try testing.expect(kindOf("rm -rf \"${DIR:?}\"/*") == null);
    try testing.expect(kindOf("rm -rf \"${DIR:?set DIR}\"/*") == null);
}

test "an unbound positional glob counts and a bound one does not" {
    try testing.expectEqual(Kind.positional_glob, kindOf("rm -rf \"$1\"/*").?);
    try testing.expect(kindOf("sh -c 'rm -rf \"$1\"/*' _ /tmp/x") == null);
    try testing.expectEqual(
        Kind.positional_glob,
        kindOf("sh -c \"rm -rf \\\"$1\\\"/*\" _ /tmp/x").?,
    );
}

test "a variable followed by a common top-level name counts" {
    try testing.expectEqual(Kind.variable_top_level, kindOf("rm -rf \"$TMPDIR/mnt\"").?);
    try testing.expectEqual(Kind.variable_top_level, kindOf("rm -rf \"$BASE/usr\"").?);
    try testing.expect(kindOf("rm -rf \"$BASE/myproject\"") == null);
}

test "a variable assigned from a directory-printing substitution counts" {
    try testing.expectEqual(Kind.assigned_substitution, kindOf("D=$(pwd); rm -rf \"$D\"").?);
    try testing.expectEqual(
        Kind.assigned_substitution,
        kindOf("R=$(git rev-parse --show-toplevel) && rm -rf \"$R\"").?,
    );
    try testing.expect(kindOf("D=/home/u/proj/build; rm -rf \"$D\"") == null);
}

test "a target that is only command substitution output counts when recursive" {
    try testing.expectEqual(Kind.substitution_target, kindOf("rm -rf \"$(pwd)\"").?);
    try testing.expectEqual(Kind.substitution_target, kindOf("rm -rf `find . -name x`").?);
    // Not recursive: the docs scope this row to a recursive removal.
    try testing.expect(kindOf("rm \"$(pwd)/f\"") == null);
}

test "the substitution opt-out turns that one row off" {
    var ctx = test_ctx;
    ctx.allow_substitution_target = true;
    try testing.expect(judge(ctx, "rm -rf \"$(pwd)\"") == null);
    // ... and leaves the others alone.
    try testing.expectEqual(Kind.critical_path, judge(ctx, "rm -rf /home/u").?);
}

test "a trailing command substitution after a critical path counts" {
    try testing.expectEqual(Kind.trailing_substitution, kindOf("rm -rf ~/$(cmd)").?);
    try testing.expectEqual(Kind.trailing_substitution, kindOf("rm -rf /home/u/$(cmd)").?);
    try testing.expect(kindOf("rm -rf /home/u/proj/build/$(cmd)") == null);
}

test "a target that is only backslashes counts" {
    try testing.expectEqual(Kind.backslash_target, kindOf("rm -rf \"\\\\\"").?);
}

test "a volume GUID path counts" {
    try testing.expectEqual(
        Kind.volume_guid_target,
        kindOf("rm -rf '\\\\?\\Volume{1234}\\work\\build'").?,
    );
}

test "windows drive roots and their top-level directories count" {
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf 'C:\\'").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf 'C:\\Windows'").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf '\\\\localhost\\C$'").?);
    try testing.expect(kindOf("rm -rf 'C:\\work\\build\\out'") == null);
}

test "a glob in a non-final component counts, a plain trailing glob does not" {
    try testing.expectEqual(Kind.glob_target, kindOf("rm -rf logs/*/*").?);
    try testing.expectEqual(Kind.glob_target, kindOf("rm -rf logs/*/").?);
    try testing.expectEqual(Kind.glob_target, kindOf("cd logs && rm -rf a/*").?);
    try testing.expect(kindOf("rm -rf build/*") == null);
}

test "a glob whose parent is a critical path counts" {
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /*").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /home/u/*").?);
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /home/*").?);
}

test "a glob over the working directory's own contents is not this floor's" {
    // The directory survives, so the docs route this through the ordinary
    // "target with a `*`" prompt rather than the critical-path floor.
    try testing.expect(kindOf("rm -rf /home/u/proj/*") == null);
    try testing.expect(kindOf("rm -rf ./*") == null);
    try testing.expect(kindOf("rm -rf *") == null);
}

test "an additional working directory only counts under a glob" {
    const dirs = [_][]const u8{"/srv/shared/data"};
    var ctx = test_ctx;
    ctx.additional_dirs = &dirs;
    try testing.expectEqual(Kind.critical_path, judge(ctx, "rm -rf /srv/shared/data/*").?);
    try testing.expectEqual(Kind.critical_path, judge(ctx, "rm -rf /srv/shared/*").?);
    // "`rm -rf <dir>` on the directory itself doesn't trigger this check."
    try testing.expect(judge(ctx, "rm -rf /srv/shared/data") == null);
    try testing.expect(judge(ctx, "rm -rf /srv/shared/data/cache") == null);
}

test "mounted drive paths count for a recursive removal" {
    try testing.expectEqual(Kind.mounted_drive, kindOf("rm -rf /Volumes/USB").?);
    try testing.expectEqual(Kind.mounted_drive, kindOf("rm -rf /Volumes/USB/build").?);
    try testing.expectEqual(Kind.mounted_drive, kindOf("rm -rf /mnt/c/Users").?);
    try testing.expectEqual(Kind.mounted_drive, kindOf("rm -rf /run/media/alex/USB/build").?);
    // `/Volumes` and `/mnt` themselves are top-level, so the critical-path
    // reason wins -- which is what the docs say happens.
    try testing.expectEqual(Kind.critical_path, kindOf("rm -rf /mnt").?);
    try testing.expect(kindOf("rm -rf /Volumes/USB/build/out/deep") == null);
}

test "the mounted drive opt-out turns that one row off" {
    var ctx = test_ctx;
    ctx.allow_mounted_drive = true;
    try testing.expect(judge(ctx, "rm -rf /Volumes/USB/build") == null);
    try testing.expectEqual(Kind.critical_path, judge(ctx, "rm -rf /etc").?);
}

test "removals nested in subshells, groups and substitutions are found" {
    try testing.expectEqual(Kind.critical_path, kindOf("(rm -rf /home/u)").?);
    try testing.expectEqual(Kind.critical_path, kindOf("echo \"$(rm -rf /home/u)\"").?);
    try testing.expectEqual(Kind.critical_path, kindOf("{ rm -rf /home/u; }").?);
    try testing.expectEqual(Kind.critical_path, kindOf("ls && rm -rf /etc").?);
    try testing.expectEqual(Kind.critical_path, kindOf("true | rm -rf /etc").?);
}

test "an inline shell script is command text of its own" {
    try testing.expectEqual(Kind.critical_path, kindOf("bash -c 'rm -rf /home/u'").?);
    try testing.expectEqual(Kind.critical_path, kindOf("sh -c \"rm -rf /etc\"").?);
    try testing.expect(kindOf("bash -c 'rm -rf build'") == null);
}

test "the -c script is found past a long option, a flag value and a glued spelling" {
    // `--norc` carries a `c` that a naive search read as the flag, after
    // which the real `-c` was never looked at.
    try testing.expectEqual(Kind.critical_path, kindOf("bash --norc -c 'rm -rf /etc'").?);
    try testing.expectEqual(Kind.critical_path, kindOf("bash --noprofile --norc -c 'rm -rf /etc'").?);
    // A flag VALUE between the shell and its script.
    try testing.expectEqual(Kind.critical_path, kindOf("bash -o pipefail -c 'rm -rf /etc'").?);
    // Another flag letter in the same cluster, and the glued spelling.
    try testing.expectEqual(Kind.critical_path, kindOf("sh -ce 'rm -rf /etc'").?);
    try testing.expectEqual(Kind.critical_path, kindOf("sh -lc 'rm -rf /etc'").?);
    try testing.expectEqual(Kind.critical_path, kindOf("sh -c'rm -rf /etc'").?);
}

test "the inline shell opt-out only covers a path typed in the script" {
    var ctx = test_ctx;
    ctx.allow_inline_shell_path = true;
    try testing.expect(judge(ctx, "bash -c 'rm -rf /home/u'") == null);
    // Not the shape rows, and not a removal written outside a `-c` script.
    try testing.expectEqual(Kind.critical_path, judge(ctx, "rm -rf /home/u").?);
    try testing.expectEqual(Kind.variable_glob, judge(ctx, "bash -c 'rm -rf \"$D\"/*'").?);
}

test "a wrapper the list does not know is looked through" {
    try testing.expectEqual(Kind.critical_path, kindOf("timeout 5 rm -rf /etc").?);
    try testing.expectEqual(Kind.critical_path, kindOf("sudo rm -rf /etc").?);
    try testing.expectEqual(Kind.critical_path, kindOf("env -i rm -rf /etc").?);
}

test "ordinary commands produce no finding" {
    try testing.expect(kindOf("ls -la") == null);
    try testing.expect(kindOf("git status") == null);
    try testing.expect(kindOf("npm ci && npm test") == null);
    try testing.expect(kindOf("find . -name '*.tmp' -delete") == null);
    try testing.expect(kindOf("echo 'rm -rf /' > note.txt") == null);
    try testing.expect(kindOf("rm -f /home/u/proj/zig-out/bin/zcode") == null);
    try testing.expect(kindOf("rm -rf zig-cache zig-out") == null);
}

test "a redirect target is not read as a removal operand" {
    try testing.expect(kindOf("rm -rf build > /etc") == null);
}

test "an empty or whitespace command is no finding" {
    try testing.expect(kindOf("") == null);
    try testing.expect(kindOf("   ") == null);
    try testing.expect(kindOf(";;") == null);
}

test "normalize folds dot and dotdot and both separators" {
    var buf: [max_word_bytes]u8 = undefined;
    try testing.expectEqualStrings("/a/b", normalize(&buf, "/a", "b").?);
    try testing.expectEqualStrings("/a", normalize(&buf, "/a/b", "..").?);
    try testing.expectEqualStrings("/", normalize(&buf, "/a/b", "../../..").?);
    try testing.expectEqualStrings("/x/y", normalize(&buf, "/cwd", "/x//./y/").?);
    try testing.expectEqualStrings("/x/y", normalize(&buf, "/cwd", "\\x\\y").?);
}

test "isAncestorOrSame is one-way" {
    try testing.expect(isAncestorOrSame("/a", "/a/b"));
    try testing.expect(isAncestorOrSame("/a/b", "/a/b"));
    try testing.expect(!isAncestorOrSame("/a/b/c", "/a/b"));
    try testing.expect(!isAncestorOrSame("/a/bb", "/a/b"));
}

test "the first finding wins and its resolved path is not clobbered by a later target" {
    // `Finding.resolved` borrows the caller's scratch buffer, so a second
    // `classifyPath` on the same walk would rewrite the bytes the finding
    // already points at: this used to report `critical_path` with "/Vol".
    var scratch: [max_word_bytes]u8 = undefined;
    const f = judgeCommand(test_ctx, "rm -rf /etc /Volumes/USB", &scratch).?;
    try testing.expectEqual(Kind.critical_path, f.kind);
    try testing.expectEqualStrings("/etc", f.resolved);
    try testing.expectEqualStrings("/etc", f.target);
}

test "the resolved path rides along on a path finding" {
    var scratch: [max_word_bytes]u8 = undefined;
    const f = judgeCommand(test_ctx, "rm -rf /home/u/proj/../..", &scratch).?;
    try testing.expectEqual(Kind.critical_path, f.kind);
    try testing.expectEqualStrings("/home", f.resolved);
    try testing.expectEqualStrings("/home/u/proj/../..", f.target);
}

test "an over-long command is a documented miss, not an approval" {
    // `bash_ast.pieces` yields nothing past its length cap, which means no
    // finding here. The command does not then RUN unexamined:
    // `bash_security`'s parse-abort arm already refuses a command this
    // scanner could not read. Pinned so a change in either place is a
    // deliberate one.
    const long = comptime_str.repeat("rm -rf /etc ", 4000);
    try testing.expect(kindOf(long) == null);
}
