//! Which files a bash command would read or write, BY NAME.
//!
//! The documented reason this exists (permissions, "What `Read` and `Edit`
//! rules cover"): "Read and Edit deny rules apply to Claude's built-in file
//! tools. In a Bash command Claude Code can analyze, they also apply to
//! redirection targets and file commands it recognizes, such as `cat`,
//! `head`, `tail`, `sed`, and `tee`." A permission gate that matches only
//! `Bash(...)` rules against the command TEXT cannot do that, because the
//! thing to check is a path, not a command.
//!
//! So this module answers the path half. `bash_ast` already locates the
//! structure -- redirections, separators, quote spans -- and its
//! `PieceIterator` hands over the words around them; this walks those pieces
//! and reports one `Operand` per file the command names:
//!
//!   * a redirect target: `> f`, `>> f`, `2> f`, `&> f`, `>| f` (write) and
//!     `< f` (read);
//!   * every destination of a `tee`, including on the right of a pipe
//!     (`make | tee build.log`), which is the position the docs call out and
//!     the one a check on the command text alone cannot see;
//!   * the file operands of a recognised file command (`cat`, `head`,
//!     `tail`, `sed`, ... -- `FileCommand` lists them and says why each
//!     spelling's operands mean what they mean).
//!
//! FAIL-CLOSED is the whole contract. An operand whose path the shell will
//! only know at run time -- an expansion (`$f`, `` `f` ``), a glob, a leading
//! `~`, a relative path after a `cd` in the same command -- is reported with
//! `path == null` and a `reason`, so the caller ESCALATES it instead of
//! letting it through unchecked. Documented for the redirect case
//! (permissions, "Redirections"): "A target that starts with `~` or contains
//! a glob character needs your approval", "A target that contains a glob
//! pattern, or a relative path that follows a `cd` in the same command, needs
//! your approval even when an allow rule covers it."
//!
//! What it deliberately does NOT claim to cover, because the docs say so in
//! as many words: "In Bash, some commands can still read or change a denied
//! file. For example: a command that reads files without naming them, such as
//! `grep -r pattern .` run from the directory that holds the file; a
//! subprocess that reads or writes files indirectly, like a Python or Node
//! script that opens files itself." A command inside `sh -c '...'` is quoted
//! away from this analysis for the same reason a `Bash` rule does not match
//! it. Those are the sandbox's job, not a text analysis'.
//!
//! Pure module: `std` + an allocator + `bash_ast`. No IO, no filesystem, no
//! rule store -- resolving a path against the working directory and matching
//! it against the permission rules both belong to the caller
//! (`bash_segment_permission`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const bash_ast = @import("bash_ast.zig");

/// Which half of the file rules an operand is checked against. Documented:
/// an output redirect and a `tee` destination go to "your `Edit` allow and
/// deny rules", an input redirect to "your `Read` allow and deny rules".
pub const Access = enum { read, write };

/// Where in the command an operand was written. The permission layer needs
/// it because the documented escalation rules differ: a REDIRECT target that
/// cannot be resolved needs approval ("A target that starts with `~` or
/// contains a glob character needs your approval"), while a read command's
/// unresolved operand explicitly does not -- "Commands such as `ls *.ts` and
/// `head src/*.py` run without a prompt despite the unquoted glob".
pub const Origin = enum {
    /// A redirection target (`> f`, `< f`, `2> f`, `&> f`, `>& f`).
    redirect,
    /// An operand of a recognised file command (`cat f`, `tee f`, `sed -i f`).
    command_operand,
};

/// One file a command names.
pub const Operand = struct {
    access: Access,
    origin: Origin,
    /// The operand's path with quoting and escapes removed, exactly as the
    /// command spells it -- still RELATIVE when the command wrote it
    /// relative, because only the caller knows the working directory it
    /// resolves against. Null when the path cannot be determined before the
    /// command runs; `reason` then says why and the caller must escalate.
    /// Owned by the `Result`.
    path: ?[]u8,
    /// Why `path` is null. Borrowed rodata; never freed. Empty for a
    /// resolved operand.
    reason: []const u8 = "",
};

/// Why an operand could not be resolved. Borrowed rodata so a caller can
/// compare against them, and so a verdict can carry one without owning it.
pub const REASON_EXPANSION = "a file operand's path depends on an expansion the shell resolves when it runs";
pub const REASON_GLOB = "a file operand's path contains a glob or brace pattern";
pub const REASON_TILDE = "a file operand's path starts with `~`";
pub const REASON_AFTER_CD = "a relative file operand follows a `cd` in the same command";
pub const REASON_UNPARSED = "the command's structure could not be parsed";

/// Every file `collect` found. Owns the operand slice and each resolved path.
pub const Result = struct {
    operands: []Operand = &.{},
    /// The tokenizer ended in an unbalanced quote or bracket state, so
    /// `operands` is NOT the whole list of files this command touches. Treat
    /// it exactly like an unresolved operand: escalate.
    aborted: bool = false,

    pub fn deinit(self: *Result, allocator: Allocator) void {
        for (self.operands) |op| {
            if (op.path) |p| allocator.free(p);
        }
        allocator.free(self.operands);
        self.* = .{};
    }
};

/// Collect every file `command` names. Caller `deinit`s the result.
pub fn collect(allocator: Allocator, command: []const u8) !Result {
    var operands: std.ArrayList(Operand) = .empty;
    errdefer {
        for (operands.items) |op| {
            if (op.path) |p| allocator.free(p);
        }
        operands.deinit(allocator);
    }

    var walk = Walk{ .allocator = allocator, .operands = &operands };
    var it = bash_ast.pieces(command);
    while (it.next()) |piece| try walk.step(piece);

    return .{
        .operands = try operands.toOwnedSlice(allocator),
        .aborted = it.aborted(),
    };
}

/// How a recognised command's non-flag operands relate to files.
///
/// The documented set is open-ended ("file commands it recognizes, such as
/// `cat`, `head`, `tail`, `sed`, and `tee`"), so the question for each
/// spelling is only whether this module can say WHICH operand is a file
/// without guessing. A command whose operands mix files with non-files in a
/// way a flagless scan cannot separate (`sort -o out in`, `grep -r pattern
/// .`) is left out rather than classified wrongly.
const FileCommand = enum {
    /// Not a command whose operands this module reads as files.
    other,
    /// Every non-flag operand is a file the command reads.
    reads_operands,
    /// Every non-flag operand is a file the command WRITES. `tee`, the one
    /// the docs name: "Claude Code also checks the files a `tee` command
    /// writes, including in a pipeline such as `make | tee build.log`."
    tee,
    /// `sed`: the first non-flag operand is the SCRIPT, not a file, unless
    /// `-e`/`-f` already supplied one. `-i` turns the rest into writes.
    sed,
    /// `grep` and friends: the first non-flag operand is the PATTERN, not a
    /// file, unless `-e`/`-f` already supplied one. With `-r`/`-R` the
    /// operands are roots it walks rather than files it names, which the
    /// docs single out as the form that is NOT covered.
    grep,
};

/// Commands whose every non-flag operand is a file they read.
///
/// A flag's separate VALUE (`head -n 5 f`) is counted as an operand too,
/// because separating them needs a per-command flag table this module does
/// not keep. That direction is harmless: an extra path is only ever an extra
/// rule lookup, and `5` matches no path rule anybody writes. The opposite
/// mistake -- missing a file -- is the one that leaks, which is why the list
/// holds only commands whose real operands ARE files.
const READS_OPERANDS = [_][]const u8{
    "cat",       "head",      "tail",    "tac",       "nl",
    "wc",        "od",        "xxd",     "hexdump",   "strings",
    "base64",    "rev",       "cut",     "more",      "less",
    "cksum",     "md5sum",    "sha1sum", "sha224sum", "sha256sum",
    "sha384sum", "sha512sum", "shasum",  "cmp",       "diff",
    "expand",    "unexpand",  "fold",    "fmt",       "paste",
    "comm",      "file",
};

/// Shell keywords and control words that stand in FRONT of the real command
/// word, so `if cat f; then ...` still recognises `cat`.
const LEADING_KEYWORDS = [_][]const u8{
    "if",       "then", "else", "elif", "fi",   "while", "until",
    "do",       "done", "for",  "in",   "case", "esac",  "select",
    "function", "time", "!",    "{",    "}",
};

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |candidate| {
        if (std.mem.eql(u8, candidate, word)) return true;
    }
    return false;
}

/// What the word after a redirection operator is.
const Pending = enum {
    /// A file the command reads (`< f`).
    read_target,
    /// A file the command writes (`> f`, `>> f`, `2> f`, `&> f`, `>| f`).
    write_target,
    /// `>& word` / `<& word`: an fd number or `-` duplicates or closes a
    /// descriptor and names no file; anything else is a real file.
    dup_or_write,
    dup_or_read,
    /// A heredoc delimiter or here-string: inline data, not a path.
    /// Documented: "here-docs and here-strings" are among the targets with
    /// "no file behind them" that "aren't checked".
    inline_data,
};

/// The per-command state of the walk over a command's pieces.
const Walk = struct {
    allocator: Allocator,
    operands: *std.ArrayList(Operand),

    /// Set by a `cd` anywhere earlier in the command. From then on a
    /// RELATIVE operand cannot be resolved: it anchors at wherever the `cd`
    /// landed, which this analysis does not know.
    saw_cd: bool = false,

    pending: ?Pending = null,
    /// The next word is the command name of a new simple command.
    at_command_start: bool = true,
    command: FileCommand = .other,
    /// `--`: every later operand is an operand even if it starts with `-`.
    end_of_flags: bool = false,
    /// `sed`/`grep`: a script or pattern already came from `-e`/`-f`, so the
    /// first positional operand is a file after all.
    script_supplied: bool = false,
    /// `sed -i`: the operands are writes, not reads.
    in_place: bool = false,
    /// `grep -r`: operands are roots it walks, not files it names.
    recursive: bool = false,
    /// How many non-flag operands this simple command has produced, so the
    /// `sed`/`grep` first-operand rule can fire exactly once.
    operand_count: usize = 0,
    /// Index in `operands` where this simple command's own entries start, so
    /// a `-i` that follows them can still upgrade them to writes.
    command_first_operand: usize = 0,

    fn step(self: *Walk, piece: bash_ast.Piece) !void {
        switch (piece.kind) {
            .separator => {
                // A separator ends the simple command -- `|` included, which
                // is what puts `tee` in `make | tee build.log` in reach.
                self.pending = null;
                self.at_command_start = true;
                self.command = .other;
                self.end_of_flags = false;
                self.script_supplied = false;
                self.in_place = false;
                self.recursive = false;
                self.operand_count = 0;
                self.command_first_operand = self.operands.items.len;
            },
            .redirect => self.pending = classifyRedirect(piece.text),
            .word => try self.word(piece.text),
        }
    }

    fn word(self: *Walk, raw: []const u8) !void {
        // A redirection target comes first: it can legally precede the
        // command word (`> out cat f`), so it must not consume the
        // command-name slot.
        if (self.pending) |pending| {
            self.pending = null;
            try self.redirectTarget(pending, raw);
            return;
        }

        if (self.at_command_start) {
            // `VAR=value cmd ...`: the assignment is not the command word.
            if (isAssignment(raw)) return;
            if (inList(&LEADING_KEYWORDS, raw)) return;
            self.at_command_start = false;
            const name = commandName(raw);
            if (std.mem.eql(u8, name, "cd")) self.saw_cd = true;
            self.command = recogniseCommand(name);
            self.command_first_operand = self.operands.items.len;
            return;
        }

        if (self.command == .other) return;

        if (!self.end_of_flags and std.mem.eql(u8, raw, "--")) {
            self.end_of_flags = true;
            return;
        }
        if (!self.end_of_flags and raw.len > 1 and raw[0] == '-') {
            self.flag(raw);
            return;
        }

        const index = self.operand_count;
        self.operand_count += 1;
        switch (self.command) {
            .other => unreachable,
            .reads_operands => try self.append(.read, .command_operand, raw),
            .tee => try self.append(.write, .command_operand, raw),
            .sed => {
                if (index == 0 and !self.script_supplied) return; // the script
                try self.append(if (self.in_place) .write else .read, .command_operand, raw);
            },
            .grep => {
                if (self.recursive) return; // reads files it never names
                if (index == 0 and !self.script_supplied) return; // the pattern
                try self.append(.read, .command_operand, raw);
            },
        }
    }

    /// Record a flag's effect on how the remaining operands are read.
    fn flag(self: *Walk, raw: []const u8) void {
        switch (self.command) {
            .sed => {
                if (flagCarries(raw, "e") or flagCarries(raw, "f") or
                    std.mem.startsWith(u8, raw, "--expression") or
                    std.mem.startsWith(u8, raw, "--file"))
                {
                    self.script_supplied = true;
                }
                if (flagCarries(raw, "i") or std.mem.startsWith(u8, raw, "--in-place")) {
                    self.in_place = true;
                    // `-i` is conventionally written before the file, but an
                    // operand already recorded as a read must still become a
                    // write rather than be checked against the wrong half of
                    // the rules.
                    for (self.operands.items[self.command_first_operand..]) |*op| {
                        op.access = .write;
                    }
                }
            },
            .grep => {
                if (flagCarries(raw, "e") or flagCarries(raw, "f") or
                    std.mem.startsWith(u8, raw, "--regexp") or
                    std.mem.startsWith(u8, raw, "--file"))
                {
                    self.script_supplied = true;
                }
                if (flagCarries(raw, "r") or flagCarries(raw, "R") or
                    std.mem.startsWith(u8, raw, "--recursive") or
                    std.mem.startsWith(u8, raw, "--dereference-recursive"))
                {
                    self.recursive = true;
                }
            },
            else => {},
        }
    }

    fn redirectTarget(self: *Walk, pending: Pending, raw: []const u8) !void {
        switch (pending) {
            .inline_data => return,
            .read_target => try self.append(.read, .redirect, raw),
            .write_target => try self.append(.write, .redirect, raw),
            .dup_or_read, .dup_or_write => {
                if (isFileDescriptorWord(raw)) return;
                try self.append(if (pending == .dup_or_read) .read else .write, .redirect, raw);
            },
        }
    }

    /// Resolve `raw` to a literal path and record it, or record why it could
    /// not be resolved so the caller escalates.
    fn append(self: *Walk, access: Access, origin: Origin, raw: []const u8) !void {
        switch (try literalPath(self.allocator, raw)) {
            .unresolved => |reason| try self.operands.append(self.allocator, .{
                .access = access,
                .origin = origin,
                .path = null,
                .reason = reason,
            }),
            .path => |path| {
                if (path.len == 0 or hasNoFileBehindIt(path)) {
                    self.allocator.free(path);
                    return;
                }
                // "a relative path that follows a `cd` in the same command[]
                // needs your approval even when an allow rule covers it".
                if (self.saw_cd and !std.fs.path.isAbsolute(path)) {
                    self.allocator.free(path);
                    try self.operands.append(self.allocator, .{
                        .access = access,
                        .origin = origin,
                        .path = null,
                        .reason = REASON_AFTER_CD,
                    });
                    return;
                }
                self.operands.append(self.allocator, .{ .access = access, .origin = origin, .path = path }) catch |err| {
                    self.allocator.free(path);
                    return err;
                };
            },
        }
    }
};

/// What the word after `op` is. `op` is a whole redirection operator with its
/// fd prefix, as `bash_ast.Piece` hands it over.
fn classifyRedirect(op: []const u8) Pending {
    if (std.mem.endsWith(u8, op, "&")) {
        // `>&`, `2>&`, `<&`.
        return if (std.mem.indexOfScalar(u8, op, '<') != null) .dup_or_read else .dup_or_write;
    }
    if (std.mem.indexOf(u8, op, "<<") != null) return .inline_data;
    if (std.mem.indexOfScalar(u8, op, '<') != null) return .read_target;
    return .write_target;
}

/// `2>&1`, `<&3`, `>&-`: a descriptor, not a path. "file-descriptor forms
/// such as `2>&1` and `<&3`" are documented as not checked.
fn isFileDescriptorWord(raw: []const u8) bool {
    if (raw.len == 0) return true;
    if (std.mem.eql(u8, raw, "-")) return true;
    for (raw) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Targets the docs exclude because there is no file behind them: "`/dev/null`,
/// file-descriptor forms such as `2>&1` and `<&3`, and here-docs and
/// here-strings". `/dev/stdout`, `/dev/stderr`, `/dev/stdin` and `/dev/fd/N`
/// are the same descriptor forms spelled as paths. Every other `/dev` entry
/// (`/dev/sda`) is a real file and is NOT excluded.
fn hasNoFileBehindIt(path: []const u8) bool {
    const fixed = [_][]const u8{
        "/dev/null", "/dev/zero", "/dev/stdout", "/dev/stderr", "/dev/stdin", "/dev/tty",
    };
    for (fixed) |candidate| {
        if (std.mem.eql(u8, path, candidate)) return true;
    }
    return std.mem.startsWith(u8, path, "/dev/fd/");
}

/// `NAME=value`: a leading environment assignment, not a command word. The
/// name has to be a shell identifier, so `a=b` counts and `--opt=v` does not.
fn isAssignment(raw: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return false;
    if (eq == 0) return false;
    for (raw[0..eq], 0..) |c, i| {
        if (c == '_' or std.ascii.isAlphabetic(c)) continue;
        if (i > 0 and std.ascii.isDigit(c)) continue;
        return false;
    }
    return true;
}

/// The command name to recognise from a command word: its basename, so
/// `/bin/cat` and `cat` are the same command here. (A `Bash(cat *)` RULE
/// deliberately does not match `/bin/cat` -- "it doesn't match the same
/// program invoked in a different form" -- but this is not a rule match: the
/// question is which files the command opens, and both spellings open the
/// same ones.)
fn commandName(raw: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, raw, "$`*?\"'\\") != null) return raw;
    return std.fs.path.basename(raw);
}

fn recogniseCommand(name: []const u8) FileCommand {
    if (std.mem.eql(u8, name, "tee")) return .tee;
    if (std.mem.eql(u8, name, "sed")) return .sed;
    if (std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "egrep") or
        std.mem.eql(u8, name, "fgrep")) return .grep;
    if (inList(&READS_OPERANDS, name)) return .reads_operands;
    return .other;
}

/// Does the short-flag cluster `raw` carry the option letter `letter`?
/// `-i`, `-ni` and `-i.bak` all carry `i`; `--include` does not (it is a long
/// option and the long forms are matched by name).
fn flagCarries(raw: []const u8, letter: []const u8) bool {
    if (raw.len < 2 or raw[0] != '-' or raw[1] == '-') return false;
    return std.mem.indexOfScalar(u8, raw[1..], letter[0]) != null;
}

const LiteralPath = union(enum) {
    /// Owned; caller frees.
    path: []u8,
    /// Borrowed rodata.
    unresolved: []const u8,
};

/// Remove quoting and escapes from a command word to get the path the shell
/// will open, or say why there is no such path yet.
///
/// Quoting matters in both directions: a glob inside quotes is a literal
/// (`cat '*.env'` opens one oddly-named file) and an unquoted one is not a
/// path at all until the shell expands it. `$`/`` ` `` anywhere outside
/// single quotes is an expansion, and a leading `~` is the documented
/// approval case.
fn literalPath(allocator: Allocator, raw: []const u8) !LiteralPath {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    var brace_depth: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        switch (c) {
            '\'' => {
                i += 1;
                while (i < raw.len and raw[i] != '\'') : (i += 1) try out.append(allocator, raw[i]);
                if (i >= raw.len) {
                    out.deinit(allocator);
                    return .{ .unresolved = REASON_UNPARSED };
                }
                i += 1;
            },
            '"' => {
                i += 1;
                while (i < raw.len and raw[i] != '"') {
                    if (raw[i] == '$' or raw[i] == '`') {
                        out.deinit(allocator);
                        return .{ .unresolved = REASON_EXPANSION };
                    }
                    if (raw[i] == '\\' and i + 1 < raw.len) i += 1;
                    try out.append(allocator, raw[i]);
                    i += 1;
                }
                if (i >= raw.len) {
                    out.deinit(allocator);
                    return .{ .unresolved = REASON_UNPARSED };
                }
                i += 1;
            },
            '\\' => {
                if (i + 1 >= raw.len) {
                    out.deinit(allocator);
                    return .{ .unresolved = REASON_UNPARSED };
                }
                try out.append(allocator, raw[i + 1]);
                i += 2;
            },
            '$', '`' => {
                out.deinit(allocator);
                return .{ .unresolved = REASON_EXPANSION };
            },
            '*', '?', '[' => {
                out.deinit(allocator);
                return .{ .unresolved = REASON_GLOB };
            },
            '{' => {
                brace_depth += 1;
                try out.append(allocator, c);
                i += 1;
            },
            '}' => {
                if (brace_depth > 0) brace_depth -= 1;
                try out.append(allocator, c);
                i += 1;
            },
            ',' => {
                if (brace_depth > 0) {
                    // `out{1,2}.txt` names two files, neither of them this
                    // word.
                    out.deinit(allocator);
                    return .{ .unresolved = REASON_GLOB };
                }
                try out.append(allocator, c);
                i += 1;
            },
            '~' => {
                if (out.items.len == 0) {
                    out.deinit(allocator);
                    return .{ .unresolved = REASON_TILDE };
                }
                try out.append(allocator, c);
                i += 1;
            },
            else => {
                try out.append(allocator, c);
                i += 1;
            },
        }
    }
    return .{ .path = try out.toOwnedSlice(allocator) };
}

// --- tests -----------------------------------------------------------------

const testing = std.testing;

/// Collect and format as `access:path` / `access:!` lines, so a test states
/// the whole expected operand list in one string.
fn describe(allocator: Allocator, command: []const u8) ![]u8 {
    var result = try collect(allocator, command);
    defer result.deinit(allocator);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (result.aborted) try out.appendSlice(allocator, "aborted ");
    for (result.operands) |op| {
        try out.appendSlice(allocator, switch (op.access) {
            .read => "read:",
            .write => "write:",
        });
        try out.appendSlice(allocator, op.path orelse "!");
        try out.append(allocator, ' ');
    }
    return out.toOwnedSlice(allocator);
}

fn expectOperands(expected: []const u8, command: []const u8) !void {
    const got = try describe(testing.allocator, command);
    defer testing.allocator.free(got);
    testing.expectEqualStrings(expected, got) catch |err| {
        std.debug.print("command: {s}\n", .{command});
        return err;
    };
}

test "output redirects are write operands" {
    try expectOperands("write:protected.txt ", "echo hi > protected.txt");
    try expectOperands("write:out.log ", "make >> out.log");
    try expectOperands("write:err.txt ", "make 2> err.txt");
    try expectOperands("write:both.txt ", "make &> both.txt");
    try expectOperands("write:clobber.txt ", "echo hi >| clobber.txt");
}

test "input redirects are read operands" {
    try expectOperands("read:secret.txt ", "wc -c < secret.txt");
    try expectOperands("read:in.txt ", "sort 0< in.txt");
}

test "a tee target is a write, including on the right of a pipe" {
    try expectOperands("write:build.log ", "echo x | tee build.log");
    try expectOperands("write:build.log ", "make | tee -a build.log");
    try expectOperands("write:a write:b ", "make | tee a b");
}

test "recognised read commands name their operands" {
    try expectOperands("read:secret.txt ", "cat secret.txt");
    try expectOperands("read:a read:b ", "cat a b");
    try expectOperands("read:5 read:f ", "head -n 5 f");
    try expectOperands("read:/etc/hosts ", "/bin/cat /etc/hosts");
}

test "an unrecognised command's operands are not file operands" {
    try expectOperands("", "make target");
    try expectOperands("", "python script.py data.csv");
    try expectOperands("", "git commit -m msg");
}

test "sed skips its script and -i makes the rest writes" {
    try expectOperands("read:f ", "sed s/a/b/ f");
    try expectOperands("write:f ", "sed -i s/a/b/ f");
    try expectOperands("read:f ", "sed --expression=s/a/b/ f");
    // `-i` after the operand still upgrades it.
    try expectOperands("write:f ", "sed s/a/b/ f -i");
    // A flag's SEPARATE value is counted as an operand, because telling the
    // two apart needs a per-command flag table (see `READS_OPERANDS`). The
    // extra path is one harmless rule lookup; missing `f` would not be.
    try expectOperands("read:s/a/b/ read:f ", "sed -e s/a/b/ f");
}

test "grep skips its pattern and -r names no file" {
    try expectOperands("read:f ", "grep needle f");
    try expectOperands("", "grep -r needle .");
    try expectOperands("read:f ", "grep --regexp=needle f");
    try expectOperands("read:needle read:f ", "grep -e needle f");
}

test "targets with no file behind them are not operands" {
    try expectOperands("", "make > /dev/null");
    try expectOperands("", "make 2>&1");
    try expectOperands("", "make 2> /dev/null");
    try expectOperands("", "cat <&3");
    try expectOperands("", "cat <<EOF");
    try expectOperands("", "cat <<< hello");
    try expectOperands("write:real.txt ", "make >& real.txt");
}

test "a quoted target is unquoted, a quoted glob stays literal" {
    try expectOperands("write:a b.txt ", "echo hi > \"a b.txt\"");
    try expectOperands("write:a b.txt ", "echo hi > 'a b.txt'");
    try expectOperands("write:a b.txt ", "echo hi > a\\ b.txt");
    try expectOperands("read:*.env ", "cat '*.env'");
}

test "an operand the shell resolves at run time is unresolved, never silently dropped" {
    try expectOperands("write:! ", "echo hi > $OUT");
    try expectOperands("write:! ", "echo hi > \"${OUT}/f\"");
    try expectOperands("write:! ", "echo hi > ~/notes.txt");
    try expectOperands("read:! ", "cat *.env");
    try expectOperands("read:! ", "cat f?g");
    try expectOperands("write:! ", "echo hi > out{1,2}.txt");
    try expectOperands("read:! ", "cat `echo f`");
}

test "a relative operand after a cd cannot be anchored" {
    try expectOperands("write:! ", "cd sub && echo hi > out.txt");
    // An absolute target does not depend on where the cd landed.
    try expectOperands("write:/tmp/out.txt ", "cd sub && echo hi > /tmp/out.txt");
    // The cd has to come FIRST to matter.
    try expectOperands("write:out.txt ", "echo hi > out.txt && cd sub");
}

test "quoted and escaped shell control is not a redirect" {
    try expectOperands("", "echo '> not-a-redirect'");
    try expectOperands("", "echo \"a > b\"");
    try expectOperands("", "find . -name x -exec rm {} \\;");
}

test "a comment cannot contribute a redirect target" {
    try expectOperands("write:real.txt ", "echo hi > real.txt\n# then write > fake.txt\n");
}

test "an unbalanced command reports aborted" {
    const got = try describe(testing.allocator, "echo 'oops > out.txt");
    defer testing.allocator.free(got);
    try testing.expect(std.mem.startsWith(u8, got, "aborted"));
}

test "leading assignments and keywords do not hide the command word" {
    try expectOperands("read:f ", "LC_ALL=C cat f");
    try expectOperands("read:f ", "if cat f");
    try expectOperands("write:order.txt ", "if [ -f x ]; then echo P > order.txt; fi");
}

test "a command's operands reset at every separator" {
    try expectOperands("read:a write:b ", "cat a; tee b");
    try expectOperands("read:a write:b ", "cat a | tee b");
    try expectOperands("read:a read:b ", "cat a && cat b");
}

test "no-leak fuzz over a command table" {
    const samples = [_][]const u8{
        "cat secret.txt",
        "wc -c < secret.txt",
        "echo x > out.txt",
        "echo x | tee build.log",
        "sed -i s/a/b/ f",
        "grep -r needle .",
        "echo 'oops",
        "cat $f",
        "cd a && cat b",
        "make 2>&1 | tee -a log",
        "(cat x)",
        "a=1 b=2 cat f",
        ">",
        "<",
        "cat <<EOF\nbody\nEOF",
        "~",
        "cat ~",
    };
    for (samples) |cmd| {
        var result = try collect(testing.allocator, cmd);
        result.deinit(testing.allocator);
    }
}
