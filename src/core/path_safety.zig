// Bypass-immune path-safety guard for auto-edits/writes.
//
// Ports the dangerous-directory / dangerous-file / suspicious-pattern
// checks from claude-code-main/src/utils/permissions/filesystem.ts
// (DANGEROUS_FILES / DANGEROUS_DIRECTORIES at 57-79,
// isDangerousFilePathToAutoEdit at 435-488,
// hasSuspiciousWindowsPathPattern at 537-602,
// normalizeCaseForComparison at 90-92).
//
// The reference treats a failed safety check as an "ask" that survives
// bypass/yolo mode (permissions.ts step 1g). zcode mirrors that: the
// caller in agent_tools.zig runs this guard BEFORE the yolo
// short-circuit, so a dangerous edit prompts/blocks even in yolo. The
// file-tool layer (tools/file.zig) also calls check() directly as a
// hard floor for direct callers.
//
// This module is PURE: it takes a path string and returns a verdict.
// No IO, no allocations, no runtime singleton. A thin symlink-resolving
// wrapper lives in the tool layer where IO already lives.

const std = @import("std");

/// Dangerous directories that must not be auto-edited. Matched
/// case-insensitively against every path segment. `.zcode` is added
/// to the reference list since zcode's own config dir is equally
/// sensitive (a code-exec / exfil vector via settings/hooks) -- that
/// entry is what covers `~/.zcode`.
///
/// The credential directories (`.ssh`, `.aws`, `.gnupg`, `.kube`) are
/// zcode additions. They are the highest-value exfiltration and
/// persistence targets on a developer machine: an append to
/// `~/.ssh/authorized_keys` is a permanent backdoor, and none of them
/// has any business being auto-edited by an agent. A single unqualified
/// segment match is right here because these names are unambiguous --
/// a repo does not legitimately carry a `.ssh/` directory.
const dangerous_dirs = [_][]const u8{
    ".git",
    ".vscode",
    ".idea",
    ".claude",
    ".zcode",
    // The rest of the documented protected-directory list (permission-modes,
    // "Protected paths"). Each one holds something that RUNS: a git hook
    // (`.husky`), a build/registry credential and config (`.cargo`, `.yarn`,
    // `.mvn`), or a container definition the editor rebuilds from
    // (`.devcontainer`). They were absent while `.git` and `.vscode` were
    // present, which made the list a partial version of a list the docs now
    // pin -- and a partial list of persistence vectors is the shape that
    // leaves exactly the entries nobody thought of open.
    ".husky",
    ".cargo",
    ".devcontainer",
    ".yarn",
    ".mvn",
    ".ssh",
    ".aws",
    ".gnupg",
    ".kube",
    ".gcloud",
    // Persistence directories: dropping a file in any of these makes the
    // payload run again later, without the agent or the user doing anything.
    // Deliberately NOT included: `systemd` and `.docker`, which repos
    // legitimately vendor (unit files, buildx config) -- those names are not
    // unambiguous the way the ones above are.
    "LaunchAgents",
    "LaunchDaemons",
    "cron.d",
};

/// A dangerous directory that can only be identified by a SEQUENCE of
/// consecutive segments, because the leading segment on its own is far
/// too common to ban.
const DangerousSequence = struct {
    /// Segments that must appear consecutively, matched case-insensitively.
    segments: []const []const u8,
    /// Human-facing name reported in the verdict.
    name: []const u8,
};

/// zcode's own XDG config/cache/state/data homes, plus the user bin dir.
/// These matter because checkpoint bundles, trust records and settings
/// live there (see core/xdg.zig and core/trust.zig) and the agent can
/// otherwise author them -- editing `~/.config/zcode/settings.json`
/// rewrites the very policy that is supposed to be constraining the
/// edit, and dropping a file in `~/.local/bin` puts an executable on
/// $PATH.
///
/// Matched as sequences rather than single segments so a repo-local
/// `.config/nextest.toml` or `.local/share/fixtures/` is not swept up.
///
/// This module is pure by contract (no IO, no env), so the DEFAULT XDG
/// layout is what is matched. A host that overrides XDG_CONFIG_HOME &
/// friends to a non-default location still has workspace containment in
/// core/sandbox.zig between the agent and those files.
const dangerous_dir_sequences = [_]DangerousSequence{
    // `.config/git`: the documented protected directory, and a sequence
    // match for the same reason `.config/zcode` is -- `.config` alone is far
    // too common. `~/.config/git/config` is the XDG spelling of
    // `~/.gitconfig`, which is already a protected FILE, so leaving the
    // directory out protected one spelling of the same hook surface
    // (`core.pager`, `core.sshCommand`, an alias) and not the other.
    .{ .segments = &.{ ".config", "git" }, .name = ".config/git" },
    .{ .segments = &.{ ".config", "zcode" }, .name = ".config/zcode" },
    .{ .segments = &.{ ".cache", "zcode" }, .name = ".cache/zcode" },
    .{ .segments = &.{ ".local", "state", "zcode" }, .name = ".local/state/zcode" },
    .{ .segments = &.{ ".local", "share", "zcode" }, .name = ".local/share/zcode" },
    .{ .segments = &.{ ".local", "bin" }, .name = ".local/bin" },
};

/// System roots nothing an agent auto-writes belongs in, matched as an
/// ABSOLUTE path prefix rather than by segment.
///
/// These are the two persistence vectors the segment lists cannot reach: a
/// directory on `$PATH` (drop an executable there and it runs on the next
/// command of that name) and the system-wide shell/login configuration (the
/// `/etc` counterparts of the `.bashrc` family above). Neither can be a bare
/// segment match -- `bin`, `sbin` and `etc` are far too common inside a
/// repository -- and neither can be a relative SEQUENCE match either, because
/// a packaging tree legitimately carries `debian/tmp/usr/local/bin/foo` and
/// `pkg/etc/profile.d/app.sh` as ordinary source files.
///
/// Anchoring at `/` is what makes the entry exact: an absolute path under
/// `/usr/local/bin/` is never repository content, whatever the repository
/// looks like. Case-sensitive, because these roots are.
const dangerous_abs_prefixes = [_][]const u8{
    // $PATH directories.
    "/bin/",
    "/sbin/",
    "/usr/bin/",
    "/usr/sbin/",
    "/usr/local/bin/",
    "/usr/local/sbin/",
    "/opt/homebrew/bin/",
    "/opt/homebrew/sbin/",
    // System-wide shell/login configuration and PATH assembly.
    "/etc/profile.d/",
    "/etc/paths.d/",
    "/etc/pam.d/",
    "/etc/sudoers.d/",
};

/// Absolute system files with no directory of their own to match.
const dangerous_abs_files = [_][]const u8{
    "/etc/profile",
    "/etc/paths",
    "/etc/bashrc",
    "/etc/bash.bashrc",
    "/etc/zshrc",
    "/etc/zshenv",
    "/etc/zprofile",
    "/etc/environment",
    "/etc/sudoers",
};

/// Dangerous files that must not be auto-edited. Matched
/// case-insensitively against the final path segment.
/// `.claude.toml` is added for zcode's TOML config variant.
const dangerous_files = [_][]const u8{
    ".gitconfig",
    ".gitmodules",
    // Shell startup/shutdown files, as a COMPLETE family. Writing any one of
    // them is the same persistence vector, and a partial list is worse than
    // none: `.bash_profile` was listed while `.bash_login` -- the file bash
    // reads when `.bash_profile` is absent -- was not, and `.zprofile` was
    // listed while `.zlogin` was not.
    ".bashrc",
    ".bash_profile",
    ".bash_login",
    ".bash_aliases",
    ".bash_logout",
    ".zshrc",
    ".zprofile",
    ".zlogin",
    ".zlogout",
    ".profile",
    // `direnv`'s hook file: a `.envrc` in a repository is shell script the
    // user's prompt sources on `cd`, which is the same persistence vector as
    // the family above, not a settings file.
    ".envrc",
    ".ripgreprc",
    ".mcp.json",
    ".claude.json",
    ".claude.toml",
    // Package-manager, build-tool and hook configuration that executes or
    // authenticates on the next ordinary command. All documented as protected
    // files (permission-modes, "Protected paths"), and all the same shape:
    // the file is not the payload, it is what decides which payload runs
    // (`.npmrc`'s `_authToken` and lifecycle-script settings, a Yarn
    // `yarnPath` or plugin, a Bun or Bazel wrapper version, a pre-commit or
    // lefthook hook, a Gradle/Maven wrapper's `distributionUrl`, a
    // devcontainer's `postCreateCommand`, a Pyright `executionEnvironments`).
    ".npmrc",
    ".yarnrc",
    ".yarnrc.yml",
    ".pnp.cjs",
    ".pnp.loader.mjs",
    ".pnpmfile.cjs",
    "bunfig.toml",
    ".bunfig.toml",
    ".bazelrc",
    ".bazelversion",
    ".bazeliskrc",
    ".pre-commit-config.yaml",
    "lefthook.yml",
    "lefthook.yaml",
    ".lefthook.yml",
    ".lefthook.yaml",
    "gradle-wrapper.properties",
    "maven-wrapper.properties",
    ".devcontainer.json",
    "pyrightconfig.json",
    // Credential and persistence files by name, so they are still caught when
    // they live somewhere other than the directories above (a key copied into
    // the repo, a `crontab` staged in /tmp). `.env` and `credentials` are
    // deliberately absent and stay absent: those names carry real repo
    // content often enough that refusing them non-interactively would block
    // ordinary work, and the directory entries already cover the
    // home-directory copies. `.npmrc` used to be excused by that same
    // sentence and no longer is -- the docs list it as a protected file, the
    // registry token it carries is exactly what the list exists for, and the
    // file is configuration rather than content, so an edit to it is not the
    // ordinary work the exemption was protecting.
    "authorized_keys",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    ".netrc",
    ".zshenv",
    ".pam_environment",
    "crontab",
};

pub const Verdict = union(enum) {
    safe,
    /// The path traverses a dangerous directory; payload is the
    /// matched directory name (borrowed from `dangerous_dirs`).
    dangerous_dir: []const u8,
    /// The final segment is a dangerous file; payload is the matched
    /// file name (borrowed from `dangerous_files`).
    dangerous_file: []const u8,
    /// The path contains a suspicious pattern (trailing dot/space,
    /// DOS device suffix, 8.3 short name, three-dot component, UNC,
    /// long-path prefix). Always requires manual approval.
    suspicious_pattern,

    pub fn isSafe(self: Verdict) bool {
        return self == .safe;
    }
};

/// Returns true when the path contains a suspicious pattern that could
/// bypass string matching through path canonicalization. Ported from
/// hasSuspiciousWindowsPathPattern (filesystem.ts:537-602). Checked on
/// all platforms because NTFS can be mounted on macOS/Linux. We use
/// pattern DETECTION (require approval), not normalization, per the
/// reference rationale.
pub fn hasSuspiciousPattern(path: []const u8) bool {
    if (path.len == 0) return false;

    // 8.3 short names: '~' followed by an ASCII digit (GIT~1, CLAUDE~1).
    {
        var i: usize = 0;
        while (i + 1 < path.len) : (i += 1) {
            if (path[i] == '~' and std.ascii.isDigit(path[i + 1])) return true;
        }
    }

    // Long-path prefixes: \\?\, \\.\, //?/, //./ .
    if (std.mem.startsWith(u8, path, "\\\\?\\") or
        std.mem.startsWith(u8, path, "\\\\.\\") or
        std.mem.startsWith(u8, path, "//?/") or
        std.mem.startsWith(u8, path, "//./"))
    {
        return true;
    }

    // UNC paths (defense-in-depth): leading \\ or // .
    if (std.mem.startsWith(u8, path, "\\\\") or std.mem.startsWith(u8, path, "//")) {
        return true;
    }

    // Trailing dot or space that Windows strips during resolution
    // (.git., .bashrc , settings.json...). A bare "." or ".." is a
    // legitimate path component, so only flag a trailing dot/space when
    // the final segment is not exactly "." or "..".
    {
        const last = path[path.len - 1];
        if (last == '.' or last == ' ') {
            const seg = lastSegment(path);
            if (!std.mem.eql(u8, seg, ".") and !std.mem.eql(u8, seg, "..")) {
                return true;
            }
        }
    }

    // DOS device suffix after a final dot: CON, PRN, AUX, NUL, COM1-9,
    // LPT1-9 (case-insensitive). e.g. settings.json.PRN, .bashrc.AUX.
    if (lastDotSuffix(path)) |suffix| {
        if (isDosDeviceName(suffix)) return true;
    }

    // Three-or-more consecutive dots used as a path component: bounded
    // on both sides by a separator or string end (.../x, x/.../y, /...).
    if (hasThreeDotComponent(path)) return true;

    return false;
}

/// Core safety verdict. Pure: no IO. Splits on both '/' and '\\' so a
/// Windows-style separator cannot smuggle a dangerous segment past a
/// '/'-only split.
///
/// A name is matched as the FILESYSTEM will compare it, not only as spelled.
/// macOS volumes are case-insensitive with Unicode (not ASCII) case folding
/// and normalisation, so `.zſhrc` (U+017F) opens `.zshrc`, `.ßh` opens
/// `.ssh` and `\u{212A}eys` opens `keys`; HFS+ also ignores a few invisible
/// code points. A path carrying non-ASCII is therefore folded the way those
/// volumes fold it (`foldForFilesystem`) and checked again, and any hit on
/// the folded spelling is `.suspicious_pattern`: whether this volume treats
/// the two as one name is not something a pure check can know, so it asks.
pub fn check(path: []const u8) Verdict {
    if (path.len == 0) return .safe;

    if (hasSuspiciousPattern(path)) return .suspicious_pattern;

    const verdict = checkSpelling(path);
    if (verdict != .safe) return verdict;

    if (!isAscii(path)) {
        var buf: [fold_buffer_len]u8 = undefined;
        // Longer than any path the kernel opens: nothing legitimate.
        const folded = foldForFilesystem(path, &buf) orelse return .suspicious_pattern;
        if (hasSuspiciousPattern(folded) or checkSpelling(folded) != .safe) return .suspicious_pattern;
    }
    return .safe;
}

/// `check` for one spelling of the path, every comparison ASCII
/// case-insensitive.
fn checkSpelling(path: []const u8) Verdict {
    // Absolute system roots first: `/usr/local/bin/x` has no dangerous
    // SEGMENT, so the walk below would call it safe. Case-insensitive like
    // every other comparison here: the default macOS volume is, so
    // `/USR/LOCAL/BIN/x` is the same directory there.
    if (path[0] == '/') {
        for (dangerous_abs_prefixes) |prefix| {
            if (startsWithIgnoreCase(path, prefix)) return .{ .dangerous_dir = prefix };
        }
        for (dangerous_abs_files) |f| {
            if (std.ascii.eqlIgnoreCase(path, f)) return .{ .dangerous_file = f };
        }
    }

    // Walk every segment, case-insensitive, against dangerous_dirs.
    // Apply the .claude/worktrees/ structural exception: a `.claude`
    // immediately followed by `worktrees` is where zcode/Claude store
    // git worktrees, not a user config dir; skip that one `.claude`
    // but keep checking other segments (a nested .claude inside the
    // worktree is still blocked).
    var it = SegmentIterator{ .path = path };
    while (true) {
        // Capture the cursor BEFORE consuming so the multi-segment
        // sequence match can restart from this segment.
        const seg_start = it.idx;
        const seg = it.next() orelse break;
        if (seg.len == 0) continue;
        for (dangerous_dirs) |dir| {
            if (!std.ascii.eqlIgnoreCase(seg, dir)) continue;

            if (std.ascii.eqlIgnoreCase(dir, ".claude")) {
                if (it.peek()) |nxt| {
                    if (std.ascii.eqlIgnoreCase(nxt, "worktrees")) {
                        break; // skip this .claude, keep scanning
                    }
                }
            }
            return .{ .dangerous_dir = dir };
        }
        for (dangerous_dir_sequences) |seq| {
            if (matchesSequenceAt(path, seg_start, seq.segments)) {
                return .{ .dangerous_dir = seq.name };
            }
        }
    }

    // Final segment against dangerous_files (case-insensitive).
    const final = lastSegment(path);
    for (dangerous_files) |f| {
        if (std.ascii.eqlIgnoreCase(final, f)) {
            return .{ .dangerous_file = f };
        }
    }

    return .safe;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return haystack.len >= prefix.len and std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn isAscii(bytes: []const u8) bool {
    for (bytes) |c| if (c >= 0x80) return false;
    return true;
}

/// Room for any path the kernel will open (`PATH_MAX`), folded. Folding never
/// lengthens a path: every code point it rewrites is at least as many bytes
/// in UTF-8 as the ASCII it becomes.
const fold_buffer_len = 4096;

/// `path` as a case-insensitive, normalisation-insensitive volume compares it,
/// in ASCII where it can be: ASCII lowered, each code point below replaced by
/// the ASCII it folds or normalises to, the invisible code points dropped, and
/// everything else copied as it is. Null when `out` is too small.
///
/// Measured on APFS (macOS 26) rather than assumed: `.zſhrc` opens `.zshrc`,
/// `\u{212A}` opens `k`, `ß` opens `ss`, the `ﬀ`-`ﬆ` ligatures open their
/// letters, and U+037E / U+1FEF open `;` / `` ` `` -- full Unicode case
/// folding plus canonical decomposition, exactly the entries whose result is
/// pure ASCII. Dotless `ı`, dotted `İ` and fullwidth letters stay distinct
/// there and are left alone. The dropped code points are the ones HFS+ ignores
/// in names (TN1150: U+200C-200F, U+202A-202E, U+206A-206F, U+FEFF) and the
/// rest of Unicode's default-ignorable set: APFS keeps them, but a protected
/// name with an invisible character in it is a spoof either way, and asking
/// costs one prompt.
///
/// Combining marks are NOT dropped. A decomposed `e` + U+0301 is `é`, and on
/// these volumes `é` is never the ASCII `e`, so a protected name, which is
/// all ASCII, cannot be spelled with one.
fn foldForFilesystem(path: []const u8, out: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < path.len) {
        const c = path[i];
        if (c < 0x80) {
            if (len >= out.len) return null;
            out[len] = std.ascii.toLower(c);
            len += 1;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(c) catch {
            // Not UTF-8: no volume here stores such a name. Copy the byte, so
            // the folded path still cannot match an ASCII name through it.
            if (len >= out.len) return null;
            out[len] = c;
            len += 1;
            i += 1;
            continue;
        };
        const end = @min(path.len, i + seq_len);
        const cp = std.unicode.utf8Decode(path[i..end]) catch {
            if (len + (end - i) > out.len) return null;
            @memcpy(out[len..][0 .. end - i], path[i..end]);
            len += end - i;
            i = end;
            continue;
        };
        const replacement: ?[]const u8 = if (isFilesystemIgnorable(cp)) "" else asciiFold(cp);
        const bytes = replacement orelse path[i..end];
        if (len + bytes.len > out.len) return null;
        @memcpy(out[len..][0..bytes.len], bytes);
        len += bytes.len;
        i = end;
    }
    return out[0..len];
}

/// The ASCII a non-ASCII code point folds or canonically decomposes to, when
/// that result is pure ASCII (CaseFolding.txt status C/F, UnicodeData.txt
/// singleton decompositions). Lowercase, to match the ASCII half.
fn asciiFold(cp: u21) ?[]const u8 {
    return switch (cp) {
        0x017F => "s", // LATIN SMALL LETTER LONG S
        0x212A => "k", // KELVIN SIGN
        0x00DF, 0x1E9E => "ss", // SHARP S, CAPITAL SHARP S
        0xFB00 => "ff",
        0xFB01 => "fi",
        0xFB02 => "fl",
        0xFB03 => "ffi",
        0xFB04 => "ffl",
        0xFB05, 0xFB06 => "st",
        0x037E => ";", // GREEK QUESTION MARK
        0x1FEF => "`", // GREEK VARIA
        else => null,
    };
}

/// Unicode's default-ignorable code points, which HFS+ (in part) drops from
/// names and every terminal renders as nothing.
fn isFilesystemIgnorable(cp: u21) bool {
    return switch (cp) {
        0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x3164, 0xFEFF, 0xFFA0 => true,
        0x180B...0x180F, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F => true,
        0xFE00...0xFE0F, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF => true,
        else => false,
    };
}

// ── the mode-dependent protected-path exceptions ─────────────────
//
// `check` above is a verdict over the PATH alone, which is everything the
// protected-path list needs -- except for the two exceptions the docs qualify
// with the session's own mode. `permission-modes`, "Protected paths", lists
// under "`.claude`, with a few exceptions, such as":
//
//   - "Markdown files in the project's auto memory directory, such as
//     `~/.claude/projects/<project>/memory/`, in a session started without
//     `--restricted`"
//   - "Markdown files in a subagent memory directory, such as
//     `.claude/agent-memory/`, in a session started without `--restricted`"
//
// The first is implemented here. It is load-bearing for the feature rather
// than a convenience: auto memory is written BY the agent as a session goes
// on, so without the exception the floor refuses every write the feature is
// made of -- which is what zcode did, in every mode.
//
// The qualifier is the whole reason this cannot live in `check`: the same path
// is protected under `--restricted` and exempt without it, and `check` has no
// way to say so. The mode travels in as a parameter, so this module stays pure
// (no IO, no env, no process state); `core/path_safety_mode.zig` is the thin
// impure wrapper that fills a `Mode` in from the run.

/// The session facts the protected-path exceptions are qualified on.
pub const Mode = struct {
    /// Whether the session was started with `--restricted` (or the
    /// `CLAUDE_CODE_RESTRICTED` variable that is documented as the same
    /// thing). True withdraws every exception below: a restricted session
    /// exists so a harness can evaluate code it does not trust, and a markdown
    /// file under the config dir that the NEXT session loads as instructions is
    /// exactly the configuration such a session may not author.
    restricted: bool = false,
    /// This run's resolved config directory -- `~/.zcode`, or wherever
    /// `XDG_CONFIG_HOME` moved it. Absolute, no trailing separator.
    ///
    /// The exception is anchored on this rather than on a literal `.claude`
    /// segment because zcode's auto memory lives under ITS own config dir
    /// (`{config_dir}/projects/<project>/memory/`, see
    /// `core/memory.zig:memoryDirPathForCwd`), which is the `.zcode` entry of
    /// `dangerous_dirs` and not the `.claude` one.
    ///
    /// Empty withdraws the exception too: with no anchor there is no way to
    /// tell the auto-memory directory from any other subtree of a config dir,
    /// and the fail-closed answer is to keep refusing.
    config_dir: []const u8 = "",
    /// The ONE `projects/<project>` segment THIS run's auto memory is written
    /// to -- `core/memory.projectDirSegment`, i.e.
    /// `CLAUDE_CODE_PROJECT_DIR_NAME` or the cwd slug.
    ///
    /// The documented exception is "the project's auto memory directory", and
    /// the project is this session's. Accepting any plain segment instead
    /// would be strictly wider than the feature needs and strictly wider than
    /// the sentence: a session running in repo A could write
    /// `{config_dir}/projects/<slug-of-repo-B>/memory/MEMORY.md` unprompted,
    /// and markdown there is loaded as INSTRUCTIONS the next time a session
    /// runs in repo B. Cross-project instruction injection is not a hole this
    /// gate may have, least of all one that holds in bypass/yolo mode.
    ///
    /// Empty withdraws the exception, for the same reason an empty
    /// `config_dir` does: with nothing to compare the segment against there is
    /// no way to tell this session's auto-memory directory from any other's.
    project_dir: []const u8 = "",
};

/// `check`, plus the protected-path exceptions that depend on the session's
/// mode rather than on the path alone. Pure, like `check`.
///
/// Only a `dangerous_dir` verdict can be lifted. A `dangerous_file` verdict
/// names a file that is a persistence vector wherever it sits, and a
/// `suspicious_pattern` verdict means the path cannot be compared to a prefix
/// in the first place -- neither is a question about the config dir, so
/// neither is in scope for an exception about one.
pub fn checkWithMode(path: []const u8, mode: Mode) Verdict {
    const verdict = check(path);
    switch (verdict) {
        .dangerous_dir => {},
        .safe, .dangerous_file, .suspicious_pattern => return verdict,
    }
    if (isAutoMemoryMarkdown(path, mode)) return .safe;
    return verdict;
}

/// Is `path` a markdown file in the project auto-memory directory of a session
/// that is allowed to write there?
///
/// The shape is pinned to the documented one -- `<config dir>/projects/<THIS
/// run's project segment>/memory/<...>.md` -- rather than to "anything under
/// the config dir with `memory` in it", because the point of the exception is
/// one directory whose contents the agent authors, not a hole in the config
/// dir.
///
/// Four things keep it from widening into one:
///
///   1. Every segment below the config dir must be an ordinary name. That is
///      what rules out `..` (which would walk back up into the config dir
///      proper) and any dot-directory or dotfile.
///   2. The project segment must be `mode.project_dir` exactly -- this
///      session's own, the one `core/memory.projectDirSegment` derives. Any
///      plain segment would be a licence to write another project's
///      instruction directory; see `Mode.project_dir`.
///   3. The leaf must end in `.md`. "Markdown files in the project's auto
///      memory directory" -- a `settings.json` or a `hooks.sh` dropped there
///      is not one.
///   4. The remainder below the config dir is run back through `check`. `check`
///      returns at the FIRST dangerous segment, which here was the config dir
///      itself, so without this second pass a nested `LaunchAgents/` or an
///      `authorized_keys` inside the auto-memory tree would be excused along
///      with it.
fn isAutoMemoryMarkdown(path: []const u8, mode: Mode) bool {
    if (mode.restricted) return false;
    // Fail closed: no project segment to compare against, no exception.
    if (mode.project_dir.len == 0) return false;

    const rel = relativeTo(path, mode.config_dir) orelse return false;
    if (!check(rel).isSafe()) return false;

    var it = SegmentIterator{ .path = rel };
    if (!nextPlainSegmentEquals(&it, "projects")) return false;
    // The project directory: exactly one segment, and exactly THIS run's. The
    // comparison is case-sensitive and whole-segment, like `relativeTo`'s, and
    // for the same reason -- this is the allow side, where a looser match
    // excuses more.
    if (!nextPlainSegmentEquals(&it, mode.project_dir)) return false;
    if (!nextPlainSegmentEquals(&it, "memory")) return false;

    // At least one more segment, every one of them an ordinary name, and the
    // last of them a `.md` file. More than one allows a memory note filed in a
    // subdirectory; none at all is the directory itself, which is not a file.
    var leaf: ?[]const u8 = null;
    while (nextPlainSegment(&it)) |seg| leaf = seg;
    if (it.rejected) return false;
    const file = leaf orelse return false;
    return isMarkdownName(file);
}

/// `path` with `prefix` and the separator after it removed, or null when
/// `prefix` is empty or does not contain `path`.
///
/// Compared case-SENSITIVELY, unlike the dangerous-name lists: those are
/// deny-side, where a case-insensitive match catches more, while this is
/// allow-side, where it would excuse more. A path spelled with the config
/// dir's case changed simply does not get the exception.
fn relativeTo(path: []const u8, prefix: []const u8) ?[]const u8 {
    if (prefix.len == 0) return null;
    const trimmed = std.mem.trimEnd(u8, prefix, "/\\");
    if (trimmed.len == 0) return null;
    if (path.len <= trimmed.len + 1) return null;
    if (!std.mem.eql(u8, path[0..trimmed.len], trimmed)) return null;
    if (!SegmentIterator.isSep(path[trimmed.len])) return null;
    return path[trimmed.len + 1 ..];
}

/// The next ordinary (non-dot) segment, or null both at the end of the path
/// and at the first segment that is not one. `it.rejected` tells the two apart,
/// which is what stops a trailing `..` from reading as "the path ended".
fn nextPlainSegment(it: *SegmentIterator) ?[]const u8 {
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        // `.` and `..` are traversal, and a leading dot is a hidden config
        // file or directory. The exception covers neither.
        if (seg[0] == '.') {
            it.rejected = true;
            return null;
        }
        return seg;
    }
    return null;
}

fn nextPlainSegmentEquals(it: *SegmentIterator, expected: []const u8) bool {
    const seg = nextPlainSegment(it) orelse return false;
    return std.mem.eql(u8, seg, expected);
}

/// A `*.md` filename -- at least one character before the extension, so a bare
/// `.md` dotfile is not one. Case-insensitive: `NOTES.MD` is markdown.
fn isMarkdownName(name: []const u8) bool {
    if (name.len < 4) return false;
    return std.ascii.eqlIgnoreCase(name[name.len - 3 ..], ".md");
}

// ── plugin component paths ───────────────────────────────────────

/// Why a plugin manifest's component path was refused, or `.ok`.
///
/// `plugins/loading`, "Paths that escape the plugin directory": Claude Code
/// "doesn't let it declare components outside its own directory. It rejects a
/// component path that resolves outside the plugin root, whether the path is
/// declared in `plugin.json` or in a marketplace entry". The three listed
/// cases map onto this enum: a path that points outside as written, a symlink
/// that leads outside, and "On macOS and Linux, a path that contains a
/// backslash anywhere in it, even when the path stays inside the plugin".
///
/// Only the two pure cases live here. The symlink arm needs IO, so it is the
/// caller's job (see `core/commands.zig`), exactly as the module header says
/// about the symlink-resolving wrapper for `check`.
pub const ComponentPathVerdict = enum {
    ok,
    /// Empty, absolute, or carrying a `..` segment: it names something the
    /// plugin root does not contain.
    escapes_root,
    /// A '\\' anywhere in the path, off Windows.
    backslash_separator,

    pub fn isOk(self: ComponentPathVerdict) bool {
        return self == .ok;
    }
};

/// The documented verdict on one manifest component path, for an explicit
/// target OS. Pure: no IO, no allocation.
///
/// Split from `checkPluginComponentPath` so the Windows arm of the backslash
/// rule is testable from a POSIX host -- the rule's whole point is that the
/// same manifest loads a component on one OS and not on another, and a
/// `comptime` host check would leave half of it unasserted.
///
/// The `./` prefix that `plugins/manifest-reference` asks every component path
/// to carry is deliberately NOT enforced: that page lists it under path rules
/// for `claude plugin validate`, and the load-time failures it names are the
/// containment and existence ones. So `./commands/x.md` and `commands/x.md`
/// both resolve here, and only a path that escapes is refused.
pub fn checkPluginComponentPathOn(
    path: []const u8,
    os_tag: std.Target.Os.Tag,
) ComponentPathVerdict {
    if (path.len == 0) return .escapes_root;

    // Checked before containment so a backslash path gets the verdict that
    // names the real rule, not a generic escape: `.\commands\brief.md` stays
    // inside the plugin, and is refused anyway.
    if (os_tag != .windows and std.mem.indexOfScalar(u8, path, '\\') != null) {
        return .backslash_separator;
    }

    // An absolute path names a location the plugin root does not contain, in
    // either separator convention (`/x`, `C:\x`, `\\server\share`).
    if (std.fs.path.isAbsolutePosix(path) or std.fs.path.isAbsoluteWindows(path)) {
        return .escapes_root;
    }

    // Any `..` SEGMENT, which is what the reference reports as
    // `Path contains ".." which could be a path traversal attempt`. Segment-
    // wise rather than a substring scan, so a legitimate `my..plugin.md`
    // still loads while `a/../../etc` does not. A path whose `..`s cancel out
    // (`a/../b`) is refused too: it is a traversal spelling of `b`, and the
    // docs draw the line at containing `..` rather than at where it lands.
    var it = SegmentIterator{ .path = path };
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return .escapes_root;
    }

    return .ok;
}

/// `checkPluginComponentPathOn` for the host this build targets.
pub fn checkPluginComponentPath(path: []const u8) ComponentPathVerdict {
    return checkPluginComponentPathOn(path, @import("builtin").target.os.tag);
}

// ── helpers ──────────────────────────────────────────────────────

/// Iterates path segments split on '/' and '\\'. Empty segments
/// (leading slash, doubled separator) are yielded as zero-length and
/// skipped by the caller.
const SegmentIterator = struct {
    path: []const u8,
    idx: usize = 0,
    /// Set by `nextPlainSegment` when it stopped on a segment that is not an
    /// ordinary name (a `.`, a `..`, or any other dot-prefixed segment), so
    /// "the path ended" and "the path carried a traversal" are distinguishable
    /// from a null return. Unused by the plain `next`/`peek` walkers.
    rejected: bool = false,

    fn isSep(c: u8) bool {
        return c == '/' or c == '\\';
    }

    fn next(self: *SegmentIterator) ?[]const u8 {
        if (self.idx > self.path.len) return null;
        if (self.idx == self.path.len) {
            self.idx += 1;
            return null;
        }
        const start = self.idx;
        while (self.idx < self.path.len and !isSep(self.path[self.idx])) : (self.idx += 1) {}
        const seg = self.path[start..self.idx];
        // step over the separator
        if (self.idx < self.path.len) self.idx += 1;
        return seg;
    }

    /// Look at the next non-empty segment without consuming. Used for
    /// the .claude/worktrees exception.
    fn peek(self: *SegmentIterator) ?[]const u8 {
        var probe = SegmentIterator{ .path = self.path, .idx = self.idx };
        while (probe.next()) |seg| {
            if (seg.len != 0) return seg;
        }
        return null;
    }
};

/// True when the segments starting at byte offset `start_idx` match
/// `segments` consecutively (case-insensitive). Empty segments produced
/// by doubled separators are skipped so `.config//zcode` still matches.
fn matchesSequenceAt(path: []const u8, start_idx: usize, segments: []const []const u8) bool {
    var it = SegmentIterator{ .path = path, .idx = start_idx };
    var i: usize = 0;
    while (i < segments.len) {
        const seg = it.next() orelse return false;
        if (seg.len == 0) continue;
        if (!std.ascii.eqlIgnoreCase(seg, segments[i])) return false;
        i += 1;
    }
    return true;
}

/// Final path component (text after the last '/' or '\\').
fn lastSegment(path: []const u8) []const u8 {
    var start: usize = 0;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] == '/' or path[i] == '\\') start = i + 1;
    }
    return path[start..];
}

/// Returns the substring after the last '.' in the final path segment,
/// or null when the final segment has no dot.
fn lastDotSuffix(path: []const u8) ?[]const u8 {
    const seg = lastSegment(path);
    var dot: ?usize = null;
    var i: usize = 0;
    while (i < seg.len) : (i += 1) {
        if (seg[i] == '.') dot = i;
    }
    if (dot) |d| {
        if (d + 1 <= seg.len) return seg[d + 1 ..];
    }
    return null;
}

fn isDosDeviceName(name: []const u8) bool {
    const fixed = [_][]const u8{ "CON", "PRN", "AUX", "NUL" };
    for (fixed) |d| {
        if (std.ascii.eqlIgnoreCase(name, d)) return true;
    }
    // COM1-9 and LPT1-9.
    if (name.len == 4) {
        if (std.ascii.eqlIgnoreCase(name[0..3], "COM") and name[3] >= '1' and name[3] <= '9') return true;
        if (std.ascii.eqlIgnoreCase(name[0..3], "LPT") and name[3] >= '1' and name[3] <= '9') return true;
    }
    return false;
}

/// True when the path has a run of 3+ consecutive dots bounded on each
/// side by a path separator or the string boundary (a path component
/// of all dots). Mirrors the reference regex /(^|\/|\\)\.{3,}(\/|\\|$)/.
fn hasThreeDotComponent(path: []const u8) bool {
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] != '.') continue;
        // left boundary: start, or preceded by a separator.
        const left_ok = i == 0 or path[i - 1] == '/' or path[i - 1] == '\\';
        if (!left_ok) continue;
        var j = i;
        while (j < path.len and path[j] == '.') : (j += 1) {}
        const run = j - i;
        const right_ok = j == path.len or path[j] == '/' or path[j] == '\\';
        if (run >= 3 and right_ok) return true;
        i = if (j > i) j - 1 else i;
    }
    return false;
}

// ── tests ────────────────────────────────────────────────────────

const testing = std.testing;

test "check flags dangerous directory .git" {
    const v = check("src/.git/config");
    try testing.expect(v == .dangerous_dir);
    try testing.expectEqualStrings(".git", v.dangerous_dir);
}

test "check flags dangerous file .bashrc" {
    const v = check("/home/u/.bashrc");
    try testing.expect(v == .dangerous_file);
    try testing.expectEqualStrings(".bashrc", v.dangerous_file);
}

test "check flags .claude directory" {
    const v = check(".claude/settings.json");
    try testing.expect(v == .dangerous_dir);
    try testing.expectEqualStrings(".claude", v.dangerous_dir);
}

test "bench-r26 checkWithMode: the auto-memory exception, as a pure verdict" {
    // The pure contract, with no environment in play: `core/path_safety_mode.zig`
    // tests the same rule end to end against a real resolved config dir.
    const unrestricted: Mode = .{ .restricted = false, .config_dir = "/h/.zcode", .project_dir = "proj1" };
    const restricted: Mode = .{ .restricted = true, .config_dir = "/h/.zcode", .project_dir = "proj1" };
    const anchorless: Mode = .{ .restricted = false, .config_dir = "", .project_dir = "proj1" };

    const note = "/h/.zcode/projects/proj1/memory/deploy.md";
    try testing.expect(!check(note).isSafe());
    try testing.expect(checkWithMode(note, unrestricted).isSafe());
    // "in a session started without `--restricted`".
    try testing.expect(!checkWithMode(note, restricted).isSafe());
    // No anchor, no exception.
    try testing.expect(!checkWithMode(note, anchorless).isSafe());

    // A trailing separator on the anchor is tolerated, and the anchor's case
    // is not.
    try testing.expect(checkWithMode(note, .{ .config_dir = "/h/.zcode/", .project_dir = "proj1" }).isSafe());
    try testing.expect(!checkWithMode(note, .{ .config_dir = "/h/.ZCODE", .project_dir = "proj1" }).isSafe());

    // The exception is one directory, not a hole in the config dir.
    const refused = [_][]const u8{
        "/h/.zcode/settings.json",
        "/h/.zcode/projects/proj1/memory/hooks.sh",
        "/h/.zcode/projects/proj1/CLAUDE.md",
        "/h/.zcode/projects/proj1/memory/../../CLAUDE.md",
        "/h/.zcode/projects/proj1/memory/.ssh/key.md",
        "/h/.zcode/projects/proj1/memory/crontab",
        // The config dir itself is not under the anchor plus a separator.
        "/h/.zcode",
    };
    for (refused) |p| try testing.expect(!checkWithMode(p, unrestricted).isSafe());

    // And nothing else the floor refuses changes answer under a mode.
    try testing.expect(!checkWithMode("/h/.ssh/authorized_keys", unrestricted).isSafe());
    try testing.expect(!checkWithMode("repo/.git/config", unrestricted).isSafe());
    try testing.expect(checkWithMode("repo/src/main.zig", unrestricted).isSafe());
}

test "bench-r26 checkWithMode: the exception is scoped to THIS session's project" {
    // "Markdown files in THE PROJECT'S auto memory directory" -- one
    // directory, the one this run writes its own auto memory to, not
    // `projects/<anything>/memory/`.
    //
    // With the `<project>` segment unchecked, a session running in repo A
    // could write `{config_dir}/projects/<slug-of-repo-B>/memory/MEMORY.md`
    // with no prompt and no floor refusal -- and markdown there is loaded as
    // INSTRUCTIONS the next time a session runs in repo B. That is unprompted
    // cross-project instruction injection through the one gate whose stated
    // job is to hold even in bypass/yolo mode, and it is wider than both the
    // documented sentence and anything the feature needs.
    const mine: Mode = .{ .config_dir = "/h/.zcode", .project_dir = "proj-a" };

    try testing.expect(checkWithMode("/h/.zcode/projects/proj-a/memory/deploy.md", mine).isSafe());

    // Another project's memory directory, under the same config dir.
    try testing.expect(!checkWithMode("/h/.zcode/projects/proj-b/memory/deploy.md", mine).isSafe());
    try testing.expect(!checkWithMode("/h/.zcode/projects/proj-b/memory/MEMORY.md", mine).isSafe());
    // Not a prefix, suffix or case match either: the segment is the segment.
    try testing.expect(!checkWithMode("/h/.zcode/projects/proj-a2/memory/x.md", mine).isSafe());
    try testing.expect(!checkWithMode("/h/.zcode/projects/xproj-a/memory/x.md", mine).isSafe());
    try testing.expect(!checkWithMode("/h/.zcode/projects/PROJ-A/memory/x.md", mine).isSafe());

    // Fail closed: with no project segment to compare against there is no way
    // to tell this session's auto-memory directory from any other's.
    const segmentless: Mode = .{ .config_dir = "/h/.zcode" };
    try testing.expect(!checkWithMode("/h/.zcode/projects/proj-a/memory/deploy.md", segmentless).isSafe());
    try testing.expect(!checkWithMode("/h/.zcode/projects//memory/deploy.md", segmentless).isSafe());
}

test "check allows .claude/worktrees structural exception" {
    const v = check(".claude/worktrees/x/foo.zig");
    try testing.expect(v == .safe);
}

test "check still blocks nested .claude inside a worktree" {
    // A .claude NOT followed by worktrees is still dangerous, even when
    // it appears after a worktrees segment.
    const v = check(".claude/worktrees/x/.claude/settings.json");
    try testing.expect(v == .dangerous_dir);
}

test "check is case-insensitive for directories" {
    const v = check(".CLAUDE/Settings.json");
    try testing.expect(v == .dangerous_dir);
}

test "check flags trailing dot and space" {
    try testing.expect(check(".git.") == .suspicious_pattern);
    try testing.expect(check(".bashrc ") == .suspicious_pattern);
}

test "check flags DOS device suffix" {
    try testing.expect(check("settings.json.PRN") == .suspicious_pattern);
    try testing.expect(check("notes.txt.CON") == .suspicious_pattern);
    try testing.expect(check("out.COM1") == .suspicious_pattern);
}

test "check flags UNC path" {
    try testing.expect(check("\\\\server\\share\\x") == .suspicious_pattern);
    try testing.expect(check("//server/share/x") == .suspicious_pattern);
}

test "check flags 8.3 short names" {
    try testing.expect(check("GIT~1/config") == .suspicious_pattern);
    try testing.expect(check("CLAUDE~1") == .suspicious_pattern);
}

test "check flags three-dot component" {
    try testing.expect(check(".../file.txt") == .suspicious_pattern);
    try testing.expect(check("path/.../file") == .suspicious_pattern);
}

test "check allows ordinary source path" {
    try testing.expect(check("src/main.zig") == .safe);
    try testing.expect(check("/repo/lib/util.zig") == .safe);
}

test "check allows legitimate dot and dotdot components" {
    try testing.expect(check("./src/main.zig") == .safe);
    try testing.expect(check("../sibling/file.zig") == .safe);
}

test "check flags backslash-separated dangerous dir" {
    const v = check("src\\.git\\config");
    try testing.expect(v == .dangerous_dir);
}

test "check flags zcode config dir" {
    const v = check(".zcode/config.toml");
    try testing.expect(v == .dangerous_dir);
}

test "check flags .mcp.json and .claude.json files" {
    try testing.expect(check("project/.mcp.json") == .dangerous_file);
    try testing.expect(check("/home/u/.claude.json") == .dangerous_file);
}

test "empty path is safe" {
    try testing.expect(check("") == .safe);
}

test "check flags credential directories" {
    // The highest-value exfil/persistence targets. Every one of these was
    // reachable by an auto-approved Write before they were listed.
    const ssh = check("/home/u/.ssh/authorized_keys");
    try testing.expect(ssh == .dangerous_dir);
    try testing.expectEqualStrings(".ssh", ssh.dangerous_dir);

    try testing.expect(check("/home/u/.aws/credentials") == .dangerous_dir);
    try testing.expect(check("/home/u/.gnupg/secring.gpg") == .dangerous_dir);
    try testing.expect(check("/home/u/.kube/config") == .dangerous_dir);
    // Unexpanded tilde form (what a model actually emits) too.
    try testing.expect(check("~/.ssh/authorized_keys") == .dangerous_dir);
}

test "check flags zcode's XDG config, cache, state and data homes" {
    const cfg = check("/home/u/.config/zcode/settings.json");
    try testing.expect(cfg == .dangerous_dir);
    try testing.expectEqualStrings(".config/zcode", cfg.dangerous_dir);

    try testing.expect(check("/home/u/.cache/zcode/models.json") == .dangerous_dir);
    try testing.expect(check("/home/u/.local/state/zcode/session.json") == .dangerous_dir);
    try testing.expect(check("/home/u/.local/share/zcode/checkpoints/a.bundle") == .dangerous_dir);
    try testing.expect(check("/home/u/.local/bin/zcode") == .dangerous_dir);
    // `~/.zcode` is covered by the plain `.zcode` segment entry.
    try testing.expect(check("~/.zcode/settings.json") == .dangerous_dir);
}

test "check does not over-block unrelated .config or .local paths" {
    // Sequence matching (not a bare `.config` ban) keeps ordinary repo
    // content editable.
    try testing.expect(check("repo/.config/nextest.toml") == .safe);
    try testing.expect(check("repo/.local/share/fixtures/data.json") == .safe);
    try testing.expect(check("repo/.config/zcodex/other.json") == .safe);
    try testing.expect(check("src/main.zig") == .safe);
}

test "matchesSequenceAt tolerates doubled separators" {
    try testing.expect(check("/home/u/.config//zcode/settings.json") == .dangerous_dir);
}

test "check flags credential and persistence files wherever they live" {
    // The directory entries cover the home-directory copies; these catch the
    // same material staged somewhere else.
    const key = check("build/tmp/id_ed25519");
    try testing.expect(key == .dangerous_file);
    try testing.expectEqualStrings("id_ed25519", key.dangerous_file);

    try testing.expect(check("/tmp/authorized_keys") == .dangerous_file);
    try testing.expect(check("vendor/id_rsa") == .dangerous_file);
    try testing.expect(check("/home/u/.netrc") == .dangerous_file);
    try testing.expect(check("/home/u/.zshenv") == .dangerous_file);
    try testing.expect(check("/tmp/crontab") == .dangerous_file);

    // Persistence directories.
    try testing.expect(check("/Users/u/Library/LaunchAgents/com.x.plist") == .dangerous_dir);
    try testing.expect(check("/etc/cron.d/zz") == .dangerous_dir);
    try testing.expect(check("/home/u/.gcloud/credentials.db") == .dangerous_dir);

    // Every login/logout file in the same family as the ones above. A
    // settings `allow: ["Write"]` entry pre-approves writes outside the
    // working directories, and this floor is then the only thing between the
    // model and a shell-startup file -- so the family has to be complete.
    // `.bashrc`/`.bash_profile` were listed and `.bash_login` was not, which
    // is the file bash actually reads when `.bash_profile` is absent.
    try testing.expect(check("/home/u/.bash_login") == .dangerous_file);
    try testing.expect(check("/home/u/.bash_logout") == .dangerous_file);
    try testing.expect(check("/home/u/.zlogin") == .dangerous_file);
    try testing.expect(check("/home/u/.zlogout") == .dangerous_file);

    // Names that ARE ordinary repo content stay editable.
    try testing.expect(check(".env") == .safe);
    try testing.expect(check("config/credentials") == .safe);
    try testing.expect(check("deploy/systemd/app.service") == .safe);
}

test "check flags the documented package-manager and hook configuration files" {
    // permission-modes, "Protected paths". Every one of these decides what
    // the NEXT ordinary command runs or which registry it authenticates to,
    // which is why a settings `allow: ["Write"]` must not pre-approve a write
    // to it: "permissions.allow rules in settings files do not pre-approve
    // protected-path writes."
    const npmrc = check("/home/u/proj/.npmrc");
    try testing.expect(npmrc == .dangerous_file);
    try testing.expectEqualStrings(".npmrc", npmrc.dangerous_file);

    try testing.expect(check(".yarnrc") == .dangerous_file);
    try testing.expect(check(".yarnrc.yml") == .dangerous_file);
    try testing.expect(check(".pnp.cjs") == .dangerous_file);
    try testing.expect(check(".pnp.loader.mjs") == .dangerous_file);
    try testing.expect(check(".pnpmfile.cjs") == .dangerous_file);
    try testing.expect(check("bunfig.toml") == .dangerous_file);
    try testing.expect(check(".bunfig.toml") == .dangerous_file);
    try testing.expect(check(".bazelrc") == .dangerous_file);
    try testing.expect(check(".bazelversion") == .dangerous_file);
    try testing.expect(check(".bazeliskrc") == .dangerous_file);
    try testing.expect(check(".pre-commit-config.yaml") == .dangerous_file);
    try testing.expect(check("lefthook.yml") == .dangerous_file);
    try testing.expect(check("lefthook.yaml") == .dangerous_file);
    try testing.expect(check(".lefthook.yml") == .dangerous_file);
    try testing.expect(check(".lefthook.yaml") == .dangerous_file);
    try testing.expect(check("gradle/wrapper/gradle-wrapper.properties") == .dangerous_file);
    try testing.expect(check(".mvn/wrapper/maven-wrapper.properties") == .dangerous_dir);
    try testing.expect(check(".devcontainer.json") == .dangerous_file);
    try testing.expect(check("pyrightconfig.json") == .dangerous_file);
    try testing.expect(check("/home/u/.bash_aliases") == .dangerous_file);
    try testing.expect(check("/home/u/proj/.envrc") == .dangerous_file);

    // The list is pinned to NAMES, not to a blanket ban on dotfiles: a
    // sibling rc file nobody documented stays ordinary repo content.
    try testing.expect(check("/home/u/proj/.benchrc") == .safe);
    try testing.expect(check(".editorconfig") == .safe);
    try testing.expect(check("package.json") == .safe);
    try testing.expect(check("tsconfig.json") == .safe);
    try testing.expect(check("npmrc.example") == .safe);
    try testing.expect(check("docs/.npmrc.md") == .safe);
}

test "check flags the remaining documented protected directories" {
    try testing.expect(check(".husky/pre-commit") == .dangerous_dir);
    try testing.expect(check(".cargo/config.toml") == .dangerous_dir);
    try testing.expect(check(".devcontainer/devcontainer.json") == .dangerous_dir);
    try testing.expect(check(".yarn/releases/yarn-4.0.0.cjs") == .dangerous_dir);
    try testing.expect(check(".mvn/jvm.config") == .dangerous_dir);

    // `.config/git` is a SEQUENCE match, like `.config/zcode`: `.config`
    // alone is ordinary repo content.
    const gitcfg = check("/home/u/.config/git/config");
    try testing.expect(gitcfg == .dangerous_dir);
    try testing.expectEqualStrings(".config/git", gitcfg.dangerous_dir);
    try testing.expect(check("repo/.config/gitlint.toml") == .safe);
}

test "check flags the absolute PATH and system-login roots, and only the absolute form" {
    // A bare `Write` allow rule in a settings file pre-approves writes
    // outside the working directories; this floor is then what is left. None
    // of these has a dangerous SEGMENT, so the segment walk called them all
    // safe: dropping an executable on $PATH or a script in /etc/profile.d
    // runs on the next shell or the next command of that name.
    try testing.expect(check("/usr/local/bin/git") == .dangerous_dir);
    try testing.expect(check("/usr/bin/python3") == .dangerous_dir);
    try testing.expect(check("/opt/homebrew/bin/zcode") == .dangerous_dir);
    try testing.expect(check("/sbin/mount") == .dangerous_dir);
    try testing.expect(check("/etc/profile.d/zz-evil.sh") == .dangerous_dir);
    try testing.expect(check("/etc/paths.d/zz") == .dangerous_dir);
    try testing.expect(check("/etc/sudoers.d/zz") == .dangerous_dir);
    try testing.expect(check("/etc/pam.d/sudo") == .dangerous_dir);

    // Absolute files with no directory of their own.
    try testing.expect(check("/etc/profile") == .dangerous_file);
    try testing.expect(check("/etc/zprofile") == .dangerous_file);
    try testing.expect(check("/etc/environment") == .dangerous_file);
    try testing.expect(check("/etc/sudoers") == .dangerous_file);

    // Anchored at `/` on purpose: a packaging tree carries these as ordinary
    // source files, and `bin`/`sbin`/`etc` are far too common inside a
    // repository to match as segments.
    try testing.expect(check("debian/tmp/usr/local/bin/app") == .safe);
    try testing.expect(check("pkg/etc/profile.d/app.sh") == .safe);
    try testing.expect(check("bin/build.sh") == .safe);
    try testing.expect(check("etc/profile") == .safe);
    try testing.expect(check("src/usr/bin/fixture.txt") == .safe);
    // `/etc/...` is not blanket-refused -- only the roots named above.
    try testing.expect(check("/etc/hosts") == .safe);
}

test "exec-05: a Unicode spelling the volume folds onto a protected name asks" {
    // APFS and HFS+ compare names with Unicode case folding and
    // normalisation, so each of these opens the protected ASCII name on a
    // default macOS volume. An ASCII-only fold called them all safe.
    for ([_][]const u8{
        ".z\u{017F}hrc", // .zshrc, LATIN SMALL LETTER LONG S
        ".ba\u{017F}hrc",
        "x/.ba\u{017F}hrc",
        ".\u{017F}sh/known_hosts", // .ssh
        ".\u{00DF}h/config", // .ssh, SHARP S -> ss
        "keys/authorized_\u{212A}eys", // KELVIN SIGN -> k
        ".zshenv\u{200B}", // an invisible character
        ".gi\u{200C}t/config", // HFS+ ignores ZWNJ
        "\u{FEFF}.mcp.json",
        ".con\u{FB01}g/git/config", // .config/git via the fi ligature
        ".cargo\u{00AD}/config.toml", // soft hyphen
        "/u\u{017F}r/local/bin/evil",
    }) |path| {
        testing.expect(check(path) == .suspicious_pattern) catch |err| {
            std.debug.print("expected suspicious: {s} -> {}\n", .{ path, check(path) });
            return err;
        };
    }
}

test "exec-05: a Unicode name that no volume folds onto a protected one stays safe" {
    // The fold is exact: these are distinct names on APFS (measured), so a
    // prompt for them would be noise.
    for ([_][]const u8{
        "src/caf\u{00E9}.txt",
        "docs/\u{00FC}ber.md",
        ".g\u{0131}t-notes.md", // dotless i is not i on APFS, and not a protected name anyway
        "\u{FF47}it/readme", // fullwidth g
        "na\u{00EF}ve/stra\u{00DF}e.txt", // ß folds to ss, but "strasse.txt" is not protected
        "src/.git\u{0301}keep", // a decomposed accent changes the name
    }) |path| {
        testing.expect(check(path) == .safe) catch |err| {
            std.debug.print("expected safe: {s} -> {}\n", .{ path, check(path) });
            return err;
        };
    }
}

test "exec-05: the absolute system roots are matched case-insensitively" {
    // The default macOS volume is case-insensitive, so this is /usr/local/bin.
    try testing.expect(check("/USR/LOCAL/BIN/git") == .dangerous_dir);
    try testing.expect(check("/Etc/Profile") == .dangerous_file);
}

test "plugin component path accepts an ordinary relative path" {
    for ([_]std.Target.Os.Tag{ .macos, .linux, .windows }) |tag| {
        try testing.expectEqual(
            ComponentPathVerdict.ok,
            checkPluginComponentPathOn("./commands/brief.md", tag),
        );
        // The `./` prefix is a validator lint, not a load-time gate.
        try testing.expectEqual(
            ComponentPathVerdict.ok,
            checkPluginComponentPathOn("commands/brief.md", tag),
        );
        try testing.expectEqual(
            ComponentPathVerdict.ok,
            checkPluginComponentPathOn("./commands/db/migrate.md", tag),
        );
        // A dot inside a segment is not a traversal.
        try testing.expectEqual(
            ComponentPathVerdict.ok,
            checkPluginComponentPathOn("./commands/my..brief.md", tag),
        );
    }
}

test "plugin component path refuses a backslash off Windows only" {
    // "On macOS and Linux, a path that contains a backslash anywhere in it,
    // even when the path stays inside the plugin. Components declared with
    // backslash paths therefore load on Windows only."
    for ([_]std.Target.Os.Tag{ .macos, .linux }) |tag| {
        try testing.expectEqual(
            ComponentPathVerdict.backslash_separator,
            checkPluginComponentPathOn(".\\commands\\brief.md", tag),
        );
        try testing.expectEqual(
            ComponentPathVerdict.backslash_separator,
            checkPluginComponentPathOn("./commands\\brief.md", tag),
        );
    }
    // The Windows arm is unreachable from this repository's CI, so it is
    // pinned here rather than claimed as observed.
    try testing.expectEqual(
        ComponentPathVerdict.ok,
        checkPluginComponentPathOn(".\\commands\\brief.md", .windows),
    );
}

test "plugin component path refuses escapes on every platform" {
    for ([_]std.Target.Os.Tag{ .macos, .linux, .windows }) |tag| {
        try testing.expectEqual(
            ComponentPathVerdict.escapes_root,
            checkPluginComponentPathOn("", tag),
        );
        try testing.expectEqual(
            ComponentPathVerdict.escapes_root,
            checkPluginComponentPathOn("../outside/brief.md", tag),
        );
        try testing.expectEqual(
            ComponentPathVerdict.escapes_root,
            checkPluginComponentPathOn("./commands/../../brief.md", tag),
        );
        // `..`s that cancel out are still a traversal spelling.
        try testing.expectEqual(
            ComponentPathVerdict.escapes_root,
            checkPluginComponentPathOn("./commands/../commands/brief.md", tag),
        );
        try testing.expectEqual(
            ComponentPathVerdict.escapes_root,
            checkPluginComponentPathOn("/etc/passwd", tag),
        );
    }
    // A Windows drive-absolute path is absolute on Windows too, where the
    // backslash rule does not fire.
    try testing.expectEqual(
        ComponentPathVerdict.escapes_root,
        checkPluginComponentPathOn("C:\\Windows\\brief.md", .windows),
    );
}
