const std = @import("std");

/// Per-command exit-code interpretation, ported from
/// claude-code-main/src/tools/BashTool/commandSemantics.ts.
///
/// Several POSIX tools use exit codes to convey informational outcomes
/// rather than errors. The most common offenders:
///
///   grep / rg : exit 1 -> "no matches found" (NOT an error)
///   find      : exit 1 -> "some directories were inaccessible" (partial)
///   diff      : exit 1 -> "files differ" (the whole point of running diff!)
///   test / [  : exit 1 -> "condition is false" (the whole point of test!)
///
/// zcode's bash card renderer used to flag any non-zero exit as an
/// error, which produced a flood of red "tool reported an error" cards
/// on perfectly successful searches and conditionals. This module
/// classifies the exit code based on the command name extracted from
/// the bash trace, returning a tuple of (is_error, optional message).
///
/// Pure data + a couple of tiny string-prefix helpers; no allocator
/// required. Callers can call this from any rendering pass that has
/// the command line and exit code in hand.
pub const Result = struct {
    is_error: bool,
    /// Optional informational message that callers may append to a
    /// warning/info footer when the exit code was non-zero but not an
    /// error (e.g. "no matches found" for grep exit 1). Lives in
    /// rodata so callers do not need to free it.
    message: ?[]const u8,
};

pub fn interpret(command: []const u8, exit_code: i32) Result {
    const base = extractBaseCommand(command);
    if (base.len == 0) return defaultSemantic(exit_code);

    // tools-reference, "Output limits": "A command that exits 1 counts as a
    // valid result for the Bash tool only when Claude Code recognizes exit
    // code 1 as a benign outcome for that command: `grep`, `rg`, `egrep`,
    // `fgrep`, `find`, `diff`, `test`, and `[`, plus `git diff` and `git
    // grep`." That is the authoritative list, and it is deliberately NARROWER
    // than intuition: the same sentence goes on to name three commands whose
    // exit 1 is just as informational and still counts as a failure -- "no
    // matches for `pgrep` and `jq -e`, files that differ for `cmp`" -- so
    // those must NOT be added here on the grounds that they look alike.
    if (eql(base, "git")) {
        const sub = subcommandOf(command);
        if (eql(sub, "diff")) {
            return .{
                .is_error = exit_code >= 2,
                .message = if (exit_code == 1) "files differ" else null,
            };
        }
        if (eql(sub, "grep")) {
            return .{
                .is_error = exit_code >= 2,
                .message = if (exit_code == 1) "no matches found" else null,
            };
        }
        return defaultSemantic(exit_code);
    }
    if (eql(base, "grep") or eql(base, "rg") or eql(base, "egrep") or eql(base, "fgrep")) {
        return .{
            .is_error = exit_code >= 2,
            .message = if (exit_code == 1) "no matches found" else null,
        };
    }
    if (eql(base, "find")) {
        return .{
            .is_error = exit_code >= 2,
            .message = if (exit_code == 1) "some directories were inaccessible" else null,
        };
    }
    if (eql(base, "diff")) {
        return .{
            .is_error = exit_code >= 2,
            .message = if (exit_code == 1) "files differ" else null,
        };
    }
    if (eql(base, "test") or eql(base, "[")) {
        return .{
            .is_error = exit_code >= 2,
            .message = if (exit_code == 1) "condition is false" else null,
        };
    }

    return defaultSemantic(exit_code);
}

fn defaultSemantic(exit_code: i32) Result {
    return .{
        .is_error = exit_code != 0,
        .message = null,
    };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Heuristically extract the base command name from a possibly
/// piped or chained shell command line. The reference uses a full
/// splitCommand_DEPRECATED parser; zcode uses a simpler "last
/// segment after | / && / ; , and then the first word" because the
/// pipe-end command is the one whose exit code the shell returns.
///
/// Examples:
///   "grep foo file.txt"           -> "grep"
///   "cat foo.txt | grep bar"      -> "grep"
///   "ls && diff a b"              -> "diff"
///   "ls; rm -rf /tmp"             -> "rm"
///
/// Limitations:
///   - Quoted segments containing pipes (e.g. `echo "a|b" | grep`) are
///     handled correctly because we honour single/double quotes.
///   - Subshell exits (`(cmd1; cmd2)`) defer to whatever's at the end
///     of the outer command line, which is still the right answer for
///     the visible exit code.
pub fn extractBaseCommand(command: []const u8) []const u8 {
    if (command.len == 0) return "";

    // Find the last unquoted segment separator. Walk forward so we can
    // handle quotes correctly; the last separator we see wins.
    var i: usize = 0;
    var last_break: usize = 0;
    var in_single = false;
    var in_double = false;
    while (i < command.len) : (i += 1) {
        const c = command[i];
        if (in_single) {
            if (c == '\'') in_single = false;
            continue;
        }
        if (in_double) {
            if (c == '"' and (i == 0 or command[i - 1] != '\\')) in_double = false;
            continue;
        }
        switch (c) {
            '\'' => in_single = true,
            '"' => in_double = true,
            '|' => {
                // Skip || (logical or)
                if (i + 1 < command.len and command[i + 1] == '|') {
                    last_break = i + 2;
                    i += 1;
                } else {
                    last_break = i + 1;
                }
            },
            ';' => last_break = i + 1,
            '&' => {
                // && counts; single & is background which we still want to follow
                if (i + 1 < command.len and command[i + 1] == '&') {
                    last_break = i + 2;
                    i += 1;
                }
            },
            else => {},
        }
    }

    return nthWord(command[last_break..], 0);
}

/// The word after the base command in the final segment -- `git diff` -> `diff`
/// -- so a two-word carveout entry can be recognised. `""` when the segment
/// has no second word.
///
/// This deliberately does NOT skip flags: `git -C /repo diff` yields `-C`, not
/// `diff`, so it falls out of the carveout and a non-zero exit is treated as a
/// failure. Fail-closed is the right direction here, because the consequence of
/// a wrong "benign" verdict is a failed command being passed off as output.
pub fn subcommandOf(command: []const u8) []const u8 {
    if (command.len == 0) return "";
    const base = extractBaseCommand(command);
    if (base.len == 0) return "";
    // `base` is a slice of `command`, so the rest of its segment starts
    // immediately after it.
    const offset = (@intFromPtr(base.ptr) - @intFromPtr(command.ptr)) + base.len;
    return nthWord(command[offset..], 0);
}

/// Word `n` (0-based) of `text`, skipping runs of spaces and tabs. `""` when
/// there is no such word.
fn nthWord(text: []const u8, n: usize) []const u8 {
    var start: usize = 0;
    var seen: usize = 0;
    while (true) {
        while (start < text.len and (text[start] == ' ' or text[start] == '\t')) : (start += 1) {}
        var end = start;
        while (end < text.len and text[end] != ' ' and text[end] != '\t' and text[end] != '\n') : (end += 1) {}
        if (end <= start) return "";
        if (seen == n) return text[start..end];
        seen += 1;
        start = end;
    }
}

const testing = std.testing;

test "extractBaseCommand returns first word of simple command" {
    try testing.expectEqualStrings("grep", extractBaseCommand("grep foo bar"));
    try testing.expectEqualStrings("ls", extractBaseCommand("ls -la"));
    try testing.expectEqualStrings("git", extractBaseCommand("git status"));
}

test "extractBaseCommand follows pipes to final segment" {
    try testing.expectEqualStrings("grep", extractBaseCommand("cat file.txt | grep foo"));
    try testing.expectEqualStrings("wc", extractBaseCommand("ls -la | grep src | wc -l"));
}

test "extractBaseCommand follows && / ; chains" {
    try testing.expectEqualStrings("diff", extractBaseCommand("ls && diff a b"));
    try testing.expectEqualStrings("rm", extractBaseCommand("ls; rm -rf /tmp"));
}

test "extractBaseCommand respects quoted pipes" {
    try testing.expectEqualStrings("echo", extractBaseCommand("echo \"a|b\""));
    try testing.expectEqualStrings("echo", extractBaseCommand("echo 'a|b|c'"));
}

test "extractBaseCommand returns empty for empty or whitespace input" {
    try testing.expectEqualStrings("", extractBaseCommand(""));
    try testing.expectEqualStrings("", extractBaseCommand("   "));
}

test "interpret grep exit 1 is not an error" {
    const r = interpret("grep foo *.zig", 1);
    try testing.expect(!r.is_error);
    try testing.expect(r.message != null);
    try testing.expectEqualStrings("no matches found", r.message.?);
}

test "interpret rg exit 1 is not an error" {
    const r = interpret("rg --type zig foo", 1);
    try testing.expect(!r.is_error);
    try testing.expectEqualStrings("no matches found", r.message.?);
}

test "interpret grep exit 2 IS an error" {
    const r = interpret("grep foo missing.txt", 2);
    try testing.expect(r.is_error);
    try testing.expect(r.message == null);
}

test "interpret: the documented carveout list, in full" {
    // tools-reference, "Output limits": "`grep`, `rg`, `egrep`, `fgrep`,
    // `find`, `diff`, `test`, and `[`, plus `git diff` and `git grep`."
    // Exit 1 from each is a result, not a failure.
    const carved = [_][]const u8{
        "grep x f",
        "rg x",
        "egrep 'a|b' f",
        "fgrep x f",
        "find . -x",
        "diff a b",
        "test -f f",
        "[ -f f ]",
        "git diff",
        "git grep x",
        "git diff --staged HEAD",
    };
    for (carved) |cmd| {
        try testing.expect(!interpret(cmd, 1).is_error);
        // "Exit codes of 2 or higher fail even for those commands."
        try testing.expect(interpret(cmd, 2).is_error);
    }
}

test "interpret: commands the docs deliberately leave OUT of the carveout" {
    // Same sentence, naming what still counts as a failure even though its
    // exit 1 is informational: "no matches for `pgrep` and `jq -e`, files
    // that differ for `cmp`". A carveout that "looks right" is how this list
    // drifts, so the exclusions are pinned too.
    const excluded = [_][]const u8{ "pgrep zcode", "jq -e .x f.json", "cmp a b", "git status", "git log" };
    for (excluded) |cmd| try testing.expect(interpret(cmd, 1).is_error);
}

test "subcommandOf reads the word after the base command" {
    try testing.expectEqualStrings("diff", subcommandOf("git diff"));
    try testing.expectEqualStrings("grep", subcommandOf("git grep -n x"));
    try testing.expectEqualStrings("", subcommandOf("git"));
    try testing.expectEqualStrings("", subcommandOf(""));
    // Follows the pipeline to the final segment, same as extractBaseCommand.
    try testing.expectEqualStrings("diff", subcommandOf("ls && git diff a b"));
}

test "interpret diff exit 1 means files differ" {
    const r = interpret("diff a.txt b.txt", 1);
    try testing.expect(!r.is_error);
    try testing.expectEqualStrings("files differ", r.message.?);
}

test "interpret find exit 1 is partial success" {
    const r = interpret("find / -name foo", 1);
    try testing.expect(!r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.message.?, "inaccessible") != null);
}

test "interpret test exit 1 is condition false" {
    const r = interpret("test -f foo.txt", 1);
    try testing.expect(!r.is_error);
    try testing.expectEqualStrings("condition is false", r.message.?);
}

test "interpret unknown command falls back to default" {
    const r = interpret("kubectl get pods", 1);
    try testing.expect(r.is_error);
    try testing.expect(r.message == null);
}

test "interpret zero exit is never an error" {
    try testing.expect(!interpret("anything", 0).is_error);
    try testing.expect(!interpret("grep foo bar", 0).is_error);
    try testing.expect(!interpret("diff a b", 0).is_error);
}

test "interpret follows pipes to last command" {
    // Even though grep's exit is 1, the pipeline's exit code is wc's.
    // wc's default semantic treats 1 as error. Confirms we route by the
    // final command, not the first.
    const r = interpret("grep foo bar | wc -l", 1);
    try testing.expect(r.is_error);
}
