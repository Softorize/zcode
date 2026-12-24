const std = @import("std");
const rt = @import("zcode_runtime");
const types = @import("../core/types.zig");
const arg_parse = @import("../tools/arg_parse.zig");
const tool_name_map = @import("../core/tool_name_map.zig");
const mcp_name = @import("../core/mcp_name.zig");
const bash_read_only = @import("../core/bash_read_only.zig");

/// How much a policy layer may change when it is folded into the effective
/// policy with `Policy.absorb`. The tiers, in the order `policy_load.zig`
/// applies them:
///
///   1. the administrator's `policy.toml` beside `managed.toml` -- `.floor`;
///   2. a control-plane bundle -- `.floor` when its ed25519 signature verifies
///      against the managed `control_plane_bundle_pubkey`, `.restrict_only`
///      otherwise;
///   3. the user's own `<zcode_home>/policy/policy.toml` -- `.user`.
///
/// Block lists always union: no layer can remove a blocked tool or pattern a
/// previous layer added. For the two booleans and the approval mode, a
/// restrictive value from a `.floor` or `.restrict_only` layer is PINNED and no
/// later layer can loosen it. A `.floor` or `.user` layer may still loosen a
/// built-in default nobody pinned (an administrator who sets
/// `block_destructive_shell = false` gets that); a `.restrict_only` layer
/// cannot, because nothing vouches for it.
pub const LayerMode = enum { floor, restrict_only, user };

pub const Policy = struct {
    allocator: std.mem.Allocator,
    default_approval_mode: []u8,
    allow_network: bool,
    block_destructive_shell: bool,
    blocked_tools: std.StringHashMap(void),
    blocked_shell_patterns: std.StringHashMap(void),
    unknown_keys: std.StringHashMap(void),
    /// Which scalar keys this file actually wrote. `absorb` needs the
    /// difference between "the file said true" and "the built-in default is
    /// true": only the former may pin or loosen anything.
    default_approval_mode_set: bool = false,
    allow_network_set: bool = false,
    block_destructive_shell_set: bool = false,
    /// Set by `absorb` when a floor or restrict-only layer pinned the value.
    default_approval_mode_pinned: bool = false,
    allow_network_pinned: bool = false,
    block_destructive_shell_pinned: bool = false,

    pub fn init(allocator: std.mem.Allocator) !Policy {
        return .{
            .allocator = allocator,
            .default_approval_mode = try allocator.dupe(u8, "tiered-auto"),
            .allow_network = true,
            .block_destructive_shell = true,
            .blocked_tools = std.StringHashMap(void).init(allocator),
            .blocked_shell_patterns = std.StringHashMap(void).init(allocator),
            .unknown_keys = std.StringHashMap(void).init(allocator),
        };
    }

    /// Parse a whole policy body (the same line grammar `loadFromFile` uses).
    /// Used for control-plane bundles, which never touch the disk as TOML.
    pub fn loadFromBytes(self: *Policy, bytes: []const u8) !void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw_line| {
            try self.parseLine(raw_line);
        }
    }

    /// Fold one validated layer into this (effective) policy. See `LayerMode`
    /// for what each mode may change.
    pub fn absorb(self: *Policy, layer: *const Policy, mode: LayerMode) !void {
        var tool_it = layer.blocked_tools.keyIterator();
        while (tool_it.next()) |k| try putUniqueKey(self.allocator, &self.blocked_tools, k.*);
        var shell_it = layer.blocked_shell_patterns.keyIterator();
        while (shell_it.next()) |k| try putUniqueKey(self.allocator, &self.blocked_shell_patterns, k.*);

        const pins = mode != .user;
        if (layer.allow_network_set) {
            if (!layer.allow_network) {
                self.allow_network = false;
                if (pins) self.allow_network_pinned = true;
            } else if (mode != .restrict_only and !self.allow_network_pinned) {
                self.allow_network = true;
            }
        }
        if (layer.block_destructive_shell_set) {
            if (layer.block_destructive_shell) {
                self.block_destructive_shell = true;
                if (pins) self.block_destructive_shell_pinned = true;
            } else if (mode != .restrict_only and !self.block_destructive_shell_pinned) {
                self.block_destructive_shell = false;
            }
        }
        // The approval mode has no "more restrictive" order the policy file can
        // reason about, so the first layer with authority to pin it keeps it
        // and an unvouched bundle never sets it.
        if (layer.default_approval_mode_set and mode != .restrict_only and !self.default_approval_mode_pinned) {
            const next_mode = try self.allocator.dupe(u8, layer.default_approval_mode);
            self.allocator.free(self.default_approval_mode);
            self.default_approval_mode = next_mode;
            self.default_approval_mode_set = true;
            if (pins) self.default_approval_mode_pinned = true;
        }
    }

    pub fn deinit(self: *Policy) void {
        self.allocator.free(self.default_approval_mode);

        var it = self.blocked_tools.keyIterator();
        while (it.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
        self.blocked_tools.deinit();

        var shell_it = self.blocked_shell_patterns.keyIterator();
        while (shell_it.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
        self.blocked_shell_patterns.deinit();

        var unknown_it = self.unknown_keys.keyIterator();
        while (unknown_it.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
        self.unknown_keys.deinit();
    }

    pub fn loadFromFile(self: *Policy, path: []const u8) !bool {
        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, self.allocator, .limited(512 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer self.allocator.free(bytes);

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw_line| {
            try self.parseLine(raw_line);
        }

        return true;
    }

    fn parseLine(self: *Policy, raw_line: []const u8) !void {
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) return;
        if (line[0] == '#') return;
        if (line[0] == '[') return;

        const eq_idx = std.mem.indexOfScalar(u8, line, '=') orelse return;
        const key = std.mem.trim(u8, line[0..eq_idx], " \t");
        var value = std.mem.trim(u8, line[eq_idx + 1 ..], " \t");
        value = stripTrailingComment(value);
        value = std.mem.trimEnd(u8, value, " \t");
        value = stripQuotes(value);
        if (key.len == 0) return error.InvalidPolicyKey;
        if (containsControlByte(key) or containsControlByte(value)) return error.InvalidPolicyValue;

        if (std.mem.eql(u8, key, "default_approval_mode")) {
            const next_mode = try self.allocator.dupe(u8, value);
            self.allocator.free(self.default_approval_mode);
            self.default_approval_mode = next_mode;
            self.default_approval_mode_set = true;
        } else if (std.mem.eql(u8, key, "allow_network")) {
            self.allow_network = try parseBoolStrict(value);
            self.allow_network_set = true;
        } else if (std.mem.eql(u8, key, "block_destructive_shell")) {
            self.block_destructive_shell = try parseBoolStrict(value);
            self.block_destructive_shell_set = true;
        } else if (std.mem.eql(u8, key, "blocked_tool")) {
            if (value.len == 0) return error.InvalidBlockedTool;
            // Stored canonical, and `classifyTool` canonicalizes the call name
            // the same way, so the admin-owned deny list covers a tool under
            // every spelling dispatch accepts for it. Spelled raw, the list was
            // both leaky and unwritable: `blocked_tool = "TaskStop"` did not
            // stop a byte-equivalent `KillShell` call, and the obvious fix --
            // `blocked_tool = "KillShell"` -- was rejected by `validate`
            // below, so no working configuration existed for the alias.
            try putUniqueKey(self.allocator, &self.blocked_tools, tool_name_map.canonicalCallName(value));
        } else if (std.mem.eql(u8, key, "blocked_shell_pattern")) {
            if (std.mem.trim(u8, value, " \t").len == 0) return error.InvalidBlockedShellPattern;
            try putUniqueKey(self.allocator, &self.blocked_shell_patterns, value);
        } else {
            try putUniqueKey(self.allocator, &self.unknown_keys, key);
        }
    }

    pub fn classifyTool(self: *const Policy, tool_name: []const u8, args: []const u8) types.RiskTier {
        if (self.blocked_tools.contains(tool_name) or
            self.blocked_tools.contains(tool_name_map.canonicalCallName(tool_name)))
        {
            return .BLOCKED;
        }

        if (matchesToolName(tool_name, &.{ "TaskRun", "task_run" })) {
            return .HIGH;
        }

        if (matchesToolName(tool_name, &.{ "Task", "task" }) and taskActionIsRun(args)) {
            return .HIGH;
        }

        if (matchesToolName(tool_name, &.{
            "file_read",             "Read",                "read",
            "git_status",            "Glob",                "glob",
            "Grep",                  "grep",                "TaskGet",
            "task_get",              "TaskList",            "task_list",
            "TaskOutput",            "task_output",         "BashOutput",
            "BashOutputTool",        "bash_output",         "Skill",
            "skill",                 "Command",             "command",
            "AskUserQuestion",       "ask_user_question",   "EnterPlanMode",
            "enter_plan_mode",       "ExitPlanMode",        "exit_plan_mode",
            "ListDir",               "list_dir",            "Stat",
            "stat",                  "GitDiff",             "git_diff",
            "GitLog",                "git_log",             "task_poll",
            "JsonQuery",             "json_query",          "mcp_servers_list",
            "McpServersList",        "mcp_tools_list",      "McpToolsList",
            "mcp_resources_list",    "mcp_resource_read",   "mcp_resource_templates_list",
            // The reference-exact spellings of the same three read-only MCP
            // resource handlers. `McpServersList`/`McpToolsList` were already
            // listed beside their snake_case twins; these were not, so the
            // name the schema builder actually advertises to the model fell
            // through to HIGH while the legacy internal name was LOW.
            "ListMcpResourcesTool",  "ReadMcpResourceTool", "ReadMcpResourceDirTool",
            "mcp_resource_read_dir", "mcp_prompts_list",    "mcp_prompt_get",
            "mcp_notifications",     "mcp_complete",        "Sleep",
            "sleep",
        })) {
            return .LOW;
        }

        if (matchesToolName(tool_name, &.{
            "file_write",   "Write",         "write",
            "file_edit",    "Edit",          "edit",
            "NotebookEdit", "notebook_edit", "git_apply",
            "GitApply",     "TaskCreate",    "task_create",
            "TaskUpdate",   "task_update",   "TaskStop",
            "task_stop",    "KillShell",     "KillBash",
            "kill_shell",   "Task",          "task",
            "TeamCreate",   "team_create",   "TeamDelete",
            "team_delete",  "SendMessage",   "send_message",
            "Move",         "move",          "Copy",
            "copy",         "RunTests",      "run_tests",
            "GitCommit",    "git_commit",
        })) {
            return .MEDIUM;
        }

        if (matchesToolName(tool_name, &.{ "shell", "Bash", "bash" })) {
            var shell_it = self.blocked_shell_patterns.keyIterator();
            while (shell_it.next()) |pattern| {
                if (std.mem.indexOf(u8, args, pattern.*) != null) return .BLOCKED;
            }

            // A bash call that asks to switch its own sandbox off is HIGH no
            // matter how harmless the command text looks. The flag is
            // model-facing -- `dangerouslyDisableSandbox` is a property of the
            // Bash/shell JSON schema, so the model sets it unprompted -- and
            // `agent_tools.resolveBashSandboxProfile` maps it to the
            // `danger-full-access` profile for that one invocation: no
            // sandbox-exec/bwrap wrapper, and the destructive-shell,
            // interactive and redirect-tool guards in shell.zig and
            // registry.zig all skipped along with it.
            //
            // Priced at MEDIUM the default `tiered-auto` mode auto-approved
            // it, so the model could drop its own isolation with nothing shown
            // to the user at all -- while SECURITY.md treats unsandboxed
            // execution as expected behavior only when the USER opted in via
            // `--sandbox danger-full-access` / `-y, --yolo`.
            //
            // HIGH is what makes the DEFAULT `tiered-auto` path prompt
            // instead of auto-approving at MEDIUM. It is not, on its own, the
            // guarantee that a human saw the call: four approval paths in
            // `agent_tools.executeToolCall` (a PreToolUse hook `allow`, a
            // permission-rule `.allow`, acceptEdits auto-allow, and a blanket
            // session grant on the bare tool name) short-circuit to
            // `runApprovedToolTrace` without reading the tier at all. What
            // closes those is `agent_tools.sandboxDisableGate`, which runs
            // above every one of them, plus `resolveBashSandboxProfile`
            // refusing the profile swap unless that gate recorded an approval.
            // This tier and that gate are complementary: do not delete either
            // on the strength of the other.
            if (sandboxDisableRequested(args)) {
                return .HIGH;
            }

            if (self.block_destructive_shell and isDestructiveShell(args)) {
                return .HIGH;
            }

            // The built-in read-only command set. Documented (permissions,
            // "Read-only commands"): "Claude Code recognizes a built-in set
            // of Bash commands as read-only and runs them without a
            // permission prompt in every mode ... The set includes `ls`,
            // `cat`, `echo`, `pwd`, `head`, `tail`, `grep`, `find`, `wc`,
            // `which`, `diff`, `stat`, `du`, `cd`, and read-only forms of
            // `git`."
            //
            // Priced at MEDIUM -- which is what every Bash call got before
            // this -- `default` mode asks, and an unattended run has nobody
            // to ask, so `approval.evaluate` refused a bare `cat seed.txt`
            // unless the settings carried a `Bash` allow rule the documented
            // behaviour does not require. LOW is what makes the documented
            // "in every mode" true.
            //
            // A tier, deliberately, and not a rule: `permission_decision`
            // resolves a `deny` and an `ask` rule ABOVE the tier, so the
            // docs' escape hatch -- "to require a prompt for one of these
            // commands, add an `ask` or `deny` rule for it" -- still works.
            // `core/bash_read_only.zig` fails closed on everything it is not
            // certain about, which is the only safe posture for a
            // classification nobody is shown.
            if (bash_read_only.isReadOnly(arg_parse.getArg(args, "command") orelse args)) {
                return .LOW;
            }

            return .MEDIUM;
        }

        if (matchesToolName(tool_name, &.{ "Delete", "delete" })) {
            return .HIGH;
        }

        // Phase 9 Task 8 (tools-07): Config tool. A read (no `value` arg) is
        // read-only and auto-allowed at LOW, mirroring the reference's
        // isReadOnly auto-allow (ConfigTool.ts:90-107). A write (`value`
        // present) is a mutating action and routes through the normal approval
        // path at HIGH.
        if (matchesToolName(tool_name, &.{ "Config", "config" })) {
            if (parseArgValue(args, "value") == null) return .LOW;
            return .HIGH;
        }

        if (matchesToolName(tool_name, &.{
            "WebFetch",    "web_fetch",
            "WebSearch",   "web_search",
            "HttpRequest", "http_request",
            "OpenPR",      "open_pr",
        })) {
            if (!self.allow_network) return .BLOCKED;
            // Preapproved-host shortcut for WebFetch: documentation
            // sites (docs.python.org, react.dev, MDN, ...) are
            // GET-only targets that the reference auto-approves
            // via src/tools/WebFetchTool/preapproved.ts. Without
            // this downgrade, every `WebFetch docs.python.org/3/`
            // call in a docs-heavy session interrupts the user
            // with an approval prompt, even though the fetch is
            // as safe as a Grep on a checked-in source file.
            //
            // Only applies to WebFetch -- WebSearch hits the
            // DuckDuckGo API (no host to preapprove), and
            // HttpRequest/OpenPR are method-agnostic so we keep
            // them at HIGH.
            if (matchesToolName(tool_name, &.{ "WebFetch", "web_fetch" })) {
                const web_preapproved = @import("../core/web_preapproved.zig");
                if (extractWebFetchUrl(args)) |url| {
                    if (web_preapproved.isPreapprovedUrl(url)) return .LOW;
                }
            }
            return .HIGH;
        }

        if (std.mem.eql(u8, tool_name, "mcp_invoke")) {
            if (!self.allow_network) return .BLOCKED;
            return .HIGH;
        }

        // bench-r9: both MCP name spellings. This read `mcp::` only, so a
        // call to a real `mcp__<server>__<tool>` name fell through to the
        // final `.HIGH` and was NOT blocked with `allow_network = false`.
        if (mcp_name.isMcpToolName(tool_name)) {
            if (!self.allow_network) return .BLOCKED;
            return .HIGH;
        }

        if (std.mem.eql(u8, tool_name, "network") and !self.allow_network) {
            return .BLOCKED;
        }

        return .HIGH;
    }

    pub fn requiresApproval(self: *const Policy, tier: types.RiskTier) bool {
        _ = self;
        return switch (tier) {
            .LOW => false,
            .MEDIUM => false,
            .HIGH => true,
            .BLOCKED => false,
        };
    }

    pub fn print(self: *const Policy, writer: anytype) !void {
        try writer.print("default_approval_mode = {s}\n", .{self.default_approval_mode});
        try writer.print("allow_network = {}\n", .{self.allow_network});
        try writer.print("block_destructive_shell = {}\n", .{self.block_destructive_shell});

        var it = self.blocked_tools.keyIterator();
        while (it.next()) |k| {
            try writer.print("blocked_tool = {s}\n", .{k.*});
        }

        var shell_it = self.blocked_shell_patterns.keyIterator();
        while (shell_it.next()) |k| {
            try writer.print("blocked_shell_pattern = {s}\n", .{k.*});
        }

        var unknown_it = self.unknown_keys.keyIterator();
        while (unknown_it.next()) |k| {
            try writer.print("unknown_key = {s}\n", .{k.*});
        }
    }

    pub fn validate(self: *const Policy) !void {
        if (!isAcceptedPolicyMode(self.default_approval_mode)) {
            return error.InvalidApprovalMode;
        }

        if (self.unknown_keys.count() > 0) {
            return error.UnknownPolicyKey;
        }

        var shell_it = self.blocked_shell_patterns.keyIterator();
        while (shell_it.next()) |pattern| {
            if (std.mem.trim(u8, pattern.*, " \t").len == 0) return error.InvalidBlockedShellPattern;
        }

        var tool_it = self.blocked_tools.keyIterator();
        while (tool_it.next()) |tool| {
            if (!isKnownToolName(tool.*)) return error.InvalidBlockedTool;
        }
    }
};

/// permissions-settings-012: which `default_approval_mode` values the policy
/// file accepts. zcode's own three legacy modes, plus the reference-spelled
/// modes the approval engine already implements end to end
/// (`permission_decision.isReferenceModeName` -> `approval.evaluate`), so an
/// admin is not forced to learn a third, policy-file-only vocabulary on top of
/// the config TOML's `approval_mode` and settings.json's `defaultMode`.
///
/// `bypassPermissions` is deliberately NOT accepted here, exactly as
/// `permission_rules.resolveDefaultMode` refuses it for settings.json's
/// `defaultMode`: the policy file is user-writable, so honoring it would turn
/// "pin a mode" into a way to grant permission bypass without the explicit
/// `-y`/`--dangerously-skip-permissions` the managed kill switch gates.
fn isAcceptedPolicyMode(name: []const u8) bool {
    const legacy = [_][]const u8{ "tiered-auto", "manual", "strict" };
    for (legacy) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    if (std.ascii.eqlIgnoreCase(name, "bypassPermissions") or std.ascii.eqlIgnoreCase(name, "bypass")) return false;
    return @import("../core/permission_decision.zig").isReferenceModeName(name);
}

fn stripQuotes(value: []const u8) []const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        return value[1 .. value.len - 1];
    }
    return value;
}

fn stripTrailingComment(value: []const u8) []const u8 {
    var in_quote = false;
    var quote: u8 = 0;
    var escaped = false;
    for (value, 0..) |c, idx| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_quote) {
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (c == quote) {
                in_quote = false;
                quote = 0;
            }
            continue;
        }
        if (c == '"' or c == '\'') {
            in_quote = true;
            quote = c;
            continue;
        }
        if (c == '#') return std.mem.trimEnd(u8, value[0..idx], " \t");
    }
    return value;
}

fn containsControlByte(value: []const u8) bool {
    for (value) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

fn parseBoolStrict(value: []const u8) !bool {
    if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(value, "false") or std.mem.eql(u8, value, "0") or std.ascii.eqlIgnoreCase(value, "no")) return false;
    return error.InvalidPolicyBool;
}

fn isDestructiveShell(args: []const u8) bool {
    const bash_security = @import("../tools/bash_security.zig");
    const command = arg_parse.getArg(args, "command") orelse args;
    return bash_security.isDestructive(command);
}

/// True when the bash args carry `dangerouslyDisableSandbox: true`. Thin
/// delegate to the shared predicate in `arg_parse` -- the classifier only needs
/// to know the request was made; the mapping to `danger-full-access` lives in
/// `agent_tools.resolveBashSandboxProfile`. Reads the module's single
/// container-level `arg_parse` import: the tool-args decoder is now shared by
/// `parseArgValue` and `isDestructiveShell` too, so a second function-local
/// copy of the import would only shadow it.
fn sandboxDisableRequested(args: []const u8) bool {
    return arg_parse.sandboxDisableRequested(args);
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    }
    return false;
}

fn taskActionIsRun(args: []const u8) bool {
    const action = parseArgValue(args, "action") orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, action, " \t\"'"), "run");
}

/// Pull the `url` argument out of a WebFetch tool-call args blob so
/// the preapproved-host classifier can peek at the target hostname.
/// Returns null when no url field is present (the tool will then
/// fail its own validation anyway; we just let it through at HIGH
/// risk so the regular approval flow kicks in).
fn extractWebFetchUrl(args: []const u8) ?[]const u8 {
    const raw = parseArgValue(args, "url") orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\"'");
    if (trimmed.len == 0) return null;
    return trimmed;
}

/// Read one tool argument out of the serialized `key=value` blob the agent
/// hands the risk classifier.
///
/// Delegates to `tools/arg_parse.getArg`, which is the ONLY decoder that
/// understands every form `core/parse_helpers.writeKvPair` emits. This used
/// to be a private copy of that scanner, and the copy went stale the moment
/// values gained the length-prefixed form (`key#<len>=<len raw bytes>`).
///
/// The classifier and the tool handler MUST agree on what an argument is,
/// and a stale second decoder made them disagree in the attacker's favour:
///
///   * `Config` write bypass. A value the bare form cannot carry is written
///     length-prefixed, so `{"setting":"output_style","value":"a,b"}`
///     flattens to `setting=output_style;value#3=a,b;`. The old scanner cut
///     that pair at the `,` inside the payload, saw the key as `value#3`,
///     found no `value` at all and classified the call as a READ -- LOW,
///     auto-allowed -- while `handleConfigTool` read the value through
///     `getArg` and performed the write.
///   * `WebFetch` preapproved-host bypass. The model controls both the
///     free-form `prompt` and the key order, so
///     `{"prompt":"x;url=https://docs.python.org/3/","url":"https://evil.com"}`
///     flattens to
///     `prompt#32=x;url=https://docs.python.org/3/;url=https://evil.com`.
///     The old scanner stopped inside the declared payload and returned the
///     decoy docs URL, which `web_preapproved.isPreapprovedUrl` accepts ->
///     LOW -> auto-approved, while the handler fetched `evil.com`.
///
/// Two decoders for one encoding is the bug. There is now one.
fn parseArgValue(args: []const u8, key: []const u8) ?[]const u8 {
    return arg_parse.getArg(args, key);
}

fn isKnownToolName(name: []const u8) bool {
    if (matchesToolName(name, &.{
        "shell",             "Bash",           "bash",
        "file_read",         "Read",           "read",
        "file_write",        "Write",          "write",
        "file_edit",         "Edit",           "edit",
        "git_status",        "git_apply",      "GitApply",
        "mcp_invoke",        "Glob",           "glob",
        "Grep",              "grep",           "WebFetch",
        "web_fetch",         "WebSearch",      "web_search",
        "NotebookEdit",      "notebook_edit",  "Task",
        "task",              "TaskCreate",     "task_create",
        "TaskGet",           "task_get",       "TaskUpdate",
        "task_update",       "TaskList",       "task_list",
        "TaskStop",          "task_stop",      "KillShell",
        "KillBash",          "kill_shell",     "TaskOutput",
        "task_output",       "BashOutput",     "BashOutputTool",
        "bash_output",       "TaskRun",        "task_run",
        "task_poll",         "Skill",          "skill",
        "Command",           "command",        "AskUserQuestion",
        "ask_user_question", "EnterPlanMode",  "enter_plan_mode",
        "ExitPlanMode",      "exit_plan_mode", "TeamCreate",
        "team_create",       "TeamDelete",     "team_delete",
        "SendMessage",       "send_message",   "Move",
        "move",              "Copy",           "copy",
        "Delete",            "delete",         "ListDir",
        "list_dir",          "Stat",           "stat",
        "RunTests",          "run_tests",      "OpenPR",
        "open_pr",           "GitCommit",      "git_commit",
        "GitDiff",           "git_diff",       "GitLog",
        "git_log",           "HttpRequest",    "http_request",
        "JsonQuery",         "json_query",     "Config",
        "config",            "network",
    })) return true;
    if (mcp_name.isMcpToolName(name)) return true;
    return false;
}

fn matchesToolName(name: []const u8, set: []const []const u8) bool {
    for (set) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

fn putUniqueKey(allocator: std.mem.Allocator, map: *std.StringHashMap(void), key: []const u8) !void {
    if (map.contains(key)) return;
    const dup = try allocator.dupe(u8, key);
    try map.put(dup, {});
}

const testing = std.testing;

test "classify destructive shell as high" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    try testing.expect(p.classifyTool("shell", "rm -rf /") == .HIGH);
}

test "a bash call asking to disable its own sandbox classifies HIGH" {
    // The default `tiered-auto` mode auto-approves LOW and MEDIUM, so a
    // sandbox-disabling call priced at MEDIUM ran with no prompt at all. HIGH
    // is what makes the default path ask, so pin it: the command text is
    // deliberately the most innocuous thing there is.
    //
    // This tier alone does NOT prove a human was asked -- the hook-allow,
    // rule-allow, acceptEdits and session-grant paths never read it. The
    // tests that pin THAT live next to the gate in agent_tools.zig ("a
    // session grant does not hand dangerouslyDisableSandbox an unsandboxed
    // shell" and friends); this one only pins the tier.
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    try testing.expect(p.classifyTool("Bash", "command=ls,dangerouslyDisableSandbox=true") == .HIGH);
    try testing.expect(p.classifyTool("shell", "command=ls,dangerouslyDisableSandbox=true") == .HIGH);
    // parseBool also accepts `1` and `yes`; the resolver honors those spellings
    // too, so the classifier has to see them as well.
    try testing.expect(p.classifyTool("bash", "command=ls,dangerouslyDisableSandbox=1") == .HIGH);

    // An ordinary bash call is untouched, and so is an explicit opt-out.
    // `mkdir` rather than `ls`: `ls` is in the built-in read-only set
    // (`core/bash_read_only.zig`) and prices at LOW by design, so it can no
    // longer stand for "an ordinary bash call".
    try testing.expect(p.classifyTool("Bash", "command=mkdir out") == .MEDIUM);
    try testing.expect(p.classifyTool("Bash", "command=mkdir out,dangerouslyDisableSandbox=false") == .MEDIUM);

    // And the read-only set does not lower a sandbox-disabling call: the
    // sandbox-disable branch resolves above it, which is the ordering the
    // first three assertions above would not have caught on their own once
    // `ls` became LOW.
    try testing.expect(p.classifyTool("Bash", "command=ls") == .LOW);
    try testing.expect(p.classifyTool("Bash", "command=ls,dangerouslyDisableSandbox=true") == .HIGH);
}

test "merge-resolutions-003: an admin deny list covers every spelling of a tool" {
    // `blocked_tool` is the one control that survives bypassPermissions, and
    // it was both leaky and unwritable for an alias: dispatch routes
    // `KillShell`/`KillBash`/`kill_shell` to the TaskStop handler, but
    // `blocked_tool = "TaskStop"` is an exact lookup and did not stop them --
    // while the obvious operator fix, `blocked_tool = "KillShell"`, failed
    // `isKnownToolName` and made main.zig exit 2 on the whole policy file.
    const allocator = testing.allocator;
    {
        var p = try Policy.init(allocator);
        defer p.deinit();
        try p.parseLine("blocked_tool = \"TaskStop\"");
        try p.validate();
        try testing.expect(p.classifyTool("TaskStop", "") == .BLOCKED);
        try testing.expect(p.classifyTool("KillShell", "") == .BLOCKED);
        try testing.expect(p.classifyTool("KillBash", "") == .BLOCKED);
        try testing.expect(p.classifyTool("kill_shell", "") == .BLOCKED);
    }
    {
        var p = try Policy.init(allocator);
        defer p.deinit();
        try p.parseLine("blocked_tool = \"BashOutput\"");
        try p.validate();
        try testing.expect(p.classifyTool("BashOutput", "") == .BLOCKED);
        try testing.expect(p.classifyTool("bash_output", "") == .BLOCKED);
        try testing.expect(p.classifyTool("TaskOutput", "") == .BLOCKED);
    }
    // zcode's own `Task` CRUD tool must NOT be folded onto `Agent` here: an
    // operator blocking the subagent launcher has not asked for task
    // bookkeeping to be blocked, nor the other way round.
    {
        var p = try Policy.init(allocator);
        defer p.deinit();
        try p.parseLine("blocked_tool = \"Task\"");
        try p.validate();
        try testing.expect(p.classifyTool("Task", "") == .BLOCKED);
        try testing.expect(p.classifyTool("Agent", "") != .BLOCKED);
    }
}

test "unknown policy key fails validation" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    try p.parseLine("not_a_real_key = true");
    try testing.expectError(error.UnknownPolicyKey, p.validate());
}

test "permissions-settings-012: policy.toml accepts the reference mode names, except bypass" {
    const allocator = testing.allocator;

    // The legacy trio keeps working...
    for ([_][]const u8{ "tiered-auto", "manual", "strict" }) |mode| {
        var p = try Policy.init(allocator);
        defer p.deinit();
        const line = try std.fmt.allocPrint(allocator, "default_approval_mode = {s}", .{mode});
        defer allocator.free(line);
        try p.parseLine(line);
        try p.validate();
    }

    // ...and so do the reference spellings the approval engine already
    // implements, which the policy file used to reject outright.
    for ([_][]const u8{ "acceptEdits", "plan", "dontAsk", "auto" }) |mode| {
        var p = try Policy.init(allocator);
        defer p.deinit();
        const line = try std.fmt.allocPrint(allocator, "default_approval_mode = {s}", .{mode});
        defer allocator.free(line);
        try p.parseLine(line);
        try p.validate();
    }

    // Bypass stays unsettable from this file: it is user-writable, and the
    // managed kill switch gates bypass on the explicit CLI flags.
    for ([_][]const u8{ "bypassPermissions", "bypass", "nonsense", "default" }) |mode| {
        var p = try Policy.init(allocator);
        defer p.deinit();
        const line = try std.fmt.allocPrint(allocator, "default_approval_mode = {s}", .{mode});
        defer allocator.free(line);
        try p.parseLine(line);
        try testing.expectError(error.InvalidApprovalMode, p.validate());
    }
}

test "policy bools are strict and comments are stripped" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    try p.parseLine("allow_network = no # staged rollout");
    try testing.expect(!p.allow_network);
    try p.parseLine("block_destructive_shell = yes");
    try testing.expect(p.block_destructive_shell);
    try testing.expectError(error.InvalidPolicyBool, p.parseLine("allow_network = maybe"));
}

test "policy rejects control bytes and empty entries" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    try testing.expectError(error.InvalidPolicyValue, p.parseLine("blocked_tool = \"Write\x1b\""));
    try testing.expectError(error.InvalidBlockedTool, p.parseLine("blocked_tool = \"\""));
    try testing.expectError(error.InvalidBlockedShellPattern, p.parseLine("blocked_shell_pattern = \"\""));
}

test "task run is high risk" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    try testing.expect(p.classifyTool("TaskRun", "command=echo hi") == .HIGH);
    try testing.expect(p.classifyTool("Task", "action=run;command=echo hi") == .HIGH);
    try testing.expect(p.classifyTool("Task", "action=runner;command=echo hi") == .MEDIUM);
}

test "WebFetch against a preapproved host is downgraded to LOW" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    // Docs sites should auto-approve
    try testing.expect(p.classifyTool("WebFetch", "url=https://docs.python.org/3/") == .LOW);
    try testing.expect(p.classifyTool("WebFetch", "url=https://react.dev/learn") == .LOW);
    try testing.expect(p.classifyTool("WebFetch", "url=https://pkg.go.dev/net/http") == .LOW);

    // Unknown hosts stay HIGH
    try testing.expect(p.classifyTool("WebFetch", "url=https://evil.example.com/exfil") == .HIGH);
    try testing.expect(p.classifyTool("WebFetch", "url=https://pastebin.com/raw/abc") == .HIGH);
}

test "WebFetch with malformed url falls back to HIGH" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    try testing.expect(p.classifyTool("WebFetch", "") == .HIGH);
    try testing.expect(p.classifyTool("WebFetch", "path=/etc/passwd") == .HIGH);
}

test "Config read is LOW (auto-allow) and Config write is HIGH (ask)" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    // Read: no `value` arg -> read-only, auto-allowed.
    try testing.expect(p.classifyTool("Config", "setting=theme") == .LOW);
    try testing.expect(p.classifyTool("Config", "\"setting\":\"theme\"") == .LOW);
    try testing.expect(p.classifyTool("config", "setting=model") == .LOW);

    // Write: `value` present -> mutating, routes through approval.
    try testing.expect(p.classifyTool("Config", "setting=theme,value=light") == .HIGH);
    try testing.expect(p.classifyTool("Config", "\"setting\":\"theme\", \"value\":\"light\"") == .HIGH);
}

test "WebFetch preapproved downgrade does not apply to WebSearch/HttpRequest" {
    // Only WebFetch gets the host-based downgrade. WebSearch hits
    // the DuckDuckGo API (no host to preapprove) and HttpRequest
    // is method-agnostic so they stay HIGH.
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    try testing.expect(p.classifyTool("WebSearch", "query=docs python") == .HIGH);
    try testing.expect(p.classifyTool("HttpRequest", "url=https://docs.python.org/3/") == .HIGH);
}

test "WebFetch preapproved is still blocked when allow_network is off" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();
    p.allow_network = false;

    // The preapproved list is a LOW/HIGH downgrade, NOT a network
    // policy override. allow_network=false still wins.
    try testing.expect(p.classifyTool("WebFetch", "url=https://docs.python.org/3/") == .BLOCKED);
}

test "bench-r9: allow_network=false blocks a canonical mcp__<server>__<tool> call" {
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();
    p.allow_network = false;

    // Regression: the classifier's MCP arm read `mcp::` only, so a call to a
    // real `mcp__<server>__<tool>` name fell through to the trailing `.HIGH`
    // and ran with networking denied. Both spellings must be BLOCKED.
    try testing.expect(p.classifyTool("mcp__bench__echo", "text=hi") == .BLOCKED);
    try testing.expect(p.classifyTool("mcp::bench::echo", "text=hi") == .BLOCKED);

    // ...and both are still HIGH (not blocked) when networking is allowed.
    p.allow_network = true;
    try testing.expect(p.classifyTool("mcp__bench__echo", "text=hi") == .HIGH);
    try testing.expect(p.classifyTool("mcp::bench::echo", "text=hi") == .HIGH);
}

test "a length-prefixed value cannot hide a Config write from the classifier" {
    // Regression (tools-01): the classifier had its own copy of the args
    // scanner, which predated the length-prefixed value form that
    // `core/parse_helpers.writeKvPair` emits for any value the bare form
    // would truncate. `{"setting":"output_style","value":"a,b"}` flattens to
    // the text below; the stale scanner cut the second pair at the `,`
    // INSIDE the declared payload, read its key as `value#3`, found no
    // `value`, and classified a write as a read -> LOW -> auto-allowed,
    // while `handleConfigTool` read the value through `arg_parse.getArg`
    // and performed the write.
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    try testing.expect(p.classifyTool("Config", "setting=output_style;value#3=a,b;") == .HIGH);
    try testing.expect(p.classifyTool("config", "setting=theme;value#7=a;b\nc;d;") == .HIGH);

    // A real read is still LOW: the prefixed key must not be mistaken for
    // `value` either.
    try testing.expect(p.classifyTool("Config", "setting#12=output_style;") == .LOW);
}

test "a decoy url inside a prefixed prompt does not downgrade WebFetch" {
    // Regression (tools-01): the model controls both the free-form `prompt`
    // and the JSON key order, so it could park `;url=<preapproved host>`
    // inside the prompt payload and the real target in a later `url` pair.
    // The stale classifier scanner stopped at the `;` inside the declared
    // 32 payload bytes and handed the decoy to `isPreapprovedUrl` -> LOW ->
    // auto-approved, while the handler fetched the attacker's host.
    const allocator = testing.allocator;
    var p = try Policy.init(allocator);
    defer p.deinit();

    const payload = "x;url=https://docs.python.org/3/";
    try testing.expectEqual(@as(usize, 32), payload.len);
    const args = "prompt#32=" ++ payload ++ ";url=https://evil.example.com";

    // The classifier must see the SAME url the handler will fetch.
    try testing.expect(p.classifyTool("WebFetch", args) == .HIGH);

    // ...and the honest preapproved case still downgrades.
    try testing.expect(p.classifyTool("WebFetch", "prompt#5=hello;url=https://docs.python.org/3/") == .LOW);
}
