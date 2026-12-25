//! Skill data model + frontmatter parser (the foundation deep module for skill
//! parity with Claude Code, PRD Softorize/zcode#532). Kept as a leaf module so
//! the pure transforms (parse, allowed-tools parsing) are unit-testable in
//! isolation and other skill modules (listing, visibility) can depend on the
//! `SkillSpec` type without a dependency cycle through skills.zig.

const std = @import("std");
const frontmatter = @import("frontmatter.zig");
const frontmatter_nested = @import("frontmatter_nested.zig");
const refused_names = @import("refused_names.zig");

pub const SkillScope = enum { builtin, user, workspace, plugin, mcp };

/// Execution mode. `inline_skill` expands the skill into the current
/// conversation; `fork` runs it as an isolated synchronous sub-agent. The field
/// is named `inline_skill` because `inline` is a Zig keyword.
pub const SkillContext = enum { inline_skill, fork };

pub fn scopeName(scope: SkillScope) []const u8 {
    return switch (scope) {
        .builtin => "builtin",
        .user => "user",
        .workspace => "workspace",
        .plugin => "plugin",
        .mcp => "mcp",
    };
}

pub fn contextName(ctx: SkillContext) []const u8 {
    return switch (ctx) {
        .inline_skill => "inline",
        .fork => "fork",
    };
}

/// How much of a skill the two audiences get to see, as the settings.json
/// `skillOverrides` map states it (public docs, "Override skill visibility from
/// settings"). The documented table:
///
///     value                   listed to Claude     in the `/` menu
///     "on"                    name + description   yes
///     "name-only"             name only            yes
///     "user-invocable-only"   hidden               yes
///     "off"                   hidden               hidden
///
/// A skill absent from `skillOverrides` is `.on`, which is why that is the
/// field default on `SkillSpec` -- a construction site that knows nothing about
/// overrides keeps the pre-existing behaviour.
///
/// The enum lives in this leaf module (rather than beside the settings reader
/// in `skill_settings.zig`) so `SkillSpec` can carry it without this module
/// gaining a dependency on the settings machinery.
pub const ListingVisibility = enum {
    on,
    name_only,
    user_invocable_only,
    off,

    /// Whether the awareness listing injected for the model may show this
    /// skill at all.
    pub fn listedToModel(self: ListingVisibility) bool {
        return switch (self) {
            .on, .name_only => true,
            .user_invocable_only, .off => false,
        };
    }

    /// Whether the listing may show the skill's description/when-to-use text,
    /// as opposed to its bare name.
    pub fn showsDescription(self: ListingVisibility) bool {
        return self == .on;
    }

    /// Whether the user-facing `/` menu (and `/name` invocation) may reach it.
    pub fn listedToUser(self: ListingVisibility) bool {
        return self != .off;
    }
};

/// Parse one `skillOverrides` value: exactly the four documented spellings,
/// case- and whitespace-insensitive. Returns null for anything else, so an
/// unrecognised value is SKIPPED and the skill keeps its default `.on` -- a
/// typo must not be able to hide a skill, and guessing at a near-miss spelling
/// would make a typo and a real state indistinguishable to whoever wrote it.
pub fn parseListingVisibility(raw: []const u8) ?ListingVisibility {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "on")) return .on;
    if (std.ascii.eqlIgnoreCase(trimmed, "name-only")) return .name_only;
    if (std.ascii.eqlIgnoreCase(trimmed, "user-invocable-only")) return .user_invocable_only;
    if (std.ascii.eqlIgnoreCase(trimmed, "off")) return .off;
    return null;
}

pub const SkillSpec = struct {
    name: []u8,
    description: []u8,
    /// `when-to-use` frontmatter; empty when absent. Surfaced in the awareness
    /// listing so the model knows when to reach for the skill.
    when_to_use: []u8,
    /// Body with frontmatter stripped (the instructions the model follows).
    prompt: []u8,
    scope: SkillScope,
    source_path: []u8,
    /// Tools auto-allowed while the skill runs (comma-separated frontmatter).
    allowed_tools: [][]u8,
    /// Named argument slots for `$foo` substitution (`arguments` frontmatter).
    arg_names: [][]u8,
    /// Per-skill overrides; empty string = inherit from session.
    model: []u8,
    effort: []u8,
    context: SkillContext,
    agent: []u8,
    /// Glob patterns; when non-empty the skill is visible only after a matching
    /// file is touched in the session.
    paths: [][]u8,
    user_invocable: bool,
    disable_model_invocation: bool,
    version: []u8,
    /// skills-13: alternate invocation names (comma-separated `aliases`
    /// frontmatter). `findByName` matches any alias case-insensitively, but the
    /// canonical `name` still wins on listing/sort. Empty list = no aliases.
    /// Mirrors the reference bundledSkills `aliases?` field (bundledSkills.ts:18,79).
    aliases: [][]u8,
    /// skills-11: the skill's `hooks:` frontmatter, stashed as an opaque JSON
    /// object string (the same shape settings.json `hooks` uses, e.g.
    /// `{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"./x.sh"}]}]}`).
    /// Empty string = no hooks. Stored opaque (not a value tree) so the spec
    /// stays a flat owned-string struct; the run path converts it to HookDefs
    /// at invoke time via `hooksSettingsJson` + `hook_config.parse`. Mirrors
    /// `agents.zig`'s `hooks_json` field and the reference's
    /// `parseHooksFromFrontmatter` (loadSkillsDir.ts:136-153).
    hooks_json: []u8,
    /// bundled-skills-17: `disallowed-tools`/`disallowedTools` frontmatter --
    /// tools the skill's author explicitly denies while it runs. Ignored when
    /// `allowed_tools` is non-empty (an allow-list already fully determines the
    /// tool surface, so a deny-list adds nothing). Empty = no explicit denials.
    disallowed_tools: [][]u8,
    /// bundled-skills-17: `argument-hint`/`argumentHint` frontmatter -- a short
    /// usage hint for the skill's positional/flag arguments (e.g.
    /// `[--fix] [<pr#>|<branch>|<path>]`), shown alongside the skill in a menu
    /// or detail view. Empty = no hint declared.
    argument_hint: []u8,
    /// bundled-skills-17: the skill's `metadata:` frontmatter -- a free-form
    /// JSON object for the skill author's own use (entitlement/catalog fields
    /// the loader itself does not interpret), preserved opaquely the same way
    /// `hooks_json` is. Empty string = no metadata declared.
    metadata_json: []u8,
    /// settings.json `skillOverrides` state for this skill, resolved at load
    /// time by `skills.applyOverrides` from the table `skill_settings`
    /// reads off the settings sources (see `ListingVisibility`).
    /// Defaults to `.on` -- the documented behaviour for a skill with no
    /// override entry -- so every construction site that predates the setting
    /// keeps working unchanged. Not an owned field: nothing to free.
    listing_visibility: ListingVisibility = .on,

    pub fn deinit(self: *SkillSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        allocator.free(self.when_to_use);
        allocator.free(self.prompt);
        allocator.free(self.source_path);
        allocator.free(self.model);
        allocator.free(self.effort);
        allocator.free(self.agent);
        allocator.free(self.version);
        allocator.free(self.hooks_json);
        allocator.free(self.argument_hint);
        allocator.free(self.metadata_json);
        freeStrList(allocator, self.allowed_tools);
        freeStrList(allocator, self.arg_names);
        freeStrList(allocator, self.paths);
        freeStrList(allocator, self.aliases);
        freeStrList(allocator, self.disallowed_tools);
    }
};

pub fn freeStrList(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |s| allocator.free(s);
    allocator.free(list);
}

pub fn freeList(allocator: std.mem.Allocator, skills: []SkillSpec) void {
    for (skills) |*skill| skill.deinit(allocator);
    allocator.free(skills);
}

fn dupeStrList(allocator: std.mem.Allocator, list: []const []const u8) ![][]u8 {
    const out = try allocator.alloc([]u8, list.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (list, 0..) |s, i| {
        out[i] = try allocator.dupe(u8, s);
        filled = i + 1;
    }
    return out;
}

pub fn clone(allocator: std.mem.Allocator, skill: *const SkillSpec) !SkillSpec {
    return .{
        .name = try allocator.dupe(u8, skill.name),
        .description = try allocator.dupe(u8, skill.description),
        .when_to_use = try allocator.dupe(u8, skill.when_to_use),
        .prompt = try allocator.dupe(u8, skill.prompt),
        .scope = skill.scope,
        .source_path = try allocator.dupe(u8, skill.source_path),
        .allowed_tools = try dupeStrList(allocator, skill.allowed_tools),
        .arg_names = try dupeStrList(allocator, skill.arg_names),
        .model = try allocator.dupe(u8, skill.model),
        .effort = try allocator.dupe(u8, skill.effort),
        .context = skill.context,
        .agent = try allocator.dupe(u8, skill.agent),
        .paths = try dupeStrList(allocator, skill.paths),
        .user_invocable = skill.user_invocable,
        .disable_model_invocation = skill.disable_model_invocation,
        .version = try allocator.dupe(u8, skill.version),
        .aliases = try dupeStrList(allocator, skill.aliases),
        .hooks_json = try allocator.dupe(u8, skill.hooks_json),
        .disallowed_tools = try dupeStrList(allocator, skill.disallowed_tools),
        .argument_hint = try allocator.dupe(u8, skill.argument_hint),
        .metadata_json = try allocator.dupe(u8, skill.metadata_json),
        // Not an owned field, but it must be carried: `findByName` clones the
        // spec it returns, and a clone that reset this to the `.on` default
        // would hand every consumer downstream of it an un-overridden skill.
        .listing_visibility = skill.listing_visibility,
    };
}

/// A NON-OWNING `SkillSpec` carrying only the three fields the agent runtime's
/// skill tool-surface restriction reads (`name`, `allowed_tools`,
/// `disallowed_tools`); every other field is an empty borrowed slice.
///
/// It exists for the user-invoked `/name` path, which resolves a skill, keeps
/// only the frontmatter the turn has to act on, and drops the spec long before
/// the restriction is installed. Rebuilding a whole owned spec there just to
/// hand three lists to `AgentRuntime.setActiveSkillRestriction` would allocate
/// (and have to free) a dozen strings nobody reads.
///
/// The result owns NOTHING: never call `deinit` on it, and never let it outlive
/// the slices passed in.
pub fn restrictionView(name: []u8, allowed_tools: [][]u8, disallowed_tools: [][]u8) SkillSpec {
    return .{
        .name = name,
        .description = &.{},
        .when_to_use = &.{},
        .prompt = &.{},
        .scope = .user,
        .source_path = &.{},
        .allowed_tools = allowed_tools,
        .arg_names = &.{},
        .model = &.{},
        .effort = &.{},
        .context = .inline_skill,
        .agent = &.{},
        .paths = &.{},
        .user_invocable = true,
        .disable_model_invocation = false,
        .version = &.{},
        .aliases = &.{},
        .hooks_json = &.{},
        .disallowed_tools = disallowed_tools,
        .argument_hint = &.{},
        .metadata_json = &.{},
    };
}

/// Optional per-skill overrides for `makeBuiltin`. Every field defaults to
/// exactly what `makeBuiltin` used to hardcode, so an existing call site that
/// passes `.{}` behaves identically to before this struct existed.
///
/// Defined here (rather than accepting `bundled_skills.BundledSkill` directly)
/// so this module stays a dependency-free leaf: `bundled_skills.zig` maps its
/// own struct's fields onto this one at the one call site in skills.zig,
/// instead of skill_types.zig importing upward into bundled_skills.zig.
pub const BuiltinOptions = struct {
    when_to_use: []const u8 = "",
    argument_hint: []const u8 = "",
    allowed_tools: []const []const u8 = &.{},
    disallowed_tools: []const []const u8 = &.{},
    user_invocable: bool = true,
    disable_model_invocation: bool = false,
    model: []const u8 = "",
    effort: []const u8 = "",
    context: SkillContext = .inline_skill,
};

/// Construct a builtin skill spec with default field values. `aliases` is the
/// bundled skill's alternate-name list (empty for most builtins); it is duped
/// into the spec so the caller keeps ownership of its slice. `opts` carries the
/// bundled-skills-03/17/226 per-skill overrides (when-to-use, argument hint,
/// allowed/disallowed tools, user/model invocability, model, effort, context);
/// omitting a field (or the whole `opts` value) keeps the pre-existing default.
pub fn makeBuiltin(
    allocator: std.mem.Allocator,
    name: []const u8,
    description: []const u8,
    prompt: []const u8,
    aliases: []const []const u8,
    opts: BuiltinOptions,
) !SkillSpec {
    return .{
        .name = try allocator.dupe(u8, name),
        .description = try allocator.dupe(u8, description),
        .when_to_use = try allocator.dupe(u8, opts.when_to_use),
        .prompt = try allocator.dupe(u8, prompt),
        .scope = .builtin,
        .source_path = try std.fmt.allocPrint(allocator, "<builtin:{s}>", .{name}),
        .allowed_tools = try dupeStrList(allocator, opts.allowed_tools),
        .arg_names = try allocator.alloc([]u8, 0),
        .model = try allocator.dupe(u8, opts.model),
        .effort = try allocator.dupe(u8, opts.effort),
        .context = opts.context,
        .agent = try allocator.dupe(u8, ""),
        .paths = try allocator.alloc([]u8, 0),
        .user_invocable = opts.user_invocable,
        .disable_model_invocation = opts.disable_model_invocation,
        .version = try allocator.dupe(u8, ""),
        .aliases = try dupeStrList(allocator, aliases),
        .hooks_json = try allocator.dupe(u8, ""),
        .disallowed_tools = try dupeStrList(allocator, opts.disallowed_tools),
        .argument_hint = try allocator.dupe(u8, opts.argument_hint),
        .metadata_json = try allocator.dupe(u8, ""),
    };
}

// ===========================================================================
// Parser (deep module #1) — raw SKILL.md -> fully-populated SkillSpec
// ===========================================================================

/// Parse a raw SKILL.md into a SkillSpec: extract frontmatter fields, strip the
/// frontmatter from the body, and apply defaults. Never fails on malformed
/// frontmatter -- it degrades to "no frontmatter" handling. The caller owns the
/// returned spec (call deinit).
pub fn parse(
    allocator: std.mem.Allocator,
    raw: []const u8,
    name: []const u8,
    scope: SkillScope,
    source_path: []const u8,
) !SkillSpec {
    if (frontmatter.extract(raw)) |block| {
        const fm = block.body;
        // name override from frontmatter, else the directory name. `name` (the
        // caller-supplied identity) already carries any directory/plugin
        // namespace prefix computed by the caller (e.g. `appendFromDir` passes
        // "apps/web:deploy", not just "deploy") -- bundled-skills-02: almost
        // every realistically-authored SKILL.md sets an explicit (conventionally
        // bare, matching its directory's leaf) `name:`, so letting it replace
        // `name` OUTRIGHT silently drops that prefix the instant a skill
        // declares one, defeating directory-scoped naming for exactly the
        // skills that need it. `owned_name` instead RE-namespaces a bare
        // frontmatter name under `name`'s prefix (recovered by splitting on the
        // last `:`); a frontmatter name the author already wrote WITH its own
        // `:` is trusted verbatim (an explicit override), and the common
        // flat/unprefixed case (`name` has no `:`) is unchanged from before.
        const fm_name = frontmatter.getValue(fm, "name");
        const owned_name = try effectiveSkillName(allocator, name, fm_name);
        errdefer allocator.free(owned_name);

        return .{
            .name = owned_name,
            .description = try allocator.dupe(u8, descriptionFrom(fm) orelse name),
            .when_to_use = try allocator.dupe(u8, getEither(fm, "when-to-use", "whenToUse") orelse ""),
            .prompt = try allocator.dupe(u8, block.rest),
            .scope = scope,
            .source_path = try allocator.dupe(u8, source_path),
            .allowed_tools = try parseFmListEither(allocator, fm, "allowed-tools", "allowedTools"),
            .arg_names = try parseArgNames(allocator, fm),
            .model = try allocator.dupe(u8, frontmatter.getValue(fm, "model") orelse ""),
            .effort = try allocator.dupe(u8, frontmatter.getValue(fm, "effort") orelse ""),
            .context = parseContext(frontmatter.getValue(fm, "context")),
            .agent = try allocator.dupe(u8, frontmatter.getValue(fm, "agent") orelse ""),
            .paths = try parseFmList(allocator, fm, "paths"),
            .user_invocable = parseBool(getEither(fm, "user-invocable", "user_invocable"), true),
            .disable_model_invocation = parseBool(getEither(fm, "disable-model-invocation", "disableModelInvocation"), false),
            .version = try allocator.dupe(u8, frontmatter.getValue(fm, "version") orelse ""),
            .aliases = try parseFmList(allocator, fm, "aliases"),
            .hooks_json = try jsonObjectAlloc(allocator, fm, "hooks"),
            .disallowed_tools = try parseFmListEither(allocator, fm, "disallowed-tools", "disallowedTools"),
            .argument_hint = try allocator.dupe(u8, getEither(fm, "argument-hint", "argumentHint") orelse ""),
            .metadata_json = try jsonObjectAlloc(allocator, fm, "metadata"),
        };
    }

    // No frontmatter: whole file is the body, description from first line.
    return .{
        .name = try allocator.dupe(u8, name),
        .description = try allocator.dupe(u8, firstLineDescription(raw) orelse name),
        .when_to_use = try allocator.dupe(u8, ""),
        .prompt = try allocator.dupe(u8, raw),
        .scope = scope,
        .source_path = try allocator.dupe(u8, source_path),
        .allowed_tools = try allocator.alloc([]u8, 0),
        .arg_names = try allocator.alloc([]u8, 0),
        .model = try allocator.dupe(u8, ""),
        .effort = try allocator.dupe(u8, ""),
        .context = .inline_skill,
        .agent = try allocator.dupe(u8, ""),
        .paths = try allocator.alloc([]u8, 0),
        .user_invocable = true,
        .disable_model_invocation = false,
        .version = try allocator.dupe(u8, ""),
        .aliases = try allocator.alloc([]u8, 0),
        .hooks_json = try allocator.dupe(u8, ""),
        .disallowed_tools = try allocator.alloc([]u8, 0),
        .argument_hint = try allocator.dupe(u8, ""),
        .metadata_json = try allocator.dupe(u8, ""),
    };
}

fn getEither(fm: []const u8, key_a: []const u8, key_b: []const u8) ?[]const u8 {
    return frontmatter.getValue(fm, key_a) orelse frontmatter.getValue(fm, key_b);
}

/// bundled-skills-02: resolve a skill's final identity from the caller-supplied
/// `dirname` (a bare leaf, or an already `:`-namespaced path the caller
/// computed from directory/plugin structure -- see `appendFromDir`) and an
/// optional frontmatter `name:` override. A bare frontmatter name (no `:` of
/// its own) is RE-namespaced under `dirname`'s prefix rather than replacing it
/// outright, so a directory-scoped skill does not lose its `apps/web:`/
/// `<plugin>:` scoping just because its SKILL.md declares the conventional
/// (dirname-matching) bare `name:`. An absent/empty frontmatter name, or a
/// `dirname` with no prefix (the common flat case), behaves exactly as before.
/// A frontmatter name the author already wrote WITH its own `:` is trusted
/// verbatim as an explicit full override. Caller owns the returned slice.
///
/// A frontmatter name holding a character Claude Code refuses is IGNORED and
/// the directory name stands: skills.md, "Characters a skill name can't hold"
/// -- "A skill still loads when these characters are only in [...] its
/// frontmatter `name`[: the] `/` menu doesn't show the `name` value and typing
/// it doesn't invoke the skill." Not loading the skill is the answer for a
/// refused DIRECTORY name, which `skills.appendFromDir` handles; here the
/// override is simply not honoured. Each `:`-separated segment is checked on
/// its own, because `:` is the namespace separator the names are built from
/// and is not itself refused.
fn effectiveSkillName(allocator: std.mem.Allocator, dirname: []const u8, fm_name: ?[]const u8) ![]u8 {
    const n = fm_name orelse return allocator.dupe(u8, dirname);
    if (n.len == 0) return allocator.dupe(u8, dirname);
    if (anySegmentRefused(n)) return allocator.dupe(u8, dirname);
    if (std.mem.indexOfScalar(u8, n, ':') != null) return allocator.dupe(u8, n);
    const prefix = if (std.mem.lastIndexOfScalar(u8, dirname, ':')) |idx| dirname[0..idx] else "";
    if (prefix.len == 0) return allocator.dupe(u8, n);
    return std.fmt.allocPrint(allocator, "{s}:{s}", .{ prefix, n });
}

/// Whether any `:`-separated segment of `name` holds a refused character.
fn anySegmentRefused(name: []const u8) bool {
    var it = std.mem.splitScalar(u8, name, ':');
    while (it.next()) |segment| {
        if (refused_names.isRefused(segment)) return true;
    }
    return false;
}

/// Description from frontmatter, handling inline and `description: |` block
/// scalar forms. For a block scalar, returns the first non-empty indented line.
fn descriptionFrom(fm: []const u8) ?[]const u8 {
    const v = frontmatter.getValue(fm, "description") orelse return null;
    if (v.len == 0 or v[0] == '|' or v[0] == '>') {
        // Block scalar: scan for the description: line, then the first non-empty
        // following line.
        var lines = std.mem.splitScalar(u8, fm, '\n');
        var found = false;
        while (lines.next()) |line| {
            const tl = std.mem.trim(u8, line, " \t\r");
            if (!found) {
                if (std.mem.startsWith(u8, tl, "description:")) found = true;
                continue;
            }
            if (tl.len == 0) continue;
            return tl;
        }
        return null;
    }
    return v;
}

/// First non-empty line of a body with no frontmatter, markdown markers stripped.
fn firstLineDescription(raw: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r\n#>-*");
        if (trimmed.len == 0) continue;
        return trimmed;
    }
    return null;
}

fn parseContext(v: ?[]const u8) SkillContext {
    const s = v orelse return .inline_skill;
    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, s, " \t"), "fork")) return .fork;
    return .inline_skill;
}

/// skills-11 / bundled-skills-17: extract a frontmatter field's value as an
/// opaque single-line JSON object. zcode's frontmatter parser is flat-key only
/// (no nested YAML), so a skill declares `hooks:` / `metadata:` as a
/// single-line JSON object -- `hooks:` in the same shape settings.json's
/// `hooks` map uses, `metadata:` as a free-form object. Returns the raw JSON
/// object slice, or "" when the field is absent or not a JSON object. The
/// slice aliases into `fm`; the caller dupes it. Only the JSON-object form is
/// supported (a constrained format in place of a YAML sub-parser); a non-`{`
/// value degrades to "" rather than faulting.
///
/// This is the INLINE half only. The spelling the docs actually show for
/// `hooks:` is an indented YAML block, which `frontmatter.getValue` stops
/// short of -- go through `jsonObjectAlloc` to accept both.
pub fn jsonObjectFrom(fm: []const u8, key: []const u8) []const u8 {
    const v = frontmatter.getValue(fm, key) orelse return "";
    const t = std.mem.trim(u8, v, " \t\r");
    if (t.len == 0 or t[0] != '{') return "";
    return t;
}

/// A frontmatter field that holds an object, as owned JSON text, in EITHER
/// spelling: the inline `key: {...}` one `jsonObjectFrom` reads, or the
/// indented YAML block the public docs show --
///
///     hooks:
///       PreToolUse:
///         - matcher: "Bash"
///           hooks:
///             - type: command
///               command: ./hook.sh
///
/// which is the shape `frontmatter_nested.blockToJson` already converts for
/// an agent file's `mcpServers:` and `experimental:`. Reading only the inline
/// form meant a `hooks:` block written the documented way parsed to "", so
/// `hooksSettingsJson` returned null and the hooks silently never ran.
///
/// Returns `""` (owned, empty) when the field is absent or does not convert to
/// a JSON *object*: these fields are wrapped into a settings-shaped `{"hooks":
/// <obj>}` and handed to the hook parser, so a block that came out as a scalar
/// or a sequence is no more usable than a missing one. Fail-closed on purpose
/// -- a half-read `hooks:` block names commands that get spawned. The caller
/// owns the returned slice.
pub fn jsonObjectAlloc(allocator: std.mem.Allocator, fm: []const u8, key: []const u8) ![]u8 {
    const inline_obj = jsonObjectFrom(fm, key);
    if (inline_obj.len != 0) return allocator.dupe(u8, inline_obj);
    return (try nestedJsonObject(allocator, fm, key)) orelse allocator.dupe(u8, "");
}

/// `key`'s indented block as JSON text, but only when it converts to an
/// object. Null on a missing block, a conversion failure, or a non-object.
fn nestedJsonObject(allocator: std.mem.Allocator, fm: []const u8, key: []const u8) !?[]u8 {
    const json = (frontmatter_nested.blockToJson(allocator, fm, key) catch null) orelse return null;
    var keep = false;
    defer if (!keep) allocator.free(json);

    var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;

    keep = true;
    return json;
}

/// skills-11: wrap a skill's opaque `hooks_json` into a settings-shaped object
/// (`{"hooks": <obj>}`) that `hook_config.parse` consumes directly, so the skill
/// run path reuses the existing hook parser/dispatch instead of a bespoke one.
/// Returns null when the skill declares no hooks. The caller owns the returned
/// slice and must free it.
pub fn hooksSettingsJson(allocator: std.mem.Allocator, spec: *const SkillSpec) !?[]u8 {
    if (spec.hooks_json.len == 0) return null;
    return try std.fmt.allocPrint(allocator, "{{\"hooks\":{s}}}", .{spec.hooks_json});
}

// ===========================================================================
// Skill model override resolution (skills-10)
// ===========================================================================

/// Resolve a skill's `model:` frontmatter against the session's active model.
///
/// Returns null (no override) when `skill_model` is empty or case-insensitively
/// equals "inherit" -- both mean "keep whatever the session is using". Mirrors
/// the reference's `model:'inherit'` -> undefined handling
/// (loadSkillsDir.ts:221-235) and `resolveSkillModelOverride`
/// (SkillTool.ts:808-821).
///
/// Otherwise returns a freshly-allocated copy of the override. When the active
/// session model carries the `[1m]` (1-million-token context) suffix and the
/// skill's override does not already carry any `[...]` suffix, the `[1m]` suffix
/// is preserved (e.g. `model: opus` on an `opus[1m]` session yields `opus[1m]`).
/// The caller owns the returned slice and must free it.
pub fn resolveModelOverride(
    allocator: std.mem.Allocator,
    skill_model: []const u8,
    session_model: []const u8,
) !?[]u8 {
    const trimmed = std.mem.trim(u8, skill_model, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "inherit")) return null;

    // Carry the session's [1m] suffix forward only when the override does not
    // already specify its own bracketed suffix.
    const override_has_suffix = std.mem.indexOfScalar(u8, trimmed, '[') != null;
    if (!override_has_suffix and std.mem.endsWith(u8, session_model, "[1m]")) {
        return try std.fmt.allocPrint(allocator, "{s}[1m]", .{trimmed});
    }
    return try allocator.dupe(u8, trimmed);
}

// ===========================================================================
// Skill-tool permission gating: safe-properties auto-allow (skills-02)
// ===========================================================================

/// True when a skill declares ONLY "safe" frontmatter properties and therefore
/// may run without consulting the permission engine (the benign-skill
/// auto-allow that keeps zcode's bundled skills running prompt-free). Mirrors
/// the reference `SAFE_SKILL_PROPERTIES` allowlist + `skillHasOnlySafeProperties`
/// (SkillTool.ts:871-933).
///
/// The safe set is: name, description, when-to-use, version, user-invocable,
/// paths. A skill is UNSAFE (returns false) if it sets a meaningful value for
/// any property outside that set: a non-empty `allowed-tools` list, a non-empty
/// `agent`, a non-empty `model`, a non-empty `effort`, or `context: fork`. New
/// or unreviewed properties default to unsafe by being added to this check as
/// they are introduced (e.g. `hooks` once skills-11 lands).
pub fn hasOnlySafeProperties(spec: *const SkillSpec) bool {
    if (spec.allowed_tools.len > 0) return false;
    if (spec.agent.len > 0) return false;
    if (spec.model.len > 0) return false;
    if (spec.effort.len > 0) return false;
    if (spec.context == .fork) return false;
    // skills-11: declaring hooks runs author-supplied commands while the skill
    // is active, so a hooks block makes the skill unsafe (must consult the
    // permission engine rather than auto-allow).
    if (spec.hooks_json.len > 0) return false;
    // bundled-skills-17: a declared deny-list is a tool-surface property, same
    // family as allowed-tools, so it is unsafe by the same reasoning.
    if (spec.disallowed_tools.len > 0) return false;
    return true;
}

/// bundled-skills-03/17: true when `tool_name` falls outside a skill's
/// declared tool surface, so the run path can refuse the call instead of only
/// using `allowed_tools`/`disallowed_tools` as a permission auto-allow grant
/// or a listing/detail-view annotation. `allowed_tools`, when non-empty,
/// narrows the surface to EXACTLY that list -- anything not named is blocked.
/// Otherwise a non-empty `disallowed_tools` blocks exactly those names and
/// nothing else (mirrors `disallowed_tools`'s own doc comment: "Ignored when
/// `allowed_tools` is non-empty"). Both lists empty means no restriction (every
/// tool is allowed). Comparison is case-insensitive, matching every other
/// tool/skill name comparison in this module.
pub fn isToolBlockedBySkillRestriction(
    allowed_tools: []const []const u8,
    disallowed_tools: []const []const u8,
    tool_name: []const u8,
) bool {
    if (allowed_tools.len > 0) {
        for (allowed_tools) |t| {
            if (std.ascii.eqlIgnoreCase(t, tool_name)) return false;
        }
        return true;
    }
    for (disallowed_tools) |t| {
        if (std.ascii.eqlIgnoreCase(t, tool_name)) return true;
    }
    return false;
}

// ===========================================================================
// Alias matching (skills-13)
// ===========================================================================

/// True when `requested` matches the skill's canonical name or any of its
/// aliases, case-insensitively. The canonical name is checked first so a
/// canonical-name hit always wins. `findByName` uses this; kept pure for unit
/// testing. Mirrors the reference's alias-aware lookup (bundledSkills.ts:79).
pub fn matchesNameOrAlias(spec: *const SkillSpec, requested: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(spec.name, requested)) return true;
    for (spec.aliases) |alias| {
        if (std.ascii.eqlIgnoreCase(alias, requested)) return true;
    }
    return false;
}

fn parseBool(v: ?[]const u8, default: bool) bool {
    const s = std.mem.trim(u8, v orelse return default, " \t");
    if (s.len == 0) return default;
    if (std.ascii.eqlIgnoreCase(s, "true") or std.mem.eql(u8, s, "1") or std.ascii.eqlIgnoreCase(s, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(s, "false") or std.mem.eql(u8, s, "0") or std.ascii.eqlIgnoreCase(s, "no")) return false;
    return default;
}

// ===========================================================================
// allowed-tools / list parsing (deep module #2)
// ===========================================================================

/// Parse an already-extracted comma-separated value into an owned list of
/// trimmed, non-empty entries. This is the raw splitter only: a frontmatter
/// key whose value is a list goes through `parseFmList`, which also accepts
/// the flow- and block-sequence spellings this one cannot see.
pub fn parseCommaList(allocator: std.mem.Allocator, value: []const u8) ![][]u8 {
    return splitList(allocator, value, ',');
}

/// Parse a LIST-valued frontmatter key in any of the three spellings YAML
/// allows, which is what every list-shaped key in a SKILL.md's frontmatter is
/// documented to accept:
///
///     allowed-tools: Read, Grep
///     allowed-tools: [Read, Grep]
///     allowed-tools:
///       - Read
///       - Grep
///
/// `parseCommaList` over `frontmatter.getValue` handles only the first.
/// `getValue` returns the text after the colon on the key's own line, so the
/// flow sequence parsed to the entries `[Read` and `Grep]`, and the BLOCK
/// sequence parsed to nothing at all -- the key line has nothing after its
/// colon, which reads as "the key was never declared". For `arguments:` that
/// meant a skill written the way the docs write it declared no names, so its
/// `$issue`/`$branch` placeholders stayed literal in the rendered body.
///
/// `frontmatter.getListValue` is the reader that already knows all three
/// spellings, per-item quoting included (`agents.parseFmList` goes through it
/// for the same reason). Its result is `[]const []const u8`; `SkillSpec` owns
/// `[][]u8`, hence the copy.
fn parseFmList(allocator: std.mem.Allocator, fm: []const u8, key: []const u8) ![][]u8 {
    const items = try frontmatter.getListValue(allocator, fm, key);
    defer frontmatter.freeList(allocator, items);

    const out = try allocator.alloc([]u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (items, 0..) |item, i| {
        out[i] = try allocator.dupe(u8, item);
        filled = i + 1;
    }
    return out;
}

/// `parseFmList` over whichever of two spellings of the same key is present.
/// `getValue` is the presence test on purpose: it answers non-null for every
/// spelling of the value, the block sequence included (whose key line reads as
/// the empty string), so an `allowed-tools:` block is not skipped in favour of
/// an absent `allowedTools`.
fn parseFmListEither(
    allocator: std.mem.Allocator,
    fm: []const u8,
    key_a: []const u8,
    key_b: []const u8,
) ![][]u8 {
    const key = if (frontmatter.getValue(fm, key_a) != null) key_a else key_b;
    return parseFmList(allocator, fm, key);
}

/// Parse the `arguments:` frontmatter key into the ordered list of named
/// positional argument names that `argument_substitution` maps to positions.
///
/// The field "accepts a space-separated string or a YAML list", so it is the
/// one list key with a fourth spelling -- `arguments: issue branch` names two
/// arguments, not one called "issue branch". Every YAML list spelling goes
/// through `parseFmList`'s reader, and each item is then split on whitespace,
/// which leaves all four forms naming the same two arguments:
///
///     arguments: issue branch
///     arguments: issue, branch
///     arguments: [issue, branch]
///     arguments:
///       - issue
///       - branch
fn parseArgNames(allocator: std.mem.Allocator, fm: []const u8) ![][]u8 {
    const items = try frontmatter.getListValue(allocator, fm, "arguments");
    defer frontmatter.freeList(allocator, items);

    var out = std.array_list.Managed([]u8).init(allocator);
    errdefer freeStrListManaged(allocator, &out);
    for (items) |item| {
        const words = try parseSpaceList(allocator, item);
        defer allocator.free(words);
        // Ownership of each word moves into `out` as it is appended; anything
        // not yet moved is still this loop's to free.
        var moved: usize = 0;
        errdefer for (words[moved..]) |w| allocator.free(w);
        for (words) |w| {
            try out.append(w);
            moved += 1;
        }
    }
    return out.toOwnedSlice();
}

/// Parse a whitespace-separated value into an owned list (for `arguments`).
pub fn parseSpaceList(allocator: std.mem.Allocator, value: []const u8) ![][]u8 {
    var list = std.array_list.Managed([]u8).init(allocator);
    errdefer freeStrListManaged(allocator, &list);
    var it = std.mem.tokenizeAny(u8, value, " \t");
    while (it.next()) |tok| {
        const t = std.mem.trim(u8, tok, " \t");
        if (t.len == 0) continue;
        try list.append(try allocator.dupe(u8, t));
    }
    return list.toOwnedSlice();
}

fn splitList(allocator: std.mem.Allocator, value: []const u8, sep: u8) ![][]u8 {
    var list = std.array_list.Managed([]u8).init(allocator);
    errdefer freeStrListManaged(allocator, &list);
    var it = std.mem.splitScalar(u8, value, sep);
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " \t");
        if (t.len == 0) continue;
        try list.append(try allocator.dupe(u8, t));
    }
    return list.toOwnedSlice();
}

fn freeStrListManaged(allocator: std.mem.Allocator, list: *std.array_list.Managed([]u8)) void {
    for (list.items) |s| allocator.free(s);
    list.deinit();
}

// ===========================================================================
// MCP prompt -> skill spec mapper (deep module #5)
// ===========================================================================

/// Map an MCP server prompt into a SkillSpec (scope .mcp). The body is empty --
/// it is fetched from the server at invocation time; `source_path` encodes the
/// routing target as "mcp:<server>:<prompt>" so the run path can call
/// mcp_prompt_get. Pure given the prompt metadata.
pub fn mcpPromptToSkill(
    allocator: std.mem.Allocator,
    server: []const u8,
    prompt_name: []const u8,
    description: []const u8,
) !SkillSpec {
    return .{
        .name = try allocator.dupe(u8, prompt_name),
        .description = try allocator.dupe(u8, description),
        .when_to_use = try allocator.dupe(u8, ""),
        .prompt = try allocator.dupe(u8, ""),
        .scope = .mcp,
        .source_path = try std.fmt.allocPrint(allocator, "mcp:{s}:{s}", .{ server, prompt_name }),
        .allowed_tools = try allocator.alloc([]u8, 0),
        .arg_names = try allocator.alloc([]u8, 0),
        .model = try allocator.dupe(u8, ""),
        .effort = try allocator.dupe(u8, ""),
        .context = .inline_skill,
        .agent = try allocator.dupe(u8, ""),
        .paths = try allocator.alloc([]u8, 0),
        .user_invocable = true,
        .disable_model_invocation = false,
        .version = try allocator.dupe(u8, ""),
        .aliases = try allocator.alloc([]u8, 0),
        .hooks_json = try allocator.dupe(u8, ""),
        .disallowed_tools = try allocator.alloc([]u8, 0),
        .argument_hint = try allocator.dupe(u8, ""),
        .metadata_json = try allocator.dupe(u8, ""),
    };
}

/// Parse the "mcp:<server>:<prompt>" routing target back out of an mcp skill's
/// source_path. Returns null if the path is not an mcp routing target.
pub fn mcpRouteFromSource(source_path: []const u8) ?struct { server: []const u8, prompt: []const u8 } {
    if (!std.mem.startsWith(u8, source_path, "mcp:")) return null;
    const rest = source_path["mcp:".len..];
    const sep = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    return .{ .server = rest[0..sep], .prompt = rest[sep + 1 ..] };
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

test "parse populates fields and strips frontmatter from body" {
    const raw =
        "---\nname: committer\ndescription: Make a commit\nwhen-to-use: when changes are staged\n" ++
        "allowed-tools: GitStatus, Bash\narguments: message scope\nmodel: opus\neffort: high\n" ++
        "context: fork\nagent: Bash\nuser-invocable: false\nversion: 2\n---\n# Body\nDo the thing.\n";
    var spec = try parse(testing.allocator, raw, "dirname", .user, "/x/SKILL.md");
    defer spec.deinit(testing.allocator);

    try testing.expectEqualStrings("committer", spec.name); // frontmatter name overrides dir
    try testing.expectEqualStrings("Make a commit", spec.description);
    try testing.expectEqualStrings("when changes are staged", spec.when_to_use);
    try testing.expectEqual(@as(usize, 2), spec.allowed_tools.len);
    try testing.expectEqualStrings("GitStatus", spec.allowed_tools[0]);
    try testing.expectEqualStrings("Bash", spec.allowed_tools[1]);
    try testing.expectEqual(@as(usize, 2), spec.arg_names.len);
    try testing.expectEqualStrings("message", spec.arg_names[0]);
    try testing.expectEqualStrings("opus", spec.model);
    try testing.expectEqualStrings("high", spec.effort);
    try testing.expectEqual(SkillContext.fork, spec.context);
    try testing.expectEqualStrings("Bash", spec.agent);
    try testing.expect(!spec.user_invocable);
    try testing.expectEqualStrings("2", spec.version);
    // Body must NOT contain the frontmatter.
    try testing.expect(std.mem.indexOf(u8, spec.prompt, "name: committer") == null);
    try testing.expect(std.mem.indexOf(u8, spec.prompt, "Do the thing.") != null);
}

test "bundled-skills-02: a bare frontmatter name is re-namespaced under the caller's directory prefix" {
    // The realistic case: a SKILL.md's `name:` matches its own directory's
    // leaf (the conventional authoring pattern) -- the namespace prefix the
    // caller computed from directory/plugin structure ("apps/web") must
    // survive, not be replaced outright by the bare "deploy".
    {
        const raw = "---\nname: deploy\ndescription: ship it\n---\nbody\n";
        var spec = try parse(testing.allocator, raw, "apps/web:deploy", .workspace, "/p");
        defer spec.deinit(testing.allocator);
        try testing.expectEqualStrings("apps/web:deploy", spec.name);
    }
    // A multi-level within-root namespace (appendFromDir's own recursion)
    // behaves the same way.
    {
        const raw = "---\nname: deploy\ndescription: ship it\n---\nbody\n";
        var spec = try parse(testing.allocator, raw, "frontend:sub:deploy", .workspace, "/p");
        defer spec.deinit(testing.allocator);
        try testing.expectEqualStrings("frontend:sub:deploy", spec.name);
    }
    // An author-written fully-qualified name (already containing ':') is
    // trusted verbatim as an explicit override.
    {
        const raw = "---\nname: other:explicit\ndescription: ship it\n---\nbody\n";
        var spec = try parse(testing.allocator, raw, "apps/web:deploy", .workspace, "/p");
        defer spec.deinit(testing.allocator);
        try testing.expectEqualStrings("other:explicit", spec.name);
    }
    // The flat/unprefixed case (dirname has no ':') is exactly the pre-existing
    // behavior: frontmatter name wins outright.
    {
        const raw = "---\nname: committer\ndescription: d\n---\nbody\n";
        var spec = try parse(testing.allocator, raw, "dirname", .user, "/p");
        defer spec.deinit(testing.allocator);
        try testing.expectEqualStrings("committer", spec.name);
    }
}

test "parse reads every list key in all of YAML's list spellings" {
    const alloc = testing.allocator;

    // bench-r20: the documented spelling of `arguments` in skills.md is a YAML
    // list, and the block sequence is how a multi-line one is normally written.
    // Read with the scalar reader it yielded NO names at all, so `$issue` and
    // `$branch` were never substituted and shipped to the model literally
    // while `$ARGUMENTS[0]`/`$1` in the same body expanded.
    {
        const raw =
            "---\nname: bench-args\ndescription: d\narguments:\n  - issue\n  - branch\n" ++
            "allowed-tools:\n  - Read\n  - \"Bash(git status:*)\"\ndisallowed-tools:\n  - WebFetch\n" ++
            "paths:\n  - src/**/*.zig\naliases:\n  - ba\n---\nbody\n";
        var spec = try parse(alloc, raw, "bench-args", .user, "/p");
        defer spec.deinit(alloc);

        try testing.expectEqual(@as(usize, 2), spec.arg_names.len);
        try testing.expectEqualStrings("issue", spec.arg_names[0]);
        try testing.expectEqualStrings("branch", spec.arg_names[1]);
        // The sibling list keys had the same bug: a block sequence read as
        // "no allowed-tools declared", which for a tool restriction fails
        // OPEN.
        try testing.expectEqual(@as(usize, 2), spec.allowed_tools.len);
        try testing.expectEqualStrings("Read", spec.allowed_tools[0]);
        try testing.expectEqualStrings("Bash(git status:*)", spec.allowed_tools[1]);
        try testing.expectEqual(@as(usize, 1), spec.disallowed_tools.len);
        try testing.expectEqualStrings("WebFetch", spec.disallowed_tools[0]);
        try testing.expectEqual(@as(usize, 1), spec.paths.len);
        try testing.expectEqualStrings("src/**/*.zig", spec.paths[0]);
        try testing.expectEqual(@as(usize, 1), spec.aliases.len);
        try testing.expectEqualStrings("ba", spec.aliases[0]);
    }

    // The flow sequence, which the `$name` docs use verbatim
    // (`arguments: [issue, branch]`), and which the comma splitter used to
    // mangle into `[issue` and `branch]`.
    {
        const raw = "---\nname: z\ndescription: d\narguments: [issue, branch]\nallowed-tools: [Read, Grep]\n---\nbody\n";
        var spec = try parse(alloc, raw, "z", .user, "/p");
        defer spec.deinit(alloc);
        try testing.expectEqual(@as(usize, 2), spec.arg_names.len);
        try testing.expectEqualStrings("issue", spec.arg_names[0]);
        try testing.expectEqualStrings("branch", spec.arg_names[1]);
        try testing.expectEqual(@as(usize, 2), spec.allowed_tools.len);
        try testing.expectEqualStrings("Read", spec.allowed_tools[0]);
        try testing.expectEqualStrings("Grep", spec.allowed_tools[1]);
    }

    // `arguments` alone also accepts a space-separated string ("Accepts a
    // space-separated string or a YAML list"), so the inline forms must not
    // regress into one name with a space in it.
    for ([_][]const u8{
        "---\nname: z\ndescription: d\narguments: issue branch\n---\nbody\n",
        "---\nname: z\ndescription: d\narguments: issue, branch\n---\nbody\n",
        "---\nname: z\ndescription: d\narguments:\n  - issue branch\n---\nbody\n",
    }) |raw| {
        var spec = try parse(alloc, raw, "z", .user, "/p");
        defer spec.deinit(alloc);
        try testing.expectEqual(@as(usize, 2), spec.arg_names.len);
        try testing.expectEqualStrings("issue", spec.arg_names[0]);
        try testing.expectEqualStrings("branch", spec.arg_names[1]);
    }

    // An absent key still yields an empty list, not a one-entry list of "".
    {
        const raw = "---\nname: z\ndescription: d\n---\nbody\n";
        var spec = try parse(alloc, raw, "z", .user, "/p");
        defer spec.deinit(alloc);
        try testing.expectEqual(@as(usize, 0), spec.arg_names.len);
        try testing.expectEqual(@as(usize, 0), spec.allowed_tools.len);
        try testing.expectEqual(@as(usize, 0), spec.paths.len);
    }
}

test "parse handles no frontmatter" {
    var spec = try parse(testing.allocator, "# Title\n\nbody text\n", "mydir", .workspace, "/p");
    defer spec.deinit(testing.allocator);
    try testing.expectEqualStrings("mydir", spec.name);
    try testing.expectEqualStrings("Title", spec.description);
    try testing.expect(spec.user_invocable);
    try testing.expectEqual(SkillContext.inline_skill, spec.context);
    try testing.expectEqual(@as(usize, 0), spec.allowed_tools.len);
}

test "parse reads block-scalar description" {
    const raw = "---\nname: z\ndescription: |\n  First line of desc.\n  Second line.\n---\nbody\n";
    var spec = try parse(testing.allocator, raw, "z", .user, "/p");
    defer spec.deinit(testing.allocator);
    try testing.expectEqualStrings("First line of desc.", spec.description);
}

test "parseCommaList trims and drops empties" {
    const list = try parseCommaList(testing.allocator, " Read ,, Write,Bash ");
    defer freeStrList(testing.allocator, list);
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqualStrings("Read", list[0]);
    try testing.expectEqualStrings("Write", list[1]);
    try testing.expectEqualStrings("Bash", list[2]);

    const empty = try parseCommaList(testing.allocator, "");
    defer freeStrList(testing.allocator, empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
}

test "mcpPromptToSkill maps and round-trips its route" {
    var spec = try mcpPromptToSkill(testing.allocator, "weather", "forecast", "Get a forecast");
    defer spec.deinit(testing.allocator);
    try testing.expectEqualStrings("forecast", spec.name);
    try testing.expectEqualStrings("Get a forecast", spec.description);
    try testing.expectEqual(SkillScope.mcp, spec.scope);
    try testing.expectEqualStrings("mcp:weather:forecast", spec.source_path);

    const route = mcpRouteFromSource(spec.source_path).?;
    try testing.expectEqualStrings("weather", route.server);
    try testing.expectEqualStrings("forecast", route.prompt);
    try testing.expect(mcpRouteFromSource("/local/SKILL.md") == null);
}

test "resolveModelOverride: explicit, inherit, empty, and [1m] carry-over" {
    const alloc = testing.allocator;

    // Explicit override on a plain session model -> override verbatim.
    {
        const r = try resolveModelOverride(alloc, "sonnet", "opus");
        defer if (r) |s| alloc.free(s);
        try testing.expect(r != null);
        try testing.expectEqualStrings("sonnet", r.?);
    }

    // [1m] carry-over: override gains the session's [1m] suffix.
    {
        const r = try resolveModelOverride(alloc, "opus", "opus[1m]");
        defer if (r) |s| alloc.free(s);
        try testing.expect(r != null);
        try testing.expectEqualStrings("opus[1m]", r.?);
    }

    // Override already carrying its own suffix is not double-suffixed.
    {
        const r = try resolveModelOverride(alloc, "sonnet[1m]", "opus[1m]");
        defer if (r) |s| alloc.free(s);
        try testing.expect(r != null);
        try testing.expectEqualStrings("sonnet[1m]", r.?);
    }

    // "inherit" (any case) -> no override.
    {
        const r = try resolveModelOverride(alloc, "inherit", "opus");
        try testing.expect(r == null);
        const r2 = try resolveModelOverride(alloc, "Inherit", "opus[1m]");
        try testing.expect(r2 == null);
    }

    // Empty / whitespace-only -> no override.
    {
        const r = try resolveModelOverride(alloc, "", "opus");
        try testing.expect(r == null);
        const r2 = try resolveModelOverride(alloc, "   ", "opus");
        try testing.expect(r2 == null);
    }
}

test "hasOnlySafeProperties: name/description-only safe; allowed-tools and fork unsafe" {
    const alloc = testing.allocator;

    // (a-true) A name/description-only skill is safe.
    {
        const raw = "---\nname: doc\ndescription: just docs\nwhen-to-use: anytime\nversion: 1\nuser-invocable: true\npaths: *.zig\n---\nbody\n";
        var spec = try parse(alloc, raw, "doc", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expect(hasOnlySafeProperties(&spec));
    }

    // (a-false) allowed-tools makes it unsafe.
    {
        const raw = "---\nname: t\ndescription: d\nallowed-tools: Bash\n---\nbody\n";
        var spec = try parse(alloc, raw, "t", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expect(!hasOnlySafeProperties(&spec));
    }

    // (a-false) context: fork makes it unsafe.
    {
        const raw = "---\nname: f\ndescription: d\ncontext: fork\n---\nbody\n";
        var spec = try parse(alloc, raw, "f", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expect(!hasOnlySafeProperties(&spec));
    }

    // model / effort / agent each make it unsafe.
    {
        const raw = "---\nname: m\ndescription: d\nmodel: opus\n---\nbody\n";
        var spec = try parse(alloc, raw, "m", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expect(!hasOnlySafeProperties(&spec));
    }
    {
        const raw = "---\nname: e\ndescription: d\neffort: high\n---\nbody\n";
        var spec = try parse(alloc, raw, "e", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expect(!hasOnlySafeProperties(&spec));
    }
    {
        const raw = "---\nname: a\ndescription: d\nagent: Bash\n---\nbody\n";
        var spec = try parse(alloc, raw, "a", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expect(!hasOnlySafeProperties(&spec));
    }

    // A builtin made via makeBuiltin (no overrides) is safe.
    {
        var spec = try makeBuiltin(alloc, "loop", "loop a prompt", "do it", &.{}, .{});
        defer spec.deinit(alloc);
        try testing.expect(hasOnlySafeProperties(&spec));
    }
}

test "isToolBlockedBySkillRestriction: no restriction, allow-list, and deny-list precedence" {
    // No restriction at all -- nothing is blocked.
    try testing.expect(!isToolBlockedBySkillRestriction(&.{}, &.{}, "Write"));

    // allowed_tools non-empty: exactly that list, case-insensitively.
    const allowed = [_][]const u8{ "Read", "Grep", "Glob" };
    try testing.expect(!isToolBlockedBySkillRestriction(&allowed, &.{}, "read"));
    try testing.expect(!isToolBlockedBySkillRestriction(&allowed, &.{}, "Glob"));
    try testing.expect(isToolBlockedBySkillRestriction(&allowed, &.{}, "Write"));
    try testing.expect(isToolBlockedBySkillRestriction(&allowed, &.{}, "Bash"));

    // disallowed_tools only (no allowed_tools): exactly those names are
    // blocked, everything else is fine.
    const disallowed = [_][]const u8{ "Write", "Edit" };
    try testing.expect(isToolBlockedBySkillRestriction(&.{}, &disallowed, "write"));
    try testing.expect(isToolBlockedBySkillRestriction(&.{}, &disallowed, "Edit"));
    try testing.expect(!isToolBlockedBySkillRestriction(&.{}, &disallowed, "Read"));
    try testing.expect(!isToolBlockedBySkillRestriction(&.{}, &disallowed, "Bash"));

    // allowed_tools, when non-empty, wins over disallowed_tools entirely --
    // mirrors disallowed_tools's own doc comment ("Ignored when allowed_tools
    // is non-empty"). Here "Write" is (oddly) in both lists; allowed_tools
    // still decides.
    const both_allowed = [_][]const u8{ "Write", "Read" };
    const both_disallowed = [_][]const u8{ "Write", "Edit" };
    try testing.expect(!isToolBlockedBySkillRestriction(&both_allowed, &both_disallowed, "Write"));
    try testing.expect(isToolBlockedBySkillRestriction(&both_allowed, &both_disallowed, "Edit"));
}

test "skills-11: parse extracts a single-line JSON hooks block; absent yields empty" {
    const alloc = testing.allocator;

    // A skill declaring a PreToolUse command hook as a single-line JSON object.
    {
        const raw =
            "---\nname: guarded\ndescription: d\n" ++
            "hooks: {\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"./pre.sh\"}]}]}\n" ++
            "---\nbody\n";
        var spec = try parse(alloc, raw, "guarded", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expect(spec.hooks_json.len > 0);
        try testing.expect(std.mem.startsWith(u8, spec.hooks_json, "{"));
        try testing.expect(std.mem.indexOf(u8, spec.hooks_json, "PreToolUse") != null);
        // Declaring hooks makes the skill non-safe-only (it runs author commands).
        try testing.expect(!hasOnlySafeProperties(&spec));
    }

    // A skill with no hooks key -> empty hooks_json, still safe-only.
    {
        const raw = "---\nname: plain\ndescription: d\n---\nbody\n";
        var spec = try parse(alloc, raw, "plain", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expectEqualStrings("", spec.hooks_json);
        try testing.expect(hasOnlySafeProperties(&spec));
    }

    // A non-object hooks value degrades to empty rather than faulting.
    {
        const raw = "---\nname: bad\ndescription: d\nhooks: notjson\n---\nbody\n";
        var spec = try parse(alloc, raw, "bad", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expectEqualStrings("", spec.hooks_json);
    }
}

test "a nested YAML hooks block is read, not only the inline-JSON spelling" {
    const alloc = testing.allocator;
    const hook_config = @import("hook_config.zig");

    // This is the spelling the public docs show, and the only one an author
    // writing YAML would reach for. It used to parse to "" -- `getValue`
    // returns the empty remainder of the `hooks:` line -- so
    // `hooksSettingsJson` returned null and the hooks silently never ran.
    const raw =
        \\---
        \\name: guarded
        \\description: d
        \\hooks:
        \\  PreToolUse:
        \\    - matcher: "Bash"
        \\      hooks:
        \\        - type: command
        \\          command: ./pre.sh
        \\          timeout: 7
        \\---
        \\body
        \\
    ;
    var spec = try parse(alloc, raw, "guarded", .workspace, "/p");
    defer spec.deinit(alloc);
    try testing.expect(spec.hooks_json.len > 0);

    // ...and it reaches the hook engine in the same shape the inline form does.
    const settings = (try hooksSettingsJson(alloc, &spec)).?;
    defer alloc.free(settings);
    var parsed = try hook_config.parse(alloc, settings);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.defs.len);
    try testing.expectEqualStrings("Bash", parsed.defs[0].matcher);
    try testing.expectEqualStrings("./pre.sh", parsed.defs[0].body);
    try testing.expectEqual(@as(?u32, 7), parsed.defs[0].timeout_s);
}

test "jsonObjectAlloc: both spellings in, everything that is not an object out" {
    const alloc = testing.allocator;

    const cases = [_]struct { fm: []const u8, want_object: bool }{
        // Inline JSON, unchanged from before.
        .{ .fm = "hooks: {\"PreToolUse\":[]}\n", .want_object = true },
        // An indented block.
        .{ .fm = "hooks:\n  PreToolUse:\n    - matcher: \"*\"\n", .want_object = true },
        // Absent.
        .{ .fm = "name: x\n", .want_object = false },
        // Present but a scalar: not an object, so nothing to wrap.
        .{ .fm = "hooks: notjson\n", .want_object = false },
        // A block that converts to a SEQUENCE, not a mapping. Fail-closed:
        // these entries name commands to spawn, so a shape the hook parser
        // cannot read is treated as "no hooks", never half-read.
        .{ .fm = "hooks:\n  - PreToolUse\n  - PostToolUse\n", .want_object = false },
    };
    for (cases) |c| {
        const got = try jsonObjectAlloc(alloc, c.fm, "hooks");
        defer alloc.free(got);
        try testing.expectEqual(c.want_object, got.len > 0);
        if (c.want_object) try testing.expect(got[0] == '{');
    }
}

test "skills-11: hooksSettingsJson wraps the block and parses via hook_config" {
    const alloc = testing.allocator;
    const hook_config = @import("hook_config.zig");

    const raw =
        "---\nname: guarded\ndescription: d\n" ++
        "hooks: {\"PreToolUse\":[{\"matcher\":\"Bash(*)\",\"hooks\":[{\"type\":\"command\",\"command\":\"./pre.sh\",\"timeout\":3}]}]}\n" ++
        "---\nbody\n";
    var spec = try parse(alloc, raw, "guarded", .workspace, "/p");
    defer spec.deinit(alloc);

    const settings = (try hooksSettingsJson(alloc, &spec)).?;
    defer alloc.free(settings);
    try testing.expect(std.mem.startsWith(u8, settings, "{\"hooks\":"));

    // The wrapped settings object parses into a HookDef via the existing engine.
    var parsed = try hook_config.parse(alloc, settings);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.defs.len);
    try testing.expectEqualStrings("Bash(*)", parsed.defs[0].matcher);
    try testing.expectEqualStrings("./pre.sh", parsed.defs[0].body);
    try testing.expectEqual(@as(?u32, 3), parsed.defs[0].timeout_s);

    // A hooks-free skill yields null (no settings to wrap).
    var plain = try parse(alloc, "---\nname: p\ndescription: d\n---\nb\n", "p", .workspace, "/p");
    defer plain.deinit(alloc);
    try testing.expect((try hooksSettingsJson(alloc, &plain)) == null);
}

test "skills-11: clone round-trips hooks_json" {
    const alloc = testing.allocator;
    const raw =
        "---\nname: g\ndescription: d\n" ++
        "hooks: {\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"./s.sh\"}]}]}\n" ++
        "---\nb\n";
    var spec = try parse(alloc, raw, "g", .workspace, "/p");
    defer spec.deinit(alloc);
    var copy = try clone(alloc, &spec);
    defer copy.deinit(alloc);
    try testing.expectEqualStrings(spec.hooks_json, copy.hooks_json);
}

test "bundled-skills-17: parse reads disallowed-tools, argument-hint, and metadata frontmatter" {
    const alloc = testing.allocator;

    // Dashed spellings, plus a metadata JSON object.
    {
        const raw =
            "---\nname: guarded\ndescription: d\n" ++
            "disallowed-tools: Write, Edit\nargument-hint: [--fix] [<pr#>|<branch>|<path>]\n" ++
            "metadata: {\"catalog\":\"security\"}\n" ++
            "---\nbody\n";
        var spec = try parse(alloc, raw, "guarded", .workspace, "/p");
        defer spec.deinit(alloc);

        try testing.expectEqual(@as(usize, 2), spec.disallowed_tools.len);
        try testing.expectEqualStrings("Write", spec.disallowed_tools[0]);
        try testing.expectEqualStrings("Edit", spec.disallowed_tools[1]);
        try testing.expectEqualStrings("[--fix] [<pr#>|<branch>|<path>]", spec.argument_hint);
        try testing.expect(std.mem.indexOf(u8, spec.metadata_json, "catalog") != null);
        // A tool deny-list is a non-safe property, same family as allowed-tools.
        try testing.expect(!hasOnlySafeProperties(&spec));
    }

    // camelCase spellings resolve the same way.
    {
        const raw = "---\nname: g2\ndescription: d\ndisallowedTools: Bash\nargumentHint: <target>\n---\nb\n";
        var spec = try parse(alloc, raw, "g2", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expectEqual(@as(usize, 1), spec.disallowed_tools.len);
        try testing.expectEqualStrings("Bash", spec.disallowed_tools[0]);
        try testing.expectEqualStrings("<target>", spec.argument_hint);
    }

    // Absent fields degrade to empty, and stay safe.
    {
        const raw = "---\nname: plain\ndescription: d\n---\nb\n";
        var spec = try parse(alloc, raw, "plain", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expectEqual(@as(usize, 0), spec.disallowed_tools.len);
        try testing.expectEqualStrings("", spec.argument_hint);
        try testing.expectEqualStrings("", spec.metadata_json);
        try testing.expect(hasOnlySafeProperties(&spec));
    }

    // A non-object metadata value degrades to empty rather than faulting.
    {
        const raw = "---\nname: bad\ndescription: d\nmetadata: notjson\n---\nb\n";
        var spec = try parse(alloc, raw, "bad", .workspace, "/p");
        defer spec.deinit(alloc);
        try testing.expectEqualStrings("", spec.metadata_json);
    }
}

test "bundled-skills-17: clone round-trips disallowed_tools/argument_hint/metadata_json" {
    const alloc = testing.allocator;
    const raw =
        "---\nname: g\ndescription: d\ndisallowed-tools: Write\nargument-hint: <x>\n" ++
        "metadata: {\"k\":\"v\"}\n---\nb\n";
    var spec = try parse(alloc, raw, "g", .workspace, "/p");
    defer spec.deinit(alloc);
    var copy = try clone(alloc, &spec);
    defer copy.deinit(alloc);
    try testing.expectEqual(spec.disallowed_tools.len, copy.disallowed_tools.len);
    try testing.expectEqualStrings(spec.disallowed_tools[0], copy.disallowed_tools[0]);
    try testing.expectEqualStrings(spec.argument_hint, copy.argument_hint);
    try testing.expectEqualStrings(spec.metadata_json, copy.metadata_json);
}

test "bundled-skills-03/226: makeBuiltin threads opts into the produced SkillSpec" {
    const alloc = testing.allocator;
    const tools = [_][]const u8{ "Read", "Grep", "Glob" };
    var spec = try makeBuiltin(alloc, "debug", "diagnose the session", "do it", &.{}, .{
        .when_to_use = "when logs need inspecting",
        .argument_hint = "[topic]",
        .allowed_tools = &tools,
        .user_invocable = true,
        .disable_model_invocation = true,
        .model = "opus",
        .effort = "high",
        .context = .fork,
    });
    defer spec.deinit(alloc);

    try testing.expectEqualStrings("when logs need inspecting", spec.when_to_use);
    try testing.expectEqualStrings("[topic]", spec.argument_hint);
    try testing.expectEqual(@as(usize, 3), spec.allowed_tools.len);
    try testing.expectEqualStrings("Read", spec.allowed_tools[0]);
    try testing.expectEqualStrings("Grep", spec.allowed_tools[1]);
    try testing.expectEqualStrings("Glob", spec.allowed_tools[2]);
    try testing.expect(spec.disable_model_invocation);
    try testing.expectEqualStrings("opus", spec.model);
    try testing.expectEqualStrings("high", spec.effort);
    try testing.expectEqual(SkillContext.fork, spec.context);

    // An unset opts field keeps makeBuiltin's original defaults.
    var plain = try makeBuiltin(alloc, "plain", "d", "do it", &.{}, .{});
    defer plain.deinit(alloc);
    try testing.expectEqualStrings("", plain.when_to_use);
    try testing.expectEqual(@as(usize, 0), plain.allowed_tools.len);
    try testing.expect(!plain.disable_model_invocation);
    try testing.expect(plain.user_invocable);
}

test "skills-13: parse reads the aliases comma list; matchesNameOrAlias matches canonical name and any alias" {
    const alloc = testing.allocator;

    // A skill declaring two aliases.
    const raw = "---\nname: commit\ndescription: make a commit\naliases: cmt, ci\n---\nbody\n";
    var spec = try parse(alloc, raw, "commit", .workspace, "/p");
    defer spec.deinit(alloc);

    try testing.expectEqual(@as(usize, 2), spec.aliases.len);
    try testing.expectEqualStrings("cmt", spec.aliases[0]);
    try testing.expectEqualStrings("ci", spec.aliases[1]);

    // Canonical name and either alias match (case-insensitively); a stranger does not.
    try testing.expect(matchesNameOrAlias(&spec, "commit"));
    try testing.expect(matchesNameOrAlias(&spec, "COMMIT"));
    try testing.expect(matchesNameOrAlias(&spec, "ci"));
    try testing.expect(matchesNameOrAlias(&spec, "CMT"));
    try testing.expect(!matchesNameOrAlias(&spec, "deploy"));

    // Declaring aliases is a safe property (it does not run code).
    try testing.expect(hasOnlySafeProperties(&spec));
}

test "skills-13: a skill with no aliases yields an empty list and matches only its name" {
    const alloc = testing.allocator;
    var spec = try parse(alloc, "---\nname: plain\ndescription: d\n---\nb\n", "plain", .workspace, "/p");
    defer spec.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), spec.aliases.len);
    try testing.expect(matchesNameOrAlias(&spec, "plain"));
    try testing.expect(!matchesNameOrAlias(&spec, "x"));
}

test "skills-13: makeBuiltin stores aliases and clone round-trips them" {
    const alloc = testing.allocator;
    const aliases = [_][]const u8{ "cmt", "ci" };
    var spec = try makeBuiltin(alloc, "commit", "make a commit", "do it", &aliases, .{});
    defer spec.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), spec.aliases.len);
    try testing.expect(matchesNameOrAlias(&spec, "ci"));

    var copy = try clone(alloc, &spec);
    defer copy.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), copy.aliases.len);
    try testing.expectEqualStrings("cmt", copy.aliases[0]);
    try testing.expectEqualStrings("ci", copy.aliases[1]);
}

test "parseBool and parseContext defaults" {
    try testing.expect(parseBool("true", false));
    try testing.expect(!parseBool("no", true));
    try testing.expect(parseBool(null, true));
    try testing.expectEqual(SkillContext.fork, parseContext("fork"));
    try testing.expectEqual(SkillContext.inline_skill, parseContext(null));
    try testing.expectEqual(SkillContext.inline_skill, parseContext("inline"));
}

test "restrictionView carries only the three restriction fields and owns nothing" {
    var name = "notools".*;
    var tool = "Bash".*;
    var disallowed = [_][]u8{&tool};
    const view = restrictionView(&name, &.{}, &disallowed);

    try std.testing.expectEqualStrings("notools", view.name);
    try std.testing.expectEqual(@as(usize, 0), view.allowed_tools.len);
    try std.testing.expectEqual(@as(usize, 1), view.disallowed_tools.len);
    try std.testing.expectEqualStrings("Bash", view.disallowed_tools[0]);
    // Every other string field is empty, so nothing downstream mistakes the
    // view for a loadable skill -- and there is nothing to free.
    try std.testing.expectEqual(@as(usize, 0), view.prompt.len);
    try std.testing.expectEqual(@as(usize, 0), view.description.len);
    try std.testing.expectEqual(@as(usize, 0), view.source_path.len);
}
