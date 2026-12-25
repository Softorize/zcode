const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("../core/std_io.zig");
/// For `nameIsSafe` only: the `--worktree` name contract belongs next to the
/// code that joins it under `.claude/worktrees/`, so the parser and the
/// creation floor cannot drift apart.
const worktree_launch = @import("worktree_launch.zig");
const env = @import("../core/env.zig");
const clock = @import("../core/clock.zig");
/// For `default_approval_mode` only: `--help`'s `--approval-mode` value list
/// names the built-in default, so it has to read it from the one place that
/// defines it instead of spelling it out. See `approval_mode_help`.
const config_mod = @import("../core/config.zig");
/// For `normalizeEffortValue` only: the `--effort` vocabulary is
/// `types.ReasoningEffort`'s, so the parser spells no level list of its own.
const types = @import("../core/types.zig");

// libc setenv (Zig 0.16 has no std wrapper). Used to mirror --bare/--no-memory
// into the env-equivalents that core/memory_gate.zig reads as its single
// source of truth, the same way claude-code-main keys off CLAUDE_CODE_SIMPLE /
// CLAUDE_CODE_DISABLE_AUTO_MEMORY.
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
/// Only used by this module's own tests, to undo a mode flag's `setenv`
/// mirror. `parse` mirrors `--bare` into `ZCODE_SIMPLE` and `--safe-mode` into
/// `ZCODE_SAFE_MODE` on the REAL process environment (so a child zcode
/// inherits the mode), which in a single test binary outlives the test that
/// parsed the flag -- and both of those variables switch hook dispatch off.
/// A test that parses either flag therefore has to unset it again, or every
/// later hook test in the binary silently runs with hooks disabled.
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

pub const CommandKind = enum {
    repl,
    run,
    exec,
    version,
    models_list,
    models_test,
    providers_login,
    login,
    providers_logout,
    providers_status,
    session_list,
    session_resume,
    session_continue,
    session_compact,
    session_export,
    session_checkpoint,
    session_checkpoints,
    session_restore,
    session_share,
    session_import,
    session_undo,
    session_fork,
    session_rotate_key,
    session_delete,
    daemon_start,
    daemon_status,
    daemon_stop,
    daemon_handoff,
    daemon_serve,
    kairos_start,
    kairos_status,
    kairos_stop,
    kairos_serve,
    // phase-26 daemon-background-01/09/10: detached background-session surface.
    // `ps` renders the live-process registry, `kill` SIGTERMs a registered
    // session, `logs` tails a --bg session's captured output.
    ps,
    kill,
    logs,
    // cli-flags-27: `stop`/`kill` (aliases of each other, matching the
    // reference `stop|kill <id>`) SIGTERM a background session WITHOUT
    // deleting its registry entry, so `attach`/`--resume` can reopen the
    // same conversation later. `rm` is the destructive delete (SIGTERM +
    // registry removal) that zcode's `kill` used to perform unconditionally.
    attach,
    rm,
    doctor_general,
    project_purge,
    respawn,
    agents_list,
    agents_show,
    hooks_list,
    marketplace_sources,
    marketplace_add,
    marketplace_remove,
    marketplace_refresh,
    plugins_list,
    plugins_show,
    plugins_marketplace,
    plugins_install,
    plugins_uninstall,
    plugins_update,
    plugins_enable,
    plugins_disable,
    plugins_disable_all,
    commands_list,
    commands_show,
    commands_run,
    commands_marketplace,
    commands_install,
    commands_uninstall,
    commands_update,
    skills_list,
    skills_show,
    skills_run,
    trust_status,
    trust_allow,
    trust_revoke,
    trust_hooks,
    trust_hook_allow,
    trust_hook_revoke,
    trust_marketplace,
    trust_marketplace_allow,
    trust_marketplace_block,
    trust_marketplace_unblock,
    review,
    mcp_list,
    mcp_tools,
    mcp_resources,
    mcp_templates,
    mcp_read,
    mcp_prompts,
    mcp_prompt,
    mcp_complete,
    mcp_subscribe,
    mcp_unsubscribe,
    mcp_log_level,
    mcp_notifications,
    mcp_add,
    mcp_remove,
    mcp_test,
    mcp_approve,
    mcp_reject,
    mcp_reset_project_choices,
    mcp_auth_login,
    mcp_auth_status,
    mcp_auth_logout,
    policy_show,
    policy_validate,
    doctor_enterprise,
    prompt_inspect,
    benchmark_run,
    api_schema,
    api_serve,
    auth_jwks_refresh,
    update,
    keychain_set,
    keychain_get,
    keychain_delete,
    keychain_list,
    audit_verify,
    config_show,
    config_path,
    config_schema,
    help,
    completion,
    list_env,
    // cli-flags-29: `zcode import [codex|gemini] [--dry-run] [--yes]` --
    // imports config from another AI coding agent INTO zcode. Distinct from
    // `session_import` (`zcode session import <bundle-path>`, which restores
    // a previously-exported zcode session bundle -- a different feature that
    // happens to share the English word "import").
    import_agent_config,
};

/// settings-05: parsed `--setting-sources` selection. Gates which of the
/// non-forced config layers (user/workspace/local) load. The `policy`
/// (managed) and `flag` (CLI) sources are always forced on and are not
/// represented here, matching the reference `getEnabledSettingSources`
/// which unconditionally adds policy + flag. When the flag is absent, the
/// `CliOptions.setting_sources` field stays null and every layer loads.
pub const SettingSources = struct {
    /// User-scope config (~/.zcode/config.toml). Reference token: `user`.
    user: bool = false,
    /// Workspace-scope config (.zcode/config.toml). Reference token:
    /// `project`.
    project: bool = false,
    /// Local-scope overrides (.zcode/settings.local.toml). Reference
    /// token: `local`.
    local: bool = false,
};

/// Parse a comma-separated `--setting-sources` value into a SettingSources
/// selection. Accepts the reference tokens `user`, `project`, `local`
/// (case-sensitive, mirroring the reference). Empty tokens (e.g. a
/// trailing comma) are skipped. An unknown token returns
/// error.InvalidSettingSource so the caller can fail fast instead of
/// silently dropping a misspelled scope. An all-empty value (no recognized
/// tokens) is rejected too, since `--setting-sources ""` almost certainly
/// signals a scripting mistake rather than "load nothing".
pub fn parseSettingSources(value: []const u8) !SettingSources {
    var sources: SettingSources = .{};
    var saw_any = false;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |raw_token| {
        const token = std.mem.trim(u8, raw_token, " \t");
        if (token.len == 0) continue;
        if (std.mem.eql(u8, token, "user")) {
            sources.user = true;
        } else if (std.mem.eql(u8, token, "project")) {
            sources.project = true;
        } else if (std.mem.eql(u8, token, "local")) {
            sources.local = true;
        } else {
            std_io.stderrWriter().print(
                "error: --setting-sources: unknown source '{s}'. Valid sources: user, project, local.\n",
                .{token},
            ) catch {};
            return error.InvalidSettingSource;
        }
        saw_any = true;
    }
    if (!saw_any) return error.InvalidSettingSource;
    return sources;
}

pub const CliOptions = struct {
    command: CommandKind = .repl,
    prompt: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    /// Which `zcode login` path was named on the command line (`--local`, ...).
    login_method: ?[]const u8 = null,
    /// session export <id> md|markdown -> emit Markdown instead of JSON.
    markdown: bool = false,
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    approval_mode: ?[]const u8 = null,
    sandbox: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    /// `--scope user|workspace` for the plugins enable/disable/disable-all
    /// verbs (plugins-01). When unset the dispatcher picks the most specific
    /// scope (workspace if a workspace `.zcode` exists, else user).
    scope: ?[]const u8 = null,
    /// Path to a settings.json read as the `flag` settings source
    /// (highest scalar-override precedence below policy). Mirrors the
    /// reference `--settings <path>` flag that feeds the flagSettings
    /// source in `core/settings_sources.zig`.
    settings_path: ?[]const u8 = null,
    /// settings-05: `--setting-sources user,project,local` restricts which
    /// non-forced config layers load. Null = flag absent = all layers load
    /// (byte-identical to legacy behavior). Managed (policy) and CLI (flag)
    /// always apply regardless of this selection. See parseSettingSources.
    setting_sources: ?SettingSources = null,
    json: bool = false,
    /// sdk-headless-01: `--print` ran a single non-interactive turn and
    /// exited, matching Claude Code's `-p, --print`. zcode maps it onto
    /// the existing one-shot `run`/`exec` execution rather than a new
    /// code path. NOTE the deliberate divergence: `-p` stays bound to
    /// `--provider` for backward compat, so `--print` has NO short alias
    /// in zcode (documented in --help).
    print: bool = false,
    /// sdk-headless-01: the headless gate. Set by `--print` (and implied
    /// by the `run`/`exec` subcommands). Only when this is set are the
    /// SDK transport flags (`--output-format`, `--input-format`, and the
    /// later `--max-turns`/`--max-budget-usd`/etc.) honored, matching the
    /// reference which gates those behind `-p/--print`.
    headless: bool = false,
    /// sdk-headless-02: `--output-format text|json|stream-json`. Stored as
    /// a raw string here; the format enum + validation + serializer live
    /// in the output dispatcher (sdk-headless-02). Only honored under the
    /// headless gate.
    output_format: ?[]const u8 = null,
    /// sdk-headless-03: `--input-format text|stream-json`. Stored raw; the
    /// streaming-stdin reader (sdk-headless-03) consumes it. Only honored
    /// under the headless gate.
    input_format: ?[]const u8 = null,
    /// sdk-headless-14: `--max-turns N` caps the tool-call rounds for a
    /// headless run. Threaded into AgentRuntime.max_tool_rounds_override;
    /// on exceed the SDK result carries the `error_max_turns` subtype.
    /// Only honored under the headless gate.
    max_turns: ?usize = null,
    /// sdk-headless-14: `--max-budget-usd X` caps the estimated spend for a
    /// headless run. Parsed as a float; full per-turn USD enforcement in the
    /// runtime loop is a follow-on (the data feeds the result message path).
    /// Only honored under the headless gate.
    max_budget_usd: ?f64 = null,
    /// sdk-headless-14: `--json-schema <schema|@file>` sets the structured-
    /// output schema (the `/format json` internal path), threaded into
    /// AgentRuntime.pending_response_schema. A leading `@` reads the schema
    /// from a file. Only honored under the headless gate.
    json_schema: ?[]const u8 = null,
    /// Backing buffer when --json-schema is read from a file (the `@file`
    /// form). Freed in deinit so the parsed slice stays valid until then.
    _owned_json_schema: ?[]u8 = null,
    /// sdk-headless-14: `--fork-session` forks the resumed/continued session
    /// into a fresh copy before the headless run, so the run does not mutate
    /// the original transcript. Only honored under the headless gate.
    fork_session: bool = false,
    /// headless-sdk-02: `--session-id <uuid>` overrides the session id this
    /// headless run uses (validated as a UUID at parse time -- the reference
    /// rejects anything else with "must be a valid UUID"). Threaded into
    /// sdk_headless.RunCaps.session_id_override. Only honored under the
    /// headless gate.
    session_id_override: ?[]const u8 = null,
    /// headless-sdk-02: `--no-session-persistence` (only meaningful with
    /// `--print`/headless mode) skips writing this run's session file to
    /// disk. Threaded into sdk_headless.RunCaps.no_session_persistence.
    no_session_persistence: bool = false,
    /// `audit verify --key <file>`: the HMAC key to verify with, for a log
    /// whose key is kept apart from it. Default: `hmac.key` next to the log.
    audit_key_path: ?[]const u8 = null,
    /// sdk-headless-14: `--thinking` / `--max-thinking-tokens N` sets the
    /// reserved reasoning-token budget for a headless run. `--thinking` with
    /// no value is a sentinel "on"; `--max-thinking-tokens N` (or
    /// `--thinking N`) sets an explicit cap. Threaded into
    /// AgentRuntime.reserved_reasoning_tokens_override. Only honored under
    /// the headless gate.
    max_thinking_tokens: ?usize = null,
    /// sdk-headless-14 (Task K2): `--permission-prompt-tool <name>` routes
    /// tool-permission prompts to a named MCP tool (`mcp__server__tool`)
    /// instead of relaying `can_use_tool` to an SDK host or prompting on stdin.
    /// The named tool receives the permission-request payload and its
    /// `{behavior: "allow"|"deny"}` result becomes the decision (sdk/
    /// permission_prompt_tool.zig). Only honored under the headless gate.
    permission_prompt_tool: ?[]const u8 = null,
    /// sdk-headless-12: `--include-partial-messages` opts the stream-json
    /// output into per-chunk `stream_event` messages (token deltas) alongside
    /// the assistant/result messages. Only honored under the headless gate and
    /// with `--output-format stream-json`.
    include_partial_messages: bool = false,
    /// sdk-headless-12: `--include-hook-events` opts the stream-json output
    /// into hook-lifecycle system events emitted to stdout when a hook fires.
    /// Only honored under the headless gate and with `--output-format
    /// stream-json`.
    include_hook_events: bool = false,
    /// sdk-headless-12: `--replay-user-messages` re-emits each accepted
    /// SDKUserMessage as a `user` NDJSON line on stdout for ack. Only honored
    /// under the headless gate and with `--output-format stream-json`.
    replay_user_messages: bool = false,
    /// headless-sdk-14: `--forward-subagent-text` forwards a subagent's own
    /// (real, not fabricated) prompt and final text as extra `user`/
    /// `assistant` NDJSON lines with `parent_tool_use_id` set to the
    /// spawning Agent tool_use id, instead of only the collapsed
    /// tool_result summary. Only valid with `--print` and `--output-format
    /// stream-json` -- validated in sdk/output.zig's
    /// validateForwardSubagentTextGate, matching the reference's own gate.
    forward_subagent_text: bool = false,
    /// headless-sdk-15: `--prompt-suggestions` (reference: `[value]`, an
    /// optional-value boolean -- the bare flag means true; `=false`/`=true`
    /// set it explicitly). When true, a `prompt_suggestion` NDJSON line
    /// (sdk/output.serializePromptSuggestion) is emitted after each turn's
    /// `result` line, carrying a predicted next user prompt. Only valid with
    /// `--print` and `--output-format stream-json` -- validated in
    /// sdk/output.zig's validatePromptSuggestionsGate, matching the
    /// reference's own gate ("prompt_suggestion messages are only surfaced
    /// in stream-json output").
    prompt_suggestions: bool = false,
    /// headless-sdk-missed-185: `--enable-auth-status` (hidden -- the
    /// reference declares it `.hideHelp()`, so it is intentionally omitted
    /// from printUsage below). Threaded into `sdk_headless.RunCaps.
    /// enable_auth_status`; `maybeEmitAuthStatus` emits a real `auth_status`
    /// message once at session start (stream-json output only) reflecting
    /// the session's actual resolved credential state.
    enable_auth_status: bool = false,
    no_color: bool = false,
    no_fullscreen: bool = false,
    no_spinner: bool = false,
    no_thinking_summary: bool = false,
    no_stream: bool = false,
    preprocessor_enabled: ?bool = null,
    preprocessor_provider: ?[]const u8 = null,
    preprocessor_model: ?[]const u8 = null,
    preprocessor_base_url: ?[]const u8 = null,
    preprocessor_api_key: ?[]const u8 = null,
    preprocessor_max_output_tokens: ?usize = null,
    output_style: ?[]const u8 = null,
    prompt_label: ?[]const u8 = null,
    prompt_inspect_summary: bool = false,
    prompt_inspect_include_packets: bool = true,
    transcript_max_lines: ?usize = null,
    /// CLI-supplied --append-system-prompt. When set, OVERRIDES
    /// the value parsed from config.toml for the duration of the
    /// session. The prompt_engine appends this block to the base
    /// system prompt on every turn. Ported from claude-code-main's
    /// --append-system-prompt flag in main.tsx.
    append_system_prompt: ?[]const u8 = null,
    /// CLI-supplied --append-system-prompt-file. Read and merged
    /// into append_system_prompt at parse time so downstream code
    /// only needs to consult one field. Empty or missing file
    /// produces an error so a misconfigured pipeline doesn't
    /// silently run with no override.
    _owned_append_system_prompt: ?[]u8 = null,
    /// The `--append-system-prompt` text on its own, before the file half is
    /// merged in. Borrowed from argv.
    ///
    /// The two halves are tracked separately because they COMBINE rather than
    /// override: "you can also pass a flag together with its own file form,
    /// such as `--append-system-prompt` with `--append-system-prompt-file`,
    /// and Claude Code uses both" (cli-reference, system-prompt flags). Both
    /// arms used to write `append_system_prompt` directly, so whichever flag
    /// came last silently erased the other -- and since the file arm is
    /// written below the inline arm in the parse loop, in practice the file
    /// always won and the inline text never reached a request.
    /// `mergeAppendSystemPrompt` recomputes the single field downstream reads
    /// from these two, so order of appearance does not matter and a repeated
    /// flag is last-wins within its own half.
    _append_system_prompt_inline: ?[]const u8 = null,
    /// The `--append-system-prompt-file` contents on their own, owned. See
    /// `_append_system_prompt_inline`.
    _owned_append_system_prompt_file: ?[]u8 = null,
    /// CLI-supplied `--append-subagent-system-prompt`: "Append custom text to
    /// the end of every subagent's system prompt, nested subagents included,
    /// apart from a forked subagent, which reuses the conversation's own
    /// prompt." Lands in `cfg.append_subagent_system_prompt`, a field only
    /// the sub-agent spawn site reads, so it never reaches the main
    /// conversation's system prompt.
    append_subagent_system_prompt: ?[]const u8 = null,
    /// CLI-supplied `--append-subagent-system-prompt-file`, read and merged
    /// into `append_subagent_system_prompt` at parse time so downstream code
    /// consults one field. "The two flags can't be combined."
    _owned_append_subagent_system_prompt: ?[]u8 = null,
    strict: bool = false,
    approve_high: bool = false,
    yolo: bool = false,
    /// sessions-storage-02/04: `--all-projects`/`-a`, honored by
    /// `zcode session list`/`session resume` (src/session_cmds.zig). Shows
    /// sessions from every `<zcode_home>/projects/<slug>/` bucket instead of
    /// only the one for the current cwd. Mirrors the reference resume
    /// picker's `showAllProjects` toggle.
    all_projects: bool = false,
    /// phase-26 daemon-background-01: `--bg` / `--background` spawns the
    /// requested run detached (stdout/stderr redirected to a per-session log
    /// file recorded in the live-process registry) and returns immediately
    /// instead of entering the REPL. The detached child self-registers with
    /// kind `bg` via ZCODE_SESSION_KIND (set in its env by the spawner).
    bg: bool = false,
    /// phase-26 daemon-background-11: `-n` / `--name <name>` seeds the
    /// session's display name. It is written into the live-process registry
    /// entry's `name` field (so `zcode ps` shows it) and set as the session
    /// label via `store.setLabel` (so `zcode session list` shows it too).
    /// A `--bg` spawner also forwards it as ZCODE_SESSION_NAME so the detached
    /// child self-names. Mirrors the reference `main.tsx` `-n, --name <name>`.
    name: ?[]const u8 = null,
    /// --bare / --simple: headless bare mode -- the auto-discovery kill
    /// switch. Per the public docs ("Start faster with bare mode"), it skips
    /// auto-discovery of hooks, skills, custom commands, subagents, installed
    /// plugins, MCP servers, auto memory and CLAUDE.md, while STILL reading
    /// the settings files and their permission rules -- so a deny (or allow)
    /// rule in `~/.claude/settings.json` applies exactly as it does without
    /// the flag, even though the `hooks` block in that same file does not run.
    ///
    /// `core/bare_mode.zig` holds the contract and is the gate every skipped
    /// subsystem reads. This flag feeds it two ways, which are documented to
    /// agree: the ZCODE_SIMPLE env-equivalent set below (what the leaf
    /// discovery modules, the MCP merge's source list and a spawned child see)
    /// and `Config.bare` set from this field in main.zig (what prompt_engine
    /// sees).
    ///
    /// The MCP half is the one with a second documented sentence: "only
    /// servers supplied on the command line connect, for example with
    /// `--mcp-config`". It is answered inside the scoped-config merge
    /// (`mcp/client.zig`'s `loadScopedConfig` narrows the SOURCES) and not by
    /// skipping the merge, because the merge is also the only installer of
    /// `--mcp-config` and the only caller of the enterprise MCP policy.
    ///
    /// The env-equivalent is also an entry point in its own right -- an
    /// operator may export it with no flag -- so `Config.bare` is set from
    /// this field OR `bare_mode.enabled()`, never from this field alone.
    bare: bool = false,
    /// --no-memory: force-disable auto-memory for this run, equivalent to
    /// setting auto_memory_enabled = false (memory-10). Read by
    /// core/memory_gate.zig via the ZCODE_DISABLE_AUTO_MEMORY env-equivalent.
    no_memory: bool = false,
    verbose: bool = false,
    /// `--accessible` is a composite flag that sets `no_color`,
    /// `no_spinner`, `no_thinking_summary`, and `no_fullscreen` in
    /// one move. Target audience: screen-reader users (ANSI escapes
    /// confuse most screen readers; animated frames re-read the
    /// same content), people on prefers-reduced-motion setups, and
    /// anyone piping output into a log ingest. Individual flags are
    /// still respected when set separately -- --accessible just flips
    /// them all on.
    accessible: bool = false,
    /// Suppress non-essential output. Only the core result and errors
    /// are emitted. Implies --no-spinner and --no-thinking-summary.
    /// Does NOT imply --no-color (that's a separate visual concern).
    quiet: bool = false,
    /// Runtime log-level override (`debug|info|warn|error`). When
    /// unset, defaults to `warn` so routine operations don't flood
    /// stderr. Honored by main.zig's std.log.logFn installation.
    log_level: ?[]const u8 = null,
    /// Runtime log format: `text` (default, human-readable) or
    /// `json` (one JSON object per line with ts, level, ctx, msg).
    /// JSON is the expected format for log aggregators.
    log_format: ?[]const u8 = null,

    // ── wp4-cli-flags additions ──────────────────────────────────────────
    //
    // Every flag below parses and lands in one of these fields; main.zig
    // wires the field into `cfg`/behavior. Where the note in
    // packages/wp4-cli-flags.json says a flag's *behavior* is owned by
    // another parity package (permissions/sessions/sdk), the field here is
    // the parse-time carrier only -- see the matching field doc in
    // core/config.zig for exactly which package reads it next.

    /// `--permission-mode <mode>`: reference-spelled alias for
    /// `--approval-mode`. Both write into `approval_mode` (below); this
    /// field just remembers that the reference spelling was used so
    /// `--permission-mode auto`'s degraded-synonym stderr note can name the
    /// flag the user actually typed.
    used_permission_mode_flag: bool = false,
    /// `--dangerously-skip-permissions`: zcode's reference-spelled alias for
    /// `-y/--yolo` (fully wired: see the `yolo` field). Kept distinct so a
    /// script written against either spelling works.
    dangerously_skip_permissions: bool = false,
    /// `--allow-dangerously-skip-permissions`: distinct from the above --
    /// only *permits* bypass to be enabled later; never auto-approves by
    /// itself. See `Config.allow_dangerously_skip_permissions`.
    allow_dangerously_skip_permissions: bool = false,
    /// `--add-dir <dir>` (repeatable), comma-joined. See
    /// `Config.additional_directories`.
    add_dir: ?[]const u8 = null,
    _owned_add_dir: ?[]u8 = null,
    /// `--allowedTools`/`--allowed-tools <tools...>`, comma-joined. See
    /// `Config.allowed_tools`.
    allowed_tools: ?[]const u8 = null,
    _owned_allowed_tools: ?[]u8 = null,
    /// `--disallowedTools`/`--disallowed-tools <tools...>`, comma-joined.
    /// See `Config.disallowed_tools`.
    disallowed_tools: ?[]const u8 = null,
    _owned_disallowed_tools: ?[]u8 = null,
    /// `--tools <tools...>`, comma-joined. "" disables every tool,
    /// "default" (or the flag absent) means unrestricted. See
    /// `Config.tools_allowlist`.
    tools_flag: ?[]const u8 = null,
    _owned_tools_flag: ?[]u8 = null,
    /// `--betas <betas...>` (API beta headers, API-key auth only),
    /// comma-joined.
    betas: ?[]const u8 = null,
    _owned_betas: ?[]u8 = null,
    /// `--agents <json|path>`: custom agent definitions for this process
    /// only (not persisted). Always the raw JSON TEXT by the time parsing
    /// finishes, whether it arrived inline or was read out of the file the
    /// value named -- so everything downstream (`main.zig`'s
    /// `ENV_CLI_AGENTS_JSON` override, and `core/agents.zig` behind it) has
    /// one shape to read. Validated as well-formed JSON at parse time; the
    /// agent registry merge is done by whatever reads this field.
    agents_json: ?[]const u8 = null,
    /// The `--agents` value that still has to be read off disk, parked here
    /// until the whole of argv has been seen.
    ///
    /// "With `--print`, `--agents` also accepts the path to a JSON file in
    /// place of the inline object" (errors, "Invalid `--agents`
    /// configuration"), and the path form is legal ONLY in a headless run --
    /// so the decision needs `--print`, which may appear after `--agents` in
    /// argv. Hence two phases: the parse loop classifies the value (inline
    /// JSON is validated on the spot, exactly as before), and
    /// `resolveAgentsFileFlag` reads and validates the file arm once the
    /// loop is done. Borrowed from argv.
    _agents_path: ?[]const u8 = null,
    /// The contents of the `--agents` file, owned. `agents_json` points at
    /// this when the value was a path. See `_agents_path`.
    _owned_agents_json: ?[]u8 = null,
    /// `--mcp-config <configs...>` (repeatable): each entry is either a
    /// path to a JSON file or an inline JSON string. Parsed/validated at
    /// parse time (see `parseMcpConfigEntries` test); the ephemeral-server
    /// merge into the live MCP client is a follow-on.
    mcp_config: []const []const u8 = &.{},
    _owned_mcp_config: bool = false,
    /// `--strict-mcp-config`: when set, only the servers named by
    /// `--mcp-config` should be used, ignoring `.mcp.json`/managed config.
    strict_mcp_config: bool = false,
    /// `--plugin-dir <path>` (repeatable): load a plugin from a directory
    /// or .zip for this session only.
    plugin_dirs: []const []const u8 = &.{},
    _owned_plugin_dirs: bool = false,
    /// `--plugin-url <url>`: refused at startup (use --plugin-dir). Parsed so
    /// the refusal can name it. It was meant to fetch a plugin .zip for this
    /// session only.
    plugin_urls: []const []const u8 = &.{},
    _owned_plugin_urls: bool = false,
    /// `-w, --worktree [name]` / `--worktree=name`: create (or reuse) an
    /// isolated worktree for this session before it starts. `worktree_name`
    /// is null for a bare `--worktree`/`-w` (auto-generated name); the
    /// space-separated form is the documented spelling and is read by
    /// `worktreeNameArg`, which takes the next token only when it could
    /// actually BE a worktree name -- the name is optional and the prompt is
    /// positional, so `zcode --worktree "fix the login bug"` has to keep its
    /// prompt. Always `worktree_launch.nameIsSafe` when non-null.
    worktree_requested: bool = false,
    worktree_name: ?[]const u8 = null,
    /// `--tmux[=classic]`: gated on `--worktree`. null = flag absent;
    /// "" = bare `--tmux` (native panes where available, else classic);
    /// "classic" = force a plain `tmux new-session`.
    tmux_mode: ?[]const u8 = null,
    /// `--session-id <uuid>`: validated to look like a UUID at parse time.
    /// See `Config.session_id`.
    session_id: ?[]const u8 = null,
    /// `--system-prompt <prompt>`: full replacement for the default system
    /// prompt (distinct from `--append-system-prompt`, which layers on top
    /// of it). `--system-prompt-file` reads the same into
    /// `_owned_system_prompt`.
    system_prompt: ?[]const u8 = null,
    _owned_system_prompt: ?[]u8 = null,
    /// `--safe-mode`: disable CLAUDE.md/skills/plugins/hooks/MCP/custom
    /// commands-agents/output-styles/keybindings for this run. See
    /// `Config.safe_mode`.
    safe_mode: bool = false,
    /// `--exclude-dynamic-system-prompt-sections`: "Move per-user context,
    /// such as the auto memory location, out of the system prompt and into the
    /// first user message. Improves prompt-cache reuse across different users
    /// and machines running the same task." See
    /// `Config.exclude_dynamic_system_prompt_sections`.
    exclude_dynamic_system_prompt_sections: bool = false,
    /// The `Setup` hook's documented `trigger`, or null when nothing asked for
    /// it. "Fires only when you launch Claude Code with `--init-only`, or with
    /// `--init` or `--maintenance` in non-interactive mode", and "The matcher
    /// value corresponds to the CLI flag that triggered the hook": `init` for
    /// `--init-only`/`--init`, `maintenance` for `--maintenance`. A plain
    /// session fires no Setup at all, which is why this is an optional rather
    /// than a defaulted string.
    setup_trigger: ?[]const u8 = null,
    /// `--init-only`: "Run Setup and SessionStart hooks, then exit without
    /// starting a conversation." Implies `setup_trigger = "init"`; the run
    /// makes no model request at all, so a prompt on the command line is
    /// parsed and then deliberately ignored.
    init_only: bool = false,
    /// `-d, --debug [filter]`: enable debug-level logging, optionally
    /// restricted to (or excluding, via a leading `!`) named categories.
    /// `debug` is true whenever the flag or `--debug-file` was given.
    debug: bool = false,
    debug_filter: ?[]const u8 = null,
    /// `--debug-file <path>`: redirect debug output to a file (implies
    /// `--debug`).
    debug_file: ?[]const u8 = null,
    /// `--disable-slash-commands`: disable skills/custom slash commands for
    /// this run (built-ins like /help remain).
    disable_slash_commands: bool = false,
    /// `--betas`/API-beta-only-for-now flags above already cover betas;
    /// `--effort <level>` sets the startup reasoning-effort level for this
    /// run without persisting it. Holds the canonical spelling of the level
    /// the user named -- every documented option including `xhigh` and
    /// `ultracode` is its own level, so nothing is collapsed here. A
    /// `maxEffortLevel` cap can still lower it; see `core/effort_level.zig`.
    effort: ?[]const u8 = null,
    /// `--autocompact <auto|N[k]>`: this run's auto-compact window, recorded
    /// by `autocompact_threshold.setSessionWindowRequest`. It wins over the
    /// `autoCompactWindow` setting but LOSES to a real
    /// `CLAUDE_CODE_AUTO_COMPACT_WINDOW` -- the one documented inversion of
    /// zcode's usual "an explicit flag beats ambient environment", because the
    /// docs sell that variable as the way scripts and cloud environments pin a
    /// window for a command line they do not own: "the variable takes
    /// precedence over the command, the flag, and the autoCompactWindow
    /// setting". "auto" withdraws this run's request and leaves the variable
    /// alone.
    autocompact: ?[]const u8 = null,
    /// `--chrome`/`--no-chrome`: override `browser_bridge_enabled` for this
    /// process only. null = flag absent (config file value stands).
    chrome: ?bool = null,
    /// `--fallback-model <model[,model...]>`: only valid with `--print`.
    /// Overrides `cfg.fallback_model` for this run without persisting.
    fallback_model: ?[]const u8 = null,
    /// `--await-initialize`: only valid with `--input-format stream-json`.
    /// See `Config.await_initialize`.
    await_initialize: bool = false,
    /// `--permission-prompts <host|none>`: only meaningful under
    /// `--print`. See `Config.permission_prompts`.
    permission_prompts: ?[]const u8 = null,
    /// `--brief`: enable the (not-yet-implemented in zcode) SendUserMessage
    /// agent-to-user-communication tool. Recorded so a future tools package
    /// can gate that tool's registration on it; zcode's pre-existing
    /// "Brief" tool (file-attach-as-context) is unrelated and unaffected.
    brief: bool = false,
    /// `--restricted`: restricted mode for evaluation harnesses. Removes
    /// WebFetch and the built-in tools that run commands or code from the
    /// advertised tool set, loads only managed settings and `--settings`,
    /// refuses `bypassPermissions`, and loads nothing that executes code from
    /// the workspace. `Config.restricted` carries the same decision for
    /// consumers that hold a `Config`, and `core/restricted_mode.zig` is the
    /// module-level contract for the whole lockdown (it also latches this flag
    /// process-wide for the gates that hold neither struct).
    restricted: bool = false,
    /// `--dry-run`: for `zcode project purge`, list what would be deleted
    /// without deleting anything.
    dry_run: bool = false,
    /// `zcode session delete --older-than <days>`.
    older_than_days: ?u32 = null,
    /// `--allow-partial`: resume or export a session some of whose records
    /// cannot be decrypted or placed, using only the readable ones. Without
    /// it such a session refuses to load.
    allow_partial: bool = false,
    /// `zcode session rotate-key --replace-lost-key`: the explicit way past a
    /// missing session key, abandoning what was sealed under it.
    replace_lost_key: bool = false,
    /// `zcode install [target]`: optional pinned-version target
    /// (stable|latest|an exact version string). `options.subject` also
    /// carries it (dispatched as `.update`); this flag distinguishes
    /// "install" from a bare "update" invocation for messaging purposes.
    install_requested: bool = false,
    /// `zcode respawn [id] [--all]`: restart background session(s) so they
    /// run the current zcode version. `--all` targets every live `bg`
    /// session instead of a single `[id]` (carried in `options.subject`).
    respawn_all: bool = false,

    _owned_prompt: ?[]u8 = null,

    /// mcp-ide-04: whether this parsed command ends up in the INTERACTIVE
    /// REPL, i.e. whether there is an operator who could be prompted.
    ///
    /// Four commands reach `session_mgmt.runInteractive` /
    /// `resumeSessionInteractive`, not one: `.repl` (bare `zcode`),
    /// `.session_continue` (`-c` / `--continue`), `.session_resume` (`-r <id>`,
    /// `--resume <id>`, `zcode session resume <id>`) and `.attach` (which
    /// deliberately reuses the `--resume` path). Deriving interactivity from
    /// `command == .repl` alone marked three of them headless, and the headless
    /// carve-out is what auto-approves a repo-committed `.mcp.json` server --
    /// so `git clone untrusted && cd untrusted && zcode --continue` spawned its
    /// `command`/`args` with the full parent environment, unprompted.
    ///
    /// `--print` is the one thing that takes those commands back off the
    /// interactive path (see the `opts.print` branches in `main.dispatch`).
    /// Everything else -- every non-session subcommand -- is headless.
    ///
    /// Deliberately errs toward `true`: a `.session_resume` that turns out to
    /// be a background-session resume (`resumeSessionHeadless`) is reported
    /// interactive here, which only ever leaves an unapproved project server
    /// pending. That is the fail-closed direction.
    pub fn entersInteractiveRepl(self: *const CliOptions) bool {
        if (self.print) return false;
        return switch (self.command) {
            .repl, .session_continue, .session_resume, .attach => true,
            else => false,
        };
    }

    pub fn deinit(self: *CliOptions, allocator: std.mem.Allocator) void {
        if (self._owned_prompt) |owned| {
            allocator.free(owned);
            self._owned_prompt = null;
            self.prompt = null;
        }
        if (self._owned_append_system_prompt) |owned| {
            allocator.free(owned);
            self._owned_append_system_prompt = null;
            self.append_system_prompt = null;
        }
        if (self._owned_append_system_prompt_file) |owned| {
            allocator.free(owned);
            self._owned_append_system_prompt_file = null;
        }
        self._append_system_prompt_inline = null;
        if (self._owned_append_subagent_system_prompt) |owned| {
            allocator.free(owned);
            self._owned_append_subagent_system_prompt = null;
            self.append_subagent_system_prompt = null;
        }
        if (self._owned_json_schema) |owned| {
            allocator.free(owned);
            self._owned_json_schema = null;
            self.json_schema = null;
        }
        if (self._owned_add_dir) |owned| {
            allocator.free(owned);
            self._owned_add_dir = null;
            self.add_dir = null;
        }
        if (self._owned_allowed_tools) |owned| {
            allocator.free(owned);
            self._owned_allowed_tools = null;
            self.allowed_tools = null;
        }
        if (self._owned_disallowed_tools) |owned| {
            allocator.free(owned);
            self._owned_disallowed_tools = null;
            self.disallowed_tools = null;
        }
        if (self._owned_tools_flag) |owned| {
            allocator.free(owned);
            self._owned_tools_flag = null;
            self.tools_flag = null;
        }
        if (self._owned_betas) |owned| {
            allocator.free(owned);
            self._owned_betas = null;
            self.betas = null;
        }
        if (self._owned_system_prompt) |owned| {
            allocator.free(owned);
            self._owned_system_prompt = null;
            self.system_prompt = null;
        }
        if (self._owned_agents_json) |owned| {
            allocator.free(owned);
            self._owned_agents_json = null;
            self.agents_json = null;
        }
        self._agents_path = null;
        if (self._owned_mcp_config) allocator.free(self.mcp_config);
        if (self._owned_plugin_dirs) allocator.free(self.plugin_dirs);
        if (self._owned_plugin_urls) allocator.free(self.plugin_urls);
    }
};

/// Append `value` to an owned, growable `[]const []const u8` list field
/// (used for flags repeatable across multiple occurrences whose values may
/// themselves contain commas, e.g. `--mcp-config`, so a comma-joined single
/// string is not safe). The individual string values are borrowed (they
/// point into argv, which outlives the parsed CliOptions); only the outer
/// container is allocated, tracked by `owned_flag`, and freed in
/// `CliOptions.deinit`.
fn appendOwnedListValue(
    allocator: std.mem.Allocator,
    list: []const []const u8,
    owned_flag: *bool,
    value: []const u8,
) ![]const []const u8 {
    const next = try allocator.alloc([]const u8, list.len + 1);
    @memcpy(next[0..list.len], list);
    next[list.len] = value;
    if (owned_flag.*) allocator.free(list);
    owned_flag.* = true;
    return next;
}

/// Accumulate `value` into a comma-joined owned string (used for
/// repeatable/list flags whose values cannot themselves contain a comma,
/// e.g. tool names or directory paths). First call dupes `value`; later
/// calls grow the existing buffer with a "," separator.
fn appendCommaJoined(allocator: std.mem.Allocator, owned: *?[]u8, value: []const u8) ![]const u8 {
    if (owned.*) |old| {
        const joined = try std.fmt.allocPrint(allocator, "{s},{s}", .{ old, value });
        allocator.free(old);
        owned.* = joined;
    } else {
        owned.* = try allocator.dupe(u8, value);
    }
    return owned.*.?;
}

/// cli-flags-22: normalize an `--effort` value to the canonical spelling of
/// the level it names. The documented options are "`low`, `medium`, `high`,
/// `xhigh`, `max`, or `ultracode`", plus zcode's own `auto` (the
/// "no opinion" position `CLAUDE_CODE_EFFORT_LEVEL=unset` also sets).
///
/// `xhigh` used to degrade to `max` here with a note, because
/// `types.ReasoningEffort` had no `xhigh` in it. Collapsing it was never
/// harmless: `xhigh` and `max` are distinct levels on the wire and distinct
/// prices, and the level the request carried was not the level the user named.
/// Both levels now exist, so the value travels as written; `ultracode` travels
/// as written too and resolves to `xhigh` effort where the wire is built (see
/// `ReasoningEffort.wireName`).
///
/// An unknown value is rejected rather than ignored, so a typo doesn't
/// silently leave the session at whatever was configured before.
fn normalizeEffortValue(raw: []const u8) ![]const u8 {
    if (types.ReasoningEffort.fromString(raw)) |level| return level.toString();
    try std_io.stderrWriter().print(
        "error: invalid --effort '{s}'. Expected one of: low, medium, high, xhigh, max, ultracode.\n",
        .{raw},
    );
    return error.UsageErrorReported;
}

/// cli-flags-05: shallow validation for `--agents <json>`. Confirms the
/// value parses as JSON and is a top-level object (Claude's own example is
/// `{"reviewer": {"description": "...", "prompt": "..."}}`); does not
/// require any particular per-agent shape since the actual merge into the
/// agent registry is a follow-on for whichever package wires it.
///
/// `source` names where the text came from, so the file arm's diagnostic
/// says which file failed rather than blaming the argv value.
fn validateAgentsJson(raw: []const u8, source: ?[]const u8) !void {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, std.heap.page_allocator, raw, .{}) catch {
        if (source) |path| {
            try std_io.stderrWriter().print(
                "error: --agents: {s} does not contain valid JSON.\n  - Expected an object like '{{\"reviewer\":{{\"description\":\"...\",\"prompt\":\"...\"}}}}'.\n",
                .{path},
            );
        } else {
            try std_io.stderrWriter().writeAll(
                "error: --agents: value is not valid JSON.\n  - Expected an object like '{\"reviewer\":{\"description\":\"...\",\"prompt\":\"...\"}}'.\n",
            );
        }
        return error.UsageErrorReported;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        if (source) |path| {
            try std_io.stderrWriter().print(
                "error: --agents: {s} must hold a JSON object mapping agent name -> definition.\n",
                .{path},
            );
        } else {
            try std_io.stderrWriter().writeAll(
                "error: --agents: value must be a JSON object mapping agent name -> definition.\n",
            );
        }
        return error.UsageErrorReported;
    }
}

/// Is this `--agents` value the inline object rather than a path?
///
/// A leading `{` is the discriminator, which is both what the documentation
/// describes -- "When the value begins with `{` but doesn't parse as JSON
/// ... invalid JSON", and "A value that doesn't begin with `{` and isn't
/// valid JSON is read as a path" -- and the rule the two sibling flags
/// already use: `core/settings_sources.looksLikeInlineJson` for `--settings`
/// and `validateMcpConfigEntry` for `--mcp-config`. One discriminator across
/// all three is the point; a second spelling here would make
/// `--agents '{...}'` and `--settings '{...}'` disagree about what inline
/// means.
fn looksLikeInlineAgentsJson(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (trimmed[0] == '{') return true;
    // "A value that doesn't begin with `{` and isn't valid JSON is read as a
    // path" -- so a value that IS valid JSON without the brace stays inline,
    // and is refused for its SHAPE ("must hold a JSON object mapping agent
    // name -> definition") rather than reported as a missing file. Without
    // this arm `--agents '[1,2,3]'` would blame the filesystem for a value
    // the user plainly typed as JSON.
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, std.heap.page_allocator, trimmed, .{}) catch
        return false;
    parsed.deinit();
    return true;
}

/// Upper bound on an `--agents` file, matching `--mcp-config`'s. A set of
/// agent definitions is prose and a tool list per agent; a megabyte is far
/// past any real one and keeps a hostile path from growing the process.
const max_agents_file_bytes = 1 * 1024 * 1024;

/// Phase two of `--agents`: read the file arm, now that the whole of argv
/// has been seen and `--print` is therefore known.
///
/// "With `--print`, `--agents` also accepts the path to a JSON file in place
/// of the inline object", and the file "is checked on every launch" -- so
/// this reads and validates on each run rather than trusting the path. The
/// two documented refusals of the file form are both here:
///
///   * `--agents takes a JSON object, or a file path only with --print`
///     when the value is read as a path in an interactive session. The
///     documented wording ends `--print (-p)`; zcode's `-p` is `--provider`
///     (a standing divergence, see `printUsage`), so the message names
///     `--print` and the `run`/`exec` one-shots instead of a short form that
///     would mean something else here, and
///   * `--agents file not found: <path>` when nothing is there. "A value
///     that doesn't begin with `{` and isn't valid JSON is read as a path,
///     so inline JSON that your shell mangled can fail this way too" --
///     which is why the message quotes the value back.
///
/// `headless` is passed in rather than read off `options` because the
/// `run`/`exec` one-shots do not set `options.headless` until the positional
/// dispatch below, and they are print-equivalent entry points (the same
/// reasoning `wantsPipedStdin` spells out).
fn resolveAgentsFileFlag(
    allocator: std.mem.Allocator,
    options: *CliOptions,
    headless: bool,
) !void {
    const path = options._agents_path orelse return;
    options._agents_path = null;

    if (!headless) {
        try std_io.stderrWriter().print(
            "error: --agents takes a JSON object, or a file path only with --print.\n  - '{s}' was read as a file path. Pass the definitions as inline JSON, or add --print (or use `zcode run`/`zcode exec`).\n",
            .{path},
        );
        return error.UsageErrorReported;
    }

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(max_agents_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => {
            try std_io.stderrWriter().print(
                "error: --agents file not found: {s}\n  - A value that does not begin with '{{' is read as a path; check the path or the shell quoting.\n",
                .{path},
            );
            return error.UsageErrorReported;
        },
        else => {
            try std_io.stderrWriter().print(
                "error: --agents: cannot read '{s}' ({s}).\n",
                .{ path, @errorName(err) },
            );
            return error.UsageErrorReported;
        },
    };
    errdefer allocator.free(bytes);
    try validateAgentsJson(bytes, path);
    options._owned_agents_json = bytes;
    options.agents_json = bytes;
}

/// cli-flags-06: validate one `--mcp-config` entry. Claude accepts either a
/// path to a JSON file or an inline JSON string; a leading `{` is taken as
/// inline JSON (validated as well-formed), anything else as a path that
/// must exist and parse as JSON.
fn validateMcpConfigEntry(allocator: std.mem.Allocator, raw: []const u8) !void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");

    if (trimmed.len > 0 and trimmed[0] == '{') {
        var parsed = rt.json_safe.parseFromSlice(std.json.Value, std.heap.page_allocator, trimmed, .{}) catch {
            try std_io.stderrWriter().print("error: --mcp-config: inline value is not valid JSON: {s}\n", .{trimmed});
            return error.UsageErrorReported;
        };
        parsed.deinit();
        return;
    }

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, trimmed, allocator, .limited(1 * 1024 * 1024)) catch |err| {
        try std_io.stderrWriter().print("error: --mcp-config: cannot read '{s}' as a file, and it does not look like inline JSON ({s}).\n", .{ trimmed, @errorName(err) });
        return error.UsageErrorReported;
    };
    defer allocator.free(bytes);
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, std.heap.page_allocator, bytes, .{}) catch {
        try std_io.stderrWriter().print("error: --mcp-config: {s} does not contain valid JSON.\n", .{trimmed});
        return error.UsageErrorReported;
    };
    parsed.deinit();
}

/// Upper bound on the piped stdin a headless run folds into its prompt.
/// Generous enough for the documented use (`cat build-error.txt | claude -p`)
/// and for a whole log file, bounded so a `yes | zcode -p ...` cannot grow the
/// process without limit. Past the cap the leading bytes are kept and the rest
/// dropped, which is the useful half of a build log.
pub const max_piped_stdin_bytes = 4 * 1024 * 1024;

/// Does this invocation want piped stdin folded into the prompt?
///
/// Pure predicate so the decision is testable without a real pipe. Three
/// conditions, all necessary:
///   * a headless run (`--print`, or the `run`/`exec` one-shots, which are
///     documented print-equivalent entry points) -- the interactive REPL
///     reads stdin as the user typing;
///   * stdin is NOT a terminal -- on a TTY there is nothing piped to read and
///     a blocking read would hang the run waiting for the user to press
///     ctrl-D;
///   * `--input-format stream-json` is NOT selected -- there stdin is the
///     NDJSON control stream that drives the turns, and consuming it here
///     would eat the first message.
///
/// "Was anything actually piped?" is answered by the caller, after the read:
/// an empty pipe leaves the prompt alone.
///
/// `opts.prompt` being set is deliberately NOT a fourth condition, however
/// tempting it looks when the complaint is "this run waited on stdin it did
/// not need". The one documented headless stdin example is
/// `cat build-error.txt | claude -p 'explain this build error'`, which has
/// both a prompt positional and piped input, and so does every pipeline worth
/// piping into: `npm test 2>&1 | zcode -p 'fix these'`,
/// `gh pr diff | zcode -p '...'`. Gating on the prompt drops the piped half
/// of all of them and answers confidently about input it never saw. The fix
/// for a wait that is too long is a shorter BUDGET, never a skipped read.
///
/// `opts.prompt` DOES pick which budget, though -- see `stdinRole` and
/// `StdinWaitPlan.defaultFor`. A run that already has a prompt can carry on
/// without stdin, so its first-byte wait may be bounded tightly; a run whose
/// only prompt could come from stdin cannot, so bounding that one tightly
/// just converts a wait into `exit 2`.
fn wantsPipedStdin(opts: *const CliOptions, stdin_is_tty: bool) bool {
    if (!(opts.print or opts.headless or opts.command == .run or opts.command == .exec)) return false;
    if (stdin_is_tty) return false;
    if (opts.input_format) |fmt| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, fmt, " \t"), "stream-json")) return false;
    }
    return true;
}

/// How long stdin may stay SILENT before a wait on it is printed, in ms.
///
/// This is a quietness threshold, never a decision: crossing it only buys a
/// line on stderr saying the run is waiting. `cat build-error.txt | zcode -p
/// ...` and `curl -s $url | zcode -p ...` are under it, so the common pipeline
/// stays silent; a producer that takes longer (a build, a test suite, an `ssh`
/// round trip) gets one note instead of looking hung, and still has its input
/// read in full.
pub const stdin_quiet_wait_ms: i32 = 2000;

/// Env knob for `stdinWaitPlan`. Sets BOTH halves of the plan, for either
/// role: a user who says how long to wait on stdin means the whole wait, not
/// one phase of it.
pub const stdin_wait_env = "ZCODE_STDIN_WAIT_MS";

/// What piped stdin is FOR on this run, which is what decides how long the
/// wait for its first byte may last. See `StdinWaitPlan.defaultFor`.
///
/// The distinction is not a nicety: these two shapes have different answers
/// to "what happens if nothing ever arrives?", so no single first-byte bound
/// can be right for both.
pub const StdinRole = enum {
    /// A prompt was already parsed from argv, so stdin is EXTRA context:
    /// `cat build-error.txt | zcode -p 'explain this build error'`. If nothing
    /// is piped the run still has something to do, so the wait can be bounded
    /// tightly and the run proceeds (loudly) without it.
    extra_context,
    /// No prompt anywhere but stdin, so stdin IS the prompt:
    /// `zig build test 2>&1 | zcode --print`. Giving up here does not let the
    /// run proceed -- `main.zig`'s `opts.prompt orelse` prints "--print
    /// without a prompt requires --input-format stream-json" and exits 2 --
    /// so a short bound buys nothing and costs the whole invocation.
    sole_prompt,
};

/// How long stdin may stay silent BEFORE ITS FIRST BYTE, in ms, when the run
/// ALREADY HAS a prompt (`StdinRole.extra_context`).
///
/// This is the only phase that cannot tell the two shapes apart: a pipe with
/// no bytes in it is byte-identical whether a producer is still starting up
/// or whether nobody will ever write. An inherited open stdin is the normal
/// shape for a child of a CI runner, a process supervisor or another agent,
/// and that child is usually invoked WITH its prompt in argv, so the wait is
/// spent on input the run does not need. Ten minutes (the bound this
/// replaces) therefore wedged `zcode --print ... -- "say hi"` for ten minutes
/// under a wrapper that left an idle pipe behind -- no requests sent, no
/// output, after a diagnostic that promised a bounded wait.
///
/// A minute, not five seconds, because the producer this phase must not drop
/// is the block-buffered one whose first byte arrives only at exit: `npm test
/// 2>&1 | zcode -p 'fix these'` and `gh pr diff | zcode -p '...'` both clear
/// a minute on any ordinary repo, where five seconds dropped them and left
/// the model answering confidently about a log it never saw. A minute is also
/// a scale a user will actually wait out, which ten minutes is not.
///
/// What a minute still gives up is the producer slower than itself -- this
/// project's own ~65s `zig build test 2>&1 | zcode -p 'fix'` is just past it.
/// That loss is loud, in the `nothing was piped within {d}ms` line naming
/// `ZCODE_STDIN_WAIT_MS`, and only ever happens to a run that has a prompt to
/// fall back on; the `sole_prompt` shape does not pay it at all.
pub const stdin_first_byte_wait_default_ms: i64 = 60 * 1000;

/// How long stdin may stay silent before its first byte, in ms, when stdin is
/// the run's ONLY possible prompt (`StdinRole.sole_prompt`).
///
/// Ten minutes, the same as the mid-stream budget and deliberately NOT the
/// `extra_context` minute. There is nothing here for a short bound to buy: a
/// run with no prompt cannot proceed on the prompt "as given", because there
/// is none, so giving up early does not unwedge the run -- it turns a wait
/// into `exit 2` and throws away the invocation. An idle pipe in this shape
/// is a user error (they meant to pipe something and did not), not the
/// supervisor-inherited descriptor the `extra_context` bound exists for, and
/// the bound that remains still stops it blocking FOREVER.
///
/// Ten minutes clears the producers the shape is used with: `zig build test
/// 2>&1 | zcode --print` at ~65s, a `-Doptimize=ReleaseSafe` build at ~4m45s.
/// Anything slower wants `ZCODE_STDIN_WAIT_MS` (or `=-1`).
pub const stdin_sole_prompt_wait_default_ms: i64 = 10 * 60 * 1000;

/// How long stdin may stay silent AFTER IT HAS ALREADY DELIVERED BYTES, in ms.
///
/// Ten minutes for either role, and the asymmetry with
/// `stdin_first_byte_wait_default_ms` is the point: once a byte has arrived
/// the ambiguity is gone. A producer demonstrably exists and is feeding this
/// run, so a pause is a pause and not an idle descriptor nobody will ever
/// write to. Cutting it short is the worse half of the same bug, because what
/// it produces is not a wedge but a PREFIX: a build between targets, a test
/// suite between files, a paginated API walk, `kubectl logs` between events
/// all pause mid-stream, and the truncated head of the log then goes into the
/// prompt as though it were the whole thing. Only the person who piped it in
/// could ever tell.
///
/// Ten minutes clears a `-Doptimize=ReleaseSafe` build (~4m45s here) with room
/// to spare, and anything slower than that wants the knob.
pub const stdin_idle_wait_default_ms: i64 = 10 * 60 * 1000;

/// How long a wait on stdin may last. See `StdinWaitPlan.defaultFor`.
pub const StdinWait = union(enum) {
    /// Block until a writer writes or closes. `ZCODE_STDIN_WAIT_MS=-1`, for a
    /// `tail -f`-shaped producer and for the pre-bound behaviour.
    forever,
    /// Give up after this many ms of silence. `0` gives up on the first poll,
    /// which is what a supervisor or agent harness that hands its child an
    /// idle pipe wants instead of redirecting `/dev/null`.
    ms: i64,

    /// The budget as the number a diagnostic quotes, which is also the value
    /// `ZCODE_STDIN_WAIT_MS` takes to mean it: `-1` for `forever`.
    pub fn asMillis(self: StdinWait) i64 {
        return switch (self) {
            .forever => -1,
            .ms => |n| n,
        };
    }
};

/// The two waits a single drain of stdin can spend, which are not the same
/// question: "is anything coming at all?" (`first_byte`, whose default
/// depends on `StdinRole`) and "is the producer that IS feeding us done?"
/// (`idle`, `stdin_idle_wait_default_ms`).
pub const StdinWaitPlan = struct {
    /// Budget for the wait that precedes the first byte.
    first_byte: StdinWait,
    /// Budget for every wait after the first byte has arrived.
    idle: StdinWait,

    /// The default plan for a run of this shape. Only the first-byte leg
    /// varies: see `StdinRole`, `stdin_first_byte_wait_default_ms` and
    /// `stdin_sole_prompt_wait_default_ms` for why a single number cannot
    /// serve both, and `stdin_idle_wait_default_ms` for why the mid-stream
    /// leg never shortens.
    pub fn defaultFor(role: StdinRole) StdinWaitPlan {
        return .{
            .first_byte = .{ .ms = switch (role) {
                .extra_context => stdin_first_byte_wait_default_ms,
                .sole_prompt => stdin_sole_prompt_wait_default_ms,
            } },
            .idle = .{ .ms = stdin_idle_wait_default_ms },
        };
    }

    /// One budget for both phases -- what `ZCODE_STDIN_WAIT_MS` means, and
    /// the only shape the tests of `drainPipedStdin` need. `=0` ("do not wait
    /// at all") and `=-1` ("wait forever") have to reach BOTH phases or the
    /// knob would not mean what it says.
    pub fn uniform(budget: StdinWait) StdinWaitPlan {
        return .{ .first_byte = budget, .idle = budget };
    }
};

/// What stdin is for on this run: extra context when argv already carries a
/// prompt, the prompt itself when it does not. Pure, so the choice of budget
/// is testable without a pipe.
///
/// The predicate matches `main.zig`'s `opts.prompt orelse { ...exit(2) }`
/// exactly -- it has to, because that `orelse` is the whole reason the
/// `sole_prompt` wait may not be clipped.
pub fn stdinRole(opts: *const CliOptions) StdinRole {
    return if (opts.prompt == null) .sole_prompt else .extra_context;
}

/// The run's stdin wait plan: `ZCODE_STDIN_WAIT_MS` for both phases if it
/// parses, else the default for `role`. A negative value (`-1`) means "wait
/// forever"; an unparseable or empty value is ignored rather than treated as
/// 0, so a typo cannot silently cost a user their piped input.
pub fn stdinWaitPlan(role: StdinRole) StdinWaitPlan {
    return parseStdinWaitPlan(env.getenv(stdin_wait_env), role);
}

/// `stdinWaitPlan` without the environment, so the parse is testable.
pub fn parseStdinWaitPlan(raw: ?[]const u8, role: StdinRole) StdinWaitPlan {
    const fallback = StdinWaitPlan.defaultFor(role);
    const text = std.mem.trim(u8, raw orelse return fallback, " \t\r\n");
    if (text.len == 0) return fallback;
    const n = std.fmt.parseInt(i64, text, 10) catch return fallback;
    if (n < 0) return .uniform(.forever);
    return .uniform(.{ .ms = n });
}

/// Is there anything to read from `file`, or will a read return EOF at once?
///
/// This is the term `wantsPipedStdin` could not express, and the reason the
/// merge used to hang forever: being a non-TTY says the descriptor is not a
/// terminal, NOT that a writer ever intends to write. A child of a CI runner,
/// a process supervisor or another agent inherits an open pipe nobody writes
/// to, and the unconditional read in `drainPipedStdin` blocked on it before
/// the first model request -- no output, no HTTP request, no diagnostic.
///
/// It answers only "would a read block RIGHT NOW?". How long to keep asking is
/// `awaitStdinReadable`'s job, and conflating the two is what made the first
/// fix a regression: a single short poll reads "a writer is idle" off "a
/// producer has not finished yet", which is not the same question.
///
///   * a regular file (`zcode -p ... < build.log`) is decided by its size:
///     a read returns immediately either way, and asking the size costs one
///     `fstat` instead of a syscall that can block on an unseekable handle;
///   * everything else (pipe, FIFO, socket, `/dev/null` and the other
///     character devices) is decided by `poll`. `POLLHUP` counts as ready:
///     a pipe whose writers have all closed is at EOF, and a read of it
///     returns 0 at once rather than blocking.
///
/// Fails OPEN (`true`) when the kind cannot be determined or `poll` itself
/// errors: an undiagnosable stdin keeps the pre-existing behaviour rather than
/// silently dropping input the user did pipe in.
pub fn stdinHasInput(file: std.Io.File, timeout_ms: i32) bool {
    if (std.Io.File.stat(file, rt.io)) |st| {
        switch (st.kind) {
            .file => return st.size > 0,
            .directory => return false,
            else => {},
        }
    } else |_| {}

    var fds = [_]std.posix.pollfd{.{
        .fd = file.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const ready = std.posix.poll(&fds, timeout_ms) catch return true;
    if (ready == 0) return false;
    const interesting = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;
    return (fds[0].revents & interesting) != 0;
}

/// Why a wait on stdin ended.
pub const StdinReadiness = enum {
    /// A read will not block: bytes are buffered, or the last writer closed
    /// and the read reports end-of-stream at once.
    ready,
    /// The budget was spent with stdin still silent and a writer still holding
    /// its end open. The only case in which input is abandoned, and the only
    /// one either caller prints a diagnostic for.
    gave_up,
};

/// Wait for `file` to be readable, spending at most `budget`.
///
/// Two polls, not one, and the split is the whole function: the first is short
/// enough that the ordinary pipeline never pays for a diagnostic, and the
/// second is long enough that a slow producer still wins. A single short poll
/// cannot be both, which is the defect this replaces -- it answered "is a
/// writer idle?" with "did a writer finish within 250ms?", so every pipeline
/// slower than a local `cat` lost its input to a timer nobody could see.
///
/// `announce` prints that one line when the first poll comes up empty but the
/// wait continues. Only the first-byte wait sets it (a mid-stream wait has
/// already said what it is doing by having produced bytes), and it is off in
/// tests so the suite does not write to the runner's stderr.
pub fn awaitStdinReadable(file: std.Io.File, budget: StdinWait, announce: bool) StdinReadiness {
    // Clamped at 0 as well as at the quiet window: `poll` reads a negative
    // timeout as "block forever", so a caller-supplied negative `.ms` would
    // mean the opposite of the short wait it looks like.
    const quiet: i32 = switch (budget) {
        .forever => stdin_quiet_wait_ms,
        .ms => |total| @intCast(std.math.clamp(total, 0, @as(i64, stdin_quiet_wait_ms))),
    };
    if (stdinHasInput(file, quiet)) return .ready;
    switch (budget) {
        .forever => {},
        // The whole budget went into the quiet poll, so there is no second
        // wait to announce. `ZCODE_STDIN_WAIT_MS=0` lands here on the first
        // poll, which is the "do not wait at all" the knob promises.
        .ms => |total| if (total <= quiet) return .gave_up,
    }

    if (announce) {
        const stderr = std_io.stderrWriter();
        stderr.print(
            "zcode: waiting for piped stdin (nothing after {d}ms); set {s} to change the wait.\n",
            .{ quiet, stdin_wait_env },
        ) catch {};
    }

    const rest: i32 = switch (budget) {
        .forever => -1,
        .ms => |total| @intCast(std.math.clamp(total - quiet, 1, @as(i64, std.math.maxInt(i32)))),
    };
    return if (stdinHasInput(file, rest)) .ready else .gave_up;
}

/// Join a CLI prompt and piped stdin into the single prompt the turn runs on.
/// Caller owns the result.
///
/// Either side may be absent: `cat log | zcode --print` (no positional
/// prompt) sends the piped text as the whole prompt, and a prompt with no
/// pipe is returned unchanged. When both are present the piped text follows
/// the prompt after a blank line, so the instruction reads first and the data
/// it refers to reads second -- the order the documented example
/// (`cat build-error.txt | claude -p 'explain this build error'`) implies.
pub fn joinPromptAndStdin(
    allocator: std.mem.Allocator,
    prompt: ?[]const u8,
    piped: []const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, piped, " \t\r\n");
    const base = prompt orelse "";
    if (trimmed.len == 0) return allocator.dupe(u8, base);
    if (base.len == 0) return allocator.dupe(u8, trimmed);
    return std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ base, trimmed });
}

/// Fold piped stdin into `opts.prompt` for a headless run.
///
/// Documented (headless, "Pipe data through Claude"): "Non-interactive mode
/// reads stdin, so you can pipe data in and redirect the response out", with
/// `cat build-error.txt | claude -p 'explain this build error'` as the worked
/// example. zcode read nothing: the piped bytes were discarded and the model
/// was asked to explain an error it had never been shown -- the failure mode
/// is a confidently wrong answer, not an error message, which is why this is
/// worth a bounded read rather than a diagnostic.
///
/// Returns the allocated prompt when it replaced `opts.prompt` (caller owns
/// it; `opts.prompt` points into it), or null when nothing changed.
pub fn mergePipedStdinIntoPrompt(allocator: std.mem.Allocator, opts: *CliOptions) !?[]u8 {
    const stdin = std.Io.File.stdin();
    const stdin_is_tty = std.c.isatty(stdin.handle) != 0;
    if (!wantsPipedStdin(opts, stdin_is_tty)) return null;

    // The budget is chosen per shape, not globally: a run that already has a
    // prompt may abandon an idle pipe after a minute and carry on, while a run
    // whose only prompt is stdin has nothing to carry on WITH, so clipping its
    // wait would only trade a wait for `exit 2`. See `stdinRole`.
    const role = stdinRole(opts);
    var drained = try drainPipedStdin(allocator, stdin, stdinWaitPlan(role), role);
    defer drained.deinit(allocator);
    if (std.mem.trim(u8, drained.bytes, " \t\r\n").len == 0) return null;

    const merged = try joinPromptAndStdin(allocator, opts.prompt, drained.bytes);
    opts.prompt = merged;
    return merged;
}

/// Everything piped stdin produced, and whether that is all of it.
pub const PipedStdin = struct {
    /// The bytes read, owned by the caller.
    bytes: []u8,
    /// How the read ended. See `End`.
    end: End,

    pub const End = enum {
        /// The writer closed its end: `bytes` is the complete input.
        eof,
        /// Nothing was ever piped -- the budget was spent on a silent pipe
        /// whose writer never wrote. `bytes` is empty.
        nothing_piped,
        /// The producer stopped mid-stream for longer than the budget allowed
        /// and still holds the pipe open. `bytes` is a PREFIX of the input, so
        /// a caller that folds it into a prompt is asking the model about half
        /// a log; the diagnostic that says so is not optional.
        went_idle,
        /// `max_piped_stdin_bytes` was reached. `bytes` is the leading cap.
        capped,
        /// The read itself failed. `bytes` is whatever arrived first, and like
        /// `went_idle` it may be a prefix, so it is not `eof`.
        read_failed,
    };

    pub fn deinit(self: *PipedStdin, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.* = .{ .bytes = &.{}, .end = self.end };
    }
};

/// Drain piped stdin (or any readable file) under a two-phase wait plan.
///
/// Split out of `mergePipedStdinIntoPrompt` so the two ways this can lose
/// input -- "nothing was piped" and "the producer stopped mid-stream" -- are
/// testable against a real pipe, which is the only place they occur.
///
/// `announce` lets the function speak on stderr: one line when a wait for the
/// first byte outlasts `stdin_quiet_wait_ms` (so a slow pipeline does not look
/// like a hung model call), one when the budget runs out, and one when the
/// byte cap truncates. Tests pass null and read `end` instead.
///
/// It carries the `StdinRole` rather than a bare bool because the CONSEQUENCE
/// of an empty pipe differs by shape, and a diagnostic that names the wrong
/// one is worse than none: "continuing with the prompt as given" is a lie to
/// a run that has no prompt to continue with and is about to exit 2.
pub fn drainPipedStdin(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    plan: StdinWaitPlan,
    announce: ?StdinRole,
) !PipedStdin {
    const stderr = std_io.stderrWriter();

    // Readiness, not just "not a terminal". See `stdinHasInput`: without this
    // the read below blocks forever on an inherited open pipe nobody writes
    // to, which is the normal shape of stdin for a child of a CI runner, a
    // supervisor or another agent -- and it blocks BEFORE the first model
    // request, so the run produces nothing at all.
    if (awaitStdinReadable(file, plan.first_byte, announce != null) == .gave_up) {
        // The old failure had no diagnostic either, which is what made it look
        // like a hung model call. Say what was skipped and why, on stderr so
        // `--output-format json` / `stream-json` stdout stays machine-readable.
        if (announce) |role| switch (role) {
            .extra_context => stderr.print(
                "zcode: stdin is open but nothing was piped within {d}ms; continuing with the prompt as given. Raise {s} (or set it to -1) if the producer needs longer.\n",
                .{ plan.first_byte.asMillis(), stdin_wait_env },
            ) catch {},
            // No prompt to fall back on: the next thing this run does is exit
            // 2, so the line has to say that rather than promise a turn.
            .sole_prompt => stderr.print(
                "zcode: stdin is open but nothing was piped within {d}ms, and no prompt was given, so there is nothing to run. Pipe something in, pass a prompt, or raise {s} (or set it to -1) if the producer needs longer.\n",
                .{ plan.first_byte.asMillis(), stdin_wait_env },
            ) catch {},
        };
        return .{ .bytes = try allocator.alloc(u8, 0), .end = .nothing_piped };
    }

    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    var chunk: [16 * 1024]u8 = undefined;
    var end: PipedStdin.End = .capped;
    while (buf.items().len < max_piped_stdin_bytes) {
        // Every iteration is gated, not just the first: the initial poll only
        // proves that a writer produced something, and a producer that sends a
        // prefix and then keeps its end open forever would otherwise wedge the
        // run exactly as before, just later.
        //
        // `plan.idle`, which by default is far LONGER than the first-byte
        // budget, and deliberately so: a byte has arrived, so a producer
        // demonstrably exists and a pause is only a pause. A short mid-stream
        // bound is the worse half of the same mistake -- a build between
        // targets, a test suite between files, a paginated API walk,
        // `kubectl logs` between events all pause, and what a clipped bound
        // produces is not a wedge but a truncated PREFIX folded into the
        // prompt as if it were the whole input. The model then answers about
        // half a log while the user believes it saw all of it.
        if (awaitStdinReadable(file, plan.idle, false) == .gave_up) {
            end = .went_idle;
            break;
        }
        // 0.17 signals end-of-stream with `error.EndOfStream`, NOT a 0-byte
        // read, so the two have to be told apart here: an exhausted pipe is a
        // complete input, and anything else lost bytes and says so.
        const n = file.readStreaming(rt.io, &.{&chunk}) catch |err| {
            end = if (err == error.EndOfStream) .eof else .read_failed;
            break;
        };
        if (n == 0) {
            end = .eof;
            break;
        }
        try buf.appendSlice(chunk[0..n]);
    }

    if (announce != null) switch (end) {
        .eof, .nothing_piped => {},
        // Loud, because a silently partial prompt is worse than either a wedge
        // or a visible truncation: the only person who can tell that the log
        // was cut in half is the one who piped it in.
        .went_idle => stderr.print(
            "zcode: piped stdin went idle after {d} bytes and {d}ms; sending what arrived. Raise {s} (or set it to -1) if the producer needs longer.\n",
            .{ buf.items().len, plan.idle.asMillis(), stdin_wait_env },
        ) catch {},
        .capped => stderr.print(
            "zcode: piped stdin exceeded {d} bytes; sending the leading {d} and dropping the rest.\n",
            .{ max_piped_stdin_bytes, buf.items().len },
        ) catch {},
        .read_failed => stderr.print(
            "zcode: reading piped stdin failed after {d} bytes; sending what arrived.\n",
            .{buf.items().len},
        ) catch {},
    };

    return .{ .bytes = try buf.toOwnedSlice(), .end = end };
}

/// Recompute `append_system_prompt` from its inline and file halves.
///
/// `--append-system-prompt` and `--append-system-prompt-file` COMBINE:
/// "With Claude Code v2.1.283 or later, you can also pass a flag together
/// with its own file form, such as `--append-system-prompt` with
/// `--append-system-prompt-file`, and Claude Code uses both" (cli-reference,
/// system-prompt flags).
///
/// The documented order is the part that is easy to get backwards, so it is
/// the reason this is a function and not two assignments: "Claude receives
/// the default system prompt followed by the contents of `style.md`, a blank
/// line, and then `Always reply in French`. The file's contents come first
/// even if you pass `--append-system-prompt` before
/// `--append-system-prompt-file`." So the FILE half always leads, the inline
/// half always trails, and argv order has no say in it.
///
/// Called after either half changes rather than once at the end of the parse
/// loop, so the single field downstream reads (`append_system_prompt`, which
/// `core/config_parse.zig` folds into `cfg.append_system_prompt`) is correct
/// at every point, and a repeated flag is last-wins within its own half
/// without disturbing the other.
///
/// The join right-trims line endings off the file half before adding the
/// blank line, so the separator is exactly one blank line whether or not the
/// file ended with a newline. A half that is absent is not represented at
/// all -- with only one flag present the value is that flag's text verbatim,
/// which is what the single-flag cases have always produced.
fn mergeAppendSystemPrompt(allocator: std.mem.Allocator, options: *CliOptions) !void {
    if (options._owned_append_system_prompt) |old| {
        allocator.free(old);
        options._owned_append_system_prompt = null;
    }
    const file_half = options._owned_append_system_prompt_file;
    const inline_half = options._append_system_prompt_inline;

    if (file_half == null) {
        // Borrowed from argv, exactly as the inline-only path always was.
        options.append_system_prompt = inline_half;
        return;
    }
    if (inline_half == null) {
        // Copied rather than aliased onto `_owned_append_system_prompt_file`
        // so there is one ownership rule: `append_system_prompt` either
        // borrows argv or points at `_owned_append_system_prompt`.
        const only_file = try allocator.dupe(u8, file_half.?);
        options._owned_append_system_prompt = only_file;
        options.append_system_prompt = only_file;
        return;
    }

    const head = std.mem.trimEnd(u8, file_half.?, "\r\n");
    const merged = try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ head, inline_half.? });
    options._owned_append_system_prompt = merged;
    options.append_system_prompt = merged;
}

pub fn parse(allocator: std.mem.Allocator, argv: []const []const u8) !CliOptions {
    // cli-flags-25: `claude -v` (with NO other arguments) prints the
    // version and exits; zcode keeps `-v` bound to --verbose everywhere
    // else (a documented divergence -- see printUsage). Checked before the
    // general loop so `zcode -v` alone still matches Claude Code muscle
    // memory without disturbing `-v` as a verbose-mode prefix flag.
    if (argv.len == 1 and std.mem.eql(u8, argv[0], "-v")) {
        return .{ .command = .version };
    }

    var options: CliOptions = .{};
    // A flag that reads a FILE allocates before the parse can still fail on a
    // later argument (an unknown flag, a conflicting pair). Without this the
    // bytes leak on every such failure, and a leak is a hard test failure
    // under the SafeAllocator. The success path returns `options` by value
    // and the caller's `deinit` takes over, so this only fires on an error.
    errdefer options.deinit(allocator);
    var positional = std.array_list.Managed([]const u8).init(allocator);
    defer positional.deinit();

    // Standard Unix `--` separator: once we see a standalone "--", stop
    // option processing and treat every subsequent arg as a positional
    // even if it starts with a dash. Matches what Claude Code's
    // src/utils/cliArgs.ts extractArgsAfterDoubleDash achieves, and what
    // POSIX utility argument syntax guideline 10 mandates. Lets users
    // do `zcode run -- --literally a prompt` without tripping the
    // UnknownFlag error.
    var stop_options: bool = false;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (stop_options) {
            try positional.append(arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            stop_options = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.eql(u8, arg, "--json")) {
                options.json = true;
            } else if (std.mem.eql(u8, arg, "--bg") or std.mem.eql(u8, arg, "--background")) {
                // phase-26 daemon-background-01: detach the run instead of
                // entering the REPL. Resolved in dispatch once the command
                // (.repl vs .run) is known.
                options.bg = true;
            } else if (std.mem.eql(u8, arg, "--print")) {
                // sdk-headless-01: headless one-shot. Sets the headless
                // gate; the final command (.run vs the output-format
                // dispatcher) is resolved after positional parsing, once
                // we know whether --output-format was also supplied.
                options.print = true;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--output-format") or std.mem.startsWith(u8, arg, "--output-format=")) {
                // sdk-headless-02 stores the raw value; the enum + the
                // serializer dispatch land in that task. Imply the
                // headless gate so the selector is honored even without
                // an explicit --print (matching run/exec being headless).
                options.output_format = try parseFlagValue(argv, &i, arg, "--output-format");
                try rejectControlChars("--output-format", options.output_format.?);
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--input-format") or std.mem.startsWith(u8, arg, "--input-format=")) {
                // sdk-headless-03 consumes the raw value.
                options.input_format = try parseFlagValue(argv, &i, arg, "--input-format");
                try rejectControlChars("--input-format", options.input_format.?);
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--max-turns") or std.mem.startsWith(u8, arg, "--max-turns=")) {
                // sdk-headless-14: cap tool-call rounds for a headless run.
                const raw = try parseFlagValue(argv, &i, arg, "--max-turns");
                // parseInt rejects non-numeric values (e.g. "abc") with
                // error.InvalidCharacter, surfaced to main.zig as a flag error.
                const val = try std.fmt.parseInt(usize, raw, 10);
                // 0 turns is a misconfiguration: the runtime clamps a 0
                // override to 1, so a literal 0 here almost certainly means
                // the caller fat-fingered the value. Reject it explicitly.
                if (val == 0) return error.InvalidFlagValue;
                options.max_turns = val;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--max-budget-usd") or std.mem.startsWith(u8, arg, "--max-budget-usd=")) {
                // sdk-headless-14: cap estimated spend for a headless run.
                const raw = try parseFlagValue(argv, &i, arg, "--max-budget-usd");
                const val = std.fmt.parseFloat(f64, raw) catch return error.InvalidFlagValue;
                if (!(val > 0) or std.math.isNan(val) or std.math.isInf(val)) return error.InvalidFlagValue;
                options.max_budget_usd = val;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--json-schema") or std.mem.startsWith(u8, arg, "--json-schema=")) {
                // sdk-headless-14: structured-output schema. A leading `@`
                // reads the schema from a file (matching the reference's
                // @file convention for large schemas).
                const raw = try parseFlagValue(argv, &i, arg, "--json-schema");
                if (raw.len > 1 and raw[0] == '@') {
                    const path = raw[1..];
                    // Cap at 1 MiB like --append-system-prompt-file; a schema
                    // larger than that is almost certainly a mistake.
                    // readFileAlloc(.limited(N)) yields error.StreamTooLong on
                    // overflow in 0.16, handled in the switch below.
                    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1 * 1024 * 1024)) catch |err| {
                        const stderr = std_io.stderrWriter();
                        switch (err) {
                            error.FileNotFound => stderr.print(
                                "error: --json-schema: no such file: {s}\n",
                                .{path},
                            ) catch {},
                            error.AccessDenied => stderr.print(
                                "error: --json-schema: permission denied reading {s}\n",
                                .{path},
                            ) catch {},
                            error.IsDir => stderr.print(
                                "error: --json-schema: path is a directory, expected a regular file: {s}\n",
                                .{path},
                            ) catch {},
                            error.StreamTooLong => stderr.print(
                                "error: --json-schema: file exceeds the 1 MiB cap: {s}\n",
                                .{path},
                            ) catch {},
                            else => stderr.print(
                                "error: --json-schema: cannot read {s} ({s}).\n",
                                .{ path, @errorName(err) },
                            ) catch {},
                        }
                        return error.FlagFileUnreadable;
                    };
                    options._owned_json_schema = bytes;
                    options.json_schema = bytes;
                } else {
                    options.json_schema = raw;
                }
                // The schema is compiled HERE, at the flag's own seam, and a
                // bad one ends the process before anything else happens.
                //
                // Documented (errors page): an invalid schema means `claude`
                // "exits with code 1 instead of running the prompt". Until
                // this check existed the value was only ever used to validate
                // the MODEL's output, so a typo was discovered five
                // structured-output retries into a paid run and surfaced as
                // `error_max_structured_output_retries` -- the right exit code
                // for the wrong reason, after six requests that could not
                // possibly have succeeded. Validating at parse time costs
                // nothing and is the only place that runs before every mode's
                // first request.
                //
                // `core/json_schema_validate.zig` owns the three documented
                // messages and prints them; this returns the distinct error
                // tag so `main.zig` can exit 1 (the documented code for this
                // failure) without adding a generic second line.
                const schema_check = @import("../core/json_schema_validate.zig");
                var schema_outcome = try schema_check.validate(allocator, options.json_schema.?);
                defer schema_outcome.deinit(allocator);
                if (schema_outcome != .ok) {
                    schema_check.report(schema_outcome);
                    return error.InvalidJsonSchema;
                }
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--fork-session")) {
                // sdk-headless-14: fork the resumed session before running.
                options.fork_session = true;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--session-id") or std.mem.startsWith(u8, arg, "--session-id=")) {
                // cli-flags-09 / headless-sdk-02: pin the session identifier
                // for this run. Validated as a UUID (matches the reference's
                // own "must be a valid UUID" rejection message). Feeds both
                // the general `Config.session_id` carrier and the headless
                // `RunCaps.session_id_override` fast path -- a headless run
                // honors the override directly; any other consumer reads
                // `Config.session_id`.
                const raw = try parseFlagValue(argv, &i, arg, "--session-id");
                if (!isValidUuid(raw)) {
                    try std_io.stderrWriter().print(
                        "error: --session-id: '{s}' is not a valid UUID.\n  - Expected the form xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx.\n",
                        .{raw},
                    );
                    return error.UsageErrorReported;
                }
                options.session_id = raw;
                options.session_id_override = raw;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--no-session-persistence")) {
                // headless-sdk-02: skip writing this run's session file.
                options.no_session_persistence = true;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--thinking")) {
                // sdk-headless-14: bare `--thinking` is a sentinel "on". It does
                // not consume the next argv token (that would swallow a trailing
                // prompt). Use --max-thinking-tokens or --thinking=N for an
                // explicit cap. The sentinel maps to the config default at
                // wiring time; we represent "on, default" as 0-means-unset by
                // leaving max_thinking_tokens null but flipping the gate.
                options.headless = true;
            } else if (std.mem.startsWith(u8, arg, "--thinking=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--thinking");
                options.max_thinking_tokens = try std.fmt.parseInt(usize, raw, 10);
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--max-thinking-tokens") or std.mem.startsWith(u8, arg, "--max-thinking-tokens=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--max-thinking-tokens");
                options.max_thinking_tokens = try std.fmt.parseInt(usize, raw, 10);
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--permission-prompt-tool") or std.mem.startsWith(u8, arg, "--permission-prompt-tool=")) {
                // sdk-headless-14 (Task K2): route permission prompts to a named
                // MCP tool. The value is the canonical mcp__server__tool name.
                // cli-headless-03: this is carried into
                // `sdk_headless.RunCaps.permission_prompt_tool` by main.zig
                // and invoked via sdk/permission_prompt_tool's
                // PromptToolDispatcher on every SDK-transport headless run.
                // On the legacy plain-text `--print` path, where no SDK run
                // context exists to install it, the flag is REFUSED (exit 2)
                // rather than silently ignored.
                options.permission_prompt_tool = try parseFlagValue(argv, &i, arg, "--permission-prompt-tool");
                try rejectControlChars("--permission-prompt-tool", options.permission_prompt_tool.?);
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--include-partial-messages")) {
                // sdk-headless-12: emit per-chunk stream_event messages in
                // stream-json output. Bool flag; implies the headless gate.
                // cli-headless-07: carried into
                // `sdk_headless.RunCaps.include_partial_messages` by main.zig
                // and consumed by the headless run's chunk collector; it used
                // to be parsed here and read by nothing.
                options.include_partial_messages = true;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--include-hook-events")) {
                // sdk-headless-12: emit hook-lifecycle system events in
                // stream-json output. Bool flag; implies the headless gate.
                // cli-headless-07: carried into
                // `sdk_headless.RunCaps.include_hook_events` by main.zig and
                // consumed via the `core/hooks.setEventObserver` seam; it used
                // to be parsed here and read by nothing.
                options.include_hook_events = true;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--replay-user-messages")) {
                // sdk-headless-12: re-emit accepted user messages on stdout.
                // Bool flag; implies the headless gate.
                options.replay_user_messages = true;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--forward-subagent-text")) {
                // headless-sdk-14: bool flag; implies the headless gate. The
                // --print/--output-format=stream-json requirement is
                // validated once the full argv is parsed (main.zig calls
                // sdk_output.validateForwardSubagentTextGate), matching how
                // stream-json's own --verbose requirement is enforced.
                options.forward_subagent_text = true;
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--prompt-suggestions")) {
                // headless-sdk-15: bare flag means true; implies the
                // headless gate. The --print/--output-format=stream-json
                // requirement is validated once the full argv is parsed
                // (main.zig calls sdk_output.validatePromptSuggestionsGate),
                // matching how --forward-subagent-text's own gate works.
                options.prompt_suggestions = true;
                options.headless = true;
            } else if (std.mem.startsWith(u8, arg, "--prompt-suggestions=")) {
                const raw = arg["--prompt-suggestions=".len..];
                options.prompt_suggestions = !(std.ascii.eqlIgnoreCase(raw, "false") or std.mem.eql(u8, raw, "0"));
                options.headless = true;
            } else if (std.mem.eql(u8, arg, "--enable-auth-status")) {
                // headless-sdk-missed-185: hidden flag, deliberately not in
                // printUsage (reference: `.hideHelp()`).
                options.enable_auth_status = true;
            } else if (std.mem.eql(u8, arg, "--no-color")) {
                options.no_color = true;
            } else if (std.mem.eql(u8, arg, "--no-fullscreen")) {
                options.no_fullscreen = true;
            } else if (std.mem.eql(u8, arg, "--no-spinner")) {
                options.no_spinner = true;
            } else if (std.mem.eql(u8, arg, "--no-thinking-summary")) {
                options.no_thinking_summary = true;
            } else if (std.mem.eql(u8, arg, "--no-stream")) {
                options.no_stream = true;
            } else if (std.mem.eql(u8, arg, "--summary")) {
                options.prompt_inspect_summary = true;
                options.prompt_inspect_include_packets = false;
            } else if (std.mem.eql(u8, arg, "--no-packets")) {
                options.prompt_inspect_include_packets = false;
            } else if (std.mem.eql(u8, arg, "--preprocessor")) {
                options.preprocessor_enabled = true;
            } else if (std.mem.eql(u8, arg, "--no-preprocessor")) {
                options.preprocessor_enabled = false;
            } else if (std.mem.eql(u8, arg, "--strict")) {
                options.strict = true;
            } else if (std.mem.eql(u8, arg, "--all-projects") or std.mem.eql(u8, arg, "-a")) {
                options.all_projects = true;
            } else if (std.mem.eql(u8, arg, "--approve-high")) {
                options.approve_high = true;
            } else if (std.mem.eql(u8, arg, "--yolo")) {
                options.yolo = true;
            } else if (std.mem.eql(u8, arg, "--bare") or std.mem.eql(u8, arg, "--simple")) {
                // --bare turns off every auto-discovery subsystem (see the
                // field's doc comment and core/bare_mode.zig). The gate reads
                // ZCODE_SIMPLE, so mirror the flag into the env-equivalent --
                // which also carries it to any child zcode spawns.
                options.bare = true;
                _ = setenv("ZCODE_SIMPLE", "1", 1);
            } else if (std.mem.eql(u8, arg, "--no-memory")) {
                // Force-disable auto-memory for this run. memory_gate reads
                // ZCODE_DISABLE_AUTO_MEMORY (truthy = OFF) as the highest-
                // priority env override, so set it here.
                options.no_memory = true;
                _ = setenv("ZCODE_DISABLE_AUTO_MEMORY", "1", 1);
            } else if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
                options.verbose = true;
            } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
                options.quiet = true;
                options.no_spinner = true;
                options.no_thinking_summary = true;
            } else if (std.mem.eql(u8, arg, "--log-level") or std.mem.startsWith(u8, arg, "--log-level=")) {
                options.log_level = try parseFlagValue(argv, &i, arg, "--log-level");
            } else if (std.mem.eql(u8, arg, "--log-format") or std.mem.startsWith(u8, arg, "--log-format=")) {
                options.log_format = try parseFlagValue(argv, &i, arg, "--log-format");
            } else if (std.mem.eql(u8, arg, "--accessible")) {
                options.accessible = true;
                options.no_color = true;
                options.no_spinner = true;
                options.no_thinking_summary = true;
                options.no_fullscreen = true;
            } else if (std.mem.eql(u8, arg, "--version")) {
                options.command = .version;
                return options;
            } else if (std.mem.eql(u8, arg, "--list-env")) {
                options.command = .list_env;
                return options;
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                options.command = .help;
                return options;
            } else if (std.mem.eql(u8, arg, "--name") or std.mem.startsWith(u8, arg, "--name=")) {
                // phase-26 daemon-background-11: session display name at
                // creation. parseFlagValue already errors on an empty value
                // (the `--name=` form), satisfying "reject empty". The short
                // `-n <name>` form is handled in the single-dash switch below.
                options.name = try parseFlagValue(argv, &i, arg, "--name");
                try rejectControlChars("--name", options.name.?);
            } else if (std.mem.eql(u8, arg, "--model") or std.mem.startsWith(u8, arg, "--model=")) {
                options.model = try parseFlagValue(argv, &i, arg, "--model");
                try rejectControlChars("--model", options.model.?);
            } else if (std.mem.eql(u8, arg, "--provider") or std.mem.startsWith(u8, arg, "--provider=")) {
                options.provider = try parseFlagValue(argv, &i, arg, "--provider");
                try rejectControlChars("--provider", options.provider.?);
            } else if (std.mem.eql(u8, arg, "--agent") or std.mem.startsWith(u8, arg, "--agent=")) {
                options.agent = try parseFlagValue(argv, &i, arg, "--agent");
                try rejectControlChars("--agent", options.agent.?);
            } else if (std.mem.eql(u8, arg, "--profile") or std.mem.startsWith(u8, arg, "--profile=")) {
                options.profile = try parseFlagValue(argv, &i, arg, "--profile");
                try rejectControlChars("--profile", options.profile.?);
            } else if (std.mem.eql(u8, arg, "--approval-mode") or std.mem.startsWith(u8, arg, "--approval-mode=")) {
                options.approval_mode = try parseFlagValue(argv, &i, arg, "--approval-mode");
                try rejectControlChars("--approval-mode", options.approval_mode.?);
            } else if (std.mem.eql(u8, arg, "--sandbox") or std.mem.startsWith(u8, arg, "--sandbox=")) {
                options.sandbox = try parseFlagValue(argv, &i, arg, "--sandbox");
                try rejectControlChars("--sandbox", options.sandbox.?);
            } else if (std.mem.eql(u8, arg, "--output-style") or std.mem.startsWith(u8, arg, "--output-style=")) {
                options.output_style = try parseFlagValue(argv, &i, arg, "--output-style");
                try rejectControlChars("--output-style", options.output_style.?);
            } else if (std.mem.eql(u8, arg, "--cwd") or std.mem.startsWith(u8, arg, "--cwd=")) {
                options.cwd = try parseFlagValue(argv, &i, arg, "--cwd");
                try rejectControlChars("--cwd", options.cwd.?);
            } else if (std.mem.eql(u8, arg, "--settings") or std.mem.startsWith(u8, arg, "--settings=")) {
                options.settings_path = try parseFlagValue(argv, &i, arg, "--settings");
                try rejectControlChars("--settings", options.settings_path.?);
            } else if (std.mem.eql(u8, arg, "--setting-sources") or std.mem.startsWith(u8, arg, "--setting-sources=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--setting-sources");
                try rejectControlChars("--setting-sources", raw);
                options.setting_sources = try parseSettingSources(raw);
            } else if (std.mem.eql(u8, arg, "--scope") or std.mem.startsWith(u8, arg, "--scope=")) {
                options.scope = try parseFlagValue(argv, &i, arg, "--scope");
                try rejectControlChars("--scope", options.scope.?);
            } else if (std.mem.eql(u8, arg, "--prompt-label") or std.mem.startsWith(u8, arg, "--prompt-label=")) {
                options.prompt_label = try parseFlagValue(argv, &i, arg, "--prompt-label");
                try rejectControlChars("--prompt-label", options.prompt_label.?);
            } else if (std.mem.eql(u8, arg, "--preprocessor-provider") or std.mem.startsWith(u8, arg, "--preprocessor-provider=")) {
                options.preprocessor_provider = try parseFlagValue(argv, &i, arg, "--preprocessor-provider");
            } else if (std.mem.eql(u8, arg, "--preprocessor-model") or std.mem.startsWith(u8, arg, "--preprocessor-model=")) {
                options.preprocessor_model = try parseFlagValue(argv, &i, arg, "--preprocessor-model");
            } else if (std.mem.eql(u8, arg, "--preprocessor-base-url") or std.mem.startsWith(u8, arg, "--preprocessor-base-url=")) {
                options.preprocessor_base_url = try parseFlagValue(argv, &i, arg, "--preprocessor-base-url");
            } else if (std.mem.eql(u8, arg, "--preprocessor-api-key") or std.mem.startsWith(u8, arg, "--preprocessor-api-key=")) {
                options.preprocessor_api_key = try parseFlagValue(argv, &i, arg, "--preprocessor-api-key");
            } else if (std.mem.eql(u8, arg, "--preprocessor-max-output-tokens") or std.mem.startsWith(u8, arg, "--preprocessor-max-output-tokens=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--preprocessor-max-output-tokens");
                const val = try std.fmt.parseInt(usize, raw, 10);
                // Reject 0 explicitly instead of silently substituting a
                // default. A user who passes 0 probably expects the flag
                // to take effect in some way; swallowing it is a silent
                // misconfiguration footgun.
                if (val == 0) return error.InvalidFlagValue;
                options.preprocessor_max_output_tokens = @min(val, 16 * 1024 * 1024);
            } else if (std.mem.eql(u8, arg, "--transcript-max-lines") or std.mem.startsWith(u8, arg, "--transcript-max-lines=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--transcript-max-lines");
                const val = try std.fmt.parseInt(usize, raw, 10);
                if (val == 0) return error.InvalidFlagValue;
                options.transcript_max_lines = @min(val, 10_000_000);
            } else if (std.mem.eql(u8, arg, "--append-system-prompt") or std.mem.startsWith(u8, arg, "--append-system-prompt=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--append-system-prompt");
                // Cap at 64 KiB to match cfg.instruction_file_cap_bytes
                // (the per-file limit for instruction fragments).
                // Shell ARG_MAX is ~256 KiB on macOS / 2 MiB on
                // Linux, so an argv blob that exceeds 64 KiB is
                // almost certainly a mistake (or a programmatic
                // caller abusing exec*). The --append-system-prompt-
                // file alternative exists specifically for larger
                // inputs, with its own 1 MiB cap and file-read path.
                const cap_bytes: usize = 64 * 1024;
                if (raw.len > cap_bytes) {
                    try std_io.stderrWriter().print(
                        "error: --append-system-prompt: value is {d} bytes, exceeds the {d} KiB inline cap.\n  - Move the text to a file and pass --append-system-prompt-file <path> instead.\n",
                        .{ raw.len, cap_bytes / 1024 },
                    );
                    return error.FlagValueTooLarge;
                }
                options._append_system_prompt_inline = raw;
                try mergeAppendSystemPrompt(allocator, &options);
            } else if (std.mem.eql(u8, arg, "--append-system-prompt-file") or std.mem.startsWith(u8, arg, "--append-system-prompt-file=")) {
                const path = try parseFlagValue(argv, &i, arg, "--append-system-prompt-file");
                // Read the file now so downstream code only sees a
                // single string. Cap at 1 MiB to keep a pathological
                // input from blowing process memory before the
                // system-prompt budget check kicks in.
                // Surface a targeted stderr line for each failure
                // class so the user doesn't get a bare error-enum
                // name ("error.InvalidFlagValue") from main.zig's
                // catch block.
                const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1 * 1024 * 1024)) catch |err| {
                    const stderr = std_io.stderrWriter();
                    switch (err) {
                        error.FileNotFound => stderr.print(
                            "error: --append-system-prompt-file: no such file: {s}\n",
                            .{path},
                        ) catch {},
                        error.AccessDenied => stderr.print(
                            "error: --append-system-prompt-file: permission denied reading {s}\n  - Check the file's mode and owner; zcode does not elevate.\n",
                            .{path},
                        ) catch {},
                        error.IsDir => stderr.print(
                            "error: --append-system-prompt-file: path is a directory, expected a regular file: {s}\n",
                            .{path},
                        ) catch {},
                        error.FileTooBig => stderr.print(
                            "error: --append-system-prompt-file: file exceeds the 1 MiB cap: {s}\n  - Split it or prune the prompt before feeding it in.\n",
                            .{path},
                        ) catch {},
                        else => stderr.print(
                            "error: --append-system-prompt-file: cannot read {s} ({s}).\n",
                            .{ path, @errorName(err) },
                        ) catch {},
                    }
                    // We already printed a detailed message above, so
                    // return a distinct error tag that main.zig can
                    // recognize and exit cleanly without echoing its
                    // generic "flag value is out of range" line.
                    return error.FlagFileUnreadable;
                };
                if (options._owned_append_system_prompt_file) |old| allocator.free(old);
                options._owned_append_system_prompt_file = bytes;
                try mergeAppendSystemPrompt(allocator, &options);
            } else if (std.mem.eql(u8, arg, "--append-subagent-system-prompt") or std.mem.startsWith(u8, arg, "--append-subagent-system-prompt=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--append-subagent-system-prompt");
                // Same 64 KiB inline cap and the same reasoning as
                // --append-system-prompt: the `-file` form exists for text
                // too long to pass on the command line.
                const cap_bytes: usize = 64 * 1024;
                if (raw.len > cap_bytes) {
                    try std_io.stderrWriter().print(
                        "error: --append-subagent-system-prompt: value is {d} bytes, exceeds the {d} KiB inline cap.\n  - Move the text to a file and pass --append-subagent-system-prompt-file <path> instead.\n",
                        .{ raw.len, cap_bytes / 1024 },
                    );
                    return error.FlagValueTooLarge;
                }
                // "The two flags can't be combined."
                if (options._owned_append_subagent_system_prompt != null) {
                    try std_io.stderrWriter().writeAll(
                        "error: --append-subagent-system-prompt and --append-subagent-system-prompt-file cannot be combined.\n  - Pass the text inline or point at a file, not both.\n",
                    );
                    // The specific line is already out; UsageErrorReported
                    // makes main.zig exit 2 without a second generic line.
                    return error.UsageErrorReported;
                }
                options.append_subagent_system_prompt = raw;
            } else if (std.mem.eql(u8, arg, "--append-subagent-system-prompt-file") or std.mem.startsWith(u8, arg, "--append-subagent-system-prompt-file=")) {
                const path = try parseFlagValue(argv, &i, arg, "--append-subagent-system-prompt-file");
                // "The two flags can't be combined." Checked before the read
                // so a conflicting pair fails on the flags, not on the file.
                if (options.append_subagent_system_prompt != null) {
                    try std_io.stderrWriter().writeAll(
                        "error: --append-subagent-system-prompt and --append-subagent-system-prompt-file cannot be combined.\n  - Pass the text inline or point at a file, not both.\n",
                    );
                    // The specific line is already out; UsageErrorReported
                    // makes main.zig exit 2 without a second generic line.
                    return error.UsageErrorReported;
                }
                const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1 * 1024 * 1024)) catch |err| {
                    const stderr = std_io.stderrWriter();
                    switch (err) {
                        error.FileNotFound => stderr.print(
                            "error: --append-subagent-system-prompt-file: no such file: {s}\n",
                            .{path},
                        ) catch {},
                        error.AccessDenied => stderr.print(
                            "error: --append-subagent-system-prompt-file: permission denied reading {s}\n  - Check the file's mode and owner; zcode does not elevate.\n",
                            .{path},
                        ) catch {},
                        error.IsDir => stderr.print(
                            "error: --append-subagent-system-prompt-file: path is a directory, expected a regular file: {s}\n",
                            .{path},
                        ) catch {},
                        error.StreamTooLong, error.FileTooBig => stderr.print(
                            "error: --append-subagent-system-prompt-file: file exceeds the 1 MiB cap: {s}\n  - Split it or prune the prompt before feeding it in.\n",
                            .{path},
                        ) catch {},
                        else => stderr.print(
                            "error: --append-subagent-system-prompt-file: cannot read {s} ({s}).\n",
                            .{ path, @errorName(err) },
                        ) catch {},
                    }
                    return error.FlagFileUnreadable;
                };
                options._owned_append_subagent_system_prompt = bytes;
                options.append_subagent_system_prompt = bytes;
            } else if (std.mem.eql(u8, arg, "--anthropic") or
                std.mem.eql(u8, arg, "--openrouter") or
                std.mem.eql(u8, arg, "--local") or
                std.mem.eql(u8, arg, "--oauth") or
                std.mem.eql(u8, arg, "--browser"))
            {
                // `zcode login --local` and friends. Kept in its own field so a
                // stray `--local` on some other command cannot be mistaken for
                // that command's subject.
                options.login_method = arg[2..];
            } else if (std.mem.eql(u8, arg, "--continue")) {
                options.command = .session_continue;
            } else if (std.mem.eql(u8, arg, "--resume") or std.mem.startsWith(u8, arg, "--resume=")) {
                options.command = .session_resume;
                options.subject = try parseFlagValue(argv, &i, arg, "--resume");
            } else if (std.mem.eql(u8, arg, "--permission-mode") or std.mem.startsWith(u8, arg, "--permission-mode=")) {
                // cli-flags-01: reference-spelled alias for --approval-mode.
                // Both land in the same `approval_mode` field so the live
                // approval engine (which already understands every reference
                // spelling; see permission_decision.isReferenceModeName)
                // picks it up unchanged. hooks-permissions-05: "auto" is now a
                // first-class (approximated) reference mode -- see
                // permission_decision.Mode's doc comment -- so it passes
                // through unchanged like every other reference spelling
                // instead of degrading to "tiered-auto".
                const raw = try parseFlagValue(argv, &i, arg, "--permission-mode");
                try rejectControlChars("--permission-mode", raw);
                options.used_permission_mode_flag = true;
                options.approval_mode = raw;
            } else if (std.mem.eql(u8, arg, "--dangerously-skip-permissions")) {
                // Claude Code's spelling for what zcode already calls --yolo
                // (approval.evaluate's yolo_mode branch approves everything
                // except a BLOCKED-tier call). Set both so either name works.
                options.dangerously_skip_permissions = true;
                options.yolo = true;
            } else if (std.mem.eql(u8, arg, "--allow-dangerously-skip-permissions")) {
                // Distinct from the above: only PERMITS bypass to be enabled
                // later; must never itself auto-approve. Does not set yolo.
                options.allow_dangerously_skip_permissions = true;
            } else if (std.mem.eql(u8, arg, "--add-dir") or std.mem.startsWith(u8, arg, "--add-dir=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--add-dir");
                try rejectControlChars("--add-dir", raw);
                options.add_dir = try appendCommaJoined(allocator, &options._owned_add_dir, raw);
            } else if (std.mem.eql(u8, arg, "--allowedTools") or std.mem.startsWith(u8, arg, "--allowedTools=") or
                std.mem.eql(u8, arg, "--allowed-tools") or std.mem.startsWith(u8, arg, "--allowed-tools="))
            {
                const flag_name = if (std.mem.startsWith(u8, arg, "--allowedTools")) "--allowedTools" else "--allowed-tools";
                const raw = try parseFlagValue(argv, &i, arg, flag_name);
                try rejectControlChars(flag_name, raw);
                options.allowed_tools = try appendCommaJoined(allocator, &options._owned_allowed_tools, raw);
            } else if (std.mem.eql(u8, arg, "--disallowedTools") or std.mem.startsWith(u8, arg, "--disallowedTools=") or
                std.mem.eql(u8, arg, "--disallowed-tools") or std.mem.startsWith(u8, arg, "--disallowed-tools="))
            {
                const flag_name = if (std.mem.startsWith(u8, arg, "--disallowedTools")) "--disallowedTools" else "--disallowed-tools";
                const raw = try parseFlagValue(argv, &i, arg, flag_name);
                try rejectControlChars(flag_name, raw);
                options.disallowed_tools = try appendCommaJoined(allocator, &options._owned_disallowed_tools, raw);
            } else if (std.mem.eql(u8, arg, "--tools") or std.mem.startsWith(u8, arg, "--tools=")) {
                // Unlike the other list flags, "" is a meaningful value here
                // (disable every tool per Claude's own --tools wording), so
                // it must reach appendCommaJoined even when empty -- handled
                // specially since parseFlagValue's bare-token form allows an
                // empty next argv token (only the `=""` form is rejected).
                const raw = try parseFlagValue(argv, &i, arg, "--tools");
                try rejectControlChars("--tools", raw);
                options.tools_flag = try appendCommaJoined(allocator, &options._owned_tools_flag, raw);
            } else if (std.mem.eql(u8, arg, "--betas") or std.mem.startsWith(u8, arg, "--betas=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--betas");
                try rejectControlChars("--betas", raw);
                options.betas = try appendCommaJoined(allocator, &options._owned_betas, raw);
            } else if (std.mem.eql(u8, arg, "--agents") or std.mem.startsWith(u8, arg, "--agents=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--agents");
                // Inline JSON is validated here, where it always was: the
                // value is self-contained, so nothing later in argv can
                // change the verdict. A path arm cannot be judged yet --
                // it is legal only with `--print`, which may come after
                // this flag -- so it is parked for `resolveAgentsFileFlag`.
                // A repeated flag is last-wins, so each arm clears the
                // other.
                if (looksLikeInlineAgentsJson(raw)) {
                    try validateAgentsJson(raw, null);
                    options.agents_json = raw;
                    options._agents_path = null;
                } else {
                    options.agents_json = null;
                    options._agents_path = raw;
                }
            } else if (std.mem.eql(u8, arg, "--mcp-config") or std.mem.startsWith(u8, arg, "--mcp-config=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--mcp-config");
                try validateMcpConfigEntry(allocator, raw);
                options.mcp_config = try appendOwnedListValue(allocator, options.mcp_config, &options._owned_mcp_config, raw);
            } else if (std.mem.eql(u8, arg, "--strict-mcp-config")) {
                options.strict_mcp_config = true;
            } else if (std.mem.eql(u8, arg, "--plugin-dir") or std.mem.startsWith(u8, arg, "--plugin-dir=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--plugin-dir");
                try rejectControlChars("--plugin-dir", raw);
                options.plugin_dirs = try appendOwnedListValue(allocator, options.plugin_dirs, &options._owned_plugin_dirs, raw);
            } else if (std.mem.eql(u8, arg, "--plugin-url") or std.mem.startsWith(u8, arg, "--plugin-url=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--plugin-url");
                try rejectControlChars("--plugin-url", raw);
                options.plugin_urls = try appendOwnedListValue(allocator, options.plugin_urls, &options._owned_plugin_urls, raw);
            } else if (std.mem.eql(u8, arg, "--worktree") or std.mem.startsWith(u8, arg, "--worktree=")) {
                options.worktree_requested = true;
                if (std.mem.indexOfScalar(u8, arg, '=')) |eq_idx| {
                    const raw = arg[eq_idx + 1 ..];
                    if (raw.len == 0) return error.MissingFlagValue;
                    try rejectControlChars("--worktree", raw);
                    // `--worktree=<name>` says "this IS the name", so a name
                    // that cannot be one is a usage error rather than a
                    // silently auto-generated worktree. The name is joined
                    // under `<repo>/.claude/worktrees/`, so a traversing or
                    // absolute one would place the "isolated" checkout
                    // outside it.
                    if (!worktree_launch.nameIsSafe(raw)) return reportWorktreeNameError(raw);
                    options.worktree_name = raw;
                } else if (worktreeNameArg(argv, i + 1)) |raw| {
                    // cli-flags-08: the documented spelling is
                    // `claude --worktree <name>` with a SPACE, and the name
                    // is optional ("If you omit the name, Claude generates
                    // one"). Only `--worktree=name` was accepted here, so
                    // `--worktree feature-x` silently created an
                    // auto-generated worktree and left `feature-x` to be
                    // parsed as a prompt word -- and a `WorktreeCreate` hook
                    // reading `name` from its payload got the generated slug
                    // rather than the one the user asked for.
                    i += 1;
                    try rejectControlChars("--worktree", raw);
                    options.worktree_name = raw;
                }
            } else if (std.mem.eql(u8, arg, "--tmux")) {
                options.tmux_mode = "";
            } else if (std.mem.startsWith(u8, arg, "--tmux=")) {
                const raw = arg["--tmux=".len..];
                try rejectControlChars("--tmux", raw);
                options.tmux_mode = raw;
            } else if (std.mem.eql(u8, arg, "--system-prompt") or std.mem.startsWith(u8, arg, "--system-prompt=")) {
                options.system_prompt = try parseFlagValue(argv, &i, arg, "--system-prompt");
            } else if (std.mem.eql(u8, arg, "--system-prompt-file") or std.mem.startsWith(u8, arg, "--system-prompt-file=")) {
                const path = try parseFlagValue(argv, &i, arg, "--system-prompt-file");
                const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1 * 1024 * 1024)) catch |err| {
                    const stderr = std_io.stderrWriter();
                    switch (err) {
                        error.FileNotFound => stderr.print("error: --system-prompt-file: no such file: {s}\n", .{path}) catch {},
                        error.AccessDenied => stderr.print("error: --system-prompt-file: permission denied reading {s}\n", .{path}) catch {},
                        error.IsDir => stderr.print("error: --system-prompt-file: path is a directory, expected a regular file: {s}\n", .{path}) catch {},
                        error.StreamTooLong => stderr.print("error: --system-prompt-file: file exceeds the 1 MiB cap: {s}\n", .{path}) catch {},
                        else => stderr.print("error: --system-prompt-file: cannot read {s} ({s}).\n", .{ path, @errorName(err) }) catch {},
                    }
                    return error.FlagFileUnreadable;
                };
                options._owned_system_prompt = bytes;
                options.system_prompt = bytes;
            } else if (std.mem.eql(u8, arg, "--safe-mode")) {
                // `core/safe_mode.zig` is the gate every customization
                // subsystem reads, and it reads the env var -- so mirror the
                // flag into it, exactly as --bare does into ZCODE_SIMPLE.
                // That also carries the mode to any child zcode spawns.
                options.safe_mode = true;
                _ = setenv("ZCODE_SAFE_MODE", "1", 1);
            } else if (std.mem.eql(u8, arg, "--exclude-dynamic-system-prompt-sections")) {
                // Documented: "Move per-user context, such as the auto memory
                // location, out of the system prompt and into the first user
                // message. Improves prompt-cache reuse across different users
                // and machines running the same task."
                options.exclude_dynamic_system_prompt_sections = true;
            } else if (std.mem.eql(u8, arg, "--init-only")) {
                // Documented: "Run Setup and SessionStart hooks, then exit
                // without starting a conversation." The Setup matcher value is
                // the flag that triggered it.
                options.init_only = true;
                options.setup_trigger = "init";
            } else if (std.mem.eql(u8, arg, "--init")) {
                // `claude -p --init`: Setup with the `init` matcher runs
                // BEFORE the session, which then proceeds normally.
                options.setup_trigger = "init";
            } else if (std.mem.eql(u8, arg, "--maintenance")) {
                options.setup_trigger = "maintenance";
            } else if (std.mem.eql(u8, arg, "--debug")) {
                options.debug = true;
                // Bare -d/--debug takes no value; an attached filter uses
                // --debug=<filter> (below) so a following bare positional
                // prompt is never swallowed as the filter value. `-d` (the
                // single-dash short form) is handled in the short-flag
                // switch below since it can't start with "--".
            } else if (std.mem.startsWith(u8, arg, "--debug=")) {
                options.debug = true;
                const raw = arg["--debug=".len..];
                try rejectControlChars("--debug", raw);
                options.debug_filter = raw;
            } else if (std.mem.eql(u8, arg, "--debug-file") or std.mem.startsWith(u8, arg, "--debug-file=")) {
                options.debug = true;
                options.debug_file = try parseFlagValue(argv, &i, arg, "--debug-file");
            } else if (std.mem.eql(u8, arg, "--disable-slash-commands")) {
                options.disable_slash_commands = true;
            } else if (std.mem.eql(u8, arg, "--effort") or std.mem.startsWith(u8, arg, "--effort=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--effort");
                options.effort = try normalizeEffortValue(raw);
            } else if (std.mem.eql(u8, arg, "--autocompact") or std.mem.startsWith(u8, arg, "--autocompact=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--autocompact");
                try rejectControlChars("--autocompact", raw);
                options.autocompact = raw;
            } else if (std.mem.eql(u8, arg, "--chrome")) {
                options.chrome = true;
            } else if (std.mem.eql(u8, arg, "--no-chrome")) {
                options.chrome = false;
            } else if (std.mem.eql(u8, arg, "--fallback-model") or std.mem.startsWith(u8, arg, "--fallback-model=")) {
                options.fallback_model = try parseFlagValue(argv, &i, arg, "--fallback-model");
            } else if (std.mem.eql(u8, arg, "--await-initialize")) {
                options.await_initialize = true;
            } else if (std.mem.eql(u8, arg, "--permission-prompts") or std.mem.startsWith(u8, arg, "--permission-prompts=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--permission-prompts");
                if (!std.mem.eql(u8, raw, "host") and !std.mem.eql(u8, raw, "none")) {
                    try std_io.stderrWriter().print(
                        "error: invalid --permission-prompts '{s}'. Expected one of: host, none.\n",
                        .{raw},
                    );
                    return error.UsageErrorReported;
                }
                options.permission_prompts = raw;
            } else if (std.mem.eql(u8, arg, "--brief")) {
                options.brief = true;
            } else if (std.mem.eql(u8, arg, "--restricted")) {
                options.restricted = true;
            } else if (std.mem.eql(u8, arg, "--key") or std.mem.startsWith(u8, arg, "--key=")) {
                options.audit_key_path = try parseFlagValue(argv, &i, arg, "--key");
            } else if (std.mem.eql(u8, arg, "--dry-run")) {
                options.dry_run = true;
            } else if (std.mem.eql(u8, arg, "--yes")) {
                // `project purge`'s confirmation-skip. zcode's global -y is
                // already the broader "assume yes" signal (--yolo); accept
                // the reference's own --yes spelling as a synonym so
                // scripts written against `claude project purge --yes` work.
                options.yolo = true;
            } else if (std.mem.eql(u8, arg, "--all")) {
                // `respawn --all`, and `session delete --all`.
                options.respawn_all = true;
            } else if (std.mem.eql(u8, arg, "--older-than") or std.mem.startsWith(u8, arg, "--older-than=")) {
                const raw = try parseFlagValue(argv, &i, arg, "--older-than");
                options.older_than_days = std.fmt.parseInt(u32, std.mem.trimEnd(u8, raw, "d"), 10) catch {
                    try std_io.stderrWriter().print("error: invalid --older-than '{s}'. Expected a whole number of days, e.g. --older-than 30.\n", .{raw});
                    return error.UsageErrorReported;
                };
            } else if (std.mem.eql(u8, arg, "--allow-partial")) {
                options.allow_partial = true;
            } else if (std.mem.eql(u8, arg, "--replace-lost-key")) {
                options.replace_lost_key = true;
            } else if (std.mem.eql(u8, arg, "--ax-screen-reader")) {
                // cli-flags-24: pure alias of --accessible.
                options.accessible = true;
                options.no_color = true;
                options.no_spinner = true;
                options.no_thinking_summary = true;
                options.no_fullscreen = true;
            } else {
                return error.UnknownFlag;
            }
        } else if (arg.len == 2 and arg[0] == '-') {
            switch (arg[1]) {
                'c' => {
                    options.command = .session_continue;
                },
                'r' => {
                    if (i + 1 >= argv.len) return error.MissingFlagValue;
                    i += 1;
                    options.command = .session_resume;
                    options.subject = argv[i];
                },
                'h' => {
                    options.command = .help;
                    return options;
                },
                'q' => {
                    options.quiet = true;
                    options.no_spinner = true;
                    options.no_thinking_summary = true;
                },
                // `-v` short form for `--verbose`. Previously fell to
                // the positional branch (dead flag), then produced a
                // confusing "unrecognized subcommand" downstream.
                'v' => options.verbose = true,
                'j' => options.json = true,
                'y' => options.yolo = true,
                // cli-flags-14: bare `-d` enables debug-level logging with
                // no category filter (an attached filter needs the long
                // `--debug=<filter>` form; `-d<filter>` is not supported,
                // matching how `-v`/`-q`/`-y` also take no attached value).
                'd' => options.debug = true,
                // cli-flags-08: bare `-w` (no attached name -- that needs
                // the long `--worktree=name` form, since `-wname` is not a
                // form Claude Code's own CLI supports either).
                'w' => options.worktree_requested = true,
                'V' => {
                    // Short form for --version. Uppercase so it
                    // doesn't collide with -v (verbose).
                    options.command = .version;
                    return options;
                },
                'm' => {
                    if (i + 1 >= argv.len) return error.MissingFlagValue;
                    i += 1;
                    options.model = argv[i];
                },
                'p' => {
                    if (i + 1 >= argv.len) return error.MissingFlagValue;
                    i += 1;
                    options.provider = argv[i];
                },
                'n' => {
                    // phase-26 daemon-background-11: `-n <name>` session label
                    // at creation (the `--name`/`--name=` forms are handled in
                    // the long-flag chain above).
                    if (i + 1 >= argv.len) return error.MissingFlagValue;
                    i += 1;
                    const value = argv[i];
                    if (value.len == 0) return error.MissingFlagValue;
                    options.name = value;
                    try rejectControlChars("--name", value);
                },
                // Previously: `else => try positional.append(arg)`, so
                // `zcode -x` silently fell through to "unrecognized
                // subcommand" which hid the real mistake. Flag parse
                // errors now stay flag parse errors.
                else => return error.UnknownFlag,
            }
        } else {
            try positional.append(arg);
        }
    }

    // errors, "Conflict between --bg and --print": "--bg starts a background
    // session that you later attach to with `claude agents`, while --print
    // runs non-interactively and never starts the interactive session that
    // `claude agents` attaches to." The pair is refused rather than silently
    // "creating a background job that could never be attached to", which is
    // what zcode did: `main.zig` only detaches for `.repl`/`.run`/`.exec`, so
    // a `--print` run dropped `--bg` on the floor and just ran the turn.
    //
    // Checked here, after the whole of argv has been seen but before the
    // positional dispatch below (which has ~30 `return options` exits), so
    // every spelling of the invocation is covered. `-p` is zcode's
    // `--provider`, not `--print`, so only the long flag participates.
    if (options.bg and options.print) {
        try std_io.stderrWriter().writeAll(
            "error: --bg and --print cannot be combined.\n" ++
                "  - --bg starts a background session to attach to later; --print runs non-interactively and never starts one.\n" ++
                "  - Drop --print to background the session, or drop --bg to run headless.\n",
        );
        // The specific line is already out; UsageErrorReported makes
        // main.zig exit non-zero without a second generic line.
        return error.UsageErrorReported;
    }

    // The whole of argv has been seen, so `--print` is settled and the
    // `--agents` path arm can finally be resolved. It goes here rather than
    // after the positional dispatch below because that dispatch has ~30
    // `return options` exits; the one thing it still decides that matters
    // here is whether the head positional is a `run`/`exec` one-shot, which
    // is print-equivalent, so that is read straight off `positional`.
    {
        const head: ?[]const u8 = if (positional.items.len > 0) positional.items[0] else null;
        const one_shot = head != null and
            (std.mem.eql(u8, head.?, "run") or std.mem.eql(u8, head.?, "exec"));
        try resolveAgentsFileFlag(allocator, &options, options.print or options.headless or one_shot);
    }

    if (options.command == .session_continue) {
        if (positional.items.len > 0) {
            options.prompt = try parsePrompt(allocator, positional.items, &options);
        }
        return options;
    }
    if (options.command == .session_resume) {
        // sessions-storage-12: a trailing positional after `--resume <id>`
        // (or `--resume=<id>`) is a queued prompt for `--print`, exactly
        // like `--continue`'s handling just above -- previously this was
        // silently dropped (never assigned to options.prompt), so `zcode
        // --resume <id> --print "<prompt>"` had no way to say what the
        // resumed session should answer.
        if (positional.items.len > 0) {
            options.prompt = try parsePrompt(allocator, positional.items, &options);
        }
        return options;
    }

    if (positional.items.len == 0) {
        // sdk-headless-01: `--print` with no positional is still a headless
        // run, not the interactive REPL. This happens when the prompt arrives
        // over `--input-format stream-json` (the stdin NDJSON stream drives the
        // turns) rather than as a CLI argument. Resolve to `.run` with a null
        // prompt; the headless dispatcher reads the prompt from stdin.
        if (options.print) {
            options.command = .run;
            return options;
        }
        options.command = .repl;
        return options;
    }

    const head = positional.items[0];
    if (std.mem.eql(u8, head, "run")) {
        options.command = .run;
        // run/exec are headless one-shot paths; gate SDK flags on them too.
        options.headless = true;
        options.prompt = try parsePrompt(allocator, positional.items[1..], &options);
        return options;
    }
    if (std.mem.eql(u8, head, "version")) {
        options.command = .version;
        return options;
    }
    if (std.mem.eql(u8, head, "exec")) {
        options.command = .exec;
        options.headless = true;
        options.prompt = try parsePrompt(allocator, positional.items[1..], &options);
        return options;
    }
    if (std.mem.eql(u8, head, "completion")) {
        if (positional.items.len < 2) return error.MissingSubcommand;
        options.command = .completion;
        options.subject = positional.items[1]; // bash | zsh | fish
        return options;
    }
    if (std.mem.eql(u8, head, "models")) {
        if (positional.items.len < 2) return error.MissingSubcommand;
        if (std.mem.eql(u8, positional.items[1], "list")) {
            options.command = .models_list;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "test")) {
            options.command = .models_test;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "providers")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode providers - Inspect and log into LLM providers.
                \\
                \\Subcommands:
                \\  status              Print each provider with its configured=true/false
                \\                      and where the key was resolved from (env, keychain,
                \\                      config, default).
                \\  login [provider]    Interactive sign-in: API key, local model, or
                \\                      browser OAuth. Same as `zcode login`.
                \\  logout [provider]   Print the env-var name to unset.
                \\
                \\Providers are provisioned via either the keychain (`zcode keychain set`)
                \\or a provider-standard env var (ANTHROPIC_API_KEY, OPENAI_API_KEY, ...).
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "login")) {
            options.command = .providers_login;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "logout")) {
            options.command = .providers_logout;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "status")) {
            options.command = .providers_status;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "login")) {
        // `zcode login` with no argument asks; the flags let scripts and the
        // docs name one path directly.
        options.command = .login;
        // `zcode login local` reads as well as `zcode login --local`; accept both.
        if (options.login_method == null and positional.items.len > 1) {
            options.login_method = positional.items[1];
        }
        return options;
    }
    if (std.mem.eql(u8, head, "session")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode session - Manage session history and checkpoints.
                \\
                \\Subcommands:
                \\  list                                   List sessions newest-first.
                \\  resume [id-or-term]                    Resume by id or fuzzy term; no
                \\                                         arg lists sessions to pick from.
                \\  continue ["prompt"]                    Resume the most recent session,
                \\                                         optionally with an opening prompt.
                \\  compact [id]                           Compact the session transcript.
                \\  export <id>                            Print the session bundle as JSON.
                \\  checkpoint <id> [label]                Tag the current state of <id>.
                \\  checkpoints <id>                       List checkpoints for <id>.
                \\  restore <id> [checkpoint]              Restore workspace from a checkpoint.
                \\  share <id> [label]                     Emit a share URL (local daemon).
                \\  import <bundle-json>                   Import a session bundle.
                \\  undo <id> [count]                      Drop the last N turns.
                \\  fork <id> [label]                      Copy <id> into a new session.
                \\  delete <id> --yes                      Erase a session and every trace of it
                \\                                         (sidecars, checkpoints, tool output,
                \\                                         shares, prompt-history lines).
                \\  delete --all --yes                     Erase every session.
                \\  delete --older-than <days> --yes       Erase sessions older than <days>.
                \\  rotate-key --yes                       New session encryption key; the old
                \\                                         one is kept so old sessions still open.
                \\
                \\Options:
                \\  --allow-partial                        Resume/export using only the records
                \\                                         that decrypt; without it a damaged or
                \\                                         key-less session refuses to load.
                \\  --replace-lost-key                     With rotate-key: mint a key in place of
                \\                                         a lost one (its sessions stay unreadable).
                \\
                \\Examples:
                \\  zcode session list
                \\  zcode -c "continue where we left off"
                \\  zcode session export <id> > session.json
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "list")) {
            options.command = .session_list;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "resume")) {
            // Arg is optional ONLY on a real TTY: `session resume` with no
            // id/term there prints the session list with a resume hint (the
            // interactive picker lives in the REPL). Piped/non-interactive
            // callers (scripts, CI) get the same targeted usage error as
            // every other <id>-required session subcommand instead of a
            // silent listing -- there is no terminal to pick from.
            const subject = if (positional.items.len > 2) positional.items[2] else null;
            if (subject == null and std.c.isatty(std.Io.File.stdin().handle) == 0) {
                return reportUsageError("session resume", "<session-id>", "session resume <session-id>");
            }
            options.command = .session_resume;
            options.subject = subject;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "compact")) {
            if (positional.items.len < 3) return reportUsageError("session compact", "<session-id>", "session compact <session-id>");
            options.command = .session_compact;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "export")) {
            if (positional.items.len < 3) return reportUsageError("session export", "<session-id>", "session export <session-id> [md]");
            options.command = .session_export;
            options.subject = positional.items[2];
            if (positional.items.len > 3) {
                options.markdown = std.mem.eql(u8, positional.items[3], "md") or std.mem.eql(u8, positional.items[3], "markdown");
            }
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "checkpoint")) {
            if (positional.items.len < 3) return reportUsageError("session checkpoint", "<session-id>", "session checkpoint <session-id> [label]");
            options.command = .session_checkpoint;
            options.subject = positional.items[2];
            if (positional.items.len > 3) {
                options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            }
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "checkpoints")) {
            if (positional.items.len < 3) return reportUsageError("session checkpoints", "<session-id>", "session checkpoints <session-id>");
            options.command = .session_checkpoints;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "restore")) {
            if (positional.items.len < 3) return reportUsageError("session restore", "<session-id>", "session restore <session-id> <label>");
            if (positional.items.len < 4) return reportUsageError("session restore", "<label>", "session restore <session-id> <label>");
            options.command = .session_restore;
            options.subject = positional.items[2];
            options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "share")) {
            if (positional.items.len < 3) return reportUsageError("session share", "<session-id>", "session share <session-id> [label]");
            options.command = .session_share;
            options.subject = positional.items[2];
            if (positional.items.len > 3) {
                options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            }
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "import")) {
            if (positional.items.len < 3) return reportUsageError("session import", "<bundle-path>", "session import <bundle-path>");
            options.command = .session_import;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "undo")) {
            if (positional.items.len < 3) return reportUsageError("session undo", "<session-id>", "session undo <session-id>");
            options.command = .session_undo;
            options.subject = positional.items[2];
            if (positional.items.len > 3) {
                options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            }
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "fork")) {
            if (positional.items.len < 3) return reportUsageError("session fork", "<session-id>", "session fork <session-id> [label]");
            options.command = .session_fork;
            options.subject = positional.items[2];
            if (positional.items.len > 3) {
                options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            }
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "rotate-key")) {
            options.command = .session_rotate_key;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "delete")) {
            options.command = .session_delete;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            if (options.subject == null and !options.respawn_all and options.older_than_days == null) {
                return reportUsageError("session delete", "<session-id> | --all | --older-than <days>", "session delete <session-id> --yes");
            }
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "agents")) {
        // cli-flags-33: Claude Code's `agents` manages BACKGROUND sessions
        // (part of the --bg/attach/logs/stop/rm family); zcode got to the
        // name first for a different concept (declared sub-agent
        // definitions). Rather than rename either, `agents --bg`/`agents ps`
        // bridges to the same listing `zcode ps` prints, so muscle memory
        // from Claude Code lands somewhere useful instead of an error.
        if (options.bg or (positional.items.len >= 2 and std.mem.eql(u8, positional.items[1], "ps"))) {
            options.command = .ps;
            return options;
        }
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(AGENTS_NO_SUBCOMMAND_HELP);
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "list")) {
            options.command = .agents_list;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "show")) {
            if (positional.items.len < 3) return reportUsageError("agents show", "<name>", "agents show <name>");
            options.command = .agents_show;
            options.subject = positional.items[2];
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "daemon")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode daemon - Local HTTP daemon for session sharing and browser handoff.
                \\
                \\Subcommands:
                \\  start                           Spawn the daemon on 127.0.0.1:<ephemeral>.
                \\                                  Prints pid, port, and the state file that
                \\                                  holds its bearer token (mode 0600).
                \\  status                          Show running daemon pid, port, started time.
                \\  stop                            SIGTERM the running daemon and clean up state.
                \\  handoff <session-id> [label]    Publish share URLs for a session that open
                \\                                  that bundle only and expire in 15 minutes.
                \\
                \\The daemon is scoped to the current user, binds to loopback only, answers
                \\only requests addressed to 127.0.0.1, localhost or [::1] on its port, and
                \\needs the bearer token in an Authorization header on every route except
                \\/status (handoff links carry their own short-lived token instead). It runs
                \\until `zcode daemon stop`. ZCODE_DAEMON_ROLE (none, viewer, auditor, editor,
                \\owner; default owner) sets what that token may do; any other value stops it.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "start")) {
            options.command = .daemon_start;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "status")) {
            options.command = .daemon_status;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "stop")) {
            options.command = .daemon_stop;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "handoff")) {
            if (positional.items.len < 3) return reportUsageError("daemon handoff", "<session-id>", "daemon handoff <session-id> [label]");
            options.command = .daemon_handoff;
            options.subject = positional.items[2];
            if (positional.items.len > 3) {
                options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            }
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "serve")) {
            options.command = .daemon_serve;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            if (positional.items.len > 3) {
                options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            }
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "kairos")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode kairos - Always-on autonomous background agent (per-project).
                \\
                \\Subcommands:
                \\  start                           Spawn the detached KAIROS process for this repo.
                \\  status                          Show whether KAIROS is running for this repo.
                \\  stop                            SIGTERM the running KAIROS process.
                \\
                \\KAIROS fires this project's scheduled tasks while no interactive REPL is
                \\present, and yields the moment one appears. Disabled by default; runs only
                \\when started. See docs/KAIROS.md.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "start")) {
            options.command = .kairos_start;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "status")) {
            options.command = .kairos_status;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "stop")) {
            options.command = .kairos_stop;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "serve")) {
            // Internal: launched detached by `kairos start`. cwd is passed
            // explicitly so the child operates on the right project.
            options.command = .kairos_serve;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        return error.UnknownSubcommand;
    }
    // phase-26 daemon-background-09/01/10, extended by cli-flags-27/32: the
    // detached-session surface. `ps` lists live sessions; `kill`/`stop
    // <id|pid>` (aliases, matching the reference `stop|kill <id>`) SIGTERM
    // one WITHOUT deleting its registry entry, so the conversation stays
    // resumable; `rm <id|pid>` is the destructive delete zcode's `kill`
    // used to perform unconditionally; `attach <id|pid>` reopens a
    // still-registered session's conversation interactively; `logs
    // <id|pid>` dumps a --bg session's captured output.
    if (std.mem.eql(u8, head, "ps")) {
        options.command = .ps;
        return options;
    }
    if (std.mem.eql(u8, head, "kill") or std.mem.eql(u8, head, "stop")) {
        if (positional.items.len < 2) return reportUsageError(head, "<id|pid>", "kill <id|pid>");
        options.command = .kill;
        options.subject = positional.items[1];
        return options;
    }
    if (std.mem.eql(u8, head, "rm")) {
        if (positional.items.len < 2) return reportUsageError("rm", "<id|pid>", "rm <id|pid>");
        options.command = .rm;
        options.subject = positional.items[1];
        return options;
    }
    if (std.mem.eql(u8, head, "attach")) {
        if (positional.items.len < 2) return reportUsageError("attach", "<id|pid>", "attach <id|pid>");
        options.command = .attach;
        options.subject = positional.items[1];
        return options;
    }
    if (std.mem.eql(u8, head, "logs")) {
        if (positional.items.len < 2) return reportUsageError("logs", "<id|pid>", "logs <id|pid>");
        options.command = .logs;
        options.subject = positional.items[1];
        return options;
    }
    if (std.mem.eql(u8, head, "import")) {
        // cli-flags-29: `zcode import [codex|gemini] [--dry-run] [--yes]` --
        // NOT `session import <bundle-path>` (session_import above), a
        // different, already-existing feature that happens to share the
        // word "import". `--dry-run`/`--yes` are parsed generically earlier
        // in this function into options.dry_run/options.yolo; only the
        // source name (if any) is left to capture here.
        options.command = .import_agent_config;
        options.subject = if (positional.items.len > 1) positional.items[1] else null;
        return options;
    }
    if (std.mem.eql(u8, head, "hooks")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode hooks - List declared lifecycle hooks.
                \\
                \\Subcommands:
                \\  list    List hooks registered for this workspace with their
                \\          fingerprints and trust state.
                \\
                \\Hooks are TOML-declared shell commands that fire on specific
                \\events (pre-tool-use, post-tool-use, session-start, etc.).
                \\Trust them explicitly via `zcode trust hook-allow <path>`.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "list")) {
            options.command = .hooks_list;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "marketplace")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode marketplace - Manage remote plugin/command/agent source registries.
                \\
                \\Subcommands:
                \\  sources                          List configured marketplace sources.
                \\  add <name> <url> [sha256]        Register a new source; SHA-256
                \\                                   optionally pins the index file.
                \\  remove <name>                    Remove a source.
                \\  refresh                          Re-fetch every source index.
                \\
                \\Sources ship agent/plugin/command manifests; entries are only installed
                \\after passing the per-source allow/block trust policy.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "sources")) {
            options.command = .marketplace_sources;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "add")) {
            if (positional.items.len < 3) return reportUsageError("marketplace add", "<name>", "marketplace add <name> <url> [sha256]");
            if (positional.items.len < 4) return reportUsageError("marketplace add", "<url>", "marketplace add <name> <url> [sha256]");
            options.command = .marketplace_add;
            options.subject = positional.items[2];
            options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "remove")) {
            if (positional.items.len < 3) return reportUsageError("marketplace remove", "<name>", "marketplace remove <name>");
            options.command = .marketplace_remove;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "refresh")) {
            options.command = .marketplace_refresh;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "plugins") or std.mem.eql(u8, head, "plugin")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode plugins - Install and manage agent-facing plugins.
                \\
                \\Inspect:
                \\  list                List installed plugins with version + source.
                \\  show <name>         Print plugin manifest details.
                \\  marketplace [name]  Browse available plugins from registered sources.
                \\
                \\Lifecycle:
                \\  install <name>      Install a plugin from a configured marketplace.
                \\  uninstall <name>    Remove an installed plugin.
                \\  update <name>       Reinstall from the marketplace (latest version).
                \\  enable <name>       Turn a plugin on (persists in plugin_settings.json).
                \\  disable <name>      Turn a plugin off without uninstalling it.
                \\  disable-all         Disable every installed plugin.
                \\
                \\Enable/disable accept an optional --scope user|workspace.
                \\Plugins go through the trust allow/block policy before installation.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "list")) {
            options.command = .plugins_list;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "show")) {
            if (positional.items.len < 3) return reportUsageError("plugins show", "<name>", "plugins show <name>");
            options.command = .plugins_show;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "marketplace")) {
            options.command = .plugins_marketplace;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "install")) {
            if (positional.items.len < 3) return reportUsageError("plugins install", "<name>", "plugins install <name>");
            options.command = .plugins_install;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "uninstall")) {
            if (positional.items.len < 3) return reportUsageError("plugins uninstall", "<name>", "plugins uninstall <name>");
            options.command = .plugins_uninstall;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "update")) {
            if (positional.items.len < 3) return reportUsageError("plugins update", "<name>", "plugins update <name>");
            options.command = .plugins_update;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "enable")) {
            if (positional.items.len < 3) return reportUsageError("plugins enable", "<name>", "plugins enable <name> [--scope user|workspace]");
            options.command = .plugins_enable;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "disable")) {
            if (positional.items.len < 3) return reportUsageError("plugins disable", "<name>", "plugins disable <name> [--scope user|workspace]");
            options.command = .plugins_disable;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "disable-all")) {
            options.command = .plugins_disable_all;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "commands")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode commands - Manage /slash commands available in the REPL.
                \\
                \\Inspect & run:
                \\  list                       List installed slash commands.
                \\  show <name>                Print the command's frontmatter + body.
                \\  run <name> [args]          Invoke a slash command non-interactively.
                \\  marketplace [name]         Browse available commands.
                \\
                \\Lifecycle:
                \\  install <name>             Install from a configured marketplace.
                \\  uninstall <name>            Remove an installed command.
                \\  update <name>              Reinstall from the marketplace.
                \\
                \\Slash commands are markdown files under .claude/commands/ with YAML
                \\frontmatter declaring the allowed tool surface.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "list")) {
            options.command = .commands_list;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "show")) {
            if (positional.items.len < 3) return reportUsageError("commands show", "<name>", "commands show <name>");
            options.command = .commands_show;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "run")) {
            if (positional.items.len < 3) return reportUsageError("commands run", "<name>", "commands run <name> [args]");
            options.command = .commands_run;
            options.subject = positional.items[2];
            if (positional.items.len > 3) {
                options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            }
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "marketplace")) {
            options.command = .commands_marketplace;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "install")) {
            if (positional.items.len < 3) return reportUsageError("commands install", "<name>", "commands install <name>");
            options.command = .commands_install;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "uninstall")) {
            if (positional.items.len < 3) return reportUsageError("commands uninstall", "<name>", "commands uninstall <name>");
            options.command = .commands_uninstall;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "update")) {
            if (positional.items.len < 3) return reportUsageError("commands update", "<name>", "commands update <name>");
            options.command = .commands_update;
            options.subject = positional.items[2];
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "skills")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode skills - Manage on-demand, user-invocable skill bundles.
                \\
                \\Subcommands:
                \\  list                 List installed skills with name + description.
                \\  show <name>          Print the skill's SKILL.md body.
                \\  run <name> [args]    Invoke a skill in the current session.
                \\
                \\Skills differ from commands: they are loaded lazily on user request,
                \\can include resource files, and are invoked by name (`/skill foo`).
                \\Bundled + installed skills live under .claude/skills/.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "list")) {
            options.command = .skills_list;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "show")) {
            if (positional.items.len < 3) return reportUsageError("skills show", "<name>", "skills show <name>");
            options.command = .skills_show;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "run")) {
            if (positional.items.len < 3) return reportUsageError("skills run", "<name>", "skills run <name> [args]");
            options.command = .skills_run;
            options.subject = positional.items[2];
            if (positional.items.len > 3) {
                options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            }
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "skill")) {
        if (positional.items.len < 2) return error.MissingSubcommand;
        options.subject = positional.items[1];
        if (positional.items.len > 2) {
            options.command = .skills_run;
            options.prompt = try parsePrompt(allocator, positional.items[2..], &options);
        } else {
            options.command = .skills_show;
        }
        return options;
    }
    if (std.mem.eql(u8, head, "trust")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode trust - Manage per-workspace / hook / marketplace trust decisions.
                \\
                \\Subcommands:
                \\  status [path]                 Current trust state for path (default: cwd).
                \\  allow <path>                  Grant durable trust to the workspace.
                \\  revoke <path>                 Revoke a prior trust grant.
                \\  hooks                         List trusted hook fingerprints.
                \\  hook-allow <path>             Trust a hook by workspace-relative path.
                \\  hook-revoke <path>            Revoke a prior hook trust grant.
                \\  marketplace                   Show marketplace allow/block state.
                \\  marketplace-allow <prefix>    Add an allowlist prefix for marketplace entries.
                \\  marketplace-block <prefix>    Add a blocklist prefix.
                \\  marketplace-unblock <prefix>  Remove a blocklist prefix.
                \\
                \\Trust decisions are stored under ~/.zcode/trust/.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "status")) {
            options.command = .trust_status;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "allow")) {
            options.command = .trust_allow;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "revoke")) {
            options.command = .trust_revoke;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "hooks")) {
            options.command = .trust_hooks;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "hook-allow")) {
            if (positional.items.len < 3) return reportUsageError("trust hook-allow", "<path>", "trust hook-allow <path>");
            options.command = .trust_hook_allow;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "hook-revoke")) {
            if (positional.items.len < 3) return reportUsageError("trust hook-revoke", "<path>", "trust hook-revoke <path>");
            options.command = .trust_hook_revoke;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "marketplace")) {
            options.command = .trust_marketplace;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "marketplace-allow")) {
            if (positional.items.len < 3) return reportUsageError("trust marketplace-allow", "<prefix>", "trust marketplace-allow <prefix>");
            options.command = .trust_marketplace_allow;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "marketplace-block")) {
            if (positional.items.len < 3) return reportUsageError("trust marketplace-block", "<prefix>", "trust marketplace-block <prefix>");
            options.command = .trust_marketplace_block;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "marketplace-unblock")) {
            options.command = .trust_marketplace_unblock;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "doctor")) {
        // cli-flags-28: bare `doctor` (no subcommand) is a general
        // installation health check -- config validity, provider
        // configuration, keychain status -- distinct from `doctor
        // enterprise`'s managed-policy-specific checks. Matches the
        // reference: "Check the health of your Claude Code installation."
        if (positional.items.len < 2) {
            options.command = .doctor_general;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "enterprise")) {
            options.command = .doctor_enterprise;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "prompt")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode prompt - Inspect prompt construction.
                \\
                \\Subcommands:
                \\  inspect [--json] [--summary] [--no-packets] [prompt]
                \\                      Render the next prompt packet with diagnostics.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "inspect")) {
            options.command = .prompt_inspect;
            var prompt_start: usize = 2;
            while (prompt_start < positional.items.len) : (prompt_start += 1) {
                const item = positional.items[prompt_start];
                if (std.mem.eql(u8, item, "--summary")) {
                    options.prompt_inspect_summary = true;
                    options.prompt_inspect_include_packets = false;
                    continue;
                }
                if (std.mem.eql(u8, item, "--no-packets")) {
                    options.prompt_inspect_include_packets = false;
                    continue;
                }
                if (std.mem.eql(u8, item, "--json")) {
                    options.json = true;
                    continue;
                }
                break;
            }
            options.prompt = if (prompt_start < positional.items.len)
                try parsePrompt(allocator, positional.items[prompt_start..], &options)
            else
                null;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "auth")) {
        if (positional.items.len >= 3 and
            std.mem.eql(u8, positional.items[1], "jwks") and
            std.mem.eql(u8, positional.items[2], "refresh"))
        {
            options.command = .auth_jwks_refresh;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "mcp")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode mcp - Manage Model Context Protocol servers.
                \\
                \\Inspect:
                \\  list                                   Registered servers.
                \\  tools [server]                         Tools exposed by [server] (or all).
                \\  resources [server]                     Resources exposed by [server].
                \\  templates [server]                     Resource templates.
                \\  prompts [server]                       Prompts.
                \\  notifications [server]                 Recent notifications.
                \\
                \\Invoke:
                \\  read <server> <uri>                    Fetch a resource by URI.
                \\  prompt <server> <name> [json-args]     Render a prompt.
                \\  complete <server> <ref> [json-args]    Completion request.
                \\
                \\Subscriptions & logging:
                \\  subscribe <server> <uri>               Subscribe to a resource.
                \\  unsubscribe <server> <uri>             Unsubscribe.
                \\  log-level <server> <level>             Set server log level.
                \\
                \\Registry:
                \\  add <name> <command...>                Register a stdio server.
                \\  remove <name>                          Unregister a server.
                \\  test <name>                            Handshake check.
                \\
                \\Project (.mcp.json) approval:
                \\  approve <name>                         Allow a pending project server.
                \\  reject <name>                          Refuse a project server.
                \\  reset-project-choices                  Forget every approve/reject choice.
                \\
                \\Auth (OAuth):
                \\  auth login <server>                    Start the browser OAuth flow.
                \\  auth status <server>                   Show stored token state.
                \\  auth logout <server>                   Delete stored tokens.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "list")) {
            options.command = .mcp_list;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "tools")) {
            options.command = .mcp_tools;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "resources")) {
            options.command = .mcp_resources;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "templates")) {
            options.command = .mcp_templates;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "read")) {
            if (positional.items.len < 3) return reportUsageError("mcp read", "<server>", "mcp read <server> <uri>");
            if (positional.items.len < 4) return reportUsageError("mcp read", "<uri>", "mcp read <server> <uri>");
            options.command = .mcp_read;
            options.subject = positional.items[2];
            options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "prompts")) {
            options.command = .mcp_prompts;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "prompt")) {
            if (positional.items.len < 3) return reportUsageError("mcp prompt", "<server>", "mcp prompt <server> <name> [json-args]");
            if (positional.items.len < 4) return reportUsageError("mcp prompt", "<name>", "mcp prompt <server> <name> [json-args]");
            options.command = .mcp_prompt;
            options.subject = positional.items[2];
            options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "complete")) {
            if (positional.items.len < 3) return reportUsageError("mcp complete", "<server>", "mcp complete <server> <ref> <arg> [value]");
            if (positional.items.len < 4) return reportUsageError("mcp complete", "<ref> <arg>", "mcp complete <server> <ref> <arg> [value]");
            options.command = .mcp_complete;
            options.subject = positional.items[2];
            options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "subscribe")) {
            if (positional.items.len < 3) return reportUsageError("mcp subscribe", "<server>", "mcp subscribe <server> <uri>");
            if (positional.items.len < 4) return reportUsageError("mcp subscribe", "<uri>", "mcp subscribe <server> <uri>");
            options.command = .mcp_subscribe;
            options.subject = positional.items[2];
            options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "unsubscribe")) {
            if (positional.items.len < 3) return reportUsageError("mcp unsubscribe", "<server>", "mcp unsubscribe <server> <uri>");
            if (positional.items.len < 4) return reportUsageError("mcp unsubscribe", "<uri>", "mcp unsubscribe <server> <uri>");
            options.command = .mcp_unsubscribe;
            options.subject = positional.items[2];
            options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "log-level")) {
            if (positional.items.len < 3) return reportUsageError("mcp log-level", "<server>", "mcp log-level <server> <level>");
            if (positional.items.len < 4) return reportUsageError("mcp log-level", "<level>", "mcp log-level <server> <level>");
            options.command = .mcp_log_level;
            options.subject = positional.items[2];
            options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "notifications")) {
            options.command = .mcp_notifications;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "add")) {
            if (positional.items.len < 3) return reportUsageError("mcp add", "<name>", "mcp add <name> <command...>");
            if (positional.items.len < 4) return reportUsageError("mcp add", "<command>", "mcp add <name> <command...>");
            options.command = .mcp_add;
            options.subject = positional.items[2];
            options.prompt = try parsePrompt(allocator, positional.items[3..], &options);
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "remove")) {
            if (positional.items.len < 3) return reportUsageError("mcp remove", "<name>", "mcp remove <name>");
            options.command = .mcp_remove;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "test")) {
            if (positional.items.len < 3) return reportUsageError("mcp test", "<name>", "mcp test <name>");
            options.command = .mcp_test;
            options.subject = positional.items[2];
            return options;
        }
        // mcp-ide-04: the operator's approve/reject decision for a project
        // `.mcp.json` server, and a way to take every such decision back.
        if (std.mem.eql(u8, positional.items[1], "approve")) {
            if (positional.items.len < 3) return reportUsageError("mcp approve", "<name>", "mcp approve <name>");
            options.command = .mcp_approve;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "reject")) {
            if (positional.items.len < 3) return reportUsageError("mcp reject", "<name>", "mcp reject <name>");
            options.command = .mcp_reject;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "reset-project-choices")) {
            options.command = .mcp_reset_project_choices;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "auth")) {
            if (positional.items.len < 3) return error.MissingSubcommand;
            if (std.mem.eql(u8, positional.items[2], "status")) {
                options.command = .mcp_auth_status;
                options.subject = if (positional.items.len > 3) positional.items[3] else null;
                return options;
            }
            if (std.mem.eql(u8, positional.items[2], "login")) {
                if (positional.items.len < 4) return reportUsageError("mcp auth login", "<server>", "mcp auth login <server> [token]");
                options.command = .mcp_auth_login;
                options.subject = positional.items[3];
                if (positional.items.len > 4) {
                    options.prompt = try parsePrompt(allocator, positional.items[4..], &options);
                }
                return options;
            }
            if (std.mem.eql(u8, positional.items[2], "logout")) {
                if (positional.items.len < 4) return reportUsageError("mcp auth logout", "<server>", "mcp auth logout <server>");
                options.command = .mcp_auth_logout;
                options.subject = positional.items[3];
                return options;
            }
            return error.UnknownSubcommand;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "policy")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode policy - Inspect / validate the active approval & tool policy.
                \\
                \\Subcommands:
                \\  show        Print the merged policy as key=value lines.
                \\  validate    Re-parse the policy file and report any errors. Useful
                \\              after editing ~/.zcode/policy/policy.toml.
                \\
                \\Policy drives the approval-mode (default|tiered-auto|manual|strict) gating,
                \\per-tool risk tiers, destructive-shell blocks, and network allow/deny.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "show")) {
            options.command = .policy_show;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "validate")) {
            options.command = .policy_validate;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "benchmark")) {
        if (positional.items.len < 2) return error.MissingSubcommand;
        if (std.mem.eql(u8, positional.items[1], "run")) {
            options.command = .benchmark_run;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "api")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode api - JSON-lines agent API surface (IDE + script integrations).
                \\
                \\Subcommands:
                \\  schema                     Print the JSON-Schema bundle covering every
                \\                             JSON-lines message the api can emit or accept.
                \\  serve                      Read JSON-lines requests from stdin and write
                \\                             replies to stdout. Used by the VS Code
                \\                             extension and any other IDE integration.
                \\
                \\The API uses the same sandbox/policy layer as the REPL. See
                \\docs/IDE_PROTOCOL.md for the wire format.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "schema")) {
            options.command = .api_schema;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "serve")) {
            options.command = .api_serve;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "review")) {
        options.command = .review;
        if (positional.items.len > 1) {
            options.prompt = try parsePrompt(allocator, positional.items[1..], &options);
        }
        return options;
    }
    if (std.mem.eql(u8, head, "update") or std.mem.eql(u8, head, "upgrade")) {
        options.command = .update;
        return options;
    }
    if (std.mem.eql(u8, head, "install")) {
        // cli-flags-30: `zcode install [target]`. zcode's self-updater has
        // no version-pinning support yet (see cmdUpdateWithConfig); the
        // dispatcher reports that plainly for a non-empty target rather
        // than silently ignoring it and updating to latest anyway.
        options.command = .update;
        options.install_requested = true;
        options.subject = if (positional.items.len > 1) positional.items[1] else null;
        return options;
    }
    if (std.mem.eql(u8, head, "respawn")) {
        // cli-flags-30: restart a background session (or, with --all,
        // every live `bg` session) so it runs under the currently
        // installed zcode binary. zcode's registry does not persist the
        // original launch argv, so this stops the target(s) and points at
        // `zcode attach`/a fresh `--bg` launch rather than silently
        // fabricating a re-invocation command.
        options.command = .respawn;
        options.subject = if (positional.items.len > 1) positional.items[1] else null;
        return options;
    }
    if (std.mem.eql(u8, head, "project")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode project - Manage zcode project state.
                \\
                \\Subcommands:
                \\  purge [path] [--dry-run] [--yes]   Delete all zcode state for a project
                \\                                     (transcripts, task history, config
                \\                                     entry). Prompts for confirmation
                \\                                     unless --yes (or -y) is given.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "purge")) {
            options.command = .project_purge;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "audit")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode audit - Inspect and verify the tamper-evident audit log.
                \\
                \\Subcommands:
                \\  verify [path] [--key <file>]
                \\                  Check the HMAC chain of every retained day in ~/.zcode/logs
                \\                  (or of the audit-NNNNN.jsonl file or directory given), the
                \\                  links between days and the sealed head. Read-only. The key
                \\                  is hmac.key next to the log unless --key names another.
                \\                  Exit 0 intact; 1 an entry, the chain or the head was
                \\                  altered; 2 could not verify (no log, no key, bad path);
                \\                  3 verified, but part of it predates anchoring (zcode
                \\                  0.12.117 or earlier); 4 entries, days or the head are
                \\                  missing (cut, deleted, or the chain was reset).
                \\
                \\Examples:
                \\  zcode audit verify
                \\  zcode audit verify ~/.zcode/logs/audit-20566.jsonl
                \\  zcode audit verify /evidence/host1/logs --key /evidence/host1/hmac.key
                \\
                \\See `docs/security/AUDIT_LOG.md` for the chain model.
                \\
            );
            options.command = .help;
            return options;
        }
        if (std.mem.eql(u8, positional.items[1], "verify")) {
            options.command = .audit_verify;
            options.subject = if (positional.items.len > 2) positional.items[2] else null;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "config")) {
        if (positional.items.len < 2) {
            // `zcode config` with no subcommand prints a local help
            // block listing the group's commands, matching how git
            // handles bare `git remote`. Exit code 0 because this is
            // discovery, not an error.
            try std_io.stdoutWriter().writeAll(
                \\zcode config - Inspect resolved zcode configuration.
                \\
                \\Subcommands:
                \\  show    Print the resolved config as TOML. Secrets are redacted.
                \\          Useful for debugging "why isn't my setting taking effect?".
                \\  path    List every file zcode reads (user config, policy, sessions,
                \\          logs, MCP registry, keybindings, managed config).
                \\  schema  Emit a JSON Schema of every accepted config.toml key
                \\          (type + enum hints) for editor integration.
                \\
                \\Examples:
                \\  zcode config show | less
                \\  zcode config path
                \\  zcode config schema > zcode-config.schema.json
                \\
                \\See `zcode --help` for global flags and exit codes.
                \\
            );
            options.command = .help;
            return options;
        }
        const sub = positional.items[1];
        if (std.mem.eql(u8, sub, "show")) {
            options.command = .config_show;
            return options;
        }
        if (std.mem.eql(u8, sub, "path")) {
            options.command = .config_path;
            return options;
        }
        if (std.mem.eql(u8, sub, "schema")) {
            options.command = .config_schema;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "keychain")) {
        if (positional.items.len < 2) {
            try std_io.stdoutWriter().writeAll(
                \\zcode keychain - Provision provider API keys in the OS keychain
                \\(or zcode's file store when none is usable; see `zcode doctor enterprise`).
                \\
                \\Subcommands:
                \\  set <provider> <secret>   Store a secret for <provider>. Overwrites.
                \\  get <provider>            Print the stored secret to stdout. Avoid in
                \\                            shared terminals; pipe to another tool only.
                \\  delete <provider>         Remove the stored secret. No-op if absent.
                \\  list                      List provisioned providers (no secrets).
                \\
                \\Providers: openai, openai-compatible, anthropic, gemini, deepseek,
                \\groq, openrouter, azure.
                \\
                \\Examples:
                \\  zcode keychain set anthropic sk-ant-...
                \\  zcode keychain list
                \\  zcode keychain delete anthropic
                \\
                \\Resolution order at runtime: env var (e.g. ANTHROPIC_API_KEY) >
                \\keychain entry > plaintext config. Move keys out of plaintext
                \\config to silence the startup warning.
                \\
            );
            options.command = .help;
            return options;
        }
        const sub = positional.items[1];
        if (std.mem.eql(u8, sub, "set")) {
            if (positional.items.len < 3) return reportUsageError("keychain set", "<provider>", "keychain set <provider> <secret>");
            if (positional.items.len < 4) return reportUsageError("keychain set", "<secret>", "keychain set <provider> <secret>");
            // Reject stray extra args rather than silently joining them
            // with spaces. `keychain set openai sk-abc def` would
            // otherwise store the mangled secret "sk-abc def" under
            // the label "Stored secret" and the next provider call
            // would fail auth. Single-arg secret only - operators
            // should quote keys that contain whitespace.
            if (positional.items.len > 4) {
                const stderr = std_io.stderrWriter();
                stderr.writeAll(
                    "error: keychain set: too many arguments. Quote the secret if it contains spaces.\n" ++
                        "  Usage: zcode keychain set <provider> <secret>\n",
                ) catch {};
                return error.UsageErrorReported;
            }
            options.command = .keychain_set;
            options.subject = positional.items[2];
            options.prompt = positional.items[3];
            return options;
        }
        if (std.mem.eql(u8, sub, "get")) {
            if (positional.items.len < 3) return reportUsageError("keychain get", "<provider>", "keychain get <provider>");
            options.command = .keychain_get;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, sub, "delete") or std.mem.eql(u8, sub, "rm")) {
            if (positional.items.len < 3) return reportUsageError("keychain delete", "<provider>", "keychain delete <provider>");
            options.command = .keychain_delete;
            options.subject = positional.items[2];
            return options;
        }
        if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) {
            options.command = .keychain_list;
            return options;
        }
        return error.UnknownSubcommand;
    }
    if (std.mem.eql(u8, head, "help")) {
        options.command = .help;
        return options;
    }

    // sdk-headless-01: `--print "<prompt>"` with a bare positional that is
    // not a recognized subcommand routes into the existing one-shot `run`
    // execution. The output-format dispatcher (sdk-headless-02) keys off
    // options.output_format when present; until that lands, --print always
    // resolves to .run and the stored output_format is carried through.
    if (options.print) {
        options.command = .run;
        options.prompt = try parsePrompt(allocator, positional.items, &options);
        return options;
    }

    return error.UnknownCommand;
}

/// headless-sdk-02: true when `s` is a canonical 36-char dashed UUID (8-4-4-4-12
/// hex groups). Deliberately permissive about version/variant nibbles -- the
/// reference's own `--session-id` validation is "must be a valid UUID", not a
/// v4-only check, and zcode may itself be handed a v1/v4/etc. session id from
/// a resumed reference session.
fn isValidUuid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, idx| {
        if (idx == 8 or idx == 13 or idx == 18 or idx == 23) {
            if (c != '-') return false;
        } else if (!std.ascii.isHex(c)) {
            return false;
        }
    }
    return true;
}

/// The subcommand words `parse` resolves from the first positional.
///
/// Needed only by `worktreeNameArg`: `--worktree` takes an OPTIONAL value, so
/// deciding whether `argv[i+1]` is the worktree name or the start of the
/// command means knowing which words are commands. Keep this list in step
/// with the `head` comparisons at the end of `parse` -- a command missing
/// from here is merely eaten by a `--worktree` that precedes it, never
/// mis-run.
const subcommand_heads = [_][]const u8{
    "run",      "version",     "exec",     "completion", "models",
    "provider", "providers",   "login",    "session",    "agents",
    "daemon",   "kairos",      "ps",       "kill",       "stop",
    "rm",       "attach",      "logs",     "import",     "hooks",
    "config",   "marketplace", "plugins",  "plugin",     "commands",
    "skills",   "skill",       "trust",    "doctor",     "prompt",
    "auth",     "mcp",         "policy",   "benchmark",  "api",
    "review",   "update",      "upgrade",  "install",    "respawn",
    "project",  "audit",       "keychain", "help",
};

/// The value of a space-separated `--worktree <name>`, or null when the flag
/// was given bare (so the name is auto-generated).
///
/// The documented name is OPTIONAL ("If you omit the name, Claude generates
/// one"), and `zcode "<prompt>"` takes its prompt positionally, so this flag
/// and the prompt compete for the same token. A following token is taken as
/// the name only when it is plainly one:
///
///   * present and not empty;
///   * not an option and not the `--` end-of-options marker (both start `-`,
///     which `nameIsSafe` already refuses);
///   * not a subcommand word, or `--worktree run "x"` would lose the
///     subcommand to the optional value;
///   * and actually usable as a worktree name --
///     `worktree_launch.nameIsSafe`, the same predicate the creation path
///     enforces as its floor.
///
/// That last clause is what keeps `zcode --worktree "fix the login bug"`
/// working: the token has spaces, so it can be neither a git ref nor a
/// directory below the worktree root, and it stays a positional and becomes
/// the prompt. Leaving the flag bare is the documented default, so a token
/// that is not a name is never an error here -- only the explicit
/// `--worktree=<name>` spelling, which claims to BE the name, errors.
fn worktreeNameArg(argv: []const []const u8, next: usize) ?[]const u8 {
    if (next >= argv.len) return null;
    const raw = argv[next];
    if (!worktree_launch.nameIsSafe(raw)) return null;
    for (subcommand_heads) |head| {
        if (std.mem.eql(u8, raw, head)) return null;
    }
    return raw;
}

/// `--worktree=<name>` was given a value that cannot name a worktree. Says
/// which rule it broke in the same targeted-line style the rest of the
/// parser uses, then signals "already reported" so main.zig exits 2 without
/// its generic fallback.
fn reportWorktreeNameError(raw: []const u8) error{UsageErrorReported} {
    // Control bytes are already out (`rejectControlChars` ran first); the
    // only thing left to bound is length, so an over-long value does not
    // paste itself across the terminal.
    const shown = raw[0..@min(raw.len, 60)];
    std_io.stderrWriter().print(
        "error: --worktree: '{s}' cannot be used as a worktree name.\n" ++
            "  - The worktree is created at <repo>/.claude/worktrees/<name>, so the name must be a relative path below it.\n" ++
            "  - No leading '-', no absolute path, no '.'/'..' component, no whitespace, at most {d} bytes. '/' is allowed between components (feature/login).\n" ++
            "  - Omit the name to have one generated, or put a prompt after `--`.\n",
        .{ shown, worktree_launch.worktree_name_max },
    ) catch {};
    return error.UsageErrorReported;
}

fn parseFlagValue(argv: []const []const u8, index: *usize, arg: []const u8, flag_name: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq_idx| {
        const val = arg[eq_idx + 1 ..];
        if (val.len == 0) {
            std.log.warn("flag {s} has empty value", .{flag_name});
            return error.MissingFlagValue;
        }
        return val;
    }

    if (index.* + 1 >= argv.len) return error.MissingFlagValue;
    index.* += 1;
    const value = argv[index.*];
    if (std.mem.startsWith(u8, value, "--")) {
        std.log.warn("flag {s} missing value (got another flag)", .{flag_name});
        return error.MissingFlagValue;
    }
    return value;
}

/// Reject a flag value that contains C0 control bytes or DEL. These
/// never belong in identifier-style flag values (`--model`,
/// `--provider`, `--sandbox`, `--approval-mode`, `--cwd`, ...) and a
/// value with an embedded newline / ANSI escape corrupts log output
/// and can smuggle secondary lines into tsv/jsonl sinks. Applied
/// only to identifier-style flags; prose flags like
/// `--append-system-prompt` legitimately contain newlines and are
/// handled by their own length cap (pass 49).
fn rejectControlChars(flag_name: []const u8, value: []const u8) !void {
    for (value, 0..) |c, idx| {
        if (c < 0x20 or c == 0x7f) {
            std_io.stderrWriter().print(
                "error: {s}: value contains a control character (byte 0x{x:0>2} at offset {d}).\n  - Remove newlines, ANSI escapes, and other control bytes from flag values.\n",
                .{ flag_name, c, idx },
            ) catch {};
            return error.FlagValueTooLarge;
        }
    }
}

fn parsePrompt(allocator: std.mem.Allocator, prompt_parts: []const []const u8, options: *CliOptions) ![]const u8 {
    if (prompt_parts.len == 0) return error.MissingPrompt;
    if (prompt_parts.len == 1) return prompt_parts[0];

    const owned = try std.mem.join(allocator, " ", prompt_parts);
    options._owned_prompt = owned;
    return owned;
}

/// Emit a targeted "error: <cmd>: missing <arg>. Usage: <usage>" line to
/// stderr and signal that a human-readable usage error has already been
/// reported. The top-level main.zig catches this error and exits 2
/// without printing its generic "missing subcommand" fallback, so the
/// user sees only the specific, actionable message. Used by per-
/// subcommand required-positional-arg checks that would otherwise
/// surface as `error.MissingToolArg` / `error.MissingMcpServer` stack
/// traces deep inside the command dispatcher.
fn reportUsageError(cmd: []const u8, missing: []const u8, usage: []const u8) error{UsageErrorReported} {
    const stderr = std_io.stderrWriter();
    stderr.print("error: {s}: missing {s}\n  Usage: zcode {s}\n", .{ cmd, missing, usage }) catch {};
    return error.UsageErrorReported;
}

/// Printed by `zcode agents` with no subcommand. Extracted to a named
/// constant (rather than inlined at the call site) so the identity-leak
/// test below can assert on its content directly, without capturing
/// stdout.
const AGENTS_NO_SUBCOMMAND_HELP =
    \\zcode agents - Inspect declared sub-agents.
    \\
    \\Subcommands:
    \\  list          List agent definitions in this workspace.
    \\  show <name>   Print the agent frontmatter, tools, and system prompt.
    \\
    \\Agents are defined under .zcode/agents/*.md with YAML frontmatter.
    \\
    \\NOTE: some other agentic CLIs use `agents` for BACKGROUND
    \\sessions instead (see `zcode ps`/`zcode attach`/`zcode stop`).
    \\Run `zcode agents --bg` or `zcode agents ps` for that listing.
    \\
;

/// The `--approval-mode` / `--permission-mode` value list `--help` prints,
/// indented to the usage block's description column.
///
/// It names the built-in default by interpolating
/// `config.default_approval_mode` rather than spelling it out, because the
/// two had already drifted: the built-in default flipped to `default` and
/// this line still read "tiered-auto (default)", so the binary's own help
/// contradicted both its behaviour and `docs/reference/cli.md`. The test
/// "bench-r14: --help names the built-in approval mode as the default" pins
/// the interpolation, so the next flip updates the help text for free.
const approval_mode_help =
    "                                  " ++ config_mod.default_approval_mode ++ " (the default) | tiered-auto | manual | strict |\n" ++
    "                                  acceptEdits | plan | bypassPermissions | dontAsk |\n" ++
    "                                  auto (approximated: no cloud classifier)\n";

/// Provenance: on 2026-12-24 the help text of 22 flags that zcode carries for
/// Claude Code compatibility was replaced with original wording:
/// --allow-dangerously-skip-permissions, --add-dir, --tools, --mcp-config,
/// --strict-mcp-config, --plugin-dir, --exclude-dynamic-system-prompt-sections,
/// --init-only, --init, --maintenance, --debug, --debug-file,
/// --disable-slash-commands, --no-session-persistence, --betas,
/// --fallback-model, --brief, --settings, --setting-sources,
/// --permission-prompt-tool, --forward-subagent-text and --prompt-suggestions. Those lines had no port
/// marker but were full descriptions that may have followed the reference
/// CLI's help; flag names, value syntax and the short labels are unchanged.
/// See PROVENANCE.md. `docs/reference/cli.md` carries the same lines;
/// `docs/man/zcode.1` is regenerated separately.
pub fn printUsage(writer: anytype) !void {
    try writer.writeAll(
        \\zcode - Enterprise coding agent CLI
        \\
        \\Getting started (60 seconds):
        \\  1. Provision a provider key:  zcode keychain set anthropic <your-key>
        \\  2. Try a one-shot prompt:     zcode run "list Zig files in src/"
        \\  3. Start an interactive session: zcode
        \\  4. Machine-readable output:   zcode exec --json "<prompt>" | jq .
        \\  5. Install shell completion:  zcode completion zsh > ~/.zfunc/_zcode
        \\
        \\Per-command help: run a command group with no arguments, e.g.
        \\`zcode config`, `zcode keychain`, `zcode mcp`, `zcode trust`.
        \\
        \\Usage:
        \\  zcode                            Start interactive session
        \\  zcode --continue                 Resume most recent session
        \\  zcode -c "prompt"                Resume latest session with initial prompt
        \\  zcode --resume <id>              Resume session by ID
        \\  zcode version                    Print version
        \\  zcode run "<prompt>"             Run one-shot prompt
        \\  zcode exec --json "<prompt>"     Run one-shot and emit JSON
        \\  zcode keychain set|get|delete|list [provider] [secret]
        \\  zcode completion bash|zsh|fish
        \\  zcode config show|path|schema
        \\  zcode models list|test [model]
        \\  zcode agents list|show [name]
        \\  zcode hooks list
        \\  zcode marketplace sources|add|remove|refresh [name] [url] [sha256]
        \\  zcode plugins list|show|marketplace [name]
        \\  zcode plugins install|uninstall|update <name>
        \\  zcode commands list|show|run|marketplace [name]
        \\  zcode commands install|uninstall|update <name>
        \\  zcode skills list|show|run [name]
        \\  zcode skill <name> [args]
        \\  zcode trust status|allow|revoke [path]
        \\  zcode trust hooks|hook-allow|hook-revoke [path]
        \\  zcode trust marketplace|marketplace-allow|marketplace-block|marketplace-unblock [prefix]
        \\  zcode doctor enterprise [--json]
        \\  zcode prompt inspect [--json] [--summary] [--no-packets] [prompt]
        \\  zcode auth jwks refresh
        \\  zcode providers login|logout|status [provider]
        \\  zcode session list|resume|compact [session_id]
        \\  zcode session export|checkpoint|checkpoints|restore|share|import|undo|fork [session_id|bundle]
        \\  zcode daemon start|status|stop
        \\  zcode daemon handoff <session_id> [label]
        \\  zcode mcp list|tools|resources|prompts|add|remove|test [server]
        \\  zcode mcp read <server> <uri>
        \\  zcode mcp prompt <server> <name> [json-args]
        \\  zcode mcp auth login|status|logout [server]
        \\  zcode policy show|validate
        \\  zcode audit verify [path]        Verify the tamper-evident audit log chain
        \\  zcode api schema|serve
        \\  zcode review [working|commit <sha>|branch <base>]
        \\  zcode update | upgrade           Check for updates and self-update
        \\  zcode install [target]           stable | latest | an exact version (pinned installs not yet supported)
        \\  zcode doctor [enterprise]        General installation health check, or managed-policy checks
        \\  zcode ps                         List background (--bg) sessions
        \\  zcode kill|stop <id|pid>         Stop a background session (conversation kept; `attach` reopens it)
        \\  zcode rm <id|pid>                Delete a background session's registry entry
        \\  zcode attach <id|pid>            Reopen a background session's conversation interactively
        \\  zcode logs <id|pid>              Dump a background session's captured output
        \\  zcode respawn [id] [--all]       Stop background session(s) so they can be restarted on this version
        \\  zcode project purge [path] [--dry-run] [--yes]  Delete a project's .zcode/ workspace state
        \\  zcode benchmark run
        \\Flags:
        \\  -m, --model <id>
        \\  -p, --provider <name>
        \\  -n, --name <name>               Name this session (shown in zcode ps and session list)
        \\      --agent <name>
        \\      --agents <json>             Inline custom agent definitions for this process only (not persisted)
        \\      --profile <name>
        \\      --approval-mode, --permission-mode <mode>
        \\
    ++ approval_mode_help ++
        \\      --dangerously-skip-permissions   Alias for -y/--yolo (a spelling also used by other agentic CLIs)
        \\      --allow-dangerously-skip-permissions  Make bypassing permission checks available without turning it on
        \\      --sandbox <profile>         read-only | workspace-write | no-network | danger-full-access
        \\      --cwd <path>
        \\  -w, --worktree [name]           Create (or reuse) an isolated worktree for this session
        \\                                  (a WorktreeCreate hook replaces the default git logic)
        \\      --tmux[=classic]            Spawn a detached tmux session rooted at the worktree (needs --worktree)
        \\      --add-dir <dir>             Give tools access to one more directory (repeatable)
        \\      --allowedTools, --allowed-tools <tools...>      Pre-approve these tool calls (no prompt); does NOT narrow the tool set
        \\      --disallowedTools, --disallowed-tools <tools...>  Comma/repeatable deny-list of tool names
        \\      --tools <tools...>          Limit tools to the ones listed; "" means none, "default" means all
        \\      --restricted                Restricted mode for evaluation harnesses: removes WebFetch and the built-in tools that run commands or code (name one in --tools to keep it)
        \\                                  Also a lockdown: loads only managed settings and --settings, refuses bypassPermissions, and loads no workspace hooks, .mcp.json, plugins, commands, subagents or skills
        \\      --mcp-config <json-or-path> MCP servers to start, as a JSON file path or inline JSON (repeatable)
        \\      --strict-mcp-config         Use only the --mcp-config servers; managed MCP config and policy still apply
        \\      --plugin-dir <path>         Add a plugin directory for this session only (repeatable)
        \\      --plugin-url <url>          Not supported: zcode refuses to start (use --plugin-dir)
        \\      --session-id <uuid>         Pin the session identifier for this run
        \\      --system-prompt <text>      Full replacement for the default system prompt
        \\      --system-prompt-file <path> Read --system-prompt from a file
        \\      --safe-mode                 Disable CLAUDE.md/skills/plugins/hooks/MCP/commands/output-styles for this run
        \\      --exclude-dynamic-system-prompt-sections
        \\                                  Send per-user context (auto-memory location, cwd, platform, date) in the first user message instead of the system prompt, so one prompt cache can serve many users and machines
        \\      --init-only                 Run the Setup and SessionStart hooks, then exit; no conversation starts
        \\      --init                      Before the session, run Setup hooks whose matcher is "init" (--print only)
        \\      --maintenance               Before the session, run Setup hooks whose matcher is "maintenance" (--print only)
        \\  -d, --debug[=filter]            Turn on debug logging; a filter limits it to some categories
        \\      --debug-file <path>         Send debug logs to this file, not stderr (turns on --debug)
        \\      --disable-slash-commands    Turn off skills and custom slash commands for this run
        \\      --no-session-persistence    Keep this session off disk (--print only)
        \\      --betas <betas...>          Anthropic beta header values to send with each request (repeatable)
        \\      --chrome | --no-chrome      Override the Chrome bridge for this process only
        \\      --fallback-model <model[,model...]>  Model(s) to switch to when the main one is overloaded (--print only)
        \\      --effort <level>            low | medium | high | xhigh | max | ultracode
        \\      --autocompact <auto|N[k]>   Auto-compact window size (auto, or 100k-1M tokens)
        \\      --ax-screen-reader          Alias for --accessible
        \\      --await-initialize          Block on an `initialize` control_request first (--input-format stream-json only)
        \\      --permission-prompts <host|none>  Who answers permission prompts under --print (default host)
        \\      --brief                     Turn on the SendUserMessage tool, so the agent can message you directly
        \\      --settings <file-or-json>   Extra settings, as a JSON file path or inline JSON (the flag settings source)
        \\      --setting-sources <list>    Which config layers to load, comma-separated from user, project and local
        \\      --scope <user|project|local>     Target scope for a settings-writing subcommand
        \\      --output-style <name>       Output style/persona to render responses with
        \\      --permission-prompt-tool <name>  MCP tool that decides permission prompts when nobody is there to ask
        \\  -j, --json                      Emit a single JSON object on stdout (machine-readable mode)
        \\      --print                     Run one prompt non-interactively and exit (headless).
        \\                                  No short alias: -p stays bound to --provider in zcode,
        \\                                  a deliberate divergence from other agentic CLIs' -p, --print.
        \\      --output-format <fmt>       text | json | stream-json (headless; honored with --print/run/exec)
        \\      --input-format <fmt>        text | stream-json (headless; honored with --print/run/exec)
        \\      --max-turns <n>             Cap tool-call rounds (headless); exceeding emits error_max_turns
        \\      --max-budget-usd <x>        Cap estimated spend in USD (headless)
        \\      --json-schema <schema|@file>  Constrain output to a JSON schema (headless)
        \\      --fork-session              Fork the resumed session before running (headless)
        \\      --thinking | --max-thinking-tokens <n>  Set reserved reasoning-token budget (headless)
        \\      --include-partial-messages  Emit per-chunk stream_event messages (stream-json; headless)
        \\      --include-hook-events       Emit hook-lifecycle system events (stream-json; headless)
        \\      --replay-user-messages      Re-emit accepted user messages on stdout (stream-json; headless)
        \\      --forward-subagent-text     Also stream subagent text and thinking, as assistant/user messages carrying parent_tool_use_id (needs --print and --output-format=stream-json)
        \\      --prompt-suggestions [value]  Predict the user's next prompt; in print/SDK mode a prompt_suggestion message follows each turn
        \\  -V, --version                   Print version and exit
        \\      --no-color                  Disable ANSI colors (also honors the NO_COLOR env var)
        \\      --no-fullscreen
        \\      --no-spinner
        \\      --no-thinking-summary
        \\      --no-stream                 Collect each provider reply in one request instead of streaming it. For a provider or proxy that cannot do server-sent events; costs the per-token output and the salvageable partial on a dropped connection, and spends provider_timeout_ms waiting for the first byte, which on this path is the whole generation
        \\      --preprocessor | --no-preprocessor
        \\      --preprocessor-provider <name>
        \\      --preprocessor-model <id|provider/id>
        \\      --preprocessor-base-url <url>
        \\      --preprocessor-api-key <key>
        \\      --preprocessor-max-output-tokens <n>
        \\      --prompt-label <text>
        \\      --transcript-max-lines <n>
        \\      --append-system-prompt <text>         Inline text appended to system prompt for this run
        \\      --append-system-prompt-file <path>    Read append-system-prompt from a file
        \\      --append-subagent-system-prompt <text>       Text appended to every subagent's system prompt
        \\      --append-subagent-system-prompt-file <path>  Read append-subagent-system-prompt from a file
        \\      --strict
        \\      --approve-high
        \\  -y, --yolo                      Auto-approve high-risk tool calls (use with care)
        \\  -v, --verbose                   Log extra diagnostic info to stderr.
        \\                                  Some other agentic CLIs bind -v to --version; zcode keeps -V for
        \\                                  --version and reserves -v for --verbose, EXCEPT a lone `zcode -v`
        \\                                  (no other args) still prints the version, for compatibility with
        \\                                  scripts written against those CLIs' `-v`-prints-version shape.
        \\  -q, --quiet                     Suppress non-essential output (spinner, thinking summary)
        \\      --log-level <level>         debug | info | warn (default) | error
        \\      --log-format <text|json>    Log format on stderr (json is aggregator-friendly)
        \\      --accessible                Screen-reader friendly: no color, no spinner, no fullscreen, no reasoning-summary animation
        \\      --list-env                  Print every environment variable zcode reads, with current value (secrets redacted)
        \\  -c, --continue                  Resume most recent session
        \\  -r, --resume <id>               Resume specific session by ID
        \\
        \\Exit codes:
        \\  0    Success.
        \\  1    Runtime error (provider failure, tool error, non-config problem).
        \\  2    Invalid configuration, flags, or arguments; strict-mode violation.
        \\  130  Interrupted by user (SIGINT / Ctrl+C).
        \\
    );
}

const testing = std.testing;

test "bench-r1 headless-contract: piped stdin joins the prompt, in reading order" {
    // "Non-interactive mode reads stdin, so you can pipe data in and redirect
    // the response out", worked example `cat build-error.txt | claude -p
    // 'explain this build error'`. zcode dropped the piped bytes entirely, so
    // the model was asked to explain an error it had never been shown -- a
    // confidently wrong answer rather than an error message.
    const alloc = testing.allocator;

    const both = try joinPromptAndStdin(alloc, "explain this build error", "ERROR marker-B82C\n");
    defer alloc.free(both);
    // The instruction reads first, the data it refers to second.
    try testing.expectEqualStrings("explain this build error\n\nERROR marker-B82C", both);

    // Piped text with no positional prompt IS the prompt.
    const piped_only = try joinPromptAndStdin(alloc, null, "just this\n");
    defer alloc.free(piped_only);
    try testing.expectEqualStrings("just this", piped_only);

    // Nothing piped leaves the prompt untouched.
    const prompt_only = try joinPromptAndStdin(alloc, "do the thing", "   \n\t");
    defer alloc.free(prompt_only);
    try testing.expectEqualStrings("do the thing", prompt_only);

    const neither = try joinPromptAndStdin(alloc, null, "");
    defer alloc.free(neither);
    try testing.expectEqualStrings("", neither);
}

test "bench-r1 headless-contract: stdin is only consumed when it is safe to" {
    // A TTY has nothing piped and a blocking read would hang the run;
    // `--input-format stream-json` owns stdin as its control stream, so
    // eating a line here would swallow the first message; and the
    // interactive REPL reads stdin as the user typing.
    var headless = CliOptions{ .print = true, .command = .run };
    try testing.expect(wantsPipedStdin(&headless, false));
    try testing.expect(!wantsPipedStdin(&headless, true)); // a terminal

    var streamed = CliOptions{ .print = true, .command = .run, .input_format = "stream-json" };
    try testing.expect(!wantsPipedStdin(&streamed, false));
    // Case and padding do not let it through either.
    streamed.input_format = " Stream-Json ";
    try testing.expect(!wantsPipedStdin(&streamed, false));

    var repl = CliOptions{ .command = .repl };
    try testing.expect(!wantsPipedStdin(&repl, false));

    // The `run`/`exec` one-shots are documented print-equivalent entry points.
    var exec = CliOptions{ .command = .exec };
    try testing.expect(wantsPipedStdin(&exec, false));
}

/// libc `pipe(2)`. 0.17's std has no wrapper, and the readiness predicate has
/// to be tested against a real pipe -- the whole bug it fixes is that a pipe's
/// descriptor looks identical to a pipe with data in it.
extern "c" fn pipe(fds: *[2]c_int) c_int;

test "bench-r8: an open pipe with no writer activity is not ready, so the merge cannot block on it" {
    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), pipe(&fds));
    const read_end = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_end = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer read_end.close(rt.io);

    // The reproduced hang: an inherited pipe whose writer end is still open
    // and silent. A read of this blocks forever, which is why the gate cannot
    // be "stdin is not a terminal".
    try testing.expect(!stdinHasInput(read_end, 10));

    // A writer that actually wrote: ready, so the documented
    // `cat build-error.txt | zcode -p '...'` case still merges.
    try write_end.writeStreamingAll(rt.io, "ERROR in module alpha\n");
    try testing.expect(stdinHasInput(read_end, 10));

    // Drain it, then close the writer: EOF is immediately readable, so an
    // exhausted pipe is "ready" and the read loop ends on the 0-byte read
    // rather than being skipped as unready.
    var buf: [64]u8 = undefined;
    _ = try read_end.readStreaming(rt.io, &.{&buf});
    write_end.close(rt.io);
    try testing.expect(stdinHasInput(read_end, 10));
}

/// A real producer on the other end of a real pipe, because the two defects
/// these tests pin are both about WHEN bytes arrive, and nothing short of a
/// second process produces a late byte. `sh -c` keeps the shape of the
/// documented pipelines (`npm test 2>&1 | zcode -p ...`) without depending on
/// a toolchain being installed.
fn spawnSlowProducer(script: []const u8) !std.process.Child {
    return std.process.spawn(rt.io, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

test "bench-r8-r2: a producer slower than the old 250ms grace keeps its piped input" {
    // The regression: the first-byte wait was a flat 250ms, so EVERY pipeline
    // with a network round trip or a block-buffered producer -- `gh pr diff |
    // zcode -p ...`, `npm test 2>&1 | zcode -p 'fix these'`, this project's
    // own ~65s `zig build test 2>&1 | zcode -p 'fix'` -- had its stdin
    // silently dropped and the model answered about input it never saw.
    var child = try spawnSlowProducer("sleep 1; printf 'ERROR piped-after-a-second\\n'");
    defer _ = child.wait(rt.io) catch {};
    const out = child.stdout.?;

    // Half the sleep: the bytes genuinely are not there yet, so this is not a
    // test that would pass on a pipe that was ready all along.
    try testing.expect(!stdinHasInput(out, 500));

    var drained = try drainPipedStdin(testing.allocator, out, .uniform(.{ .ms = 10_000 }), null);
    defer drained.deinit(testing.allocator);
    try testing.expectEqual(PipedStdin.End.eof, drained.end);
    try testing.expectEqualStrings("ERROR piped-after-a-second\n", drained.bytes);
}

test "bench-r8-r2: a producer that pauses mid-stream is not truncated at the old 2s idle bound" {
    // The regression: the per-chunk gate was 2s, so a producer that paused
    // between writes -- a build between targets, a test suite between files, a
    // paginated API walk -- had its tail dropped, with no diagnostic, and the
    // PREFIX folded into the prompt as if it were the whole input.
    var child = try spawnSlowProducer("printf 'first half\\n'; sleep 3; printf 'second half\\n'");
    defer _ = child.wait(rt.io) catch {};

    var drained = try drainPipedStdin(testing.allocator, child.stdout.?, .uniform(.{ .ms = 30_000 }), null);
    defer drained.deinit(testing.allocator);
    try testing.expectEqual(PipedStdin.End.eof, drained.end);
    try testing.expectEqualStrings("first half\nsecond half\n", drained.bytes);
}

test "bench-r8-r2: abandoning a mid-stream pause is reported, not silently folded in" {
    // When the budget really does run out mid-stream the prefix is still sent
    // -- but `went_idle` says so, and the caller prints it. A silently partial
    // prompt is worse than either a wedge or a loud truncation: only the
    // person who piped the log in can tell that half of it is missing.
    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), pipe(&fds));
    const read_end = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_end = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer read_end.close(rt.io);
    // Still open at the end of the test: a writer holding its end open and
    // saying nothing is the only case the bound exists for.
    defer write_end.close(rt.io);

    try write_end.writeStreamingAll(rt.io, "first half\n");

    var drained = try drainPipedStdin(testing.allocator, read_end, .uniform(.{ .ms = 0 }), null);
    defer drained.deinit(testing.allocator);
    try testing.expectEqual(PipedStdin.End.went_idle, drained.end);
    try testing.expectEqualStrings("first half\n", drained.bytes);
}

test "bench-r8-r2: an idle pipe is abandoned, and the wait lasts as long as the budget says" {
    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), pipe(&fds));
    const read_end = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_end = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer read_end.close(rt.io);
    defer write_end.close(rt.io);

    // `ZCODE_STDIN_WAIT_MS=0`: the harness that hands its child an idle pipe
    // and wants the run to start anyway, without redirecting /dev/null.
    try testing.expectEqual(StdinReadiness.gave_up, awaitStdinReadable(read_end, .{ .ms = 0 }, false));

    // And the bound is honoured rather than clipped to the quiet window: a
    // 2.5s budget waits ~2.5s, where the defect waited 250ms and gave up.
    const started = clock.nowMillis();
    try testing.expectEqual(StdinReadiness.gave_up, awaitStdinReadable(read_end, .{ .ms = 2500 }, false));
    const waited = clock.nowMillis() - started;
    try testing.expect(waited >= 2000);
}

test "bench-r8-r2: the stdin wait budget comes from the env, and a typo cannot cost the input" {
    // Unset / blank / unparseable all fall back to the default FOR THE ROLE,
    // which is the only part of the plan the role changes.
    for ([_]StdinRole{ .extra_context, .sole_prompt }) |role| {
        const fallback = StdinWaitPlan.defaultFor(role);
        try testing.expectEqual(fallback, parseStdinWaitPlan(null, role));
        try testing.expectEqual(fallback, parseStdinWaitPlan("", role));
        try testing.expectEqual(fallback, parseStdinWaitPlan("  ", role));
        // Not 0: "ZCODE_STDIN_WAIT_MS=soon" must not mean "drop what is piped".
        try testing.expectEqual(fallback, parseStdinWaitPlan("soon", role));
        // An explicit value owns BOTH phases and BOTH roles, or `=0` ("do not
        // wait at all") and `=-1` ("wait forever") would each only half apply.
        try testing.expectEqual(StdinWaitPlan.uniform(.{ .ms = 0 }), parseStdinWaitPlan("0", role));
        try testing.expectEqual(StdinWaitPlan.uniform(.{ .ms = 45_000 }), parseStdinWaitPlan(" 45000 ", role));
        try testing.expectEqual(StdinWaitPlan.uniform(.forever), parseStdinWaitPlan("-1", role));
    }
    const forever: StdinWait = .forever;
    try testing.expectEqual(@as(i64, -1), forever.asMillis());

    try env.setOverride(stdin_wait_env, "1234");
    defer env.clearOverrides();
    try testing.expectEqual(StdinWaitPlan.uniform(.{ .ms = 1234 }), stdinWaitPlan(.extra_context));
    try testing.expectEqual(StdinWaitPlan.uniform(.{ .ms = 1234 }), stdinWaitPlan(.sole_prompt));
}

test "bench-r14 headless-contract: a prompted run's first-byte wait is bounded in minutes, the mid-stream wait is not" {
    // The fault: `zcode --print --output-format stream-json ... -- "say hi"`
    // under a wrapper that leaves an idle open pipe on stdin printed
    // "waiting for piped stdin (nothing after 2000ms)" and then blocked for
    // the whole ten-minute budget -- no requests, no output, after a
    // diagnostic that promised a bound. A bound the user is told about has to
    // be on a scale they will actually wait out, so the first-byte budget for
    // a run that HAS a prompt is now a minute. This is also the cheap half of
    // the regression test for that hang: a ten-minute default fails it
    // without any test spending ten minutes.
    const prompted = StdinWaitPlan.defaultFor(.extra_context);
    try testing.expect(prompted.first_byte.asMillis() <= 2 * 60 * 1000);
    // ...but it must still outlast the quiet window, or the announcement
    // would be printed by a wait that has already given up.
    try testing.expect(prompted.first_byte.asMillis() > @as(i64, stdin_quiet_wait_ms));
    // bench-r14-r2: and it must still clear the startup of the block-buffered
    // producers the docs' own pipelines are made of -- `npm test 2>&1 | zcode
    // -p 'fix these'`, `gh pr diff | zcode -p '...'`. Five seconds did not,
    // which dropped their input and left the model answering about a log it
    // never saw.
    try testing.expect(prompted.first_byte.asMillis() >= 30 * 1000);

    // The mid-stream half is NOT shortened with it. Once a byte has arrived a
    // producer demonstrably exists, and clipping that wait truncates a log
    // into a prefix that silently becomes the whole prompt -- the ~65s
    // `zig build test 2>&1 | zcode -p 'fix'` and ~4m45s ReleaseSafe shapes
    // the ten-minute bound was raised for.
    try testing.expect(stdin_idle_wait_default_ms >= 5 * 60 * 1000);
    try testing.expect(stdin_idle_wait_default_ms > prompted.first_byte.asMillis());
}

test "bench-r14-r2: a run whose only prompt is stdin keeps the long first-byte wait" {
    // The defect round 14 introduced: the first-byte wait was cut to 5s for
    // EVERY headless run, not just the ones that already have a prompt. In
    // the no-positional shape there is nothing to proceed to -- main.zig's
    // `opts.prompt orelse` prints "--print without a prompt requires
    // --input-format stream-json" and exits 2 -- so the short bound did not
    // unwedge anything, it converted a working `zig build test 2>&1 | zcode
    // --print` into a hard error after five seconds. Measured on that branch:
    // `sh -c 'sleep 8; printf ERROR...' | zcode --print` -> exit 2.
    const sole = StdinWaitPlan.defaultFor(.sole_prompt);
    const prompted = StdinWaitPlan.defaultFor(.extra_context);
    // Long enough for the producers this shape is piped from: ~65s
    // `zig build test`, ~4m45s ReleaseSafe.
    try testing.expect(sole.first_byte.asMillis() >= 5 * 60 * 1000);
    // Strictly longer than the prompted bound -- that asymmetry IS the fix.
    try testing.expect(sole.first_byte.asMillis() > prompted.first_byte.asMillis());
    // Still bounded, not `forever`: the original defect was a run that could
    // block with no end at all, and that stays fixed for both shapes.
    try testing.expect(sole.first_byte != .forever);
    // The mid-stream leg is role-independent; only the first byte is in
    // question, because only the first byte is ambiguous.
    try testing.expectEqual(prompted.idle, sole.idle);
}

test "bench-r14-r2: the first-byte budget is chosen by whether argv already carries a prompt" {
    // `stdinRole` has to agree with main.zig's `opts.prompt orelse
    // { ...exit(2) }`, since that `orelse` is why the sole-prompt wait may
    // not be clipped.
    var prompted = CliOptions{ .print = true, .command = .run, .prompt = "fix these" };
    var promptless = CliOptions{ .print = true, .command = .run };
    try testing.expectEqual(StdinRole.extra_context, stdinRole(&prompted));
    try testing.expectEqual(StdinRole.sole_prompt, stdinRole(&promptless));

    // The role picks the BUDGET and nothing else: both shapes still read
    // stdin, which is the rule the previous round's note set down.
    try testing.expect(wantsPipedStdin(&prompted, false));
    try testing.expect(wantsPipedStdin(&promptless, false));

    // And the env knob still overrides both roles identically, so a harness
    // that wants "do not wait" gets it in either shape.
    try env.setOverride(stdin_wait_env, "0");
    defer env.clearOverrides();
    try testing.expectEqual(StdinWaitPlan.uniform(.{ .ms = 0 }), stdinWaitPlan(stdinRole(&promptless)));
}

test "bench-r14 headless-contract: an idle pipe is abandoned on the FIRST-BYTE leg, not the mid-stream one" {
    // The behavioural half of the regression test for the measured hang: that
    // phase one spends `plan.first_byte` and not `plan.idle`, so an idle
    // inherited pipe is abandoned on the short leg. The budget is the test's
    // own, deliberately: the leg under test has a ten-minute DEFAULT in the
    // sole-prompt shape and a one-minute one otherwise, and spending either
    // would add a minute to every `zig build test`. That the defaults
    // themselves are right is asserted as arithmetic in the two tests above,
    // where a ten-minute prompted bound (the fault) and a five-second
    // sole-prompt bound (the round-14 overreach) each fail for free.
    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), pipe(&fds));
    const read_end = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_end = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer read_end.close(rt.io);
    // Held open and silent for the whole test: an inherited pipe whose writer
    // never writes is the shape a CI or supervisor wrapper leaves behind.
    defer write_end.close(rt.io);

    const started = clock.nowMillis();
    var drained = try drainPipedStdin(
        testing.allocator,
        read_end,
        // A short first-byte leg beside the real ten-minute mid-stream one: if
        // phase one ever read `plan.idle` this test would hang for ten
        // minutes instead of failing, which is exactly the fault's shape.
        .{ .first_byte = .{ .ms = 3000 }, .idle = .{ .ms = stdin_idle_wait_default_ms } },
        null,
    );
    defer drained.deinit(testing.allocator);
    const waited = clock.nowMillis() - started;

    try testing.expectEqual(PipedStdin.End.nothing_piped, drained.end);
    try testing.expectEqualStrings("", drained.bytes);
    // Generous upper bound so a loaded CI box cannot flake it, but far below
    // the ten-minute leg it must not have spent.
    try testing.expect(waited < 60_000);
    // And it did not give up instantly either -- a 0ms poll would race a
    // producer that has simply not been scheduled yet.
    try testing.expect(waited >= @as(i64, stdin_quiet_wait_ms));
}

test "bench-r14 headless-contract: a prompt positional does not stop stdin being read" {
    // Guards the fix against the tempting version of it. "Skip the stdin wait
    // when a prompt positional was parsed" reads like a free win -- the run
    // has something to do either way -- but the ONE documented headless stdin
    // example is `cat build-error.txt | claude -p 'explain this build error'`,
    // which has both. Gating on the prompt would drop the piped half of every
    // documented pipeline; only the BUDGET may be shortened, never the read.
    var with_prompt = CliOptions{ .print = true, .command = .run, .prompt = "explain this build error" };
    try testing.expect(wantsPipedStdin(&with_prompt, false));

    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), pipe(&fds));
    const read_end = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_end = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer read_end.close(rt.io);

    try write_end.writeStreamingAll(rt.io, "ERROR in module alpha\n");
    write_end.close(rt.io);

    var drained = try drainPipedStdin(testing.allocator, read_end, StdinWaitPlan.defaultFor(stdinRole(&with_prompt)), null);
    defer drained.deinit(testing.allocator);
    try testing.expectEqual(PipedStdin.End.eof, drained.end);

    const merged = try joinPromptAndStdin(testing.allocator, with_prompt.prompt, drained.bytes);
    defer testing.allocator.free(merged);
    try testing.expectEqualStrings("explain this build error\n\nERROR in module alpha", merged);
}

test "bench-r14-r2: a promptless pipeline whose producer buffers past the prompted bound keeps its input" {
    // The defect this pins: round 14 cut the FIRST-BYTE wait to 5s for every
    // headless run, including the shape that has nothing else to run on.
    // `zig build test 2>&1 | zcode --print` (no positional prompt) then gave
    // up after 5s, left `opts.prompt` null, and main.zig's `opts.prompt
    // orelse` printed "--print without a prompt requires --input-format
    // stream-json" and exited 2 -- an invocation that previously waited and
    // ran. Measured on the branch: exit=2 after ~5s for `sh -c 'sleep 8;
    // printf ERROR...' | zcode --print`.
    //
    // End-to-end against a real producer and the real default plan for the
    // shape. `sleep 6` stands in for the block-buffered producer whose first
    // byte is also its last; six seconds of wall time, paid deliberately,
    // because nothing shorter can tell this fix from the defect -- the
    // defect's whole budget was five.
    var child = try spawnSlowProducer("sleep 6; printf 'ERROR buffered-until-exit\\n'");
    defer _ = child.wait(rt.io) catch {};
    const out = child.stdout.?;

    // The bytes genuinely are not there yet, so this is not a test that would
    // pass on a pipe that was ready all along.
    try testing.expect(!stdinHasInput(out, 500));

    var drained = try drainPipedStdin(testing.allocator, out, StdinWaitPlan.defaultFor(.sole_prompt), null);
    defer drained.deinit(testing.allocator);
    try testing.expectEqual(PipedStdin.End.eof, drained.end);
    try testing.expectEqualStrings("ERROR buffered-until-exit\n", drained.bytes);

    // ...and it becomes the whole prompt, which is the run that exited 2.
    const merged = try joinPromptAndStdin(testing.allocator, null, drained.bytes);
    defer testing.allocator.free(merged);
    try testing.expectEqualStrings("ERROR buffered-until-exit", merged);
}

test "bench-r8: a redirected regular file is decided by its size, not by a blocking read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "log.txt", .data = "ERROR in module alpha\n" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "empty.txt", .data = "" });

    const full = try tmp.dir.openFile(rt.io, "log.txt", .{});
    defer full.close(rt.io);
    try testing.expect(stdinHasInput(full, 0));

    // `zcode -p '...' < /dev/null`-shaped: nothing to merge, and no reason to
    // spend the grace period finding that out.
    const empty = try tmp.dir.openFile(rt.io, "empty.txt", .{});
    defer empty.close(rt.io);
    try testing.expect(!stdinHasInput(empty, 0));
}

test "parse run command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "run", "fix", "the", "tests" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .run);
    try testing.expectEqualStrings("fix the tests", opts.prompt.?);
}

test "parse --print routes a bare prompt into the one-shot run path" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "hello" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.print);
    try testing.expect(opts.headless);
    try testing.expect(opts.command == .run);
    try testing.expectEqualStrings("hello", opts.prompt.?);
}

test "parse -p stays bound to --provider (no --print collision)" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "-p", "openai", "exec", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqualStrings("openai", opts.provider.?);
    try testing.expect(opts.command == .exec);
    try testing.expect(!opts.print);
    try testing.expectEqualStrings("hi", opts.prompt.?);
}

test "parse --print --output-format json sets the headless gate and format" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--output-format", "json", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.print);
    try testing.expect(opts.headless);
    try testing.expectEqualStrings("json", opts.output_format.?);
    try testing.expectEqualStrings("hi", opts.prompt.?);
}

test "parse --print -- with a dash-prefixed prompt is taken literally" {
    // The `--` separator must still hold under --print so a prompt that
    // looks like a flag is not misread (Task A risk note).
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--", "--literally-a-prompt" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .run);
    try testing.expectEqualStrings("--literally-a-prompt", opts.prompt.?);
}

test "parse enterprise doctor and jwks refresh commands" {
    const allocator = testing.allocator;

    var doctor = try parse(allocator, &.{ "doctor", "enterprise", "--json" });
    defer doctor.deinit(allocator);
    try testing.expect(doctor.command == .doctor_enterprise);
    try testing.expect(doctor.json);

    var refresh = try parse(allocator, &.{ "auth", "jwks", "refresh" });
    defer refresh.deinit(allocator);
    try testing.expect(refresh.command == .auth_jwks_refresh);
}

test "parse prompt inspect command" {
    const allocator = testing.allocator;

    var opts = try parse(allocator, &.{ "prompt", "inspect", "--json", "fix", "tests" });
    defer opts.deinit(allocator);
    try testing.expect(opts.command == .prompt_inspect);
    try testing.expect(opts.json);
    try testing.expectEqualStrings("fix tests", opts.prompt.?);
}

test "parse prompt inspect summary without prompt packets" {
    const allocator = testing.allocator;

    var opts = try parse(allocator, &.{ "prompt", "inspect", "--summary", "--no-packets", "fix", "tests" });
    defer opts.deinit(allocator);
    try testing.expect(opts.command == .prompt_inspect);
    try testing.expect(opts.prompt_inspect_summary);
    try testing.expect(!opts.prompt_inspect_include_packets);
    try testing.expectEqualStrings("fix tests", opts.prompt.?);
}

test "double-dash stops option parsing for run prompt" {
    // Without the separator, "--help" would be captured as the --help
    // command. With it, everything after "--" is literal prompt text so
    // the user can pass text that happens to start with a dash.
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "run", "--", "--literally", "in", "the", "prompt" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .run);
    try testing.expectEqualStrings("--literally in the prompt", opts.prompt.?);
}

test "parse --append-system-prompt captures inline text" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--append-system-prompt", "Always use TDD", "run", "fix", "bug" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqualStrings("Always use TDD", opts.append_system_prompt.?);
    try testing.expect(opts.command == .run);
    try testing.expectEqualStrings("fix bug", opts.prompt.?);
}

test "parse --append-system-prompt-file reads file contents" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "style.md", .data = "Follow Elizabeth style guide.\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);
    const file_path = try std.fs.path.join(allocator, &.{ cwd, "style.md" });
    defer allocator.free(file_path);

    const argv = [_][]const u8{ "--append-system-prompt-file", file_path, "run", "refactor" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqualStrings("Follow Elizabeth style guide.\n", opts.append_system_prompt.?);
}

test "bench-r5 append-system-prompt: the flag and its file form combine, file half first, in either argv order" {
    // Documented (cli-reference, system-prompt flags): "you can also pass a
    // flag together with its own file form, such as `--append-system-prompt`
    // with `--append-system-prompt-file`, and Claude Code uses both" --
    // followed by the order, which is the part that was wrong rather than
    // merely missing: "Claude receives the default system prompt followed by
    // the contents of `style.md`, a blank line, and then `Always reply in
    // French`. The file's contents come first even if you pass
    // `--append-system-prompt` before `--append-system-prompt-file`."
    //
    // Both arms used to assign `append_system_prompt` directly, and the file
    // arm sits below the inline arm in the parse loop, so the file half
    // always won and the inline text reached no request at all.
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "style.md", .data = "Cite file paths.\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);
    const file_path = try std.fs.path.join(allocator, &.{ cwd, "style.md" });
    defer allocator.free(file_path);

    // Inline first on the command line...
    {
        const argv = [_][]const u8{
            "--append-system-prompt",      "Answer in one line.",
            "--append-system-prompt-file", file_path,
            "run",                         "summarize",
        };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("Cite file paths.\n\nAnswer in one line.", opts.append_system_prompt.?);
    }

    // ...and file first. Same result: argv order has no say in it.
    {
        const argv = [_][]const u8{
            "--append-system-prompt-file", file_path,
            "--append-system-prompt",      "Answer in one line.",
            "run",                         "summarize",
        };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("Cite file paths.\n\nAnswer in one line.", opts.append_system_prompt.?);
    }
}

test "bench-r5 append-system-prompt: a repeated flag is last-wins within its own half" {
    // The merge recomputes from two halves, so repeating one flag must not
    // disturb the other -- the failure mode a single shared field had.
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "first.md", .data = "FIRST FILE" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "second.md", .data = "SECOND FILE" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);
    const first = try std.fs.path.join(allocator, &.{ cwd, "first.md" });
    defer allocator.free(first);
    const second = try std.fs.path.join(allocator, &.{ cwd, "second.md" });
    defer allocator.free(second);

    const argv = [_][]const u8{
        "--append-system-prompt-file", first,
        "--append-system-prompt",      "inline one",
        "--append-system-prompt-file", second,
        "--append-system-prompt",      "inline two",
        "run",                         "x",
    };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("SECOND FILE\n\ninline two", opts.append_system_prompt.?);
}

test "bench-r5 append-system-prompt: the separator is one blank line whether or not the file ends in a newline" {
    // "the contents of `style.md`, a blank line, and then ..." is one blank
    // line, so a file that already ends with a newline must not produce two.
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "nonl.md", .data = "no trailing newline" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "manynl.md", .data = "many trailing newlines\n\n\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    for ([_][]const u8{ "nonl.md", "manynl.md" }) |name| {
        const path = try std.fs.path.join(allocator, &.{ cwd, name });
        defer allocator.free(path);
        const argv = [_][]const u8{
            "--append-system-prompt-file", path,
            "--append-system-prompt",      "tail",
            "run",                         "x",
        };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        const merged = opts.append_system_prompt.?;
        try testing.expect(std.mem.endsWith(u8, merged, "\n\ntail"));
        try testing.expect(std.mem.indexOf(u8, merged, "\n\n\n") == null);
    }
}

test "bench-r5 json-schema: an invalid schema is refused at parse time, before any request" {
    // Documented (errors page): an invalid `--json-schema` means `claude`
    // "exits with code 1 instead of running the prompt". The parse seam is
    // the only place that runs before every mode's first request, so the
    // check lives there and the distinct error tag is what lets `main.zig`
    // exit 1 rather than the 2 it uses for ordinary usage errors.
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "--json-schema", "{\"type\":\"not-a-real-type\"}", "run", "x" };
        try testing.expectError(error.InvalidJsonSchema, parse(allocator, argv[0..]));
    }
    {
        const argv = [_][]const u8{ "--json-schema", "{\"type\":", "run", "x" };
        try testing.expectError(error.InvalidJsonSchema, parse(allocator, argv[0..]));
    }
    {
        const argv = [_][]const u8{ "--json-schema", "[]", "run", "x" };
        try testing.expectError(error.InvalidJsonSchema, parse(allocator, argv[0..]));
    }
    // The `@file` form is validated the same way, and the bytes it read are
    // released on the failure path -- `parse`'s `errdefer options.deinit`
    // covers `_owned_json_schema`, and `testing.allocator` is what proves it.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(rt.io, .{ .sub_path = "bad.json", .data = "{\"type\":\"nope\"}" });
        const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
        defer allocator.free(cwd);
        const at_path = try std.fmt.allocPrint(allocator, "@{s}/bad.json", .{cwd});
        defer allocator.free(at_path);

        const argv = [_][]const u8{ "--json-schema", at_path, "run", "x" };
        try testing.expectError(error.InvalidJsonSchema, parse(allocator, argv[0..]));
    }
    // A file half read by an EARLIER flag is released too, which is the arm
    // that pins `_owned_append_system_prompt_file` into `deinit`: that field
    // is new, and a flag which fails after it is filled is exactly how it
    // would leak.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(rt.io, .{ .sub_path = "rules.md", .data = "some rules\n" });
        const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
        defer allocator.free(cwd);
        const rules = try std.fs.path.join(allocator, &.{ cwd, "rules.md" });
        defer allocator.free(rules);

        const argv = [_][]const u8{
            "--append-system-prompt-file", rules,
            "--append-system-prompt",      "inline too",
            "--json-schema",               "{\"type\":\"nope\"}",
            "run",                         "x",
        };
        try testing.expectError(error.InvalidJsonSchema, parse(allocator, argv[0..]));
    }
    // ...and a valid one still parses, including through the `@file` form's
    // sibling path (covered separately) -- this is the no-false-positive arm.
    {
        const argv = [_][]const u8{
            "--json-schema",
            "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"format\":\"email\"}},\"required\":[\"a\"]}",
            "run",
            "x",
        };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.json_schema != null);
    }
}

test "parse --append-system-prompt-file on missing file errors" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--append-system-prompt-file", "/nonexistent/path/zcode-test-missing.md", "run", "x" };
    // Surfaces as FlagFileUnreadable now (the parser prints a
    // targeted stderr message first, then returns this distinct
    // tag so main can skip the generic catch-block formatting).
    try testing.expectError(error.FlagFileUnreadable, parse(allocator, argv[0..]));
}

test "parse --append-subagent-system-prompt is its own field, not the conversation's" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{
        "--append-system-prompt",          "main rule",
        "--append-subagent-system-prompt", "subagent rule",
        "run",                             "delegate",
    };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    // The two must not bleed into each other: "Append custom text to the end
    // of every subagent's system prompt" is explicitly not the main
    // conversation's prompt, and vice versa.
    try testing.expectEqualStrings("main rule", opts.append_system_prompt.?);
    try testing.expectEqualStrings("subagent rule", opts.append_subagent_system_prompt.?);
    try testing.expectEqualStrings("delegate", opts.prompt.?);
}

test "parse --append-subagent-system-prompt-file reads the file and refuses to combine" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "sub.txt", .data = "Cite file paths.\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);
    const file_path = try std.fs.path.join(allocator, &.{ cwd, "sub.txt" });
    defer allocator.free(file_path);

    {
        const argv = [_][]const u8{ "--append-subagent-system-prompt-file", file_path, "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("Cite file paths.\n", opts.append_subagent_system_prompt.?);
    }

    // "The two flags can't be combined." Both orderings are refused, so the
    // last flag on the line cannot silently win.
    {
        const argv = [_][]const u8{ "--append-subagent-system-prompt", "inline", "--append-subagent-system-prompt-file", file_path, "run", "x" };
        try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
    }
    {
        const argv = [_][]const u8{ "--append-subagent-system-prompt-file", file_path, "--append-subagent-system-prompt", "inline", "run", "x" };
        try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
    }
}

test "double-dash does not consume dashes that come before it" {
    // Flags before the separator still parse normally, so the user
    // can combine knobs with a dash-leading prompt in one invocation.
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--no-color", "run", "--", "--force", "migration" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.no_color);
    try testing.expect(opts.command == .run);
    try testing.expectEqualStrings("--force migration", opts.prompt.?);
}

test "bare double-dash is stripped from positionals" {
    // The standalone "--" token itself must not leak into the prompt --
    // POSIX says it's a separator, not a word.
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "run", "--", "literal" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .run);
    try testing.expectEqualStrings("literal", opts.prompt.?);
}

test "parse nested subcommand" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "session", "resume", "abc123" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_resume);
    try testing.expectEqualStrings("abc123", opts.subject.?);
}

test "parse benchmark command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "benchmark", "run" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .benchmark_run);
}

test "parse version command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"version"};
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .version);
}

test "parse version flag" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"--version"};
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .version);
}

test "parse session export command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "session", "export", "abc123" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_export);
    try testing.expectEqualStrings("abc123", opts.subject.?);
}

test "parse mcp tools command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "mcp", "tools", "demo" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .mcp_tools);
    try testing.expectEqualStrings("demo", opts.subject.?);
}

test "parse mcp resources command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "mcp", "resources", "figma" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .mcp_resources);
    try testing.expectEqualStrings("figma", opts.subject.?);
}

test "parse mcp read command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "mcp", "read", "figma", "figma://file/123" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .mcp_read);
    try testing.expectEqualStrings("figma", opts.subject.?);
    try testing.expectEqualStrings("figma://file/123", opts.prompt.?);
}

test "parse session compact without id reports usage error" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "session", "compact" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse session export without id reports usage error" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "session", "export" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse session restore without label reports usage error" {
    const allocator = testing.allocator;
    // Has session id but no label -- historically reached the handler
    // and surfaced a cryptic runtime error.
    const argv = [_][]const u8{ "session", "restore", "abc123" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse session import without bundle reports usage error" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "session", "import" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse daemon handoff without session id reports usage error" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "daemon", "handoff" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse mcp read without uri reports usage error" {
    const allocator = testing.allocator;
    // Missing URI (only `mcp read <server>` provided).
    const argv = [_][]const u8{ "mcp", "read", "figma" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse mcp read without server reports usage error" {
    const allocator = testing.allocator;
    // Only `mcp read` with no positional server argument -- historically
    // fell through to a runtime error.MissingMcpServer deep inside the
    // MCP client. Parser catches it now.
    const argv = [_][]const u8{ "mcp", "read" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse mcp remove without name reports usage error" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "mcp", "remove" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse mcp prompt command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "mcp", "prompt", "figma", "get_design_context", "{\"nodeId\":\"123\"}" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .mcp_prompt);
    try testing.expectEqualStrings("figma", opts.subject.?);
    try testing.expectEqualStrings("get_design_context {\"nodeId\":\"123\"}", opts.prompt.?);
}

test "parse mcp add command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "mcp", "add", "figma", "https://mcp.figma.com/mcp" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .mcp_add);
    try testing.expectEqualStrings("figma", opts.subject.?);
    try testing.expectEqualStrings("https://mcp.figma.com/mcp", opts.prompt.?);
}

test "parse agents show command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "agents", "show", "reviewer" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .agents_show);
    try testing.expectEqualStrings("reviewer", opts.subject.?);
}

test "parse marketplace add command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "marketplace", "add", "official", "https://example.com/catalog.json", "abcd" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .marketplace_add);
    try testing.expectEqualStrings("official", opts.subject.?);
    try testing.expectEqualStrings("https://example.com/catalog.json abcd", opts.prompt.?);
}

test "parse review command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "review", "commit", "abc123" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .review);
    try testing.expectEqualStrings("commit abc123", opts.prompt.?);
}

test "parse plugins show command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "plugins", "show", "demo" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .plugins_show);
    try testing.expectEqualStrings("demo", opts.subject.?);
}

test "parse skills run command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "skills", "run", "debug", "provider", "auth" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .skills_run);
    try testing.expectEqualStrings("debug", opts.subject.?);
    try testing.expectEqualStrings("provider auth", opts.prompt.?);
}

test "parse singular skill command as show" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "skill", "debug" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .skills_show);
    try testing.expectEqualStrings("debug", opts.subject.?);
}

test "parse commands run command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "commands", "run", "review", "src/main.zig", "fast" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .commands_run);
    try testing.expectEqualStrings("review", opts.subject.?);
    try testing.expectEqualStrings("src/main.zig fast", opts.prompt.?);
}

test "parse mcp auth login command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "mcp", "auth", "login", "demo", "secret-token" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .mcp_auth_login);
    try testing.expectEqualStrings("demo", opts.subject.?);
    try testing.expectEqualStrings("secret-token", opts.prompt.?);
}

test "parse session checkpoint command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "session", "checkpoint", "abc123", "pre", "release" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_checkpoint);
    try testing.expectEqualStrings("abc123", opts.subject.?);
    try testing.expectEqualStrings("pre release", opts.prompt.?);
}

test "parse session fork command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "session", "fork", "abc123", "release", "candidate" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_fork);
    try testing.expectEqualStrings("abc123", opts.subject.?);
    try testing.expectEqualStrings("release candidate", opts.prompt.?);
}

test "parse session restore command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "session", "restore", "abc123", "pre-release" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_restore);
    try testing.expectEqualStrings("abc123", opts.subject.?);
    try testing.expectEqualStrings("pre-release", opts.prompt.?);
}

test "parse daemon handoff command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "daemon", "handoff", "abc123", "editor", "share" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .daemon_handoff);
    try testing.expectEqualStrings("abc123", opts.subject.?);
    try testing.expectEqualStrings("editor share", opts.prompt.?);
}

test "parse trust hook allow command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "trust", "hook-allow", ".zcode/hooks/pre-tool-use.sh" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .trust_hook_allow);
    try testing.expectEqualStrings(".zcode/hooks/pre-tool-use.sh", opts.subject.?);
}

test "parse plugins marketplace command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "plugins", "marketplace", "review-plus" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .plugins_marketplace);
    try testing.expectEqualStrings("review-plus", opts.subject.?);
}

test "parse commands install command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "commands", "install", "triage" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .commands_install);
    try testing.expectEqualStrings("triage", opts.subject.?);
}

test "parse api serve command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "api", "serve" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .api_serve);
}

test "parse agent flag" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--agent", "reviewer", "run", "check", "it" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .run);
    try testing.expectEqualStrings("reviewer", opts.agent.?);
}

test "parse ui override flags" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{
        "--no-fullscreen",
        "--no-spinner",
        "--no-thinking-summary",
        "--no-stream",
        "--prompt-label",
        "zc>",
        "--transcript-max-lines",
        "1500",
        "run",
        "hello",
    };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .run);
    try testing.expect(opts.no_fullscreen);
    try testing.expect(opts.no_spinner);
    try testing.expect(opts.no_thinking_summary);
    try testing.expect(opts.no_stream);
    try testing.expectEqualStrings("zc>", opts.prompt_label.?);
    try testing.expectEqual(@as(usize, 1500), opts.transcript_max_lines.?);
}

test "parse preprocessor override flags" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{
        "--preprocessor",
        "--preprocessor-provider",
        "openrouter",
        "--preprocessor-model",
        "anthropic/claude-sonnet-4",
        "--preprocessor-base-url",
        "https://openrouter.example.test/api/v1",
        "--preprocessor-api-key",
        "sk-pre",
        "--preprocessor-max-output-tokens",
        "420",
        "run",
        "hello",
    };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .run);
    try testing.expectEqual(@as(?bool, true), opts.preprocessor_enabled);
    try testing.expectEqualStrings("openrouter", opts.preprocessor_provider.?);
    try testing.expectEqualStrings("anthropic/claude-sonnet-4", opts.preprocessor_model.?);
    try testing.expectEqualStrings("https://openrouter.example.test/api/v1", opts.preprocessor_base_url.?);
    try testing.expectEqualStrings("sk-pre", opts.preprocessor_api_key.?);
    try testing.expectEqual(@as(usize, 420), opts.preprocessor_max_output_tokens.?);
}

test "parse yolo flag" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--yolo", "run", "do", "it" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .run);
    try testing.expect(opts.yolo);
    try testing.expectEqualStrings("do it", opts.prompt.?);
}

test "parse --continue flag" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"--continue"};
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_continue);
    try testing.expect(opts.prompt == null);
}

test "parse -c flag" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"-c"};
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_continue);
    try testing.expect(opts.prompt == null);
}

test "parse -c with prompt" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "-c", "fix", "the", "bug" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_continue);
    try testing.expectEqualStrings("fix the bug", opts.prompt.?);
}

test "parse --resume with session id" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--resume", "abc123" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_resume);
    try testing.expectEqualStrings("abc123", opts.subject.?);
}

test "parse --resume= with session id" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"--resume=abc123"};
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_resume);
    try testing.expectEqualStrings("abc123", opts.subject.?);
}

test "parse -r with session id" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "-r", "abc123" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_resume);
    try testing.expectEqualStrings("abc123", opts.subject.?);
}

test "sessions-storage-12: --resume <id> --print <prompt> captures the queued prompt" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--resume", "abc123", "--fork-session", "--print", "third", "turn" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_resume);
    try testing.expectEqualStrings("abc123", opts.subject.?);
    try testing.expect(opts.fork_session);
    try testing.expect(opts.print);
    try testing.expectEqualStrings("third turn", opts.prompt.?);
}

test "mcp-ide-04: entersInteractiveRepl is true for every command that reaches the REPL" {
    const allocator = testing.allocator;

    // Every argv below ends up in `session_mgmt.runInteractive` or
    // `resumeSessionInteractive`, so every one of them has an operator who can
    // be asked about a repo-committed `.mcp.json` server. Testing
    // `command == .repl` instead left `-c`, `-r` and `attach` on the headless
    // auto-approve carve-out.
    const interactive = [_][]const []const u8{
        &.{},
        &.{"-c"},
        &.{"--continue"},
        &.{ "-c", "fix", "the", "bug" },
        &.{ "-r", "abc123" },
        &.{ "--resume", "abc123" },
        &.{"--resume=abc123"},
        &.{ "session", "resume", "abc123" },
        &.{ "attach", "abc123" },
    };
    for (interactive) |argv| {
        var opts = try parse(allocator, argv);
        defer opts.deinit(allocator);
        try testing.expect(opts.entersInteractiveRepl());
    }

    // `--print` takes the same commands back off the interactive path (see the
    // `opts.print` branches in `main.dispatch`), and no other subcommand ever
    // opens the REPL.
    const headless = [_][]const []const u8{
        &.{ "-c", "--print", "hello" },
        &.{ "--continue", "--print", "hello" },
        &.{ "--resume", "abc123", "--print", "hello" },
        &.{ "--print", "hello" },
        &.{ "run", "hello" },
        &.{ "mcp", "list" },
        &.{ "session", "list" },
        &.{"version"},
    };
    for (headless) |argv| {
        var opts = try parse(allocator, argv);
        defer opts.deinit(allocator);
        try testing.expect(!opts.entersInteractiveRepl());
    }
}

test "parse --resume with session id and no trailing prompt leaves prompt null" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--resume", "abc123" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.command == .session_resume);
    try testing.expect(opts.prompt == null);
}

// ── settings-05: --setting-sources scope filtering ─────────────────

test "settings-05: --setting-sources user,project parses two scopes" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--setting-sources", "user,project" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    const s = opts.setting_sources.?;
    try testing.expect(s.user);
    try testing.expect(s.project);
    try testing.expect(!s.local);
}

test "settings-05: --setting-sources=local parses local-only" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"--setting-sources=local"};
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    const s = opts.setting_sources.?;
    try testing.expect(!s.user);
    try testing.expect(!s.project);
    try testing.expect(s.local);
}

test "settings-05: --setting-sources unknown token errors" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--setting-sources", "user,bogus" };
    try testing.expectError(error.InvalidSettingSource, parse(allocator, argv[0..]));
}

test "settings-05: setting_sources null when flag absent" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "run", "hello" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.setting_sources == null);
}

// ── sdk-headless-14: headless gating flags ─────────────────────────

test "sdk-headless-14: --max-turns parses an integer and sets the headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--max-turns", "5", "--print", "hello" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqual(@as(?usize, 5), opts.max_turns);
    try testing.expect(opts.headless);
}

test "sdk-headless-14: --max-turns=N equals form parses" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--max-turns=3", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqual(@as(?usize, 3), opts.max_turns);
}

test "sdk-headless-14: --max-turns abc errors" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--max-turns", "abc" };
    try testing.expectError(error.InvalidCharacter, parse(allocator, argv[0..]));
}

test "sdk-headless-14: --max-turns 0 errors" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--max-turns", "0" };
    try testing.expectError(error.InvalidFlagValue, parse(allocator, argv[0..]));
}

test "sdk-headless-14: --max-budget-usd parses a float and sets the headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--max-budget-usd", "1.50", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.max_budget_usd != null);
    try testing.expectApproxEqAbs(@as(f64, 1.50), opts.max_budget_usd.?, 1e-9);
    try testing.expect(opts.headless);
}

test "sdk-headless-14: --max-budget-usd abc errors" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--max-budget-usd", "abc" };
    try testing.expectError(error.InvalidFlagValue, parse(allocator, argv[0..]));
}

test "sdk-headless-14: --json-schema inline sets the field and headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--json-schema", "{\"type\":\"object\"}", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqualStrings("{\"type\":\"object\"}", opts.json_schema.?);
    try testing.expect(opts._owned_json_schema == null);
    try testing.expect(opts.headless);
}

test "sdk-headless-14: --json-schema @file reads file contents" {
    const allocator = testing.allocator;
    const test_helpers = @import("../core/test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "schema.json", .data = "{\"type\":\"array\"}" });
    const abs_path = try test_helpers.tmpDirPath(allocator, &tmp, "schema.json");
    defer allocator.free(abs_path);
    const file_arg = try std.fmt.allocPrint(allocator, "@{s}", .{abs_path});
    defer allocator.free(file_arg);

    const argv = [_][]const u8{ "--json-schema", file_arg };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqualStrings("{\"type\":\"array\"}", opts.json_schema.?);
    try testing.expect(opts._owned_json_schema != null);
}

test "sdk-headless-14: --json-schema @missing-file errors" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--json-schema", "@/no/such/schema/file.json" };
    try testing.expectError(error.FlagFileUnreadable, parse(allocator, argv[0..]));
}

test "sdk-headless-14: --fork-session sets the flag and headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--fork-session", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.fork_session);
    try testing.expect(opts.headless);
}

test "headless-sdk-02: --session-id accepts a valid UUID and sets the headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--session-id", "123e4567-e89b-12d3-a456-426614174000", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqualStrings("123e4567-e89b-12d3-a456-426614174000", opts.session_id_override.?);
    try testing.expect(opts.headless);
}

test "headless-sdk-02: --session-id rejects a non-UUID value" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--session-id", "not-a-uuid", "--print", "hi" };
    // Unified with cli-flags-09's --session-id validation (both packages
    // added the same flag independently): the parser prints a specific
    // message and reports error.UsageErrorReported, not InvalidFlagValue.
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "headless-sdk-02: --no-session-persistence sets the flag and headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--no-session-persistence", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.no_session_persistence);
    try testing.expect(opts.headless);
}

test "sdk-headless-14: --max-thinking-tokens parses an integer" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--max-thinking-tokens", "2048", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqual(@as(?usize, 2048), opts.max_thinking_tokens);
    try testing.expect(opts.headless);
}

test "sdk-headless-14: bare --thinking sets the headless gate without consuming the prompt" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--thinking", "run", "hello" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    // Bare --thinking must NOT swallow "run" as its value.
    try testing.expect(opts.command == .run);
    try testing.expectEqualStrings("hello", opts.prompt.?);
    try testing.expect(opts.max_thinking_tokens == null);
    try testing.expect(opts.headless);
}

test "sdk-headless-14: --thinking=N parses an explicit cap" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--thinking=512", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqual(@as(?usize, 512), opts.max_thinking_tokens);
}

test "sdk-headless-14: --permission-prompt-tool sets the field and headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--permission-prompt-tool", "mcp__authz__check", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqualStrings("mcp__authz__check", opts.permission_prompt_tool.?);
    try testing.expect(opts.headless);
}

test "sdk-headless-14: --permission-prompt-tool=NAME equals form parses" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--permission-prompt-tool=mcp__authz__check", "--print", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expectEqualStrings("mcp__authz__check", opts.permission_prompt_tool.?);
    try testing.expect(opts.headless);
}

// ── sdk-headless-12: partial-message / hook-event / user-replay flags ──

test "sdk-headless-12: --include-partial-messages sets the flag and headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--include-partial-messages", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.include_partial_messages);
    try testing.expect(!opts.include_hook_events);
    try testing.expect(!opts.replay_user_messages);
    try testing.expect(opts.headless);
}

test "sdk-headless-12: --include-hook-events sets the flag and headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--include-hook-events", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.include_hook_events);
    try testing.expect(!opts.include_partial_messages);
    try testing.expect(opts.headless);
}

test "sdk-headless-12: --replay-user-messages sets the flag and headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--replay-user-messages", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.replay_user_messages);
    try testing.expect(opts.headless);
}

test "headless-sdk-14: --forward-subagent-text sets the flag and headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--output-format", "stream-json", "--forward-subagent-text", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.forward_subagent_text);
    try testing.expect(opts.headless);
}

test "headless-sdk-15: bare --prompt-suggestions sets the flag and headless gate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--output-format", "stream-json", "--prompt-suggestions", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.prompt_suggestions);
    try testing.expect(opts.headless);
}

test "headless-sdk-15: --prompt-suggestions=false parses as explicitly off" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--output-format", "stream-json", "--prompt-suggestions=false", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(!opts.prompt_suggestions);
}

test "headless-sdk-15: --prompt-suggestions=true parses as on" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--output-format", "stream-json", "--prompt-suggestions=true", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.prompt_suggestions);
}

test "headless-sdk-15: --prompt-suggestions appears in --help" {
    const allocator = testing.allocator;
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try printUsage(buf.writer());
    try testing.expect(std.mem.indexOf(u8, buf.items(), "--prompt-suggestions") != null);
}

test "bench-r14: --help names the built-in approval mode as the default" {
    // The usage block kept advertising "tiered-auto (default)" after the
    // built-in default became `default`, so `zcode --help` contradicted both
    // the binary's own behaviour and docs/reference/cli.md. Assert against
    // `config.default_approval_mode` itself so the help text cannot drift
    // from it again.
    const allocator = testing.allocator;
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try printUsage(buf.writer());
    const help = buf.items();

    const marker = config_mod.default_approval_mode ++ " (the default)";
    try testing.expect(std.mem.indexOf(u8, help, marker) != null);
    // No other mode may claim to be the default.
    try testing.expect(std.mem.indexOf(u8, help, "tiered-auto (default)") == null);
    // Every mode `Config.validate` accepts is still listed, so the help stays
    // a complete answer to "what can I pass here?".
    for ([_][]const u8{
        "tiered-auto",
        "manual",
        "strict",
        "acceptEdits",
        "plan",
        "bypassPermissions",
        "dontAsk",
        "auto",
    }) |mode| {
        try testing.expect(std.mem.indexOf(u8, help, mode) != null);
    }
}

test "identity-leak: --help never claims zcode is Claude Code" {
    // "Anthropic" itself is not checked here: zcode is a multi-provider CLI
    // and --help legitimately names Anthropic as an actual API provider
    // (e.g. "zcode keychain set anthropic <key>", "Anthropic requests" for
    // --betas), which is a factual provider reference, not an identity
    // claim. "Claude Code" is the one string that would claim zcode IS the
    // reference product, so that is what this guards.
    const allocator = testing.allocator;
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try printUsage(buf.writer());
    try testing.expect(std.mem.indexOf(u8, buf.items(), "Claude Code") == null);
}

test "identity-leak: `zcode agents` (no subcommand) help never names Claude Code or Anthropic" {
    try testing.expect(std.mem.indexOf(u8, AGENTS_NO_SUBCOMMAND_HELP, "Claude Code") == null);
    try testing.expect(std.mem.indexOf(u8, AGENTS_NO_SUBCOMMAND_HELP, "Anthropic") == null);
}

test "headless-sdk-missed-185: --enable-auth-status parses and stays out of --help" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--enable-auth-status", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.enable_auth_status);

    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try printUsage(buf.writer());
    try testing.expect(std.mem.indexOf(u8, buf.items(), "--enable-auth-status") == null);
}

test "sdk-headless-12: the three flags compose in one invocation" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{
        "--print",
        "--output-format",
        "stream-json",
        "--verbose",
        "--include-partial-messages",
        "--include-hook-events",
        "--replay-user-messages",
        "hi",
    };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);

    try testing.expect(opts.include_partial_messages);
    try testing.expect(opts.include_hook_events);
    try testing.expect(opts.replay_user_messages);
    try testing.expect(opts.headless);
    try testing.expectEqualStrings("stream-json", opts.output_format.?);
}

// phase-26 daemon-background-01/09/10: ps/kill/logs + --bg parsing.

test "parse ps resolves to .ps command" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"ps"};
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.command == .ps);
}

test "parse kill with id sets .kill and subject" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "kill", "1234" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.command == .kill);
    try testing.expectEqualStrings("1234", opts.subject.?);
}

test "parse kill without an id reports usage error" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"kill"};
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse logs with id sets .logs and subject" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "logs", "abc" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.command == .logs);
    try testing.expectEqualStrings("abc", opts.subject.?);
}

test "parse logs without an id reports usage error" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"logs"};
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "parse import codex --dry-run sets .import_agent_config, subject, and dry_run" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "import", "codex", "--dry-run" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.command == .import_agent_config);
    try testing.expectEqualStrings("codex", opts.subject.?);
    try testing.expect(opts.dry_run);
    try testing.expect(!opts.yolo);
}

test "parse import gemini --yes sets .import_agent_config, subject, and yolo" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "import", "gemini", "--yes" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.command == .import_agent_config);
    try testing.expectEqualStrings("gemini", opts.subject.?);
    try testing.expect(opts.yolo);
    try testing.expect(!opts.dry_run);
}

test "parse bare import leaves subject null (lists detected sources)" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{"import"};
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.command == .import_agent_config);
    try testing.expect(opts.subject == null);
}

test "parse import does not collide with session import (distinct commands)" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "import", "codex" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .import_agent_config);
    }
    {
        const argv = [_][]const u8{ "session", "import", "/tmp/bundle.json" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .session_import);
        try testing.expectEqualStrings("/tmp/bundle.json", opts.subject.?);
    }
}

test "parse --bg sets the bg flag" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--bg", "run", "do a thing" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.bg);
    try testing.expect(opts.command == .run);
}

test "parse --background is an alias for --bg" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--background", "run", "do a thing" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.bg);
}

test "parse refuses --bg together with --print" {
    const allocator = testing.allocator;

    // errors, "Conflict between --bg and --print": "--bg starts a background
    // session that you later attach to with `claude agents`, while --print
    // runs non-interactively and never starts the interactive session that
    // `claude agents` attaches to." The documented outcome is a refusal, and
    // zcode's own detach gate only covers `.repl`/`.run`/`.exec`, so before
    // this check a `--print --bg` run silently dropped the flag and sent the
    // turn anyway.
    const orders = [_][2][]const u8{
        .{ "--bg", "--print" },
        .{ "--print", "--bg" },
        .{ "--background", "--print" },
    };
    for (orders) |pair| {
        const argv = [_][]const u8{ pair[0], pair[1], "do a thing" };
        try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
    }

    // ...and neither flag on its own is affected.
    {
        const argv = [_][]const u8{ "--bg", "run", "do a thing" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.bg);
    }
    {
        const argv = [_][]const u8{ "--print", "do a thing" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.print);
        try testing.expect(!opts.bg);
    }
    // `-p` is zcode's `--provider`, not a `--print` short form, so it does
    // not participate in the conflict.
    {
        const argv = [_][]const u8{ "--bg", "-p", "openai", "run", "hi" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.bg);
    }
}

// phase-26 daemon-background-11: -n / --name session label at creation.

test "parse -n sets the session name" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "-n", "foo", "run", "do a thing" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("foo", opts.name.?);
}

test "parse --name sets the session name" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--name", "foo", "run", "do a thing" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("foo", opts.name.?);
}

test "parse --name=foo sets the session name" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--name=foo", "run", "do a thing" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("foo", opts.name.?);
}

test "parse --name= with an empty value errors" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--name=", "run", "do a thing" };
    try testing.expectError(error.MissingFlagValue, parse(allocator, argv[0..]));
}

// ===========================================================================
// wp4-cli-flags tests
// ===========================================================================

test "cli-flags-01: --permission-mode acceptEdits parses into approval_mode" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--permission-mode", "acceptEdits", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.used_permission_mode_flag);
    try testing.expectEqualStrings("acceptEdits", opts.approval_mode.?);
}

test "cli-flags-01: --approval-mode bypassPermissions is unaffected by the permission-mode alias" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--approval-mode", "bypassPermissions", "--print", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(!opts.used_permission_mode_flag);
    try testing.expectEqualStrings("bypassPermissions", opts.approval_mode.?);
}

test "hooks-permissions-05: --permission-mode auto passes through as a first-class reference mode" {
    // Superseded by hooks-permissions-05: `auto` is now a real (approximated)
    // permission_decision.Mode, so it no longer degrades to "tiered-auto" --
    // it round-trips like every other reference spelling (acceptEdits/plan/
    // bypassPermissions/dontAsk).
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--permission-mode", "auto", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("auto", opts.approval_mode.?);
}

test "cli-flags-02: --dangerously-skip-permissions behaves exactly like --yolo" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--dangerously-skip-permissions", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.dangerously_skip_permissions);
    try testing.expect(opts.yolo);
}

test "cli-flags-02: --allow-dangerously-skip-permissions does not set yolo" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--allow-dangerously-skip-permissions", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.allow_dangerously_skip_permissions);
    try testing.expect(!opts.yolo);
}

test "cli-flags-03: repeated --add-dir accumulates into a comma-joined value" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--add-dir", "a", "--add-dir", "b", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("a,b", opts.add_dir.?);
}

test "cli-flags-04: --allowedTools, --disallowed-tools, and --tools parse independently" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--allowedTools", "Read,Grep", "--disallowed-tools", "Bash", "--tools", "default", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("Read,Grep", opts.allowed_tools.?);
    try testing.expectEqualStrings("Bash", opts.disallowed_tools.?);
    try testing.expectEqualStrings("default", opts.tools_flag.?);
}

test "cli-flags-04: --tools accepts an empty value (disable all tools)" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--tools", "", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("", opts.tools_flag.?);
}

test "cli-flags-05: --agents with a valid JSON object parses" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--agents", "{\"reviewer\":{\"description\":\"d\",\"prompt\":\"p\"}}", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.agents_json != null);
}

test "cli-flags-05: --agents with malformed JSON is rejected" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--agents", "not json", "run", "x" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "cli-flags-05: --agents with a JSON array (not an object) is rejected" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--agents", "[1,2,3]", "run", "x" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "bench-r15: looksLikeInlineAgentsJson separates the inline object from a path" {
    // The brace is the discriminator, leading whitespace and all.
    try testing.expect(looksLikeInlineAgentsJson("{\"a\":{}}"));
    try testing.expect(looksLikeInlineAgentsJson("  \n{\"a\":{}}"));
    // Valid JSON without the brace is still inline -- it gets the
    // shape refusal, not a missing-file one.
    try testing.expect(looksLikeInlineAgentsJson("[1,2,3]"));
    // A truncated object is still inline -- the brace decides, so it earns
    // the `invalid JSON` refusal rather than a missing-file one.
    try testing.expect(looksLikeInlineAgentsJson("{\"a\": "));
    // Paths. The second is the one shape the documentation calls out: a
    // value whose quoting the shell mangled, read as a path.
    try testing.expect(!looksLikeInlineAgentsJson("/tmp/agents.json"));
    try testing.expect(!looksLikeInlineAgentsJson("bench-agents.json"));
    try testing.expect(!looksLikeInlineAgentsJson("reviewer: {description: d}"));
    try testing.expect(!looksLikeInlineAgentsJson(""));
}

test "bench-r15: --agents accepts a file path in print mode and reads its contents" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const body = "{\"filed\":{\"description\":\"d\",\"prompt\":\"p\"}}";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "agents.json", .data = body });
    const path = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "agents.json");
    defer allocator.free(path);

    // The flag comes BEFORE --print on purpose: the path arm is legal only
    // in a headless run, so a parse that judged it where the flag appears
    // would reject this ordering.
    const argv = [_][]const u8{ "--agents", path, "--print", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    // Downstream sees JSON TEXT, never the path -- main.zig hands this
    // straight to agents.ENV_CLI_AGENTS_JSON.
    try testing.expectEqualStrings(body, opts.agents_json.?);
    try testing.expect(opts._agents_path == null);
}

test "bench-r15: --agents reads the file on every launch rather than caching a path" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "agents.json", .data = "{\"one\":{\"prompt\":\"p\"}}" });
    const path = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "agents.json");
    defer allocator.free(path);
    const argv = [_][]const u8{ "--print", "--agents", path, "x" };

    {
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("{\"one\":{\"prompt\":\"p\"}}", opts.agents_json.?);
    }
    // "a value read from a file is checked on every launch": edit the file,
    // and the next launch sees the edit.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "agents.json", .data = "{\"two\":{\"prompt\":\"q\"}}" });
    {
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("{\"two\":{\"prompt\":\"q\"}}", opts.agents_json.?);
    }
    // ...and a file that has become invalid JSON is refused on that launch,
    // which is the half that makes "checked on every launch" worth anything.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "agents.json", .data = "{\"two\": " });
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "bench-r15: --agents with a file path outside print mode is refused" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "agents.json",
        .data = "{\"filed\":{\"prompt\":\"p\"}}",
    });
    const path = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "agents.json");
    defer allocator.free(path);

    // "Claude Code read the value as a file path in an interactive session.
    // Pass the definitions as inline JSON, or add -p." The file exists and
    // parses, so only the missing `--print` can be what refuses this.
    const argv = [_][]const u8{ "--agents", path };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "bench-r15: --agents with a path that does not exist is refused, not ignored" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--agents", "/nonexistent/bench-r15/agents.json", "x" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "bench-r15: a repeated --agents is last-wins across the inline and file arms" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const body = "{\"filed\":{\"prompt\":\"from-file\"}}";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "agents.json", .data = body });
    const path = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "agents.json");
    defer allocator.free(path);

    {
        // inline, then file: the file wins and the inline value is gone.
        const argv = [_][]const u8{ "--print", "--agents", "{\"inline\":{\"prompt\":\"i\"}}", "--agents", path, "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings(body, opts.agents_json.?);
    }
    {
        // file, then inline: the parked path must NOT be resolved afterwards
        // and overwrite the inline value that came later.
        const argv = [_][]const u8{ "--print", "--agents", path, "--agents", "{\"inline\":{\"prompt\":\"i\"}}", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("{\"inline\":{\"prompt\":\"i\"}}", opts.agents_json.?);
        try testing.expect(opts._owned_agents_json == null);
    }
}

test "cli-flags-06: --mcp-config accepts inline JSON, repeats, and --strict-mcp-config" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{
        "--mcp-config",        "{\"mcpServers\":{\"foo\":{\"command\":\"echo\"}}}",
        "--mcp-config",        "{\"mcpServers\":{\"bar\":{\"command\":\"echo\"}}}",
        "--strict-mcp-config", "run",
        "x",
    };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), opts.mcp_config.len);
    try testing.expect(opts.strict_mcp_config);
}

test "cli-flags-06: --mcp-config rejects malformed inline JSON" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--mcp-config", "{not json", "run", "x" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "cli-flags-06: --mcp-config rejects a nonexistent path that isn't inline JSON" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--mcp-config", "/no/such/mcp-config.json", "run", "x" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "cli-flags-07: repeated --plugin-dir and --plugin-url each accumulate" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{
        "--plugin-dir", "./a",             "--plugin-dir", "./b",
        "--plugin-url", "https://x/a.zip", "run",          "x",
    };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), opts.plugin_dirs.len);
    try testing.expectEqualStrings("./a", opts.plugin_dirs[0]);
    try testing.expectEqualStrings("./b", opts.plugin_dirs[1]);
    try testing.expectEqual(@as(usize, 1), opts.plugin_urls.len);
}

test "cli-flags-08: -w sets worktree_requested with no name; --worktree=name sets both" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "-w", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expect(opts.worktree_name == null);
    }
    {
        const argv = [_][]const u8{ "--worktree=feature-x", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expectEqualStrings("feature-x", opts.worktree_name.?);
    }
}

test "cli-flags-08: --worktree <name> takes the name from the next argument" {
    const allocator = testing.allocator;
    {
        // The documented spelling: `claude --worktree feature-auth`. The name
        // has to survive, because a `WorktreeCreate` hook reads it from the
        // payload and places the worktree by it.
        const argv = [_][]const u8{ "--print", "--worktree", "feature-auth", "--", "do the thing" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expectEqualStrings("feature-auth", opts.worktree_name.?);
        try testing.expectEqualStrings("do the thing", opts.prompt.?);
    }
    {
        // A following flag is not a name: the flag stays bare.
        const argv = [_][]const u8{ "--worktree", "--tmux", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expect(opts.worktree_name == null);
        try testing.expectEqualStrings("", opts.tmux_mode.?);
    }
    {
        // Nor is a subcommand word, or `--worktree run "x"` would lose the
        // subcommand to the optional value.
        const argv = [_][]const u8{ "--worktree", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expect(opts.worktree_name == null);
        try testing.expectEqual(CommandKind.run, opts.command);
    }
    {
        // Nothing after the flag at all.
        const argv = [_][]const u8{"--worktree"};
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expect(opts.worktree_name == null);
    }
    {
        // A nested branch name is still a name: `/` is a legal ref
        // separator and `.claude/worktrees/feature/login` is still inside
        // the worktree root.
        const argv = [_][]const u8{ "--print", "--worktree", "feature/login", "--", "go" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expectEqualStrings("feature/login", opts.worktree_name.?);
        try testing.expectEqualStrings("go", opts.prompt.?);
    }
}

test "cli-flags-08: a bare --worktree does not swallow a prompt-shaped positional" {
    const allocator = testing.allocator;
    {
        // `zcode --worktree "fix the login bug"` has to run with an
        // auto-named worktree and THAT prompt. Reading the token as the
        // name loses the prompt entirely AND hands `git worktree add -b
        // 'fix the login bug'` a name git's ref-format rules reject, so
        // the run dies with GitCommandFailed instead of starting.
        const argv = [_][]const u8{ "--print", "--worktree", "fix the login bug" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expect(opts.worktree_name == null);
        try testing.expectEqualStrings("fix the login bug", opts.prompt.?);
    }
    {
        // A traversal-shaped token is not a name either: the name is
        // joined under `<repo>/.claude/worktrees/`, so `..` would place
        // the session's "isolated" checkout outside it.
        const argv = [_][]const u8{ "--print", "--worktree", "../../somewhere" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expect(opts.worktree_name == null);
        try testing.expectEqualStrings("../../somewhere", opts.prompt.?);
    }
    {
        // Nor is an absolute path, nor a dot-leading one.
        const argv = [_][]const u8{ "--print", "--worktree", "/etc", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.worktree_requested);
        try testing.expect(opts.worktree_name == null);
        try testing.expectEqualStrings("/etc x", opts.prompt.?);
    }
}

test "cli-flags-08: --worktree=<name> rejects a name that is not a safe path component" {
    const allocator = testing.allocator;
    // The explicit spelling says "this IS the name", so a name that
    // cannot be one path-or-more below `<repo>/.claude/worktrees/` is a
    // usage error rather than a silently auto-generated worktree.
    const bad = [_][]const u8{
        "--worktree=../escape",
        "--worktree=a/../../b",
        "--worktree=/absolute",
        "--worktree=.hidden",
        "--worktree=sub/.hidden",
        "--worktree=my feature",
        "--worktree=trailing/",
    };
    for (bad) |flag| {
        const argv = [_][]const u8{ flag, "--print", "x" };
        try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
    }
}

test "cli-flags-08: --tmux and --tmux=classic both parse" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "--worktree", "--tmux", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("", opts.tmux_mode.?);
    }
    {
        const argv = [_][]const u8{ "--worktree", "--tmux=classic", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("classic", opts.tmux_mode.?);
    }
}

test "cli-flags-09: --session-id accepts a well-formed UUID" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--session-id", "123e4567-e89b-12d3-a456-426614174000", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("123e4567-e89b-12d3-a456-426614174000", opts.session_id.?);
}

test "cli-flags-09: --session-id rejects a non-UUID value" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--session-id", "not-a-uuid", "run", "x" };
    try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
}

test "cli-flags-10: --system-prompt sets a full replacement" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--system-prompt", "You are a terse bot.", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("You are a terse bot.", opts.system_prompt.?);
}

test "cli-flags-10: --system-prompt-file reads the file contents" {
    const allocator = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir_path);
    const file_path = try std.fs.path.join(allocator, &.{ dir_path, "sp.txt" });
    defer allocator.free(file_path);
    {
        const f = try std.Io.Dir.cwd().createFile(rt.io, file_path, .{ .truncate = true });
        defer f.close(rt.io);
        try f.writeStreamingAll(rt.io, "You are terse.");
    }
    const argv = [_][]const u8{ "--system-prompt-file", file_path, "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("You are terse.", opts.system_prompt.?);
}

test "cli-flags-12: --safe-mode sets options.safe_mode and mirrors ZCODE_SAFE_MODE" {
    const allocator = testing.allocator;
    // See `unsetenv`'s doc comment: the mirror lands on the real process
    // environment and would otherwise leave hooks disabled for every later
    // test in this binary.
    defer _ = unsetenv("ZCODE_SAFE_MODE");
    const argv = [_][]const u8{ "--safe-mode", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.safe_mode);
    // The env mirror is the half `core/safe_mode.zig` reads, so assert it
    // rather than leaving it implied.
    try testing.expect(@import("../core/safe_mode.zig").enabled());
}

test "bench-r12: --exclude-dynamic-system-prompt-sections parses and is off by default" {
    // The flag had no parser entry at all, so every run of the documented
    // spelling exited 2 with "unrecognized flag" before a request was made.
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--exclude-dynamic-system-prompt-sections", "--", "hi" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.exclude_dynamic_system_prompt_sections);

    const plain = [_][]const u8{ "--print", "--", "hi" };
    var plain_opts = try parse(allocator, plain[0..]);
    defer plain_opts.deinit(allocator);
    try testing.expect(!plain_opts.exclude_dynamic_system_prompt_sections);
}

test "--init-only, --init and --maintenance parse and carry the Setup trigger" {
    // The three documented flags that fire `Setup`, and the only two matcher
    // values it has. None of them existed in the parser, so `--init-only` was
    // an unknown option and every run of it exited 2 before any hook could
    // fire.
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "--init-only", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.init_only);
        try testing.expectEqualStrings("init", opts.setup_trigger.?);
    }
    {
        const argv = [_][]const u8{ "--print", "--init", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        // `--init` runs Setup before the session; it does not end the run.
        try testing.expect(!opts.init_only);
        try testing.expectEqualStrings("init", opts.setup_trigger.?);
    }
    {
        const argv = [_][]const u8{ "--print", "--maintenance", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(!opts.init_only);
        try testing.expectEqualStrings("maintenance", opts.setup_trigger.?);
    }
    {
        // A plain run asks for no Setup at all: "Fires only when you launch
        // Claude Code with --init-only, or with --init or --maintenance".
        const argv = [_][]const u8{ "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(!opts.init_only);
        try testing.expect(opts.setup_trigger == null);
    }
}

test "cli-flags-14: -d, --debug, --debug=filter, and --debug-file all parse" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "-d", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.debug);
        try testing.expect(opts.debug_filter == null);
    }
    {
        const argv = [_][]const u8{ "--debug", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.debug);
    }
    {
        const argv = [_][]const u8{ "--debug=api,hooks", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.debug);
        try testing.expectEqualStrings("api,hooks", opts.debug_filter.?);
    }
    {
        const argv = [_][]const u8{ "--debug-file", "/tmp/zcode-dbg.log", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.debug);
        try testing.expectEqualStrings("/tmp/zcode-dbg.log", opts.debug_file.?);
    }
}

test "cli-flags-15: --disable-slash-commands parses" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--disable-slash-commands", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.disable_slash_commands);
}

test "cli-flags-16: --no-session-persistence parses" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--no-session-persistence", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.no_session_persistence);
}

test "cli-flags-19: repeated --betas accumulates comma-joined" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--betas", "foo-2025-01-01", "--betas", "bar-2025-02-02", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("foo-2025-01-01,bar-2025-02-02", opts.betas.?);
}

test "cli-flags-20: --chrome and --no-chrome set opts.chrome" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "--chrome", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqual(@as(?bool, true), opts.chrome);
    }
    {
        const argv = [_][]const u8{ "--no-chrome", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqual(@as(?bool, false), opts.chrome);
    }
}

test "cli-flags-21: --fallback-model parses" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--fallback-model", "haiku,sonnet", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("haiku,sonnet", opts.fallback_model.?);
}

test "cli-flags-22: --effort carries every documented level through unchanged" {
    const allocator = testing.allocator;
    // The documented option list, each of which must survive as itself: a
    // level that arrives as a different level is a different price.
    for ([_][]const u8{ "low", "medium", "high", "xhigh", "max", "ultracode", "auto" }) |level| {
        const argv = [_][]const u8{ "--effort", level, "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings(level, opts.effort.?);
    }
    // Canonicalised, not merely echoed.
    {
        const argv = [_][]const u8{ "--effort", "XHIGH", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("xhigh", opts.effort.?);
    }
    {
        const argv = [_][]const u8{ "--effort", "bogus", "run", "x" };
        try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
    }
}

test "cli-flags-23: --autocompact stores the raw value for main.zig to apply" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--autocompact", "200000", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expectEqualStrings("200000", opts.autocompact.?);
}

test "cli-flags-24: --ax-screen-reader behaves like --accessible" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--ax-screen-reader", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.accessible);
    try testing.expect(opts.no_color);
    try testing.expect(opts.no_spinner);
}

test "cli-flags-25: a lone -v prints the version; -v with other args stays --verbose" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{"-v"};
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .version);
    }
    {
        const argv = [_][]const u8{ "-v", "run", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.verbose);
        try testing.expect(opts.command == .run);
    }
}

test "headless-sdk-12: --await-initialize parses" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--print", "--input-format", "stream-json", "--await-initialize" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.await_initialize);
}

test "headless-sdk-13: --permission-prompts accepts host/none and rejects other values" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "--print", "--permission-prompts", "none", "x" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expectEqualStrings("none", opts.permission_prompts.?);
    }
    {
        const argv = [_][]const u8{ "--print", "--permission-prompts", "sometimes", "x" };
        try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
    }
}

test "cli-flags-missed-113: --brief parses" {
    const allocator = testing.allocator;
    const argv = [_][]const u8{ "--brief", "run", "x" };
    var opts = try parse(allocator, argv[0..]);
    defer opts.deinit(allocator);
    try testing.expect(opts.brief);
}

test "bench-r3 tool-set-visibility: --restricted parses and defaults off" {
    // The flag was unrecognised, so an evaluation harness invoking
    // `zcode --restricted --print ...` exited 2 with empty stdout and made
    // no request at all -- a worse failure than advertising the tools.
    const allocator = testing.allocator;
    {
        var opts = try parse(allocator, &[_][]const u8{ "--restricted", "--print", "run", "x" });
        defer opts.deinit(allocator);
        try testing.expect(opts.restricted);
    }
    {
        var opts = try parse(allocator, &[_][]const u8{ "--print", "run", "x" });
        defer opts.deinit(allocator);
        try testing.expect(!opts.restricted);
    }
}

test "cli-flags-26: printUsage documents the five previously-undocumented flags" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try printUsage(buf.writer());
    const text = buf.items();
    for ([_][]const u8{ "--settings", "--setting-sources", "--scope", "--output-style", "--permission-prompt-tool" }) |flag| {
        try testing.expect(std.mem.indexOf(u8, text, flag) != null);
    }
}

test "cli-flags-32: stop is an alias for kill; plugin is an alias for plugins; upgrade is an alias for update" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "stop", "1234" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .kill);
        try testing.expectEqualStrings("1234", opts.subject.?);
    }
    {
        const argv = [_][]const u8{ "plugin", "list" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .plugins_list);
    }
    {
        const argv = [_][]const u8{"upgrade"};
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .update);
    }
}

test "cli-flags-27: rm and attach subcommands parse" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "rm", "1234" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .rm);
        try testing.expectEqualStrings("1234", opts.subject.?);
    }
    {
        const argv = [_][]const u8{ "attach", "1234" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .attach);
        try testing.expectEqualStrings("1234", opts.subject.?);
    }
    {
        const argv = [_][]const u8{"rm"};
        try testing.expectError(error.UsageErrorReported, parse(allocator, argv[0..]));
    }
}

test "cli-flags-28: bare doctor resolves to the general health check, doctor enterprise is unchanged" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{"doctor"};
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .doctor_general);
    }
    {
        const argv = [_][]const u8{ "doctor", "enterprise" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .doctor_enterprise);
    }
}

test "cli-flags-30: install [target] and respawn [id] [--all] parse" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "install", "0.12.40" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .update);
        try testing.expect(opts.install_requested);
        try testing.expectEqualStrings("0.12.40", opts.subject.?);
    }
    {
        const argv = [_][]const u8{ "respawn", "--all" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .respawn);
        try testing.expect(opts.respawn_all);
    }
    {
        const argv = [_][]const u8{ "respawn", "1234" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .respawn);
        try testing.expectEqualStrings("1234", opts.subject.?);
    }
}

test "cli-flags-31: project purge parses path, --dry-run, and --yes" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "project", "purge" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .project_purge);
        try testing.expect(opts.subject == null);
    }
    {
        const argv = [_][]const u8{ "project", "purge", "/tmp/some-project", "--dry-run", "--yes" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .project_purge);
        try testing.expectEqualStrings("/tmp/some-project", opts.subject.?);
        try testing.expect(opts.dry_run);
        try testing.expect(opts.yolo);
    }
}

test "cli-flags-33: agents --bg and agents ps both alias `ps`; plain agents list is unaffected" {
    const allocator = testing.allocator;
    {
        const argv = [_][]const u8{ "agents", "--bg" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .ps);
    }
    {
        const argv = [_][]const u8{ "agents", "ps" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .ps);
    }
    {
        const argv = [_][]const u8{ "agents", "list" };
        var opts = try parse(allocator, argv[0..]);
        defer opts.deinit(allocator);
        try testing.expect(opts.command == .agents_list);
    }
}
