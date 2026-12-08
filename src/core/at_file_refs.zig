const std = @import("std");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const env_mod = @import("env.zig");
const permission_rules = @import("permission_rules.zig");

/// Maximum bytes read per referenced file. Anything larger is
/// truncated with a hint so the model can issue a targeted Read
/// call if it needs more. This mirrors the 256 KiB cap the Read
/// tool uses -- we don't want `@huge-log.txt` to blow the request
/// budget just because the user typo'd a filename they thought
/// was small.
pub const MAX_FILE_BYTES: usize = 256 * 1024;

/// Absolute per-request cap on how many @file references we will
/// expand. Ported from claude-code-main/src/utils/mentions/
/// parseAtMentions.ts which bounds expansion to prevent a message
/// like `@a @b @c ... @z` from silently pulling in 26 files.
pub const MAX_REFS_PER_MESSAGE: usize = 25;

/// The documented fleet-wide kill switch for this whole feature.
/// env-vars: "`CLAUDE_CODE_DISABLE_FILE_MENTIONS` | Set to `1` to stop
/// Claude Code from expanding `@` mentions of files and directories.
/// Claude instead gets the mentioned paths with a note to read them using
/// its file tools."
///
/// It belongs here rather than at a call site because every surface that
/// inlines a mentioned file goes through `expand` -- the locally typed
/// `@path` and the selection a connected IDE pushes
/// (`core/ide_at_mention.zig`) -- and a switch wired at one of them is a
/// switch the other ignores.
///
/// A project or local settings `env` block cannot set it: the name is in
/// the `CLAUDE_CODE_*` family `core/config_parse.zig`'s
/// `isPrivilegedEnvName` holds back from repo-supplied settings, which is
/// what "Ignored in project and local settings" asks for.
pub const DISABLE_FILE_MENTIONS_ENV = "CLAUDE_CODE_DISABLE_FILE_MENTIONS";

/// The second documented switch over this same path, one scope wider.
/// env-vars: "`CLAUDE_CODE_DISABLE_ATTACHMENTS` | Set to `1` to disable
/// attachment processing. File mentions with `@` syntax are sent as plain
/// text instead of being expanded into file content."
///
/// It differs from `CLAUDE_CODE_DISABLE_FILE_MENTIONS` in SCOPE, not in
/// effect on a mention: one names the `@` feature, the other names
/// attachment processing as a whole and spells out the `@` consequence in
/// the same sentence. So an operator who sets either one and still gets the
/// mentioned file's bytes in the request body has had file content sent that
/// they explicitly asked to withhold -- which is why both names resolve to
/// the one predicate below rather than to two gates that can disagree.
///
/// Like its sibling it is "Ignored in project and local settings": the name
/// is in the `CLAUDE_CODE_*` family `core/config_parse.zig`'s
/// `isPrivilegedEnvName` holds back from a repo-supplied settings `env`
/// block, so a checked-out repository cannot change how the session reads
/// the user's own prompt in either direction.
pub const DISABLE_ATTACHMENTS_ENV = "CLAUDE_CODE_DISABLE_ATTACHMENTS";

/// Which documented switch is holding `@path` expansion off for this
/// session, or null when none is. Named rather than boolean so the notice the
/// model receives can cite the variable the operator actually set; a session
/// with both set reports the narrower, feature-named one first because that
/// is the one whose name explains the behaviour.
///
/// Read on every `expand` rather than cached, so the SDK's
/// `update_environment_variables` message (`core/env.zig` overrides) can flip
/// it mid-session like every other env-gated behaviour.
pub fn mentionsDisabledBy() ?[]const u8 {
    if (env_mod.isEnvTruthy(DISABLE_FILE_MENTIONS_ENV)) return DISABLE_FILE_MENTIONS_ENV;
    if (env_mod.isEnvTruthy(DISABLE_ATTACHMENTS_ENV)) return DISABLE_ATTACHMENTS_ENV;
    return null;
}

/// True when either documented switch turns `@path` expansion off for this
/// session.
pub fn mentionsDisabled() bool {
    return mentionsDisabledBy() != null;
}

/// Result of preprocessing a user message for `@path` file
/// references. If any references were found and expanded, `rewritten`
/// is an allocated copy of the prompt with inlined file blocks
/// prepended. If no references were found (or all were skipped
/// because the path didn't resolve), `rewritten` is null and the
/// caller should use the original prompt unchanged.
///
/// `denied_count` and `disabled` report the two gates separately from the
/// ordinary "path did not resolve" skips, so a caller (and a test) can tell
/// "nothing matched" from "a rule or the kill switch refused it".
pub const Expansion = struct {
    rewritten: ?[]u8,
    expanded_count: usize,
    skipped_count: usize,
    /// Mentions dropped because a `Read` deny rule covers the path, or
    /// because its deny status could not be settled. Counted in
    /// `skipped_count` too.
    denied_count: usize = 0,
    /// True when one of the documented kill switches
    /// (`CLAUDE_CODE_DISABLE_FILE_MENTIONS`,
    /// `CLAUDE_CODE_DISABLE_ATTACHMENTS`) was in force, so no mentioned file
    /// was opened at all.
    disabled: bool = false,

    pub fn deinit(self: *Expansion, allocator: std.mem.Allocator) void {
        if (self.rewritten) |r| allocator.free(r);
        self.rewritten = null;
    }
};

/// True when `read_rules` refuses a read of `abs_path`, so the mention must
/// not be expanded.
///
/// Documented (permissions, "What `Read` and `Edit` rules cover"): "Claude
/// makes a best-effort attempt to apply `Read(path)` deny rules to all
/// built-in tools that read files like Grep and Glob. It makes the same
/// attempt to apply `Read(path)` deny rules to `@file` mentions in your
/// prompts and to the selection and open-file context that a connected IDE
/// shares with Claude."
///
/// This is the one file-reading surface with no tool call behind it: the
/// bytes are inlined BEFORE the first model request, so a deny rule
/// enforced only in the tool layer leaks the file in the very first body
/// sent, with no refusal the model or the user ever sees.
///
/// Fail closed. `abs_path` must be the absolute path `expand` will actually
/// open -- `Store.readDeniesPath` canonicalizes it through symlinks before
/// matching, so a planted link cannot walk around a rule.
///
/// A path that never became absolute cannot be settled against a rule like
/// `Read(./notes.txt)`: the store's `resolveLexical` returns null outright
/// for a relative anchor, so the pattern match degrades to the raw text and
/// a `..` or a symlink could walk around the rule. Such a path is refused
/// -- but only when the store actually holds a `Read`-family `deny`/`ask`
/// rule that could bite (`anyFileRuleCouldMatch`). With no such rule there
/// is nothing for the mention to run into, and refusing anyway would turn
/// the whole feature off for a session whose cwd happens to be relative
/// (`--cwd sub`) rather than enforce anything. That is the fail-closed
/// direction only in appearance; silently dropping every mention of a
/// session with an empty rule set protects nothing.
///
/// In production this arm is unreachable: `config_parse`'s
/// `resolveWorkingDirectory` absolutizes the session cwd before anything
/// sees it, so `resolveInsideWorkspace` always yields an absolute path. It
/// stays as a backstop for any future caller that does not.
///
/// A null store means the caller has no rule store at all (unit tests, the
/// orphan-discovery path in `main.zig`); there are then no rules in the
/// process for anything to violate. Every production caller passes the
/// session's real store.
fn readMentionDenied(
    read_rules: ?*const permission_rules.Store,
    cwd: []const u8,
    abs_path: []const u8,
) bool {
    const rules = read_rules orelse return false;
    if (!std.fs.path.isAbsolute(abs_path)) return rules.anyFileRuleCouldMatch(cwd, .read);
    return rules.readDeniesPath(cwd, abs_path);
}

/// Preprocess `prompt` for `@path` file references. Ports the
/// @-mention feature from claude-code-main/src/utils/mentions/
/// parseAtMentions.ts:
///
///   - Walks the prompt looking for `@` tokens that form a valid
///     file path (letters/digits/dot/slash/dash/underscore).
///   - Skips tokens that look like email addresses (anything with
///     a second `@` or preceded by `[a-z0-9]` immediately before).
///   - Resolves each path against `cwd`. Files outside the
///     workspace are silently dropped (not a security issue per
///     se, but the UX goal here is "inline the file the user is
///     looking at in their editor", and files outside cwd are
///     usually references to system paths the model doesn't need).
///   - Reads up to MAX_FILE_BYTES per file. Larger files get a
///     truncation notice.
///   - Caps the total number of expansions at MAX_REFS_PER_MESSAGE.
///   - Prepends a block per expanded file in the form:
///
///     <file path="rel/path">
///     ... contents ...
///     </file>
///
///     followed by the original prompt verbatim (so `@foo.zig` is
///     still visible in the message for the model's benefit).
///
/// Two gates sit in front of all of that, and they live here rather than
/// at a call site because `core/ide_at_mention.zig` reaches this same
/// function and the docs cover the IDE-pushed selection in the same
/// sentence as a typed mention:
///
///   - `CLAUDE_CODE_DISABLE_FILE_MENTIONS` or
///     `CLAUDE_CODE_DISABLE_ATTACHMENTS` (see `mentionsDisabledBy`): no
///     mentioned file is opened at all. The model gets the mentioned
///     paths and a note to read them with its file tools instead, which
///     is what env-vars documents for both.
///   - `read_rules` (see `readMentionDenied`): a `Read` deny rule on a
///     mentioned path drops that mention before the file is opened.
///
/// Either way a dropped mention leaves the literal `@token` standing in
/// the prompt; neither gate can fail the turn.
///
/// `read_rules` is the run's permission-rule store. Null means the caller
/// has no store (unit tests, orphan discovery); every production caller
/// passes the session's real one.
///
/// Returns the expansion metadata. `expansion.rewritten == null`
/// means there was nothing to expand -- use the original prompt.
pub fn expand(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    prompt: []const u8,
    read_rules: ?*const permission_rules.Store,
) !Expansion {
    var expansion = Expansion{
        .rewritten = null,
        .expanded_count = 0,
        .skipped_count = 0,
    };

    const refs = try collectRefs(allocator, prompt);
    defer allocator.free(refs);

    if (refs.len == 0) return expansion;

    if (mentionsDisabledBy()) |switch_name|
        return unexpandedNotice(allocator, cwd, prompt, refs, read_rules, switch_name);

    var blocks = std_io.StringBuilder.init(allocator);
    defer blocks.deinit();

    for (refs) |ref| {
        if (expansion.expanded_count + expansion.skipped_count >= MAX_REFS_PER_MESSAGE) break;

        const resolved = resolveInsideWorkspace(allocator, cwd, ref) catch {
            expansion.skipped_count += 1;
            continue;
        };
        defer allocator.free(resolved);

        // Before the open, not after: the deny arm must never touch the
        // bytes it is refusing.
        if (readMentionDenied(read_rules, cwd, resolved)) {
            expansion.skipped_count += 1;
            expansion.denied_count += 1;
            continue;
        }

        const file_contents = readIfExists(allocator, resolved) catch {
            expansion.skipped_count += 1;
            continue;
        };
        const fc = file_contents orelse {
            expansion.skipped_count += 1;
            continue;
        };
        defer allocator.free(fc.bytes);

        try blocks.writer().print("<file path=\"{s}\">\n", .{ref});
        try blocks.writer().writeAll(fc.bytes);
        if (blocks.items().len > 0 and blocks.items()[blocks.items().len - 1] != '\n') {
            try blocks.append('\n');
        }
        if (fc.truncated) {
            try blocks.writer().print(
                "... [truncated at {d} bytes -- use Read with offset/limit for more] ...\n",
                .{MAX_FILE_BYTES},
            );
        }
        try blocks.writer().writeAll("</file>\n\n");
        expansion.expanded_count += 1;
    }

    if (expansion.expanded_count == 0) return expansion;

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try out.writer().writeAll(blocks.items());
    try out.writer().writeAll(prompt);
    expansion.rewritten = try out.toOwnedSlice();
    return expansion;
}

/// The kill-switch arm: name the mentioned paths and tell the model to read
/// them with its file tools, without opening any of them. env-vars: "Claude
/// instead gets the mentioned paths with a note to read them using its file
/// tools."
///
/// `switch_name` is the variable `mentionsDisabledBy` found in force, cited
/// in the notice so a user reading the transcript can see which setting
/// withheld the bytes. Both documented switches take this same arm: they
/// differ in what else they cover, not in what a mention becomes.
///
/// A path a `Read` deny rule covers is left out of the note entirely --
/// pointing the model at a file the Read tool will refuse is a round trip
/// that can only end in a refusal, and the rule is the stronger statement
/// of the two. Paths that resolve outside the workspace are left out for
/// the same reason `expand` drops them.
///
/// The notice is PREPENDED and the prompt follows verbatim, exactly as the
/// `<file>` blocks are, so the literal `@token` the user typed still stands
/// in the message. `expanded_count` stays 0: nothing was expanded, which is
/// what a caller testing "did a file get inlined" is asking.
fn unexpandedNotice(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    prompt: []const u8,
    refs: []const []const u8,
    read_rules: ?*const permission_rules.Store,
    switch_name: []const u8,
) !Expansion {
    var expansion = Expansion{
        .rewritten = null,
        .expanded_count = 0,
        .skipped_count = 0,
        .disabled = true,
    };

    var listed = std_io.StringBuilder.init(allocator);
    defer listed.deinit();
    var listed_count: usize = 0;

    for (refs) |ref| {
        if (listed_count >= MAX_REFS_PER_MESSAGE) break;

        const resolved = resolveInsideWorkspace(allocator, cwd, ref) catch {
            expansion.skipped_count += 1;
            continue;
        };
        defer allocator.free(resolved);

        if (readMentionDenied(read_rules, cwd, resolved)) {
            expansion.skipped_count += 1;
            expansion.denied_count += 1;
            continue;
        }

        // De-duplicate: `@a.txt and @a.txt` is one path to read.
        if (alreadyListed(listed.items(), ref)) continue;

        try listed.writer().print("- {s}\n", .{ref});
        listed_count += 1;
    }

    if (listed_count == 0) return expansion;

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try out.writer().print(
        \\<system-reminder>
        \\Expansion of `@` file mentions is turned off for this session
        \\({s}), so the contents of the paths
        \\mentioned below are NOT attached. Use your file tools to read any
        \\of them you need:
        \\
    , .{switch_name});
    try out.writer().writeAll(listed.items());
    try out.writer().writeAll("</system-reminder>\n\n");
    try out.writer().writeAll(prompt);
    expansion.rewritten = try out.toOwnedSlice();
    return expansion;
}

/// Is `ref` already a line of the `- path\n` list built so far?
fn alreadyListed(listed: []const u8, ref: []const u8) bool {
    var lines = std.mem.splitScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        if (line.len < 2) continue;
        if (std.mem.eql(u8, line[2..], ref)) return true;
    }
    return false;
}

const FileContents = struct { bytes: []u8, truncated: bool };

fn readIfExists(allocator: std.mem.Allocator, abs_path: []const u8) !?FileContents {
    const stat = std.Io.Dir.cwd().statFile(rt.io, abs_path, .{}) catch |err| switch (err) {
        error.FileNotFound,
        error.BadPathName,
        error.NameTooLong,
        error.AccessDenied,
        => return null,
        else => return err,
    };
    if (stat.kind != .file) return null;

    const file = std.Io.Dir.cwd().openFile(rt.io, abs_path, .{}) catch return null;
    defer file.close(rt.io);

    const total_size = stat.size;
    const read_size = @min(total_size, MAX_FILE_BYTES);
    const bytes = try allocator.alloc(u8, @intCast(read_size));
    errdefer allocator.free(bytes);
    const n = try file.readPositionalAll(rt.io, bytes, 0);

    // Sniff for binary content. @-mentioning a PNG or a zip just
    // clutters the message with replacement characters, so we drop
    // those the same way the Read tool does.
    if (containsBinaryBytes(bytes[0..n])) {
        return null;
    }

    return FileContents{
        .bytes = bytes[0..n],
        .truncated = total_size > MAX_FILE_BYTES,
    };
}

fn containsBinaryBytes(bytes: []const u8) bool {
    const scan_len = @min(bytes.len, 4096);
    var nul_count: usize = 0;
    for (bytes[0..scan_len]) |b| {
        if (b == 0) nul_count += 1;
        if (nul_count >= 1) return true;
    }
    return false;
}

/// Resolve `ref` against `cwd` and ensure the result is inside the
/// workspace. Returns an allocated absolute path on success; errors
/// if the resolved path escapes `cwd` via `..`, is an absolute path
/// outside the workspace, or has any other normalization failure.
///
/// Why the inside-workspace check: `@/etc/passwd` in a message is
/// almost certainly a typo or a prompt-injection attempt. Legit
/// workspace refs are always relative or under cwd.
fn resolveInsideWorkspace(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    ref: []const u8,
) ![]u8 {
    if (ref.len == 0) return error.InvalidPath;
    // Reject absolute paths and `..`-heavy traversals outright.
    if (ref[0] == '/') return error.InvalidPath;

    const joined = try std.fs.path.resolve(allocator, &.{ cwd, ref });
    errdefer allocator.free(joined);

    // The resolved path must start with cwd (with a path separator
    // or be cwd itself). Otherwise the ref used `..` to escape.
    if (!std.mem.startsWith(u8, joined, cwd)) return error.InvalidPath;
    if (joined.len > cwd.len and joined[cwd.len] != '/' and joined[cwd.len] != 0) {
        return error.InvalidPath;
    }
    return joined;
}

/// Walk `prompt` and collect every `@path` token that looks like a
/// file reference. Returned slice is owned by the caller and the
/// strings inside point into `prompt` (so no per-entry free).
fn collectRefs(allocator: std.mem.Allocator, prompt: []const u8) ![][]const u8 {
    var out = std.array_list.Managed([]const u8).init(allocator);
    errdefer out.deinit();

    var i: usize = 0;
    while (i < prompt.len) {
        // Find next '@'.
        const at = std.mem.indexOfScalarPos(u8, prompt, i, '@') orelse break;

        // Skip email-style: `foo@bar.com` has an alphanumeric char
        // immediately before the @. Legit file refs come after
        // whitespace, start of string, or punctuation.
        const ok_prev = at == 0 or isBoundary(prompt[at - 1]);
        if (!ok_prev) {
            i = at + 1;
            continue;
        }

        // Scan the token after '@'. Accept letters, digits, and the
        // path chars `/`, `.`, `-`, `_`. Stop at any other byte.
        var end = at + 1;
        while (end < prompt.len and isPathChar(prompt[end])) : (end += 1) {}

        // Token must contain at least one letter/digit -- otherwise
        // `@@` or `@-` style noise slips through.
        if (end == at + 1) {
            i = at + 1;
            continue;
        }

        const token = prompt[at + 1 .. end];

        // Skip email-ish: a second `@` inside the token (e.g.
        // `@user@host`) or a TLD-only pattern.
        if (std.mem.indexOfScalar(u8, token, '@') != null) {
            i = end;
            continue;
        }

        // Require at least one `/` or a known file extension so we
        // don't accidentally match `@username` style mentions. We
        // allow a dotted filename at cwd root (`@main.zig`) too.
        if (hasSlashOrDottedExtension(token)) {
            try out.append(token);
        }
        i = end;
    }

    return out.toOwnedSlice();
}

fn isBoundary(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or
        c == '(' or c == '[' or c == '{' or c == ',' or c == ';' or
        c == ':' or c == '"' or c == '\'' or c == '`';
}

fn isPathChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or
        c == '/' or c == '.' or c == '-' or c == '_';
}

fn hasSlashOrDottedExtension(token: []const u8) bool {
    if (std.mem.indexOfScalar(u8, token, '/') != null) return true;
    // Dotted name: `main.zig`, `foo.rs`, `README.md` etc.
    const last_dot = std.mem.lastIndexOfScalar(u8, token, '.') orelse return false;
    if (last_dot == 0 or last_dot == token.len - 1) return false;
    // Filter out trailing punctuation like `file.zig.` which dot-scan
    // accepts but shouldn't.
    const after_dot = token[last_dot + 1 ..];
    // The extension must be 1-16 letters/digits -- matches real file
    // extensions and skips `.` heavy version strings.
    if (after_dot.len == 0 or after_dot.len > 16) return false;
    for (after_dot) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9'))) return false;
    }
    return true;
}

// --- Tests ---

const testing = std.testing;

test "expand returns null rewritten when prompt has no @refs" {
    const cwd = ".";
    var exp = try expand(testing.allocator, cwd, "explain the architecture", null);
    defer exp.deinit(testing.allocator);
    try testing.expect(exp.rewritten == null);
    try testing.expectEqual(@as(usize, 0), exp.expanded_count);
}

test "expand inlines a real file referenced by @path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "notes.md",
        .data = "# Project notes\nThis is a test file.\n",
    });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var exp = try expand(testing.allocator, cwd, "look at @notes.md please", null);
    defer exp.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), exp.expanded_count);
    const rewritten = exp.rewritten.?;
    try testing.expect(std.mem.indexOf(u8, rewritten, "<file path=\"notes.md\">") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "Project notes") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "</file>") != null);
    // Original prompt must still be appended.
    try testing.expect(std.mem.indexOf(u8, rewritten, "look at @notes.md please") != null);
}

test "expand inlines multiple files in one message" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "alpha content\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "b.txt", .data = "beta content\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var exp = try expand(testing.allocator, cwd, "compare @a.txt and @b.txt", null);
    defer exp.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), exp.expanded_count);
    const rewritten = exp.rewritten.?;
    try testing.expect(std.mem.indexOf(u8, rewritten, "alpha content") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "beta content") != null);
}

test "expand resolves paths with subdirectories" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "src/core");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "src/core/util.zig", .data = "pub fn util() void {}\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var exp = try expand(testing.allocator, cwd, "review @src/core/util.zig", null);
    defer exp.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), exp.expanded_count);
    const rewritten = exp.rewritten.?;
    try testing.expect(std.mem.indexOf(u8, rewritten, "pub fn util") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "src/core/util.zig") != null);
}

test "expand skips email-like @user@host tokens" {
    const cwd = ".";
    var exp = try expand(testing.allocator, cwd, "ping @alice@example.com about the PR", null);
    defer exp.deinit(testing.allocator);
    // No real file, nothing expanded, nothing skipped-as-file either.
    try testing.expectEqual(@as(usize, 0), exp.expanded_count);
}

test "expand skips @username style mentions without slash or extension" {
    const cwd = ".";
    var exp = try expand(testing.allocator, cwd, "@bob can you review this?", null);
    defer exp.deinit(testing.allocator);
    try testing.expect(exp.rewritten == null);
}

test "expand refuses to leave the workspace via .. traversal" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create the inner workspace and a sibling "secret" file.
    try tmp.dir.createDirPath(rt.io, "workspace");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "workspace/inside.txt", .data = "hi\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "secret.txt", .data = "top-secret\n" });
    const workspace_cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "workspace");
    defer testing.allocator.free(workspace_cwd);

    // @../secret.txt must NOT expand.
    var exp = try expand(testing.allocator, workspace_cwd, "show @../secret.txt", null);
    defer exp.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), exp.expanded_count);
}

test "expand refuses absolute paths" {
    const cwd = ".";
    var exp = try expand(testing.allocator, cwd, "inspect @/etc/passwd", null);
    defer exp.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), exp.expanded_count);
}

test "expand truncates files larger than MAX_FILE_BYTES" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create a file slightly larger than the cap.
    const big_size = MAX_FILE_BYTES + 1024;
    const big = try testing.allocator.alloc(u8, big_size);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, idx| b.* = @intCast(('a' + (idx % 26)));
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "big.txt", .data = big });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var exp = try expand(testing.allocator, cwd, "read @big.txt", null);
    defer exp.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), exp.expanded_count);
    const rewritten = exp.rewritten.?;
    try testing.expect(std.mem.indexOf(u8, rewritten, "truncated at") != null);
}

test "expand drops refs to binary files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A "binary" file is detected by having a NUL byte in the first
    // 4 KiB. Give it enough structure to look like a real binary.
    const bin = [_]u8{ 0x7f, 'E', 'L', 'F', 0, 0, 0, 1, 2, 3, 4 };
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "prog", .data = &bin });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var exp = try expand(testing.allocator, cwd, "check @prog", null);
    defer exp.deinit(testing.allocator);
    // @prog has no extension so it shouldn't even be matched, but
    // if future matching logic changes this should still refuse.
    try testing.expect(exp.rewritten == null);
}

test "expand caps at MAX_REFS_PER_MESSAGE" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create MAX_REFS_PER_MESSAGE + 5 small files.
    var buf: [32]u8 = undefined;
    var prompt_buf = std_io.StringBuilder.init(testing.allocator);
    defer prompt_buf.deinit();
    try prompt_buf.writer().writeAll("inspect ");

    var i: usize = 0;
    while (i < MAX_REFS_PER_MESSAGE + 5) : (i += 1) {
        const name = try std.fmt.bufPrint(&buf, "f{d}.txt", .{i});
        try tmp.dir.writeFile(rt.io, .{ .sub_path = name, .data = "ok\n" });
        try prompt_buf.writer().print(" @{s}", .{name});
    }

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var exp = try expand(testing.allocator, cwd, prompt_buf.items(), null);
    defer exp.deinit(testing.allocator);

    try testing.expectEqual(MAX_REFS_PER_MESSAGE, exp.expanded_count);
}

test "expand silently ignores nonexistent files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // real file we expect to inline
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "real.txt", .data = "real\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var exp = try expand(testing.allocator, cwd, "compare @real.txt and @missing.txt", null);
    defer exp.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), exp.expanded_count);
    try testing.expectEqual(@as(usize, 1), exp.skipped_count);
}

test "hasSlashOrDottedExtension distinguishes filenames from usernames" {
    try testing.expect(hasSlashOrDottedExtension("main.zig"));
    try testing.expect(hasSlashOrDottedExtension("src/core/util.zig"));
    try testing.expect(hasSlashOrDottedExtension("README.md"));
    try testing.expect(hasSlashOrDottedExtension("a.txt"));
    try testing.expect(!hasSlashOrDottedExtension("bob"));
    try testing.expect(!hasSlashOrDottedExtension("mention"));
    // Trailing dot is not a valid extension.
    try testing.expect(!hasSlashOrDottedExtension("weird."));
    // Extension must be alphanumeric.
    try testing.expect(!hasSlashOrDottedExtension("foo.-bad"));
}

test "collectRefs respects boundary rules" {
    const refs = try collectRefs(testing.allocator, "see @src/main.zig and (not alice@example.com) plus @other.md!");
    defer testing.allocator.free(refs);
    try testing.expectEqual(@as(usize, 2), refs.len);
    try testing.expectEqualStrings("src/main.zig", refs[0]);
    try testing.expectEqualStrings("other.md", refs[1]);
}

// --- Gate tests (bench-r21) ------------------------------------------------
//
// The two things `expand` had none of: the documented
// `CLAUDE_CODE_DISABLE_FILE_MENTIONS` kill switch, and a `Read` deny-rule
// consult before a mentioned file is opened. Both are checked on the bytes
// `rewritten` carries, because that string IS the request body's user turn
// -- there is no tool call anywhere on this path to deny later.

test "bench-r21: CLAUDE_CODE_DISABLE_FILE_MENTIONS keeps the file out of the message" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.txt", .data = "PAYLOAD-DISABLED\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(DISABLE_FILE_MENTIONS_ENV, "1");
    try testing.expect(mentionsDisabled());

    var exp = try expand(testing.allocator, cwd, "Summarise @notes.txt in one line.", null);
    defer exp.deinit(testing.allocator);

    try testing.expect(exp.disabled);
    try testing.expectEqual(@as(usize, 0), exp.expanded_count);
    const rewritten = exp.rewritten.?;
    // The contents never reach the message...
    try testing.expect(std.mem.indexOf(u8, rewritten, "PAYLOAD-DISABLED") == null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "<file path=") == null);
    // ...but the path and the note telling the model to read it do, and the
    // user's literal `@token` still stands.
    try testing.expect(std.mem.indexOf(u8, rewritten, "CLAUDE_CODE_DISABLE_FILE_MENTIONS") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "- notes.txt\n") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "Summarise @notes.txt in one line.") != null);
}

test "bench-r21: the kill switch is off by default and truthy-only" {
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(DISABLE_ATTACHMENTS_ENV, "");
    try testing.expect(!mentionsDisabled());

    for ([_][]const u8{ "1", "true", "yes", "on" }) |truthy| {
        try env_mod.setOverride(DISABLE_FILE_MENTIONS_ENV, truthy);
        try testing.expect(mentionsDisabled());
    }
    // A defined-falsy or unrecognised value leaves expansion on, so a
    // `CLAUDE_CODE_DISABLE_FILE_MENTIONS=0` in a shell profile is not a
    // silent kill switch.
    for ([_][]const u8{ "0", "false", "no", "off", "", "maybe" }) |not_truthy| {
        try env_mod.setOverride(DISABLE_FILE_MENTIONS_ENV, not_truthy);
        try testing.expect(!mentionsDisabled());
    }
}

// --- CLAUDE_CODE_DISABLE_ATTACHMENTS (bench-r22) ---------------------------
//
// The second documented switch over this path. It had no reader at all, so an
// operator who set it got the mentioned file's bytes in the request body --
// file content they had explicitly asked to withhold. Asserted on `rewritten`
// for the same reason as its sibling: that string IS the user turn of the
// request, with no later tool call to deny.

test "bench-r22: CLAUDE_CODE_DISABLE_ATTACHMENTS sends the mention as plain text" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.txt", .data = "PAYLOAD-ATTACHOFF\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    // Only the attachments switch -- the file-mentions one must not be what
    // makes this pass.
    try env_mod.setOverride(DISABLE_FILE_MENTIONS_ENV, "");
    try env_mod.setOverride(DISABLE_ATTACHMENTS_ENV, "1");
    try testing.expect(mentionsDisabled());
    try testing.expectEqualStrings(DISABLE_ATTACHMENTS_ENV, mentionsDisabledBy().?);

    var exp = try expand(testing.allocator, cwd, "Summarise @notes.txt in one line.", null);
    defer exp.deinit(testing.allocator);

    try testing.expect(exp.disabled);
    try testing.expectEqual(@as(usize, 0), exp.expanded_count);
    const rewritten = exp.rewritten.?;
    try testing.expect(std.mem.indexOf(u8, rewritten, "PAYLOAD-ATTACHOFF") == null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "<file path=") == null);
    // The documented "names the paths with a note to read them with the file
    // tools instead" arm is shared, and the notice cites the switch that is
    // actually in force rather than its sibling.
    try testing.expect(std.mem.indexOf(u8, rewritten, DISABLE_ATTACHMENTS_ENV) != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, DISABLE_FILE_MENTIONS_ENV) == null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "- notes.txt\n") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "Summarise @notes.txt in one line.") != null);
}

test "bench-r22: the attachments switch is off by default and truthy-only" {
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(DISABLE_FILE_MENTIONS_ENV, "");
    try testing.expect(mentionsDisabledBy() == null);

    for ([_][]const u8{ "1", "true", "yes", "on" }) |truthy| {
        try env_mod.setOverride(DISABLE_ATTACHMENTS_ENV, truthy);
        try testing.expectEqualStrings(DISABLE_ATTACHMENTS_ENV, mentionsDisabledBy().?);
    }
    // A `CLAUDE_CODE_DISABLE_ATTACHMENTS=0` in a shell profile is not a silent
    // kill switch either.
    for ([_][]const u8{ "0", "false", "no", "off", "", "maybe" }) |not_truthy| {
        try env_mod.setOverride(DISABLE_ATTACHMENTS_ENV, not_truthy);
        try testing.expect(mentionsDisabledBy() == null);
    }

    // Both set is the narrower, feature-named switch in the notice.
    try env_mod.setOverride(DISABLE_FILE_MENTIONS_ENV, "1");
    try env_mod.setOverride(DISABLE_ATTACHMENTS_ENV, "1");
    try testing.expectEqualStrings(DISABLE_FILE_MENTIONS_ENV, mentionsDisabledBy().?);
}

test "bench-r22: both attachment switches are held back from a repo settings env block" {
    // "Ignored in project and local settings" is enforced by name family, not
    // by a per-variable list, so this pins that both names are in the family
    // `config_parse` refuses from a repo-supplied settings file. A rename or a
    // narrowing of that gate would otherwise silently hand a `git clone`
    // control over how the user's own prompt is read.
    const config_parse = @import("config_parse.zig");
    try testing.expect(config_parse.isPrivilegedEnvName(DISABLE_ATTACHMENTS_ENV));
    try testing.expect(config_parse.isPrivilegedEnvName(DISABLE_FILE_MENTIONS_ENV));
}

test "bench-r21: a Read deny rule drops the mention and leaves the @token" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.txt", .data = "PAYLOAD-DENIED\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "public.txt", .data = "PAYLOAD-PUBLIC\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var store = permission_rules.Store.init(testing.allocator);
    defer store.deinit();
    try store.addRule(.deny, .global, "Read", "./notes.txt", "", 0, "test");

    var exp = try expand(
        testing.allocator,
        cwd,
        "Compare @notes.txt with @public.txt side by side",
        &store,
    );
    defer exp.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), exp.denied_count);
    // The sibling with no rule against it still expands: the gate is a
    // per-path consult, not a switch that turns the feature off.
    try testing.expectEqual(@as(usize, 1), exp.expanded_count);
    const rewritten = exp.rewritten.?;
    try testing.expect(std.mem.indexOf(u8, rewritten, "PAYLOAD-DENIED") == null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "<file path=\"notes.txt\">") == null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "PAYLOAD-PUBLIC") != null);
    // A dropped mention never fails the turn -- the literal token stands.
    try testing.expect(std.mem.indexOf(u8, rewritten, "Compare @notes.txt with @public.txt side by side") != null);
}

test "bench-r21: a bare Read deny drops every mention without erroring" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "PAYLOAD-A\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var store = permission_rules.Store.init(testing.allocator);
    defer store.deinit();
    try store.addRule(.deny, .global, "Read", "", "", 0, "test");

    var exp = try expand(testing.allocator, cwd, "read @a.txt", &store);
    defer exp.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 0), exp.expanded_count);
    try testing.expectEqual(@as(usize, 1), exp.denied_count);
    // Nothing expanded means the caller uses the prompt unchanged.
    try testing.expect(exp.rewritten == null);
}

test "bench-r21: an allow rule is not a reason to drop a mention" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "PAYLOAD-A\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var store = permission_rules.Store.init(testing.allocator);
    defer store.deinit();
    try store.addRule(.allow, .global, "Read", "./other.txt", "", 0, "test");

    var exp = try expand(testing.allocator, cwd, "read @a.txt", &store);
    defer exp.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), exp.expanded_count);
    try testing.expectEqual(@as(usize, 0), exp.denied_count);
    try testing.expect(std.mem.indexOf(u8, exp.rewritten.?, "PAYLOAD-A") != null);
}

test "bench-r21: the kill switch does not advertise a Read-denied path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.txt", .data = "PAYLOAD-DENIED\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "public.txt", .data = "PAYLOAD-PUBLIC\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(DISABLE_FILE_MENTIONS_ENV, "1");

    var store = permission_rules.Store.init(testing.allocator);
    defer store.deinit();
    try store.addRule(.deny, .global, "Read", "./notes.txt", "", 0, "test");

    var exp = try expand(
        testing.allocator,
        cwd,
        "Compare @notes.txt with @public.txt side by side",
        &store,
    );
    defer exp.deinit(testing.allocator);

    const rewritten = exp.rewritten.?;
    try testing.expectEqual(@as(usize, 1), exp.denied_count);
    // The note points the model at the readable path only -- naming the
    // denied one would buy a Read round trip that can only be refused.
    try testing.expect(std.mem.indexOf(u8, rewritten, "- public.txt\n") != null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "- notes.txt\n") == null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "PAYLOAD-DENIED") == null);
    try testing.expect(std.mem.indexOf(u8, rewritten, "PAYLOAD-PUBLIC") == null);
}

test "bench-r21: the kill switch lists one path once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "PAYLOAD-A\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(DISABLE_FILE_MENTIONS_ENV, "1");

    var exp = try expand(testing.allocator, cwd, "@a.txt and again @a.txt", null);
    defer exp.deinit(testing.allocator);

    const rewritten = exp.rewritten.?;
    const first = std.mem.indexOf(u8, rewritten, "- a.txt\n").?;
    try testing.expect(std.mem.indexOfPos(u8, rewritten, first + 1, "- a.txt\n") == null);
}

test "bench-r21: readMentionDenied fails closed on a path it cannot settle" {
    const alloc = testing.allocator;
    var store = permission_rules.Store.init(alloc);
    defer store.deinit();
    try store.addRule(.deny, .global, "Read", "./notes.txt", "", 0, "test");

    // A rule like `Read(./notes.txt)` is anchored on the workspace root, so a
    // path that never became absolute cannot be matched against it one way or
    // the other. Refuse rather than read.
    try testing.expect(readMentionDenied(&store, "/ws", "notes.txt"));
    try testing.expect(readMentionDenied(&store, "/ws", "elsewhere/anything.txt"));

    try testing.expect(readMentionDenied(&store, "/ws", "/ws/notes.txt"));
    try testing.expect(!readMentionDenied(&store, "/ws", "/ws/public.txt"));

    // No store at all means no rules in the process for anything to violate.
    try testing.expect(!readMentionDenied(null, "/ws", "notes.txt"));
}

test "bench-r21-r2: a relative session cwd with no rules still expands a mention" {
    // The regression: `readMentionDenied` refused every path that was not
    // absolute as soon as it was handed a store, and the production call site
    // passes the session's store whether or not it holds a single rule. The
    // path it is handed is only absolute when the SESSION cwd is -- and
    // `resolveInsideWorkspace` builds it with `std.fs.path.resolve`, which is
    // `resolveAllocPosix` in 0.17 and documented not to make relative paths
    // absolute. So `--cwd <relative>` turned the whole feature off silently.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.md", .data = "PAYLOAD-REL\n" });

    const abs_cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(abs_cwd);
    const proc_cwd = try std.process.currentPathAlloc(rt.io, testing.allocator);
    defer testing.allocator.free(proc_cwd);
    // A cwd shaped exactly like the one `--cwd <relative>` leaves behind: it
    // names the same directory, but only relative to the process cwd.
    const rel_cwd = try std.fs.path.relative(testing.allocator, proc_cwd, null, proc_cwd, abs_cwd);
    defer testing.allocator.free(rel_cwd);
    try testing.expect(!std.fs.path.isAbsolute(rel_cwd));

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    // An empty store: not one permission rule in the process for a mention
    // to run into.
    var store = permission_rules.Store.init(testing.allocator);
    defer store.deinit();

    var exp = try expand(testing.allocator, rel_cwd, "explain @notes.md", &store);
    defer exp.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), exp.expanded_count);
    try testing.expectEqual(@as(usize, 0), exp.denied_count);
    try testing.expect(std.mem.indexOf(u8, exp.rewritten.?, "PAYLOAD-REL") != null);
}

test "bench-r21-r2: an unsettleable path is refused only when a Read rule could bite" {
    const alloc = testing.allocator;

    // No rule at all: nothing to fail closed against, so the mention stands.
    var empty = permission_rules.Store.init(alloc);
    defer empty.deinit();
    try testing.expect(!readMentionDenied(&empty, "ws", "notes.txt"));

    // An `allow` rule is not a reason to escalate either -- same reading as
    // `anyFileRuleCouldMatch`'s own contract.
    var allow_only = permission_rules.Store.init(alloc);
    defer allow_only.deinit();
    try allow_only.addRule(.allow, .global, "Read", "./notes.txt", "", 0, "test");
    try testing.expect(!readMentionDenied(&allow_only, "ws", "notes.txt"));

    // A rule whose scope this session is outside of cannot apply.
    var other_ws = permission_rules.Store.init(alloc);
    defer other_ws.deinit();
    try other_ws.addRule(.deny, .{ .workspace = "/some/other/project" }, "Read", "./notes.txt", "", 0, "test");
    try testing.expect(!readMentionDenied(&other_ws, "/ws", "notes.txt"));

    // But a Read-family deny in force still fails closed on a path that
    // cannot be settled against it.
    var denying = permission_rules.Store.init(alloc);
    defer denying.deinit();
    try denying.addRule(.deny, .global, "Read", "./notes.txt", "", 0, "test");
    try testing.expect(readMentionDenied(&denying, "/ws", "notes.txt"));
}

test "bench-r21: a deny rule outside the workspace scope does not apply" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "PAYLOAD-A\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var store = permission_rules.Store.init(testing.allocator);
    defer store.deinit();
    // A workspace-scoped rule rooted somewhere this session is not.
    try store.addRule(.deny, .{ .workspace = "/some/other/project" }, "Read", "./a.txt", "", 0, "test");

    var exp = try expand(testing.allocator, cwd, "read @a.txt", &store);
    defer exp.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), exp.expanded_count);
    try testing.expectEqual(@as(usize, 0), exp.denied_count);
}
