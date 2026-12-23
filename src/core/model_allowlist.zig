//! availableModels allowlist enforcement gate.
//!
//! Ported from the reference project's `modelAllowlist.ts`
//! (`isModelAllowed`, modelAllowlist.ts:100-170) and the pre-API-call check
//! (`validateModel.ts:31-36`). Gates a user-specified model against the
//! configured `availableModels` allowlist with three matching tiers before any
//! API call is made.
//!
//! Tier order (mirrors the reference exactly):
//!   1. Direct match     - the resolved model id equals an allowlist entry.
//!   2. Family wildcard   - a bare family alias entry (opus/sonnet/haiku) allows
//!      any model in that family, UNLESS the family has been narrowed by a more
//!      specific same-family entry in the same allowlist.
//!   3. Version prefix    - an entry like `opus-4-5` or `claude-opus-4-5` matches
//!      any build (`claude-opus-4-5-20251101`) at a `-` segment boundary. It must
//!      NOT match `opus-4-50` (segment-boundary, not raw startsWith).
//!
//! Bidirectional alias resolution: an input alias (e.g. `opus`) resolves to its
//! concrete id and is checked against the list; a list alias likewise resolves so
//! a concrete input id is matched against a family default.
//!
//! Deviation from the reference (documented in the project wiki): zcode stores
//! `available_models` as a single string. An EMPTY or unset string is treated as
//! "no allowlist" (allow all) to preserve zcode's historical behavior, rather
//! than the reference's `length === 0 -> block all`. An explicitly non-empty
//! allowlist enforces the tiers above.
//!
//! ## Constraint, not refusal
//!
//! The tiers above answer "is this model allowed". What a caller does with the
//! answer depends on WHERE the model came from, and there are two shapes:
//!
//!   - A **selection** -- `--model`, `default_model`, settings.json's `model`,
//!     an agent definition's `model:` field, the model Claude passes with an
//!     Agent call. `availableModels` is documented as a constraint on these:
//!     "a model outside it can't be selected". So the selection is narrowed to
//!     a listed model (`constrain` / `firstPermittedWith`) and the run
//!     continues; it is not an error, because nothing the operator or the
//!     model did was invalid -- the policy simply decides.
//!   - A model that reached the pre-call gate anyway, with
//!     `enforceAvailableModels` off. That is the one path the docs leave open
//!     ("with the default prefix matching, this doesn't touch the Default
//!     option on its own; pair it with enforceAvailableModels for that"), and
//!     `agent_history.callModel` refuses it rather than guessing -- see the
//!     gate there for why `enforceAvailableModels` turns that refusal into a
//!     constraint.
//!
//! Both shapes share one ordering rule, because the allowlist compares NAMES
//! and the wire carries IDS: resolve the alias first, then constrain, then
//! wire. A gate placed before alias resolution approves `sonnet` and ships a
//! model id nobody checked.

const std = @import("std");
const model_alias = @import("model_alias.zig");

/// The three model families that participate in wildcard matching.
const FAMILIES = [_][]const u8{ "opus", "sonnet", "haiku" };

/// Parsed, lowercased allowlist entries. Owns its backing memory.
pub const Allowlist = struct {
    /// Lowercased entries (model ids only; any `:context` suffix dropped).
    entries: [][]u8,
    /// The same entries in the spelling the operator wrote, index-for-index
    /// with `entries`. Matching is case-insensitive, so `entries` is enough to
    /// answer "is this allowed"; `originals` exists for the other direction --
    /// `firstPermittedWith` has to hand a model id to a PROVIDER, and
    /// lowercasing an Azure deployment name or a hosted-model slug there would
    /// substitute an id the upstream does not have.
    originals: [][]u8,
    /// True when the source `available_models` string was empty/unset, meaning
    /// no restriction is enforced (allow all). Distinct from a list with zero
    /// usable entries after parsing (which also yields allow-all here, matching
    /// the documented zcode deviation).
    unset: bool,

    pub fn deinit(self: Allowlist, allocator: std.mem.Allocator) void {
        for (self.entries) |e| allocator.free(e);
        allocator.free(self.entries);
        for (self.originals) |e| allocator.free(e);
        allocator.free(self.originals);
    }
};

/// Trim surrounding single/double quotes from a token (mirrors the catalog
/// parser in repl_commands.zig so `available_models` is read the same way).
fn trimQuotes(s: []const u8) []const u8 {
    if (s.len >= 2) {
        const first = s[0];
        const last = s[s.len - 1];
        if ((first == '"' and last == '"') or (first == '\'' and last == '\'')) {
            return s[1 .. s.len - 1];
        }
    }
    return s;
}

/// Parse the raw `available_models` config string into a lowercased entry list.
///
/// The string is comma-separated, optionally bracketed (`[a, b]`), and each
/// entry may carry a `:context_window` suffix (e.g. `mymodel:8000`) which is
/// dropped for allowlist purposes. An empty/whitespace string yields an `unset`
/// allowlist (allow all). Caller owns the result via `Allowlist.deinit`.
pub fn parse(allocator: std.mem.Allocator, raw_models: []const u8) !Allowlist {
    var body = std.mem.trim(u8, raw_models, " \t\r\n");
    if (body.len == 0) {
        return .{
            .entries = try allocator.alloc([]u8, 0),
            .originals = try allocator.alloc([]u8, 0),
            .unset = true,
        };
    }
    if (body.len >= 2 and body[0] == '[' and body[body.len - 1] == ']') {
        body = body[1 .. body.len - 1];
    }

    var list = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (list.items) |e| allocator.free(e);
        list.deinit();
    }
    var originals = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (originals.items) |e| allocator.free(e);
        originals.deinit();
    }

    var parts = std.mem.splitScalar(u8, body, ',');
    while (parts.next()) |part_raw| {
        var token = trimQuotes(std.mem.trim(u8, part_raw, " \t\r\n"));
        if (token.len == 0) continue;

        // Drop a trailing `:context_window` suffix; the allowlist keys on ids.
        if (std.mem.lastIndexOfScalar(u8, token, ':')) |idx| {
            const maybe_id = std.mem.trim(u8, token[0..idx], " \t");
            const maybe_ctx = std.mem.trim(u8, token[idx + 1 ..], " \t");
            // Only treat it as id:context when the right side is all digits, to
            // avoid mangling ids that legitimately contain a colon.
            if (maybe_id.len > 0 and maybe_ctx.len > 0 and isAllDigits(maybe_ctx)) {
                token = maybe_id;
            }
        }

        // Room for both halves first, so neither list can end up holding an
        // entry whose twin failed to land -- the two are read index-for-index.
        try list.ensureUnusedCapacity(1);
        try originals.ensureUnusedCapacity(1);

        const lowered = try allocator.alloc(u8, token.len);
        errdefer allocator.free(lowered);
        for (token, 0..) |c, i| lowered[i] = std.ascii.toLower(c);
        const original = try allocator.dupe(u8, token);
        list.appendAssumeCapacity(lowered);
        originals.appendAssumeCapacity(original);
    }

    // A non-empty source string that parsed to zero usable entries is treated
    // as unset (allow all) per the documented zcode deviation.
    const unset = list.items.len == 0;
    const entries_owned = try list.toOwnedSlice();
    errdefer {
        for (entries_owned) |e| allocator.free(e);
        allocator.free(entries_owned);
    }
    return .{
        .entries = entries_owned,
        .originals = try originals.toOwnedSlice(),
        .unset = unset,
    };
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Returns the family name (opus/sonnet/haiku) the model belongs to, or null.
/// A model "belongs to" a family when its (lowercased) name contains the family
/// token as a `-` or boundary-delimited segment, so `claude-opus-4-6` is opus
/// but `opusplan` is not coerced into opus by substring.
fn familyOf(model_lower: []const u8) ?[]const u8 {
    for (FAMILIES) |fam| {
        if (modelBelongsToFamily(model_lower, fam)) return fam;
    }
    return null;
}

/// True if `model_lower` belongs to `family`. Matches the bare alias exactly, or
/// the family token appearing as a hyphen-delimited segment (e.g. `opus` inside
/// `claude-opus-4-6`).
fn modelBelongsToFamily(model_lower: []const u8, family: []const u8) bool {
    if (std.mem.eql(u8, model_lower, family)) return true;
    // Find `family` bounded by `-` on both sides (or string ends).
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, model_lower, i, family)) |pos| {
        const before_ok = pos == 0 or model_lower[pos - 1] == '-';
        const end = pos + family.len;
        const after_ok = end == model_lower.len or model_lower[end] == '-';
        if (before_ok and after_ok) return true;
        i = pos + 1;
    }
    return false;
}

/// True if `entry` is one of the bare family aliases (opus/sonnet/haiku).
fn isModelFamilyAlias(entry: []const u8) bool {
    for (FAMILIES) |fam| {
        if (std.mem.eql(u8, entry, fam)) return true;
    }
    return false;
}

/// True if the allowlist contains a NON-alias entry that belongs to `family`,
/// i.e. the family has been narrowed by a specific build/version entry. When
/// narrowed, the bare family-alias wildcard no longer allows the whole family.
fn familyHasSpecificEntries(entries: [][]u8, family: []const u8) bool {
    for (entries) |e| {
        if (isModelFamilyAlias(e)) continue;
        if (modelBelongsToFamily(e, family)) return true;
    }
    return false;
}

/// Tier 3: version-prefix segment-boundary match. `prefix` matches `model` when
/// every `-`-delimited segment of `prefix` equals the corresponding leading
/// segment of `model`. So `opus-4-5` matches `claude-opus-4-5-20251101` (after
/// the `claude-` lead is accounted for) but NOT `opus-4-50`.
///
/// To tolerate the `claude-` lead, we look for `prefix` starting at a segment
/// boundary inside `model` and require it to END at a segment boundary too.
fn modelMatchesVersionPrefix(model: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return false;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, model, i, prefix)) |pos| {
        const before_ok = pos == 0 or model[pos - 1] == '-';
        const end = pos + prefix.len;
        const after_ok = end == model.len or model[end] == '-';
        if (before_ok and after_ok) return true;
        i = pos + 1;
    }
    return false;
}

/// Lowercase `s` into a freshly allocated buffer. Caller frees.
fn dupLower(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

/// Resolve a model string to its concrete lowercased id (alias + `[1m]`
/// stripped). Caller frees the returned slice.
///
/// Route-free `model_alias.resolve`, so the retired-Opus remap does NOT run
/// here: this function answers "which name is this", and the allowlist is a
/// narrowing rule, not a wire. If the remap ran, an `availableModels` entry
/// naming `claude-opus-4-1` would resolve to the current Opus and start
/// permitting a model the operator did not list -- an allowlist that widens
/// itself. Aliases still resolve on both sides, which is the matching the
/// allowlist is documented to do.
fn resolveLower(allocator: std.mem.Allocator, model: []const u8) ![]u8 {
    const resolved = try model_alias.resolve(allocator, model);
    defer resolved.deinit(allocator);
    // Strip a trailing [1m] if it survived (custom names carry it verbatim).
    var base = resolved.model;
    if (std.mem.endsWith(u8, base, "[1m]")) base = base[0 .. base.len - "[1m]".len];
    return dupLower(allocator, base);
}

/// Returns true if `model` is permitted by `allowlist`. An unset allowlist
/// allows everything. Otherwise the three tiers are evaluated against every
/// entry, with bidirectional alias resolution.
pub fn isAllowedWith(allocator: std.mem.Allocator, model: []const u8, allowlist: Allowlist) !bool {
    if (allowlist.unset) return true;
    if (allowlist.entries.len == 0) return true; // documented deviation: empty -> allow all

    const model_lower = try resolveLower(allocator, model);
    defer allocator.free(model_lower);

    const model_family = familyOf(model_lower);

    for (allowlist.entries) |entry| {
        // A bare family-alias entry (opus/sonnet/haiku) is handled solely as a
        // wildcard tier and short-circuits all other matching for that entry.
        // Otherwise its concrete resolution (e.g. opus -> claude-opus-4-6) would
        // leak through bidirectional/direct matching and defeat narrowing.
        if (isModelFamilyAlias(entry)) {
            // Tier 2: `opus` allows any opus model UNLESS the family is narrowed
            // by a specific same-family entry in the same allowlist.
            if (model_family) |fam| {
                if (std.mem.eql(u8, fam, entry) and !familyHasSpecificEntries(allowlist.entries, entry)) {
                    return true;
                }
            }
            continue;
        }

        // Tier 1: direct match against the entry as written.
        if (std.mem.eql(u8, entry, model_lower)) return true;

        // Bidirectional alias resolution: resolve the (non-alias) entry too and
        // direct-match. Covers a concrete-id entry vs an alias input and the
        // reverse where the input is concrete and the entry resolves to it.
        const entry_resolved = try resolveLower(allocator, entry);
        defer allocator.free(entry_resolved);
        if (std.mem.eql(u8, entry_resolved, model_lower)) return true;

        // Tier 3: version-prefix segment-boundary match.
        if (modelMatchesVersionPrefix(model_lower, entry)) return true;
    }

    return false;
}

/// Convenience: parse `raw_models` then check. Allocates and frees the parsed
/// allowlist internally.
pub fn isAllowed(allocator: std.mem.Allocator, model: []const u8, raw_models: []const u8) !bool {
    const allowlist = try parse(allocator, raw_models);
    defer allowlist.deinit(allocator);
    return isAllowedWith(allocator, model, allowlist);
}

/// The model a selection outside the allowlist is constrained TO: the first
/// listed entry, as a concrete id. Caller owns the result.
///
/// The first pass prefers an entry's alias resolution, because a bare family
/// alias (`opus`) is a client-side shorthand and not a model id any provider
/// knows -- substituting it verbatim would trade a refused model for an
/// unknown one. The resolution is re-checked against the list so a narrowed
/// family (`["opus","opus-4-5"]`, where `opus` no longer permits the current
/// Opus) does not hand back a model its own allowlist rejects.
///
/// The second pass is for exactly that narrowed case: take the first entry
/// that is already a concrete id. A list of nothing but a narrowed family
/// alias has no permitted model to name, and null says so -- the caller then
/// leaves the selection alone and the pre-call gate in `agent_history` refuses
/// it, which is the fail-closed answer.
pub fn firstPermittedWith(allocator: std.mem.Allocator, allowlist: Allowlist) !?[]u8 {
    if (allowlist.unset) return null;
    for (allowlist.originals) |original| {
        const resolved = model_alias.resolve(allocator, original) catch continue;
        if (isAllowedWith(allocator, resolved.model, allowlist)) |ok| {
            if (ok) return resolved.model;
        } else |_| {}
        resolved.deinit(allocator);
    }
    for (allowlist.entries, allowlist.originals) |entry, original| {
        if (isModelFamilyAlias(entry)) continue;
        return try allocator.dupe(u8, original);
    }
    return null;
}

/// `availableModels` as a constraint on SELECTION rather than a refusal.
///
/// Documented as "A managed list constrains /model, --model, and the model key
/// in a developer's own files; a model outside it can't be selected" -- so a
/// model outside the list does not take effect, and the session continues on a
/// listed one. Returns the owned replacement when `requested` is outside the
/// list, or null when it stands as asked (including when no allowlist is
/// configured, which is the overwhelmingly common case).
///
/// `requested` must already be alias-resolved: an allowlist cannot constrain a
/// name it cannot compare, and the whole point of the gate is that the value
/// it approves is the value that reaches the wire. Every caller therefore runs
/// `model_alias` first -- resolve, then constrain, then wire.
pub fn constrain(
    allocator: std.mem.Allocator,
    requested: []const u8,
    raw_models: []const u8,
) !?[]u8 {
    if (std.mem.trim(u8, raw_models, " \t\r\n").len == 0) return null;
    const allowlist = try parse(allocator, raw_models);
    defer allowlist.deinit(allocator);
    if (allowlist.unset or allowlist.entries.len == 0) return null;
    if (try isAllowedWith(allocator, requested, allowlist)) return null;

    const picked = (try firstPermittedWith(allocator, allowlist)) orelse return null;
    if (std.mem.eql(u8, picked, requested)) {
        allocator.free(picked);
        return null;
    }
    return picked;
}

/// What the pre-call gate does with a model that reached it.
pub const WireDecision = union(enum) {
    /// The requested model is permitted; put it on the request unchanged.
    allow,
    /// Put this model on the request instead. Caller owns the slice.
    narrow: []u8,
    /// Make no request.
    refuse,
};

/// The policy for a model arriving at the wire, as opposed to a model being
/// selected. Lives here rather than inline in `agent_history.callModel` so the
/// decision is testable without a provider, and so the two keys' division of
/// labour is written once.
///
/// A model reaching this point outside the list means it did not pass one of
/// the selection gates (see `constrain`), and the keys part ways there:
///
///   - `availableModels` alone -> `.refuse`. "With the default prefix matching,
///     this doesn't touch the Default option on its own", so this gate cannot
///     tell an escaped selection from the one path the policy deliberately
///     leaves open, and substituting a model on a guess is not a decision to
///     make on the operator's behalf.
///   - `enforceAvailableModels` -> `.narrow`, because "pair it with
///     enforceAvailableModels for that" closes exactly that opening, and
///     narrowing keeps the session working instead of ending it.
///
/// This gate decides the model the request is BUILT with. One transform still
/// runs after it -- `modelOverrides`, applied by the provider adapter's body
/// writer -- so "nothing outside the list reaches a provider" needs that map
/// covered too, and it is covered where the map is merged rather than here:
/// `config_parse.constrainModelOverridesToAllowlist` drops an entry whose
/// target an enforced allowlist does not permit. Re-checking after the map
/// here instead was rejected: this function would then have to decide whether
/// to also suppress the map for the one request it narrowed, and a policy that
/// holds for the whole process is the one an administrator can verify.
///
/// `.refuse` is also the answer when the key is on but the list names no model
/// that could be substituted (see `firstPermittedWith`): enforcement that
/// cannot find a permitted model must fail closed, never fall back to the
/// unlisted one.
pub fn decideForWire(
    allocator: std.mem.Allocator,
    requested: []const u8,
    raw_models: []const u8,
    enforce: bool,
) !WireDecision {
    if (try isAllowed(allocator, requested, raw_models)) return .allow;
    if (!enforce) return .refuse;
    if (try constrain(allocator, requested, raw_models)) |picked| return .{ .narrow = picked };
    return .refuse;
}

/// Say on stderr that a model selection was narrowed by the allowlist. An
/// administrator who deploys `availableModels` needs the substitution to be
/// visible from the session, not inferred from a bill -- and a developer whose
/// `--model` quietly stopped taking effect has no other way to find out.
pub fn warnConstrained(requested: []const u8, picked: []const u8) void {
    @import("std_io.zig").stderrWriter().print(
        "zcode: model '{s}' is not in availableModels; using '{s}' instead\n",
        .{ requested, picked },
    ) catch {};
}

/// Say on stderr that a `modelOverrides` entry was dropped because its TARGET
/// is outside an enforced allowlist (see
/// `config_parse.constrainModelOverridesToAllowlist`). The administrator who
/// turned enforcement on and the administrator who wrote the map are not
/// always the same person, and a map entry that silently stopped applying has
/// no other symptom than a model id they did not expect on the wire.
pub fn warnDroppedOverride(model_id: []const u8, target: []const u8) void {
    @import("std_io.zig").stderrWriter().print(
        "zcode: ignoring modelOverrides '{s}' -> '{s}': enforceAvailableModels is on and the mapped id is not in availableModels; add it to the list to keep the mapping\n",
        .{ model_id, target },
    ) catch {};
}

const testing = std.testing;

test "unset available_models allows any model" {
    try testing.expect(try isAllowed(testing.allocator, "claude-opus-4-6", ""));
    try testing.expect(try isAllowed(testing.allocator, "anything", "   "));
    try testing.expect(try isAllowed(testing.allocator, "MyAzureDeployment", ""));
}

test "family alias opus allows opus model, denies sonnet" {
    try testing.expect(try isAllowed(testing.allocator, "claude-opus-4-6", "opus"));
    try testing.expect(!try isAllowed(testing.allocator, "claude-sonnet-4-6", "opus"));
}

test "family narrowed by specific entry denies the family default" {
    // ["opus","opus-4-5"]: claude-opus-4-6 denied (family narrowed), a
    // claude-opus-4-5-* allowed via the specific version prefix.
    try testing.expect(!try isAllowed(testing.allocator, "claude-opus-4-6", "opus,opus-4-5"));
    try testing.expect(try isAllowed(testing.allocator, "claude-opus-4-5-20251101", "opus,opus-4-5"));
}

test "an allowlist entry naming a retired Opus id does not widen to the current one" {
    // The retired-Opus remap is a wire rewrite, not a naming rule: if it ran
    // inside allowlist matching, an operator who listed exactly
    // `claude-opus-4-1-20250805` would silently start permitting whatever the
    // current Opus release is. An allowlist must not widen itself.
    try testing.expect(!try isAllowed(
        testing.allocator,
        model_alias.getDefaultOpusModel(),
        "claude-opus-4-1-20250805",
    ));
    // The entry still allows the id it actually names.
    try testing.expect(try isAllowed(
        testing.allocator,
        "claude-opus-4-1-20250805",
        "claude-opus-4-1-20250805",
    ));
}

test "full id exact match only" {
    try testing.expect(try isAllowed(testing.allocator, "claude-opus-4-6-20251101", "claude-opus-4-6-20251101"));
    try testing.expect(!try isAllowed(testing.allocator, "claude-opus-4-6-20251102", "claude-opus-4-6-20251101"));
}

test "version prefix matches build at segment boundary" {
    try testing.expect(try isAllowed(testing.allocator, "claude-opus-4-6-20251101", "opus-4-6"));
}

test "version prefix does not match across a non-boundary" {
    // opus-4-5 must NOT match opus-4-50.
    try testing.expect(!try isAllowed(testing.allocator, "claude-opus-4-50-20251101", "opus-4-5"));
}

test "bidirectional alias: list has alias, input is concrete id" {
    // Allowlist entry `opus` resolves to claude-opus-4-6 which is the input.
    try testing.expect(try isAllowed(testing.allocator, "claude-opus-4-6", "opus"));
    // Allowlist entry is concrete id, input is the alias.
    try testing.expect(try isAllowed(testing.allocator, "opus", "claude-opus-4-6"));
}

test "input alias denied when not in list" {
    try testing.expect(!try isAllowed(testing.allocator, "sonnet", "opus"));
}

test "parse drops context suffix" {
    const al = try parse(testing.allocator, "kimi-k2.5:8000, kimi-k2-thinking");
    defer al.deinit(testing.allocator);
    try testing.expect(!al.unset);
    try testing.expectEqual(@as(usize, 2), al.entries.len);
    try testing.expectEqualStrings("kimi-k2.5", al.entries[0]);
    try testing.expectEqualStrings("kimi-k2-thinking", al.entries[1]);
}

test "parse handles bracketed list" {
    const al = try parse(testing.allocator, "[opus, sonnet]");
    defer al.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), al.entries.len);
    try testing.expectEqualStrings("opus", al.entries[0]);
    try testing.expectEqualStrings("sonnet", al.entries[1]);
}

test "custom non-family model with explicit allowlist" {
    try testing.expect(try isAllowed(testing.allocator, "kimi-k2.5", "kimi-k2.5,kimi-k2-thinking"));
    try testing.expect(!try isAllowed(testing.allocator, "kimi-k2-other", "kimi-k2.5,kimi-k2-thinking"));
}

test "parse keeps the operator's spelling alongside the lowercased entry" {
    // Matching is case-insensitive, but a substitution has to reach a provider:
    // an Azure deployment name that came back lowercased would be a 404.
    const al = try parse(testing.allocator, "MyAzureDeployment, Kimi-K2.5:8000");
    defer al.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), al.entries.len);
    try testing.expectEqual(@as(usize, 2), al.originals.len);
    try testing.expectEqualStrings("myazuredeployment", al.entries[0]);
    try testing.expectEqualStrings("MyAzureDeployment", al.originals[0]);
    try testing.expectEqualStrings("Kimi-K2.5", al.originals[1]);
}

test "a selection outside the allowlist is narrowed to the listed model" {
    // The documented behaviour of `availableModels`: "a model outside it can't
    // be selected". The ask does not take effect; the listed model does.
    const picked = (try constrain(
        testing.allocator,
        "claude-sonnet-4-5-20250929",
        "claude-3-5-haiku-20241022",
    )).?;
    defer testing.allocator.free(picked);
    try testing.expectEqualStrings("claude-3-5-haiku-20241022", picked);
}

test "a selection inside the allowlist stands, and no allowlist constrains nothing" {
    // Null means "keep what was asked for", so a configured-but-satisfied
    // policy costs the caller nothing.
    try testing.expect(try constrain(testing.allocator, "claude-3-5-haiku-20241022", "claude-3-5-haiku-20241022") == null);
    // An alias input against a family-alias entry: permitted, so unchanged.
    // The caller has already resolved it by the time it gets here, but the
    // bidirectional matching holds for the raw spelling too.
    try testing.expect(try constrain(testing.allocator, "haiku", "haiku,opus") == null);
    try testing.expect(try constrain(testing.allocator, model_alias.getDefaultHaikuModel(), "haiku,opus") == null);
    try testing.expect(try constrain(testing.allocator, "whatever-model", "") == null);
    try testing.expect(try constrain(testing.allocator, "whatever-model", "   ") == null);
}

test "the substitution is a concrete id, never a bare family alias" {
    // `opus` is a client-side shorthand; the Messages API does not know it. A
    // constraint that handed it to a provider would swap a refused model for an
    // unknown one.
    const picked = (try constrain(testing.allocator, "some-other-model", "opus")).?;
    defer testing.allocator.free(picked);
    try testing.expectEqualStrings(model_alias.getDefaultOpusModel(), picked);
    try testing.expect(try isAllowed(testing.allocator, picked, "opus"));
}

test "a narrowed family falls through to the concrete entry it was narrowed by" {
    // `["opus","opus-4-5"]` means "only the 4-5 builds": resolving `opus` here
    // yields the CURRENT Opus, which this very list rejects, so the
    // substitution must come from the specific entry instead.
    const picked = (try constrain(testing.allocator, "claude-sonnet-4-6", "opus,opus-4-5")).?;
    defer testing.allocator.free(picked);
    try testing.expectEqualStrings("opus-4-5", picked);
}

test "an allowlist that names no concrete model constrains to nothing" {
    // A list of one narrowed family alias permits no model it can name, and
    // inventing one would widen the policy. Null leaves the pre-call gate to
    // refuse, which is the fail-closed answer.
    const al = try parse(testing.allocator, "opus");
    defer al.deinit(testing.allocator);
    // Sanity: with a plain family alias there IS a permitted model.
    const ok = (try firstPermittedWith(testing.allocator, al)).?;
    testing.allocator.free(ok);

    // An unset allowlist has nothing to pick either.
    const empty = try parse(testing.allocator, "");
    defer empty.deinit(testing.allocator);
    try testing.expect(try firstPermittedWith(testing.allocator, empty) == null);
}

test "the preserved spelling is what a substitution hands the provider" {
    const picked = (try constrain(testing.allocator, "claude-opus-4-6", "MyAzureDeployment")).?;
    defer testing.allocator.free(picked);
    try testing.expectEqualStrings("MyAzureDeployment", picked);
}

test "the pre-call gate refuses without enforceAvailableModels and narrows with it" {
    const allowed = try decideForWire(testing.allocator, "claude-3-5-haiku-20241022", "claude-3-5-haiku-20241022", false);
    try testing.expect(allowed == .allow);

    // No allowlist at all: every model is permitted, and the key is moot.
    try testing.expect(try decideForWire(testing.allocator, "anything", "", true) == .allow);
    try testing.expect(try decideForWire(testing.allocator, "anything", "", false) == .allow);

    // A list on its own is documented not to touch the path that reaches here,
    // so the gate must not guess -- it fails closed.
    try testing.expect(try decideForWire(testing.allocator, "claude-opus-4-6", "claude-3-5-haiku-20241022", false) == .refuse);

    // `enforceAvailableModels` is the key that closes that opening.
    const narrowed = try decideForWire(testing.allocator, "claude-opus-4-6", "claude-3-5-haiku-20241022", true);
    try testing.expect(narrowed == .narrow);
    defer testing.allocator.free(narrowed.narrow);
    try testing.expectEqualStrings("claude-3-5-haiku-20241022", narrowed.narrow);
}

test "enforcement narrows to a listed build even when the family is narrowed" {
    // `["opus","opus-4-5"]` means "only the 4-5 builds". Both the current Opus
    // (which `opus` resolves to, and which this list therefore rejects) and a
    // Sonnet have to land on the one entry that names a real build -- a gate
    // that substituted the bare `opus` would have sent an alias to the API.
    for ([_][]const u8{ "claude-sonnet-4-6", model_alias.getDefaultOpusModel() }) |requested| {
        const narrowed = try decideForWire(testing.allocator, requested, "opus,opus-4-5", true);
        try testing.expect(narrowed == .narrow);
        defer testing.allocator.free(narrowed.narrow);
        try testing.expectEqualStrings("opus-4-5", narrowed.narrow);
    }
}
