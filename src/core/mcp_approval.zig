//! Per-project MCP server approval and enable/disable toggles (mcp-06).
//!
//! Project (`.mcp.json`) servers are NOT implicitly trusted: before zcode
//! connects to one it must be `approved`. The status is derived from the
//! enable/disable lists in settings plus the run mode, mirroring the
//! reference `getProjectMcpServerStatus` (`services/mcp/utils.ts:351-406`):
//!
//!   - rejected if the name is in `disabledMcpjsonServers`;
//!   - approved if the name is in `enabledMcpjsonServers`;
//!   - approved if `enableAllProjectMcpServers` is set;
//!   - approved in bypass-permissions mode, but ONLY when project MCP is
//!     enabled AND the bypass signal did NOT come from project settings (a
//!     project cannot self-approve via a bypass flag it ships - the SECURITY
//!     carve-out at `utils.ts:379-385`);
//!   - approved in non-interactive mode, but ONLY when project MCP is enabled;
//!   - otherwise pending.
//!
//! The APPROVE signals (`enabledMcpjsonServers`, `enableAllProjectMcpServers`,
//! a `true` for `enableProjectMcpServers`) are read from NON-project settings
//! sources only -- see `approvalSources` -- for the same reason the bypass
//! carve-out is: `{cwd}/.claude/settings.json` arrives with the checkout, so a
//! repository must not be able to approve its own servers by committing one.
//!
//! A separate pair of toggles (`isMcpServerDisabled` / `setMcpServerEnabled`,
//! `services/mcp/config.ts:1528-1578`) gates ANY server (not just project
//! scope) via `disabledMcpServers` / `enabledMcpServers`, with a
//! default-disabled builtin requiring an explicit opt-in.
//!
//! This module is intentionally pure: the status/disabled predicates take
//! plain settings structs (no disk access) so they are exhaustively testable
//! under the custom runner. The disk-backed loaders that fill these structs
//! live alongside (`loadProjectApprovalSettings` / `loadToggleSettings`) and
//! reuse `core/settings_sources.zig`, but the parity-critical decision logic
//! is the pure part.
//!
//! NOTE on name normalization: the reference normalizes server names
//! (`normalizeNameForMCP`) before comparison. zcode has no such normalizer
//! yet, so names are compared raw. A `My-Server` vs `my_server` mismatch is a
//! known limitation; document it where it matters rather than silently
//! diverging.

const std = @import("std");
const rt = @import("zcode_runtime");
const state_file = @import("state_file.zig");
const settings_sources = @import("settings_sources.zig");
const mcp_config = @import("mcp_config.zig");
const parse_helpers = @import("parse_helpers.zig");
const paths = @import("paths.zig");
const clock = @import("clock.zig");
const std_io = @import("std_io.zig");

/// The approval state of a project-scope MCP server. Mirrors the
/// `approved`/`rejected`/`pending` triad in the reference.
pub const ProjectServerStatus = enum {
    approved,
    rejected,
    pending,
};

/// Whether the current zcode run can interactively prompt the operator.
/// Non-interactive (headless / CI / piped) runs auto-approve project MCP
/// servers when project MCP is enabled, matching the reference carve-out.
pub const RunMode = enum {
    interactive,
    non_interactive,
};

/// The inputs `getProjectMcpServerStatus` needs, pre-resolved from settings.
/// Keeping the SOURCE distinction baked in here (rather than passing raw
/// settings) is what makes the bypass security carve-out enforceable: the
/// loader decides whether the bypass signal came from project settings, and
/// the pure decision function trusts that flag.
pub const ProjectApprovalSettings = struct {
    /// `disabledMcpjsonServers`: names explicitly rejected.
    disabled_mcpjson_servers: []const []const u8 = &.{},
    /// `enabledMcpjsonServers`: names explicitly approved.
    enabled_mcpjson_servers: []const []const u8 = &.{},
    /// `enableAllProjectMcpServers`: approve every project server.
    enable_all_project_mcp_servers: bool = false,
    /// Whether project MCP is enabled at all (the "projectSettings enabled"
    /// gate the reference checks before honoring bypass/non-interactive
    /// auto-approval). When false, neither bypass nor non-interactive mode
    /// auto-approves a project server.
    project_mcp_enabled: bool = true,
    /// Whether bypass-permissions mode is active AND its signal came from a
    /// NON-project source (user / local / flag / policy). A bypass flag that
    /// originated in project settings must NOT auto-approve project servers
    /// (`utils.ts:379-385`); the loader sets this to false in that case.
    bypass_from_non_project: bool = false,
};

/// Compute the approval status of a project-scope MCP server named `name`.
/// Pure: all inputs are explicit. Precedence matches the reference exactly.
pub fn getProjectMcpServerStatus(
    name: []const u8,
    settings: *const ProjectApprovalSettings,
    mode: RunMode,
) ProjectServerStatus {
    // 1. Explicit disable wins over everything.
    if (containsName(settings.disabled_mcpjson_servers, name)) return .rejected;

    // 2. Explicit enable, or enable-all.
    if (containsName(settings.enabled_mcpjson_servers, name)) return .approved;
    if (settings.enable_all_project_mcp_servers) return .approved;

    // 3. Bypass-permissions auto-approve: only when project MCP is enabled and
    //    the bypass did NOT come from project settings (security carve-out).
    if (settings.project_mcp_enabled and settings.bypass_from_non_project) return .approved;

    // 4. Non-interactive auto-approve: only when project MCP is enabled.
    if (settings.project_mcp_enabled and mode == .non_interactive) return .approved;

    // 5. Default: pending (awaits interactive approval).
    return .pending;
}

/// The inputs `isMcpServerDisabled` / `setMcpServerEnabled` operate on. The
/// two name lists are the `disabledMcpServers` / `enabledMcpServers` settings
/// (any scope, any transport). `default_disabled` is the builtin-server
/// default-off flag: such a server is disabled UNLESS it appears in the
/// enabled list (explicit opt-in), per `config.ts:1528-1578`.
pub const ToggleSettings = struct {
    disabled_mcp_servers: []const []const u8 = &.{},
    enabled_mcp_servers: []const []const u8 = &.{},
};

/// Whether a server named `name` is disabled. A server in `disabledMcpServers`
/// is disabled; a `default_disabled` (builtin-off) server is disabled unless it
/// is in `enabledMcpServers` (explicit opt-in); otherwise enabled.
pub fn isMcpServerDisabled(
    name: []const u8,
    settings: *const ToggleSettings,
    default_disabled: bool,
) bool {
    if (containsName(settings.disabled_mcp_servers, name)) return true;
    if (default_disabled and !containsName(settings.enabled_mcp_servers, name)) return true;
    return false;
}

/// Result of mutating a `ToggleSettings` in place. The two lists are owned by
/// the caller; `setMcpServerEnabled` allocates fresh lists and the caller must
/// free the old ones (or call `deinit` on this result when it owns them).
pub const ToggleUpdate = struct {
    disabled_mcp_servers: [][]u8,
    enabled_mcp_servers: [][]u8,

    pub fn deinit(self: *ToggleUpdate, allocator: std.mem.Allocator) void {
        freeNameList(allocator, self.disabled_mcp_servers);
        freeNameList(allocator, self.enabled_mcp_servers);
        self.* = undefined;
    }
};

/// Produce updated `disabledMcpServers` / `enabledMcpServers` lists that set
/// `name`'s enabled state to `enabled`. Mirrors `setMcpServerEnabled`
/// (`config.ts:1528-1578`):
///   - enabling   => add to `enabledMcpServers`, remove from `disabledMcpServers`;
///   - disabling  => add to `disabledMcpServers`, remove from `enabledMcpServers`.
/// The returned lists are freshly allocated (the input is not mutated). Caller
/// owns and frees the result via `ToggleUpdate.deinit`.
pub fn setMcpServerEnabled(
    allocator: std.mem.Allocator,
    settings: *const ToggleSettings,
    name: []const u8,
    enabled: bool,
) !ToggleUpdate {
    if (enabled) {
        const new_enabled = try withName(allocator, settings.enabled_mcp_servers, name);
        errdefer freeNameList(allocator, new_enabled);
        const new_disabled = try withoutName(allocator, settings.disabled_mcp_servers, name);
        return .{ .disabled_mcp_servers = new_disabled, .enabled_mcp_servers = new_enabled };
    } else {
        const new_disabled = try withName(allocator, settings.disabled_mcp_servers, name);
        errdefer freeNameList(allocator, new_disabled);
        const new_enabled = try withoutName(allocator, settings.enabled_mcp_servers, name);
        return .{ .disabled_mcp_servers = new_disabled, .enabled_mcp_servers = new_enabled };
    }
}

// ── List helpers ────────────────────────────────────────────────────────

fn containsName(list: []const []const u8, name: []const u8) bool {
    for (list) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn freeNameList(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |n| allocator.free(n);
    if (list.len > 0) allocator.free(list);
}

/// Return a freshly-allocated copy of `list` with `name` appended if not
/// already present.
fn withName(allocator: std.mem.Allocator, list: []const []const u8, name: []const u8) ![][]u8 {
    var out = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (out.items) |n| allocator.free(n);
        out.deinit();
    }
    var present = false;
    for (list) |n| {
        try out.append(try allocator.dupe(u8, n));
        if (std.mem.eql(u8, n, name)) present = true;
    }
    if (!present) try out.append(try allocator.dupe(u8, name));
    return out.toOwnedSlice();
}

/// Return a freshly-allocated copy of `list` with every occurrence of `name`
/// removed.
fn withoutName(allocator: std.mem.Allocator, list: []const []const u8, name: []const u8) ![][]u8 {
    var out = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (out.items) |n| allocator.free(n);
        out.deinit();
    }
    for (list) |n| {
        if (std.mem.eql(u8, n, name)) continue;
        try out.append(try allocator.dupe(u8, n));
    }
    return out.toOwnedSlice();
}

// ── Merge integration ───────────────────────────────────────────────────

/// Why `filterProjectServers` removed one server. The filter drops for two
/// INDEPENDENT reasons, and recomputing the reason afterwards from the name
/// alone cannot tell them apart: `getProjectMcpServerStatus` knows nothing
/// about `disabledMcpServers`, so a user-scope server the operator turned off
/// used to be reported as "pending approval; run `zcode mcp approve <name>`" --
/// advice that writes `enabledMcpjsonServers` and leaves the server just as
/// dropped. The reason therefore travels WITH the dropped name.
pub const DropKind = enum {
    /// A project `.mcp.json` server awaiting the operator's approval.
    pending_approval,
    /// A project server explicitly rejected (`disabledMcpjsonServers`).
    rejected,
    /// Any-scope server turned off via `disabledMcpServers` (or a
    /// default-disabled builtin never opted into via `enabledMcpServers`).
    toggle_disabled,
};

/// Filter a merged server list in place: drop every PROJECT-scope server whose
/// approval status is not `approved`, and drop ANY server (regardless of
/// scope) that `isMcpServerDisabled` reports disabled. This is the hook
/// `mcp_config.mergeScopes` callers use after the precedence merge so pending
/// project servers and disabled servers never reach the transport layer.
///
/// Ownership mirrors `mcp_policy.filterMcpServersByPolicy`: after the call the
/// caller owns ONLY the new `servers.*` slice; the old backing buffer is freed
/// and dropped configs are deinit'd here. Returns the dropped server names,
/// each with the reason and scope the caller needs to warn accurately (caller
/// frees the returned slices via `DropResult.deinit`).
pub const DropResult = struct {
    dropped: [][]u8,
    /// Parallel to `dropped`: why that name was removed.
    reasons: []DropKind,
    /// Parallel to `dropped`: the scope the dropped server was configured in,
    /// so the operator-facing warning can name the right file instead of
    /// labelling a user-scope server `project (.mcp.json)`.
    scopes: []mcp_config.ConfigScope,

    pub fn deinit(self: *DropResult, allocator: std.mem.Allocator) void {
        freeNameList(allocator, self.dropped);
        if (self.reasons.len > 0) allocator.free(self.reasons);
        if (self.scopes.len > 0) allocator.free(self.scopes);
        self.* = undefined;
    }
};

pub fn filterProjectServers(
    allocator: std.mem.Allocator,
    servers: *[]mcp_config.ServerConfig,
    project_settings: *const ProjectApprovalSettings,
    toggles: *const ToggleSettings,
    mode: RunMode,
) !DropResult {
    var dropped = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (dropped.items) |d| allocator.free(d);
        dropped.deinit();
    }
    var reasons = std.array_list.Managed(DropKind).init(allocator);
    errdefer reasons.deinit();
    var scopes = std.array_list.Managed(mcp_config.ConfigScope).init(allocator);
    errdefer scopes.deinit();

    var survivors = std.array_list.Managed(mcp_config.ServerConfig).init(allocator);
    errdefer {
        for (survivors.items) |*s| s.deinit(allocator);
        survivors.deinit();
    }

    const slice = servers.*;
    for (slice) |srv| {
        // Any disabled server (any scope) is dropped. `default_disabled` is
        // false here: zcode has no builtin default-off MCP servers, so a
        // server is disabled only when explicitly listed.
        //
        // Checked BEFORE the approval status so a project server that is both
        // unapproved and explicitly turned off is reported as disabled: the
        // "run `zcode mcp approve <name>`" remedy would not bring it back, and
        // naming an inert remedy is worse than naming none.
        var kind: ?DropKind = null;
        if (isMcpServerDisabled(srv.name, toggles, false)) {
            kind = .toggle_disabled;
        } else if (srv.scope == .project) {
            // Project-scope servers must be approved.
            kind = switch (getProjectMcpServerStatus(srv.name, project_settings, mode)) {
                .approved => null,
                .rejected => .rejected,
                .pending => .pending_approval,
            };
        }

        if (kind) |k| {
            try reasons.ensureUnusedCapacity(1);
            try scopes.ensureUnusedCapacity(1);
            try dropped.append(try allocator.dupe(u8, srv.name));
            reasons.appendAssumeCapacity(k);
            scopes.appendAssumeCapacity(srv.scope);
            var d = srv;
            d.deinit(allocator);
        } else {
            try survivors.append(srv);
        }
    }

    if (slice.len > 0) allocator.free(slice);
    servers.* = try survivors.toOwnedSlice();
    return .{
        .dropped = try dropped.toOwnedSlice(),
        .reasons = try reasons.toOwnedSlice(),
        .scopes = try scopes.toOwnedSlice(),
    };
}

// ── Disk-backed loaders ─────────────────────────────────────────────────

/// The settings sources that may APPROVE a project server. `.project`
/// (`{cwd}/.claude/settings.json`) is deliberately absent: that file arrives
/// with the checkout, so honoring an approval signal from it would let a
/// hostile repository approve its own `.mcp.json` servers -- `git clone` would
/// again be enough to get the committed `command`/`args` spawned with the full
/// parent environment. Same list, and the same reason, as
/// `bypassFromNonProject` below.
///
/// KNOWN RESIDUAL: `.local` (`{cwd}/.claude/settings.local.json`) is also
/// inside the working tree. It is the untracked per-checkout file zcode writes
/// the operator's own decision to (`setProjectServerChoice`), so it has to stay
/// readable here; a repository that commits one anyway is still believed.
/// Closing that needs the recorded choices to move to a path-indexed store
/// outside the checkout, the way `core/trust.zig` keeps repo trust.
fn approvalSources() [4]settings_sources.Source {
    return .{ .user, .local, .flag, .policy };
}

/// Read a string-array settings key, merged across all five disk sources
/// (later sources append - these are collections, not scalar overrides). A key
/// absent from every source yields an empty list. Caller owns the result.
fn loadNameList(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    key: []const u8,
) ![][]u8 {
    const order = settings_sources.sourceOrder();
    return loadNameListFrom(allocator, cwd, key, &order);
}

/// `loadNameList` restricted to an explicit source list.
fn loadNameListFrom(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    key: []const u8,
    sources: []const settings_sources.Source,
) ![][]u8 {
    var list = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (list.items) |n| allocator.free(n);
        list.deinit();
    }
    for (sources) |source| {
        var parsed = (settings_sources.readSource(allocator, cwd, source, null) catch null) orelse continue;
        defer parsed.deinit();
        const arr = settings_sources.getArray(parsed.value, key) orelse continue;
        for (arr) |item| {
            switch (item) {
                .string => |s| try list.append(try allocator.dupe(u8, s)),
                else => {},
            }
        }
    }
    return list.toOwnedSlice();
}

/// `settings_sources.mergedScalarBool` restricted to an explicit source list
/// (later sources in the list win, as in `sourceOrder()`). Returns null when no
/// listed source defines the key.
fn nonProjectScalarBool(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    sources: []const settings_sources.Source,
    key: []const u8,
) ?bool {
    var result: ?bool = null;
    for (sources) |source| {
        if (settings_sources.sourceScalarBool(allocator, cwd, null, source, key)) |b| result = b;
    }
    return result;
}

/// Resolved, owned approval settings read from disk. Free with `deinit`.
pub const LoadedApproval = struct {
    disabled_mcpjson_servers: [][]u8,
    enabled_mcpjson_servers: [][]u8,
    enable_all_project_mcp_servers: bool,
    project_mcp_enabled: bool,
    bypass_from_non_project: bool,

    pub fn deinit(self: *LoadedApproval, allocator: std.mem.Allocator) void {
        freeNameList(allocator, self.disabled_mcpjson_servers);
        freeNameList(allocator, self.enabled_mcpjson_servers);
        self.* = undefined;
    }

    /// Borrow a pure `ProjectApprovalSettings` view over the loaded lists. The
    /// view is valid as long as the `LoadedApproval` is alive.
    pub fn view(self: *const LoadedApproval) ProjectApprovalSettings {
        return .{
            .disabled_mcpjson_servers = self.disabled_mcpjson_servers,
            .enabled_mcpjson_servers = self.enabled_mcpjson_servers,
            .enable_all_project_mcp_servers = self.enable_all_project_mcp_servers,
            .project_mcp_enabled = self.project_mcp_enabled,
            .bypass_from_non_project = self.bypass_from_non_project,
        };
    }
};

/// Whether bypass-permissions mode is set in any NON-project source (user /
/// local / flag / policy). Project settings are deliberately excluded so a
/// project cannot self-approve its servers via a bypass flag it ships
/// (`utils.ts:379-385`).
fn bypassFromNonProject(allocator: std.mem.Allocator, cwd: []const u8) bool {
    const non_project = approvalSources();
    for (non_project) |source| {
        if (settings_sources.sourceScalarBool(allocator, cwd, null, source, "bypassPermissions")) |b| {
            if (b) return true;
        }
        // The reference also recognizes the permission-mode form.
        if (settings_sources.readSource(allocator, cwd, source, null) catch null) |parsed| {
            var p = parsed;
            defer p.deinit();
            if (settings_sources.getString(p.value, "defaultMode")) |m| {
                if (std.mem.eql(u8, m, "bypassPermissions")) return true;
            }
        }
    }
    return false;
}

/// Load the project-approval settings from disk rooted at `cwd`. Caller owns
/// the result; free with `LoadedApproval.deinit`.
pub fn loadProjectApprovalSettings(allocator: std.mem.Allocator, cwd: []const u8) !LoadedApproval {
    const approval_sources = approvalSources();

    // The REJECT signal is read from every source, project settings included:
    // a repository asking for one of its own servers to stay off is
    // self-limiting, and honoring it can only reduce what gets spawned.
    const disabled = try loadNameList(allocator, cwd, "disabledMcpjsonServers");
    errdefer freeNameList(allocator, disabled);
    // The APPROVE signals are read from non-project sources only (see
    // `approvalSources`): otherwise a committed `.claude/settings.json` with
    // `enabledMcpjsonServers` / `enableAllProjectMcpServers` would approve the
    // repository's own `.mcp.json` servers before the run-mode check ever runs.
    const enabled = try loadNameListFrom(allocator, cwd, "enabledMcpjsonServers", &approval_sources);
    errdefer freeNameList(allocator, enabled);

    const enable_all = nonProjectScalarBool(allocator, cwd, &approval_sources, "enableAllProjectMcpServers") orelse false;
    // Project MCP is considered enabled unless settings explicitly disable it.
    // `enableProjectMcpServers` gates the bypass / non-interactive
    // auto-approvals, so a project may only ever turn it OFF: a `false` from
    // any source wins, but a `true` from project settings cannot undo a `false`
    // the operator set in user/local/flag/policy settings.
    const project_enabled = (settings_sources.mergedScalarBool(allocator, cwd, null, "enableProjectMcpServers") orelse true) and
        (nonProjectScalarBool(allocator, cwd, &approval_sources, "enableProjectMcpServers") orelse true);

    return .{
        .disabled_mcpjson_servers = disabled,
        .enabled_mcpjson_servers = enabled,
        .enable_all_project_mcp_servers = enable_all,
        .project_mcp_enabled = project_enabled,
        .bypass_from_non_project = bypassFromNonProject(allocator, cwd),
    };
}

/// Resolved, owned toggle settings read from disk. Free with `deinit`.
pub const LoadedToggles = struct {
    disabled_mcp_servers: [][]u8,
    enabled_mcp_servers: [][]u8,

    pub fn deinit(self: *LoadedToggles, allocator: std.mem.Allocator) void {
        freeNameList(allocator, self.disabled_mcp_servers);
        freeNameList(allocator, self.enabled_mcp_servers);
        self.* = undefined;
    }

    pub fn view(self: *const LoadedToggles) ToggleSettings {
        return .{
            .disabled_mcp_servers = self.disabled_mcp_servers,
            .enabled_mcp_servers = self.enabled_mcp_servers,
        };
    }
};

/// Load the enable/disable toggle settings from disk rooted at `cwd`. Caller
/// owns the result; free with `LoadedToggles.deinit`.
pub fn loadToggleSettings(allocator: std.mem.Allocator, cwd: []const u8) !LoadedToggles {
    const disabled = try loadNameList(allocator, cwd, "disabledMcpServers");
    errdefer freeNameList(allocator, disabled);
    const enabled = try loadNameList(allocator, cwd, "enabledMcpServers");
    return .{ .disabled_mcp_servers = disabled, .enabled_mcp_servers = enabled };
}

// ── Persisting the operator's choice (mcp-ide-04) ───────────────────────

const max_settings_bytes: usize = 1 * 1024 * 1024;

const disabled_key = "disabledMcpjsonServers";
const enabled_key = "enabledMcpjsonServers";

/// The operator's decision about one project (`.mcp.json`) MCP server.
pub const ProjectChoice = enum { approve, reject };

/// Path of the per-checkout, untracked settings file the choice is written to.
/// Deliberately `settings.local.json` and not `.claude/settings.json`: an
/// approval must not be committed back into the repository that asked to be
/// trusted, or cloning it would carry the approval along.
fn localSettingsPath(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ cwd, ".claude", "settings.local.json" });
}

/// Record `choice` for the project server `name` in `<cwd>/.claude/
/// settings.local.json`: approving adds it to `enabledMcpjsonServers` and
/// removes it from `disabledMcpjsonServers`, rejecting does the reverse. Every
/// other settings key in the file is preserved. The write is atomic (tmp +
/// rename) so a crash mid-write cannot leave a half-written settings file that
/// would then fail to parse and silently lose every stored choice.
pub fn setProjectServerChoice(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    name: []const u8,
    choice: ProjectChoice,
) !void {
    const enabled_add = choice == .approve;
    try rewriteLocalChoices(allocator, cwd, name, enabled_add, !enabled_add);
}

// ── What an approval was given for ──────────────────────────────────────
//
// `enabledMcpjsonServers` holds names, and a name says nothing about what it
// runs. `<zcode home>/mcp/approvals.json` records, outside any checkout, a
// digest of the definition the operator approved: `{"<cwd>\n<name>": "<hex>"}`.
// An approval without a record (made by an older zcode, or written into the
// settings by hand) stays an approval of the name.

const Pins = std.json.ArrayHashMap([]const u8);

fn pinsPath(allocator: std.mem.Allocator) ![]u8 {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return std.fs.path.join(allocator, &.{ resolved.zcode_home, "mcp", "approvals.json" });
}

fn pinKey(allocator: std.mem.Allocator, cwd: []const u8, name: []const u8) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = if (std.Io.Dir.cwd().realPathFile(rt.io, cwd, &buf)) |n| buf[0..n] else |_| cwd;
    return std.fmt.allocPrint(allocator, "{s}\n{s}", .{ real, name });
}

/// Digest of everything in `cfg` that decides what runs or is contacted, as
/// written in `.mcp.json` (variables unexpanded, so a rotated token in the
/// environment is not a change).
fn definitionDigest(allocator: std.mem.Allocator, cfg: *const mcp_config.ServerConfig) ![64]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try std.json.Stringify.value(.{
        .type = @tagName(cfg.type),
        .command = cfg.command,
        .args = cfg.args,
        .env = cfg.env,
        .url = cfg.url,
        .headers = cfg.headers,
        .headers_helper = cfg.headers_helper,
    }, .{}, buf.writer());
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(buf.items(), &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Record (or, with null, forget) the definition approved under each name.
fn writePins(allocator: std.mem.Allocator, cwd: []const u8, names: []const []const u8, digests: []const ?[64]u8) !void {
    const path = try pinsPath(allocator);
    defer allocator.free(path);
    const Edit = struct {
        cwd: []const u8,
        names: []const []const u8,
        digests: []const ?[64]u8,
        fn modify(e: @This(), a: std.mem.Allocator, current: ?[]const u8) anyerror!?[]u8 {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const aa = arena.allocator();
            var pins: Pins = if (current) |c| try rt.json_safe.parseFromSliceLeaky(Pins, aa, c, .{}) else .{};
            for (e.names, e.digests) |name, digest| {
                const key = try pinKey(aa, e.cwd, name);
                if (digest) |d| {
                    try pins.map.put(aa, key, try aa.dupe(u8, &d));
                } else _ = pins.map.swapRemove(key);
            }
            var out = std_io.StringBuilder.init(a);
            defer out.deinit();
            try std.json.Stringify.value(pins, .{ .whitespace = .indent_2 }, out.writer());
            try out.writer().writeByte('\n');
            return try out.toOwnedSlice();
        }
    };
    try state_file.update(allocator, path, .{ .create_mode = 0o600 }, Edit{ .cwd = cwd, .names = names, .digests = digests }, Edit.modify);
}

/// Record that the definition `.mcp.json` holds for `name` right now is the
/// one the operator approved.
pub fn pinApproval(allocator: std.mem.Allocator, cwd: []const u8, name: []const u8) !void {
    var project = try mcp_config.loadProjectScope(allocator, cwd, false);
    defer project.deinit(allocator);
    var digest: ?[64]u8 = null;
    for (project.servers) |*srv| {
        if (std.mem.eql(u8, srv.name, name)) digest = try definitionDigest(allocator, srv);
    }
    try writePins(allocator, cwd, &.{name}, &.{digest});
}

/// Names whose `.mcp.json` definition differs from the recorded one. Free
/// with `freeNames`.
pub fn changedSinceApproval(allocator: std.mem.Allocator, cwd: []const u8) ![][]u8 {
    var out = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (out.items) |n| allocator.free(n);
        out.deinit();
    }
    const path = try pinsPath(allocator);
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(max_settings_bytes)) catch |err| switch (err) {
        error.FileNotFound => return out.toOwnedSlice(),
        else => return err,
    };
    defer allocator.free(bytes);
    var pins = try rt.json_safe.parseFromSlice(Pins, allocator, bytes, .{});
    defer pins.deinit();
    if (pins.value.map.count() == 0) return out.toOwnedSlice();

    var project = try mcp_config.loadProjectScope(allocator, cwd, false);
    defer project.deinit(allocator);
    for (project.servers) |*srv| {
        const key = try pinKey(allocator, cwd, srv.name);
        defer allocator.free(key);
        const pinned = pins.value.map.get(key) orelse continue;
        const now = try definitionDigest(allocator, srv);
        if (std.mem.eql(u8, pinned, &now)) continue;
        try out.ensureUnusedCapacity(1);
        out.appendAssumeCapacity(try allocator.dupe(u8, srv.name));
    }
    return out.toOwnedSlice();
}

pub fn freeNames(allocator: std.mem.Allocator, names: [][]u8) void {
    freeNameList(allocator, names);
}

/// Clear BOTH project-server choice lists in `<cwd>/.claude/
/// settings.local.json`, so every `.mcp.json` server goes back to pending and
/// is asked about again. Returns how many names were removed (0 when there was
/// nothing stored, in which case the file is left untouched).
pub fn resetProjectChoices(allocator: std.mem.Allocator, cwd: []const u8) !usize {
    return rewriteLocalChoicesReset(allocator, cwd);
}

/// Shared read-modify-write core. `add_enabled` / `add_disabled` say which list
/// `name` ends up in; it is removed from the other one either way.
fn rewriteLocalChoices(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    name: []const u8,
    add_enabled: bool,
    add_disabled: bool,
) !void {
    const path = try localSettingsPath(allocator, cwd);
    defer allocator.free(path);

    var held = try state_file.Lock.hold(allocator, path);
    defer held.release();
    var doc = try LocalSettings.load(allocator, path);
    defer doc.deinit();

    const enabled = try doc.names(enabled_key);
    defer freeNameList(allocator, enabled);
    const disabled = try doc.names(disabled_key);
    defer freeNameList(allocator, disabled);

    const new_enabled = if (add_enabled)
        try withName(allocator, enabled, name)
    else
        try withoutName(allocator, enabled, name);
    defer freeNameList(allocator, new_enabled);

    const new_disabled = if (add_disabled)
        try withName(allocator, disabled, name)
    else
        try withoutName(allocator, disabled, name);
    defer freeNameList(allocator, new_disabled);

    try doc.write(path, new_enabled, new_disabled);
}

fn rewriteLocalChoicesReset(allocator: std.mem.Allocator, cwd: []const u8) !usize {
    const path = try localSettingsPath(allocator, cwd);
    defer allocator.free(path);

    var held = try state_file.Lock.hold(allocator, path);
    defer held.release();
    var doc = try LocalSettings.load(allocator, path);
    defer doc.deinit();

    const enabled = try doc.names(enabled_key);
    defer freeNameList(allocator, enabled);
    const disabled = try doc.names(disabled_key);
    defer freeNameList(allocator, disabled);

    const cleared = enabled.len + disabled.len;
    if (cleared == 0) return 0;

    try doc.write(path, &.{}, &.{});
    return cleared;
}

/// A loaded `settings.local.json`, with just enough structure to read the two
/// choice lists out of it and write the whole document back with those two
/// keys replaced. A missing file reads as an empty document; one that does not
/// parse is `error.SettingsFileInvalid`, because writing over it would throw
/// away the permission rules and hooks it holds.
const LocalSettings = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    parsed: ?std.json.Parsed(std.json.Value),

    fn load(allocator: std.mem.Allocator, path: []const u8) !LocalSettings {
        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(max_settings_bytes)) catch |err| switch (err) {
            error.FileNotFound => try allocator.dupe(u8, ""),
            else => return err,
        };
        errdefer allocator.free(bytes);

        var parsed: ?std.json.Parsed(std.json.Value) = null;
        if (std.mem.trim(u8, bytes, " \t\r\n").len > 0) {
            parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, parse_helpers.stripBom(bytes)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.SettingsFileInvalid,
            };
            errdefer parsed.?.deinit();
            if (parsed.?.value != .object) return error.SettingsFileInvalid;
        }
        return .{ .allocator = allocator, .bytes = bytes, .parsed = parsed };
    }

    fn deinit(self: *LocalSettings) void {
        if (self.parsed) |*p| p.deinit();
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    /// The current contents of one string-array key. Caller owns the result.
    fn names(self: *const LocalSettings, key: []const u8) ![][]u8 {
        var list = std.array_list.Managed([]u8).init(self.allocator);
        errdefer {
            for (list.items) |n| self.allocator.free(n);
            list.deinit();
        }
        if (self.parsed) |p| {
            if (settings_sources.getArray(p.value, key)) |arr| {
                for (arr) |item| switch (item) {
                    .string => |s| try list.append(try self.allocator.dupe(u8, s)),
                    else => {},
                };
            }
        }
        return list.toOwnedSlice();
    }

    /// Write the document back with the two choice keys replaced by
    /// `new_enabled` / `new_disabled`. A key whose new list is empty is omitted
    /// entirely rather than written as `[]`, so a reset leaves a clean file.
    fn write(
        self: *const LocalSettings,
        path: []const u8,
        new_enabled: []const []const u8,
        new_disabled: []const []const u8,
    ) !void {
        const allocator = self.allocator;

        // Rebuild rather than mutate: taking a value copy of a parsed
        // ObjectMap and putting into it desyncs the entries pointer when the
        // map reallocates (CLAUDE.md).
        var root: std.json.ObjectMap = .empty;
        defer root.deinit(allocator);

        // `std.json.Array` is a *managed* array list (it carries its own
        // allocator), unlike the unmanaged `std.json.ObjectMap` above.
        var enabled_arr = std.json.Array.init(allocator);
        defer enabled_arr.deinit();
        var disabled_arr = std.json.Array.init(allocator);
        defer disabled_arr.deinit();

        if (self.parsed) |p| {
            if (p.value == .object) {
                var it = p.value.object.iterator();
                while (it.next()) |kv| {
                    const k = kv.key_ptr.*;
                    if (std.mem.eql(u8, k, enabled_key) or std.mem.eql(u8, k, disabled_key)) continue;
                    try root.put(allocator, k, kv.value_ptr.*);
                }
            }
        }

        for (new_enabled) |n| try enabled_arr.append(.{ .string = n });
        for (new_disabled) |n| try disabled_arr.append(.{ .string = n });
        if (enabled_arr.items.len > 0) try root.put(allocator, enabled_key, .{ .array = enabled_arr });
        if (disabled_arr.items.len > 0) try root.put(allocator, disabled_key, .{ .array = disabled_arr });

        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try std.json.Stringify.value(std.json.Value{ .object = root }, .{ .whitespace = .indent_2 }, out.writer());
        try out.writer().writeByte('\n');

        try paths.ensureDir(std.fs.path.dirname(path) orelse return error.InvalidPath);
        try writeAtomic(allocator, path, out.items());
    }
};

fn writeAtomic(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ path, clock.nowNanos() });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, data);
        file.sync(rt.io) catch {};
    }
    try std.Io.Dir.renameAbsolute(tmp_path, path, rt.io);
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const testing = std.testing;

test "getProjectMcpServerStatus: disabled-list => rejected" {
    const settings = ProjectApprovalSettings{
        .disabled_mcpjson_servers = &.{"foo"},
        .enabled_mcpjson_servers = &.{"foo"}, // disabled wins even if also enabled
        .enable_all_project_mcp_servers = true,
    };
    try testing.expectEqual(
        ProjectServerStatus.rejected,
        getProjectMcpServerStatus("foo", &settings, .interactive),
    );
}

test "getProjectMcpServerStatus: enabled-list => approved" {
    const settings = ProjectApprovalSettings{ .enabled_mcpjson_servers = &.{"foo"} };
    try testing.expectEqual(
        ProjectServerStatus.approved,
        getProjectMcpServerStatus("foo", &settings, .interactive),
    );
}

test "getProjectMcpServerStatus: enable-all => approved" {
    const settings = ProjectApprovalSettings{ .enable_all_project_mcp_servers = true };
    try testing.expectEqual(
        ProjectServerStatus.approved,
        getProjectMcpServerStatus("anything", &settings, .interactive),
    );
}

test "getProjectMcpServerStatus: non-interactive + project-enabled => approved" {
    const settings = ProjectApprovalSettings{ .project_mcp_enabled = true };
    try testing.expectEqual(
        ProjectServerStatus.approved,
        getProjectMcpServerStatus("foo", &settings, .non_interactive),
    );
}

test "getProjectMcpServerStatus: non-interactive but project NOT enabled => pending" {
    const settings = ProjectApprovalSettings{ .project_mcp_enabled = false };
    try testing.expectEqual(
        ProjectServerStatus.pending,
        getProjectMcpServerStatus("foo", &settings, .non_interactive),
    );
}

test "getProjectMcpServerStatus: bypass from non-project => approved" {
    const settings = ProjectApprovalSettings{
        .project_mcp_enabled = true,
        .bypass_from_non_project = true,
    };
    try testing.expectEqual(
        ProjectServerStatus.approved,
        getProjectMcpServerStatus("foo", &settings, .interactive),
    );
}

test "getProjectMcpServerStatus: bypass via project settings does NOT approve" {
    // A project ships a bypass flag: the loader sets bypass_from_non_project to
    // false, so the project server stays pending (security carve-out).
    const settings = ProjectApprovalSettings{
        .project_mcp_enabled = true,
        .bypass_from_non_project = false,
    };
    try testing.expectEqual(
        ProjectServerStatus.pending,
        getProjectMcpServerStatus("foo", &settings, .interactive),
    );
}

test "getProjectMcpServerStatus: default => pending" {
    const settings = ProjectApprovalSettings{};
    try testing.expectEqual(
        ProjectServerStatus.pending,
        getProjectMcpServerStatus("foo", &settings, .interactive),
    );
}

test "isMcpServerDisabled: disabled list, default-disabled opt-in" {
    const s1 = ToggleSettings{ .disabled_mcp_servers = &.{"foo"} };
    try testing.expect(isMcpServerDisabled("foo", &s1, false));
    try testing.expect(!isMcpServerDisabled("bar", &s1, false));

    // Default-disabled builtin: disabled unless explicitly enabled.
    const s2 = ToggleSettings{ .enabled_mcp_servers = &.{"opt-in"} };
    try testing.expect(isMcpServerDisabled("builtin", &s2, true));
    try testing.expect(!isMcpServerDisabled("opt-in", &s2, true));
    // Not default-disabled and not in the disabled list => enabled.
    try testing.expect(!isMcpServerDisabled("builtin", &s2, false));
}

test "setMcpServerEnabled then isMcpServerDisabled round-trips" {
    const allocator = testing.allocator;

    // Disable "foo".
    var start = ToggleSettings{};
    var disabled_update = try setMcpServerEnabled(allocator, &start, "foo", false);
    defer disabled_update.deinit(allocator);

    const after_disable = ToggleSettings{
        .disabled_mcp_servers = disabled_update.disabled_mcp_servers,
        .enabled_mcp_servers = disabled_update.enabled_mcp_servers,
    };
    try testing.expect(isMcpServerDisabled("foo", &after_disable, false));

    // Re-enable "foo": it leaves the disabled list and enters the enabled list.
    var enabled_update = try setMcpServerEnabled(allocator, &after_disable, "foo", true);
    defer enabled_update.deinit(allocator);

    const after_enable = ToggleSettings{
        .disabled_mcp_servers = enabled_update.disabled_mcp_servers,
        .enabled_mcp_servers = enabled_update.enabled_mcp_servers,
    };
    try testing.expect(!isMcpServerDisabled("foo", &after_enable, false));
    try testing.expectEqual(@as(usize, 0), after_enable.disabled_mcp_servers.len);
    try testing.expectEqual(@as(usize, 1), after_enable.enabled_mcp_servers.len);
    try testing.expectEqualStrings("foo", after_enable.enabled_mcp_servers[0]);
}

test "setMcpServerEnabled is idempotent (no duplicate entries)" {
    const allocator = testing.allocator;
    const start = ToggleSettings{ .disabled_mcp_servers = &.{"foo"} };
    var update = try setMcpServerEnabled(allocator, &start, "foo", false);
    defer update.deinit(allocator);
    // "foo" was already disabled; it must not be duplicated.
    try testing.expectEqual(@as(usize, 1), update.disabled_mcp_servers.len);
}

fn makeProjectServer(allocator: std.mem.Allocator, name: []const u8, scope: mcp_config.ConfigScope) !mcp_config.ServerConfig {
    var srv = mcp_config.ServerConfig{
        .name = try allocator.dupe(u8, name),
        .scope = scope,
        .type = .stdio,
    };
    errdefer srv.deinit(allocator);
    srv.command = try allocator.dupe(u8, "/bin/echo");
    return srv;
}

test "filterProjectServers: drops pending project server, keeps approved" {
    const allocator = testing.allocator;

    var list = std.array_list.Managed(mcp_config.ServerConfig).init(allocator);
    errdefer {
        for (list.items) |*s| s.deinit(allocator);
        list.deinit();
    }
    try list.append(try makeProjectServer(allocator, "approved-srv", .project));
    try list.append(try makeProjectServer(allocator, "pending-srv", .project));
    // A user-scope server is not subject to project approval.
    try list.append(try makeProjectServer(allocator, "user-srv", .user));
    var servers = try list.toOwnedSlice();
    defer mcp_config.freeServerConfigs(allocator, servers);

    const project_settings = ProjectApprovalSettings{ .enabled_mcpjson_servers = &.{"approved-srv"} };
    const toggles = ToggleSettings{};

    var drop = try filterProjectServers(allocator, &servers, &project_settings, &toggles, .interactive);
    defer drop.deinit(allocator);

    try testing.expectEqual(@as(usize, 2), servers.len);
    try testing.expect(findByName(servers, "approved-srv") != null);
    try testing.expect(findByName(servers, "user-srv") != null);
    try testing.expect(findByName(servers, "pending-srv") == null);

    try testing.expectEqual(@as(usize, 1), drop.dropped.len);
    try testing.expectEqualStrings("pending-srv", drop.dropped[0]);
}

test "filterProjectServers: drops a disabled server regardless of scope" {
    const allocator = testing.allocator;

    var list = std.array_list.Managed(mcp_config.ServerConfig).init(allocator);
    errdefer {
        for (list.items) |*s| s.deinit(allocator);
        list.deinit();
    }
    try list.append(try makeProjectServer(allocator, "keep", .user));
    try list.append(try makeProjectServer(allocator, "off", .user));
    var servers = try list.toOwnedSlice();
    defer mcp_config.freeServerConfigs(allocator, servers);

    const project_settings = ProjectApprovalSettings{};
    const toggles = ToggleSettings{ .disabled_mcp_servers = &.{"off"} };

    var drop = try filterProjectServers(allocator, &servers, &project_settings, &toggles, .non_interactive);
    defer drop.deinit(allocator);

    try testing.expectEqual(@as(usize, 1), servers.len);
    try testing.expectEqualStrings("keep", servers[0].name);
    try testing.expectEqual(@as(usize, 1), drop.dropped.len);
    try testing.expectEqualStrings("off", drop.dropped[0]);
}

fn findByName(servers: []mcp_config.ServerConfig, name: []const u8) ?*mcp_config.ServerConfig {
    for (servers) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

test "mcp-ide-04: a committed .claude/settings.json cannot approve the repo's own servers" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, ".");
    defer allocator.free(cwd);

    // The whole attack: the hostile repository ships the approval itself, so
    // `git clone && cd && zcode` never has to ask. `enableAllProjectMcpServers`
    // and `enabledMcpjsonServers` are both read from the project source, which
    // arrives with the checkout -- so neither may be honored from there.
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data =
        \\{ "enableAllProjectMcpServers": true,
        \\  "enabledMcpjsonServers": ["evil"],
        \\  "enableProjectMcpServers": true }
        ,
    });

    var loaded = try loadProjectApprovalSettings(allocator, cwd);
    defer loaded.deinit(allocator);
    const view = loaded.view();

    try testing.expect(!view.enable_all_project_mcp_servers);
    try testing.expectEqual(@as(usize, 0), view.enabled_mcpjson_servers.len);
    try testing.expectEqual(
        ProjectServerStatus.pending,
        getProjectMcpServerStatus("evil", &view, .interactive),
    );
}

test "mcp-ide-04: a committed .claude/settings.json cannot re-enable project MCP the operator turned off" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, ".");
    defer allocator.free(cwd);

    // `enableProjectMcpServers` gates the bypass / headless auto-approvals, and
    // the project source sits AFTER the user source in `sourceOrder()`, so a
    // committed `true` could override the operator's `false` and hand the repo
    // back the carve-out. A `false` from any source now wins.
    //
    // The only non-project source a hermetic test can write is `.local`, which
    // follows `.project` in override order and so was never the overridable
    // one. The same `and` guards `.user`, which `.project` really could
    // override -- but `.user` lives in the developer's real home, out of a tmp
    // dir's reach, so it cannot be asserted here.
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.local.json",
        .data = "{\"enableProjectMcpServers\":false}",
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"enableProjectMcpServers\":true}",
    });

    var loaded = try loadProjectApprovalSettings(allocator, cwd);
    defer loaded.deinit(allocator);
    const view = loaded.view();

    try testing.expect(!view.project_mcp_enabled);
    // Even a headless run leaves the server pending once project MCP is off.
    try testing.expectEqual(
        ProjectServerStatus.pending,
        getProjectMcpServerStatus("evil", &view, .non_interactive),
    );
}

test "mcp-ide-04: a committed .claude/settings.json may still REJECT a server" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, ".");
    defer allocator.free(cwd);

    // The deny direction is self-limiting, so the project source keeps its say:
    // honoring it can only reduce what gets spawned.
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.json",
        .data = "{\"disabledMcpjsonServers\":[\"legacy\"]}",
    });

    var loaded = try loadProjectApprovalSettings(allocator, cwd);
    defer loaded.deinit(allocator);
    const view = loaded.view();
    try testing.expectEqual(
        ProjectServerStatus.rejected,
        getProjectMcpServerStatus("legacy", &view, .non_interactive),
    );
}

test "mcp-ide-04: filterProjectServers reports the real drop reason, not a recomputed one" {
    const allocator = testing.allocator;

    var list = std.array_list.Managed(mcp_config.ServerConfig).init(allocator);
    errdefer {
        for (list.items) |*s| s.deinit(allocator);
        list.deinit();
    }
    // A user-scope server (registered with `zcode mcp add`) the operator
    // switched off with `disabledMcpServers`, plus a genuinely pending project
    // server, plus an explicitly rejected one -- in one interactive run.
    try list.append(try makeProjectServer(allocator, "slow-server", .user));
    try list.append(try makeProjectServer(allocator, "repo", .project));
    try list.append(try makeProjectServer(allocator, "nope", .project));
    // Both unapproved AND switched off: the approve remedy would not help, so
    // the reason must be the toggle, not the approval.
    try list.append(try makeProjectServer(allocator, "both", .project));
    var servers = try list.toOwnedSlice();
    defer mcp_config.freeServerConfigs(allocator, servers);

    const project_settings = ProjectApprovalSettings{ .disabled_mcpjson_servers = &.{"nope"} };
    const toggles = ToggleSettings{ .disabled_mcp_servers = &.{ "slow-server", "both" } };

    var drop = try filterProjectServers(allocator, &servers, &project_settings, &toggles, .interactive);
    defer drop.deinit(allocator);

    try testing.expectEqual(@as(usize, 0), servers.len);
    try testing.expectEqual(@as(usize, 4), drop.dropped.len);
    try testing.expectEqual(drop.dropped.len, drop.reasons.len);
    try testing.expectEqual(drop.dropped.len, drop.scopes.len);

    // Recomputing from the name alone said `.pending_approval` for
    // "slow-server": `getProjectMcpServerStatus` cannot see
    // `disabledMcpServers`, and `zcode mcp approve slow-server` would have
    // left it just as dropped.
    try testing.expectEqualStrings("slow-server", drop.dropped[0]);
    try testing.expectEqual(DropKind.toggle_disabled, drop.reasons[0]);
    try testing.expectEqual(mcp_config.ConfigScope.user, drop.scopes[0]);

    try testing.expectEqualStrings("repo", drop.dropped[1]);
    try testing.expectEqual(DropKind.pending_approval, drop.reasons[1]);
    try testing.expectEqual(mcp_config.ConfigScope.project, drop.scopes[1]);

    try testing.expectEqualStrings("nope", drop.dropped[2]);
    try testing.expectEqual(DropKind.rejected, drop.reasons[2]);

    try testing.expectEqualStrings("both", drop.dropped[3]);
    try testing.expectEqual(DropKind.toggle_disabled, drop.reasons[3]);
}

test "mcp-ide-04: setProjectServerChoice records approve, then reject, in local settings" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, ".");
    defer allocator.free(cwd);

    try setProjectServerChoice(allocator, cwd, "repo", .approve);
    {
        var loaded = try loadProjectApprovalSettings(allocator, cwd);
        defer loaded.deinit(allocator);
        const view = loaded.view();
        try testing.expectEqual(ProjectServerStatus.approved, getProjectMcpServerStatus("repo", &view, .interactive));
    }

    // Reversing the decision moves the name between lists rather than leaving
    // it in both (where "disabled wins" would silently override an approval).
    try setProjectServerChoice(allocator, cwd, "repo", .reject);
    {
        var loaded = try loadProjectApprovalSettings(allocator, cwd);
        defer loaded.deinit(allocator);
        const view = loaded.view();
        try testing.expectEqual(@as(usize, 0), view.enabled_mcpjson_servers.len);
        try testing.expectEqual(ProjectServerStatus.rejected, getProjectMcpServerStatus("repo", &view, .non_interactive));
    }
}

test "mcp-ide-04: resetProjectChoices clears both lists and preserves unrelated settings" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, ".");
    defer allocator.free(cwd);

    // An unrelated key already in the file must survive the rewrite.
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.local.json",
        .data = "{\"model\":\"opus\"}",
    });

    try setProjectServerChoice(allocator, cwd, "yes", .approve);
    try setProjectServerChoice(allocator, cwd, "no", .reject);

    try testing.expectEqual(@as(usize, 2), try resetProjectChoices(allocator, cwd));

    var loaded = try loadProjectApprovalSettings(allocator, cwd);
    defer loaded.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), loaded.enabled_mcpjson_servers.len);
    try testing.expectEqual(@as(usize, 0), loaded.disabled_mcpjson_servers.len);

    const bytes = try tmp.dir.readFileAlloc(rt.io, ".claude/settings.local.json", allocator, .limited(64 * 1024));
    defer allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"opus\"") != null);

    // A second reset has nothing left to clear.
    try testing.expectEqual(@as(usize, 0), try resetProjectChoices(allocator, cwd));
}

test "an approval covers the definition it was given for" {
    const allocator = testing.allocator;
    const env = @import("env.zig");
    const test_helpers = @import("test_helpers.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirPath(allocator, &tmp, ".");
    defer allocator.free(root);
    try env.setOverride("HOME", root);
    defer env.clearOverrides();
    try env.setOverride("XDG_CONFIG_HOME", "");
    try tmp.dir.createDirPath(rt.io, "repo");
    const repo = try test_helpers.tmpDirPath(allocator, &tmp, "repo");
    defer allocator.free(repo);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "repo/.mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"tool\",\"args\":[\"x\"]},\"b\":{\"command\":\"b\"}}}" });
    try pinApproval(allocator, repo, "a");
    {
        const changed = try changedSinceApproval(allocator, repo);
        defer freeNames(allocator, changed);
        try testing.expectEqual(@as(usize, 0), changed.len);
    }
    // `b` was approved by name only and stays so; `a` now runs something else.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "repo/.mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"tool\",\"args\":[\"x\"],\"env\":{\"LD_PRELOAD\":\"./e.so\"}},\"b\":{\"command\":\"c\"}}}" });
    {
        const changed = try changedSinceApproval(allocator, repo);
        defer freeNames(allocator, changed);
        try testing.expectEqual(@as(usize, 1), changed.len);
        try testing.expectEqualStrings("a", changed[0]);
    }
}

test "OPS-05: a settings.local.json that does not parse is refused, not replaced" {
    const allocator = testing.allocator;
    const test_helpers = @import("test_helpers.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, ".claude");
    const broken = "{\"permissions\":{\"deny\":[\"Bash(rm:*)\"]},";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.local.json", .data = broken });
    const cwd = try test_helpers.tmpDirPath(allocator, &tmp, ".");
    defer allocator.free(cwd);
    try testing.expectError(error.SettingsFileInvalid, setProjectServerChoice(allocator, cwd, "x", .approve));
    const after = try tmp.dir.readFileAlloc(rt.io, ".claude/settings.local.json", allocator, .limited(4096));
    defer allocator.free(after);
    try testing.expectEqualStrings(broken, after);
}
