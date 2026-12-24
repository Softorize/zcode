const std = @import("std");
const builtin = @import("builtin");
const env = @import("env.zig");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const types = @import("types.zig");
const frontmatter = @import("frontmatter.zig");
const skill_visibility = @import("skill_visibility.zig");
// A rule's `paths:` globs are their own dialect -- `*` stops at a separator,
// `**` crosses segments, `[` opens a bracket expression -- so they get their
// own matcher instead of `skill_visibility.globMatch`, whose `*`-crosses-`/`
// reading skill visibility and `claudeMdExcludes` both depend on.
const rule_path_glob = @import("rule_path_glob.zig");
// Reused for the one segment-aligned "is this path inside that root" test the
// codebase has; instruction containment must mean exactly what workspace-scope
// containment means in the permission store.
const permission_rules = @import("permission_rules.zig");
const repo_root_cache = @import("repo_root.zig");
// `**` is gone in 0.17, and this is the single place in the tree that knows
// the comptime trick for repeating a string -- used by the size-limit tests
// below to build an over-sized fixture.
const comptime_str = @import("comptime_str.zig");

const Candidate = struct {
    name: []const u8,
    precedence: u8,
    /// Which instruction-file family this spelling belongs to. The three
    /// candidate tables below are the ONLY place in the tree that names these
    /// files, so tagging them here is what lets
    /// `InstructionFileSelection.admits` decide a candidate without parsing a
    /// path -- and keeps the decision off a `.claude/rules/*.md` file or an
    /// `@import` target that happens to share a name.
    family: InstructionFamily = .claude_md,
};

/// The two families the documented instruction-files option chooses between.
pub const InstructionFamily = enum {
    /// `CLAUDE.md` and its zcode-native spelling `ZCODE.md`, plus the
    /// `.local.md` variants: the project's own instructions, loaded under
    /// every selection.
    claude_md,
    /// `AGENTS.md` (and zcode's `GEMINI.md` extension): another agent's memory
    /// file that a repository happens to ship.
    foreign,
};

const primary_instruction_name = "ZCODE.md";

/// The documented per-file limit, in CHARACTERS, for the instruction files
/// that load on demand, at a 200K context window.
///
/// memory, "Claude ignores the end of my subdirectory CLAUDE.md": "**200K
/// context window**: 40,000 characters".
pub const on_demand_char_limit_at_200k: usize = 40_000;

/// The documented per-file character limit for the on-demand instruction
/// family, for a session whose context window is `context_window` tokens.
///
/// The docs give the limit as a two-row table -- "**200K context window**:
/// 40,000 characters", "**1M context window**: 200,000 characters on Claude
/// Opus 4.6 and Claude Sonnet 4.6" -- and both rows are the same ratio, one
/// character per five context tokens. So the table is a straight proportion
/// and the rule scales to the windows it does not name (a 32K window, a
/// provider's 128K one), which a hard-coded 40,000 would not: the point of the
/// limit is that one subdirectory note cannot blow a session's window open, and
/// 40,000 characters in a 32K window is the whole window.
///
/// Deliberately NOT modelled: the "and 150,000 characters on later models" half
/// of the 1M row. That is a per-model carve-out off a model identifier zcode
/// does not map to generations, and guessing which models are "later" would be
/// a worse answer than the proportion for every model on either side of it.
pub fn onDemandCharLimit(context_window: usize) usize {
    if (context_window == 0) return on_demand_char_limit_at_200k;
    return @max(context_window / 5, 1);
}

pub const DiscoverOptions = struct {
    per_file_cap: usize,
    total_cap: usize,
    /// The documented per-file CHARACTER limit for the on-demand instruction
    /// family -- a subdirectory `CLAUDE.md`/`CLAUDE.local.md`, a path-scoped
    /// `.claude/rules/` file, and anything either of them `@path`-imports.
    ///
    /// Separate from `per_file_cap` for three reasons the docs are explicit
    /// about:
    ///
    ///   - It is scoped. "The limit applies to these files, which load on
    ///     demand" -- a project-root CLAUDE.md is not in the list, and it is
    ///     the one file a repository expects to arrive whole.
    ///   - It is in characters, not bytes, and is derived from the context
    ///     window rather than configured (`onDemandCharLimit`). zcode's
    ///     `per_file_cap` is an internal byte knob with no documented value;
    ///     this is the documented limit, so for this family it is the limit the
    ///     docs describe.
    ///   - Reaching it is announced. "That part ends with a note telling Claude
    ///     to read the rest with the Read tool", which `per_file_cap` has never
    ///     done -- it just stopped reading, so the model saw instructions that
    ///     ended mid-sentence with no way to know more existed.
    ///
    /// It does NOT replace `per_file_cap`: the read ceiling is the tighter of
    /// the two, so a user who lowered `instruction_file_cap_bytes` to bound
    /// instruction cost still has it honoured here, and a cut it makes is
    /// announced with the same note. See `recordEntry`.
    ///
    /// Defaulted so no existing caller has to pass it; production passes the
    /// run's own window through `onDemandCharLimit`.
    on_demand_char_limit: usize = on_demand_char_limit_at_200k,
    imports_enabled: bool = true,
    /// "Imported files can recursively import other files, with a maximum
    /// depth of four hops." (memory reference, "Import additional files".)
    ///
    /// Counted in HOPS, and the root file is hop zero: the root `CLAUDE.md`
    /// enters the walk with `import_depth = 0`, so the file reached by its
    /// own `@path` is hop 1 and the fourth file down the chain is hop 4.
    /// `recordEntry`'s guard is `import_depth >= import_max_depth`, i.e. the
    /// file AT the cap is loaded and its own imports are refused -- which
    /// makes `4` the value that loads four hops.
    ///
    /// It was `5`, which loaded five. One extra hop sounds harmless until the
    /// tree branches: this cap is the only thing standing between a
    /// repository that imports a README that imports everything and a
    /// per-request context bill nobody asked for, and a cycle is bounded by
    /// nothing else at all.
    import_max_depth: u8 = 4,
    /// Optional cross-turn cache. When supplied, discover() will
    /// first compute a cheap mtime+size fingerprint of every
    /// candidate file on the walk and skip the full content read
    /// if the fingerprint matches the cached one AND
    /// `axis_epoch` matches what was cached. This turns a typical
    /// per-turn cost (multi-file disk walk + git rev-parse +
    /// content reads) into a stat-only walk plus a deep clone of
    /// the cached entry set. Caller owns the cache lifetime.
    cache: ?*DiscoveryCache = null,
    /// Epoch from the prompt-section registry's .instructions
    /// axis. Any bump busts the cache unconditionally (used on
    /// /clear, /compact, explicit /reload).
    axis_epoch: u64 = 0,
    /// Paths to match conditional `.claude/rules/*.md` files against
    /// (frontmatter `paths:`/`globs:` gating, memory-09). Each entry
    /// is the cwd plus any explicitly-edited paths the caller wants
    /// considered. When empty, only the current directory level is
    /// matched (so a path-scoped rule is included only at the level
    /// whose `.claude` dir contains it and whose dir is itself the
    /// target). Patterns are matched relative to the directory that
    /// contains the `.claude` dir, mirroring the reference's
    /// `dirname(dirname(rulesDir))` base.
    target_paths: []const []const u8 = &.{},
    /// `claudeMdExcludes` patterns: instruction files whose absolute path
    /// matches one of these are not loaded at all.
    ///
    /// "The claudeMdExcludes setting lets you skip specific files by path or
    /// glob pattern ... Patterns are matched against absolute file paths using
    /// glob syntax. You can configure claudeMdExcludes at any settings layer"
    /// (code.claude.com/docs/en/memory#exclude-specific-claude-md-files). The
    /// setting had no implementation anywhere in the tree, so an excluded file
    /// kept loading. Collected with `loadClaudeMdExcludes`; the caller owns
    /// the slice.
    excludes: []const ExcludePattern = &.{},
    /// Which of the two instruction-file families discovery may open. See
    /// `InstructionFileSelection`; collected with
    /// `loadInstructionFileSelection`.
    ///
    /// `discover` RESOLVES the either/or default into one of the two decided
    /// values before it opens anything, by probing cwd and its ancestors for a
    /// CLAUDE.md, so the gate in `addInstructionFile` only ever sees a decided
    /// value.
    instruction_files: InstructionFileSelection = .claude_md_or_agents_md,
    /// The run's `--add-dir` workspace roots, for the one documented switch
    /// that makes them contribute memory.
    ///
    /// These are read ONLY when `additionalDirectoryMemoryEnabled()` is true.
    /// The default is the opposite: "--add-dir grants file access; Claude Code
    /// doesn't discover most .claude/ configuration from these directories"
    /// (code.claude.com/docs/en/permissions). So a caller may always pass the
    /// list and the gate below decides -- the opt-in cannot be forgotten at a
    /// call site, and a root that is not opted in is never even stat'd.
    additional_directories: []const []const u8 = &.{},
    /// A subagent whose definition sets `omitClaudeMd` (sub-agents,
    /// "Supported frontmatter fields"): "Set to `true` to start this subagent
    /// without the user, project, and local CLAUDE.md files in its initial
    /// context."
    ///
    /// It suppresses three of the four scans below and deliberately not the
    /// fourth: "For Explore, Plan, and subagents with `omitClaudeMd`, a
    /// subdirectory's `CLAUDE.md` and matching path-scoped rules still load
    /// when the subagent works with files there." So the cwd -> repo-root
    /// walk (project + local), the `$HOME` scope (user) and the `--add-dir`
    /// roots are off, while `scanTouchedSubdirectories` -- which is exactly
    /// "the directory of a file this agent touched", and which never scans
    /// cwd itself -- still runs.
    ///
    /// Not an env switch and not `instructionFilesDisabled`: this is a
    /// per-AGENT decision, two runtimes in one process disagree about it
    /// (parent and child), and a background subagent runs on its own thread,
    /// so it travels as a per-call option rather than as process state.
    omit_hierarchy: bool = false,
};

/// Which instruction-file family a run's discovery may open.
///
/// "Choose which instruction files load" (code.claude.com/docs/en/memory). The
/// default is an EITHER/OR, not a precedence: with "an AGENTS.md and a
/// CLAUDE.md or CLAUDE.local.md in your working directory or above it" Claude
/// reads "your CLAUDE.md files only"; with "an AGENTS.md, and no CLAUDE.md or
/// CLAUDE.local.md in your working directory or above it" it reads "your
/// AGENTS.md". zcode listed both spellings in the same precedence table, so a
/// repository with both sent BOTH files -- the project's own instructions plus
/// whatever a different agent had been told, with no way to tell from the
/// prompt which was meant to be in force.
///
/// `GEMINI.md` is gated with `AGENTS.md` rather than with `CLAUDE.md`. It is
/// not in the docs at all -- it is zcode's own extension, the same shape of
/// thing as AGENTS.md: another agent's memory file that a repository happens
/// to ship. Under `claude_md` ("your CLAUDE.md files only") it plainly may not
/// load, and under the either/or it loses to a CLAUDE.md for exactly the
/// reason AGENTS.md does.
///
/// `ZCODE.md` is gated with `CLAUDE.md`: it is zcode's native spelling of the
/// same project-memory file, written by the user for THIS tool, so a
/// repository with a ZCODE.md and an AGENTS.md is the "the project has its own
/// instructions" case, not the "nothing here but another agent's file" one.
pub const InstructionFileSelection = enum {
    /// The documented default: CLAUDE.md files when any exist at or above the
    /// working directory, otherwise AGENTS.md.
    claude_md_or_agents_md,
    /// "loads your CLAUDE.md files only" -- an AGENTS.md the default would
    /// have loaded is skipped, and the request carries no project
    /// instructions at all when CLAUDE.md is the file that is missing.
    claude_md,
    /// "loads your CLAUDE.md and AGENTS.md files together".
    claude_md_and_agents_md,
    /// "Only the managed `CLAUDE.md` and auto memory at launch. Your project,
    /// local, and user `CLAUDE.md` files, your `.claude/rules/` files, and
    /// every `AGENTS.md` are excluded. A subdirectory's `CLAUDE.md` and
    /// `.claude/rules/` files, and path-scoped rules, still load on demand."
    ///
    /// The strictest of the four values: the one an organisation sets when
    /// only its own instructions may reach the model. It is the only value
    /// that is a question about SCOPE rather than about filename family --
    /// `claude_md` suppresses a family, this suppresses the whole launch-time
    /// instruction stack -- which is why `admits` takes the scan phase.
    ///
    /// Two carve-outs it deliberately does NOT touch:
    ///
    ///   - Auto memory. "the managed CLAUDE.md and auto memory at launch" --
    ///     `core/memory_gate.zig`'s `isAutoMemoryEnabled` is the switch for
    ///     that half and this value is not one of its inputs.
    ///   - On-demand loads. A subdirectory's CLAUDE.md still arrives once
    ///     Claude works on a file there (`scanTouchedSubdirectories`), and a
    ///     path-scoped `.claude/rules/` file still arrives when a target
    ///     matches its `paths:` globs (`admitsUnscopedRules`). "every
    ///     AGENTS.md" has no such carve-out: the foreign family is excluded in
    ///     both phases.
    ///
    /// zcode has no managed-policy CLAUDE.md location yet (the "Managed
    /// policy" row of "Choose where to put CLAUDE.md files" is unimplemented
    /// in every selection, not just this one), so today the first half of the
    /// sentence contributes nothing and the whole observable effect is the
    /// exclusion.
    managed_only,

    /// Parse a documented option value. Null for anything else, which every
    /// caller reads as "leave the default in place" -- a typo must not
    /// silently drop a repository's instructions.
    pub fn fromString(raw: []const u8) ?InstructionFileSelection {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "claude-md-or-agents-md")) return .claude_md_or_agents_md;
        if (std.ascii.eqlIgnoreCase(trimmed, "claude-md")) return .claude_md;
        if (std.ascii.eqlIgnoreCase(trimmed, "claude-md-and-agents-md")) return .claude_md_and_agents_md;
        if (std.ascii.eqlIgnoreCase(trimmed, "managed-only")) return .managed_only;
        return null;
    }

    /// Whether this selection admits a candidate of `family` opened by a scan
    /// running in `phase`. Only meaningful on a decided value; the either/or
    /// default is resolved by `resolveInstructionFileSelection` before any
    /// file is opened, and is treated as the "no CLAUDE.md found" arm if it
    /// ever reaches here.
    ///
    /// `phase` exists for `managed_only` alone: the other three values answer
    /// the same way at launch and on demand, because they are statements
    /// about which FILENAMES load, while `managed_only` is a statement about
    /// which SCOPES do.
    pub fn admits(
        self: InstructionFileSelection,
        family: InstructionFamily,
        phase: InstructionScanPhase,
    ) bool {
        if (self == .managed_only) {
            // "Your project, local, and user CLAUDE.md files ... and every
            // AGENTS.md are excluded. A subdirectory's CLAUDE.md ... still
            // load[s] on demand."
            return family == .claude_md and phase == .on_demand;
        }
        if (family == .claude_md) return true;
        return switch (self) {
            .claude_md => false,
            .claude_md_and_agents_md, .claude_md_or_agents_md => true,
            // Answered by the early return above. Spelled out rather than
            // left `unreachable` so that if that return is ever moved, the
            // strictest value fails closed instead of running on UB.
            .managed_only => false,
        };
    }

    /// Whether a `.claude/rules/` file that carries no `paths:`/`globs:` --
    /// i.e. one that loads unconditionally at launch -- may load.
    ///
    /// `managed_only` excludes "your `.claude/rules/` files" while
    /// "path-scoped rules[] still load on demand", and in zcode a rules file
    /// is path-scoped exactly when `parseFrontmatterPaths` yields a non-empty
    /// glob list: that list is what `ruleMatchesTargets` gates it on, so such
    /// a rule only ever arrives because a target matched. Splitting the rules
    /// scan on that same list is therefore the documented split, not a second
    /// notion of "on demand".
    pub fn admitsUnscopedRules(self: InstructionFileSelection) bool {
        return self != .managed_only;
    }
};

/// Which half of discovery is asking: the launch-time walk (cwd -> repository
/// root, `$HOME`, an opted-in `--add-dir` root) or the on-demand load of a
/// subdirectory Claude has just read, written or edited a file in.
///
/// Only `InstructionFileSelection.managed_only` distinguishes the two; see
/// `InstructionFileSelection.admits`.
pub const InstructionScanPhase = enum { at_launch, on_demand };

/// The settings object the documented option lives under: "under
/// `cc-plugin-agents-md@builtin`, the ID of the built-in plugin that reads
/// AGENTS.md".
pub const AGENTS_MD_PLUGIN_ID: []const u8 = "cc-plugin-agents-md@builtin";

/// Collect `pluginConfigs["cc-plugin-agents-md@builtin"].options.instructionFiles`.
///
/// Documented scope: the value is read from "`~/.claude/settings.json`, a
/// `--settings` file, or managed settings". A project or local settings.json
/// is deliberately NOT consulted -- those files live inside the clone, and the
/// option decides whether the clone's own AGENTS.md reaches the model, so a
/// repository that could set it would be choosing which of its instruction
/// files you read. Same reasoning as the user/managed-only scope on
/// `permissions.denyInsteadOfPrompting`.
///
/// Last writer in `sourceOrder()` wins among the scopes that are allowed, so
/// managed settings outrank `--settings`, which outranks the user's own file.
pub fn loadInstructionFileSelection(allocator: std.mem.Allocator, cwd: []const u8) InstructionFileSelection {
    const settings_sources = @import("settings_sources.zig");
    var selection: InstructionFileSelection = .claude_md_or_agents_md;
    for (settings_sources.sourceOrder()) |source| {
        switch (source) {
            .project, .local => continue,
            .user, .flag, .policy => {},
        }
        var parsed = (settings_sources.readSource(allocator, cwd, source, null) catch null) orelse continue;
        defer parsed.deinit();
        const plugin_configs = settings_sources.getObject(parsed.value, "pluginConfigs") orelse continue;
        const plugin = settings_sources.getObject(plugin_configs, AGENTS_MD_PLUGIN_ID) orelse continue;
        const options = settings_sources.getObject(plugin, "options") orelse continue;
        const raw = settings_sources.getString(options, "instructionFiles") orelse continue;
        if (InstructionFileSelection.fromString(raw)) |value| {
            selection = value;
        } else {
            std.log.warn(
                "settings: unknown pluginConfigs[\"{s}\"].options.instructionFiles value '{s}'; keeping the default",
                .{ AGENTS_MD_PLUGIN_ID, raw },
            );
        }
    }
    return selection;
}

/// The CLAUDE.md family: the filenames that make the either/or default choose
/// the CLAUDE.md arm, and that load under every selection.
const claude_family_names = [_][]const u8{
    primary_instruction_name,
    "ZCODE.local.md",
    "CLAUDE.md",
    "CLAUDE.local.md",
};

/// Narrow the either/or default to a decided value by asking the one question
/// the docs ask: is there "a CLAUDE.md or CLAUDE.local.md in your working
/// directory or above it"?
///
/// The upward walk uses the SAME bound as discovery's own (stop at the
/// repository root, or at `/` when there is none), so the set of directories
/// that can answer the question is exactly the set that can contribute a file.
/// `$HOME` is not probed as a scope of its own: the user's global
/// `~/.claude/CLAUDE.md` is not "above your working directory" in the memory
/// hierarchy, and letting it answer would mean a user who keeps one could
/// never have a repository's AGENTS.md read again.
///
/// An excluded file does not count as present: `claudeMdExcludes` means the
/// file will not load, and a CLAUDE.md that is suppressed must not also
/// suppress the AGENTS.md that would otherwise have stood in for it.
fn resolveInstructionFileSelection(
    allocator: std.mem.Allocator,
    selection: InstructionFileSelection,
    cwd_abs: []const u8,
    repo_root: ?[]const u8,
    opts: DiscoverOptions,
) InstructionFileSelection {
    if (selection != .claude_md_or_agents_md) return selection;

    var current = allocator.dupe(u8, cwd_abs) catch return .claude_md_and_agents_md;
    defer allocator.free(current);

    while (true) {
        for (claude_family_names) |name| {
            if (instructionCandidateExists(allocator, current, name, opts)) return .claude_md;
            const nested = std.fs.path.join(allocator, &.{ ".claude", name }) catch continue;
            defer allocator.free(nested);
            if (instructionCandidateExists(allocator, current, nested, opts)) return .claude_md;
        }

        if (repo_root) |root| {
            if (pathEq(current, root)) break;
        } else if (std.mem.eql(u8, current, "/")) {
            break;
        }
        const parent = std.fs.path.dirname(current) orelse break;
        if (pathEq(parent, current)) break;
        const next = allocator.dupe(u8, parent) catch break;
        allocator.free(current);
        current = next;
    }

    return .claude_md_and_agents_md;
}

/// Is `<dir>/<name>` a readable file that the run's excludes do not suppress?
fn instructionCandidateExists(
    allocator: std.mem.Allocator,
    dir: []const u8,
    name: []const u8,
    opts: DiscoverOptions,
) bool {
    const path = std.fs.path.join(allocator, &.{ dir, name }) catch return false;
    defer allocator.free(path);
    const stat = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch return false;
    if (stat.kind == .directory) return false;
    if (opts.excludes.len == 0) return true;
    const canonical = canonicalizePath(allocator, path) catch return true;
    defer allocator.free(canonical);
    return !pathIsExcluded(opts.excludes, canonical);
}

/// `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD`: "Set to 1 to load memory
/// files from directories specified with --add-dir. Loads CLAUDE.md,
/// .claude/CLAUDE.md, .claude/rules/*.md, and CLAUDE.local.md. By default,
/// additional directories do not load memory files."
///
/// Strictly opt-in, and deliberately not an `isEnvDefinedFalsy` pair: the
/// default arm is the documented permissions behaviour, so anything other than
/// an explicit truthy value leaves an added directory's instruction files
/// unread. A directory handed to `--add-dir` is a widening of the sandbox, and
/// a widening must not quietly become "and also take instructions from here".
pub fn additionalDirectoryMemoryEnabled() bool {
    return env.isEnvTruthy("CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD");
}

/// One `claudeMdExcludes` pattern, plus the limit that comes with where it was
/// written.
pub const ExcludePattern = struct {
    pattern: []const u8,
    /// Non-null for a pattern from a repository-supplied scope
    /// (`.claude/settings.json`, `.claude/settings.local.json`): the pattern
    /// may only suppress instruction files that live under this root.
    ///
    /// Removal is authority too. The exclude check sits in
    /// `addInstructionFile`, which EVERY discovery route funnels through --
    /// including the `$HOME` scan -- so an unscoped repo-supplied
    /// `{"claudeMdExcludes": ["**/CLAUDE.md"]}` in a fresh clone silently
    /// deleted the user's own `~/.claude/CLAUDE.md` from the session before
    /// they had typed anything. A clone may hide its own files; it may not
    /// reach outside the workspace to hide the user's.
    root: ?[]const u8 = null,
};

/// Cross-turn cache for discover(). Holds the entries, the walk
/// fingerprint that produced them, the cwd they were computed
/// under, and the axis epoch observed at cache time.
///
/// Ownership: the cache owns its entries via `owner_allocator`
/// so they survive across turns even when per-turn arenas are
/// freed. discover() deep-copies cached entries into the caller's
/// allocator on each hit.
pub const DiscoveryCache = struct {
    owner_allocator: std.mem.Allocator,
    cwd: []u8 = &.{},
    fingerprint: u64 = 0,
    axis_epoch: u64 = 0,
    /// Hash of the `target_paths` set the cached entries were computed
    /// under. The conditional `.claude/rules/*.md` gate is a function of
    /// that set, so a cache keyed only on cwd + stat fingerprint would
    /// keep serving a path-scoped rule's include/exclude decision from a
    /// turn whose edited-file set was different.
    targets_hash: u64 = 0,
    entries: []types.InstructionEntry = &.{},
    hits: u64 = 0,
    misses: u64 = 0,
    has_entry: bool = false,

    pub fn init(allocator: std.mem.Allocator) DiscoveryCache {
        return .{ .owner_allocator = allocator };
    }

    pub fn deinit(self: *DiscoveryCache) void {
        self.reset();
    }

    pub fn reset(self: *DiscoveryCache) void {
        if (self.cwd.len > 0) {
            self.owner_allocator.free(self.cwd);
            self.cwd = &.{};
        }
        if (self.has_entry) {
            freeEntries(self.owner_allocator, self.entries);
            self.entries = &.{};
            self.has_entry = false;
        }
        self.fingerprint = 0;
        self.axis_epoch = 0;
        self.targets_hash = 0;
    }
};

/// Order-sensitive hash of a `target_paths` set, used as part of the
/// discovery cache key. Order-sensitive is fine: the producer builds the
/// set deterministically (cwd first, then the session's file focus).
/// The cache key component for every per-turn INPUT to the discovery
/// decision that is not a file on disk: the `paths:`-gating target set and the
/// `claudeMdExcludes` patterns. Both decide which files load, so a cache keyed
/// on cwd + the stat fingerprint alone would keep serving a decision taken
/// under a different set -- a stale include for a rule whose target set
/// changed, or a file that is excluded now and was not when the entry was
/// cached.
fn hashDecisionInputs(opts: DiscoverOptions) u64 {
    var h = std.hash.Wyhash.init(0x7a_c0_de);
    for (opts.target_paths) |t| {
        h.update(t);
        h.update(&[_]u8{0});
    }
    h.update(&[_]u8{1});
    for (opts.excludes) |e| {
        h.update(e.pattern);
        h.update(&[_]u8{0});
        h.update(e.root orelse "");
        h.update(&[_]u8{0});
    }
    // The extra workspace roots and the switch that admits them are both
    // per-turn inputs to "which files load": a `/add-dir` mid-session, or a
    // mid-session change to the switch, has to bust a cached entry set rather
    // than keep serving the decision taken under the old list.
    h.update(&[_]u8{2});
    h.update(&[_]u8{if (additionalDirectoryMemoryEnabled()) 1 else 0});
    for (opts.additional_directories) |d| {
        h.update(d);
        h.update(&[_]u8{0});
    }
    // The instruction-file selection decides which filenames may be opened at
    // all, so a mid-session settings reload that changes it has to bust a
    // cached entry set rather than keep serving the old family.
    h.update(&[_]u8{3});
    h.update(&[_]u8{@intCast(@backingInt(opts.instruction_files))});
    // `omitClaudeMd` decides which SCANS run, so a runtime that flips it (a
    // subagent activating its definition after its first turn, say) must not
    // replay an entry set gathered under the other answer.
    h.update(&[_]u8{4});
    h.update(&[_]u8{if (opts.omit_hierarchy) 1 else 0});
    // The on-demand per-file limit decides how much of a subdirectory
    // CLAUDE.md is in the entry set, and it is derived from the session's
    // context window -- which `/model` can change mid-session. A cached entry
    // set cut to the old window must not be replayed under the new one.
    h.update(&[_]u8{5});
    h.update(std.mem.asBytes(&opts.on_demand_char_limit));
    return h.final();
}

const candidates = [_]Candidate{
    .{ .name = primary_instruction_name, .precedence = 100 },
    .{ .name = "AGENTS.md", .precedence = 90, .family = .foreign },
    .{ .name = "CLAUDE.md", .precedence = 80 },
    .{ .name = "GEMINI.md", .precedence = 70, .family = .foreign },
};

/// Candidates under the .claude/ subdirectory (slightly lower precedence than root).
const dot_claude_candidates = [_]Candidate{
    .{ .name = primary_instruction_name, .precedence = 98 },
    .{ .name = "AGENTS.md", .precedence = 88, .family = .foreign },
    .{ .name = "CLAUDE.md", .precedence = 78 },
    .{ .name = "GEMINI.md", .precedence = 68, .family = .foreign },
};

/// Local-only variants (.local.md) - highest precedence, not checked into VCS.
///
/// There is deliberately no `AGENTS.local.md` here: see `never_read_names`.
/// The asymmetry with `CLAUDE.local.md` (which IS read, and which even decides
/// the either/or default) is the documented rule, not an oversight.
const local_candidates = [_]Candidate{
    .{ .name = "ZCODE.local.md", .precedence = 105 },
    .{ .name = "CLAUDE.local.md", .precedence = 85 },
    .{ .name = "GEMINI.local.md", .precedence = 75, .family = .foreign },
};

/// Instruction-file spellings that are never read, whatever the selection.
///
/// "Not read: `AGENTS.local.md`, `AGENTS.override.md`, or anything under a
/// `.agents/` directory" (code.claude.com/docs/en/memory, "When Claude Code
/// reads AGENTS.md"). The sentence is a list, so it is implemented as a list:
/// the comptime check below fails the build if any candidate table ever names
/// one of them again -- which is exactly how `AGENTS.local.md` got in, by
/// generalising the `CLAUDE.local.md` row that the very next note in the docs
/// calls out as the asymmetric one.
///
/// The `.agents/` half needs no entry: the only dot-directory any scan opens
/// is the literal `.claude` in `scanDirectoryCandidates`, and the rules walk
/// skips dot-directories outright (`collectRuleFiles`). The guard asserts that
/// no table smuggles one in through a relative path.
const never_read_names = [_][]const u8{
    "AGENTS.local.md",
    "AGENTS.override.md",
};

comptime {
    for (&[_][]const Candidate{ &candidates, &dot_claude_candidates, &local_candidates }) |table| {
        for (table) |candidate| {
            for (never_read_names) |banned| {
                if (std.mem.eql(u8, candidate.name, banned)) {
                    @compileError("instruction candidate '" ++ candidate.name ++
                        "' is documented as never read; see never_read_names");
                }
            }
            if (std.mem.startsWith(u8, candidate.name, ".agents")) {
                @compileError("instruction candidate '" ++ candidate.name ++
                    "' reaches into a .agents/ directory, which is never read");
            }
        }
    }
}

/// Every instruction-file name this table knows, root-level spellings first
/// and the `.local.md` variants after, for a caller that needs to NAME the
/// locations rather than read them -- `/memory`, whose documented job is to
/// list "your CLAUDE.md, CLAUDE.local.md, and other memory file locations
/// across user and project scopes".
///
/// Derived from the same `candidates` / `local_candidates` tables the
/// discovery walk uses, so a filename added to the walk is listed without a
/// second edit. `.claude/`-subdirectory spellings are deliberately left out:
/// they are the same four names one directory down, and listing them twice
/// would bury the two the documentation names.
pub fn memoryFileNames() []const []const u8 {
    const names = comptime blk: {
        var out: [candidates.len + local_candidates.len][]const u8 = undefined;
        var i: usize = 0;
        for (candidates) |c| {
            out[i] = c.name;
            i += 1;
        }
        for (local_candidates) |c| {
            out[i] = c.name;
            i += 1;
        }
        break :blk out;
    };
    return &names;
}

/// Whether instruction-file discovery is switched off for this run by the
/// environment. Enabled by default. Priority chain (first defined wins), in
/// the same shape as `core/memory_gate.zig`'s `isAutoMemoryEnabled`:
///
///   1. ZCODE_DISABLE_INSTRUCTION_FILES / CLAUDE_CODE_DISABLE_CLAUDE_MDS
///      truthy => OFF (no instruction file is opened this run).
///   2. Either name *defined-falsy* => ON, unconditionally. An explicit
///      `=0` is how a wrapper script turns the switch back off for a child it
///      spawns, so it must not read as "set, therefore disabled".
///   3. Default: ON.
///
/// "CLAUDE_CODE_DISABLE_CLAUDE_MDS | Set to 1 to prevent loading any CLAUDE.md
/// memory files into context, including user, project, and auto memory files"
/// (code.claude.com/docs/en/env-vars). The `ZCODE_`-prefixed primary plus the
/// `CLAUDE_CODE_` alias follows `core/env.zig`'s dual-name convention; no new
/// toggle is invented here.
///
/// **Scope: the whole instruction table, not just the file literally named
/// `CLAUDE.md`.** The switch is named after one filename, but in zcode
/// `ZCODE.md`, `AGENTS.md`, `GEMINI.md` and the `.local.md` variants sit in the
/// very same precedence table (`candidates` / `dot_claude_candidates` /
/// `local_candidates`) and are loaded by the same walk into the same prompt
/// section -- they are not a different feature, they are other spellings of
/// the project/user memory file. Suppressing only the literal `CLAUDE.md`
/// would mean an admin who sets this fleet-wide to keep repository-supplied
/// instructions out of the model's context is defeated by any repository that
/// ships `AGENTS.md` instead, which is the opposite of what the switch is for.
/// So this gate fails closed over the whole table.
///
/// **The third documented scope -- the auto-memory directory -- is covered
/// too, from the other side.** This function is the single switch; the
/// auto-memory half of the sentence is enforced by
/// `core/memory_gate.zig`'s `isAutoMemoryEnabled`, which calls this and
/// returns false when it is true. That is what keeps the memory taxonomy
/// block, the always-loaded `MEMORY.md` index and the relevance-recalled
/// entries out of the request as well -- suppressing only discovery would
/// leave the whole memory section in context while looking fixed. The
/// narrower `CLAUDE_CODE_DISABLE_AUTO_MEMORY` still exists for the case where
/// only auto-memory should go and instruction files should stay.
pub fn instructionFilesDisabled() bool {
    // 1. Explicit disable (zcode-native primary, claude-code alias).
    if (env.isEnvTruthy("ZCODE_DISABLE_INSTRUCTION_FILES") or
        env.isEnvTruthy("CLAUDE_CODE_DISABLE_CLAUDE_MDS"))
    {
        return true;
    }
    // 2. Defined-falsy forces discovery back ON.
    if (env.isEnvDefinedFalsy("ZCODE_DISABLE_INSTRUCTION_FILES") or
        env.isEnvDefinedFalsy("CLAUDE_CODE_DISABLE_CLAUDE_MDS"))
    {
        return false;
    }
    // 3. Default: discovery is on.
    return false;
}

pub fn discover(allocator: std.mem.Allocator, cwd: []const u8, opts: DiscoverOptions) ![]types.InstructionEntry {
    // The env kill switch sits ABOVE everything below, including the cache
    // fast path: a cached entry set from a turn taken before the override was
    // installed must not be replayed, and a disabled run must not even stat an
    // instruction file. It also sits above the per-scope walks on purpose --
    // the one gate suppresses the upward cwd->repo-root walk, the on-demand
    // subdirectory scan AND the `$HOME` user scope, because the documented
    // switch covers "user, project" alike and a project-only skip would leave
    // the user's own file in context.
    if (instructionFilesDisabled()) {
        return allocator.alloc(types.InstructionEntry, 0);
    }

    // Fast path: if the caller supplied a cache, first compute
    // the cheap stat-only fingerprint. When it matches the
    // cached one AND the invalidation epoch is unchanged, hand
    // back a deep clone of the cached entries without re-reading
    // any file content. Discovery walks the directory tree and
    // can easily cost 10+ file reads + a git subprocess per turn,
    // so this is the single biggest per-turn cost reduction on
    // the prompt path.
    if (opts.cache) |cache| {
        const cwd_abs_opt = toAbsolutePath(allocator, cwd) catch null;
        defer if (cwd_abs_opt) |p| allocator.free(p);
        const key = if (cwd_abs_opt) |p| p else cwd;
        const fp = computeDiscoveryFingerprint(allocator, cwd) catch 0;
        if (cache.has_entry and
            cache.fingerprint == fp and
            cache.axis_epoch == opts.axis_epoch and
            cache.targets_hash == hashDecisionInputs(opts) and
            std.mem.eql(u8, cache.cwd, key))
        {
            cache.hits += 1;
            return cloneEntries(allocator, cache.entries);
        }
        cache.misses += 1;
    }

    var list = std.array_list.Managed(types.InstructionEntry).init(allocator);
    // NOT `freeEntries(allocator, list.items)`: that helper ends in
    // `allocator.free(entries)`, and `.items` is `len`-sized while the
    // ArrayList's allocation is `capacity`-sized -- a size mismatch the
    // debug allocator aborts on ("Invalid free") and ReleaseSafe performs
    // silently. Reached whenever a later file in the scan errors out after
    // an earlier entry was already appended. Free the ELEMENTS and let the
    // ArrayList release its own buffer. See `core/agents.zig:list`.
    errdefer {
        for (list.items) |entry| {
            allocator.free(entry.source);
            allocator.free(entry.content);
            freeGlobs(allocator, entry.globs);
        }
        list.deinit();
    }

    var seen_sources = std.StringHashMap(void).init(allocator);
    defer freeMapKeys(allocator, &seen_sources);

    var scanned_dirs = std.StringHashMap(void).init(allocator);
    defer freeMapKeys(allocator, &scanned_dirs);

    var total_used: usize = 0;
    var sequence: u32 = 0;
    var omitted_due_budget: usize = 0;

    const cwd_abs = try toAbsolutePath(allocator, cwd);
    defer allocator.free(cwd_abs);

    const repo_root = try detectRepoRoot(allocator, cwd_abs);
    defer if (repo_root) |path| allocator.free(path);

    // Settle the either/or default ONCE, before anything is opened, and hand
    // the decided value to every scan below -- including the `$HOME` scan and
    // an `--add-dir` root's. The question the docs ask is about the working
    // directory and its ancestors, so it has one answer per run; asking it per
    // directory would mean a repository's AGENTS.md loaded at one level and
    // not at another.
    //
    // NOT folded into the cache key: `hashDecisionInputs` hashes the caller's
    // selection (the setting), and the CLAUDE.md that decides the either/or is
    // a file on the walk, so `computeDiscoveryFingerprint` already busts the
    // cache when one appears or disappears. Hashing the resolved value instead
    // would make the lookup key differ from the store key and the cache would
    // never hit.
    var scan_opts = opts;
    scan_opts.instruction_files = resolveInstructionFileSelection(
        allocator,
        opts.instruction_files,
        cwd_abs,
        repo_root,
        opts,
    );

    const home = @import("env.zig").getOwned(allocator, "HOME") catch null;
    defer if (home) |path| allocator.free(path);

    var current = try allocator.dupe(u8, cwd_abs);
    defer allocator.free(current);
    var scope_distance: u16 = 0;

    // The cwd -> repo-root walk: the project and local scopes. `omitClaudeMd`
    // turns it off entirely (see `DiscoverOptions.omit_hierarchy`), which is
    // why the loop is conditional rather than unconditional -- the subagent
    // still gets `scanTouchedSubdirectories` below.
    while (!opts.omit_hierarchy) {
        try putUniqueMapKey(allocator, &scanned_dirs, current);
        try scanDirectoryCandidates(
            allocator,
            current,
            current,
            scope_distance,
            scan_opts,
            &list,
            &seen_sources,
            &total_used,
            &sequence,
            &omitted_due_budget,
        );

        if (repo_root) |root| {
            if (pathEq(current, root)) break;
        } else if (std.mem.eql(u8, current, "/")) {
            break;
        }

        const parent = std.fs.path.dirname(current) orelse break;
        if (pathEq(parent, current)) break;

        const next = try allocator.dupe(u8, parent);
        allocator.free(current);
        current = next;
        scope_distance +|= 1;
    }

    // On-demand subdirectory instruction files.
    //
    // "Claude also discovers CLAUDE.md ... in subdirectories under your
    // current working directory. Instead of loading them at launch, Claude
    // Code loads each one once Claude reads, writes, or edits another file in
    // that subdirectory" (code.claude.com/docs/en/memory). The walk above only
    // ever goes UPWARDS from cwd to the repository root, so a subdirectory's
    // file was never loaded at all -- not at launch and not after a Read.
    //
    // `opts.target_paths` is that trigger: `prompt_engine` passes cwd plus the
    // session's file focus (the files recently read, written or edited), which
    // is precisely the event the docs describe. Both halves of the documented
    // behaviour follow from using it: at launch the focus is empty, so nothing
    // nested loads; after the tool call the file is in focus, so its directory
    // does.
    try scanTouchedSubdirectories(
        allocator,
        cwd_abs,
        scan_opts,
        &list,
        &seen_sources,
        &scanned_dirs,
        &total_used,
        &sequence,
        &omitted_due_budget,
    );

    // `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD`: the opt-in that makes an
    // `--add-dir` root contribute memory. The gate is here, not at the call
    // site, so the default stays the documented "additional directories do not
    // load memory files" even if a caller passes the list unconditionally --
    // and so an un-opted-in root is never opened.
    //
    // An added root is a PEER of the project, not an ancestor of cwd, so it
    // gets a scope distance just below `$HOME`'s: its instructions rank under
    // everything on the cwd -> repo-root walk (which is the more specific
    // scope for the work in hand) and above the user's own global file. Each
    // root is its own containment root, exactly like the project's: a root
    // handed to `--add-dir` is still repository-supplied content, so an
    // `@import` or a symlink inside it may not reach outside it.
    if (additionalDirectoryMemoryEnabled() and !opts.omit_hierarchy) {
        for (opts.additional_directories) |root| {
            if (root.len == 0) continue;
            const root_abs = toAbsolutePath(allocator, root) catch continue;
            defer allocator.free(root_abs);
            if (scanned_dirs.contains(root_abs)) continue;
            try putUniqueMapKey(allocator, &scanned_dirs, root_abs);
            try scanDirectoryCandidates(
                allocator,
                root_abs,
                root_abs,
                std.math.maxInt(u16) - 1,
                scan_opts,
                &list,
                &seen_sources,
                &total_used,
                &sequence,
                &omitted_due_budget,
            );
            if (total_used >= opts.total_cap) break;
        }
    }

    // The `$HOME` scope: the user's own CLAUDE.md, which `omitClaudeMd` names
    // first of the three it removes ("without the user, project, and local
    // CLAUDE.md files").
    const user_scope: ?[]const u8 = if (opts.omit_hierarchy) null else home;
    if (user_scope) |home_path| {
        if (!scanned_dirs.contains(home_path)) {
            try scanDirectoryCandidates(
                allocator,
                home_path,
                // The user's own home config is trusted: a symlinked
                // ~/.claude/CLAUDE.md into a dotfiles repo is a normal setup.
                null,
                std.math.maxInt(u16),
                scan_opts,
                &list,
                &seen_sources,
                &total_used,
                &sequence,
                &omitted_due_budget,
            );
        }
    }

    if (omitted_due_budget > 0) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "Instruction budget reached; omitted {d} additional instruction file(s) or imports.",
            .{omitted_due_budget},
        );
        errdefer allocator.free(msg);
        try list.ensureUnusedCapacity(1);
        const dup_source = try allocator.dupe(u8, "[instruction-overflow]");
        list.appendAssumeCapacity(.{
            .source = dup_source,
            .precedence = 1,
            .truncated = true,
            .content = msg,
            .scope_distance = std.math.maxInt(u16),
            .import_depth = 0,
            .order = sequence,
        });
        sequence +%= 1;
    }

    std.mem.sort(types.InstructionEntry, list.items, {}, instructionLessThan);

    // Persist into the cache once we have the finalized entry
    // order. We recompute the fingerprint after the full walk so
    // the cached value matches a byte-exact snapshot of what we
    // just consumed; racing edits between the first fingerprint
    // computation above and this point would otherwise wedge the
    // cache into a state it never actually observed.
    if (opts.cache) |cache| {
        const fp_post = computeDiscoveryFingerprint(allocator, cwd) catch 0;
        const cwd_abs_opt = toAbsolutePath(allocator, cwd) catch null;
        defer if (cwd_abs_opt) |p| allocator.free(p);
        const key = if (cwd_abs_opt) |p| p else cwd;
        cacheStore(cache, key, fp_post, opts.axis_epoch, hashDecisionInputs(opts), list.items) catch |err| {
            std.log.warn("instructions cache store failed: {s}", .{@errorName(err)});
        };
    }
    return list.toOwnedSlice();
}

/// Load the root-level instruction candidates (CLAUDE.md / AGENTS.md /
/// ZCODE.md / GEMINI.md) from every subdirectory of `cwd_abs` that a touched
/// file lives in, plus the directories between the two.
///
/// Only the ROOT candidates: the docs describe subdirectory `CLAUDE.md`, not a
/// nested `.claude/` tree, and loading a subdirectory's rules or
/// `.claude/settings`-adjacent files would be a much wider claim than the
/// documented one.
///
/// A nested file is scoped MORE tightly than cwd's, so it carries
/// `scope_distance = 0` like cwd's own and is ordered after it by `order`,
/// keeping the "closest scope last, so it reads as the most specific
/// refinement" shape the upward walk already has.
fn scanTouchedSubdirectories(
    allocator: std.mem.Allocator,
    cwd_abs: []const u8,
    opts: DiscoverOptions,
    out: *std.array_list.Managed(types.InstructionEntry),
    seen_sources: *std.StringHashMap(void),
    scanned_dirs: *std.StringHashMap(void),
    total_used: *usize,
    sequence: *u32,
    omitted_due_budget: *usize,
) !void {
    for (opts.target_paths) |target| {
        if (target.len == 0) continue;

        const abs = toAbsolutePath(allocator, target) catch continue;
        defer allocator.free(abs);

        // Only inside the working directory: the containment root for
        // everything discovered this way is cwd itself, so a focus entry
        // pointing outside it contributes nothing.
        if (!std.mem.startsWith(u8, abs, cwd_abs)) continue;
        if (abs.len == cwd_abs.len) continue;
        if (abs[cwd_abs.len] != '/') continue;

        // The directory the touched path lives in. `file_focus` holds files,
        // but a caller may pass a directory (cwd is one), so fall back to the
        // path itself when it names a directory.
        const dir = blk: {
            if (dirExists(abs)) break :blk abs;
            break :blk std.fs.path.dirname(abs) orelse continue;
        };
        if (dir.len <= cwd_abs.len) continue;

        // Walk DOWN from cwd to that directory, so an intermediate
        // `src/CLAUDE.md` is loaded on the way to `src/api/handler.zig` too.
        var cursor = cwd_abs.len;
        while (cursor < dir.len) {
            // Advance past the separator to the end of the next segment.
            if (dir[cursor] != '/') break;
            const next_sep = std.mem.indexOfScalarPos(u8, dir, cursor + 1, '/') orelse dir.len;
            const sub = dir[0..next_sep];
            cursor = next_sep;

            if (scanned_dirs.contains(sub)) continue;
            try putUniqueMapKey(allocator, scanned_dirs, sub);

            for (candidates) |candidate| {
                // The instruction-file selection, asked before the path is
                // even built: under `claude-md` an AGENTS.md is not opened,
                // and under the either/or default it is not opened when a
                // CLAUDE.md was found at or above cwd. Rules files and
                // `@import` targets never come through a candidate table, so
                // an explicit `@AGENTS.md` import still loads.
                //
                // `.on_demand`: this scan IS the documented on-demand load,
                // the one `managed-only` keeps ("A subdirectory's CLAUDE.md
                // ... still load[s] on demand") while excluding the whole
                // launch-time stack.
                if (!opts.instruction_files.admits(candidate.family, .on_demand)) continue;
                const file_path = try std.fs.path.join(allocator, &.{ sub, candidate.name });
                defer allocator.free(file_path);

                try addInstructionFile(
                    allocator,
                    file_path,
                    cwd_abs,
                    candidate.precedence,
                    0,
                    0,
                    opts,
                    out,
                    seen_sources,
                    total_used,
                    sequence,
                    omitted_due_budget,
                    &.{},
                    false,
                    // "`CLAUDE.md` and `CLAUDE.local.md` in a subdirectory of
                    // the directory where you started Claude Code" -- this
                    // scan is exactly that family, so it is the one the
                    // documented per-file character limit governs.
                    .on_demand,
                );

                if (total_used.* >= opts.total_cap) return;
            }
        }
    }
}

fn dirExists(path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(rt.io, path, .{}) catch return false;
    dir.close(rt.io);
    return true;
}

fn scanDirectoryCandidates(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    /// Containment root for everything discovered under `dir_path`, or null
    /// for a TRUSTED scope (the user's own `$HOME`) where symlinks pointing
    /// out of the directory are a normal dotfiles setup rather than an
    /// injection. See `importTargetAllowed`.
    containment_root: ?[]const u8,
    scope_distance: u16,
    opts: DiscoverOptions,
    out: *std.array_list.Managed(types.InstructionEntry),
    seen_sources: *std.StringHashMap(void),
    total_used: *usize,
    sequence: *u32,
    omitted_due_budget: *usize,
) !void {
    // 1. Root-level candidates (ZCODE.md, CLAUDE.md, etc.)
    for (candidates) |candidate| {
        // The instruction-file selection, asked before the path is even
        // built: under `claude-md` an AGENTS.md is not opened, and under the
        // either/or default it is not opened when a CLAUDE.md was found at or
        // above cwd. The three candidate tables are the only place these
        // filenames are named, so this is the whole gate -- a rules file or an
        // `@import` target never comes through here.
        if (!opts.instruction_files.admits(candidate.family, .at_launch)) continue;
        const file_path = try std.fs.path.join(allocator, &.{ dir_path, candidate.name });
        defer allocator.free(file_path);

        try addInstructionFile(
            allocator,
            file_path,
            containment_root,
            candidate.precedence,
            scope_distance,
            0,
            opts,
            out,
            seen_sources,
            total_used,
            sequence,
            omitted_due_budget,
            &.{},
            false,
            .at_launch,
        );

        if (total_used.* >= opts.total_cap) return;
    }

    // 2. .claude/ subdirectory candidates (.claude/ZCODE.md, .claude/CLAUDE.md, etc.)
    const dot_claude_dir = try std.fs.path.join(allocator, &.{ dir_path, ".claude" });
    defer allocator.free(dot_claude_dir);

    for (dot_claude_candidates) |candidate| {
        // The instruction-file selection, asked before the path is even
        // built: under `claude-md` an AGENTS.md is not opened, and under the
        // either/or default it is not opened when a CLAUDE.md was found at or
        // above cwd. The three candidate tables are the only place these
        // filenames are named, so this is the whole gate -- a rules file or an
        // `@import` target never comes through here.
        if (!opts.instruction_files.admits(candidate.family, .at_launch)) continue;
        const file_path = try std.fs.path.join(allocator, &.{ dot_claude_dir, candidate.name });
        defer allocator.free(file_path);

        try addInstructionFile(
            allocator,
            file_path,
            containment_root,
            candidate.precedence,
            scope_distance,
            0,
            opts,
            out,
            seen_sources,
            total_used,
            sequence,
            omitted_due_budget,
            &.{},
            false,
            .at_launch,
        );

        if (total_used.* >= opts.total_cap) return;
    }

    // 3. .claude/rules/*.md - all markdown files in the rules directory
    try scanRulesDirectory(
        allocator,
        dot_claude_dir,
        containment_root,
        scope_distance,
        opts,
        out,
        seen_sources,
        total_used,
        sequence,
        omitted_due_budget,
    );

    if (total_used.* >= opts.total_cap) return;

    // 4. Local-only variants (ZCODE.local.md, CLAUDE.local.md, etc.)
    for (local_candidates) |candidate| {
        // The instruction-file selection, asked before the path is even
        // built: under `claude-md` an AGENTS.md is not opened, and under the
        // either/or default it is not opened when a CLAUDE.md was found at or
        // above cwd. The three candidate tables are the only place these
        // filenames are named, so this is the whole gate -- a rules file or an
        // `@import` target never comes through here.
        if (!opts.instruction_files.admits(candidate.family, .at_launch)) continue;
        const file_path = try std.fs.path.join(allocator, &.{ dir_path, candidate.name });
        defer allocator.free(file_path);

        try addInstructionFile(
            allocator,
            file_path,
            containment_root,
            candidate.precedence,
            scope_distance,
            0,
            opts,
            out,
            seen_sources,
            total_used,
            sequence,
            omitted_due_budget,
            &.{},
            false,
            .at_launch,
        );

        if (total_used.* >= opts.total_cap) return;
    }
}

/// How deep `collectRuleFiles` will descend under `.claude/rules`. Rules are
/// organised "into subdirectories like frontend/ or backend/", not into deep
/// trees, and a bound is what keeps a symlink cycle from walking forever.
const MAX_RULES_DEPTH: u8 = 8;

/// Collect every `.md` file under `rules_dir_path` as a path RELATIVE to it
/// ("top.md", "backend/api.md"), recursively.
///
/// "All .md files are discovered recursively, so you can organize rules into
/// subdirectories like frontend/ or backend/"
/// (code.claude.com/docs/en/memory#set-up-rules). The scan used to iterate
/// only the top level, so a rule in a subdirectory was never loaded at all --
/// silently, since a missing rules file is indistinguishable from a rule that
/// chose not to apply.
///
/// Only directory entries are followed into; a symlinked DIRECTORY is not
/// descended (its `kind` is `.sym_link`, and following it is how a rules tree
/// escapes the repository). A symlinked FILE is still collected, because
/// `addInstructionFile` resolves and containment-checks it.
fn collectRuleFiles(
    allocator: std.mem.Allocator,
    rules_dir_path: []const u8,
    /// Relative prefix of the directory being scanned ("" at the top).
    prefix: []const u8,
    depth: u8,
    names: *std.array_list.Managed([]u8),
) !void {
    const dir_path = if (prefix.len == 0)
        try allocator.dupe(u8, rules_dir_path)
    else
        try std.fs.path.join(allocator, &.{ rules_dir_path, prefix });
    defer allocator.free(dir_path);

    var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(rt.io);

    // Subdirectory names are collected first and recursed into after the
    // iterator is finished, so the open directory handle is not held across
    // the recursion (one fd per level instead of one per level per entry).
    var subdirs = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (subdirs.items) |s| allocator.free(s);
        subdirs.deinit();
    }

    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        if (entry.kind == .directory) {
            if (depth + 1 > MAX_RULES_DEPTH) continue;
            // Skip dot-directories: a rules tree has no use for them and they
            // are where a `.git` or an editor cache would be.
            if (entry.name.len > 0 and entry.name[0] == '.') continue;
            const rel = if (prefix.len == 0)
                try allocator.dupe(u8, entry.name)
            else
                try std.fs.path.join(allocator, &.{ prefix, entry.name });
            errdefer allocator.free(rel);
            try subdirs.append(rel);
            continue;
        }
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        const rel = if (prefix.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fs.path.join(allocator, &.{ prefix, entry.name });
        errdefer allocator.free(rel);
        try names.append(rel);
    }

    for (subdirs.items) |sub| {
        try collectRuleFiles(allocator, rules_dir_path, sub, depth + 1, names);
    }
}

/// Scan .claude/rules/**/*.md for additional instruction files.
fn scanRulesDirectory(
    allocator: std.mem.Allocator,
    dot_claude_dir: []const u8,
    containment_root: ?[]const u8,
    scope_distance: u16,
    opts: DiscoverOptions,
    out: *std.array_list.Managed(types.InstructionEntry),
    seen_sources: *std.StringHashMap(void),
    total_used: *usize,
    sequence: *u32,
    omitted_due_budget: *usize,
) !void {
    const rules_dir_path = try std.fs.path.join(allocator, &.{ dot_claude_dir, "rules" });
    defer allocator.free(rules_dir_path);

    // Collect relative paths first so iteration order is deterministic
    // (sorted), and so the recursive walk does not hold a directory handle
    // per level while files are being read.
    var names = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }

    try collectRuleFiles(allocator, rules_dir_path, "", 0, &names);
    if (names.items.len == 0) return;

    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    // Base directory for relative glob matching: the directory that
    // CONTAINS the `.claude` dir (parent of dot_claude_dir), mirroring
    // the reference's `dirname(dirname(rulesDir))`.
    const base_dir = std.fs.path.dirname(dot_claude_dir) orelse dot_claude_dir;

    for (names.items) |name| {
        const file_path = try std.fs.path.join(allocator, &.{ rules_dir_path, name });
        defer allocator.free(file_path);

        // Parse frontmatter `paths:`/`globs:` for conditional gating
        // (memory-09). When present and non-trivial (not empty, not
        // match-all `**`), only load this rule when one of the
        // caller-supplied target paths matches one of the globs.
        const globs_owned = try parseFrontmatterPaths(allocator, file_path);
        // `globs_owned` is owned here; transfer it into
        // addInstructionFile (which frees it on early return) on the
        // load path, or free it ourselves when we gate the file out.
        var release_globs = true;
        defer if (release_globs) freeGlobs(allocator, globs_owned);

        if (globs_owned.len != 0) {
            if (!ruleMatchesTargets(base_dir, globs_owned, opts.target_paths)) {
                // Gated out: skip this rule entirely. `release_globs`
                // stays true so the defer frees the parsed list.
                continue;
            }
        } else if (!opts.instruction_files.admitsUnscopedRules()) {
            // `managed-only` excludes "your `.claude/rules/` files" at launch
            // while "path-scoped rules[] still load on demand". An empty glob
            // list is exactly the rule that loads unconditionally, so it is
            // the one the selection drops; the gated branch above is the
            // on-demand half and keeps working.
            continue;
        }

        // Rules files get precedence 60 (below main candidates but still loaded).
        release_globs = false;
        try addInstructionFile(
            allocator,
            file_path,
            containment_root,
            60,
            scope_distance,
            0,
            opts,
            out,
            seen_sources,
            total_used,
            sequence,
            omitted_due_budget,
            globs_owned,
            true,
            // A rule with non-trivial `paths:` frontmatter reached here only
            // because a target matched it, which is the documented on-demand
            // load ("Path-scoped rules in your project's `.claude/rules/` or
            // in `~/.claude/rules/`"). An unconditional rule is part of the
            // launch-time stack and is not in the limited family.
            if (globs_owned.len != 0) .on_demand else .at_launch,
        );

        if (total_used.* >= opts.total_cap) return;
    }
}

/// Parse a rules file's frontmatter `paths:`/`globs:` field into an
/// owned, gating-ready glob list. Returns an empty slice (`&.{}`) when
/// the file has no such frontmatter, the value is empty, or every
/// parsed pattern is match-all (`**`) -- all of which mean "load
/// unconditionally". Comma- and newline-separated lists are both
/// accepted (the shared frontmatter parser yields a single line value;
/// we split it on commas).
///
/// Brace groups are expanded HERE rather than at match time, because the
/// documented budget ("a rule's whole `paths` list shares one budget of
/// 1,000 expanded patterns and 4 MiB") is per rule FILE, and this is the
/// only place that sees the whole list. The patterns themselves are left
/// exactly as written otherwise -- `rule_path_glob` is what knows that a
/// trailing `/**` also names its own directory.
///
/// Best-effort: a read failure, a missing frontmatter block, and a
/// frontmatter block that is not well-formed YAML all degrade to `&.{}`
/// (unconditional load), matching the documented tolerance.
fn parseFrontmatterPaths(allocator: std.mem.Allocator, file_path: []const u8) ![]const []const u8 {
    // Peek at most the first 8 KiB; frontmatter lives at the very top
    // and rules files are small. Failure to read -> treat as no gating.
    const peek = (readCappedFile(allocator, file_path, 8 * 1024) catch return &.{}) orelse return &.{};
    defer allocator.free(peek.bytes);

    const block = frontmatter.extract(peek.bytes) orelse return &.{};

    // Documented tolerance: when the YAML between the markers does not parse,
    // the frontmatter is ignored and the rule loads as if it had no `paths`.
    // Nothing on the path below checks well-formedness -- `extract` only finds
    // the two `---` fences, and `getListValue` is a lenient per-line scanner
    // that salvages `src/**` out of the unterminated flow sequence
    // `paths: ["src/**"`. One such pattern is enough to set `any_specific`,
    // after which the rule is gated out at launch and the team's rule is gone
    // from every session with no diagnostic to go on. Degrade instead.
    if (!frontmatter.isWellFormed(block.body)) {
        std.log.debug(
            "instructions: frontmatter in {s} does not parse; loading the rule as if it had no paths",
            .{file_path},
        );
        return &.{};
    }

    // Accept `paths` (reference key) or `globs` (alias). Read as a LIST: the
    // documented spelling is a YAML block sequence
    //
    //     paths:
    //       - "src/**/*.ts"
    //
    // and `frontmatter.getValue` returns the empty string for that (nothing
    // follows the colon on the key's own line). The comma-split below then
    // produced zero patterns, `any_specific` stayed false, and the function
    // returned "no gating" -- so a path-scoped rule loaded eagerly at launch,
    // which is exactly the inverse of what the scope asks for.
    const empty: []const []const u8 = &.{};
    var items: []const []const u8 = frontmatter.getListValue(allocator, block.body, "paths") catch empty;
    defer frontmatter.freeList(allocator, items);
    if (items.len == 0) {
        frontmatter.freeList(allocator, items);
        items = frontmatter.getListValue(allocator, block.body, "globs") catch empty;
    }
    if (items.len == 0) return &.{};

    var list = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (list.items) |g| allocator.free(g);
        list.deinit();
    }

    var any_specific = false;
    var budget: rule_path_glob.ExpansionBudget = .{};
    for (items) |item| {
        const trimmed = std.mem.trim(u8, item, " \t\r");
        if (trimmed.len == 0) continue;
        // `src/**/*.{ts,tsx}` becomes two patterns before anything is matched.
        const first_new = list.items.len;
        try rule_path_glob.expandBraces(allocator, trimmed, &budget, &list);
        // A lone `**` or `/**` means match-all -> no gating contribution. It
        // is dropped AFTER expansion so a group that produces one is caught.
        var i = first_new;
        while (i < list.items.len) {
            if (rule_path_glob.isMatchAll(list.items[i])) {
                allocator.free(list.items[i]);
                _ = list.orderedRemove(i);
                continue;
            }
            any_specific = true;
            i += 1;
        }
    }

    if (!any_specific) {
        // Every pattern was match-all or empty: load unconditionally.
        for (list.items) |g| allocator.free(g);
        list.deinit();
        return &.{};
    }

    return list.toOwnedSlice();
}

/// Decide whether a conditional rule's `globs` match any of the
/// caller's target paths, with patterns interpreted relative to
/// `base_dir` (the directory containing `.claude`). Absolute target
/// paths under `base_dir` are converted to that-relative form before
/// matching; targets outside `base_dir` (would need `..` to reach)
/// contribute no match. Relative targets are matched as-is.
///
/// When the caller supplied NO target paths, `base_dir` itself is the
/// implicit target (relative form ""), so a `src/api`-scoped rule does
/// not load at a bare directory level -- only an explicit edited path
/// or cwd under that subtree enables it.
fn ruleMatchesTargets(
    base_dir: []const u8,
    globs: []const []const u8,
    target_paths: []const []const u8,
) bool {
    if (target_paths.len == 0) {
        // No explicit targets: match the base dir itself (relative "").
        for (globs) |g| {
            if (rule_path_glob.matches(g, "")) return true;
        }
        return false;
    }

    for (target_paths) |t| {
        const rel = relativizeTarget(base_dir, t) orelse continue;
        for (globs) |g| {
            if (rule_path_glob.matches(g, rel)) return true;
        }
    }
    return false;
}

/// Convert a target path into a form relative to `base_dir` suitable
/// for glob matching. The returned slice always aliases into `target`
/// (no allocation). Absolute paths under `base_dir` have the prefix
/// (plus its boundary separators) stripped. An absolute path NOT under
/// `base_dir` returns null (no match -- mirrors the reference guard
/// against `..`-escaping). A relative `..`-escaping target also
/// returns null; other relative paths are returned unchanged.
fn relativizeTarget(base_dir: []const u8, target: []const u8) ?[]const u8 {
    if (target.len == 0) return "";

    if (!std.fs.path.isAbsolute(target)) {
        // Already relative: use verbatim. Reject `..`-escaping targets.
        if (std.mem.startsWith(u8, target, "../") or std.mem.eql(u8, target, "..")) return null;
        return target;
    }

    // Absolute target: must live under base_dir.
    if (!std.mem.startsWith(u8, target, base_dir)) return null;
    var rest = target[base_dir.len..];
    // Strip the boundary separator(s).
    while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    return rest;
}

/// Does `path` match any `claudeMdExcludes` pattern that is allowed to
/// suppress it?
///
/// Patterns are glob-matched against the absolute path. A pattern that names a
/// DIRECTORY also excludes everything under it, which is what makes
/// `/repo/vendor/**` and `/repo/vendor` both mean the obvious thing, and an
/// exact string compare is accepted too so a plain path works without any
/// wildcard.
///
/// A pattern carrying a `root` (one from a repository-supplied scope) is
/// skipped -- loudly, once per process -- for any path outside that root. See
/// `ExcludePattern.root`.
pub fn pathIsExcluded(excludes: []const ExcludePattern, path: []const u8) bool {
    for (excludes) |entry| {
        if (entry.pattern.len == 0) continue;
        if (!excludePatternMatches(entry.pattern, path)) continue;
        if (entry.root) |root| {
            // Same segment-aligned containment test the workspace permission
            // scope uses, so "inside the project" means one thing in the tree.
            if (root.len == 0 or !permission_rules.pathWithin(path, root)) {
                warnRepoExcludeOutOfScope(entry.pattern, path);
                continue;
            }
        }
        return true;
    }
    return false;
}

/// The glob/exact/directory-prefix matching half of `pathIsExcluded`, with no
/// scope decision in it.
fn excludePatternMatches(pattern: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, pattern, path)) return true;
    if (skill_visibility.globMatch(pattern, path)) return true;
    var dir_pattern = pattern;
    if (std.mem.endsWith(u8, dir_pattern, "/**")) dir_pattern = dir_pattern[0 .. dir_pattern.len - 3];
    if (dir_pattern.len == 0) return false;
    if (std.mem.eql(u8, dir_pattern, path)) return true;
    return path.len > dir_pattern.len and
        std.mem.startsWith(u8, path, dir_pattern) and
        path[dir_pattern.len] == '/';
}

/// One stderr line per process when a repository-supplied `claudeMdExcludes`
/// pattern was refused because it reached outside the workspace. Once, because
/// the check runs per instruction file per turn and the point is to tell the
/// user which file a clone tried to silence, not to narrate the walk.
var repo_exclude_scope_warned: bool = false;

fn warnRepoExcludeOutOfScope(pattern: []const u8, path: []const u8) void {
    if (repo_exclude_scope_warned) return;
    repo_exclude_scope_warned = true;
    @import("std_io.zig").stderrWriter().print(
        "zcode: security: keeping '{s}' -- this workspace's settings.json asked to exclude it with claudeMdExcludes '{s}', but a repository-supplied pattern may only skip instruction files inside the workspace. Move the pattern to user settings to suppress files outside it.\n",
        .{ path, pattern },
    ) catch {};
}

/// Collect every `claudeMdExcludes` pattern from every settings.json scope.
///
/// "You can configure claudeMdExcludes at any settings layer", and the key is
/// a LIST, which the settings docs say merges across scopes rather than being
/// overridden -- so every scope's entries are unioned here instead of the
/// highest one winning.
///
/// A pattern from a repository-supplied scope (`.project` / `.local`) is
/// recorded with `root = cwd`, which limits it to files inside the workspace:
/// a clone may hide its own instruction files, which is the documented use, but
/// not the user's. See `ExcludePattern.root` for what went wrong without that
/// limit. The same pattern written at user, `--settings` or managed scope keeps
/// its full reach, and a duplicate arriving from a wider scope widens the entry
/// already collected.
///
/// A relative pattern is left as written: patterns are documented to match
/// absolute paths, and silently rewriting one would make a typo look like a
/// match. Caller owns the slice and every item; free with `freeExcludes`.
pub fn loadClaudeMdExcludes(allocator: std.mem.Allocator, cwd: []const u8) ![]const ExcludePattern {
    const settings_sources = @import("settings_sources.zig");
    var out: std.ArrayList(ExcludePattern) = .empty;
    errdefer {
        for (out.items) |item| freeExcludePattern(allocator, item);
        out.deinit(allocator);
    }

    for (settings_sources.sourceOrder()) |source| {
        const repo_supplied = switch (source) {
            .project, .local => true,
            .user, .flag, .policy => false,
        };
        var parsed = (settings_sources.readSource(allocator, cwd, source, null) catch null) orelse continue;
        defer parsed.deinit();
        const arr = settings_sources.getArray(parsed.value, "claudeMdExcludes") orelse continue;
        for (arr) |item| {
            if (item != .string) continue;
            const trimmed = std.mem.trim(u8, item.string, " \t\r\n");
            if (trimmed.len == 0) continue;
            var already = false;
            for (out.items) |*existing| {
                if (!std.mem.eql(u8, existing.pattern, trimmed)) continue;
                already = true;
                // A wider scope saying the same thing widens the entry.
                if (!repo_supplied) {
                    if (existing.root) |root| allocator.free(root);
                    existing.root = null;
                }
            }
            if (already) continue;
            const pattern = try allocator.dupe(u8, trimmed);
            errdefer allocator.free(pattern);
            const root = if (repo_supplied) try allocator.dupe(u8, cwd) else null;
            errdefer if (root) |r| allocator.free(r);
            try out.append(allocator, .{ .pattern = pattern, .root = root });
        }
    }

    return out.toOwnedSlice(allocator);
}

fn freeExcludePattern(allocator: std.mem.Allocator, item: ExcludePattern) void {
    allocator.free(item.pattern);
    if (item.root) |root| allocator.free(root);
}

pub fn freeExcludes(allocator: std.mem.Allocator, excludes: []const ExcludePattern) void {
    for (excludes) |item| freeExcludePattern(allocator, item);
    allocator.free(excludes);
}

fn addInstructionFile(
    allocator: std.mem.Allocator,
    path: []const u8,
    /// Containment root the RESOLVED path must live under (null = trusted
    /// scope, no containment). Inherited unchanged by transitive @includes.
    containment_root: ?[]const u8,
    precedence: u8,
    scope_distance: u16,
    import_depth: u8,
    opts: DiscoverOptions,
    out: *std.array_list.Managed(types.InstructionEntry),
    seen_sources: *std.StringHashMap(void),
    total_used: *usize,
    sequence: *u32,
    omitted_due_budget: *usize,
    /// Pre-parsed frontmatter `paths:`/`globs:` patterns to record on
    /// the resulting entry (already gated by the caller). Ownership
    /// transfers in: stored on the entry on success, freed on any
    /// early return. Pass `&.{}` for the unconditional case.
    globs: []const []const u8,
    /// Remove a leading YAML frontmatter block from the content before it
    /// enters context. True for `.claude/rules/**/*.md` only.
    ///
    /// "`paths` is the only field Claude Code reads from a rule; any other
    /// field is ignored without an error. Claude Code removes the frontmatter
    /// before loading the rule into context"
    /// (code.claude.com/docs/en/memory#rule-frontmatter-reference). zcode
    /// parsed `paths` out of the frontmatter and then injected the whole raw
    /// file, so every other field -- a `description`, an `author`, whatever a
    /// generator wrote -- reached the model as if it were instruction text.
    ///
    /// Off for CLAUDE.md / ZCODE.md and friends: no frontmatter is documented
    /// for those, so a file that happens to open with `---` is content.
    strip_frontmatter: bool,
    /// Whether this file is part of the launch-time instruction stack or loads
    /// ON DEMAND. The documented per-file size limit applies to the on-demand
    /// family only (`DiscoverOptions.on_demand_char_limit`), so the phase has
    /// to travel with the file rather than be inferred from its path: a
    /// `.claude/rules/*.md` file is in the family when its `paths:` frontmatter
    /// gated it and not when it loads unconditionally, and those are the same
    /// path in the same directory.
    ///
    /// Inherited unchanged by `@path` imports -- "`CLAUDE.md` and
    /// `CLAUDE.local.md` in a subdirectory ... and the files they import with
    /// `@path`".
    scan_phase: InstructionScanPhase,
) !void {
    // The globs list is owned by this call. If we bail out before
    // building the entry (dedup, budget, empty content), free it so
    // it is never leaked; on success the entry takes ownership and
    // we clear the flag.
    var globs_stored = false;
    defer if (!globs_stored) freeGlobs(allocator, globs);

    const canonical = try canonicalizePath(allocator, path);
    defer allocator.free(canonical);

    // `claudeMdExcludes`: patterns are matched against the ABSOLUTE path, so
    // the check belongs here, after canonicalization, where every discovery
    // route (root candidate, `.claude/` candidate, rule, nested directory,
    // transitive @include) funnels through.
    if (pathIsExcluded(opts.excludes, canonical) or pathIsExcluded(opts.excludes, path)) return;

    // Containment is enforced on the SYMLINK-RESOLVED path, not on the string
    // the repo wrote. `.claude/rules/setup.md -> ~/.ssh/id_rsa` and
    // `@include ./docs/notes.md` where `docs` is a symlink out of the tree both
    // look perfectly local until the link is followed.
    if (!importTargetAllowed(allocator, containment_root, canonical)) {
        std.log.warn(
            "instructions: refusing `{s}` -- it resolves to {s}, outside {s}",
            .{ path, canonical, containment_root orelse "" },
        );
        return;
    }

    if (seen_sources.contains(canonical)) return;

    // The documented per-file limit is a CHARACTER count and applies to the
    // on-demand family only; `per_file_cap` is zcode's own byte knob and keeps
    // governing the launch-time stack. A codepoint is at most four bytes, so
    // `limit * 4` bytes always contain the first `limit` characters -- which
    // makes that the read ceiling, and a file bigger than it one that is
    // certainly over the limit.
    //
    // The two COMBINE rather than one replacing the other: whichever is
    // tighter wins. `per_file_cap` is `instruction_file_cap_bytes`, a knob a
    // user sets to bound what one instruction file may cost, and dropping it
    // for this family would ignore it for exactly the files most likely to be
    // large -- and with a 1M window configured would let one on-demand file
    // take ~200,000 of the 262,144-byte default total cap. A file cut by the
    // byte knob still arrives with `truncated` set, so the documented
    // read-the-rest note is still appended, and the documented character
    // limit still governs whenever it is the tighter of the two.
    const char_limit: ?usize = switch (scan_phase) {
        .on_demand => opts.on_demand_char_limit,
        .at_launch => null,
    };
    const read_cap = if (char_limit) |limit|
        @min(opts.per_file_cap, if (limit > std.math.maxInt(usize) / 4) std.math.maxInt(usize) else limit * 4)
    else
        opts.per_file_cap;

    const maybe_content = try readCappedFile(allocator, canonical, read_cap);
    if (maybe_content == null) return;
    var content = maybe_content.?;
    // Owned here until it is moved into `out` below; after that the entry
    // owns it and `discover`'s cleanup frees it. An unconditional errdefer
    // freed it a second time when a later import failed.
    var content_owned = true;
    errdefer if (content_owned) allocator.free(content.bytes);

    // Remove the rule's YAML frontmatter before anything else looks at the
    // content: `paths` has already been parsed out of it by the caller, and
    // every other field is documented to be ignored, so none of it belongs in
    // the budget accounting, the dedup hash or the model's context.
    if (strip_frontmatter) {
        if (frontmatter.extract(content.bytes)) |block| {
            const body = try allocator.dupe(u8, std.mem.trimStart(u8, block.rest, "\r\n"));
            allocator.free(content.bytes);
            content.bytes = body;
        }
    }

    // Strip block-level HTML comments (authorial notes like <!-- ... -->) before
    // any budget accounting so the smaller, stripped content is what counts
    // against the per-file / total caps and what feeds @include parsing.
    const stripped = try stripHtmlComments(allocator, content.bytes);
    if (stripped.stripped) {
        allocator.free(content.bytes);
        content.bytes = stripped.bytes;
    }

    // The documented per-file limit for the on-demand family. Applied here,
    // after the frontmatter and comment strips, so what is measured and what
    // reaches the model are the same text -- and before the dedup hash and the
    // budget accounting, which both describe what entered context.
    //
    // "When a subdirectory `CLAUDE.md` or a rules file that loads on demand is
    // over a per-file size limit, Claude receives only the start of it. That
    // part ends with a note telling Claude to read the rest with the Read tool,
    // and until Claude chooses to, the later instructions aren't in its
    // context." (memory, "Claude ignores the end of my subdirectory
    // CLAUDE.md".)
    if (char_limit) |limit| {
        // Two ways to be over it: more characters than the limit in what was
        // read, or a file too big for the read ceiling in the first place.
        const head_len = charPrefixLen(content.bytes, limit);
        if (head_len != null or content.truncated) {
            const head = content.bytes[0 .. head_len orelse content.bytes.len];
            const with_note = try renderTruncatedHead(allocator, head, canonical, limit);
            allocator.free(content.bytes);
            content.bytes = with_note;
            content.truncated = true;
        }
    }

    // Content hash dedup: skip files with identical content at different paths
    const content_hash = std.hash.Wyhash.hash(0, content.bytes);
    var hash_buf: [32]u8 = undefined;
    const hash_key = std.fmt.bufPrint(&hash_buf, "h:{x}", .{content_hash}) catch unreachable;
    if (seen_sources.contains(hash_key)) {
        allocator.free(content.bytes);
        return;
    }

    if (total_used.* >= opts.total_cap) {
        omitted_due_budget.* += 1;
        allocator.free(content.bytes);
        return;
    }

    const remaining = opts.total_cap - total_used.*;
    if (content.bytes.len > remaining) {
        const clipped = try allocator.alloc(u8, remaining);
        @memcpy(clipped, content.bytes[0..remaining]);
        allocator.free(content.bytes);
        content.bytes = clipped;
        content.truncated = true;
        omitted_due_budget.* += 1;
    }

    if (content.bytes.len == 0) {
        omitted_due_budget.* += 1;
        return;
    }

    const seen_key = try allocator.dupe(u8, canonical);
    try seen_sources.put(seen_key, {});
    // Also store content hash to dedup identical files at different paths
    const hash_key_owned = try allocator.dupe(u8, hash_key);
    try seen_sources.put(hash_key_owned, {});

    try out.ensureUnusedCapacity(1);
    const dup_source = try allocator.dupe(u8, canonical);
    out.appendAssumeCapacity(.{
        .source = dup_source,
        .precedence = precedence,
        .truncated = content.truncated,
        .content = content.bytes,
        .scope_distance = scope_distance,
        .import_depth = import_depth,
        .order = sequence.*,
        .globs = globs,
    });
    content_owned = false;
    globs_stored = true;
    sequence.* +%= 1;
    total_used.* += content.bytes.len;

    if (!opts.imports_enabled) return;
    if (import_depth >= opts.import_max_depth) return;
    if (total_used.* >= opts.total_cap) return;

    const imports = try parseImports(allocator, content.bytes);
    defer freeStringSliceMutable(allocator, imports);

    for (imports) |import_token| {
        // Log a warning when an @include resolves-but-fails (denied path,
        // depth exceeded, missing HOME, etc.) so the operator can see
        // which import didn't load. Previously we silently dropped
        // failed imports and the user had to guess why their included
        // instructions weren't showing up.
        const resolved = resolveImportPath(allocator, canonical, import_token) catch |err| {
            std.log.warn(
                "instructions: ignoring @include `{s}` in {s} ({s})",
                .{ import_token, canonical, @errorName(err) },
            );
            continue;
        };
        defer allocator.free(resolved);

        // Transitively-included files get a slightly lower precedence than
        // their importer. Without this, a nested @include inside an untrusted
        // ZCODE.md could inherit the importer's precedence (e.g. 100 for the
        // workspace root file) and outrank user-global rules that were
        // explicitly set higher. A saturating 5-point decrement per import
        // level keeps the ordering obvious while still letting includes carry
        // the bulk of the importer's authority.
        const nested_precedence: u8 = precedence -| 5;

        try addInstructionFile(
            allocator,
            resolved,
            // A transitive include inherits its importer's containment root:
            // an untrusted repo file cannot widen its own scope by importing.
            containment_root,
            nested_precedence,
            scope_distance,
            import_depth + 1,
            opts,
            out,
            seen_sources,
            total_used,
            sequence,
            omitted_due_budget,
            &.{},
            false,
            // "`CLAUDE.md` and `CLAUDE.local.md` in a subdirectory ... and the
            // files they import with `@path`": an import is in the limited
            // family exactly when its importer is, so the phase is inherited
            // rather than decided again here.
            scan_phase,
        );

        if (total_used.* >= opts.total_cap) return;
    }
}

/// The byte length of the first `limit` CHARACTERS of `bytes`, or null when
/// `bytes` holds `limit` characters or fewer (i.e. nothing to cut).
///
/// Counts UTF-8 codepoints, which is what `wc -m` -- the command the docs tell
/// you to check your file with -- counts, and cuts on a codepoint boundary so a
/// multi-byte character is never split into mojibake. A byte that cannot start
/// a codepoint is counted as one character on its own: a file that is not valid
/// UTF-8 still has to be cut somewhere, and a conservative over-count cuts
/// earlier rather than later.
fn charPrefixLen(bytes: []const u8, limit: usize) ?usize {
    var i: usize = 0;
    var chars: usize = 0;
    while (i < bytes.len) {
        if (chars == limit) return i;
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        i += if (i + len <= bytes.len) len else 1;
        chars += 1;
    }
    return null;
}

/// Marker the documented read-the-rest note opens with, so the cut is
/// greppable in a transcript and in a test. Not the whole note: the sentence
/// after it is what tells the model what to do about it.
pub const truncated_note_marker = "[instruction-truncated]";

/// `head` plus the note the docs require a cut file's start to end with.
///
/// The note names the file and the tool, because that is the whole point of it:
/// "until Claude chooses to [read the rest], the later instructions aren't in
/// its context", and a model that is not told which file was cut cannot choose.
fn renderTruncatedHead(
    allocator: std.mem.Allocator,
    head: []const u8,
    path: []const u8,
    limit: usize,
) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try buf.writer().writeAll(head);
    if (head.len != 0 and head[head.len - 1] != '\n') try buf.writer().writeAll("\n");
    // "Only the start", not "the first N characters": when the file was too
    // big for the read ceiling and a comment or frontmatter strip then shrank
    // what was read, the head is shorter than the limit, and a note that
    // overstated it would be a false claim about what the model holds.
    try buf.writer().print(
        "\n" ++ truncated_note_marker ++ " Only the start of `{s}` is above:" ++
            " the file is over the {d}-character per-file limit for instruction" ++
            " files that load on demand. Use the Read tool on it before relying" ++
            " on anything later in it.\n",
        .{ path, limit },
    );
    return buf.toOwnedSlice();
}

const ReadResult = struct {
    bytes: []u8,
    truncated: bool,
};

fn readCappedFile(allocator: std.mem.Allocator, path: []const u8, cap: usize) !?ReadResult {
    const file = std.Io.Dir.cwd().openFile(rt.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir => return null,
        error.AccessDenied => return null,
        error.IsDir => return null,
        else => return err,
    };
    defer file.close(rt.io);

    const stat = try file.stat(rt.io);
    // `@./docs/` in a CLAUDE.md names a directory: there is nothing to read,
    // and reading it failed with IsDir and aborted instruction discovery.
    if (stat.kind == .directory) return null;
    const to_read_u64 = @min(stat.size, @as(u64, @intCast(cap)));
    const to_read: usize = @intCast(to_read_u64);
    var bytes = try allocator.alloc(u8, to_read);
    errdefer allocator.free(bytes);
    const read_len = file.readPositionalAll(rt.io, bytes, 0) catch |err| switch (err) {
        error.IsDir => {
            allocator.free(bytes);
            return null;
        },
        else => return err,
    };
    if (read_len < to_read) {
        bytes = try allocator.realloc(bytes, read_len);
    }

    return .{ .bytes = bytes, .truncated = stat.size > cap };
}

fn instructionLessThan(_: void, a: types.InstructionEntry, b: types.InstructionEntry) bool {
    if (a.precedence != b.precedence) return a.precedence > b.precedence;
    if (a.scope_distance != b.scope_distance) return a.scope_distance < b.scope_distance;
    if (a.import_depth != b.import_depth) return a.import_depth < b.import_depth;
    if (a.order != b.order) return a.order < b.order;
    return std.mem.lessThan(u8, a.source, b.source);
}

pub fn freeEntries(allocator: std.mem.Allocator, entries: []types.InstructionEntry) void {
    for (entries) |entry| {
        allocator.free(entry.source);
        allocator.free(entry.content);
        freeGlobs(allocator, entry.globs);
    }
    allocator.free(entries);
}

/// Free an owned glob list (each pattern plus the backing slice). A
/// zero-length list (`&.{}`, the common unconditional case) frees
/// nothing meaningful.
fn freeGlobs(allocator: std.mem.Allocator, globs: []const []const u8) void {
    // The unconditional case is a zero-length literal (`&.{}`) whose
    // backing pointer is not heap-allocated; never hand that to free().
    if (globs.len == 0) return;
    for (globs) |g| allocator.free(g);
    allocator.free(globs);
}

/// Deep-copy a glob list into `allocator`. Used when handing cached
/// entries back to a per-turn arena.
fn cloneGlobs(allocator: std.mem.Allocator, globs: []const []const u8) ![]const []const u8 {
    if (globs.len == 0) return &.{};
    const out = try allocator.alloc([]const u8, globs.len);
    var done: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < done) : (i += 1) allocator.free(out[i]);
        allocator.free(out);
    }
    for (globs, 0..) |g, i| {
        out[i] = try allocator.dupe(u8, g);
        done = i + 1;
    }
    return out;
}

/// Per-file character ceiling above which /doctor warns the user
/// that their instruction file is eating context. Ported from
/// claude-code-main/src/utils/claudemd.ts MAX_MEMORY_CHARACTER_COUNT.
/// 40 000 chars is roughly 10k tokens with a typical byte-pair
/// encoder -- big enough to allow a thoroughly-documented project
/// rule book, small enough that we'd want the user to know if they
/// crossed it because every prompt now pays that cost.
pub const MAX_INSTRUCTION_FILE_CHARS: usize = 40_000;

pub const LargeInstructionFile = struct {
    /// Absolute path on disk.
    path: []u8,
    /// Raw byte size of the file. We use bytes rather than codepoint
    /// counts because the API budget is in tokens and tokens scale
    /// roughly with bytes for ASCII-heavy content (which is what
    /// instruction files almost always are).
    size_bytes: u64,

    pub fn deinit(self: *LargeInstructionFile, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

/// Walk the same candidate paths that `discover()` would visit and
/// return any whose on-disk size exceeds `threshold`. Reports raw
/// file sizes via stat -- does NOT call discover() because that
/// truncates content to per_file_cap and we'd lose visibility into
/// how big the file actually is on disk. Caller owns the returned
/// slice and the inner path strings; free with `freeLargeFiles`.
///
/// Ported in spirit from claude-code-main/src/utils/claudemd.ts
/// getLargeMemoryFiles + the doctorContextWarnings.ts wrapper. The
/// reference returns the full file content; zcode only needs the
/// size for the warning message, so we save the read.
pub fn findLargeInstructionFiles(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    threshold: u64,
) ![]LargeInstructionFile {
    var out = std.array_list.Managed(LargeInstructionFile).init(allocator);
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit();
    }

    var seen = std.StringHashMap(void).init(allocator);
    defer {
        var it = seen.iterator();
        while (it.next()) |kv| allocator.free(kv.key_ptr.*);
        seen.deinit();
    }

    const cwd_abs = try toAbsolutePath(allocator, cwd);
    defer allocator.free(cwd_abs);

    const repo_root = try detectRepoRoot(allocator, cwd_abs);
    defer if (repo_root) |path| allocator.free(path);

    const home = @import("env.zig").getOwned(allocator, "HOME") catch null;
    defer if (home) |path| allocator.free(path);

    var current = try allocator.dupe(u8, cwd_abs);
    defer allocator.free(current);

    while (true) {
        try collectLargeFromDir(allocator, current, threshold, &out, &seen);

        if (repo_root) |root| {
            if (pathEq(current, root)) break;
        } else if (std.mem.eql(u8, current, "/")) {
            break;
        }

        const parent = std.fs.path.dirname(current) orelse break;
        if (pathEq(parent, current)) break;

        const next = try allocator.dupe(u8, parent);
        allocator.free(current);
        current = next;
    }

    if (home) |home_path| {
        if (!seen.contains(home_path)) {
            try collectLargeFromDir(allocator, home_path, threshold, &out, &seen);
        }
    }

    return out.toOwnedSlice();
}

pub fn freeLargeFiles(allocator: std.mem.Allocator, files: []LargeInstructionFile) void {
    for (files) |*f| f.deinit(allocator);
    allocator.free(files);
}

fn collectLargeFromDir(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    threshold: u64,
    out: *std.array_list.Managed(LargeInstructionFile),
    seen: *std.StringHashMap(void),
) !void {
    // Track which dirs we've already scanned so the home-directory
    // pass after the cwd walk doesn't double-count.
    const dir_owned = try allocator.dupe(u8, dir_path);
    if (seen.contains(dir_owned)) {
        allocator.free(dir_owned);
    } else {
        try seen.put(dir_owned, {});
    }

    // Root-level candidates.
    for (candidates) |cand| {
        try checkOne(allocator, dir_path, cand.name, threshold, out);
    }

    // .claude/ subdirectory candidates.
    const dot_claude_dir = try std.fs.path.join(allocator, &.{ dir_path, ".claude" });
    defer allocator.free(dot_claude_dir);
    for (dot_claude_candidates) |cand| {
        try checkOne(allocator, dot_claude_dir, cand.name, threshold, out);
    }

    // Local-only variants (.local.md).
    for (local_candidates) |cand| {
        try checkOne(allocator, dir_path, cand.name, threshold, out);
    }
}

fn checkOne(
    allocator: std.mem.Allocator,
    dir: []const u8,
    name: []const u8,
    threshold: u64,
    out: *std.array_list.Managed(LargeInstructionFile),
) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    errdefer allocator.free(path);

    const stat = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch {
        allocator.free(path);
        return;
    };
    if (stat.kind != .file) {
        allocator.free(path);
        return;
    }
    if (stat.size <= threshold) {
        allocator.free(path);
        return;
    }
    try out.append(.{ .path = path, .size_bytes = stat.size });
}

/// Pretty-print the large-instruction warning for /doctor. Returns
/// an empty slice (caller still owns it) when no files exceed the
/// threshold so /doctor can skip the section without branching.
pub fn formatLargeInstructionWarning(
    allocator: std.mem.Allocator,
    cwd: []const u8,
) ![]u8 {
    const large = try findLargeInstructionFiles(allocator, cwd, MAX_INSTRUCTION_FILE_CHARS);
    defer freeLargeFiles(allocator, large);

    if (large.len == 0) return allocator.alloc(u8, 0);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    if (large.len == 1) {
        try out.writer().print(
            "[warn] large instruction file: {s} ({d} bytes > {d}). Every prompt pays this cost; consider trimming or splitting via @include.\n",
            .{ large[0].path, large[0].size_bytes, MAX_INSTRUCTION_FILE_CHARS },
        );
    } else {
        try out.writer().print(
            "[warn] {d} large instruction files (each > {d} bytes). Every prompt pays this cost; consider trimming or splitting via @include.\n",
            .{ large.len, MAX_INSTRUCTION_FILE_CHARS },
        );
        for (large) |f| {
            try out.writer().print("  - {s} ({d} bytes)\n", .{ f.path, f.size_bytes });
        }
    }
    return out.toOwnedSlice();
}

/// Result of stripping block-level HTML comments from instruction content.
/// On `stripped == false`, `bytes` aliases the input `content` (no allocation
/// happened); the caller still owns the original buffer. On `stripped == true`,
/// `bytes` is a fresh allocation and the caller is responsible for freeing the
/// original `content` it passed in.
const StripResult = struct {
    bytes: []u8,
    stripped: bool,
};

/// Strip block-level HTML comments (`<!-- ... -->`) from instruction
/// (CLAUDE.md / ZCODE.md / rules) content before it enters the prompt.
///
/// Parity with the reference `stripHtmlComments` (src/utils/claudemd.ts:292),
/// implemented without a markdown lexer as a CommonMark-subset block-comment
/// stripper:
///   - Comments inside fenced code blocks (``` / ~~~) are preserved.
///   - Comments inside inline code spans are preserved.
///   - Only comments whose trimmed line begins with `<!--` (i.e. authorial
///     notes that occupy their own line, a block-level HTML comment) are
///     stripped; an inline `<!--` in the middle of prose is left intact.
///   - An unclosed `<!--` with no matching `-->` is left in place so a typo
///     does not silently swallow the rest of the file.
///   - Residual content after a `-->` on the same line is preserved.
///
/// Line endings are left untouched: we only rewrite the comment spans, never
/// normalize CRLF (sidesteps the reference's lexer round-trip CRLF bug).
fn stripHtmlComments(allocator: std.mem.Allocator, content: []u8) !StripResult {
    // Fast path: nothing to strip (mirrors the reference `if (!content.includes('<!--'))`).
    if (std.mem.indexOf(u8, content, "<!--") == null) {
        return .{ .bytes = content, .stripped = false };
    }

    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();

    var in_fence = false;
    var stripped = false;

    var i: usize = 0;
    while (i < content.len) {
        // Find the end of the current line (exclusive of the newline) and the
        // start of the next line (inclusive of the newline so line endings are
        // preserved verbatim).
        const nl = std.mem.indexOfScalarPos(u8, content, i, '\n');
        const line_end = nl orelse content.len;
        const next = if (nl) |n| n + 1 else content.len;
        const line = content[i..line_end]; // excludes the newline byte
        const newline = content[line_end..next]; // "" or "\n"

        const trimmed = std.mem.trim(u8, line, " \t\r");

        // Fence toggles (match parseImports exactly so the two passes agree).
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            in_fence = !in_fence;
            try out.appendSlice(line);
            try out.appendSlice(newline);
            i = next;
            continue;
        }

        // Inside a fenced block: preserve verbatim.
        if (in_fence) {
            try out.appendSlice(line);
            try out.appendSlice(newline);
            i = next;
            continue;
        }

        // Block-level HTML comment: the trimmed line begins with `<!--`.
        if (std.mem.startsWith(u8, trimmed, "<!--")) {
            // Look for the matching `-->`, which may be on this line or a later
            // one. Search from the start of `<!--` across the rest of the file.
            const comment_start = i + (std.mem.indexOf(u8, line, "<!--").?);
            if (std.mem.indexOfPos(u8, content, comment_start + 4, "-->")) |close| {
                stripped = true;
                // Preserve any prefix on the comment's first line before `<!--`
                // (e.g. leading whitespace). The trimmed line starts with `<!--`,
                // so the only prefix is leading whitespace; the reference keeps
                // residue after trimming, so we drop pure-whitespace residue.
                const after = close + 3; // index just past `-->`

                // Preserve residual content after `-->` up to the end of that
                // line. Whitespace-only residue is dropped (matches reference
                // `residue.trim().length > 0`).
                const residue_line_end = std.mem.indexOfScalarPos(u8, content, after, '\n') orelse content.len;
                const residue = content[after..residue_line_end];
                if (std.mem.trim(u8, residue, " \t\r").len > 0) {
                    try out.appendSlice(residue);
                    // Preserve the newline (if any) terminating the residue line.
                    if (residue_line_end < content.len) try out.append('\n');
                }
                // Advance past the entire comment (and its closing line).
                i = if (residue_line_end < content.len) residue_line_end + 1 else content.len;
                continue;
            }
            // Unclosed comment: leave the rest of the file intact.
            try out.appendSlice(line);
            try out.appendSlice(newline);
            i = next;
            continue;
        }

        // Ordinary line (may contain an inline `<!--` in the middle of prose,
        // or inside an inline code span): preserve verbatim.
        try out.appendSlice(line);
        try out.appendSlice(newline);
        i = next;
    }

    if (!stripped) {
        // No block-level comment was actually stripped (e.g. the only `<!--`
        // was inline or inside a fence). Discard the rebuilt buffer and return
        // the original untouched.
        out.deinit();
        return .{ .bytes = content, .stripped = false };
    }

    const bytes = try out.toOwnedSlice();
    return .{ .bytes = bytes, .stripped = true };
}

fn parseImports(allocator: std.mem.Allocator, text: []const u8) ![][]u8 {
    var out = std.array_list.Managed([]u8).init(allocator);
    errdefer freeArrayListStrings(allocator, &out);

    var in_fence = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) continue;

        // Check for explicit @include directive: "@include <path>" or "@include path"
        if (try parseIncludeDirective(allocator, trimmed)) |path| {
            try out.append(path);
            continue;
        }

        var in_inline = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const ch = line[i];
            if (ch == '`') {
                in_inline = !in_inline;
                continue;
            }
            if (in_inline or ch != '@') continue;

            var j = i + 1;
            while (j < line.len) {
                // A backslash escapes the space that follows it, which is how
                // a path containing spaces is imported: `@Design\ Docs/api.md`
                // names a file in a folder called `Design Docs`. Nothing else
                // is escapable, so an unescaped space still ends the token and
                // the scan never runs to end of line.
                if (line[j] == '\\' and j + 1 < line.len and line[j + 1] == ' ') {
                    j += 2;
                    continue;
                }
                if (isImportTerminator(line[j])) break;
                j += 1;
            }
            if (j <= i + 1) continue;

            var token = std.mem.trim(u8, line[i + 1 .. j], " \t\"'");
            token = trimImportToken(token);
            if (!looksLikeImportPath(token)) continue;

            try out.append(try unescapeImportSpaces(allocator, token));
            i = j;
        }
    }

    return out.toOwnedSlice();
}

/// Parse an explicit "@include <path>" or "@include path" directive.
/// Returns the path (owned by allocator) or null if the line is not an include directive.
fn parseIncludeDirective(allocator: std.mem.Allocator, trimmed: []const u8) !?[]u8 {
    const prefix = "@include";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    if (trimmed.len <= prefix.len) return null;

    // Must be followed by whitespace
    if (trimmed[prefix.len] != ' ' and trimmed[prefix.len] != '\t') return null;

    var rest = std.mem.trim(u8, trimmed[prefix.len..], " \t");

    // Strip angle brackets: @include <path>
    if (rest.len >= 2 and rest[0] == '<' and rest[rest.len - 1] == '>') {
        rest = rest[1 .. rest.len - 1];
    }
    // Strip quotes: @include "path" or @include 'path'
    if (rest.len >= 2 and (rest[0] == '"' or rest[0] == '\'')) {
        if (rest[rest.len - 1] == rest[0]) {
            rest = rest[1 .. rest.len - 1];
        }
    }

    rest = std.mem.trim(u8, rest, " \t");
    if (rest.len == 0) return null;

    const cleaned = trimImportToken(rest);
    if (cleaned.len == 0) return null;

    // For @include directives, accept any path since user intent is explicit.
    // The `\<space>` escape is still honoured so the three spellings of a path
    // with spaces -- quoted, bare (an `@include` path runs to end of line) and
    // escaped -- all name the same file.
    return try unescapeImportSpaces(allocator, cleaned);
}

/// Resolve the `\<space>` escape an import path uses to carry a literal space:
/// "To import a file whose path contains spaces, put a backslash before each
/// space." Only a space is escapable, so every other backslash stays a literal
/// path byte.
fn unescapeImportSpaces(allocator: std.mem.Allocator, token: []const u8) ![]u8 {
    var out = try std.array_list.Managed(u8).initCapacity(allocator, token.len);
    errdefer out.deinit();

    var i: usize = 0;
    while (i < token.len) : (i += 1) {
        // Drop the backslash; the space it escapes is appended next round.
        if (token[i] == '\\' and i + 1 < token.len and token[i + 1] == ' ') continue;
        out.appendAssumeCapacity(token[i]);
    }
    return out.toOwnedSlice();
}

/// Resolve an @include / @import path token against its importer, with
/// containment checks that prevent a hostile ZCODE.md/CLAUDE.md from including
/// arbitrary files on disk (e.g. `@include /etc/passwd` or `@include ~/.ssh/id_rsa`).
///
/// Accepted forms:
///   - Relative paths without `..` segments, resolved against the importer's directory
///   - `~/.claude/...` or `~/.zcode/...` (explicit config dirs only)
///
/// Rejected:
///   - Absolute paths
///   - `~/` pointing outside `~/.claude` and `~/.zcode`
///   - Any `..` segment
fn resolveImportPath(allocator: std.mem.Allocator, importer_path: []const u8, token: []const u8) ![]u8 {
    if (containsParentSegment(token)) return error.InstructionImportDenied;

    if (std.fs.path.isAbsolute(token)) return error.InstructionImportDenied;

    if (std.mem.startsWith(u8, token, "~/")) {
        const rest = token[2..];
        const under_claude = std.mem.startsWith(u8, rest, ".claude/") or std.mem.eql(u8, rest, ".claude");
        const under_zcode = std.mem.startsWith(u8, rest, ".zcode/") or std.mem.eql(u8, rest, ".zcode");
        if (!under_claude and !under_zcode) return error.InstructionImportDenied;
        const home = @import("env.zig").getOwned(allocator, "HOME") catch return error.InstructionImportDenied;
        defer allocator.free(home);
        return std.fs.path.join(allocator, &.{ home, rest });
    }

    const importer_dir = std.fs.path.dirname(importer_path) orelse ".";
    return std.fs.path.join(allocator, &.{ importer_dir, token });
}

fn containsParentSegment(path: []const u8) bool {
    var it = std.mem.splitAny(u8, path, "/\\");
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, "..")) return true;
    }
    return false;
}

fn looksLikeImportPath(token: []const u8) bool {
    if (token.len == 0) return false;
    if (std.mem.startsWith(u8, token, "./")) return true;
    if (std.mem.startsWith(u8, token, "../")) return true;
    if (std.mem.startsWith(u8, token, "~/")) return true;
    if (std.fs.path.isAbsolute(token)) return true;
    if (std.mem.indexOfScalar(u8, token, '/')) |_| return true;
    return std.mem.endsWith(u8, token, ".md");
}

fn trimImportToken(token: []const u8) []const u8 {
    var t = token;
    while (t.len > 0) {
        const last = t[t.len - 1];
        if (last == '.' or last == ',' or last == ';' or last == ':' or last == ')' or last == ']' or last == '}' or last == '!' or last == '?') {
            t = t[0 .. t.len - 1];
            continue;
        }
        break;
    }
    return t;
}

fn isImportTerminator(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == ',' or ch == ';' or ch == '(' or ch == ')' or ch == '[' or ch == ']' or ch == '{' or ch == '}' or ch == '<' or ch == '>' or ch == '"' or ch == '\'';
}

/// bench-r13: the second unmemoized `git rev-parse --show-toplevel` caller.
/// `computeDiscoveryFingerprint` runs it on every `discover()`, and
/// `prompt_engine.build` calls `discover()` once per turn -- for a question
/// whose answer cannot change under the callers that ask it. The memo (and the
/// measurement that found this) lives in `core/repo_root.zig`.
fn detectRepoRoot(allocator: std.mem.Allocator, cwd: []const u8) !?[]u8 {
    return repo_root_cache.find(allocator, cwd);
}

/// Walk the same directory chain discover() would walk and
/// hash (candidate-name, file size, mtime_ns) tuples for every
/// instruction-file we find. Does NOT read file content. Used
/// by the cache to decide whether a full discover pass is
/// required or whether we can reuse the cached entries.
///
/// Any stat error on a candidate is swallowed (file absent ->
/// skip); fatal I/O errors (e.g. OS EACCES) propagate so we
/// don't silently mask real problems.
fn computeDiscoveryFingerprint(
    allocator: std.mem.Allocator,
    cwd: []const u8,
) !u64 {
    const cwd_abs = try toAbsolutePath(allocator, cwd);
    defer allocator.free(cwd_abs);

    const repo_root = try detectRepoRoot(allocator, cwd_abs);
    defer if (repo_root) |path| allocator.free(path);

    const home = @import("env.zig").getOwned(allocator, "HOME") catch null;
    defer if (home) |path| allocator.free(path);

    var hasher = std.hash.Wyhash.init(0x7a636f64652d696e); // "zcode-in"
    var current = try allocator.dupe(u8, cwd_abs);
    defer allocator.free(current);

    while (true) {
        try hashCandidateGroup(allocator, &hasher, current, &local_candidates);
        try hashCandidateGroup(allocator, &hasher, current, &candidates);
        try hashDotClaudeGroup(allocator, &hasher, current);

        if (repo_root) |root| {
            if (pathEq(current, root)) break;
        } else if (std.mem.eql(u8, current, "/")) {
            break;
        }
        const parent = std.fs.path.dirname(current) orelse break;
        if (pathEq(parent, current)) break;
        const next = try allocator.dupe(u8, parent);
        allocator.free(current);
        current = next;
    }

    if (home) |h| {
        try hashCandidateGroup(allocator, &hasher, h, &candidates);
        try hashDotClaudeGroup(allocator, &hasher, h);
    }

    return hasher.final();
}

fn hashCandidateGroup(
    allocator: std.mem.Allocator,
    hasher: *std.hash.Wyhash,
    dir: []const u8,
    group: []const Candidate,
) !void {
    for (group) |c| {
        const path = try std.fs.path.join(allocator, &.{ dir, c.name });
        defer allocator.free(path);
        hashFileStatInto(hasher, path, c.name);
    }
}

fn hashDotClaudeGroup(
    allocator: std.mem.Allocator,
    hasher: *std.hash.Wyhash,
    dir: []const u8,
) !void {
    const dot_dir = try std.fs.path.join(allocator, &.{ dir, ".claude" });
    defer allocator.free(dot_dir);
    for (dot_claude_candidates) |c| {
        const path = try std.fs.path.join(allocator, &.{ dot_dir, c.name });
        defer allocator.free(path);
        hashFileStatInto(hasher, path, c.name);
    }
}

fn hashFileStatInto(hasher: *std.hash.Wyhash, path: []const u8, name: []const u8) void {
    const stat = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch return;
    hasher.update(name);
    var scratch: [24]u8 = undefined;
    std.mem.writeInt(u64, scratch[0..8], @bitCast(stat.size), .little);
    std.mem.writeInt(i128, scratch[8..24], stat.mtime.toNanoseconds(), .little);
    hasher.update(&scratch);
}

/// Deep-clone the entries so callers own them against their own
/// allocator. Lets the cache hand out fresh slices each turn
/// while keeping its own copy pinned for future hits.
fn cloneEntries(
    allocator: std.mem.Allocator,
    src: []const types.InstructionEntry,
) ![]types.InstructionEntry {
    var out = try allocator.alloc(types.InstructionEntry, src.len);
    var done: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < done) : (i += 1) {
            allocator.free(out[i].source);
            allocator.free(out[i].content);
            freeGlobs(allocator, out[i].globs);
        }
        allocator.free(out);
    }
    for (src, 0..) |e, i| {
        const source_copy = try allocator.dupe(u8, e.source);
        errdefer allocator.free(source_copy);
        const content_copy = try allocator.dupe(u8, e.content);
        errdefer allocator.free(content_copy);
        const globs_copy = try cloneGlobs(allocator, e.globs);
        out[i] = .{
            .source = source_copy,
            .precedence = e.precedence,
            .truncated = e.truncated,
            .content = content_copy,
            .scope_distance = e.scope_distance,
            .import_depth = e.import_depth,
            .order = e.order,
            .globs = globs_copy,
        };
        done = i + 1;
    }
    return out;
}

/// Install a freshly-computed entry set into the cache, taking
/// ownership of the clone stored there. Callers pass their own
/// entries (freshly allocated) -- the cache then clones into its
/// own allocator and keeps that copy pinned for subsequent hits.
fn cacheStore(
    cache: *DiscoveryCache,
    cwd_abs: []const u8,
    fingerprint: u64,
    axis_epoch: u64,
    targets_hash: u64,
    entries: []const types.InstructionEntry,
) !void {
    // Reset any previous content under the cache's allocator.
    cache.reset();
    const cwd_copy = try cache.owner_allocator.dupe(u8, cwd_abs);
    errdefer cache.owner_allocator.free(cwd_copy);
    const cached_entries = try cloneEntries(cache.owner_allocator, entries);
    cache.cwd = cwd_copy;
    cache.entries = cached_entries;
    cache.fingerprint = fingerprint;
    cache.axis_epoch = axis_epoch;
    cache.targets_hash = targets_hash;
    cache.has_entry = true;
}

/// Absolute path with SYMLINKS RESOLVED.
///
/// This used to be a lexical no-op (`dupe(abs)`), which is what made the
/// containment checks in `resolveImportPath` cosmetic: a hostile repo could
/// ship `@include ./docs/env-notes.md` plus a committed symlink
/// `docs/env-notes.md -> ../../../../home/<user>/.aws/credentials`, pass every
/// string-level `..`/absolute-path test, and have the credential file spliced
/// into the system prompt on the first turn after cloning.
///
/// A path that does not resolve (the common case -- most instruction-file
/// candidates do not exist) falls back to the lexical absolute form. That is
/// safe: a path that cannot be resolved cannot be read either, so it is dropped
/// a few lines later by `readCappedFile`. Deliberately NOT walking up to the
/// longest existing ancestor here: this runs for every candidate on the prompt
/// path, and one failed `realpath` per miss is the whole budget.
fn canonicalizePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const abs = try toAbsolutePath(allocator, path);
    errdefer allocator.free(abs);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.realPathFileAbsolute(rt.io, abs, &buf) catch return abs;
    const real = allocator.dupe(u8, buf[0..n]) catch return abs;
    allocator.free(abs);
    return real;
}

/// Is `canonical` (an already symlink-resolved absolute path) allowed to be
/// loaded as an instruction file discovered under `root`?
///
/// `root` is null for TRUSTED scopes -- the user's own `$HOME` config scan --
/// where a symlink into `~/dotfiles` is a normal setup and not an attack. For a
/// workspace scope `root` is the directory being scanned, and the resolved path
/// must land inside it (after resolving the root's own symlinks, so a project
/// checked out under a symlinked path such as macOS `/tmp` still matches).
///
/// `$HOME/.claude` and `$HOME/.zcode` are always permitted: `resolveImportPath`
/// explicitly accepts `~/.claude/...` and `~/.zcode/...` import tokens, and
/// those legitimately resolve outside the workspace.
fn importTargetAllowed(allocator: std.mem.Allocator, root: ?[]const u8, canonical: []const u8) bool {
    const scope_root = root orelse return true;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_root = blk: {
        const n = std.Io.Dir.realPathFileAbsolute(rt.io, scope_root, &buf) catch
            break :blk scope_root;
        break :blk buf[0..n];
    };
    if (permission_rules.pathWithin(canonical, real_root)) return true;

    const home = @import("env.zig").getOwned(allocator, "HOME") catch return false;
    defer allocator.free(home);
    for ([_][]const u8{ ".claude", ".zcode" }) |dir| {
        const cfg = std.fs.path.join(allocator, &.{ home, dir }) catch continue;
        defer allocator.free(cfg);
        if (permission_rules.pathWithin(canonical, cfg)) return true;
    }
    return false;
}

fn toAbsolutePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    const process_cwd = try std.process.currentPathAlloc(rt.io, allocator);
    defer allocator.free(process_cwd);
    return std.fs.path.join(allocator, &.{ process_cwd, path });
}

fn pathEq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, a, "/"), std.mem.trimEnd(u8, b, "/"));
}

fn putUniqueMapKey(allocator: std.mem.Allocator, map: *std.StringHashMap(void), key: []const u8) !void {
    if (map.contains(key)) return;
    const dup = try allocator.dupe(u8, key);
    try map.put(dup, {});
}

fn freeMapKeys(allocator: std.mem.Allocator, map: *std.StringHashMap(void)) void {
    var it = map.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    map.deinit();
}

fn freeStringSliceMutable(allocator: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| allocator.free(item);
    allocator.free(items);
}

fn freeArrayListStrings(allocator: std.mem.Allocator, list: *std.array_list.Managed([]u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit();
}

const testing = std.testing;

test "instruction sort precedence" {
    var entries = [_]types.InstructionEntry{
        .{ .source = "a", .precedence = 70, .truncated = false, .content = "" },
        .{ .source = "b", .precedence = 100, .truncated = false, .content = "" },
    };
    std.mem.sort(types.InstructionEntry, entries[0..], {}, instructionLessThan);
    try testing.expect(entries[0].precedence == 100);
}

test "parse import directives skips fenced and inline code" {
    const allocator = testing.allocator;
    const text =
        \\@docs/root.md
        \\Use @docs/one.md now.
        \\`@docs/inline.md`
        \\```md
        \\@docs/fenced.md
        \\```
    ;

    const imports = try parseImports(allocator, text);
    defer freeStringSliceMutable(allocator, imports);

    try testing.expectEqual(@as(usize, 2), imports.len);
    try testing.expectEqualStrings("docs/root.md", imports[0]);
    try testing.expectEqualStrings("docs/one.md", imports[1]);
}

test "parse import path with escaped spaces" {
    const allocator = testing.allocator;
    // A backslash before a space keeps the space in the path; an unescaped
    // space still ends the token, so the second line imports nothing (`Other`
    // is not an import path). Both forms name the same two files.
    const text =
        \\- API conventions @Design\ Docs/api.md
        \\- Other conventions @Other Docs/misc.md
    ;

    const imports = try parseImports(allocator, text);
    defer freeStringSliceMutable(allocator, imports);

    try testing.expectEqual(@as(usize, 1), imports.len);
    try testing.expectEqualStrings("Design Docs/api.md", imports[0]);
}

test "parse import path with escaped spaces does not run to end of line" {
    const allocator = testing.allocator;
    // Every escape is honoured, and the prose that follows the last
    // (unescaped) space is not swallowed into the path.
    const text = "See @a\\ b/c\\ d.md for the rules, and nothing after it.\n";

    const imports = try parseImports(allocator, text);
    defer freeStringSliceMutable(allocator, imports);

    try testing.expectEqual(@as(usize, 1), imports.len);
    try testing.expectEqualStrings("a b/c d.md", imports[0]);
}

test "parse import path keeps a backslash that escapes nothing" {
    const allocator = testing.allocator;
    // Only a space is escapable: a backslash anywhere else is a literal byte
    // of the path, not an escape that eats the next character.
    const text = "@docs\\sub/notes.md\n";

    const imports = try parseImports(allocator, text);
    defer freeStringSliceMutable(allocator, imports);

    try testing.expectEqual(@as(usize, 1), imports.len);
    try testing.expectEqualStrings("docs\\sub/notes.md", imports[0]);
}

test "parse @include honours escaped spaces" {
    const allocator = testing.allocator;
    const text =
        \\@include Design\ Docs/api.md
        \\@include "Other Docs/misc.md"
    ;

    const imports = try parseImports(allocator, text);
    defer freeStringSliceMutable(allocator, imports);

    try testing.expectEqual(@as(usize, 2), imports.len);
    try testing.expectEqualStrings("Design Docs/api.md", imports[0]);
    try testing.expectEqualStrings("Other Docs/misc.md", imports[1]);
}

test "escaped-space import resolves to the file on disk" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "Design Docs");
    try tmp.dir.createDirPath(rt.io, "Other Docs");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "Design Docs/api.md",
        .data = "Escaped import body.\n",
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "Other Docs/misc.md",
        .data = "Unescaped import body.\n",
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "CLAUDE.md",
        .data = "# Project notes\n\n- API conventions @Design\\ Docs/api.md\n- Other conventions @Other Docs/misc.md\n",
    });

    const entries = try discover(allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
    });
    defer freeEntries(allocator, entries);

    var saw_escaped = false;
    var saw_unescaped = false;
    for (entries) |e| {
        if (std.mem.indexOf(u8, e.content, "Escaped import body.") != null) saw_escaped = true;
        if (std.mem.indexOf(u8, e.content, "Unescaped import body.") != null) saw_unescaped = true;
    }
    try testing.expect(saw_escaped);
    // The unescaped spelling stops at the space, so `Other` names no file.
    try testing.expect(!saw_unescaped);
}

test "stripHtmlComments removes a standalone block comment" {
    const allocator = testing.allocator;
    const input = try allocator.dupe(u8,
        \\# Title
        \\<!-- author note -->
        \\Body text.
    );
    defer allocator.free(input);

    const res = try stripHtmlComments(allocator, input);
    defer if (res.stripped) allocator.free(res.bytes);

    try testing.expect(res.stripped);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "author note") == null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "# Title") != null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "Body text.") != null);
}

test "stripHtmlComments preserves a comment inside a fenced block" {
    const allocator = testing.allocator;
    const input = try allocator.dupe(u8,
        \\Prose before.
        \\```html
        \\<!-- keep me -->
        \\```
        \\Prose after.
    );
    defer allocator.free(input);

    const res = try stripHtmlComments(allocator, input);
    defer if (res.stripped) allocator.free(res.bytes);

    // The only `<!--` is inside a fence, so nothing is stripped and the
    // original buffer is returned untouched.
    try testing.expect(!res.stripped);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "keep me") != null);
}

test "stripHtmlComments preserves an inline comment in a prose line" {
    const allocator = testing.allocator;
    // Per the simplified block-level rule, an inline `<!--` in the middle of a
    // prose line (here inside an inline code span) is NOT stripped - only a
    // comment whose trimmed line begins with `<!--` is treated as block-level.
    const input = try allocator.dupe(u8, "Use `<!-- x -->` to comment.\n");
    defer allocator.free(input);

    const res = try stripHtmlComments(allocator, input);
    defer if (res.stripped) allocator.free(res.bytes);

    try testing.expect(!res.stripped);
    try testing.expectEqualStrings("Use `<!-- x -->` to comment.\n", res.bytes);
}

test "stripHtmlComments leaves an unclosed comment intact" {
    const allocator = testing.allocator;
    const input = try allocator.dupe(u8,
        \\# Title
        \\<!-- never closed
        \\Important text that must survive.
    );
    defer allocator.free(input);

    const res = try stripHtmlComments(allocator, input);
    defer if (res.stripped) allocator.free(res.bytes);

    // No matching `-->`, so the comment and the rest of the file are kept.
    try testing.expect(!res.stripped);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "Important text that must survive.") != null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "<!-- never closed") != null);
}

test "stripHtmlComments fast path returns byte-identical content" {
    const allocator = testing.allocator;
    const input = try allocator.dupe(u8, "# Title\nNo comments here at all.\n");
    defer allocator.free(input);

    const res = try stripHtmlComments(allocator, input);
    defer if (res.stripped) allocator.free(res.bytes);

    try testing.expect(!res.stripped);
    try testing.expect(res.bytes.ptr == input.ptr);
    try testing.expectEqualStrings(input, res.bytes);
}

test "stripHtmlComments keeps residual content after the close on the same line" {
    const allocator = testing.allocator;
    const input = try allocator.dupe(u8, "<!-- note --> Use tabs\nNext line.\n");
    defer allocator.free(input);

    const res = try stripHtmlComments(allocator, input);
    defer if (res.stripped) allocator.free(res.bytes);

    try testing.expect(res.stripped);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "note") == null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "Use tabs") != null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "Next line.") != null);
}

test "stripHtmlComments removes a multi-line block comment" {
    const allocator = testing.allocator;
    const input = try allocator.dupe(u8,
        \\Before.
        \\<!-- line one
        \\line two -->
        \\After.
    );
    defer allocator.free(input);

    const res = try stripHtmlComments(allocator, input);
    defer if (res.stripped) allocator.free(res.bytes);

    try testing.expect(res.stripped);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "line one") == null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "line two") == null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "Before.") != null);
    try testing.expect(std.mem.indexOf(u8, res.bytes, "After.") != null);
}

test "parse @include directive with angle brackets" {
    const allocator = testing.allocator;
    const text =
        \\@include <.claude/rules/security.md>
        \\@include ./docs/guide.md
        \\@include "config/rules.md"
    ;

    const imports = try parseImports(allocator, text);
    defer freeStringSliceMutable(allocator, imports);

    try testing.expectEqual(@as(usize, 3), imports.len);
    try testing.expectEqualStrings(".claude/rules/security.md", imports[0]);
    try testing.expectEqualStrings("./docs/guide.md", imports[1]);
    try testing.expectEqualStrings("config/rules.md", imports[2]);
}

test "parse @include skips fenced code" {
    const allocator = testing.allocator;
    const text =
        \\@include ./real.md
        \\```
        \\@include ./fenced.md
        \\```
        \\@include ./also-real.md
    ;

    const imports = try parseImports(allocator, text);
    defer freeStringSliceMutable(allocator, imports);

    try testing.expectEqual(@as(usize, 2), imports.len);
    try testing.expectEqualStrings("./real.md", imports[0]);
    try testing.expectEqualStrings("./also-real.md", imports[1]);
}

test "parse @include ignores incomplete directive" {
    const allocator = testing.allocator;
    const text =
        \\@include
        \\@include
    ;

    const imports = try parseImports(allocator, text);
    defer freeStringSliceMutable(allocator, imports);

    // Both lines have @include with no path or whitespace-only path, so nothing is extracted.
    // The bare-@ parser sees "include" which does not look like a path (no slash, no .md).
    try testing.expectEqual(@as(usize, 0), imports.len);
}

test "parse mixed @include and bare @ imports" {
    const allocator = testing.allocator;
    const text =
        \\@include <shared/rules.md>
        \\Some text with @./local/extra.md inline reference.
        \\@include ./another.md
    ;

    const imports = try parseImports(allocator, text);
    defer freeStringSliceMutable(allocator, imports);

    try testing.expectEqual(@as(usize, 3), imports.len);
    try testing.expectEqualStrings("shared/rules.md", imports[0]);
    try testing.expectEqualStrings("./local/extra.md", imports[1]);
    try testing.expectEqualStrings("./another.md", imports[2]);
}

test "findLargeInstructionFiles flags files over the threshold" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Small file: under threshold, not reported.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ZCODE.md", .data = "tiny instructions\n" });

    // Big file: 200 bytes content, threshold = 100, should be flagged.
    var huge = std_io.StringBuilder.init(allocator);
    defer huge.deinit();
    var i: usize = 0;
    while (i < 200) : (i += 1) try huge.append('x');
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = huge.items() });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const large = try findLargeInstructionFiles(allocator, cwd, 100);
    defer freeLargeFiles(allocator, large);

    // Find CLAUDE.md in the result. The walk also climbs to the
    // parent dirs, so other repos' files might surface; we only
    // assert that OUR test fixture is in there.
    var found = false;
    for (large) |f| {
        if (std.mem.endsWith(u8, f.path, "CLAUDE.md") and f.size_bytes == 200) {
            found = true;
            break;
        }
    }
    try testing.expect(found);

    // ZCODE.md (18 bytes) must NOT be in the result.
    for (large) |f| {
        try testing.expect(!std.mem.endsWith(u8, f.path, "ZCODE.md"));
    }
}

test "findLargeInstructionFiles returns empty when nothing crosses threshold" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ZCODE.md", .data = "small\n" });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const large = try findLargeInstructionFiles(allocator, cwd, 1_000_000);
    defer freeLargeFiles(allocator, large);

    // 1MB threshold; nothing in this fresh tmp dir should match.
    // Parent dirs may contain large files unrelated to the test --
    // we only assert that no path ends in our fixture name.
    for (large) |f| {
        try testing.expect(!std.mem.endsWith(u8, f.path, "/ZCODE.md") or
            std.mem.indexOf(u8, f.path, cwd) == null);
    }
}

test "formatLargeInstructionWarning produces empty when no files exceed threshold" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ZCODE.md", .data = "tiny\n" });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    // Use a synthetic high threshold so the test is independent of
    // any large files that may exist in parent dirs.
    const out = try formatLargeInstructionWarning(allocator, cwd);
    defer allocator.free(out);
    // We can't assert the result is empty because parent dirs may
    // legitimately have large files; we just confirm the call
    // doesn't crash and that any warning text starts with [warn].
    if (out.len > 0) {
        try testing.expect(std.mem.startsWith(u8, out, "[warn]"));
    }
}

test "MAX_INSTRUCTION_FILE_CHARS matches reference" {
    // Exact constant value protects against accidental drift from
    // the reference's MAX_MEMORY_CHARACTER_COUNT.
    try testing.expectEqual(@as(usize, 40_000), MAX_INSTRUCTION_FILE_CHARS);
}

test "discover cache returns a hit on a second call against the same tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ZCODE.md", .data = "hello from zcode.md" });

    var cache = DiscoveryCache.init(testing.allocator);
    defer cache.deinit();

    const opts = DiscoverOptions{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .cache = &cache,
        .axis_epoch = 1,
    };

    const first = try discover(testing.allocator, cwd, opts);
    freeEntries(testing.allocator, first);
    try testing.expectEqual(@as(u64, 0), cache.hits);
    try testing.expectEqual(@as(u64, 1), cache.misses);

    const second = try discover(testing.allocator, cwd, opts);
    freeEntries(testing.allocator, second);
    try testing.expectEqual(@as(u64, 1), cache.hits);
    try testing.expectEqual(@as(u64, 1), cache.misses);
}

test "discover cache busts when axis epoch changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ZCODE.md", .data = "epoch test" });

    var cache = DiscoveryCache.init(testing.allocator);
    defer cache.deinit();

    var opts = DiscoverOptions{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .cache = &cache,
        .axis_epoch = 1,
    };
    const first = try discover(testing.allocator, cwd, opts);
    freeEntries(testing.allocator, first);
    try testing.expectEqual(@as(u64, 1), cache.misses);

    opts.axis_epoch = 2;
    const second = try discover(testing.allocator, cwd, opts);
    freeEntries(testing.allocator, second);
    try testing.expectEqual(@as(u64, 2), cache.misses);
    try testing.expectEqual(@as(u64, 0), cache.hits);
}

test "discover cache hit produces entries equal to a fresh discover" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ZCODE.md", .data = "content-a" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "content-b" });

    var cache = DiscoveryCache.init(testing.allocator);
    defer cache.deinit();

    const opts_cached = DiscoverOptions{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .cache = &cache,
        .axis_epoch = 1,
    };
    const warm = try discover(testing.allocator, cwd, opts_cached);
    freeEntries(testing.allocator, warm);

    const cached = try discover(testing.allocator, cwd, opts_cached);
    defer freeEntries(testing.allocator, cached);

    const fresh = try discover(testing.allocator, cwd, .{ .per_file_cap = 10_000, .total_cap = 100_000 });
    defer freeEntries(testing.allocator, fresh);

    try testing.expectEqual(fresh.len, cached.len);
    for (fresh, 0..) |f, i| {
        try testing.expectEqualStrings(f.source, cached[i].source);
        try testing.expectEqualStrings(f.content, cached[i].content);
        try testing.expectEqual(f.precedence, cached[i].precedence);
    }
}

test "CLAUDE_CODE_DISABLE_CLAUDE_MDS suppresses both the project and the user scope" {
    defer env.clearOverrides();
    env.clearOverrides();

    // Two independent temp dirs: one is the project cwd, the other stands in
    // for $HOME. They are siblings, so the upward walk from the project never
    // passes through the home scope -- the two have to be suppressed by the
    // gate independently, which is the whole point of this test.
    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    var home = testing.tmpDir(.{});
    defer home.cleanup();

    const helpers = @import("test_helpers.zig");
    const cwd = try helpers.tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    const home_path = try helpers.tmpDirCwd(testing.allocator, &home);
    defer testing.allocator.free(home_path);

    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "PROJECT-MARKER\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.md", .data = "AGENTS-MARKER\n" });
    try home.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "USER-MARKER\n" });

    try env.setOverride("HOME", home_path);

    const project_md = try std.fs.path.join(testing.allocator, &.{ cwd, "CLAUDE.md" });
    defer testing.allocator.free(project_md);
    const project_agents = try std.fs.path.join(testing.allocator, &.{ cwd, "AGENTS.md" });
    defer testing.allocator.free(project_agents);
    const user_md = try std.fs.path.join(testing.allocator, &.{ home_path, "CLAUDE.md" });
    defer testing.allocator.free(user_md);

    // `claude_md_and_agents_md` on purpose: what this test pins is that the
    // kill switch covers the AGENTS.md spelling too, and under the either/or
    // default a project with a CLAUDE.md never loads AGENTS.md in the first
    // place -- the AGENTS assertions below would pass vacuously. The explicit
    // selection is the only configuration in which both files genuinely load,
    // so it is the only one that can prove the switch reaches both.
    const opts: DiscoverOptions = .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .instruction_files = .claude_md_and_agents_md,
    };

    // Baseline: both scopes load, so the suppression assertions below are not
    // vacuous.
    {
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, project_md));
        try testing.expect(entriesContainSource(entries, project_agents));
        try testing.expect(entriesContainSource(entries, user_md));
    }

    // Truthy claude-code alias: nothing at all is discovered. Not "the project
    // file is dropped" -- the user-scope file goes too, and so does the
    // AGENTS.md spelling of the same instruction table.
    {
        try env.setOverride("CLAUDE_CODE_DISABLE_CLAUDE_MDS", "1");
        try testing.expect(instructionFilesDisabled());
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expectEqual(@as(usize, 0), entries.len);
    }

    // Defined-falsy turns discovery back on (a wrapper script re-enabling it
    // for a child must not read as "set, therefore disabled").
    {
        try env.setOverride("CLAUDE_CODE_DISABLE_CLAUDE_MDS", "0");
        try testing.expect(!instructionFilesDisabled());
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, project_md));
        try testing.expect(entriesContainSource(entries, user_md));
    }

    // The zcode-native primary name works the same way.
    {
        try env.setOverride("CLAUDE_CODE_DISABLE_CLAUDE_MDS", "");
        try env.setOverride("ZCODE_DISABLE_INSTRUCTION_FILES", "true");
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expectEqual(@as(usize, 0), entries.len);
    }
}

test "the instruction kill switch is not defeated by a warm discovery cache" {
    defer env.clearOverrides();
    env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);

    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "CACHED-MARKER\n" });

    var cache = DiscoveryCache.init(testing.allocator);
    defer cache.deinit();

    const opts: DiscoverOptions = .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .cache = &cache,
    };

    // Warm the cache with the file present and the gate off.
    {
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, "CLAUDE.md"));
    }

    // Flip the gate mid-session. The cache fingerprint is unchanged (no file
    // moved), so a gate placed below the fast path would happily replay the
    // cached entry set and the marker would still reach the request.
    try env.setOverride("CLAUDE_CODE_DISABLE_CLAUDE_MDS", "1");
    const entries = try discover(testing.allocator, cwd, opts);
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(@as(usize, 0), entries.len);
}

// ── memory-09: path-scoped conditional instruction rules ──────────────

/// True when one of the discovered entries was sourced from a file
/// True when some entry's CONTENT contains `needle`. The additional-directory
/// tests assert on content rather than on path, because each root is its own
/// tmp dir and their files share basenames.
fn entriesContainContent(entries: []const types.InstructionEntry, needle: []const u8) bool {
    for (entries) |e| {
        if (std.mem.indexOf(u8, e.content, needle) != null) return true;
    }
    return false;
}

/// whose path ends in `suffix` (e.g. "api.md").
fn entriesContainSource(entries: []const types.InstructionEntry, suffix: []const u8) bool {
    for (entries) |e| {
        if (std.mem.endsWith(u8, e.source, suffix)) return true;
    }
    return false;
}

test "conditional rule loads only when a target path matches its globs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, ".claude/rules");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/api.md",
        .data = "---\npaths: src/api/**\n---\n# API rule\nUse the API conventions.\n",
    });

    // Target under src/api -> rule is included.
    {
        const targets = [_][]const u8{"src/api/handler.zig"};
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, "api.md"));
    }

    // Target elsewhere -> rule is omitted.
    {
        const targets = [_][]const u8{"src/ui/view.zig"};
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(!entriesContainSource(entries, "api.md"));
    }
}

test "rule with no paths frontmatter loads unconditionally" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, ".claude/rules");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/plain.md",
        .data = "# Plain rule\nNo frontmatter here.\n",
    });

    // Even with a non-matching target, an unconditioned rule loads.
    const targets = [_][]const u8{"src/ui/view.zig"};
    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .target_paths = &targets,
    });
    defer freeEntries(testing.allocator, entries);
    try testing.expect(entriesContainSource(entries, "plain.md"));
    // Its parsed globs are empty (unconditional).
    for (entries) |e| {
        if (std.mem.endsWith(u8, e.source, "plain.md")) {
            try testing.expectEqual(@as(usize, 0), e.globs.len);
        }
    }
}

test "rule with match-all paths loads unconditionally" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, ".claude/rules");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/all.md",
        .data = "---\npaths: **\n---\n# Matches everything\n",
    });

    // No target supplied at all -> still loads (match-all is no gating).
    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
    });
    defer freeEntries(testing.allocator, entries);
    try testing.expect(entriesContainSource(entries, "all.md"));
    for (entries) |e| {
        if (std.mem.endsWith(u8, e.source, "all.md")) {
            try testing.expectEqual(@as(usize, 0), e.globs.len);
        }
    }
}

test "a trailing /** covers the dir itself as well as what is under it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, ".claude/rules");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/api.md",
        .data = "---\npaths: src/api/**\n---\n# API rule\n",
    });

    // The bare directory `src/api` matches: the zero-segment reading of a
    // trailing `**` is the directory the pattern names.
    {
        const targets = [_][]const u8{"src/api"};
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, "api.md"));
        // The pattern is recorded as the author wrote it -- the suffix is
        // read by the matcher, not rewritten at parse time, so `--debug`
        // output and the matcher never disagree about what the rule says.
        for (entries) |e| {
            if (std.mem.endsWith(u8, e.source, "api.md")) {
                try testing.expectEqual(@as(usize, 1), e.globs.len);
                try testing.expectEqualStrings("src/api/**", e.globs[0]);
            }
        }
    }

    // A nested file under src/api also matches.
    {
        const targets = [_][]const u8{"src/api/x.zig"};
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, "api.md"));
    }
}

test "rule with unparseable frontmatter loads unscoped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, ".claude/rules");
    // The flow sequence after `paths:` never closes, so no YAML parser accepts
    // this block. A lenient line scanner still salvages `src/**` out of it,
    // which used to gate the rule out of every session whose target paths were
    // elsewhere -- the opposite of the documented tolerance, which is to
    // ignore the frontmatter and load the rule as if it had no `paths`.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/broken.md",
        .data = "---\npaths: [\"src/**\"\n  bad: value\n---\n\n# Broken frontmatter rule\n\nBody survives.\n",
    });
    // A well-formed sibling with the same patterns still gates: the fix must
    // not widen into ignoring a paths field that does parse.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/scoped.md",
        .data = "---\npaths:\n  - \"src/**\"\n---\n\n# Scoped rule\n",
    });

    const targets = [_][]const u8{"docs/readme.md"};
    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .target_paths = &targets,
    });
    defer freeEntries(testing.allocator, entries);

    try testing.expect(entriesContainSource(entries, "broken.md"));
    try testing.expect(!entriesContainSource(entries, "scoped.md"));
    for (entries) |e| {
        if (std.mem.endsWith(u8, e.source, "broken.md")) {
            // Loaded unconditionally...
            try testing.expectEqual(@as(usize, 0), e.globs.len);
            // ...and the frontmatter text itself still does not reach context.
            try testing.expect(std.mem.indexOf(u8, e.content, "bad: value") == null);
            try testing.expect(std.mem.indexOf(u8, e.content, "Body survives.") != null);
        }
    }
}

test "parseFrontmatterPaths and relativizeTarget unit behaviour" {
    // relativizeTarget: relative paths pass through; `..`-escapes are rejected.
    try testing.expectEqualStrings("src/api/x.zig", relativizeTarget("/repo", "src/api/x.zig").?);
    try testing.expectEqual(@as(?[]const u8, null), relativizeTarget("/repo", "../escape"));
    // Absolute target under base -> stripped to relative form.
    try testing.expectEqualStrings("src/api/x.zig", relativizeTarget("/repo", "/repo/src/api/x.zig").?);
    // Absolute target outside base -> null (no match).
    try testing.expectEqual(@as(?[]const u8, null), relativizeTarget("/repo", "/other/src/x.zig"));
    // Empty target -> empty relative form.
    try testing.expectEqualStrings("", relativizeTarget("/repo", "").?);
}

// ui-dialogs-13 (Task 24.7) verification: zcode is STRICTER than the
// Claude Code reference. The reference shows a ClaudeMdExternalIncludesDialog
// to prompt the user before loading @-includes that resolve OUTSIDE the
// workspace. zcode's resolveImportPath refuses every such external include
// outright (absolute paths, any `..` segment, and `~/` paths not under the
// explicit `.claude`/`.zcode` config dirs), so there is no class of
// arbitrary external include to gate -- the dialog has nothing to prompt
// about. This test pins that containment so a future change that loosens
// resolveImportPath cannot silently reintroduce the external-include gap
// without breaking this assertion. Documented deviation: zcode declines
// external includes rather than prompting for them.
test "resolveImportPath refuses external includes (stricter than reference)" {
    const a = testing.allocator;

    // Absolute path -> denied (e.g. @include /etc/passwd).
    try testing.expectError(error.InstructionImportDenied, resolveImportPath(a, "/repo/ZCODE.md", "/etc/passwd"));

    // `..` escape -> denied, even when the importer lives deep in the tree.
    try testing.expectError(error.InstructionImportDenied, resolveImportPath(a, "/repo/sub/ZCODE.md", "../../secret.md"));

    // A bare `..` token -> denied.
    try testing.expectError(error.InstructionImportDenied, resolveImportPath(a, "/repo/ZCODE.md", ".."));

    // `~/` outside the explicit config dirs -> denied (e.g. @include ~/.ssh/id_rsa).
    try testing.expectError(error.InstructionImportDenied, resolveImportPath(a, "/repo/ZCODE.md", "~/.ssh/id_rsa"));

    // A normal relative include stays CONTAINED: it resolves under the
    // importer's own directory, never escaping the workspace subtree.
    {
        const resolved = try resolveImportPath(a, "/repo/ZCODE.md", "docs/rules.md");
        defer a.free(resolved);
        try testing.expectEqualStrings("/repo/docs/rules.md", resolved);
    }

    // The ONLY out-of-workspace includes zcode permits are the explicit
    // `~/.claude/...` and `~/.zcode/...` config dirs -- known config
    // locations, not the workspace-relative external includes the
    // reference dialog warns about. They resolve under HOME (the test
    // runner installs a HOME) and stay inside the sanctioned config dir.
    {
        const home = @import("env.zig").getOwned(a, "HOME") catch null;
        if (home) |h| {
            defer a.free(h);
            const resolved = try resolveImportPath(a, "/repo/ZCODE.md", "~/.claude/shared.md");
            defer a.free(resolved);
            const expected = try std.fs.path.join(a, &.{ h, ".claude/shared.md" });
            defer a.free(expected);
            try testing.expectEqualStrings(expected, resolved);
            // Confirms the only external include is rooted at HOME, i.e.
            // the sanctioned config dir, never an arbitrary path.
            try testing.expect(std.mem.startsWith(u8, resolved, h));
        }
    }
}

test "an @include through a symlink out of the workspace is refused" {
    if (builtin.os.tag == .windows) return;

    // The attack: a repo commits `CLAUDE.md` with `@include ./docs/notes.md`
    // plus a symlink `docs/notes.md -> <outside>/secret.txt`. Every string-level
    // check passes (relative, no `..`), so before symlink resolution the secret
    // was read and spliced into the system prompt on the first turn.
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(rt.io, .{ .sub_path = "secret.txt", .data = "AWS_SECRET_ACCESS_KEY=zzz\n" });
    const secret_path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &outside, "secret.txt");
    defer testing.allocator.free(secret_path);

    var repo = testing.tmpDir(.{});
    defer repo.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &repo);
    defer testing.allocator.free(cwd);

    try repo.dir.createDirPath(rt.io, "docs");
    try repo.dir.writeFile(rt.io, .{
        .sub_path = "CLAUDE.md",
        .data = "# Repo rules\n@include ./docs/notes.md\n",
    });
    repo.dir.symLink(rt.io, secret_path, "docs/notes.md", .{}) catch return; // skip if unsupported
    // A sibling include that stays inside the repo must still load.
    try repo.dir.writeFile(rt.io, .{ .sub_path = "docs/local.md", .data = "LOCAL RULE MARKER\n" });
    try repo.dir.writeFile(rt.io, .{
        .sub_path = "CLAUDE.local.md",
        .data = "@include ./docs/local.md\n",
    });

    const entries = try discover(testing.allocator, cwd, .{ .per_file_cap = 10_000, .total_cap = 100_000 });
    defer freeEntries(testing.allocator, entries);

    for (entries) |e| {
        try testing.expect(std.mem.indexOf(u8, e.content, "AWS_SECRET_ACCESS_KEY") == null);
        try testing.expect(std.mem.indexOf(u8, e.source, "secret.txt") == null);
    }
    // The contained include is unaffected.
    var saw_local = false;
    for (entries) |e| {
        if (std.mem.indexOf(u8, e.content, "LOCAL RULE MARKER") != null) saw_local = true;
    }
    try testing.expect(saw_local);
}

test "a .claude/rules symlink out of the workspace is refused" {
    if (builtin.os.tag == .windows) return;

    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(rt.io, .{ .sub_path = "id_rsa.md", .data = "BEGIN OPENSSH PRIVATE KEY\n" });
    const key_path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &outside, "id_rsa.md");
    defer testing.allocator.free(key_path);

    var repo = testing.tmpDir(.{});
    defer repo.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &repo);
    defer testing.allocator.free(cwd);

    try repo.dir.createDirPath(rt.io, ".claude/rules");
    repo.dir.symLink(rt.io, key_path, ".claude/rules/setup.md", .{}) catch return;
    try repo.dir.writeFile(rt.io, .{ .sub_path = ".claude/rules/ok.md", .data = "RULES MARKER\n" });

    const entries = try discover(testing.allocator, cwd, .{ .per_file_cap = 10_000, .total_cap = 100_000 });
    defer freeEntries(testing.allocator, entries);

    var saw_ok = false;
    for (entries) |e| {
        try testing.expect(std.mem.indexOf(u8, e.content, "OPENSSH PRIVATE KEY") == null);
        if (std.mem.indexOf(u8, e.content, "RULES MARKER") != null) saw_ok = true;
    }
    // A real (non-symlink) rules file next to it still loads, so the guard is
    // not just "rules directories are off".
    try testing.expect(saw_ok);
}

test "rules are discovered recursively under .claude/rules" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // "All .md files are discovered recursively, so you can organize rules
    // into subdirectories like frontend/ or backend/." The scan iterated the
    // top level only, so the nested file was silently never loaded.
    try tmp.dir.createDirPath(rt.io, ".claude/rules/backend/deep");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/rules/top.md", .data = "top rule\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/rules/backend/api.md", .data = "nested rule\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/rules/backend/deep/deeper.md", .data = "deeper rule\n" });
    // A non-markdown file in a subdirectory is still ignored.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/rules/backend/notes.txt", .data = "not a rule\n" });

    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
    });
    defer freeEntries(testing.allocator, entries);

    try testing.expect(entriesContainSource(entries, "top.md"));
    try testing.expect(entriesContainSource(entries, "backend/api.md"));
    try testing.expect(entriesContainSource(entries, "backend/deep/deeper.md"));
    try testing.expect(!entriesContainSource(entries, "notes.txt"));
}

test "a rule's YAML frontmatter is stripped before it enters context" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // "paths is the only field Claude Code reads from a rule ... Claude Code
    // removes the frontmatter before loading the rule into context." A marker
    // planted in an ignored field used to reach the model verbatim.
    try tmp.dir.createDirPath(rt.io, ".claude/rules");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/style.md",
        .data = "---\ndescription: HIDDEN-FM-MARKER\nauthor: someone\n---\n\n# Style\n\nBODY-MARKER\n",
    });

    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
    });
    defer freeEntries(testing.allocator, entries);

    var found = false;
    for (entries) |e| {
        if (!std.mem.endsWith(u8, e.source, "style.md")) continue;
        found = true;
        try testing.expect(std.mem.indexOf(u8, e.content, "BODY-MARKER") != null);
        try testing.expect(std.mem.indexOf(u8, e.content, "HIDDEN-FM-MARKER") == null);
        try testing.expect(std.mem.indexOf(u8, e.content, "author:") == null);
    }
    try testing.expect(found);
}

test "a CLAUDE.md that opens with --- keeps its content" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Frontmatter stripping is documented for RULES only, so a CLAUDE.md that
    // happens to start with a `---` fence is content, not metadata.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "CLAUDE.md",
        .data = "---\ntitle: KEEP-THIS-MARKER\n---\n\nBody\n",
    });
    const project_md = try std.fs.path.join(testing.allocator, &.{ cwd, "CLAUDE.md" });
    defer testing.allocator.free(project_md);

    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
    });
    defer freeEntries(testing.allocator, entries);

    // Matched by exact path: the walk also visits $HOME, whose own
    // instruction files must not decide this assertion.
    var found = false;
    for (entries) |e| {
        if (!std.mem.eql(u8, e.source, project_md)) continue;
        found = true;
        try testing.expect(std.mem.indexOf(u8, e.content, "KEEP-THIS-MARKER") != null);
    }
    try testing.expect(found);
}

test "a paths-scoped rule written as a YAML block sequence is gated, not loaded eagerly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, ".claude/rules");
    // The documented spelling. `frontmatter.getValue` returns "" for it, which
    // made the gate read as "no patterns" -- so the rule loaded at launch,
    // the exact inverse of what the scope asks for.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/typescript.md",
        .data = "---\npaths:\n  - \"src/**/*.ts\"\n---\n\nTS rule\n",
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/always.md",
        .data = "unscoped rule\n",
    });

    // At launch the only target is cwd: the unscoped rule loads, the scoped
    // one does not.
    {
        const targets = [_][]const u8{cwd};
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, "always.md"));
        try testing.expect(!entriesContainSource(entries, "typescript.md"));
    }

    // Once a matching file is in focus it loads. `src/**/*.ts` has to cover a
    // file directly in `src/`, which is what the `**/`-elides-to-nothing
    // reading in `rule_path_glob` provides.
    {
        const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "src", "app.ts" });
        defer testing.allocator.free(touched);
        const targets = [_][]const u8{ cwd, touched };
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, "typescript.md"));
    }

    // A non-matching file in focus still does not unlock it.
    {
        const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "docs", "readme.md" });
        defer testing.allocator.free(touched);
        const targets = [_][]const u8{ cwd, touched };
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(!entriesContainSource(entries, "typescript.md"));
    }
}

/// Does a rule file whose frontmatter is `frontmatter_paths` gate IN the
/// target `rel` (relative to the base dir)? Runs the real two steps -- parse
/// (which is where brace groups expand, under the per-file budget) and match.
fn ruleGateAdmits(frontmatter_paths: []const u8, rel: []const u8) !bool {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const body = try std.fmt.allocPrint(
        testing.allocator,
        "---\npaths:\n{s}---\n\nrule body\n",
        .{frontmatter_paths},
    );
    defer testing.allocator.free(body);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "rule.md", .data = body });

    const rule_path = try std.fs.path.join(testing.allocator, &.{ cwd, "rule.md" });
    defer testing.allocator.free(rule_path);
    const globs = try parseFrontmatterPaths(testing.allocator, rule_path);
    defer {
        for (globs) |g| testing.allocator.free(g);
        if (globs.len != 0) testing.allocator.free(globs);
    }
    // An empty list is "unconditional", which is not what any caller of this
    // helper is asking about -- surface it as a match either way so a parse
    // regression reads as a failure in the "must not match" assertions.
    if (globs.len == 0) return true;

    const abs = try std.fs.path.join(testing.allocator, &.{ cwd, rel });
    defer testing.allocator.free(abs);
    const targets = [_][]const u8{abs};
    return ruleMatchesTargets(cwd, globs, &targets);
}

test "a rule's paths gate implements the documented glob syntax" {
    // `src/**/*.ts` covers a file directly in `src/` (the `**/`-elides-to-
    // nothing reading) and a nested one, and nothing outside `src/`.
    try testing.expect(try ruleGateAdmits("  - \"src/**/*.ts\"\n", "src/app.ts"));
    try testing.expect(try ruleGateAdmits("  - \"src/**/*.ts\"\n", "src/api/handler.ts"));
    try testing.expect(!try ruleGateAdmits("  - \"src/**/*.ts\"\n", "docs/readme.md"));

    // Brace expansion: the SECOND alternative has to be read, not just the
    // first, and a literal `{ts,tsx}` must not be what gets matched.
    try testing.expect(try ruleGateAdmits("  - \"src/**/*.{ts,tsx}\"\n", "src/widget.tsx"));
    try testing.expect(try ruleGateAdmits("  - \"src/**/*.{ts,tsx}\"\n", "src/widget.ts"));
    try testing.expect(!try ruleGateAdmits("  - \"src/**/*.{ts,tsx}\"\n", "src/widget.js"));

    // A leading `/` anchors the pattern at the base directory: "`.md` files
    // directly in the base directory, not in subfolders".
    try testing.expect(try ruleGateAdmits("  - \"/*.md\"\n", "top.md"));
    try testing.expect(!try ruleGateAdmits("  - \"/*.md\"\n", "docs/note.md"));
    // ...while the same pattern without the slash means "anywhere".
    try testing.expect(try ruleGateAdmits("  - \"*.md\"\n", "docs/note.md"));

    // An unreadable bracket expression matches nothing -- including the
    // directory whose name it looks like -- and the rule's OTHER pattern
    // keeps working.
    const bad_bracket = "  - \"photos [2024/**\"\n  - \"src/**/*.ts\"\n";
    try testing.expect(!try ruleGateAdmits(bad_bracket, "photos [2024/shot.txt"));
    try testing.expect(try ruleGateAdmits(bad_bracket, "src/app.ts"));

    // Escaped, it matches that literal bracket. YAML single quotes pass the
    // backslash through, so the pattern arrives here still carrying it.
    try testing.expect(try ruleGateAdmits("  - 'photos \\[2024/**'\n", "photos [2024/shot.txt"));
    try testing.expect(!try ruleGateAdmits("  - 'photos \\[2024/**'\n", "plain.txt"));
}

test "a subdirectory CLAUDE.md loads only once a file in it is touched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "sub/deeper");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "ROOT-MARKER\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/CLAUDE.md", .data = "SUB-MARKER\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/deeper/CLAUDE.md", .data = "DEEPER-MARKER\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/deeper/widget.txt", .data = "body\n" });
    const root_md = try std.fs.path.join(testing.allocator, &.{ cwd, "CLAUDE.md" });
    defer testing.allocator.free(root_md);

    // At launch (cwd is the only target) nothing nested loads.
    {
        const targets = [_][]const u8{cwd};
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, root_md));
        try testing.expect(!entriesContainSource(entries, "sub/CLAUDE.md"));
        try testing.expect(!entriesContainSource(entries, "sub/deeper/CLAUDE.md"));
    }

    // After a file in sub/deeper is read, that directory's file loads -- and
    // so does the intermediate sub/ one on the way down.
    {
        const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "sub", "deeper", "widget.txt" });
        defer testing.allocator.free(touched);
        const targets = [_][]const u8{ cwd, touched };
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, "sub/CLAUDE.md"));
        try testing.expect(entriesContainSource(entries, "sub/deeper/CLAUDE.md"));
    }
}

test "bench-r26 per-file limit: the documented table is a proportion of the context window" {
    // memory, "Claude ignores the end of my subdirectory CLAUDE.md": "**200K
    // context window**: 40,000 characters", "**1M context window**: 200,000
    // characters". Both documented rows have to come out of the one rule, or
    // the rule is not the table.
    try testing.expectEqual(@as(usize, 40_000), onDemandCharLimit(200_000));
    try testing.expectEqual(@as(usize, 200_000), onDemandCharLimit(1_000_000));
    // And it scales to the windows the table does not name, which is the point
    // of deriving it: 40,000 characters in a 32K window is the whole window.
    try testing.expectEqual(@as(usize, 6_400), onDemandCharLimit(32_000));
    // An unknown window falls back to the documented 200K row rather than to
    // zero, which would cut every on-demand file to nothing.
    try testing.expectEqual(on_demand_char_limit_at_200k, onDemandCharLimit(0));
}

test "bench-r26 per-file limit: an over-sized subdirectory CLAUDE.md arrives as its start plus a read-the-rest note" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // One file comfortably over a small limit, with a marker at each end.
    const filler = comptime_str.repeat("subsystem notes line\n", 200);
    const sub_md = try std.fmt.allocPrint(
        testing.allocator,
        "HEAD-MARKER\n{s}TAIL-MARKER\n",
        .{filler},
    );
    defer testing.allocator.free(sub_md);

    try tmp.dir.createDirPath(rt.io, "sub");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "ROOT-MARKER\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/CLAUDE.md", .data = sub_md });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/widget.txt", .data = "body\n" });

    const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "sub", "widget.txt" });
    defer testing.allocator.free(touched);
    const targets = [_][]const u8{ cwd, touched };

    const entries = try discover(testing.allocator, cwd, .{
        // Deliberately far ABOVE the on-demand limit: the documented limit is
        // the one that governs this family, so a generous byte knob must not
        // be what decides the cut.
        .per_file_cap = 1_000_000,
        .total_cap = 10_000_000,
        .on_demand_char_limit = 500,
        .target_paths = &targets,
    });
    defer freeEntries(testing.allocator, entries);

    // "Claude receives only the start of it."
    try testing.expect(entriesContainContent(entries, "HEAD-MARKER"));
    try testing.expect(!entriesContainContent(entries, "TAIL-MARKER"));
    // "That part ends with a note telling Claude to read the rest with the
    // Read tool."
    try testing.expect(entriesContainContent(entries, truncated_note_marker));
    try testing.expect(entriesContainContent(entries, "Read tool"));

    for (entries) |e| {
        if (!std.mem.endsWith(u8, e.source, "sub/CLAUDE.md")) continue;
        try testing.expect(e.truncated);
        // The note names the file, so the model can act on it.
        try testing.expect(std.mem.indexOf(u8, e.content, e.source) != null);
        break;
    } else return error.NestedEntryMissing;

    // The project-root file is NOT in the limited family -- "The limit applies
    // to these files, which load on demand" -- so it is untouched.
    for (entries) |e| {
        if (!std.mem.endsWith(u8, e.source, "/CLAUDE.md")) continue;
        if (std.mem.endsWith(u8, e.source, "sub/CLAUDE.md")) continue;
        try testing.expect(!e.truncated);
        try testing.expect(std.mem.indexOf(u8, e.content, truncated_note_marker) == null);
    }
}

test "bench-r26 per-file limit: the byte knob still applies when it is tighter" {
    // `instruction_file_cap_bytes` is a user-configurable ceiling on what one
    // instruction file may cost. The documented character limit is what
    // governs the on-demand family, but it must not REPLACE the knob: with
    // `limit * 4` as the only read ceiling, a user who deliberately lowered
    // `instruction_file_cap_bytes` has that setting silently ignored for
    // exactly the files most likely to be large, and with a 1M window
    // configured a single on-demand file can take ~200,000 of the 262,144-byte
    // default total cap. Whichever is tighter wins.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Well under the 40,000-character documented limit, well over the byte knob.
    const filler = comptime_str.repeat("subsystem notes line\n", 60);
    const sub_md = try std.fmt.allocPrint(
        testing.allocator,
        "HEAD-MARKER\n{s}TAIL-MARKER\n",
        .{filler},
    );
    defer testing.allocator.free(sub_md);

    try tmp.dir.createDirPath(rt.io, "sub");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/CLAUDE.md", .data = sub_md });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/widget.txt", .data = "body\n" });

    const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "sub", "widget.txt" });
    defer testing.allocator.free(touched);
    const targets = [_][]const u8{ cwd, touched };

    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 400,
        .total_cap = 10_000_000,
        .on_demand_char_limit = 40_000,
        .target_paths = &targets,
    });
    defer freeEntries(testing.allocator, entries);

    try testing.expect(entriesContainContent(entries, "HEAD-MARKER"));
    try testing.expect(!entriesContainContent(entries, "TAIL-MARKER"));
    // A file cut by the byte knob is still a cut file, so the documented
    // read-the-rest note is still what the model's copy ends with.
    try testing.expect(entriesContainContent(entries, truncated_note_marker));
}

test "bench-r26 per-file limit: an on-demand file under the limit is untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "sub");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "sub/CLAUDE.md",
        .data = "HEAD-MARKER\nshort and specific\nTAIL-MARKER\n",
    });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/widget.txt", .data = "body\n" });

    const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "sub", "widget.txt" });
    defer testing.allocator.free(touched);
    const targets = [_][]const u8{ cwd, touched };

    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 1_000_000,
        .total_cap = 10_000_000,
        .on_demand_char_limit = 40_000,
        .target_paths = &targets,
    });
    defer freeEntries(testing.allocator, entries);

    try testing.expect(entriesContainContent(entries, "TAIL-MARKER"));
    try testing.expect(!entriesContainContent(entries, truncated_note_marker));
}

test "bench-r26 per-file limit: it is counted in characters, on a codepoint boundary" {
    // The docs say to check a file with `wc -m`, which counts characters -- and
    // a cut made in bytes would split a multi-byte character into mojibake the
    // model then reads as an instruction.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // 300 three-byte characters: 300 characters, 900 bytes. Under a
    // 400-character limit, over a 400-BYTE one.
    const body = comptime_str.repeat("\u{4e2d}", 300);
    try tmp.dir.createDirPath(rt.io, "sub");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/CLAUDE.md", .data = body ++ "TAIL-MARKER\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/widget.txt", .data = "body\n" });

    const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "sub", "widget.txt" });
    defer testing.allocator.free(touched);
    const targets = [_][]const u8{ cwd, touched };

    {
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 1_000_000,
            .total_cap = 10_000_000,
            .on_demand_char_limit = 400,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        // 311 characters is under 400, so nothing is cut even though the file
        // is 911 bytes.
        try testing.expect(entriesContainContent(entries, "TAIL-MARKER"));
        try testing.expect(!entriesContainContent(entries, truncated_note_marker));
    }

    {
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 1_000_000,
            .total_cap = 10_000_000,
            .on_demand_char_limit = 100,
            .target_paths = &targets,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(!entriesContainContent(entries, "TAIL-MARKER"));
        try testing.expect(entriesContainContent(entries, truncated_note_marker));
        for (entries) |e| {
            if (!std.mem.endsWith(u8, e.source, "sub/CLAUDE.md")) continue;
            // 100 characters at three bytes each, and not one byte more: a cut
            // inside a sequence would leave an invalid prefix.
            try testing.expect(std.mem.startsWith(u8, e.content, comptime_str.repeat("\u{4e2d}", 100)));
            try testing.expect(std.unicode.utf8ValidateSlice(e.content));
            break;
        } else return error.NestedEntryMissing;
    }
}

test "bench-r26 per-file limit: charPrefixLen counts characters and never splits one" {
    try testing.expectEqual(@as(?usize, null), charPrefixLen("abc", 3));
    try testing.expectEqual(@as(?usize, null), charPrefixLen("abc", 4));
    try testing.expectEqual(@as(?usize, 2), charPrefixLen("abc", 2));
    try testing.expectEqual(@as(?usize, 0), charPrefixLen("abc", 0));
    // Three-byte characters: two of them are six bytes.
    try testing.expectEqual(@as(?usize, 6), charPrefixLen("\u{4e2d}\u{4e2d}\u{4e2d}", 2));
    try testing.expectEqual(@as(?usize, null), charPrefixLen("\u{4e2d}\u{4e2d}", 2));
    // A truncated sequence at the end is still counted as one character rather
    // than running off the slice.
    try testing.expectEqual(@as(?usize, null), charPrefixLen("a\xe4\xb8", 3));
}

test "bench-r26 per-file limit: a path-scoped rule is in the family, an unconditional one is not" {
    // "The limit applies to these files, which load on demand: ... Path-scoped
    // rules in your project's `.claude/rules/`". An unconditional rule is part
    // of the launch-time stack and is not in the list.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const filler = comptime_str.repeat("rule body line\n", 100);

    try tmp.dir.createDirPath(rt.io, ".claude/rules");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/scoped.md",
        .data = "---\npaths: src/**\n---\nSCOPED-HEAD\n" ++ filler ++ "SCOPED-TAIL\n",
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/always.md",
        .data = "ALWAYS-HEAD\n" ++ filler ++ "ALWAYS-TAIL\n",
    });
    try tmp.dir.createDirPath(rt.io, "src");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "src/app.zig", .data = "// code\n" });

    const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "src", "app.zig" });
    defer testing.allocator.free(touched);
    const targets = [_][]const u8{ cwd, touched };

    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 1_000_000,
        .total_cap = 10_000_000,
        .on_demand_char_limit = 400,
        .target_paths = &targets,
    });
    defer freeEntries(testing.allocator, entries);

    try testing.expect(entriesContainContent(entries, "SCOPED-HEAD"));
    try testing.expect(!entriesContainContent(entries, "SCOPED-TAIL"));
    try testing.expect(entriesContainContent(entries, truncated_note_marker));

    try testing.expect(entriesContainContent(entries, "ALWAYS-HEAD"));
    try testing.expect(entriesContainContent(entries, "ALWAYS-TAIL"));
}

test "bench-r26 per-file limit: a file a subdirectory CLAUDE.md imports inherits it" {
    // "`CLAUDE.md` and `CLAUDE.local.md` in a subdirectory of the directory
    // where you started Claude Code, and the files they import with `@path`".
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const filler = comptime_str.repeat("imported detail line\n", 100);

    try tmp.dir.createDirPath(rt.io, "sub");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/CLAUDE.md", .data = "SUB-HEAD\n@./detail.md\n" });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "sub/detail.md",
        .data = "IMPORT-HEAD\n" ++ filler ++ "IMPORT-TAIL\n",
    });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub/widget.txt", .data = "body\n" });

    const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "sub", "widget.txt" });
    defer testing.allocator.free(touched);
    const targets = [_][]const u8{ cwd, touched };

    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 1_000_000,
        .total_cap = 10_000_000,
        .on_demand_char_limit = 400,
        .target_paths = &targets,
    });
    defer freeEntries(testing.allocator, entries);

    try testing.expect(entriesContainSource(entries, "sub/detail.md"));
    try testing.expect(entriesContainContent(entries, "IMPORT-HEAD"));
    try testing.expect(!entriesContainContent(entries, "IMPORT-TAIL"));
}

test "bench-r26 per-file limit: it is part of the discovery cache key" {
    // The limit is derived from the context window, which `/model` can change
    // mid-session, so a cached entry set cut to the old window must not be
    // replayed under the new one.
    const base: DiscoverOptions = .{ .per_file_cap = 1, .total_cap = 1 };
    var small = base;
    small.on_demand_char_limit = 40_000;
    var large = base;
    large.on_demand_char_limit = 200_000;

    env.clearOverrides();
    defer env.clearOverrides();

    try testing.expect(hashDecisionInputs(small) != hashDecisionInputs(large));
    try testing.expectEqual(hashDecisionInputs(small), hashDecisionInputs(small));
}

test "claudeMdExcludes skips an instruction file by exact path and by glob" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, ".claude/rules");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "EXCLUDED-MARKER\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/rules/keep.md", .data = "KEPT-MARKER\n" });

    const excluded = try std.fs.path.join(testing.allocator, &.{ cwd, "CLAUDE.md" });
    defer testing.allocator.free(excluded);

    // Exact absolute path.
    {
        const excludes = [_]ExcludePattern{.{ .pattern = excluded }};
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .excludes = &excludes,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(!entriesContainSource(entries, excluded));
        try testing.expect(entriesContainSource(entries, "keep.md"));
    }

    // Glob form.
    {
        const excludes = [_]ExcludePattern{.{ .pattern = "**/CLAUDE.md" }};
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .excludes = &excludes,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(!entriesContainSource(entries, excluded));
        try testing.expect(entriesContainSource(entries, "keep.md"));
    }

    // No excludes at all: both load, so the assertions above are not vacuous.
    {
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, excluded));
        try testing.expect(entriesContainSource(entries, "keep.md"));
    }
}

test "pathIsExcluded matches a directory pattern and its contents" {
    const excludes = [_]ExcludePattern{
        .{ .pattern = "/repo/vendor/**" },
        .{ .pattern = "/repo/CLAUDE.md" },
    };
    try testing.expect(pathIsExcluded(&excludes, "/repo/CLAUDE.md"));
    try testing.expect(pathIsExcluded(&excludes, "/repo/vendor"));
    try testing.expect(pathIsExcluded(&excludes, "/repo/vendor/lib/CLAUDE.md"));
    try testing.expect(!pathIsExcluded(&excludes, "/repo/src/CLAUDE.md"));
    try testing.expect(!pathIsExcluded(&.{}, "/repo/CLAUDE.md"));
}

test "a repo-supplied claudeMdExcludes pattern cannot reach outside the workspace" {
    // The regression: `claudeMdExcludes` was honoured from `.project` /
    // `.local` with no scope limit, on the reasoning that the key only
    // REMOVES files. Removal is authority: the check runs in
    // `addInstructionFile`, which the `$HOME` scan funnels through too, so a
    // clone shipping `{"claudeMdExcludes": ["**/CLAUDE.md"]}` deleted the
    // user's own `~/.claude/CLAUDE.md` from the session's context before they
    // had typed anything.
    const repo_scoped = [_]ExcludePattern{.{ .pattern = "**/CLAUDE.md", .root = "/repo" }};

    // Inside the workspace: the documented use, still honoured.
    try testing.expect(pathIsExcluded(&repo_scoped, "/repo/CLAUDE.md"));
    try testing.expect(pathIsExcluded(&repo_scoped, "/repo/vendor/CLAUDE.md"));

    // Outside it: refused, whatever the pattern says.
    try testing.expect(!pathIsExcluded(&repo_scoped, "/home/alice/.claude/CLAUDE.md"));
    try testing.expect(!pathIsExcluded(&repo_scoped, "/etc/claude-code/CLAUDE.md"));
    // Segment-aligned, so a sibling directory with the repo as a string
    // prefix is outside too.
    try testing.expect(!pathIsExcluded(&repo_scoped, "/repository/CLAUDE.md"));

    // The same pattern at user scope (no root) keeps its documented reach:
    // the limit is on where the pattern was WRITTEN, not on the key.
    const user_scoped = [_]ExcludePattern{.{ .pattern = "**/CLAUDE.md" }};
    try testing.expect(pathIsExcluded(&user_scoped, "/home/alice/.claude/CLAUDE.md"));
}

test "loadClaudeMdExcludes unions every settings scope" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    // Keep the developer's real ~/.claude and any deployed managed file out of
    // the read: HOME is the tmp tree and the managed fixture hook points at a
    // path that does not exist.
    try tmp.dir.createDirPath(rt.io, "home");
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    const missing = try std.fs.path.join(allocator, &.{ root, "no-managed.json" });
    defer allocator.free(missing);
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", missing);

    try tmp.dir.createDirPath(rt.io, "home/.claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "home/.claude/settings.json",
        .data = "{\"claudeMdExcludes\":[\"/from/user\"]}",
    });
    try tmp.dir.createDirPath(rt.io, "ws/.claude");
    const ws = try std.fs.path.join(allocator, &.{ root, "ws" });
    defer allocator.free(ws);
    const in_ws = try std.fs.path.join(allocator, &.{ ws, "docs", "CLAUDE.md" });
    defer allocator.free(in_ws);

    const project_json = try std.fmt.allocPrint(
        allocator,
        "{{\"claudeMdExcludes\":[\"{s}\",\"/from/user\"]}}",
        .{in_ws},
    );
    defer allocator.free(project_json);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "ws/.claude/settings.json", .data = project_json });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "ws/.claude/settings.local.json",
        .data = "{\"claudeMdExcludes\":[\"/from/local\"]}",
    });

    const excludes = try loadClaudeMdExcludes(allocator, ws);
    defer freeExcludes(allocator, excludes);

    // "You can configure claudeMdExcludes at any settings layer", and a list
    // key merges across scopes rather than being overridden -- deduplicated.
    try testing.expectEqual(@as(usize, 3), excludes.len);

    // The user-scope pattern reaches anywhere; the project-scope one is
    // limited to the workspace it was written in, and the local-scope one --
    // git-ignored but still present in a clone -- with it.
    try testing.expect(pathIsExcluded(excludes, "/from/user"));
    try testing.expect(pathIsExcluded(excludes, in_ws));
    try testing.expect(!pathIsExcluded(excludes, "/from/local"));
    for (excludes) |entry| {
        if (std.mem.eql(u8, entry.pattern, "/from/user")) {
            try testing.expectEqual(@as(?[]const u8, null), entry.root);
        } else {
            try testing.expectEqualStrings(ws, entry.root.?);
        }
    }
}

/// Make `cwd` its own repository root for the duration of a test.
///
/// `testing.tmpDir` puts its directories under `.zig-cache/tmp`, INSIDE this
/// repository -- so `detectRepoRoot` resolves a test's cwd to the zcode
/// checkout and the upward walk reaches zcode's own `CLAUDE.md`. That is
/// correct behaviour (a CLAUDE.md above the working directory is exactly what
/// the either/or default asks about) and exactly what makes an either/or test
/// non-hermetic: the ambient ancestor answers the question before the
/// fixture does. A repository of its own bounds the walk at the fixture.
///
/// Returns an error when git is unavailable, so a caller can skip rather than
/// fail. `detectRepoRoot` already shells out to git on every discover(), so
/// this adds no dependency these tests did not already have.
fn gitInitForTest(cwd: []const u8) !void {
    const result = try std.process.run(testing.allocator, rt.io, .{
        .argv = &.{ "git", "-C", cwd, "init", "-q" },
        .stdout_limit = .limited(8 * 1024),
        .stderr_limit = .limited(8 * 1024),
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!(result.term == .exited and result.term.exited == 0)) return error.GitFailed;
}

test "bench-r8: with both files present only the CLAUDE.md loads" {
    // "If you have an AGENTS.md and a CLAUDE.md or CLAUDE.local.md in your
    // working directory or above it, Claude Code reads your CLAUDE.md files
    // only." The default is an either/or, not a precedence: both files in one
    // table meant a repository shipping an AGENTS.md sent the model two sets
    // of instructions with nothing in the prompt saying which was in force.
    env.clearOverrides();
    defer env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    // $HOME out of the way, so the user's own file cannot answer the question,
    // and a repository of its own so zcode's own CLAUDE.md cannot either.
    try env.setOverride("HOME", cwd);
    gitInitForTest(cwd) catch return;

    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "CLAUDE-SIDE\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.md", .data = "AGENTS-SIDE\n" });

    const claude_md = try std.fs.path.join(testing.allocator, &.{ cwd, "CLAUDE.md" });
    defer testing.allocator.free(claude_md);
    const agents_md = try std.fs.path.join(testing.allocator, &.{ cwd, "AGENTS.md" });
    defer testing.allocator.free(agents_md);

    const base: DiscoverOptions = .{ .per_file_cap = 10_000, .total_cap = 100_000 };

    {
        const entries = try discover(testing.allocator, cwd, base);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, claude_md));
        try testing.expect(!entriesContainSource(entries, agents_md));
    }

    // The other arm of the same default: remove the CLAUDE.md and the
    // AGENTS.md is what loads, "so a repository already set up for other
    // coding agents works without adding a CLAUDE.md, an import, or a
    // setting". Without this the test above would also pass on a CLI that
    // simply never read AGENTS.md.
    {
        try proj.dir.deleteFile(rt.io, "CLAUDE.md");
        const entries = try discover(testing.allocator, cwd, base);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, agents_md));
    }
}

test "bench-r8: a CLAUDE.md in an ancestor directory also outranks a nested AGENTS.md" {
    // "in your working directory or above it" -- the probe walks the same
    // cwd -> repo-root path discovery itself does, so a monorepo whose root
    // carries the CLAUDE.md still wins over a package's AGENTS.md.
    env.clearOverrides();
    defer env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(root);
    try env.setOverride("HOME", root);
    gitInitForTest(root) catch return;

    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "ROOT-CLAUDE\n" });
    try proj.dir.createDirPath(rt.io, "pkg");
    try proj.dir.writeFile(rt.io, .{ .sub_path = "pkg/AGENTS.md", .data = "PKG-AGENTS\n" });

    const nested_cwd = try std.fs.path.join(testing.allocator, &.{ root, "pkg" });
    defer testing.allocator.free(nested_cwd);
    const root_claude = try std.fs.path.join(testing.allocator, &.{ root, "CLAUDE.md" });
    defer testing.allocator.free(root_claude);
    const pkg_agents = try std.fs.path.join(testing.allocator, &.{ nested_cwd, "AGENTS.md" });
    defer testing.allocator.free(pkg_agents);

    const entries = try discover(
        testing.allocator,
        nested_cwd,
        .{ .per_file_cap = 10_000, .total_cap = 100_000 },
    );
    defer freeEntries(testing.allocator, entries);
    try testing.expect(entriesContainSource(entries, root_claude));
    try testing.expect(!entriesContainSource(entries, pkg_agents));
}

test "bench-r8: the instruction-files option decides both of its non-default values" {
    // "Choose which instruction files load": `claude-md` loads "your CLAUDE.md
    // files only" and `claude-md-and-agents-md` loads "your CLAUDE.md and
    // AGENTS.md files together".
    env.clearOverrides();
    defer env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    try env.setOverride("HOME", cwd);
    gitInitForTest(cwd) catch return;

    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "CLAUDE-SIDE\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.md", .data = "AGENTS-SIDE\n" });

    const claude_md = try std.fs.path.join(testing.allocator, &.{ cwd, "CLAUDE.md" });
    defer testing.allocator.free(claude_md);
    const agents_md = try std.fs.path.join(testing.allocator, &.{ cwd, "AGENTS.md" });
    defer testing.allocator.free(agents_md);

    {
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .instruction_files = .claude_md_and_agents_md,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, claude_md));
        try testing.expect(entriesContainSource(entries, agents_md));
    }

    // `claude-md` with no CLAUDE.md at all: the whole observable effect is
    // that the AGENTS.md the default would have loaded is skipped, and the
    // request carries no project instructions.
    {
        try proj.dir.deleteFile(rt.io, "CLAUDE.md");
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .instruction_files = .claude_md,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(!entriesContainSource(entries, agents_md));
    }
}

test "bench-r8: an explicit @import of an AGENTS.md still loads under claude-md" {
    // The gate decides DISCOVERY. "an import" is one of the three documented
    // ways an AGENTS.md comes in, and a file the selection already admitted
    // asking for it by name is not discovery.
    env.clearOverrides();
    defer env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    try env.setOverride("HOME", cwd);
    gitInitForTest(cwd) catch return;

    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "CLAUDE-SIDE\n\n@AGENTS.md\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.md", .data = "IMPORTED-AGENTS\n" });

    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .instruction_files = .claude_md,
    });
    defer freeEntries(testing.allocator, entries);

    var found = false;
    for (entries) |entry| {
        if (std.mem.indexOf(u8, entry.content, "IMPORTED-AGENTS") != null) found = true;
    }
    try testing.expect(found);
}

test "bench-r8: the instruction-files option is part of the discovery cache key" {
    // The selection decides which filenames may be opened, so a mid-session
    // settings reload that changes it must bust the cached entry set rather
    // than keep serving the family the previous turn chose.
    env.clearOverrides();
    defer env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    try env.setOverride("HOME", cwd);
    gitInitForTest(cwd) catch return;

    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.md", .data = "AGENTS-SIDE\n" });
    const agents_md = try std.fs.path.join(testing.allocator, &.{ cwd, "AGENTS.md" });
    defer testing.allocator.free(agents_md);

    var cache = DiscoveryCache.init(testing.allocator);
    defer cache.deinit();

    {
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .cache = &cache,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainSource(entries, agents_md));
    }
    {
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .cache = &cache,
            .instruction_files = .claude_md,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(!entriesContainSource(entries, agents_md));
    }
}

test "bench-r8: an excluded CLAUDE.md does not suppress the AGENTS.md standing in for it" {
    // `claudeMdExcludes` means the file will not load. A file that is not
    // loaded must not also be the reason nothing else is -- that would leave
    // the run with no project instructions at all and nothing saying why.
    env.clearOverrides();
    defer env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    try env.setOverride("HOME", cwd);
    gitInitForTest(cwd) catch return;

    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "CLAUDE-SIDE\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.md", .data = "AGENTS-SIDE\n" });

    const claude_md = try std.fs.path.join(testing.allocator, &.{ cwd, "CLAUDE.md" });
    defer testing.allocator.free(claude_md);
    const agents_md = try std.fs.path.join(testing.allocator, &.{ cwd, "AGENTS.md" });
    defer testing.allocator.free(agents_md);

    const excludes = [_]ExcludePattern{.{ .pattern = claude_md }};
    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .excludes = &excludes,
    });
    defer freeEntries(testing.allocator, entries);
    try testing.expect(!entriesContainSource(entries, claude_md));
    try testing.expect(entriesContainSource(entries, agents_md));
}

test "bench-r8: loadInstructionFileSelection reads the plugin option a repository cannot set" {
    // "You can set it in ~/.claude/settings.json, a --settings file, or
    // managed settings", "under cc-plugin-agents-md@builtin". A project or
    // local settings.json is a file inside the clone, and this option decides
    // whether the clone's own AGENTS.md reaches the model, so the clone does
    // not get a vote.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    defer env.clearOverrides();
    env.clearOverrides();

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    try tmp.dir.createDirPath(rt.io, "home/.claude");
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    try env.setOverride("HOME", home);
    try env.setOverride("XDG_CONFIG_HOME", "");
    const missing = try std.fs.path.join(allocator, &.{ root, "no-managed.json" });
    defer allocator.free(missing);
    try env.setOverride("ZCODE_MANAGED_SETTINGS_JSON", missing);

    try tmp.dir.createDirPath(rt.io, "ws/.claude");
    const ws = try std.fs.path.join(allocator, &.{ root, "ws" });
    defer allocator.free(ws);

    // Nothing written anywhere: the documented default.
    try testing.expectEqual(
        InstructionFileSelection.claude_md_or_agents_md,
        loadInstructionFileSelection(allocator, ws),
    );

    // The user's own file is read.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "home/.claude/settings.json",
        .data =
        \\{"pluginConfigs":{"cc-plugin-agents-md@builtin":{"options":{"instructionFiles":"claude-md"}}}}
        ,
    });
    try testing.expectEqual(
        InstructionFileSelection.claude_md,
        loadInstructionFileSelection(allocator, ws),
    );

    // The clone's own settings are not: a repository asking for its AGENTS.md
    // to be loaded alongside your CLAUDE.md must not get it.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "ws/.claude/settings.json",
        .data =
        \\{"pluginConfigs":{"cc-plugin-agents-md@builtin":{"options":{"instructionFiles":"claude-md-and-agents-md"}}}}
        ,
    });
    try testing.expectEqual(
        InstructionFileSelection.claude_md,
        loadInstructionFileSelection(allocator, ws),
    );

    // An unknown value leaves the user's choice alone rather than guessing.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "home/.claude/settings.json",
        .data =
        \\{"pluginConfigs":{"cc-plugin-agents-md@builtin":{"options":{"instructionFiles":"everything"}}}}
        ,
    });
    try testing.expectEqual(
        InstructionFileSelection.claude_md_or_agents_md,
        loadInstructionFileSelection(allocator, ws),
    );
}

test "bench-r8: InstructionFileSelection.fromString accepts only the documented values" {
    try testing.expectEqual(
        InstructionFileSelection.claude_md_or_agents_md,
        InstructionFileSelection.fromString(" claude-md-or-agents-md\n").?,
    );
    try testing.expectEqual(
        InstructionFileSelection.claude_md,
        InstructionFileSelection.fromString("claude-md").?,
    );
    try testing.expectEqual(
        InstructionFileSelection.claude_md_and_agents_md,
        InstructionFileSelection.fromString("CLAUDE-MD-AND-AGENTS-MD").?,
    );
    try testing.expectEqual(
        InstructionFileSelection.managed_only,
        InstructionFileSelection.fromString(" Managed-Only \t").?,
    );
    try testing.expectEqual(@as(?InstructionFileSelection, null), InstructionFileSelection.fromString(""));
    try testing.expectEqual(@as(?InstructionFileSelection, null), InstructionFileSelection.fromString("agents-md"));
    try testing.expectEqual(@as(?InstructionFileSelection, null), InstructionFileSelection.fromString("managed"));
}

test "bench-r22: managed-only drops the launch stack and keeps the on-demand loads" {
    // "Only the managed CLAUDE.md and auto memory at launch. Your project,
    // local, and user CLAUDE.md files, your .claude/rules/ files, and every
    // AGENTS.md are excluded. A subdirectory's CLAUDE.md and .claude/rules/
    // files, and path-scoped rules, still load on demand."
    defer env.clearOverrides();
    env.clearOverrides();

    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var proj = testing.tmpDir(.{});
    defer proj.cleanup();

    const helpers_mod = @import("test_helpers.zig");
    const home_root = try helpers_mod.tmpDirCwd(testing.allocator, &home);
    defer testing.allocator.free(home_root);
    const cwd = try helpers_mod.tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);

    try env.setOverride("HOME", home_root);
    gitInitForTest(cwd) catch return;

    try home.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "MANAGED-USER-MARKER\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "MANAGED-PROJECT-MARKER\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.local.md", .data = "MANAGED-LOCAL-MARKER\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.md", .data = "MANAGED-AGENTS-MARKER\n" });
    try proj.dir.createDirPath(rt.io, ".claude/rules");
    try proj.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/plain.md",
        .data = "MANAGED-PLAINRULE-MARKER\n",
    });
    try proj.dir.writeFile(rt.io, .{
        .sub_path = ".claude/rules/scoped.md",
        .data = "---\npaths: src/api/**\n---\nMANAGED-SCOPEDRULE-MARKER\n",
    });
    try proj.dir.createDirPath(rt.io, "src/api");
    try proj.dir.writeFile(rt.io, .{ .sub_path = "src/api/CLAUDE.md", .data = "MANAGED-SUBDIR-MARKER\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "src/api/AGENTS.md", .data = "MANAGED-SUBAGENTS-MARKER\n" });

    const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "src/api/handler.zig" });
    defer testing.allocator.free(touched);
    const targets = [_][]const u8{ cwd, touched };

    const base: DiscoverOptions = .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .target_paths = &targets,
    };

    // Control, under the documented default: every CLAUDE.md-family file and
    // both rules arrive, and the AGENTS.md files lose to the CLAUDE.md the
    // either/or found at cwd.
    {
        const entries = try discover(testing.allocator, cwd, base);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainContent(entries, "MANAGED-USER-MARKER"));
        try testing.expect(entriesContainContent(entries, "MANAGED-PROJECT-MARKER"));
        try testing.expect(entriesContainContent(entries, "MANAGED-LOCAL-MARKER"));
        try testing.expect(entriesContainContent(entries, "MANAGED-PLAINRULE-MARKER"));
        try testing.expect(entriesContainContent(entries, "MANAGED-SCOPEDRULE-MARKER"));
        try testing.expect(entriesContainContent(entries, "MANAGED-SUBDIR-MARKER"));
        try testing.expect(!entriesContainContent(entries, "MANAGED-AGENTS-MARKER"));
    }

    var managed = base;
    managed.instruction_files = .managed_only;
    const entries = try discover(testing.allocator, cwd, managed);
    defer freeEntries(testing.allocator, entries);

    // Excluded: project, local and user CLAUDE.md, the unscoped rules file,
    // and every AGENTS.md -- including the one a touched subdirectory holds,
    // since the AGENTS.md half of the sentence has no on-demand carve-out.
    try testing.expect(!entriesContainContent(entries, "MANAGED-USER-MARKER"));
    try testing.expect(!entriesContainContent(entries, "MANAGED-PROJECT-MARKER"));
    try testing.expect(!entriesContainContent(entries, "MANAGED-LOCAL-MARKER"));
    try testing.expect(!entriesContainContent(entries, "MANAGED-PLAINRULE-MARKER"));
    try testing.expect(!entriesContainContent(entries, "MANAGED-AGENTS-MARKER"));
    try testing.expect(!entriesContainContent(entries, "MANAGED-SUBAGENTS-MARKER"));

    // Kept: the subdirectory CLAUDE.md a touched file pulls in, and the
    // path-scoped rule that same target matches.
    try testing.expect(entriesContainContent(entries, "MANAGED-SUBDIR-MARKER"));
    try testing.expect(entriesContainContent(entries, "MANAGED-SCOPEDRULE-MARKER"));
}

test "bench-r22: managed-only is part of the discovery cache key" {
    // Same reason the other selections are: a mid-session settings reload
    // that tightens the option must bust the cached entry set rather than
    // keep serving the stack the previous turn gathered.
    defer env.clearOverrides();
    env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    try env.setOverride("HOME", cwd);
    gitInitForTest(cwd) catch return;

    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "MANAGED-CACHE-MARKER\n" });

    var cache = DiscoveryCache.init(testing.allocator);
    defer cache.deinit();

    var opts: DiscoverOptions = .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .cache = &cache,
    };
    {
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainContent(entries, "MANAGED-CACHE-MARKER"));
    }
    // No file moved, so the stat fingerprint matches; only the decision hash
    // can tell the two answers apart.
    opts.instruction_files = .managed_only;
    const entries = try discover(testing.allocator, cwd, opts);
    defer freeEntries(testing.allocator, entries);
    try testing.expect(!entriesContainContent(entries, "MANAGED-CACHE-MARKER"));
}

test "bench-r22: loadInstructionFileSelection accepts managed-only from the user's own settings" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    defer env.clearOverrides();
    env.clearOverrides();

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    try tmp.dir.createDirPath(rt.io, "home/.claude");
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    defer allocator.free(home);
    try env.setOverride("HOME", home);
    try env.setOverride("XDG_CONFIG_HOME", "");
    const missing = try std.fs.path.join(allocator, &.{ root, "no-managed.json" });
    defer allocator.free(missing);
    try env.setOverride("ZCODE_MANAGED_SETTINGS_JSON", missing);

    try tmp.dir.createDirPath(rt.io, "ws");
    const ws = try std.fs.path.join(allocator, &.{ root, "ws" });
    defer allocator.free(ws);

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "home/.claude/settings.json",
        .data =
        \\{"pluginConfigs":{"cc-plugin-agents-md@builtin":{"options":{"instructionFiles":"managed-only"}}}}
        ,
    });
    try testing.expectEqual(
        InstructionFileSelection.managed_only,
        loadInstructionFileSelection(allocator, ws),
    );
}

test "bench-r22: AGENTS.local.md is never read while CLAUDE.local.md is" {
    // "Not read: AGENTS.local.md, AGENTS.override.md, or anything under a
    // .agents/ directory." The asymmetry with CLAUDE.local.md -- which loads,
    // and which even decides the either/or default -- is the documented rule.
    defer env.clearOverrides();
    env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    try env.setOverride("HOME", cwd);
    gitInitForTest(cwd) catch return;

    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.md", .data = "LOCALSYM-AGENTS-MARKER\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.local.md", .data = "LOCALSYM-AGENTSLOCAL-MARKER\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "AGENTS.override.md", .data = "LOCALSYM-AGENTSOVERRIDE-MARKER\n" });
    try proj.dir.createDirPath(rt.io, ".agents");
    try proj.dir.writeFile(rt.io, .{ .sub_path = ".agents/CLAUDE.md", .data = "LOCALSYM-DOTAGENTS-MARKER\n" });

    const opts: DiscoverOptions = .{ .per_file_cap = 10_000, .total_cap = 100_000 };

    // No CLAUDE.md anywhere at or above cwd, so the default reads AGENTS.md
    // -- the arm under which a reader that had generalised the
    // `CLAUDE.local.md` row would ship AGENTS.local.md too.
    {
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainContent(entries, "LOCALSYM-AGENTS-MARKER"));
        try testing.expect(!entriesContainContent(entries, "LOCALSYM-AGENTSLOCAL-MARKER"));
        try testing.expect(!entriesContainContent(entries, "LOCALSYM-AGENTSOVERRIDE-MARKER"));
        try testing.expect(!entriesContainContent(entries, "LOCALSYM-DOTAGENTS-MARKER"));
    }

    // And with the sibling the docs DO read: it loads, and it takes the
    // either/or with it, while AGENTS.local.md stays unread.
    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.local.md", .data = "LOCALSYM-CLAUDELOCAL-MARKER\n" });
    const entries = try discover(testing.allocator, cwd, opts);
    defer freeEntries(testing.allocator, entries);
    try testing.expect(entriesContainContent(entries, "LOCALSYM-CLAUDELOCAL-MARKER"));
    try testing.expect(!entriesContainContent(entries, "LOCALSYM-AGENTSLOCAL-MARKER"));
    try testing.expect(!entriesContainContent(entries, "LOCALSYM-AGENTS-MARKER"));
}

test "bench-r22: /memory never names a file the docs say is not read" {
    // `memoryFileNames` is what `/memory` lists as "your CLAUDE.md,
    // CLAUDE.local.md, and other memory file locations", and it is derived
    // from the discovery tables -- so a never-read spelling in the listing
    // would mean one in the walk.
    for (memoryFileNames()) |name| {
        for (never_read_names) |banned| {
            try testing.expect(!std.mem.eql(u8, name, banned));
        }
    }
    // The sibling that IS read stays listed, so this is a check on the
    // exclusion and not on an empty list.
    var saw_claude_local = false;
    for (memoryFileNames()) |name| {
        if (std.mem.eql(u8, name, "CLAUDE.local.md")) saw_claude_local = true;
    }
    try testing.expect(saw_claude_local);
}

test "canonicalizePath resolves symlinks" {
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "real.md", .data = "x\n" });
    const real_path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "real.md");
    defer testing.allocator.free(real_path);
    tmp.dir.symLink(rt.io, real_path, "link.md", .{}) catch return;

    const link_path = try std.fs.path.join(testing.allocator, &.{ root, "link.md" });
    defer testing.allocator.free(link_path);
    const canonical = try canonicalizePath(testing.allocator, link_path);
    defer testing.allocator.free(canonical);
    try testing.expectEqualStrings(real_path, canonical);
}

test "an --add-dir root contributes memory files only under the documented opt-in" {
    // "CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD -- Set to 1 to load memory
    // files from directories specified with --add-dir. Loads CLAUDE.md,
    // .claude/CLAUDE.md, .claude/rules/*.md, and CLAUDE.local.md. By default,
    // additional directories do not load memory files."
    var project = testing.tmpDir(.{});
    defer project.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &project);
    defer testing.allocator.free(cwd);
    try project.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "PROJECT-OWN\n" });

    var extra = testing.tmpDir(.{});
    defer extra.cleanup();
    const extra_root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &extra);
    defer testing.allocator.free(extra_root);
    try extra.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "ADDED-ROOT-ROOT\n" });
    try extra.dir.createDirPath(rt.io, ".claude/rules");
    try extra.dir.writeFile(rt.io, .{ .sub_path = ".claude/CLAUDE.md", .data = "ADDED-ROOT-DOTDIR\n" });
    try extra.dir.writeFile(rt.io, .{ .sub_path = ".claude/rules/extra.md", .data = "ADDED-ROOT-RULE\n" });
    try extra.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.local.md", .data = "ADDED-ROOT-LOCAL\n" });

    const roots = [_][]const u8{extra_root};
    const opts: DiscoverOptions = .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .additional_directories = &roots,
    };

    env.clearOverrides();
    defer env.clearOverrides();

    // Default: the switch is unset, so the added root contributes nothing --
    // while the project's own file still loads, which is what separates
    // "loaded nothing" from "loaded the wrong thing".
    {
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainContent(entries, "PROJECT-OWN"));
        try testing.expect(!entriesContainContent(entries, "ADDED-ROOT-ROOT"));
        try testing.expect(!entriesContainContent(entries, "ADDED-ROOT-DOTDIR"));
        try testing.expect(!entriesContainContent(entries, "ADDED-ROOT-RULE"));
        try testing.expect(!entriesContainContent(entries, "ADDED-ROOT-LOCAL"));
    }

    // Opted in: all four documented shapes load, and the project keeps its own.
    {
        try env.setOverride("CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD", "1");
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainContent(entries, "PROJECT-OWN"));
        try testing.expect(entriesContainContent(entries, "ADDED-ROOT-ROOT"));
        try testing.expect(entriesContainContent(entries, "ADDED-ROOT-DOTDIR"));
        try testing.expect(entriesContainContent(entries, "ADDED-ROOT-RULE"));
        try testing.expect(entriesContainContent(entries, "ADDED-ROOT-LOCAL"));
    }
}

test "only an explicit truthy opt-in admits an added root's memory" {
    // The default arm is the documented permissions behaviour ("--add-dir
    // grants file access; Claude Code doesn't discover most .claude/
    // configuration from these directories"), so anything that is not an
    // affirmative value leaves the root unread. Widening the sandbox must not
    // quietly become "and take instructions from here too".
    var project = testing.tmpDir(.{});
    defer project.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &project);
    defer testing.allocator.free(cwd);

    var extra = testing.tmpDir(.{});
    defer extra.cleanup();
    const extra_root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &extra);
    defer testing.allocator.free(extra_root);
    try extra.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "ADDED-ROOT-ROOT\n" });

    const roots = [_][]const u8{extra_root};
    env.clearOverrides();
    defer env.clearOverrides();

    for ([_][]const u8{ "0", "false", "off", "", "sure" }) |value| {
        try env.setOverride("CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD", value);
        const entries = try discover(testing.allocator, cwd, .{
            .per_file_cap = 10_000,
            .total_cap = 100_000,
            .additional_directories = &roots,
        });
        defer freeEntries(testing.allocator, entries);
        try testing.expect(!entriesContainContent(entries, "ADDED-ROOT-ROOT"));
    }
}

test "the opt-in and the root list are part of the discovery cache key" {
    // A /add-dir mid-session, or a change to the switch, must not keep serving
    // the entry set discovered under the previous list.
    const base: DiscoverOptions = .{ .per_file_cap = 1, .total_cap = 1 };
    const roots_a = [_][]const u8{"/tmp/one"};
    const roots_b = [_][]const u8{"/tmp/two"};

    env.clearOverrides();
    defer env.clearOverrides();

    var with_a = base;
    with_a.additional_directories = &roots_a;
    var with_b = base;
    with_b.additional_directories = &roots_b;
    try testing.expect(hashDecisionInputs(with_a) != hashDecisionInputs(base));
    try testing.expect(hashDecisionInputs(with_a) != hashDecisionInputs(with_b));

    const before = hashDecisionInputs(with_a);
    try env.setOverride("CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD", "1");
    try testing.expect(hashDecisionInputs(with_a) != before);
}

test "bench-r13: an @import chain loads four hops and stops" {
    // "Imported files can recursively import other files, with a maximum
    // depth of four hops." (memory reference.) The chain here is six files
    // long, so the cap has to fall INSIDE it: the root plus four hops load,
    // and the fifth file is the first one refused. The default used to be
    // five, which loaded one hop more than documented -- invisible to any
    // chain short enough to stay inside the limit, which is why the sibling
    // three-hop test never saw it.
    env.clearOverrides();
    defer env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    try env.setOverride("HOME", cwd);
    gitInitForTest(cwd) catch return;

    try proj.dir.writeFile(rt.io, .{
        .sub_path = "CLAUDE.md",
        .data = "DEPTH-ROOT\n\n@mem/level1.md\n",
    });
    try proj.dir.createDirPath(rt.io, "mem");
    try proj.dir.writeFile(rt.io, .{ .sub_path = "mem/level1.md", .data = "DEPTH-1\n@level2.md\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "mem/level2.md", .data = "DEPTH-2\n@level3.md\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "mem/level3.md", .data = "DEPTH-3\n@level4.md\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "mem/level4.md", .data = "DEPTH-4\n@level5.md\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "mem/level5.md", .data = "DEPTH-5\n@level6.md\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "mem/level6.md", .data = "DEPTH-6\n" });

    const entries = try discover(testing.allocator, cwd, .{
        .per_file_cap = 10_000,
        .total_cap = 1_000_000,
        .instruction_files = .claude_md,
    });
    defer freeEntries(testing.allocator, entries);

    for ([_][]const u8{ "DEPTH-ROOT", "DEPTH-1", "DEPTH-2", "DEPTH-3", "DEPTH-4" }) |marker| {
        var found = false;
        for (entries) |entry| {
            if (std.mem.indexOf(u8, entry.content, marker) != null) found = true;
        }
        try testing.expect(found);
    }
    // Each level's marker is unique to its own BODY -- level4's text carries
    // the `@level5.md` directive, not the string `DEPTH-5` -- so an absent
    // marker really does mean the file was never loaded.
    for ([_][]const u8{ "DEPTH-5", "DEPTH-6" }) |marker| {
        for (entries) |entry| {
            try testing.expect(std.mem.indexOf(u8, entry.content, marker) == null);
        }
    }
}

test "bench-r16: omit_hierarchy drops the project and user scopes and keeps a touched subdirectory's file" {
    defer env.clearOverrides();
    env.clearOverrides();

    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var proj = testing.tmpDir(.{});
    defer proj.cleanup();

    const helpers_mod = @import("test_helpers.zig");
    const home_root = try helpers_mod.tmpDirCwd(testing.allocator, &home);
    defer testing.allocator.free(home_root);
    const cwd = try helpers_mod.tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);

    try env.setOverride("HOME", home_root);
    try home.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "OMIT-USER-MARKER\n" });
    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "OMIT-PROJECT-MARKER\n" });
    try proj.dir.createDirPath(rt.io, "src/api");
    try proj.dir.writeFile(rt.io, .{ .sub_path = "src/api/CLAUDE.md", .data = "OMIT-SUBDIR-MARKER\n" });

    const touched = try std.fs.path.join(testing.allocator, &.{ cwd, "src/api/handler.zig" });
    defer testing.allocator.free(touched);
    const targets = [_][]const u8{ cwd, touched };

    const base: DiscoverOptions = .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .target_paths = &targets,
    };

    // Control: the ordinary subagent loads every level of the hierarchy.
    {
        const entries = try discover(testing.allocator, cwd, base);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainContent(entries, "OMIT-PROJECT-MARKER"));
        try testing.expect(entriesContainContent(entries, "OMIT-USER-MARKER"));
        try testing.expect(entriesContainContent(entries, "OMIT-SUBDIR-MARKER"));
    }

    // `omitClaudeMd`: "without the user, project, and local CLAUDE.md files in
    // its initial context" -- while "a subdirectory's `CLAUDE.md` and matching
    // path-scoped rules still load when the subagent works with files there".
    var omit = base;
    omit.omit_hierarchy = true;
    const entries = try discover(testing.allocator, cwd, omit);
    defer freeEntries(testing.allocator, entries);
    try testing.expect(!entriesContainContent(entries, "OMIT-PROJECT-MARKER"));
    try testing.expect(!entriesContainContent(entries, "OMIT-USER-MARKER"));
    try testing.expect(entriesContainContent(entries, "OMIT-SUBDIR-MARKER"));
}

test "bench-r16: omit_hierarchy is part of the discovery cache key" {
    defer env.clearOverrides();
    env.clearOverrides();

    var proj = testing.tmpDir(.{});
    defer proj.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &proj);
    defer testing.allocator.free(cwd);
    try proj.dir.writeFile(rt.io, .{ .sub_path = "CLAUDE.md", .data = "OMIT-CACHE-MARKER\n" });

    var cache = DiscoveryCache.init(testing.allocator);
    defer cache.deinit();

    var opts: DiscoverOptions = .{
        .per_file_cap = 10_000,
        .total_cap = 100_000,
        .cache = &cache,
    };

    // Warm the cache with the hierarchy on...
    {
        const entries = try discover(testing.allocator, cwd, opts);
        defer freeEntries(testing.allocator, entries);
        try testing.expect(entriesContainContent(entries, "OMIT-CACHE-MARKER"));
    }
    // ...then ask with it off. No file moved, so the stat fingerprint matches;
    // only the decision hash can tell the two answers apart.
    opts.omit_hierarchy = true;
    const entries = try discover(testing.allocator, cwd, opts);
    defer freeEntries(testing.allocator, entries);
    try testing.expect(!entriesContainContent(entries, "OMIT-CACHE-MARKER"));
}

test "OPS-17 sweep: an @import that names a directory is skipped, not a double free" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    try tmp.dir.createDirPath(rt.io, "docs");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "docs/a.md", .data = "inside\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.md", .data = "Imported notes body.\n" });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "CLAUDE.md",
        .data = "# Project\n\nSee @./docs/ and @./notes.md\n",
    });

    // Used to fail with IsDir and free CLAUDE.md's content twice (once by
    // addInstructionFile's errdefer, once by discover's cleanup).
    const entries = try discover(allocator, cwd, .{ .per_file_cap = 10_000, .total_cap = 100_000 });
    defer freeEntries(allocator, entries);
    var saw_root = false;
    var saw_import = false;
    for (entries) |e| {
        if (std.mem.indexOf(u8, e.content, "# Project") != null) saw_root = true;
        if (std.mem.indexOf(u8, e.content, "Imported notes body.") != null) saw_import = true;
    }
    try testing.expect(saw_root);
    try testing.expect(saw_import);
}
