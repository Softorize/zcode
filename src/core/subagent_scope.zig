//! Operator configuration that applies to the NESTED agent loop only.
//!
//! Several documented knobs are scoped to a spawned subagent rather than to
//! the conversation that spawned it, and each one is wrong if it leaks into
//! the main loop:
//!
//!   - `CLAUDE_CODE_SUBAGENT_MODEL` -- "The default model for subagents ...
//!     that aren't assigned a model another way. Accepts an alias such as
//!     `haiku` or a full model name. Two sources take precedence over it: a
//!     model Claude passes when it spawns the agent, and a `model` field in
//!     the agent's definition, including `inherit`. ... Setting it to
//!     `inherit` is the same as leaving it unset."
//!   - `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` -- "To apply one model to every
//!     subagent, teammate, and workflow agent, set
//!     `CLAUDE_CODE_SUBAGENT_MODEL` to that model and
//!     `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` to 1", and "While
//!     `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` is on, Claude Code ignores the
//!     `model` field in subagent definitions, and Claude can't pass a model
//!     when it starts a subagent." It is the exact INVERSE of the precedence
//!     above: unforced, the variable is the last resort; forced, it is the
//!     only source, because the point of the pair is to keep every delegated
//!     turn on one approved model and the two things that would otherwise
//!     outrank it are both written by the repository or the model.
//!   - `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH` -- "Number of subagent layers
//!     allowed below the main conversation (default: 3). At the default,
//!     subagents can spawn their own subagents, and a subagent at the third
//!     layer can't spawn further; set `1` to turn nesting off. ... Accepts a
//!     positive whole number in plain digits; anything else is ignored, so
//!     the limit can be adjusted but not removed."
//!   - `CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS` -- "By default, at least 20
//!     subagents can run at once in a session. At the limit, spawning another
//!     with the Agent tool fails with `Concurrent subagent limit reached`,
//!     and the error tells Claude not to retry. ... To change the limit, set
//!     `CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS` to any positive whole number."
//!     Unlike the other four this one needs *state*, not just a parsed
//!     number: the limit is on subagents running **at once**, so the module
//!     also owns the live in-flight count (`tryAcquireConcurrencySlot` /
//!     `releaseConcurrencySlot`).
//!   - `CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS` -- "Disables the built-in
//!     Explore and Plan subagents." An operator ceiling on *which* subagents
//!     may be spawned rather than how many or on what model, and the only
//!     thing that makes it worth anything is that the Agent call is REFUSED
//!     rather than quietly run: see `BuiltinSpawnDecision`.
//!   - `CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS` -- "Disables all built-in
//!     subagent types in non-interactive mode." The wider of the pair, and a
//!     separate switch, not a synonym: see `builtinSpawnDecision`.
//!   - `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL` -- "Set `5m` or `1h` ... to
//!     choose the prompt cache TTL for requests outside the main
//!     conversation, such as subagents, workflows, and background work."
//!     Same two-value enum as the main conversation's
//!     `CLAUDE_CODE_PROMPT_CACHE_TTL`, resolved by the same parser
//!     (`core/prompt_cache_ttl.zig`), but a *separate* decision: the point of
//!     the variable is to buy the hour-long cache write where the work is
//!     repetitive without paying the premium on every main-loop turn. The
//!     `subagentPromptCacheTtl` setting is one rung below it in the same
//!     chain; `promptCacheTtlForNested` is the whole order.
//!   - `CLAUDE_CODE_SUBAGENT_EFFORT` -- "The default effort level for
//!     subagents and workflow agents: `low`, `medium`, `high`, `xhigh`, or
//!     `max`. It doesn't apply to forks, forked skills, or teammates." The
//!     effort twin of `CLAUDE_CODE_SUBAGENT_MODEL`, and scoped the same way:
//!     delegated work runs at one level without moving the level the
//!     conversation itself runs at.
//!   - `--append-subagent-system-prompt` / `-file` -- "Append custom text to
//!     the end of every subagent's system prompt, nested subagents included,
//!     apart from a forked subagent, which reuses the conversation's own
//!     prompt." That one arrives as a flag, so it lives on `Config`
//!     (`append_subagent_system_prompt`) and only the spawn site reads it;
//!     `joinSystemPrompt` below is the shared assembly rule.
//!
//! The parsing/arithmetic here is pure so the rules are unit-testable without
//! a process environment; the `*FromEnv` readers are the thin env layer.

const std = @import("std");
const env = @import("env.zig");
const prompt_cache_ttl = @import("prompt_cache_ttl.zig");
const types = @import("types.zig");

/// `CLAUDE_CODE_SUBAGENT_MODEL`: the fleet-wide default model for a subagent
/// that is not assigned one another way.
pub const MODEL_ENV: []const u8 = "CLAUDE_CODE_SUBAGENT_MODEL";

/// `CLAUDE_CODE_SUBAGENT_MODEL_FORCE`: turns `MODEL_ENV` from the last resort
/// into the only source.
pub const MODEL_FORCE_ENV: []const u8 = "CLAUDE_CODE_SUBAGENT_MODEL_FORCE";

/// `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`: how many subagent layers may exist
/// below the main conversation.
pub const MAX_SPAWN_DEPTH_ENV: []const u8 = "CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH";

/// Documented default: "(default: 3). At the default, subagents can spawn
/// their own subagents, and a subagent at the third layer can't spawn
/// further."
pub const DEFAULT_MAX_SPAWN_DEPTH: u8 = 3;

/// Parse `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`.
///
/// "Accepts a positive whole number in plain digits; anything else is
/// ignored, so the limit can be adjusted but not removed." So: digits only
/// (no `2e3`/`64_000` leniency, unlike the token-count variables), and `0` is
/// not a positive number -- both return null, which every caller reads as
/// "the operator has no usable opinion, keep the default". A value past the
/// `u8` range saturates rather than being ignored: the operator asked for a
/// ceiling deeper than any real run reaches, and honouring that is closer to
/// their intent than silently reverting to 3.
pub fn parseMaxSpawnDepth(raw: []const u8) ?u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |c| {
        if (c < '0' or c > '9') return null;
    }
    const parsed = std.fmt.parseInt(u64, trimmed, 10) catch {
        // Only reachable for a digit string too long for u64, which is still
        // "a positive whole number in plain digits" -- saturate.
        return std.math.maxInt(u8);
    };
    if (parsed == 0) return null;
    if (parsed > std.math.maxInt(u8)) return std.math.maxInt(u8);
    return @intCast(parsed);
}

/// The effective ceiling on subagent nesting depth.
pub fn maxSpawnDepthFromEnv() u8 {
    const raw = env.getenv(MAX_SPAWN_DEPTH_ENV) orelse return DEFAULT_MAX_SPAWN_DEPTH;
    return parseMaxSpawnDepth(raw) orelse DEFAULT_MAX_SPAWN_DEPTH;
}

/// Would a child one layer below `parent_depth` be deeper than `max_depth`
/// allows? `parent_depth` is the spawning runtime's own depth (0 for the main
/// conversation), so the first subagent layer is depth 1 and `max_depth == 1`
/// permits exactly that one layer.
pub fn spawnExceedsDepth(parent_depth: u8, max_depth: u8) bool {
    return @as(u16, parent_depth) + 1 > @as(u16, max_depth);
}

/// `CLAUDE_CODE_FORK_SUBAGENT`: the fork-mode switch. "Fork mode lets Claude
/// start a fork on its own", and "Turn fork mode off: set
/// `CLAUDE_CODE_FORK_SUBAGENT` to `0`".
pub const FORK_SUBAGENT_ENV: []const u8 = "CLAUDE_CODE_FORK_SUBAGENT";

/// Is fork mode on for this session?
///
/// "Fork mode is on by default", so an UNSET variable is on and only an
/// explicitly falsy value turns it off -- `env.isDefinedFalsy`, the same
/// on-by-default shape the other documented `=0` switches use. Being
/// deliberate about the asymmetry: a value the documentation does not define
/// (`CLAUDE_CODE_FORK_SUBAGENT=maybe`) leaves the default standing rather
/// than switching a capability off on a typo, and the empty string is not a
/// setting at all.
///
/// This is a switch on the MODE, not a depth and not a permission. The
/// separate ways to stop a fork each keep their own reader: `"Agent(fork)"`
/// in `permissions.deny` is a rule the permission store answers, the spawn
/// depth ceiling is `maxSpawnDepthFromEnv`, and "a fork can't spawn further
/// forks" is a flat rule on the spawning runtime. With the mode off, the
/// Agent tool has no fork to launch, so the call is refused -- never
/// downgraded to a fresh subagent, which would hand the model a child
/// WITHOUT the conversation it asked to fork under the same tool call.
pub fn forkSubagentEnabled() bool {
    return !env.isDefinedFalsy(env.getenv(FORK_SUBAGENT_ENV));
}

/// `CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS`: "Disables the built-in Explore
/// and Plan subagents."
pub const DISABLE_EXPLORE_PLAN_ENV: []const u8 = "CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS";

/// `CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS`: "Disables all built-in subagent
/// types in non-interactive mode."
pub const SDK_DISABLE_BUILTIN_ENV: []const u8 = "CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS";

/// Which lockdown refused a spawn of a built-in subagent type, or `.admitted`.
///
/// The two variables above are SEPARATE switches with deliberately different
/// reach, and a CLI that implemented one as a synonym for the other would
/// leave half the lockdown unenforced either way round:
///
///   - `CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS` names exactly two types and
///     applies in every kind of run, interactive included.
///   - `CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS` names *all* of them, and
///     only "in non-interactive mode" -- it is the variable an SDK host sets
///     when the only subagents it wants are the ones it shipped itself, so it
///     is scoped to the runs that host drives and leaves a human at a REPL
///     alone.
pub const BuiltinSpawnDecision = enum {
    admitted,
    /// Refused by `CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS`.
    explore_plan_disabled,
    /// Refused by `CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS`.
    builtin_disabled,
};

/// Is `name` one of the two types `CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS`
/// names? Case-insensitive, because the registry resolves a requested type
/// case-insensitively too: a model that spells the documented `Explore` as
/// `explore` reaches the same built-in template and must reach the same
/// lockdown.
pub fn isExplorePlanType(name: []const u8) bool {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "Explore") or
        std.ascii.eqlIgnoreCase(trimmed, "Plan");
}

/// The pure lockdown decision for one spawn.
///
/// `is_builtin` is whether the type the spawn resolved to is a BUILT-IN one
/// rather than a user/workspace/plugin/`--agents` definition. Both variables
/// are about the built-in types; a custom subagent a user wrote and happened
/// to call `Explore` shadows the template in the registry and is not what
/// either variable disables.
///
/// `interactive` is the SESSION's mode, not the spawning agent's: a nested
/// subagent inside a REPL session is still part of an interactive run.
///
/// The narrower, name-specific switch is reported first when both are set, so
/// the refusal names the variable whose documentation explains it.
pub fn builtinSpawnDecision(
    is_builtin: bool,
    name: []const u8,
    explore_plan_disabled: bool,
    builtin_disabled: bool,
    interactive: bool,
) BuiltinSpawnDecision {
    if (!is_builtin) return .admitted;
    if (explore_plan_disabled and isExplorePlanType(name)) return .explore_plan_disabled;
    if (builtin_disabled and !interactive) return .builtin_disabled;
    return .admitted;
}

/// Has the operator configured either built-in-subagent lockdown at all?
///
/// The spawn site asks this BEFORE resolving the requested type, so a session
/// with neither variable set pays nothing for the gate (resolving a type is a
/// scan of every agent source on disk).
pub fn anyBuiltinLockdownConfigured() bool {
    return env.isEnvTruthy(DISABLE_EXPLORE_PLAN_ENV) or
        env.isEnvTruthy(SDK_DISABLE_BUILTIN_ENV);
}

/// `builtinSpawnDecision` with both switches read from the environment.
pub fn builtinSpawnDecisionFromEnv(
    is_builtin: bool,
    name: []const u8,
    interactive: bool,
) BuiltinSpawnDecision {
    return builtinSpawnDecision(
        is_builtin,
        name,
        env.isEnvTruthy(DISABLE_EXPLORE_PLAN_ENV),
        env.isEnvTruthy(SDK_DISABLE_BUILTIN_ENV),
        interactive,
    );
}

/// The variable a decision refuses on, for the refusal text.
pub fn builtinSpawnDecisionEnvName(decision: BuiltinSpawnDecision) []const u8 {
    return switch (decision) {
        .admitted => "",
        .explore_plan_disabled => DISABLE_EXPLORE_PLAN_ENV,
        .builtin_disabled => SDK_DISABLE_BUILTIN_ENV,
    };
}

/// `CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS`: how many subagents may be running
/// at the same moment in one session.
pub const MAX_CONCURRENT_ENV: []const u8 = "CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS";

/// Documented default: "By default, at least 20 subagents can run at once in
/// a session." The number here doubles as zcode's anti-abuse bound on
/// detached agent threads (a prompt-injected "spawn 10000 agents that each
/// spawn 10000 agents" loop must not be able to exhaust host threads), so it
/// sits comfortably above the documented floor rather than exactly on it.
pub const DEFAULT_MAX_CONCURRENT: u32 = 32;

/// Parse `CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS`: "any positive whole number".
/// Same grammar as `parseMaxSpawnDepth` -- plain digits, nothing else, `0` is
/// not positive -- and the same saturation rule, because an operator asking
/// for a ceiling larger than `u32` is asking for "effectively no ceiling" and
/// quietly reverting them to the default would be the opposite of that.
pub fn parseMaxConcurrent(raw: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |c| {
        if (c < '0' or c > '9') return null;
    }
    const parsed = std.fmt.parseInt(u64, trimmed, 10) catch return std.math.maxInt(u32);
    if (parsed == 0) return null;
    if (parsed > std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intCast(parsed);
}

/// The effective ceiling on how many subagents run at once.
pub fn maxConcurrentFromEnv() u32 {
    const raw = env.getenv(MAX_CONCURRENT_ENV) orelse return DEFAULT_MAX_CONCURRENT;
    return parseMaxConcurrent(raw) orelse DEFAULT_MAX_CONCURRENT;
}

/// Subagents currently in flight in this process.
///
/// Process-global rather than per-runtime on purpose. The limit is documented
/// per *session*, and a session's subagents do not all belong to one runtime:
/// a background agent runs its own `AgentRuntime` on its own thread and can
/// spawn further agents of its own, so a count kept on the spawning runtime
/// would be reset once per layer and the session-wide ceiling would be
/// whatever the deepest layer happened to be.
///
/// It is a count of agents *running*, not of agents ever started -- the
/// previous bound was derived from an append-only thread list, which never
/// shrank as agents finished, so a low cap permanently wedged a long session
/// after its first few spawns.
var live_subagents: std.atomic.Value(u32) = .init(0);

/// Take one concurrency slot, or report that the session is at its limit.
///
/// A compare-and-swap loop rather than a read-then-increment: background
/// agents acquire from their own threads, and a check separated from its
/// increment lets two simultaneous spawns both pass a cap of one.
pub fn tryAcquireConcurrencySlot() bool {
    const limit = maxConcurrentFromEnv();
    var current = live_subagents.load(.monotonic);
    while (true) {
        if (current >= limit) return false;
        current = live_subagents.cmpxchgWeak(
            current,
            current + 1,
            .acq_rel,
            .monotonic,
        ) orelse return true;
    }
}

/// Take a slot without testing the limit, for the one documented route that
/// is counted but never refused: "An in-session fork started with `/subtask`
/// takes a slot but is never blocked by the limit."
///
/// It is counted because the fork is a subagent running at the same time as
/// the conversation, so leaving it out would let the ceiling be exceeded by
/// however many forks the user started. It is not refused because the user
/// asked for it directly -- the limit exists to bound what the *model* spawns
/// on its own. Saturates at the top rather than wrapping, like the release
/// side saturates at zero: a wrap would read as an empty session and lift the
/// ceiling entirely.
pub fn takeConcurrencySlot() void {
    var current = live_subagents.load(.monotonic);
    while (current != std.math.maxInt(u32)) {
        current = live_subagents.cmpxchgWeak(
            current,
            current + 1,
            .acq_rel,
            .monotonic,
        ) orelse return;
    }
}

/// Give back a slot taken by `tryAcquireConcurrencySlot`. Saturating at zero
/// so a double release (or a release on a path that never acquired) cannot
/// wrap the counter to ~4 billion and refuse every later spawn for the rest
/// of the session.
pub fn releaseConcurrencySlot() void {
    var current = live_subagents.load(.monotonic);
    while (current != 0) {
        current = live_subagents.cmpxchgWeak(
            current,
            current - 1,
            .acq_rel,
            .monotonic,
        ) orelse return;
    }
}

/// How many subagents are in flight right now. For diagnostics and the
/// refusal message; never the basis of an admission decision (see
/// `tryAcquireConcurrencySlot`).
pub fn liveConcurrencyCount() u32 {
    return live_subagents.load(.monotonic);
}

/// Reset the in-flight count. Tests only: the counter is process-global, so a
/// case that exercises the limit has to hand the next case a clean session.
pub fn resetConcurrencyForTest() void {
    live_subagents.store(0, .monotonic);
}

/// `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL`: the prompt-cache lifetime for
/// requests outside the main conversation.
pub const PROMPT_CACHE_TTL_ENV: []const u8 = "CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL";

/// The lifetime a nested request should ask for, or null when the operator
/// has no subagent-specific opinion and the main conversation's chain
/// (`core/prompt_cache_ttl.zig`) should decide for the subagent too.
///
/// Null is reserved for "nothing usable set", which includes a value outside
/// the two-item enum: the field is a protocol enum and a typo'd lifetime is
/// not an instruction to change what the operator is billed. An explicit `5m`
/// is NOT null -- it is a decision, and one that has to survive even when the
/// conversation-wide chain says `1h`, which is why callers thread it as a
/// resolved `Ttl` rather than as the empty wire string the five-minute
/// lifetime serialises to.
///
/// `FORCE_PROMPT_CACHING_5M` sits above this variable exactly as it sits
/// above the conversation-wide one ("`FORCE_PROMPT_CACHING_5M` overrides
/// it"), so it is checked here rather than left to the fall-through: the
/// subagent lifetime is only consulted when it is NOT null, so a value that
/// fell through would have been honoured over the force.
///
/// `ENABLE_PROMPT_CACHING_1H` is deliberately NOT read here even though the
/// variable is documented as outranking it. It is session-wide, so when this
/// returns null the request falls through to `prompt_cache_ttl.resolve`,
/// which reads it as the lowest authority in that chain -- the subagent then
/// gets the hour because the whole session asked for it, which is the same
/// answer, reached once instead of twice.
pub fn promptCacheTtlFromEnv() ?prompt_cache_ttl.Ttl {
    if (env.isEnvTruthy(prompt_cache_ttl.FORCE_5M_ENV)) return .five_minutes;
    const raw = env.getenv(PROMPT_CACHE_TTL_ENV) orelse return null;
    return prompt_cache_ttl.parse(raw);
}

/// The lifetime a nested request asks for, over the whole documented chain
/// for the "outside the main conversation" bucket, or null when nothing in it
/// has an opinion and the session-wide chain should decide.
///
/// "When more than one control applies, Claude Code takes the first match in
/// this order: 1. `FORCE_PROMPT_CACHING_5M` ... 2. the bucket's environment
/// variable, 3. the bucket's setting, 4. for a subagent's requests, the
/// `cacheTtl` value in the subagent's `experimental` frontmatter field,
/// 5. `ENABLE_PROMPT_CACHING_1H`".
///
/// `promptCacheTtlFromEnv` covers rungs 1-2. Rung 3 -- the
/// `subagentPromptCacheTtl` setting -- was the missing one: the chain jumped
/// straight from the variable to the frontmatter, so an administrator's
/// committed key was read, validated and never reached a request. Rung 5 is
/// the caller's fall-through to `prompt_cache_ttl.resolve`, which reads
/// `ENABLE_PROMPT_CACHING_1H` as the lowest authority in the session-wide
/// chain (see `promptCacheTtlFromEnv` for why it is not read twice).
///
/// `setting` is `Config.subagent_prompt_cache_ttl` (`""` when unset);
/// `frontmatter` is the subagent definition's own parsed `experimental
/// .cacheTtl`, null when it has none.
pub fn promptCacheTtlForNested(
    setting: []const u8,
    frontmatter: ?prompt_cache_ttl.Ttl,
) ?prompt_cache_ttl.Ttl {
    return promptCacheTtlFromEnv() orelse
        prompt_cache_ttl.parse(setting) orelse
        frontmatter;
}

/// `CLAUDE_CODE_SUBAGENT_EFFORT`: the effort level for requests the nested
/// agent loop makes.
pub const EFFORT_ENV: []const u8 = "CLAUDE_CODE_SUBAGENT_EFFORT";

/// The effort level a nested request should run at, or null when the operator
/// has no subagent-specific opinion.
///
/// "The default effort level for subagents and workflow agents: `low`,
/// `medium`, `high`, `xhigh`, or `max`. It doesn't apply to forks, forked
/// skills, or teammates."
///
/// `auto`/`unset` are NOT a value here, unlike in `CLAUDE_CODE_EFFORT_LEVEL`:
/// this variable's documented vocabulary is the five levels, it names a
/// *default* rather than a session-wide override, and "send no effort level"
/// is a decision about the whole session that the conversation-wide variable
/// already makes. A spelling outside the five is "nothing usable set", which
/// every caller reads as "leave the level the subagent would otherwise run
/// at" -- a typo must not quietly make delegated work cheaper or dearer.
pub fn effortFromEnv() ?types.ReasoningEffort {
    const raw = env.getenv(EFFORT_ENV) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const level = types.ReasoningEffort.fromString(trimmed) orelse return null;
    return switch (level) {
        .auto, .ultracode => null,
        .low, .medium, .high, .xhigh, .max => level,
    };
}

/// `CLAUDE_CODE_SUBAGENT_MODEL`'s value, or null when the operator has no
/// opinion. Unset, blank and the literal `inherit` ("the same as leaving it
/// unset") all read as "no opinion". Borrows env storage like every other
/// `env.getenv` result.
pub fn defaultModelFromEnv() ?[]const u8 {
    const raw = env.getenv(MODEL_ENV) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "inherit")) return null;
    return trimmed;
}

/// The model every subagent must run on, or null when nothing is forced.
///
/// Non-null only when `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` is truthy AND
/// `CLAUDE_CODE_SUBAGENT_MODEL` names a usable model, because the two are
/// documented as a pair ("set `CLAUDE_CODE_SUBAGENT_MODEL` to that model and
/// `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` to 1"). A force with nothing to force --
/// the variable unset, blank, or `inherit`, all of which read as "no opinion"
/// -- is not an instruction to pin every subagent to the conversation's model;
/// it is a half-finished configuration, and the unforced precedence still
/// applies so an agent definition's own `model` keeps working.
///
/// Callers read this BEFORE the two sources it inverts, not after. "Claude
/// Code ignores the `model` field in subagent definitions, and Claude can't
/// pass a model when it starts a subagent" -- ignored outright, so the spawn
/// site must not apply either one and then overwrite it. Both accept a
/// `provider/model` token, and overwriting only the model half leaves the
/// child on the provider the skipped source named, asking it for a model id
/// that does not live there. Hence `activateSpawnedAgentByName` for the
/// definition's field and the `forcedModelFromEnv() == null` guard on the
/// Agent call's.
pub fn forcedModelFromEnv() ?[]const u8 {
    if (!env.isEnvTruthy(MODEL_FORCE_ENV)) return null;
    return defaultModelFromEnv();
}

/// Assemble a subagent's session-level system prompt: the agent definition's
/// own prompt (empty for a general-purpose subagent) with the operator's
/// `--append-subagent-system-prompt` text at the end, per "Append custom text
/// to the end of every subagent's system prompt". Returns an owned slice;
/// returns a copy of `base` when there is nothing to append, so the caller
/// has one ownership rule either way.
pub fn joinSystemPrompt(
    allocator: std.mem.Allocator,
    base: []const u8,
    append: []const u8,
) ![]u8 {
    if (append.len == 0) return allocator.dupe(u8, base);
    if (base.len == 0) return allocator.dupe(u8, append);
    return std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ base, append });
}

const testing = std.testing;

test "parseMaxSpawnDepth takes positive plain digits and ignores everything else" {
    try testing.expectEqual(@as(?u8, 1), parseMaxSpawnDepth("1"));
    try testing.expectEqual(@as(?u8, 3), parseMaxSpawnDepth(" 3 "));
    try testing.expectEqual(@as(?u8, 12), parseMaxSpawnDepth("12"));
    // "anything else is ignored": no scientific notation, no separators, no
    // sign, no zero, no prose.
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("0"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("-1"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("2e3"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("1_0"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("unlimited"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth(""));
    // Past u8: saturate, never silently fall back to the default.
    try testing.expectEqual(@as(?u8, 255), parseMaxSpawnDepth("9999"));
    try testing.expectEqual(@as(?u8, 255), parseMaxSpawnDepth("99999999999999999999999"));
}

test "spawnExceedsDepth draws the boundary at the layer, not the parent" {
    // Depth 1 turns nesting off: the main conversation may still spawn.
    try testing.expect(!spawnExceedsDepth(0, 1));
    try testing.expect(spawnExceedsDepth(1, 1));
    // The documented default: three layers, the third cannot spawn further.
    try testing.expect(!spawnExceedsDepth(0, 3));
    try testing.expect(!spawnExceedsDepth(1, 3));
    try testing.expect(!spawnExceedsDepth(2, 3));
    try testing.expect(spawnExceedsDepth(3, 3));
    // No overflow at the saturated ceiling.
    try testing.expect(!spawnExceedsDepth(254, 255));
    try testing.expect(spawnExceedsDepth(255, 255));
}

test "defaultModelFromEnv treats unset, blank and inherit alike" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride(MODEL_ENV, "");
    try testing.expectEqual(@as(?[]const u8, null), defaultModelFromEnv());
    try env.setOverride(MODEL_ENV, "inherit");
    try testing.expectEqual(@as(?[]const u8, null), defaultModelFromEnv());
    try env.setOverride(MODEL_ENV, "INHERIT");
    try testing.expectEqual(@as(?[]const u8, null), defaultModelFromEnv());
    try env.setOverride(MODEL_ENV, "  haiku ");
    try testing.expectEqualStrings("haiku", defaultModelFromEnv().?);
}

test "forcedModelFromEnv needs both halves of the documented pair" {
    env.clearOverrides();
    defer env.clearOverrides();

    // Neither set: nothing is forced.
    try testing.expectEqual(@as(?[]const u8, null), forcedModelFromEnv());

    // The model alone is the unforced arm, which loses to an agent file and
    // to the Agent call -- so it must not read as forced here.
    try env.setOverride(MODEL_ENV, "opus");
    try testing.expectEqual(@as(?[]const u8, null), forcedModelFromEnv());

    // Both: "set CLAUDE_CODE_SUBAGENT_MODEL to that model and
    // CLAUDE_CODE_SUBAGENT_MODEL_FORCE to 1".
    try env.setOverride(MODEL_FORCE_ENV, "1");
    try testing.expectEqualStrings("opus", forcedModelFromEnv().?);

    // The force alone has nothing to force. It is a half-finished
    // configuration, not an instruction to pin every subagent to the
    // conversation's model -- which would silently override agent definitions
    // with a model nobody named.
    for ([_][]const u8{ "", "   ", "inherit", "INHERIT" }) |nothing| {
        try env.setOverride(MODEL_ENV, nothing);
        try testing.expectEqual(@as(?[]const u8, null), forcedModelFromEnv());
    }

    // A defined-falsy force is off, like every other truthy-gated switch.
    try env.setOverride(MODEL_ENV, "haiku");
    for ([_][]const u8{ "0", "false", "" }) |off| {
        try env.setOverride(MODEL_FORCE_ENV, off);
        try testing.expectEqual(@as(?[]const u8, null), forcedModelFromEnv());
    }
}

test "maxSpawnDepthFromEnv falls back to the documented default" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride(MAX_SPAWN_DEPTH_ENV, "1");
    try testing.expectEqual(@as(u8, 1), maxSpawnDepthFromEnv());
    try env.setOverride(MAX_SPAWN_DEPTH_ENV, "garbage");
    try testing.expectEqual(DEFAULT_MAX_SPAWN_DEPTH, maxSpawnDepthFromEnv());
    try env.setOverride(MAX_SPAWN_DEPTH_ENV, "0");
    try testing.expectEqual(DEFAULT_MAX_SPAWN_DEPTH, maxSpawnDepthFromEnv());
}

test "forkSubagentEnabled is on by default and off only when explicitly falsy" {
    env.clearOverrides();
    defer env.clearOverrides();

    // "Fork mode is on by default from Claude Code v2.1.302": unset is on.
    try testing.expect(forkSubagentEnabled());

    // "Turn fork mode off: set `CLAUDE_CODE_FORK_SUBAGENT` to `0`."
    for ([_][]const u8{ "0", "false", "no", "off", " 0 ", "OFF" }) |falsy| {
        try env.setOverride(FORK_SUBAGENT_ENV, falsy);
        try testing.expect(!forkSubagentEnabled());
    }

    // Everything else leaves the documented default standing: a value the
    // documentation does not define must not switch a capability off on a
    // typo, and the empty string is not a setting at all.
    for ([_][]const u8{ "1", "true", "yes", "on", "", "maybe", "zero" }) |not_falsy| {
        try env.setOverride(FORK_SUBAGENT_ENV, not_falsy);
        try testing.expect(forkSubagentEnabled());
    }
}

test "parseMaxConcurrent takes any positive whole number and ignores the rest" {
    try testing.expectEqual(@as(?u32, 1), parseMaxConcurrent("1"));
    try testing.expectEqual(@as(?u32, 20), parseMaxConcurrent(" 20 "));
    try testing.expectEqual(@as(?u32, 400), parseMaxConcurrent("400"));
    // Not a positive whole number in plain digits.
    try testing.expectEqual(@as(?u32, null), parseMaxConcurrent("0"));
    try testing.expectEqual(@as(?u32, null), parseMaxConcurrent("-4"));
    try testing.expectEqual(@as(?u32, null), parseMaxConcurrent("2e3"));
    try testing.expectEqual(@as(?u32, null), parseMaxConcurrent("1_0"));
    try testing.expectEqual(@as(?u32, null), parseMaxConcurrent("unlimited"));
    try testing.expectEqual(@as(?u32, null), parseMaxConcurrent(""));
    // Past u32: saturate rather than snapping back to the default.
    try testing.expectEqual(@as(?u32, std.math.maxInt(u32)), parseMaxConcurrent("99999999999"));
}

test "maxConcurrentFromEnv defaults to at least twenty" {
    env.clearOverrides();
    defer env.clearOverrides();

    // "By default, at least 20 subagents can run at once in a session."
    try testing.expect(maxConcurrentFromEnv() >= 20);
    try testing.expectEqual(DEFAULT_MAX_CONCURRENT, maxConcurrentFromEnv());

    try env.setOverride(MAX_CONCURRENT_ENV, "1");
    try testing.expectEqual(@as(u32, 1), maxConcurrentFromEnv());
    // Unusable values leave the default standing rather than removing the cap.
    try env.setOverride(MAX_CONCURRENT_ENV, "0");
    try testing.expectEqual(DEFAULT_MAX_CONCURRENT, maxConcurrentFromEnv());
    try env.setOverride(MAX_CONCURRENT_ENV, "lots");
    try testing.expectEqual(DEFAULT_MAX_CONCURRENT, maxConcurrentFromEnv());
}

test "a concurrency slot is refused at the limit and freed when the agent finishes" {
    env.clearOverrides();
    defer env.clearOverrides();
    resetConcurrencyForTest();
    defer resetConcurrencyForTest();

    try env.setOverride(MAX_CONCURRENT_ENV, "2");
    try testing.expect(tryAcquireConcurrencySlot());
    try testing.expect(tryAcquireConcurrencySlot());
    try testing.expectEqual(@as(u32, 2), liveConcurrencyCount());

    // At the limit the next spawn is refused -- and refusing must not itself
    // consume a slot, or the count would drift up on every refusal.
    try testing.expect(!tryAcquireConcurrencySlot());
    try testing.expectEqual(@as(u32, 2), liveConcurrencyCount());

    // Finishing an agent re-opens the session: the cap is on agents running
    // at once, not on agents ever started.
    releaseConcurrencySlot();
    try testing.expect(tryAcquireConcurrencySlot());
    try testing.expectEqual(@as(u32, 2), liveConcurrencyCount());
}

test "takeConcurrencySlot counts without testing the ceiling" {
    env.clearOverrides();
    defer env.clearOverrides();
    resetConcurrencyForTest();
    defer resetConcurrencyForTest();

    try env.setOverride(MAX_CONCURRENT_ENV, "1");
    try testing.expect(tryAcquireConcurrencySlot());
    try testing.expect(!tryAcquireConcurrencySlot());

    // The `/subtask` arm: counted, never refused, so the live total can sit
    // above the ceiling and the checked arm stays refused until it drains.
    takeConcurrencySlot();
    try testing.expectEqual(@as(u32, 2), liveConcurrencyCount());
    try testing.expect(!tryAcquireConcurrencySlot());

    releaseConcurrencySlot();
    releaseConcurrencySlot();
    try testing.expectEqual(@as(u32, 0), liveConcurrencyCount());
    try testing.expect(tryAcquireConcurrencySlot());
}

test "releasing a slot that was never taken cannot wrap the counter" {
    resetConcurrencyForTest();
    defer resetConcurrencyForTest();

    releaseConcurrencySlot();
    releaseConcurrencySlot();
    try testing.expectEqual(@as(u32, 0), liveConcurrencyCount());
    try testing.expect(tryAcquireConcurrencySlot());
}

test "lowering the limit below the live count refuses until agents drain" {
    env.clearOverrides();
    defer env.clearOverrides();
    resetConcurrencyForTest();
    defer resetConcurrencyForTest();

    try env.setOverride(MAX_CONCURRENT_ENV, "3");
    try testing.expect(tryAcquireConcurrencySlot());
    try testing.expect(tryAcquireConcurrencySlot());
    try testing.expect(tryAcquireConcurrencySlot());

    // The ceiling is read per admission, so an operator who narrows it
    // mid-session stops new spawns instead of killing running ones.
    try env.setOverride(MAX_CONCURRENT_ENV, "1");
    try testing.expect(!tryAcquireConcurrencySlot());
    releaseConcurrencySlot();
    releaseConcurrencySlot();
    try testing.expect(!tryAcquireConcurrencySlot());
    releaseConcurrencySlot();
    try testing.expect(tryAcquireConcurrencySlot());
}

test "promptCacheTtlFromEnv reads the two documented lifetimes and nothing else" {
    env.clearOverrides();
    defer env.clearOverrides();

    // Unset: no subagent-specific opinion, the conversation-wide chain decides.
    try testing.expect(promptCacheTtlFromEnv() == null);

    try env.setOverride(PROMPT_CACHE_TTL_ENV, "1h");
    try testing.expectEqual(prompt_cache_ttl.Ttl.one_hour, promptCacheTtlFromEnv().?);

    // An explicit 5m is a decision, not an absence: it has to be able to hold
    // the subagent at five minutes while the main loop asks for the hour.
    try env.setOverride(PROMPT_CACHE_TTL_ENV, "5m");
    try testing.expectEqual(prompt_cache_ttl.Ttl.five_minutes, promptCacheTtlFromEnv().?);

    for ([_][]const u8{ "", "  ", "30m", "3600", "forever" }) |bad| {
        try env.setOverride(PROMPT_CACHE_TTL_ENV, bad);
        try testing.expect(promptCacheTtlFromEnv() == null);
    }
}

test "FORCE_PROMPT_CACHING_5M overrides the subagent lifetime too" {
    env.clearOverrides();
    defer env.clearOverrides();

    // "`FORCE_PROMPT_CACHING_5M` overrides it." The force has to be read on
    // this side of the seam: a subagent `1h` that fell through to the
    // conversation-wide chain would have been honoured as a decision before
    // the force was ever consulted.
    try env.setOverride(PROMPT_CACHE_TTL_ENV, "1h");
    try env.setOverride(prompt_cache_ttl.FORCE_5M_ENV, "1");
    try testing.expectEqual(prompt_cache_ttl.Ttl.five_minutes, promptCacheTtlFromEnv().?);

    // And it keeps the hour off the main conversation at the same time, so a
    // run under the force never writes an hour-long cache entry anywhere.
    try testing.expectEqualStrings("", prompt_cache_ttl.wireTtl("1h"));
}

test "the subagent lifetime is independent of the main conversation's" {
    env.clearOverrides();
    defer env.clearOverrides();

    // Only the subagent variable is set: the main chain stays at its default.
    try env.setOverride(PROMPT_CACHE_TTL_ENV, "1h");
    try testing.expectEqual(prompt_cache_ttl.Ttl.one_hour, promptCacheTtlFromEnv().?);
    try testing.expectEqualStrings("", prompt_cache_ttl.wireTtl(""));

    // And the main variable does not answer for the subagent either.
    env.clearOverrides();
    try env.setOverride(prompt_cache_ttl.TTL_ENV, "1h");
    try testing.expect(promptCacheTtlFromEnv() == null);
    try testing.expectEqualStrings("1h", prompt_cache_ttl.wireTtl(""));
}

test "promptCacheTtlForNested puts the setting between the variable and the frontmatter" {
    env.clearOverrides();
    defer env.clearOverrides();

    // Rung 3 on its own: the setting decides when nothing above it speaks.
    try testing.expectEqual(prompt_cache_ttl.Ttl.one_hour, promptCacheTtlForNested("1h", null).?);
    try testing.expectEqual(prompt_cache_ttl.Ttl.five_minutes, promptCacheTtlForNested("5m", null).?);

    // Rung 3 over rung 4: the bucket's setting outranks the definition's own
    // `experimental.cacheTtl`.
    try testing.expectEqual(
        prompt_cache_ttl.Ttl.five_minutes,
        promptCacheTtlForNested("5m", .one_hour).?,
    );

    // Rung 2 over rung 3.
    try env.setOverride(PROMPT_CACHE_TTL_ENV, "1h");
    try testing.expectEqual(prompt_cache_ttl.Ttl.one_hour, promptCacheTtlForNested("5m", .five_minutes).?);

    // Rung 1 over everything.
    try env.setOverride(prompt_cache_ttl.FORCE_5M_ENV, "1");
    try testing.expectEqual(prompt_cache_ttl.Ttl.five_minutes, promptCacheTtlForNested("1h", .one_hour).?);

    // Nothing in the bucket at all: the caller falls through to the
    // session-wide chain, which is what null means.
    env.clearOverrides();
    try testing.expect(promptCacheTtlForNested("", null) == null);
    // A typo'd setting is "nothing usable set", and the frontmatter below it
    // still speaks.
    try testing.expectEqual(prompt_cache_ttl.Ttl.one_hour, promptCacheTtlForNested("30m", .one_hour).?);
    try testing.expect(promptCacheTtlForNested("30m", null) == null);
}

test "effortFromEnv reads the five documented levels and nothing else" {
    env.clearOverrides();
    defer env.clearOverrides();

    try testing.expect(effortFromEnv() == null);
    for ([_]struct { []const u8, types.ReasoningEffort }{
        .{ "low", .low },
        .{ "medium", .medium },
        .{ "high", .high },
        .{ "xhigh", .xhigh },
        .{ "max", .max },
        .{ " HIGH \n", .high },
    }) |case| {
        try env.setOverride(EFFORT_ENV, case[0]);
        try testing.expectEqual(case[1], effortFromEnv().?);
    }

    // Outside the documented vocabulary: no opinion, so the subagent keeps
    // whatever level it would otherwise have run at. `auto`/`unset` are the
    // conversation-wide variable's values, not this one's.
    for ([_][]const u8{ "", "   ", "auto", "unset", "ultracode", "deep", "4" }) |bad| {
        try env.setOverride(EFFORT_ENV, bad);
        try testing.expect(effortFromEnv() == null);
    }
}

test "the subagent effort variable is not the conversation's effort variable" {
    env.clearOverrides();
    defer env.clearOverrides();

    const effort_level = @import("effort_level.zig");
    try env.setOverride(EFFORT_ENV, "low");
    // The nested bucket has a level...
    try testing.expectEqual(types.ReasoningEffort.low, effortFromEnv().?);
    // ... and the conversation-wide chain is untouched by it, which is the
    // whole claim of the word "subagent" in the variable's row.
    try testing.expectEqual(types.ReasoningEffort.auto, effort_level.resolveStartup(""));
}

test "joinSystemPrompt appends at the end and copies either way" {
    const both = try joinSystemPrompt(testing.allocator, "agent prompt", "operator rule");
    defer testing.allocator.free(both);
    try testing.expectEqualStrings("agent prompt\n\noperator rule", both);

    const only_append = try joinSystemPrompt(testing.allocator, "", "operator rule");
    defer testing.allocator.free(only_append);
    try testing.expectEqualStrings("operator rule", only_append);

    const only_base = try joinSystemPrompt(testing.allocator, "agent prompt", "");
    defer testing.allocator.free(only_base);
    try testing.expectEqualStrings("agent prompt", only_base);
}

test "bench-r21 builtin lockdown: the two variables are separate switches with different reach" {
    // `CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS` names exactly two types, and
    // nothing in its documentation scopes it to a kind of run.
    try testing.expectEqual(
        BuiltinSpawnDecision.explore_plan_disabled,
        builtinSpawnDecision(true, "Explore", true, false, false),
    );
    try testing.expectEqual(
        BuiltinSpawnDecision.explore_plan_disabled,
        builtinSpawnDecision(true, "Plan", true, false, true),
    );
    // ...so it leaves the other built-in types alone. A CLI that read it as
    // "disable the built-ins" would take `general-purpose` away from every
    // operator who only wanted the two investigation agents gone.
    try testing.expectEqual(
        BuiltinSpawnDecision.admitted,
        builtinSpawnDecision(true, "general-purpose", true, false, false),
    );

    // `CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS` is the wider one: every
    // built-in type, including the ones the narrow switch does not name...
    try testing.expectEqual(
        BuiltinSpawnDecision.builtin_disabled,
        builtinSpawnDecision(true, "general-purpose", false, true, false),
    );
    try testing.expectEqual(
        BuiltinSpawnDecision.builtin_disabled,
        builtinSpawnDecision(true, "Explore", false, true, false),
    );
    // ...and "in non-interactive mode" only, so a human at a REPL keeps them.
    try testing.expectEqual(
        BuiltinSpawnDecision.admitted,
        builtinSpawnDecision(true, "Explore", false, true, true),
    );

    // Neither one touches a definition the user, the workspace, a plugin or
    // `--agents` supplied -- including one that shadows a built-in name, which
    // is what the registry's own case-insensitive upsert makes possible.
    try testing.expectEqual(
        BuiltinSpawnDecision.admitted,
        builtinSpawnDecision(false, "Explore", true, true, false),
    );

    // Nothing set: nothing refused.
    try testing.expectEqual(
        BuiltinSpawnDecision.admitted,
        builtinSpawnDecision(true, "Explore", false, false, false),
    );

    // Both set, so the refusal names the narrower switch, whose documentation
    // explains why this particular type is gone.
    try testing.expectEqual(
        BuiltinSpawnDecision.explore_plan_disabled,
        builtinSpawnDecision(true, "Explore", true, true, false),
    );
    try testing.expectEqualStrings(
        DISABLE_EXPLORE_PLAN_ENV,
        builtinSpawnDecisionEnvName(.explore_plan_disabled),
    );
    try testing.expectEqualStrings(
        SDK_DISABLE_BUILTIN_ENV,
        builtinSpawnDecisionEnvName(.builtin_disabled),
    );
}

test "bench-r21 builtin lockdown: the type names match the way the registry resolves them" {
    // The registry resolves a requested type case-insensitively, so a model
    // spelling the documented `Explore` in lower case reaches the same
    // template -- and must reach the same lockdown.
    try testing.expect(isExplorePlanType("Explore"));
    try testing.expect(isExplorePlanType("explore"));
    try testing.expect(isExplorePlanType(" Plan "));
    try testing.expect(isExplorePlanType("PLAN"));
    try testing.expect(!isExplorePlanType("general-purpose"));
    try testing.expect(!isExplorePlanType("planner"));
    try testing.expect(!isExplorePlanType(""));
}

test "bench-r21 builtin lockdown: the env short-circuit and the env-read decision agree" {
    env.clearOverrides();
    defer env.clearOverrides();

    // Nothing configured: the spawn site may skip resolving the type at all.
    try testing.expect(!anyBuiltinLockdownConfigured());
    try testing.expectEqual(
        BuiltinSpawnDecision.admitted,
        builtinSpawnDecisionFromEnv(true, "Explore", false),
    );

    try env.setOverride(DISABLE_EXPLORE_PLAN_ENV, "1");
    try testing.expect(anyBuiltinLockdownConfigured());
    try testing.expectEqual(
        BuiltinSpawnDecision.explore_plan_disabled,
        builtinSpawnDecisionFromEnv(true, "Explore", false),
    );
    // Interactive or not, this one applies.
    try testing.expectEqual(
        BuiltinSpawnDecision.explore_plan_disabled,
        builtinSpawnDecisionFromEnv(true, "Explore", true),
    );

    env.clearOverrides();
    try env.setOverride(SDK_DISABLE_BUILTIN_ENV, "1");
    try testing.expect(anyBuiltinLockdownConfigured());
    try testing.expectEqual(
        BuiltinSpawnDecision.builtin_disabled,
        builtinSpawnDecisionFromEnv(true, "Explore", false),
    );
    try testing.expectEqual(
        BuiltinSpawnDecision.admitted,
        builtinSpawnDecisionFromEnv(true, "Explore", true),
    );
}
