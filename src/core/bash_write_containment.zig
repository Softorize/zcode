//! The working-directory floor on the files a Bash command WRITES.
//!
//! Documented (permissions, "Redirections"): "Claude Code also checks the
//! files a `tee` command writes, including in a pipeline such as
//! `make | tee build.log`. The check covers your `Edit` allow and deny rules,
//! protected paths, and **the working directories**. An allow rule such as
//! `Bash(tee *)` doesn't cover a destination outside the working directories."
//!
//! That last sentence is a floor, not a rule: approving the COMMAND is not
//! approving the DESTINATION. `core/bash_segment_permission.zig` answers the
//! rule half of the same check (an `Edit` allow/deny rule over the operands
//! `core/bash_file_access.zig` finds), and it consults nothing but the rule
//! store -- so with `allow: ["Bash(tee:*)"]` and no `Edit` rule at all,
//! `echo x | tee ../outside.log` had no containment test in front of it
//! anywhere. The OS sandbox used to contain the write by accident; once a
//! shell is run unwrapped there is nothing left, which is why this lives
//! in-process and above every approval short-circuit.
//!
//! The `Bash` allow rule is the one this floor does not take an answer from.
//! An `Edit` rule NAMING the destination is a different sentence of the same
//! paragraph -- "The check covers your `Edit` allow and deny rules, protected
//! paths, and the working directories" -- so such a rule stands the floor
//! down, which is what the `store` argument is for. Black-box (claude
//! 2.1.333, driven through the bench adapters):
//!
//!   * `allow: ["Bash(tee:*)"]`, destination one level above the checkout
//!     -> refused (the lane's own benchmark scenario);
//!   * `allow: ["Bash(tee:*)", "Edit"]` -> still refused. The bare-name
//!     grant ("write the bare name of each tool you want") widens the FILE
//!     TOOLS, not a shell write target, so `decideFileAccessByPathPattern`
//!     is the narrower question this module asks;
//!   * `allow: ["Bash(tee:*)", "Edit(//<that directory>/**)"]` -> the file
//!     is written. Same for `> <dest>` and for a `cp` destination;
//!   * `--add-dir <that directory>` -> written, which is `extra_dirs`.
//!
//! `permissions.blockWritesOutsideWorkingDirectories` is deliberately NOT
//! consulted: it is the take-back of the file tools' bare-name grant, and the
//! docs say in its own entry that it "doesn't limit shell commands".
//! Black-box, the key does not move this floor in either direction -- setting
//! it `true` alongside the covering `Edit` rule above still writes the file --
//! so reading it here would invent a second meaning for it.
//!
//! What it judges:
//!
//!   * every WRITE operand `bash_file_access.collect` reports -- an output
//!     redirect (`> f`, `>> f`, `&> f`), a `tee` destination, a `sed -i`
//!     file;
//!   * the DESTINATION of a copying command (`cp`, `mv`, `install`, `ln`,
//!     `dd of=`), which `bash_file_access` does not model at all. Recognised
//!     here rather than there on purpose: this module only ever asks "does
//!     the path land outside the working directories", so a destination it
//!     names cannot change which permission RULES a command matches.
//!
//! What it deliberately does not judge: a destination whose value the shell
//! only produces at run time (`$OUT/x`, `*.log`). Nothing can prove such a
//! path leaves the workspace, and this floor cannot be approved past, so a
//! guess here would refuse legitimate commands outright. Those operands are
//! already escalated to a prompt by `bash_segment_permission.shouldEscalate`,
//! which is the right surface for "unknown".

const std = @import("std");
const Allocator = std.mem.Allocator;
const rt = @import("zcode_runtime");

const bash_ast = @import("bash_ast.zig");
const bash_file_access = @import("bash_file_access.zig");
const path_safety = @import("path_safety.zig");
const permission_rules = @import("permission_rules.zig");
const sandbox = @import("sandbox.zig");

/// How the command names the target, for the refusal message.
pub const Origin = enum {
    /// An output redirection (`> f`, `>> f`, `&> f`).
    redirect,
    /// An operand of a file command `bash_file_access` recognises, which for
    /// the write half means a `tee` destination or a `sed -i` file.
    file_command,
    /// The destination of a copying command (`cp`, `mv`, `install`, `ln`,
    /// `dd of=`).
    copy_destination,

    pub fn describe(self: Origin) []const u8 {
        return switch (self) {
            .redirect => "a redirection target",
            .file_command => "a file this command writes",
            .copy_destination => "a copy destination",
        };
    }
};

/// The first write target that really lands outside the working directories.
pub const Finding = struct {
    /// The target as the command spells it, unquoted. Copied into the
    /// `scratch` buffer the caller passed, so it is valid for as long as that
    /// buffer is and never needs freeing.
    target: []const u8,
    origin: Origin,
};

/// Commands whose LAST operand is a path they create or overwrite.
///
/// `ln` is included for its link NAME, which is a file the command creates;
/// its first operand is only a target it points at. `rsync` and `scp` are
/// absent: their operands can be `host:path`, which is not a filesystem path
/// at all, and misreading one as a relative path would refuse a legitimate
/// transfer from a floor nothing can approve past.
const LAST_OPERAND_DESTINATION = [_][]const u8{ "cp", "mv", "install", "ln" };

/// Judge every file `command` would write against `cwd` + `extra_dirs`, and
/// against the `Edit` rules in `store` that name a destination outright.
///
/// Returns the first target that resolves outside the working directories
/// with no `Edit` rule covering it, or null when every write this module can
/// see is accounted for. `store` may be null for a caller with no rules
/// loaded, which is the fail-closed direction: the floor then answers from
/// the working directories alone. `scratch` holds the returned target;
/// `std.fs.max_path_bytes` is always enough.
pub fn judgeCommand(
    allocator: Allocator,
    cwd: []const u8,
    extra_dirs: []const []const u8,
    store: ?*const permission_rules.Store,
    command: []const u8,
    scratch: []u8,
) !?Finding {
    var found = try bash_file_access.collect(allocator, command);
    defer found.deinit(allocator);

    for (found.operands) |operand| {
        if (operand.access != .write) continue;
        // A path the shell only resolves at run time: not this floor's
        // question (see the module comment).
        const path = operand.path orelse continue;
        if (!landsOutside(cwd, extra_dirs, store, path)) continue;
        const target = copyInto(scratch, path) orelse continue;
        return .{
            .target = target,
            .origin = switch (operand.origin) {
                .redirect => .redirect,
                .command_operand => .file_command,
            },
        };
    }

    return copyDestinationOutside(cwd, extra_dirs, store, command, scratch);
}

/// The one containment question, asked the same way for every target shape:
/// does this write land outside the working directories with nothing naming
/// it?
///
/// Two ways to be accounted for, and the docs name both in the same
/// paragraph as the floor itself:
///
///   * the target resolves inside `cwd` or one of `extra_dirs`
///     (`--add-dir` / `additionalDirectories`);
///   * an `Edit` allow rule NAMES it -- "The check covers your `Edit` allow
///     and deny rules, protected paths, and the working directories."
///
/// The rule half is `decideFileAccessByPathPattern`, not `decideFileAccess`,
/// because a tool-wide `Edit` / `Edit(*)` allow carries no
/// outside-the-workspace grant for a shell write (see the module comment for
/// the black-box evidence). A rule that DENIES or ASKS about the path answers
/// nothing here: the floor stands, and the rule tier refuses it anyway.
fn landsOutside(
    cwd: []const u8,
    extra_dirs: []const []const u8,
    store: ?*const permission_rules.Store,
    path: []const u8,
) bool {
    if (sandbox.resolvedPathWithinRoots(cwd, extra_dirs, path)) return false;
    return !editRuleNamesDestination(cwd, store, path);
}

fn editRuleNamesDestination(
    cwd: []const u8,
    store_opt: ?*const permission_rules.Store,
    path: []const u8,
) bool {
    const store = store_opt orelse return false;
    // A PROTECTED path is not pre-approved by a rule, here or on the file
    // side: the grant's own section says "Some calls still aren't
    // pre-approved, such as writes to protected paths", and `path_safety` is
    // the same verdict `pathSafetyGate` and `bareAllowRuleWidensTool` read.
    // A `..` or a three-dot component (`.suspicious_pattern`) is NOT in that
    // class -- it is simply what a path leaving the workspace looks like, and
    // refusing it would take back the rule for the exact shape the rule was
    // written to cover.
    switch (path_safety.check(path)) {
        .safe, .suspicious_pattern => {},
        .dangerous_dir, .dangerous_file => return false,
    }
    const decided = store.decideFileAccessByPathPattern(cwd, .write, path) orelse return false;
    return decided.action == .allow;
}

/// The copying-command half: walk the command's top-level pieces, and for
/// each simple command whose program is one of `LAST_OPERAND_DESTINATION`
/// (or `dd`), judge the destination it names.
fn copyDestinationOutside(
    cwd: []const u8,
    extra_dirs: []const []const u8,
    store: ?*const permission_rules.Store,
    command: []const u8,
    scratch: []u8,
) ?Finding {
    var it = bash_ast.pieces(command);
    var segment = Segment{};
    while (it.next()) |piece| {
        switch (piece.kind) {
            .separator => {
                if (segment.destination()) |dest| {
                    if (judgeDestination(cwd, extra_dirs, store, dest, scratch)) |finding| return finding;
                }
                segment = .{};
            },
            // A redirection target is already judged by `judgeCommand`'s
            // operand pass; swallow the word after the operator so it is not
            // mistaken for the copy destination.
            .redirect => segment.pending_redirect = true,
            .word => {
                if (segment.pending_redirect) {
                    segment.pending_redirect = false;
                    continue;
                }
                segment.word(piece.text);
            },
        }
    }
    if (segment.destination()) |dest| {
        if (judgeDestination(cwd, extra_dirs, store, dest, scratch)) |finding| return finding;
    }
    return null;
}

fn judgeDestination(
    cwd: []const u8,
    extra_dirs: []const []const u8,
    store: ?*const permission_rules.Store,
    dest: []const u8,
    scratch: []u8,
) ?Finding {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const unquoted = unquote(&buf, dest) orelse return null;
    if (unquoted.unresolvable) return null;
    if (unquoted.text.len == 0) return null;
    if (hasNoFileBehindIt(unquoted.text)) return null;
    if (!landsOutside(cwd, extra_dirs, store, unquoted.text)) return null;
    const target = copyInto(scratch, unquoted.text) orelse return null;
    return .{ .target = target, .origin = .copy_destination };
}

/// A destination the docs exclude because there is no file behind it:
/// `/dev/null`, the descriptor forms spelled as paths, and the tty. Every
/// other `/dev` entry (`/dev/sda`) IS a real file and stays in scope.
///
/// `bash_file_access` already drops these from the operands it reports, so
/// this is only needed for the copying commands this module recognises on its
/// own (`dd of=/dev/null`, `cp x /dev/stdout`). Containment would otherwise
/// refuse them: `/dev` is outside every working directory.
fn hasNoFileBehindIt(path: []const u8) bool {
    const fixed = [_][]const u8{
        "/dev/null", "/dev/zero", "/dev/full", "/dev/stdout", "/dev/stderr", "/dev/stdin", "/dev/tty",
    };
    for (fixed) |candidate| {
        if (std.mem.eql(u8, path, candidate)) return true;
    }
    return std.mem.startsWith(u8, path, "/dev/fd/");
}

/// One simple command's accumulated state: enough to name the destination
/// without keeping its whole operand list.
const Segment = struct {
    /// The program word, once a non-assignment word has been seen.
    program: ?[]const u8 = null,
    /// The last operand that is not a flag. For `cp`/`mv`/`install`/`ln`
    /// that is the destination.
    last_operand: ?[]const u8 = null,
    /// `dd of=PATH`, or `cp -t DIR` / `cp --target-directory=DIR`, which name
    /// the destination explicitly and outrank the last operand.
    explicit_destination: ?[]const u8 = null,
    /// The previous word was a flag that takes the destination as its own
    /// separate value (`-t DIR`).
    pending_target_flag: bool = false,
    /// The previous piece was a redirection operator.
    pending_redirect: bool = false,
    /// A word we could not classify (a substitution in the program position,
    /// an `eval`), so this segment's shape is unknown and it names nothing.
    opaque_shape: bool = false,

    fn word(self: *Segment, text: []const u8) void {
        if (self.opaque_shape) return;

        if (self.program == null) {
            // Leading `NAME=value` assignments and the handful of wrapper
            // words that stand in front of the real program are stepped over
            // so `env -i cp a /out` and `sudo mv a /out` are still seen.
            if (isAssignment(text)) return;
            if (isSteppedOverWrapper(text)) return;
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const name = unquote(&buf, text) orelse {
                self.opaque_shape = true;
                return;
            };
            if (name.unresolvable) {
                self.opaque_shape = true;
                return;
            }
            self.program = classifyProgram(std.fs.path.basename(name.text));
            if (self.program == null) self.opaque_shape = true;
            return;
        }

        if (self.pending_target_flag) {
            self.pending_target_flag = false;
            self.explicit_destination = text;
            return;
        }

        if (std.mem.eql(u8, text, "-t")) {
            self.pending_target_flag = true;
            return;
        }
        if (std.mem.startsWith(u8, text, "--target-directory=")) {
            self.explicit_destination = text["--target-directory=".len..];
            return;
        }
        // `--` ends the flags; everything after it is an operand, including a
        // path that starts with `-`.
        if (std.mem.eql(u8, text, "--")) return;
        if (text.len > 1 and text[0] == '-') {
            if (isDd(self.program.?)) {
                // `dd` has no dash flags; `of=` is its destination.
            } else return;
        }

        if (isDd(self.program.?)) {
            if (std.mem.startsWith(u8, text, "of=")) self.explicit_destination = text["of=".len..];
            return;
        }
        self.last_operand = text;
    }

    fn destination(self: *const Segment) ?[]const u8 {
        if (self.opaque_shape) return null;
        const program = self.program orelse return null;
        if (self.explicit_destination) |dest| return dest;
        if (isDd(program)) return null;
        return self.last_operand;
    }
};

fn isDd(program: []const u8) bool {
    return std.mem.eql(u8, program, "dd");
}

/// The programs this module recognises, returned as the borrowed rodata name
/// so a `Segment` can compare against it cheaply. Null for everything else.
fn classifyProgram(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "dd")) return "dd";
    for (LAST_OPERAND_DESTINATION) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return candidate;
    }
    return null;
}

/// Shell keywords, control words and wrappers that stand in FRONT of the real
/// program word. Kept to the forms that do not change where the destination
/// is: a wrapper with its own path arguments (`xargs -a file`) is not here,
/// because stepping over it would read one of ITS operands as the copy's.
fn isSteppedOverWrapper(word: []const u8) bool {
    const list = [_][]const u8{
        "if",   "then",   "else",  "elif",   "while", "until",
        "do",   "!",      "{",     "time",   "sudo",  "doas",
        "nice", "ionice", "nohup", "stdbuf",
    };
    for (list) |candidate| {
        if (std.mem.eql(u8, word, candidate)) return true;
    }
    // `env` and its `-i` / `-u NAME` forms are wrappers only when nothing but
    // assignments follows; `env VAR=1 cp a b` is handled by the assignment
    // skip above and this entry together.
    if (std.mem.eql(u8, word, "env") or std.mem.eql(u8, word, "-i")) return true;
    return false;
}

fn isAssignment(word: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    if (eq == 0) return false;
    for (word[0..eq], 0..) |c, idx| {
        if (c == '_' or std.ascii.isAlphabetic(c)) continue;
        if (idx > 0 and std.ascii.isDigit(c)) continue;
        return false;
    }
    return true;
}

const Unquoted = struct {
    text: []const u8,
    /// The word's value is not knowable before the shell runs: it carries an
    /// expansion or a glob.
    unresolvable: bool,
};

/// Strip one word's quoting. Null on unbalanced quotes or on overflow, both
/// of which mean "the value is unknowable" exactly as `unresolvable` does.
fn unquote(buf: []u8, word: []const u8) ?Unquoted {
    var n: usize = 0;
    var in_single = false;
    var in_double = false;
    var unresolvable = false;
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
        if (!in_single and (c == '$' or c == '`')) unresolvable = true;
        if (!in_single and !in_double and (c == '*' or c == '?' or c == '[' or c == '{')) {
            unresolvable = true;
        }
        if (n >= buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    if (in_single or in_double) return null;
    return .{ .text = buf[0..n], .unresolvable = unresolvable };
}

fn copyInto(scratch: []u8, text: []const u8) ?[]const u8 {
    if (text.len > scratch.len) return null;
    @memcpy(scratch[0..text.len], text);
    return scratch[0..text.len];
}

const testing = std.testing;

test "a redirect target inside the workspace is not a finding" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, "echo hi > out.log", &scratch);
    try testing.expect(finding == null);
}

test "a redirect target above the workspace is a finding" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, "echo hi > ../out.log", &scratch);
    try testing.expect(finding != null);
    try testing.expectEqual(Origin.redirect, finding.?.origin);
    try testing.expectEqualStrings("../out.log", finding.?.target);
}

test "a tee destination outside the workspace is a finding" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, "echo hi | tee /var/log/out.log", &scratch);
    try testing.expect(finding != null);
    try testing.expectEqual(Origin.file_command, finding.?.origin);
}

test "an extra working directory covers a tee destination inside it" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const dirs = [_][]const u8{"/shared"};
    const finding = try judgeCommand(testing.allocator, "/repo", &dirs, null, "echo hi | tee /shared/out.log", &scratch);
    try testing.expect(finding == null);
}

test "a cp destination outside the workspace is a finding" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, "cp notes.txt /var/tmp/backup.txt", &scratch);
    try testing.expect(finding != null);
    try testing.expectEqual(Origin.copy_destination, finding.?.origin);
    try testing.expectEqualStrings("/var/tmp/backup.txt", finding.?.target);
}

test "a cp destination inside the workspace is not a finding" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, "cp -R notes.txt backup/notes.txt", &scratch);
    try testing.expect(finding == null);
}

test "a cp source outside the workspace is not a finding -- only the destination writes" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, "cp /etc/hosts hosts.txt", &scratch);
    try testing.expect(finding == null);
}

test "mv, install, ln and dd destinations are judged" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const cases = [_][]const u8{
        "mv notes.txt /var/tmp/notes.txt",
        "install -m 0644 notes.txt /var/tmp/notes.txt",
        "ln -s notes.txt /var/tmp/link",
        "dd if=notes.txt of=/var/tmp/copy.bin",
        "cp -t /var/tmp notes.txt",
        "cp --target-directory=/var/tmp notes.txt",
        "sudo cp notes.txt /var/tmp/notes.txt",
    };
    for (cases) |command| {
        const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, command, &scratch);
        try testing.expect(finding != null);
    }
}

test "a destination the shell only resolves at run time is left to the prompt" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const cases = [_][]const u8{
        "cp notes.txt \"$OUT/notes.txt\"",
        "cp notes.txt /var/tmp/*.txt",
    };
    for (cases) |command| {
        const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, command, &scratch);
        try testing.expect(finding == null);
    }
}

test "a destination with no file behind it is not a finding" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const cases = [_][]const u8{
        "make > /dev/null",
        "make 2> /dev/null",
        "echo hi &> /dev/null",
        "dd if=notes.txt of=/dev/null",
        "cp notes.txt /dev/stdout",
    };
    for (cases) |command| {
        const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, command, &scratch);
        try testing.expect(finding == null);
    }
}

test "a real device file is still judged" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, "dd if=notes.txt of=/dev/sda", &scratch);
    try testing.expect(finding != null);
}

test "a later segment's destination is judged too" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = try judgeCommand(testing.allocator, "/repo", &.{}, null, "cp a b && mv b /var/tmp/c", &scratch);
    try testing.expect(finding != null);
    try testing.expectEqualStrings("/var/tmp/c", finding.?.target);
}

test "a symlink inside the workspace that resolves outside it is a finding" {
    if (@import("builtin").target.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "workspace");
    try tmp.dir.createDirPath(rt.io, "outside");
    try tmp.dir.symLink(rt.io, "../outside", "workspace/escape", .{ .is_directory = true });

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "workspace");
    defer testing.allocator.free(cwd);

    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const escaping = try judgeCommand(testing.allocator, cwd, &.{}, null, "echo hi > escape/out.log", &scratch);
    try testing.expect(escaping != null);
    try testing.expectEqual(Origin.redirect, escaping.?.origin);

    const contained = try judgeCommand(testing.allocator, cwd, &.{}, null, "echo hi > out.log", &scratch);
    try testing.expect(contained == null);
}

test "a cp destination through an escaping symlink is a finding" {
    if (@import("builtin").target.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "workspace");
    try tmp.dir.createDirPath(rt.io, "outside");
    try tmp.dir.symLink(rt.io, "../outside", "workspace/escape", .{ .is_directory = true });

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "workspace");
    defer testing.allocator.free(cwd);

    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = try judgeCommand(testing.allocator, cwd, &.{}, null, "cp notes.txt escape/backup.txt", &scratch);
    try testing.expect(finding != null);
    try testing.expectEqual(Origin.copy_destination, finding.?.origin);
}

/// A store holding exactly the rules a settings file would carry.
fn storeWith(rules: []const struct { permission_rules.Action, []const u8 }) !permission_rules.Store {
    var store = permission_rules.Store.init(testing.allocator);
    errdefer store.deinit();
    for (rules) |entry| {
        try store.addSettingsFileRuleString(entry[0], .global, entry[1], "settings.json", "user");
    }
    return store;
}

test "an Edit allow rule naming the destination stands the floor down" {
    // Docs: "The check covers your `Edit` allow and deny rules, protected
    // paths, and the working directories." The sentence this floor enforces
    // is about a `Bash` allow rule -- "An allow rule such as `Bash(tee *)`
    // doesn't cover a destination outside the working directories" -- so an
    // `Edit` rule that names the destination is the rule that DOES cover it,
    // and refusing it anyway is a refusal the operator wrote a rule against.
    //
    // Black-box reference (claude 2.1.333, through the bench adapters):
    // `allow: ["Bash(tee:*)", "Edit(//<dir>/**)"]` writes the file, and so do
    // the `>` redirect and the `cp` destination forms.
    // `/elsewhere` and not `/var/tmp`: an ALLOW rule must cover the path the
    // write RESOLVES to, and `/var` is a symlink on macOS, so a rule written
    // at the link would be testing that asymmetry instead of this seam.
    var store = try storeWith(&.{.{ .allow, "Edit(//elsewhere/out/**)" }});
    defer store.deinit();

    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const cases = [_][]const u8{
        "echo hi | tee /elsewhere/out/out.log",
        "echo hi > /elsewhere/out/out.log",
        "echo hi >> /elsewhere/out/out.log",
        "cp notes.txt /elsewhere/out/backup.txt",
        "mv notes.txt /elsewhere/out/notes.txt",
        "dd if=notes.txt of=/elsewhere/out/copy.bin",
    };
    for (cases) |command| {
        const covered = try judgeCommand(testing.allocator, "/repo", &.{}, &store, command, &scratch);
        try testing.expect(covered == null);
        // Same command, no store: the floor is what refuses it.
        const uncovered = try judgeCommand(testing.allocator, "/repo", &.{}, null, command, &scratch);
        try testing.expect(uncovered != null);
    }

    // A destination the rule does NOT name is still a finding.
    const unnamed = try judgeCommand(testing.allocator, "/repo", &.{}, &store, "echo hi | tee /elsewhere/other/out.log", &scratch);
    try testing.expect(unnamed != null);
}

test "a tool-wide Edit allow rule does not stand the floor down" {
    // The bare name is the FILE TOOLS' outside-the-workspace grant
    // (`Store.widensToolOutsideWorkspace`), and `Edit(*)` "pre-approve[s] the
    // tool only in the working directories". Black-box reference:
    // `allow: ["Bash(tee:*)", "Edit"]` refuses a tee one level above the
    // checkout, exactly as `allow: ["Bash(tee:*)"]` alone does.
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const tool_wide = [_][]const u8{ "Edit", "Edit(*)", "Write", "*" };
    for (tool_wide) |rule| {
        var store = try storeWith(&.{.{ .allow, rule }});
        defer store.deinit();
        const finding = try judgeCommand(testing.allocator, "/repo", &.{}, &store, "echo hi | tee /elsewhere/out/out.log", &scratch);
        try testing.expect(finding != null);
    }
}

test "a deny or ask rule over the destination leaves the floor standing" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const non_allow = [_]permission_rules.Action{ .deny, .ask };
    for (non_allow) |action| {
        var store = try storeWith(&.{.{ action, "Edit(//elsewhere/out/**)" }});
        defer store.deinit();
        const finding = try judgeCommand(testing.allocator, "/repo", &.{}, &store, "echo hi | tee /elsewhere/out/out.log", &scratch);
        try testing.expect(finding != null);
    }

    // And a deny outranks an allow over the same path, as everywhere else.
    var both = try storeWith(&.{
        .{ .allow, "Edit(//elsewhere/out/**)" },
        .{ .deny, "Edit(//elsewhere/out/out.log)" },
    });
    defer both.deinit();
    const denied = try judgeCommand(testing.allocator, "/repo", &.{}, &both, "echo hi | tee /elsewhere/out/out.log", &scratch);
    try testing.expect(denied != null);
}

test "an Edit allow rule does not stand the floor down for a protected path" {
    // "Some calls still aren't pre-approved, such as writes to protected
    // paths." The floor holds over credential and shell-startup material
    // whatever rule names it, which is the same carve-out the file tools'
    // bare-name grant has.
    var store = try storeWith(&.{
        .{ .allow, "Edit(//home/u/.ssh/**)" },
        .{ .allow, "Edit(//home/u/.aws/**)" },
    });
    defer store.deinit();

    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const cases = [_][]const u8{
        "echo key | tee /home/u/.ssh/authorized_keys",
        "cp notes.txt /home/u/.aws/credentials",
    };
    for (cases) |command| {
        const finding = try judgeCommand(testing.allocator, "/repo", &.{}, &store, command, &scratch);
        try testing.expect(finding != null);
    }
}
