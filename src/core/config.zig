const std = @import("std");
const std_io = @import("std_io.zig");
const cli = @import("../cli/args.zig");
const paths = @import("paths.zig");
const config_parse = @import("config_parse.zig");
const types = @import("types.zig");
const ui_theme = @import("ui_theme.zig");
const managed_security = @import("managed_security.zig");
const permission_decision = @import("permission_decision.zig");

// Re-export parsing entry points so callers do not need to change.
pub const load = config_parse.load;
pub const resolveWorkingDirectory = config_parse.resolveWorkingDirectory;

/// zcode's built-in `approval_mode`, used by `Config.init` and named here so
/// a caller can ask "is this still the built-in default?" without hard-coding
/// the spelling. `config_parse.applyHeadlessManualDefault` is one such caller.
///
/// This is the baseline `default` mode, which is what the documented
/// permission-mode table describes: "`default` | File reads inside your
/// working directories and other actions that need no approval ... | Sensitive
/// work, unfamiliar code" (code.claude.com/docs/en/permission-modes). A tool
/// call above the read-only tier therefore reaches an approver on its first
/// use instead of running unasked.
///
/// It used to be `tiered-auto`, zcode's own legacy mode, which auto-approves
/// the whole LOW *and MEDIUM* tier with no approver consulted at all
/// (`core/approval.zig`). That made a flagless interactive session write files
/// without ever asking, against the documented posture, and it is the one
/// place the whole permission grammar could be bypassed by simply not passing
/// a flag. `tiered-auto` is still a mode a user may ask for by name
/// (`--approval-mode tiered-auto`, `approval_mode` in config.toml,
/// `/permissions mode tiered-auto`); it is no longer what they get by
/// accident.
///
/// Changing this also makes `permission_decision.isDecidableModeName` true for
/// a flagless session, which is what puts the documented Shift+Tab permission
/// cycle (`default` -> `acceptEdits` -> `plan` -> ...) in front of a default
/// user instead of zcode's own execution/planning session-mode toggle.
pub const default_approval_mode = "default";

/// Every provider name `default_provider` accepts. The one list: config
/// validation reads it, and `config_parse.isPrivilegedEnvName` derives the
/// env-var families a repository may not set from it (each provider's
/// base-URL and API-key variables), so a provider added here is covered there
/// without anyone remembering to.
pub const known_providers = [_][]const u8{
    "openai",            "anthropic", "gemini",       "deepseek", "groq",
    "openrouter",        "azure",     "azure-openai", "local",    "ollama",
    "openai-compatible", "mock",
};

/// settings.json `skillListingBudgetFraction`'s documented default: "`0.01`,
/// which reserves 1% of the context window". Named because three places need
/// to agree on it -- the `Config` field's own default, the settings.json
/// bridge's out-of-range fallback, and `prompt_engine.getCharBudget`, which
/// must compute the stock budget for a `Config` that never went through the
/// bridge at all.
pub const default_skill_listing_budget_fraction: f64 = 0.01;

/// The `reasoning_effort` a fresh `Config` carries: "auto" means "no persisted
/// override", so the runtime falls through to the model's own default. Named
/// because `config_parse.resolveModelSettings` has to recognise the untouched
/// field to tell whether any layer has set a level at all.
pub const default_reasoning_effort = "auto";

/// A single settings-sourced environment variable (settings-02). Both
/// `name` and `value` are owned by `Config`; freed in `Config.deinit`.
pub const EnvPair = struct {
    name: []u8,
    value: []u8,
};

/// The `modelOverrides` map. `types.ModelOverride` is a borrowed view by
/// contract, and the entries here are the one place the strings are owned:
/// `Config.deinit` frees both halves of each, and `cfg.model_overrides.items`
/// is handed to a request as-is, with no copy and no second lifetime to track.
pub const ModelOverrideList = std.array_list.Managed(types.ModelOverride);

/// One model's entry in the settings.json `modelSettings` map: "Save an effort
/// level for each model you use ... an object mapping a model name to an object
/// with any of these fields."
///
/// The map is kept RAW (per model, as written) rather than resolved at parse
/// time because it is keyed by model and the active model is not settled until
/// every layer and flag has merged -- see `config_parse.resolveModelSettings`,
/// which is the one place it is folded into `reasoning_effort` /
/// `max_effort_level`. Every string is owned by `Config` and freed in
/// `Config.deinit`.
pub const ModelSetting = struct {
    /// The model name this entry is keyed by, as the settings file spells it.
    model: []u8,
    /// That model's saved `effortLevel`, or "" when no scope set one for it.
    /// A model's own level "takes precedence over the top-level effortLevel in
    /// the same settings file".
    effort_level: []u8,
    /// That model's own `maxEffortLevel`, or "" when no scope set one for it:
    /// "To cap one model's effort rather than set its level, add a
    /// maxEffortLevel field to that model's entry." Merged lowest-wins across
    /// scopes by `config_parse.mergeEffortCapField`, like the top-level cap.
    max_effort_level: []u8,
    /// Rank in `settings_sources.sourceOrder()` of the scope that contributed
    /// `effort_level`. Kept so the resolution pass can tell a per-model level
    /// from a LOW scope apart from a top-level `effortLevel` in a HIGHER one,
    /// which still outranks it; within one scope the per-model level wins.
    effort_level_rank: usize = 0,
};

/// The settings.json `modelSettings` map, one entry per model named by any
/// scope. See `ModelSetting`.
pub const ModelSettingsList = std.array_list.Managed(ModelSetting);

pub const Config = struct {
    default_provider: []u8,
    default_model: []u8,
    available_models: []u8,
    /// `enforceAvailableModels` / `enforce_available_models`: the key that
    /// closes the gap `availableModels` leaves open on its own. The list
    /// constrains every model SELECTION either way (see
    /// `core/model_allowlist.zig`); with this on, the pre-call gate in
    /// `agent_history.callModel` also narrows a model that reached it anyway
    /// rather than refusing the call -- so a session cannot escape the policy
    /// by resolving a default to something unlisted. It also closes the one
    /// route no selection gate can see, `modelOverrides`: the map is applied
    /// by the provider adapter AFTER the pre-call gate, so with this key on
    /// `config_parse.constrainModelOverridesToAllowlist` drops an entry whose
    /// mapped id the list does not permit. Between the three, nothing outside
    /// the list is put on a request. Off by default, because a bare
    /// `availableModels` is documented not to touch those paths.
    enforce_available_models: bool,
    fallback_provider: []u8,
    /// The fallback model *chain*, comma-separated and already resolved to
    /// concrete model ids: "Configure one or more fallback models and Claude
    /// Code tries them in order". One scalar field so it has one owner and one
    /// free; `core/fallback_model.zig` owns the comma spelling's semantics, and
    /// every reader iterates it from there rather than reading the field as a
    /// single model id. Empty means no fallback is configured.
    fallback_model: []u8,
    /// Small/fast model used for cheap secondary passes (e.g. the WebFetch
    /// `prompt`-summarization pass). When the active provider is Anthropic the
    /// summarizer uses this model; for other providers it falls back to the
    /// active model so the call still works. Default "claude-haiku-4-5".
    small_fast_model: []u8,
    provider_api_key: []u8,
    provider_base_url: []u8,
    local_base_url: []u8,
    fallback_provider_api_key: []u8,
    fallback_provider_base_url: []u8,
    provider_timeout_ms: u32,
    provider_retry_count: u8,
    profile: []u8,
    approval_mode: []u8,
    sandbox: []u8,
    /// Did the operator name the `sandbox` profile above themselves -- a
    /// `sandbox = "..."` key in a config file, or `--sandbox <profile>` -- as
    /// opposed to inheriting the built-in default?
    ///
    /// Not a settable key (nothing in `config_schema.zig` writes it); it is
    /// recorded by the two places that accept the value, and `main` hands it
    /// to `sandbox_settings.installNativeProfileExplicit`. The OS shell
    /// sandbox is opt-in, per the documented default ("The sandbox is off by
    /// default"), and this is what keeps that change confined to the default:
    /// an operator who asked for `read-only` by name still gets a confined
    /// shell, because asking by name is exactly what this records.
    sandbox_explicit: bool,
    interactive_streaming: bool,
    intent_reprompt_enabled: bool,
    ui_fullscreen: bool,
    ui_alt_screen: bool,
    ui_spinner: bool,
    ui_thinking_summary: bool,
    ui_brief_mode: bool,
    ui_brief_body_rows: usize,
    ui_vim_mode: bool,
    ui_auto_mode_opt_in_seen: bool,
    /// ui-dialogs-03: persisted default permission mode chosen via the AutoMode
    /// opt-in dialog's "Yes, and make it my default mode" branch. Mirrors the
    /// reference's `permissions.defaultMode` user setting. Empty string means
    /// "no persisted default-mode override". Set to "auto" by accept-default.
    default_mode: []u8,
    /// ui-dialogs-02: once the user accepts the bypass-permissions warning gate,
    /// this is persisted so the red warning is never shown again. Mirrors the
    /// reference's `skipDangerousModePermissionPrompt` user setting.
    skip_dangerous_mode_permission_prompt: bool,
    /// ui-dialogs-05: once the user picks "Don't ask me again" in the
    /// IdleReturnDialog, this is persisted so the return-from-idle nudge is
    /// never shown again. Mirrors the reference's `never` action.
    ui_idle_return_never_ask: bool,
    ui_density: []u8,
    ui_leader_key: []u8,
    ui_show_top_bar: bool,
    /// Let zcode take mouse events: the wheel scrolls the transcript, and a
    /// drag selects text and copies it on release. Off, the terminal keeps
    /// the mouse: its own selection works and the wheel does nothing.
    ui_mouse_capture: bool,
    /// r3-chrome-01: restores zcode's pre-2.1.261-parity bordered welcome
    /// card ("terminal workbench" + "Quick reference") instead of the
    /// condensed glyph header. Default false.
    ui_legacy_banner: bool,
    /// r3-chrome-03/04: restores zcode's pre-2.1.261-parity composer
    /// border labels and two-row "actions"/"ready" footer instead of the
    /// reference's plain rules + single "? for shortcuts" line. Default
    /// false.
    ui_legacy_footer: bool,
    /// r4-transcript-01/02: restores zcode's pre-2.1.261-parity transcript
    /// look -- a bordered "╭─ ❯ You ─..." card for the user's
    /// turn and a "╭─ ◆ Assistant ─..." divider + bordered box for
    /// the reply -- instead of the reference's plain "> text" / "⏺ text"
    /// single-line rows. Default false.
    ui_legacy_transcript: bool,
    ui_show_shortcuts_panel: bool,
    ui_prompt_label: []u8,
    ui_transcript_max_lines: usize,
    ui_show_scroll_hint: bool,
    ui_bottom_margin_rows: usize,
    ui_line_spacing: usize,
    ui_color_enabled: bool,
    ui_theme: []u8,
    ui_highlight_links: bool,
    ui_highlight_paths: bool,
    ui_color_lists: bool,
    ui_highlight_code_blocks: bool,
    ui_status_show_workspace: bool,
    ui_status_show_model: bool,
    ui_status_show_safety: bool,
    ui_status_show_tokens: bool,
    ui_status_show_hint: bool,
    control_plane_url: []u8,
    control_plane_token: []u8,
    control_plane_policy_sync: bool,
    control_plane_policy_verify_hash: bool,
    control_plane_managed_settings_sync: bool,
    control_plane_managed_settings_verify_hash: bool,
    /// ed25519 public key (base64 or hex of the 32 raw bytes) that signs
    /// control-plane bundles. Honoured only from managed config: a bundle
    /// that verifies against it gets managed authority, anything else may only
    /// add restrictions. See `core/control_plane.zig`.
    control_plane_bundle_pubkey: []u8,
    /// When true, a run whose policy bundle could not be fetched and verified
    /// fresh refuses to start (fail closed) instead of warning and using the
    /// last verified bundle.
    control_plane_policy_sync_required: bool,
    cloud_telemetry_opt_in: bool,
    /// Managed ceiling on where plugins and marketplace catalogs may come from:
    /// comma-separated URL or path prefixes (`https://plugins.corp.example`,
    /// `file:///opt/zcode-plugins`, `/opt/zcode-plugins`). Empty = no ceiling.
    plugin_marketplace_allowlist: []u8,
    /// Comma-separated URL or path prefixes no plugin source may match.
    plugin_marketplace_blocklist: []u8,
    /// When true, only sources under `plugin_marketplace_allowlist` count:
    /// the user's own `zcode trust marketplace-allow` prefixes are ignored,
    /// and a plugin with no recorded allowed source does not load.
    plugin_marketplace_managed_only: bool,
    egress_allowlist: []u8,
    /// Comma-separated explicit deny list of hosts, same entry syntax as
    /// `egress_allowlist` (bare host or "*.example.com"). Hosts matching
    /// any entry are denied REGARDLESS of the allowlist (deny wins).
    egress_denylist: []u8,
    egress_allow_private_network_plaintext: bool,
    /// Sandbox network knobs ported from the reference sandbox config
    /// (network.allowUnixSockets / httpProxyPort / socksProxyPort).
    /// These are CONFIG-ONLY PLACEHOLDERS in this phase: they are parsed
    /// and validated but NOT enforced. Binding to an HTTP/SOCKS proxy
    /// and allowing unix sockets in the shell sandbox backend is a
    /// sandbox-runtime feature deferred to a later phase. Do not treat
    /// these as active controls.
    egress_allow_unix_sockets: bool,
    /// 0 means unset/disabled. Placeholder only (see above).
    egress_http_proxy_port: u16,
    /// 0 means unset/disabled. Placeholder only (see above).
    egress_socks_proxy_port: u16,
    model_context_window: usize,
    /// Did a human WRITE `model_context_window`, or is this the 200,000
    /// default above?
    ///
    /// bench-r19: the two cases have to be told apart because discovery
    /// outranks one and not the other. The window a server reports on
    /// `/v1/models` (vLLM's `max_model_len`) is better information than
    /// the built-in default -- that is the whole point of the startup
    /// probe, and without it a session on a 262,144-token endpoint
    /// compacted at the 200,000 default. It is NOT better information
    /// than a number the operator typed: someone who sets
    /// `model_context_window = 32000` for a server that advertises
    /// 262,144 is usually saying something discovery cannot see (a
    /// proxy's own ceiling, a KV-cache budget, a deliberate margin), and
    /// the documented contract for the equivalent environment variable
    /// is the same -- an explicit declaration wins. Defaults to false so
    /// every `Config` built in code keeps the discoverable behaviour;
    /// `config_parse` sets it when the key is actually present.
    model_context_window_explicit: bool = false,
    reserved_output_tokens: usize,
    reserved_reasoning_tokens: usize,
    instruction_file_cap_bytes: usize,
    instruction_total_cap_bytes: usize,
    instruction_imports_enabled: bool,
    /// How many HOPS of `@path` imports an instruction file may pull in.
    /// Documented as four; see `core/instructions.zig`'s `DiscoverOptions
    /// .import_max_depth`, which this overrides and whose comment explains
    /// why four hops is the value `4` rather than `5`.
    instruction_import_max_depth: u8,
    prompt_cache_hints_enabled: bool,
    feature_kill_switches: []u8,
    /// Preferred terminal-notification channel for long-turn completion
    /// notifications. One of: "auto", "iterm2", "iterm2_with_bell", "kitty",
    /// "ghostty", "terminal_bell", "notifications_disabled". Default "auto"
    /// preserves the current auto-detect behavior. Resolved at the notify
    /// call site via notifier.channelFromConfig.
    preferred_notif_channel: []u8,
    output_style: []u8,
    /// True only when `output_style` was named by `--output-style` on the
    /// command line, as opposed to inherited from a settings file or
    /// config.toml.
    ///
    /// The two provenances have different documented behaviour when the name
    /// resolves to no style. A settings value fails open -- output-styles,
    /// "Change your output style": "A value that doesn't match a style name
    /// exactly, such as `explanatory`, gives you the Default style." A
    /// configured name may legitimately miss: a style renamed by its
    /// frontmatter is unselectable by its file name, and a style directory
    /// that is simply not checked out yet should not stop the session.
    ///
    /// An explicit flag is the opposite case: nobody typed
    /// `--output-style investigate` wanting the default, so a miss there is a
    /// typo worth refusing over (`agent_runtime.initInternal`). Same
    /// explicit-wins-loudly split as `sandbox_explicit`.
    output_style_explicit: bool,
    append_system_prompt: []u8,
    /// `--append-subagent-system-prompt` / `--append-subagent-system-prompt-file`:
    /// "Append custom text to the end of every subagent's system prompt,
    /// nested subagents included, apart from a forked subagent, which reuses
    /// the conversation's own prompt."
    ///
    /// Deliberately its OWN field rather than folded into
    /// `append_system_prompt`: that one is read by every loop, so reusing it
    /// would put the operator's subagent rule into the main conversation's
    /// system prompt too, which is the exact half of the documented
    /// behaviour the flag excludes. Only the sub-agent spawn site
    /// (`agent_runtime.applySubagentScope`) reads this.
    append_subagent_system_prompt: []u8,
    /// Optional hard cap on how many conversation turns reach the model.
    /// 0 (the default) means "no turn-count cap": the history window is
    /// driven by the token budget in `prompt_helpers.historyWindowStart`
    /// instead. A turn count is the wrong primitive on its own -- tool
    /// results are history turns, so one agentic round of a dozen tool
    /// calls used to exhaust the old flat default of 24 and silently drop
    /// the earlier conversation while the context window sat nearly empty.
    /// Set a non-zero value only to deliberately keep the prompt shorter
    /// than the budget allows.
    ///
    /// sessions-memory-01: that token budget is what is LEFT of
    /// `BudgetPlan.input_budget` once the non-history parts of the request
    /// (system policy, tool schemas, instruction files, working context) have
    /// been measured, capped at `prompt_engine.HISTORY_BUDGET_PERCENT`. So a
    /// small `model_context_window` shrinks the conversation window instead of
    /// over-committing the request and taking a provider 413.
    max_history_turns: usize,
    /// Time-based (cache-staleness) microcompaction (compaction-10). When
    /// enabled, an aggressive tool-result clear fires once the gap since the
    /// last assistant turn crosses `time_based_mc_gap_minutes` (the server
    /// prompt-cache TTL). Default-off to match the reference's experimental
    /// gating; the per-turn age-based microcompact runs regardless.
    time_based_mc_enabled: bool = false,
    /// Gap (minutes) since the last assistant turn before the time-based
    /// microcompaction fires. 60 matches the server's 1h cache TTL.
    time_based_mc_gap_minutes: usize = 60,
    /// settings.json `skillListingMaxDescChars` -- "Cap each skill's
    /// description length in the skill listing". The per-turn awareness listing
    /// shows each skill's `description`/`when_to_use` text; this caps how many
    /// characters of that text one entry may contribute. Longer text is CUT at
    /// the cap -- the skill is never dropped and its name is always listed,
    /// because the whole point of the key is to free listing budget without
    /// losing the fact that a skill exists.
    ///
    /// 0 means unset: `skill_listing.MAX_ENTRY_CHARS` applies. Honoured by
    /// `prompt_engine.build`, which hands it to
    /// `skills.renderModelListing`. Orthogonal to the whole-listing
    /// character budget (`skill_listing_budget_fraction` below, or
    /// `SLASH_COMMAND_TOOL_CHAR_BUDGET`), which still gets the last word on
    /// how much of the capped listing fits.
    skill_listing_max_desc_chars: u32 = 0,
    /// settings.json `skillListingBudgetFraction` -- "Reserve more or less
    /// context for the skill listing". The per-turn awareness listing is
    /// capped at this share of the model's context window; over the cap,
    /// "Claude Code keeps every skill's name but drops the descriptions of
    /// the least-used skills".
    ///
    /// Documented type: "a fraction greater than `0` and at most `1`";
    /// documented default: "`0.01`, which reserves 1% of the context window",
    /// which is the value carried here so an absent key and the key written
    /// as its own default behave identically. A value outside that range
    /// leaves this default in place rather than reserving zero (or more than
    /// all) of the window; a value of the wrong JSON SHAPE is additionally
    /// named on stderr by `config_schema.reportInvalidSettingsValues`, since
    /// the lenient accessor cannot tell `"0.02"` from an absent key.
    ///
    /// Read by `prompt_engine.getCharBudget`. The
    /// `SLASH_COMMAND_TOOL_CHAR_BUDGET` env variable still wins over it --
    /// the docs offer both and a fixed character count is the more specific
    /// instruction. Orthogonal to `skill_listing_max_desc_chars`, which caps
    /// one ENTRY; this caps the whole listing.
    ///
    /// It is a CEILING on the listing, not a reserve taken off the request:
    /// `prompt_engine.build` renders the listing before it sizes the history
    /// window and charges the rendered length, and
    /// `prompt_engine.listingCharBudget` clamps the ceiling to the room the
    /// request actually has left. Raising the key therefore widens the
    /// listing without evicting conversation turns or context blocks.
    ///
    /// Trust-gated in the settings bridge, unlike
    /// `skill_listing_max_desc_chars`: it moves how much of the window the
    /// listing may occupy, and in a clone the listing's content is the
    /// clone's own `.claude/skills`. See the `repo_restricted` note in
    /// `config_parse.applySettingsJsonBridge`.
    skill_listing_budget_fraction: f64 = default_skill_listing_budget_fraction,
    /// settings.json `alwaysThinkingEnabled`: "Turn extended thinking off for
    /// every session by setting this to `false`. Thinking is on by default, so
    /// `true` changes nothing."
    ///
    /// Tri-state, and it has to be: the documented meaning of the key is
    /// carried entirely by the `false` arm, so "absent" and "false" are
    /// different wire outcomes. With a plain `bool` defaulting to false the
    /// two were indistinguishable, which is why the key could only ever be
    /// parsed and dropped -- honouring it would have turned thinking off for
    /// every run that never wrote it.
    ///
    /// Reaches the wire through `wire_limits.installAlwaysThinkingSetting`
    /// (installed from `main.zig` once the settings layers are folded in) and
    /// `wire_limits.resolveThinkingParam`: `false` sends the Messages API's
    /// `thinking.type = "disabled"` with no budget, which is NOT the same
    /// shape as `CLAUDE_CODE_DISABLE_THINKING`'s "omit the parameter". The
    /// install is process-wide so subagent turns and the compaction summary
    /// honour it too, not just the main loop.
    always_thinking_enabled: ?bool = null,
    /// config-layout-17: settings.json `autoCompactWindow` -- an explicit
    /// token-count auto-compaction target ("auto", or a raw/shorthand count
    /// like "500k" / 200000), overriding the percentage-based default
    /// threshold. 0 means "auto" (unset; the existing percent-based default
    /// in `types.BudgetPlan.CompactionThresholds` applies). Honoured by the
    /// live trigger: `prompt_engine.build` feeds it to
    /// `autocompact_threshold.effectiveContextWindow` and folds the resulting
    /// buffer threshold into the percentage gate via
    /// `prompt_engine.reconciledCompactPercent`. `--autocompact` (which sets
    /// `CLAUDE_CODE_AUTO_COMPACT_WINDOW`) overrides this value for the run.
    auto_compact_window: u32 = 0,
    /// repl-ux-missed-128/130: settings.json `autoCompactEnabled` (default
    /// true) -- whether auto-compaction is allowed to fire at all. Round-
    /// trippable via `/config`/the settings.json bridge and consulted by
    /// the proactive "Context low" footer warning (repl_render.zig) to
    /// pick the reference's "auto-compact is off · /config to turn it on"
    /// wording instead of suggesting `/compact` when it will not
    /// self-trigger. Honoured by the live trigger: when false,
    /// `prompt_engine.build` takes `compaction.withoutCompaction` instead of
    /// `maybeCompact`, so the per-turn auto path really does not fire. It
    /// does NOT disable the explicit `/compact` command, the model-initiated
    /// compact control action, or the reactive 413 recovery -- none of those
    /// are "auto-compaction" in the sense this setting names.
    auto_compact_enabled: bool = true,
    /// bench-r16: this session is running as a custom agent that carries its
    /// own system prompt (`--agent <name>` resolving to an agent file with a
    /// prompt body). Not a settings key -- `main` sets it where it resolves
    /// the `--agent` spec.
    ///
    /// Exists because the documented no-git-status-snapshot rule covers two
    /// ways of supplying the prompt and `system_prompt_override` only carries
    /// one: "If you replace the system prompt in non-interactive mode or the
    /// Agent SDK, the session starts without the snapshot", and "if you run
    /// the session with `-p` as a custom agent that has its own prompt, it
    /// also starts without the git status snapshot". An agent's prompt travels
    /// as the separate `session_system_prompt` build parameter, so without
    /// this flag `prompt_engine.gitInstructionGate` saw an unreplaced prompt
    /// and shipped the snapshot. Consumed only there, via
    /// `git_instructions.SessionShape.system_prompt_replaced`, whose other
    /// half (`non_interactive`) keeps an interactive `--agent` REPL's snapshot.
    session_agent_own_system_prompt: bool = false,
    /// config-layout-17: settings.json `includeCoAuthoredBy` (default true).
    /// Gates the `Co-Authored-By: zcode <noreply@zcode.dev>` trailer
    /// instruction the `/commit` slash command's prompt template tells the
    /// model to append (repl_commands.zig).
    include_co_authored_by: bool = true,
    /// settings.json `bashOutputMaxChars`: how much of a Bash command's
    /// output the model receives inline, and the size of the read-back window
    /// that output is captured into -- the two are sized together
    /// (code.claude.com/docs/en/tools-reference#timeout-and-output-limits).
    /// 0 (the default) means the setting is absent, and
    /// `BASH_MAX_OUTPUT_LENGTH` governs as before; any non-zero value
    /// OUTRANKS that env var. Clamped to the documented 128,000-character
    /// ceiling where it is parsed (`config_parse.applySettingsJsonBridge`).
    /// Consumed by `tools/shell.zig`'s `maxOutputLength`, reached via
    /// `tool_dispatch`'s `config_ctx`.
    bash_output_max_chars: u32 = 0,
    /// Opt-in caps on every command the model runs (Bash, Monitor), each 0 =
    /// off, each lockable by managed config. See `core/resource_limits.zig`.
    tool_limit_cpu_seconds: u64 = 0,
    tool_limit_memory_mb: u64 = 0,
    tool_limit_processes: u64 = 0,
    tool_limit_open_files: u64 = 0,
    /// settings.json `promptCacheTtl` (TOML `prompt_cache_ttl`): how long the
    /// prompt cache holds the main conversation, `"5m"` or `"1h"`. `""` (the
    /// default) is "unset", which leaves the lifetime to the environment arms
    /// and finally to the API's own five-minute default. Stored as the
    /// operator wrote it and resolved per request by
    /// `core/prompt_cache_ttl.zig`, which owns the four-step precedence chain
    /// this key sits third in.
    prompt_cache_ttl: []u8,
    /// settings.json `subagentPromptCacheTtl`: how long the prompt cache holds
    /// "the requests Claude Code makes outside the main conversation", `"5m"`
    /// or `"1h"`. `""` (the default) is "unset, so each of these requests gets
    /// its default lifetime".
    ///
    /// Deliberately a SEPARATE field from `prompt_cache_ttl` rather than a
    /// fallback for it: "this key covers the requests `promptCacheTtl`
    /// doesn't", and the point of the pair is to buy the hour-long cache write
    /// where the work is repetitive without paying the premium on every
    /// main-loop turn. It sits third in its own chain
    /// (`FORCE_PROMPT_CACHING_5M`, then
    /// `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL`, then this key, then a
    /// subagent's `experimental.cacheTtl`, then `ENABLE_PROMPT_CACHING_1H`),
    /// applied per nested request by `AgentRuntime.withSubagentCacheTtl`.
    subagent_prompt_cache_ttl: []u8,
    /// settings.json `agent`: "Run the main thread as a named subagent, so
    /// Claude Code applies that subagent's system prompt, tool restrictions,
    /// and model to your session." `""` (the default) is unset.
    ///
    /// This is the settings spelling of `--agent`, which "takes precedence
    /// over this key for one session" -- so main.zig defaults the flag from
    /// this field rather than the other way round, and everything downstream
    /// keeps reading the one `opts.agent` it always read.
    session_agent: []u8,
    /// settings.json `modelOverrides`: Anthropic model id -> provider-specific
    /// model id, applied to the `model` field of a request body and nowhere
    /// else. Empty by default. See `core/model_overrides.zig`.
    model_overrides: ModelOverrideList,
    max_tool_rounds: usize,
    /// Phase 22 (agent-loop-deep-11): per-turn USD budget ceiling. 0 (the
    /// default) disables the cap. When > 0, an agentic turn stops once its
    /// cumulative estimated spend reaches this dollar amount, with the
    /// TurnResult reporting `terminal_reason == .max_budget_usd`. Defaulted so
    /// the explicit init in `defaultConfig` need not list it.
    max_budget_usd: f64 = 0,
    /// Phase 22 (agent-loop-deep-11): cap on schema-invalid structured-output
    /// retries within a single turn. Matches the reference's
    /// MAX_STRUCTURED_OUTPUT_RETRIES default of 5. When a response schema is
    /// active and the model keeps producing output that fails validation, the
    /// turn stops after this many retries with
    /// `terminal_reason == .max_structured_output_retries`.
    max_structured_output_retries: u32 = 5,
    tool_output_artifact_threshold_bytes: usize,
    mcp_tool_bridge_enabled: bool,
    browser_bridge_enabled: bool,
    browser_bridge_port: u16,
    api_profile: []u8,
    api_role: []u8,
    api_auth_required: bool,
    api_bearer_token: []u8,
    api_oidc_issuer: []u8,
    api_oidc_audience: []u8,
    api_oidc_hs256_secret: []u8,
    api_oidc_jwks_json: []u8,
    api_oidc_jwks_file: []u8,
    api_oidc_jwks_url: []u8,
    api_oidc_jwks_cache_ttl_seconds: u32,
    update_require_signature: bool,
    update_pinned_version: []u8,
    managed_locked_keys: []u8,
    managed_config_sources: []u8,
    /// The value the managed config set for `approval_mode`, captured the
    /// moment the managed tier is merged. `approval_mode` itself is the
    /// session's live value and may be NARROWER than this (a `--permission-mode
    /// plan` under a `strict` lock is a tightening and is honoured), so the
    /// lock is never read off the live field. Empty when no managed file set
    /// the key. See `core/managed_lock.zig`.
    managed_approval_mode: []u8,
    /// The same capture for `sandbox`.
    managed_sandbox: []u8,
    /// `workspace_trust` from the managed config: the headless trust pin
    /// (`store`, `never`, `headless`, `always`). Only meaningful in a managed
    /// file -- it is a restricted key everywhere else -- and read before the
    /// load by `config_parse.peekManagedTrustPin`, because workspace trust is
    /// decided before the config exists. Empty when unset.
    workspace_trust: []u8,
    session_encryption_enabled: bool,
    /// Refuse to keep secrets (provider keys, the session key) in zcode's
    /// file store when the OS keychain cannot be used. Managed-lockable.
    keychain_require_os_backend: bool = false,
    /// Days to keep session JSONL files in the sessions dir before
    /// the startup cleanup pass deletes them. 0 disables the pass
    /// entirely (default), so the storage primitive is opt-in.
    /// Matches claude-code-main's DEFAULT_CLEANUP_PERIOD_DAYS = 30
    /// in spirit but we keep it off until the user sets it so we
    /// never silently delete sessions a user thought they could
    /// resume.
    session_retention_days: u32,
    /// Days to keep HMAC-chained audit JSONL files. 0 disables audit
    /// cleanup. Defaults to 90 days for enterprise evidence retention.
    audit_retention_days: u32,
    /// When the audit log cannot be written (disk full, permissions),
    /// refuse to run tools instead of running them unrecorded. Off by
    /// default: a write failure then warns once and the next successful
    /// write records the gap. Managed-lockable.
    audit_fail_closed: bool,
    preprocessor_enabled: bool,
    preprocessor_provider: []u8,
    preprocessor_model: []u8,
    preprocessor_base_url: []u8,
    preprocessor_max_output_tokens: usize,
    preprocessor_api_key: []u8,
    /// BCP 47 language tag or plain language name ("fr", "ja",
    /// "Spanish", "Brazilian Portuguese") the user wants the
    /// model to respond in. Empty = English / no override.
    /// Originally ported from claude-code-main/src/constants/prompts.ts
    /// getLanguageSection -- the prompt engine injects a `# Language`
    /// block (reply in <lang>) so the user doesn't have to repeat the
    /// instruction at the top of every turn. Its wording was replaced
    /// with original text on 2026-12-24 (see PROVENANCE.md).
    preferred_language: []u8,

    /// When true (the default), the audit log and OTel exporter strip
    /// prompt, response, tool-argument and tool-output bodies before
    /// writing, keeping only metadata like tool name, risk, decision,
    /// exit status, lengths and SHA-256 digests. Secrets are always
    /// redacted regardless of this flag; this widens the redaction to
    /// cover bodies as a class. `--no-session-persistence` forces it on.
    privacy_redact_prompt_bodies: bool,

    /// Per-attribute telemetry INCLUDE allowlist (analytics-10). null =
    /// default behaviour: emit every telemetry attribute. When set, only
    /// attributes whose key appears in this list are emitted; all others are
    /// dropped before the record is serialized. Mirrors claude-code-main's
    /// telemetryAttributes.ts per-attribute OTEL_METRICS_INCLUDE_* toggles,
    /// generalized to an explicit key allowlist. The backing slices are not
    /// owned by Config (deinit does not free them); a future config loader
    /// that allocates them owns their lifetime.
    telemetry_attribute_allowlist: ?[]const []const u8 = null,

    /// Per-attribute cardinality cap (analytics-10). null = unlimited. When
    /// set to N, only the first N distinct values of any single attribute key
    /// are emitted verbatim; the (N+1)-th and later distinct values are
    /// collapsed to the literal "<other>" so a hostile or high-cardinality
    /// stream cannot blow up the distinct-value space on the collector. The
    /// limit itself is the memory bound on the per-key value set.
    telemetry_cardinality_limit: ?usize = null,

    /// Tri-state auto-memory gate (memory-10). null = unset (default ON
    /// downstream), false = user opted out, true = user opted in. Mirrors
    /// claude-code-main settings.autoMemoryEnabled (paths.ts:50-53): an
    /// explicit setting wins over the default, but env overrides win over
    /// the setting (see core/memory_gate.zig isAutoMemoryEnabled). Optional
    /// so the gate can tell "user said false" apart from "user said nothing".
    auto_memory_enabled: ?bool = null,
    /// Tri-state gate for inline emoji-shortcode substitution in the prompt
    /// input. null = unset (default ON), false = user opted out. Mirrors
    /// settings.emojiCompletionEnabled, documented as turning off "both the
    /// suggestion popup and the inline replacement". Optional for the same
    /// reason `auto_memory_enabled` is: the key's whole meaning is its
    /// `false` arm, so "absent" has to stay distinguishable from "false".
    emoji_completion_enabled: ?bool = null,
    /// Tri-state gate for whether a `!` shell-mode command's output is
    /// answered by the model. null = unset (default ON, the documented
    /// default: "Claude responds to the command output automatically once
    /// it lands in the transcript"), false = add the output to context
    /// without a response. Mirrors settings.respondToBashCommands.
    respond_to_bash_commands: ?bool = null,
    /// Trusted-source override for the auto-memory directory (memory-10).
    /// Empty = compute the default ~/.zcode/memory. Supports ~/ expansion
    /// and is validated by memory_gate.validateMemoryPath before use.
    /// Mirrors settings.autoMemoryDirectory (paths.ts:179-186).
    auto_memory_directory: []u8,

    /// Tri-state auto-dream gate (background-svc-04). null = unset (default
    /// ON downstream, preserving zcode's always-on behaviour), false = user
    /// opted out, true = user opted in. Mirrors claude-code-main
    /// settings.autoDreamEnabled (config.ts:13-21): an explicit setting wins
    /// over the GrowthBook flag default. zcode has no GrowthBook, so the only
    /// inputs are this setting (off-switch) and the always-on default.
    /// Gated together with auto_memory_enabled by dream.isGateOpen.
    auto_dream_enabled: ?bool = null,
    /// Minimum wall-clock hours between automatic dream consolidation runs.
    /// 0 (or an absurd value) is treated as the default (24) by
    /// dream.minHours, matching the reference's defensive clamp
    /// (config.ts:73-93). Mirrors the GrowthBook `minHours`.
    auto_dream_min_hours: u32,
    /// Minimum sessions touched since the last consolidation before a dream is
    /// triggered. 0 (or an absurd value) is treated as the default (5) by
    /// dream.minSessions. Mirrors the GrowthBook `minSessions`.
    auto_dream_min_sessions: u32,

    /// Whether the working spinner shows a rotating usage tip while the agent
    /// works (styles-onboarding-07). Default true matches the reference's
    /// `spinnerTipsEnabled` default. When false, no spinner tip is selected or
    /// recorded (tips.getTipToShowOnSpinner short-circuits to null).
    spinner_tips_enabled: bool,
    /// Custom spinner tips supplied by the user (the reference's
    /// `spinnerTipsOverride.tips`). zcode's config is key=value, not JSON, so
    /// the list is delimited: split on newlines first, then on ';' so a
    /// single-line value works too. Each non-empty entry becomes an
    /// always-relevant, cooldown-0 tip. Empty = no custom tips.
    spinner_tips_custom: []u8,
    /// When true, the built-in tip registry is suppressed and only the custom
    /// tips are eligible on the spinner (the reference's
    /// `spinnerTipsOverride.excludeDefault`). Default false keeps the built-in
    /// tips in the rotation alongside any custom tips.
    spinner_tips_exclude_default: bool,

    /// Persisted reasoning-effort level (commands-sweep-08). One of
    /// "auto"/"low"/"medium"/"high"/"max". Mirrors the reference's
    /// userSettings.effortLevel, persisted by `/effort <level>` via
    /// config_parse.persistUserConfigField and read back on startup by
    /// core/effort_level.zig (env CLAUDE_CODE_EFFORT_LEVEL still wins over this).
    /// "auto" means "no persisted override" (the reference clears the setting on
    /// /effort auto); the runtime then falls through to the provider/model
    /// default. Default "auto".
    reasoning_effort: []u8,

    /// PROVENANCE for the field above, not a config key: true once a
    /// zcode-native layer -- any `config.toml` scope, the managed policy file,
    /// or `/config set` -- has written `reasoning_effort` through
    /// `config_parse.applyKeyValue`. False while the field holds only its
    /// built-in default or a value the settings.json bridge put there.
    ///
    /// It exists because `config_parse.resolveModelSettings` runs at the very
    /// end of `load()` (the per-model `modelSettings` map is keyed by model,
    /// and the model is not settled until every layer has merged) and has to
    /// know whether one of those later layers claimed this field. Asking the
    /// VALUE cannot answer that, and the two ways it got the answer wrong were
    /// both silent: a later layer writing the same canonical spelling the
    /// bridge had already left looked like silence, and an explicit
    /// `reasoning_effort = "auto"` is byte-identical to the untouched default.
    /// So this is tracked at the one door those layers go through instead.
    ///
    /// Deliberately NOT set by the settings.json bridge: the bridge is the
    /// layer the per-model map is allowed to beat.
    reasoning_effort_native: bool,

    /// `maxEffortLevel`: "Cap the effort level a session can use, leaving
    /// lower levels available. Any higher level runs at the cap instead,
    /// including one from `/effort`, the `/model` picker, `--effort`,
    /// `CLAUDE_CODE_EFFORT_LEVEL`, a skill's or subagent's `effort`
    /// frontmatter, or the model's own default."
    ///
    /// One of "low"/"medium"/"high"/"xhigh"/"max", or "" when unset. A "max"
    /// value "sets no cap", so it is stored as written and read as no cap by
    /// `effort_level.parseCap` -- stored rather than dropped because saying
    /// "max" is a statement ("this scope asks for no cap") and saying nothing
    /// is not. It is NOT a way to lift a cap another scope set: "when several
    /// scopes set a cap, the lowest applies", so every write to this field
    /// goes through `config_parse.mergeEffortCap`, which keeps the lowest and
    /// lets "max" through only while no real cap is in force. Default "".
    ///
    /// This is a cap, not a level: it never raises anything. It is applied
    /// after the whole precedence chain has picked a winner rather than inside
    /// it -- and, for a session that picked no level at all, per request where
    /// the effort parameter is written rather than to the session level. See
    /// `core/effort_level.zig`.
    max_effort_level: []u8,

    /// settings.json `modelSettings`: the per-model saved effort level and
    /// per-model cap, kept raw because the map is keyed by model and the
    /// active model is not settled until every layer and flag has merged.
    /// Folded into `reasoning_effort` / `max_effort_level` for the session's
    /// model by `config_parse.resolveModelSettings` at the end of `load()`.
    /// Empty by default.
    model_settings: ModelSettingsList,

    // ── wp4-cli-flags: CLI-flag-carrier fields ──────────────────────────
    //
    // The following fields exist so a CLI flag has somewhere to land at
    // parse time even though the *behavior* they drive is implemented by a
    // different parity work package (permissions / sessions / sdk). Each
    // comment below names which package reads it. wp4-cli-flags itself only
    // guarantees: the flag parses, the value ends up here unmutated, and
    // `validate()`/`init()` treat it as a normal field (default + freed).

    /// `--permission-mode <acceptEdits|auto|bypassPermissions|manual|dontAsk|plan>`
    /// (Claude Code's reference-spelled permission-mode flag). zcode's own
    /// `--approval-mode`/`approval_mode` field already drives the live
    /// approval engine end-to-end for these same reference spellings (see
    /// `permission_decision.isReferenceModeName`); this field is the
    /// separate, exactly-named carrier the "permissions" work package reads
    /// when it wires a fuller `--permission-mode`-specific experience
    /// (distinct messaging, `auto` classifier, etc). Empty = flag absent.
    permission_mode: []u8,
    /// `--allowedTools`/`--allowed-tools <tools...>`: comma-separated tool
    /// names/patterns (e.g. "Bash(git *),Edit") the "permissions" package
    /// applies as a positive allowlist for the primary session's own tool
    /// registry. Empty = flag absent (no allowlist restriction).
    allowed_tools: []u8,
    /// `--disallowedTools`/`--disallowed-tools <tools...>`: comma-separated
    /// tool names/patterns the "permissions" package denies for the primary
    /// session's own tool registry. Empty = flag absent.
    disallowed_tools: []u8,
    /// `--tools <tools...>`: comma-separated list of the built-in tools to
    /// expose at all (Claude's own wording: "" disables every tool, absent
    /// (this field empty) or the literal "default" means unrestricted).
    tools_allowlist: []u8,
    /// cli-flags-04: true once `--tools` was actually passed on the command
    /// line, even with an empty value. `tools_allowlist.len == 0` alone is
    /// ambiguous between "flag absent" (unrestricted) and `--tools ""`
    /// (disable every tool) -- this flag disambiguates the two per Claude's
    /// own documented wording for `--tools`.
    tools_flag_set: bool,
    /// `--add-dir <dir>` (repeatable): comma-separated extra directories the
    /// "permissions" package grants sandbox/tool access to for THIS
    /// invocation only, distinct from the persisted, global
    /// `core/workspace_dirs.zig` list that `/add-dir` writes. Empty = none.
    additional_directories: []u8,
    /// `--session-id <uuid>`: pins the session identifier for this run
    /// instead of the auto-generated `<epoch>-<rand>` id. Validated to look
    /// like a UUID at parse time; the "sessions" package threads it into
    /// `session/store.zig`. Empty = auto-generate as today.
    session_id: []u8,
    /// `--no-session-persistence`: when true (only valid with --print, per
    /// the reference), the "sessions" package routes session writes for
    /// this run through a no-op/in-memory backend instead of the disk store.
    no_session_persistence: bool,
    /// `--await-initialize`: when true (only valid with
    /// `--input-format stream-json`), the "sdk" package blocks the very
    /// first stdin read until an `initialize` control_request line arrives,
    /// applying its settings before the first turn runs.
    await_initialize: bool,
    /// `--permission-prompts <host|none>`: who answers permission prompts
    /// under `--print`. "host" (default) keeps today's behavior (SDK host
    /// relay / `--permission-prompt-tool`); "none" tells the "sdk" package
    /// to auto-deny any ask-tier decision instead of ever relaying it.
    /// Empty = flag absent, treated as "host".
    permission_prompts: []u8,
    /// settings.json `permissions.denyInsteadOfPrompting`: "Set this to `true`
    /// to keep a session running when nobody is there to answer a permission
    /// prompt. Claude Code denies a tool call that would otherwise wait on a
    /// prompt, and the turn continues."
    ///
    /// The session-wide sibling of `--permission-prompts none` (which the
    /// docs name as the single-run way to get the same effect), so the two
    /// share one reader: `Config.noApprovalSurface`. Scope is user/managed
    /// plus `--settings` only -- a repository cannot set it -- which
    /// `config_parse.applySettingsJsonBridge` enforces.
    ///
    /// Strictly one-way: `true` turns a would-be prompt into a recorded
    /// denial, and `false` is "the same as unset" and can never make a call
    /// that would otherwise be denied reachable.
    deny_instead_of_prompting: bool,
    /// `--allow-dangerously-skip-permissions`: distinct from
    /// `--dangerously-skip-permissions` (which zcode maps directly onto
    /// `-y/--yolo`, already fully wired). This one only *permits* bypass to
    /// be turned on later via some other gated path; it must never itself
    /// auto-approve anything. Consumed by the "permissions" package.
    allow_dangerously_skip_permissions: bool,
    /// `--verbose`/`-v` config-level default (missed-gap: the reference's
    /// own help text calls `--verbose` an "override [of] verbose mode
    /// setting from config", implying a persisted default the CLI flag
    /// overrides for one run). zcode's CLI flag already sets
    /// `CliOptions.verbose` unconditionally; this field is the persisted
    /// default it can be layered over. Default false (matches today's
    /// behavior when neither the flag nor this setting is present).
    verbose: bool,
    /// `--disable-slash-commands`: disable skills and custom `/`-prefixed
    /// commands for this run (built-ins like /help remain available).
    /// Claude's own help text names the flag after slash commands but
    /// describes it as disabling skills; both readings are carried here.
    /// No consumer wired yet (skills.zig/repl_commands.zig belong to a
    /// different parity package).
    disable_slash_commands: bool,
    /// `--system-prompt <prompt>` / `--system-prompt-file <path>`: full
    /// replacement for the default system prompt, distinct from
    /// `--append-system-prompt` (which layers on top of the default
    /// instead of replacing it). Empty = flag absent. No consumer wired yet
    /// (system_prompt.zig/prompt_helpers.zig belong to a different parity
    /// package).
    system_prompt_override: []u8,
    /// `--safe-mode`: for this run only, disable CLAUDE.md/ZCODE.md loading,
    /// `.claude`/`.zcode` skills, plugins, hooks, MCP servers, custom
    /// commands/agents, output styles, and keybindings, while leaving auth,
    /// model selection, built-in tools, and permission prompting untouched.
    /// Distinct from `--bare` (which restricts auth and disables
    /// auto-memory instead). `src/cli/args.zig` also sets the
    /// `ZCODE_SAFE_MODE`/`CLAUDE_CODE_SAFE_MODE` env-equivalent (mirroring
    /// the `--bare`/`ZCODE_SIMPLE` pattern) for child-process visibility;
    /// this field is the in-process carrier. Consulted by
    /// `core/prompt_engine.zig`'s `build()` (drops CLAUDE.md/AGENTS.md/etc
    /// instruction-file content and the skills listing, and forces the
    /// default output style) and by `main.zig` (skips enabling MCP scoped
    /// config).
    ///
    /// Hooks are gated on the env-var side instead, through
    /// `core/safe_mode.zig`, for the same reason bare mode is: the hook engine
    /// is a leaf module that does not depend on this file. See that module and
    /// `core/hooks_snapshot.zig`'s `computeGate`. Plugins, custom
    /// commands/agents, and keybindings are still ungated -- a follow-on for
    /// whichever package owns each one.
    safe_mode: bool,
    /// `--bare` / `--simple`: headless bare mode. Per the public docs
    /// ("Start faster with bare mode"), it skips auto-discovery of hooks,
    /// skills, custom commands, subagents, installed plugins, MCP servers,
    /// auto memory AND CLAUDE.md -- while STILL reading the settings files
    /// and their permission rules, so a deny (or allow) rule in
    /// `~/.claude/settings.json` applies exactly as it does without the flag.
    ///
    /// This field is the in-process carrier for the callers that already hold
    /// a `Config`: today that is `core/prompt_engine.zig`, which skips
    /// instruction-file discovery and the skills listing. The MCP half is NOT
    /// read from here any more: "only servers supplied on the command line
    /// connect" needs the scoped-config MERGE to still run (it is the only
    /// installer of `--mcp-config` and the only caller of the enterprise
    /// policy), so `mcp/client.zig`'s `loadScopedConfig` narrows the merge's
    /// SOURCES off `bare_mode.enabled()` instead of `main.zig` skipping
    /// `mcp.enableScopedConfig`. The leaf discovery modules
    /// that deliberately do not depend on this file -- `core/hooks*.zig`,
    /// `core/skills.zig`, `core/commands.zig`, `core/agents.zig`,
    /// `core/plugins.zig`, `core/memory_gate.zig` -- read the same decision
    /// through `core/bare_mode.zig`, which keys off the `ZCODE_SIMPLE`
    /// env-equivalent that `src/cli/args.zig` sets from the same flag.
    /// `core/bare_mode.zig` is the module-level contract for both halves.
    ///
    /// Set from `--bare` OR `bare_mode.enabled()` (see
    /// `applyCliFlagCarrierFields`), because an operator may export
    /// `ZCODE_SIMPLE=1` with no flag and the two carriers are required to
    /// agree -- a disagreement is a half-bare run.
    bare: bool,
    /// `--exclude-dynamic-system-prompt-sections`: "Move per-user context,
    /// such as the auto memory location, out of the system prompt and into the
    /// first user message. Improves prompt-cache reuse across different users
    /// and machines running the same task." Read by
    /// `prompt_helpers.renderDynamicSystemPolicy` (which then omits both
    /// relocated regions -- the per-machine `# Environment` lines and the
    /// auto-memory region) and by `prompt_engine.build` (which renders the
    /// same bytes onto the envelope's `per_user_context` instead, via
    /// `prompt_helpers.renderRelocatedPerUserContext`).
    ///
    /// "machines" in the documented sentence is why `cwd`, `platform`,
    /// `os_version`, `shell` and the session date move too: relocating only
    /// the memory region still leaves every machine with a different system
    /// prefix, so nothing could be shared.
    exclude_dynamic_system_prompt_sections: bool,
    /// `--brief`: enables the `SendUserMessage` tool (agent-to-user
    /// proactive messaging), which is otherwise hidden from the advertised
    /// tool set -- default OFF, matching Claude's own "Enable SendUserMessage
    /// tool for agent-to-user communication" wording. Does not affect the
    /// unrelated, pre-existing `AttachContext` file-attachment tool (that
    /// tool used to be named `Brief`; a naming collision this flag's own
    /// help text could be mistaken for, hence the callout).
    brief: bool,
    /// `--restricted`: "Restricted mode for evaluation harnesses: removes
    /// WebFetch and built-in tools that run commands or code"
    /// (cli-reference). A REMOVAL switch, not a permission mode -- the tools
    /// never reach the request, so there is nothing for the model to be
    /// refused for calling. Documented escape hatch: naming a removed tool
    /// in `--tools` keeps it. See `agent_tools.ToolRemoval` for the set and
    /// `agent_tools.RESTRICTED_REMOVED_TOOL_NAMES` for why each name is on
    /// (or off) the list.
    restricted: bool,

    /// Settings-sourced environment variables from a `[env]` table in any
    /// config layer (settings-02). Applied to spawned tools (shell, grep)
    /// with the same precedence as the rest of config: a later layer
    /// overriding `FOO` replaces the earlier value in place. Session vars
    /// (`/env set`) still win over these at spawn time. This is its own
    /// owned list (NOT a generic map field) so ownership cannot desync on
    /// realloc; each pair's `name`/`value` are freed in `deinit`. Empty by
    /// default. Mirrors EnvironmentVariablesSchema on the reference's
    /// user/project/policy settings (types.ts:333-335).
    settings_env: std.array_list.Managed(EnvPair),

    pub fn init(allocator: std.mem.Allocator) !Config {
        return .{
            .default_provider = try allocator.dupe(u8, "anthropic"),
            .default_model = try allocator.dupe(u8, "claude-opus-4-6"),
            .available_models = try allocator.dupe(u8, ""),
            .enforce_available_models = false,
            .fallback_provider = try allocator.dupe(u8, ""),
            .fallback_model = try allocator.dupe(u8, ""),
            .small_fast_model = try allocator.dupe(u8, "claude-haiku-4-5"),
            .provider_api_key = try allocator.dupe(u8, ""),
            .provider_base_url = try allocator.dupe(u8, ""),
            .local_base_url = try allocator.dupe(u8, "http://127.0.0.1:11434"),
            .fallback_provider_api_key = try allocator.dupe(u8, ""),
            .fallback_provider_base_url = try allocator.dupe(u8, ""),
            .provider_timeout_ms = 60_000,
            .provider_retry_count = 2,
            .profile = try allocator.dupe(u8, "default"),
            .approval_mode = try allocator.dupe(u8, default_approval_mode),
            .sandbox = try allocator.dupe(u8, "workspace-write"),
            .sandbox_explicit = false,
            .interactive_streaming = true,
            .intent_reprompt_enabled = true,
            .ui_fullscreen = true,
            .ui_alt_screen = true,
            .ui_spinner = true,
            .ui_thinking_summary = true,
            .ui_brief_mode = false,
            .ui_brief_body_rows = 6,
            .ui_vim_mode = false,
            .ui_auto_mode_opt_in_seen = false,
            .default_mode = try allocator.dupe(u8, ""),
            .skip_dangerous_mode_permission_prompt = false,
            .ui_idle_return_never_ask = false,
            .ui_density = try allocator.dupe(u8, "full"),
            .ui_leader_key = try allocator.dupe(u8, "ctrl+x"),
            // r3-chrome-02: the reference has no persistent top status
            // bar; false matches the 2.1.261 default look. Existing zcode
            // users who prefer the old bar can set ui_show_top_bar = true.
            .ui_show_top_bar = false,
            .ui_mouse_capture = true,
            .ui_legacy_banner = false,
            .ui_legacy_footer = false,
            .ui_legacy_transcript = false,
            .ui_show_shortcuts_panel = true,
            .ui_prompt_label = try allocator.dupe(u8, ">"),
            .ui_transcript_max_lines = 20_000,
            .ui_show_scroll_hint = true,
            .ui_bottom_margin_rows = 0,
            .ui_line_spacing = 0,
            .ui_color_enabled = true,
            .ui_theme = try allocator.dupe(u8, "dark"),
            .ui_highlight_links = true,
            .ui_highlight_paths = true,
            .ui_color_lists = true,
            .ui_highlight_code_blocks = true,
            .ui_status_show_workspace = true,
            .ui_status_show_model = true,
            .ui_status_show_safety = true,
            .ui_status_show_tokens = true,
            .ui_status_show_hint = true,
            .control_plane_url = try allocator.dupe(u8, ""),
            .control_plane_token = try allocator.dupe(u8, ""),
            .control_plane_policy_sync = false,
            .control_plane_policy_verify_hash = true,
            .control_plane_managed_settings_sync = false,
            .control_plane_managed_settings_verify_hash = true,
            .control_plane_bundle_pubkey = try allocator.dupe(u8, ""),
            .control_plane_policy_sync_required = false,
            .cloud_telemetry_opt_in = false,
            .plugin_marketplace_allowlist = try allocator.dupe(u8, ""),
            .plugin_marketplace_blocklist = try allocator.dupe(u8, ""),
            .plugin_marketplace_managed_only = false,
            .egress_allowlist = try allocator.dupe(u8, ""),
            .egress_denylist = try allocator.dupe(u8, ""),
            .egress_allow_private_network_plaintext = false,
            .egress_allow_unix_sockets = false,
            .egress_http_proxy_port = 0,
            .egress_socks_proxy_port = 0,
            .model_context_window = 200_000,
            .reserved_output_tokens = 16_384,
            .reserved_reasoning_tokens = 2_048,
            .instruction_file_cap_bytes = 65_536,
            .instruction_total_cap_bytes = 262_144,
            .instruction_imports_enabled = true,
            .instruction_import_max_depth = 4,
            .prompt_cache_hints_enabled = true,
            .feature_kill_switches = try allocator.dupe(u8, ""),
            .preferred_notif_channel = try allocator.dupe(u8, "auto"),
            .output_style = try allocator.dupe(u8, "default"),
            .output_style_explicit = false,
            .append_system_prompt = try allocator.dupe(u8, ""),
            .append_subagent_system_prompt = try allocator.dupe(u8, ""),
            .max_history_turns = 0,
            .max_tool_rounds = 30,
            .tool_output_artifact_threshold_bytes = @import("tool_artifacts.zig").DEFAULT_THRESHOLD_BYTES,
            .mcp_tool_bridge_enabled = true,
            .browser_bridge_enabled = false,
            .browser_bridge_port = 9333,
            .api_profile = try allocator.dupe(u8, ""),
            .api_role = try allocator.dupe(u8, ""),
            .api_auth_required = false,
            .api_bearer_token = try allocator.dupe(u8, ""),
            .api_oidc_issuer = try allocator.dupe(u8, ""),
            .api_oidc_audience = try allocator.dupe(u8, ""),
            .api_oidc_hs256_secret = try allocator.dupe(u8, ""),
            .api_oidc_jwks_json = try allocator.dupe(u8, ""),
            .api_oidc_jwks_file = try allocator.dupe(u8, ""),
            .api_oidc_jwks_url = try allocator.dupe(u8, ""),
            .api_oidc_jwks_cache_ttl_seconds = 3600,
            .update_require_signature = false,
            .update_pinned_version = try allocator.dupe(u8, ""),
            .managed_locked_keys = try allocator.dupe(u8, ""),
            .managed_config_sources = try allocator.dupe(u8, ""),
            .managed_approval_mode = try allocator.dupe(u8, ""),
            .managed_sandbox = try allocator.dupe(u8, ""),
            .workspace_trust = try allocator.dupe(u8, ""),
            .session_encryption_enabled = true,
            .session_retention_days = 0,
            .audit_retention_days = 90,
            .audit_fail_closed = false,
            .preprocessor_enabled = false,
            .preprocessor_provider = try allocator.dupe(u8, ""),
            .preprocessor_model = try allocator.dupe(u8, ""),
            .preprocessor_base_url = try allocator.dupe(u8, ""),
            .preprocessor_max_output_tokens = 300,
            .preprocessor_api_key = try allocator.dupe(u8, ""),
            .preferred_language = try allocator.dupe(u8, ""),
            // Bodies stay out of the audit log unless an operator opts in:
            // the session transcript is encrypted at rest, and a plaintext
            // copy of every prompt next to it would undo that.
            .privacy_redact_prompt_bodies = true,
            .auto_memory_enabled = null,
            .emoji_completion_enabled = null,
            .respond_to_bash_commands = null,
            .auto_memory_directory = try allocator.dupe(u8, ""),
            .auto_dream_enabled = null,
            .auto_dream_min_hours = 24,
            .auto_dream_min_sessions = 5,
            .spinner_tips_enabled = true,
            .spinner_tips_custom = try allocator.dupe(u8, ""),
            .spinner_tips_exclude_default = false,
            .reasoning_effort = try allocator.dupe(u8, default_reasoning_effort),
            .reasoning_effort_native = false,
            .max_effort_level = try allocator.dupe(u8, ""),
            .permission_mode = try allocator.dupe(u8, ""),
            .allowed_tools = try allocator.dupe(u8, ""),
            .disallowed_tools = try allocator.dupe(u8, ""),
            .tools_allowlist = try allocator.dupe(u8, ""),
            .tools_flag_set = false,
            .additional_directories = try allocator.dupe(u8, ""),
            .session_id = try allocator.dupe(u8, ""),
            .no_session_persistence = false,
            .await_initialize = false,
            .permission_prompts = try allocator.dupe(u8, ""),
            .deny_instead_of_prompting = false,
            .allow_dangerously_skip_permissions = false,
            .verbose = false,
            .disable_slash_commands = false,
            .system_prompt_override = try allocator.dupe(u8, ""),
            .safe_mode = false,
            .bare = false,
            .exclude_dynamic_system_prompt_sections = false,
            .brief = false,
            .restricted = false,
            .settings_env = std.array_list.Managed(EnvPair).init(allocator),
            .prompt_cache_ttl = try allocator.dupe(u8, ""),
            .subagent_prompt_cache_ttl = try allocator.dupe(u8, ""),
            .session_agent = try allocator.dupe(u8, ""),
            .model_overrides = ModelOverrideList.init(allocator),
            .model_settings = ModelSettingsList.init(allocator),
        };
    }

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        allocator.free(self.default_provider);
        allocator.free(self.default_model);
        allocator.free(self.available_models);
        allocator.free(self.fallback_provider);
        allocator.free(self.fallback_model);
        allocator.free(self.small_fast_model);
        allocator.free(self.provider_api_key);
        allocator.free(self.provider_base_url);
        allocator.free(self.local_base_url);
        allocator.free(self.fallback_provider_api_key);
        allocator.free(self.fallback_provider_base_url);
        allocator.free(self.profile);
        allocator.free(self.approval_mode);
        allocator.free(self.default_mode);
        allocator.free(self.sandbox);
        allocator.free(self.ui_density);
        allocator.free(self.ui_leader_key);
        allocator.free(self.ui_prompt_label);
        allocator.free(self.ui_theme);
        allocator.free(self.output_style);
        allocator.free(self.preferred_notif_channel);
        allocator.free(self.feature_kill_switches);
        allocator.free(self.append_system_prompt);
        allocator.free(self.append_subagent_system_prompt);
        allocator.free(self.control_plane_url);
        allocator.free(self.control_plane_token);
        allocator.free(self.control_plane_bundle_pubkey);
        allocator.free(self.plugin_marketplace_allowlist);
        allocator.free(self.plugin_marketplace_blocklist);
        allocator.free(self.egress_allowlist);
        allocator.free(self.egress_denylist);
        allocator.free(self.preprocessor_provider);
        allocator.free(self.preprocessor_model);
        allocator.free(self.preprocessor_base_url);
        allocator.free(self.preprocessor_api_key);
        allocator.free(self.preferred_language);
        allocator.free(self.api_profile);
        allocator.free(self.api_role);
        allocator.free(self.api_bearer_token);
        allocator.free(self.api_oidc_issuer);
        allocator.free(self.api_oidc_audience);
        allocator.free(self.api_oidc_hs256_secret);
        allocator.free(self.api_oidc_jwks_json);
        allocator.free(self.api_oidc_jwks_file);
        allocator.free(self.api_oidc_jwks_url);
        allocator.free(self.update_pinned_version);
        allocator.free(self.managed_locked_keys);
        allocator.free(self.managed_config_sources);
        allocator.free(self.managed_approval_mode);
        allocator.free(self.managed_sandbox);
        allocator.free(self.workspace_trust);
        allocator.free(self.auto_memory_directory);
        allocator.free(self.spinner_tips_custom);
        allocator.free(self.reasoning_effort);
        allocator.free(self.max_effort_level);
        allocator.free(self.permission_mode);
        allocator.free(self.allowed_tools);
        allocator.free(self.disallowed_tools);
        allocator.free(self.tools_allowlist);
        allocator.free(self.additional_directories);
        allocator.free(self.session_id);
        allocator.free(self.permission_prompts);
        allocator.free(self.system_prompt_override);
        allocator.free(self.prompt_cache_ttl);
        allocator.free(self.subagent_prompt_cache_ttl);
        allocator.free(self.session_agent);
        for (self.settings_env.items) |pair| {
            allocator.free(pair.name);
            allocator.free(pair.value);
        }
        self.settings_env.deinit();
        for (self.model_overrides.items) |entry| {
            allocator.free(entry.model_id);
            allocator.free(entry.provider_model_id);
        }
        self.model_overrides.deinit();
        for (self.model_settings.items) |entry| {
            allocator.free(entry.model);
            allocator.free(entry.effort_level);
            allocator.free(entry.max_effort_level);
        }
        self.model_settings.deinit();
    }

    /// Upsert a settings-sourced env var (settings-02). A later config layer
    /// overriding an existing `name` replaces its value in place (matching the
    /// scalar-key precedence: managed wins over local wins over user). New
    /// names append. Both slices are duped into `Config`'s allocator. OOM-safe
    /// ordering on replace: dupe the new value first, then free the old one,
    /// so an allocation failure leaves the old entry intact.
    pub fn upsertSettingsEnv(self: *Config, allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        for (self.settings_env.items) |*pair| {
            if (std.mem.eql(u8, pair.name, name)) {
                const next = try allocator.dupe(u8, value);
                allocator.free(pair.value);
                pair.value = next;
                return;
            }
        }
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const value_copy = try allocator.dupe(u8, value);
        errdefer allocator.free(value_copy);
        try self.settings_env.append(.{ .name = name_copy, .value = value_copy });
    }

    /// Upsert one `modelOverrides` entry. A later (higher-precedence) settings
    /// layer naming a model id already in the map replaces that id's target in
    /// place, so the two layers merge per key the way every other object-valued
    /// settings key does rather than one file's map hiding the other's. Both
    /// slices are duped into `Config`'s allocator. OOM-safe ordering on
    /// replace: the new value is duped before the old one is freed, so a
    /// failure leaves the existing entry intact.
    pub fn upsertModelOverride(
        self: *Config,
        allocator: std.mem.Allocator,
        model_id: []const u8,
        provider_model_id: []const u8,
    ) !void {
        for (self.model_overrides.items) |*entry| {
            if (!std.mem.eql(u8, entry.model_id, model_id)) continue;
            const next = try allocator.dupe(u8, provider_model_id);
            allocator.free(entry.provider_model_id);
            entry.provider_model_id = next;
            return;
        }
        const id_copy = try allocator.dupe(u8, model_id);
        errdefer allocator.free(id_copy);
        const target_copy = try allocator.dupe(u8, provider_model_id);
        errdefer allocator.free(target_copy);
        try self.model_overrides.append(.{
            .model_id = id_copy,
            .provider_model_id = target_copy,
        });
    }

    /// Find, or create empty, this model's `modelSettings` entry and return a
    /// pointer to it, so a settings scope can merge its own fields into the
    /// entry the scopes below it already started. Merging per model is what
    /// lets a user-scope map and a project-scope one that name different
    /// models both apply, the same way `upsertModelOverride` merges that map.
    ///
    /// The pointer is invalidated by the next call (the backing list may
    /// reallocate), so callers write through it before asking for another.
    pub fn modelSettingEntry(
        self: *Config,
        allocator: std.mem.Allocator,
        model: []const u8,
    ) !*ModelSetting {
        for (self.model_settings.items) |*entry| {
            if (std.mem.eql(u8, entry.model, model)) return entry;
        }
        const model_copy = try allocator.dupe(u8, model);
        errdefer allocator.free(model_copy);
        const effort_copy = try allocator.dupe(u8, "");
        errdefer allocator.free(effort_copy);
        const cap_copy = try allocator.dupe(u8, "");
        errdefer allocator.free(cap_copy);
        try self.model_settings.append(.{
            .model = model_copy,
            .effort_level = effort_copy,
            .max_effort_level = cap_copy,
        });
        return &self.model_settings.items[self.model_settings.items.len - 1];
    }

    /// This model's `modelSettings` entry, or null when no scope named it.
    /// Borrowed; owned by `Config`.
    pub fn modelSetting(self: *const Config, model: []const u8) ?*const ModelSetting {
        for (self.model_settings.items) |*entry| {
            if (std.mem.eql(u8, entry.model, model)) return entry;
        }
        return null;
    }

    /// Look up a settings-sourced env var value by name. Returns null when
    /// unset. Borrowed slice owned by `Config`.
    pub fn getSettingsEnv(self: *const Config, name: []const u8) ?[]const u8 {
        for (self.settings_env.items) |pair| {
            if (std.mem.eql(u8, pair.name, name)) return pair.value;
        }
        return null;
    }

    /// Does this session have anywhere to send a permission prompt?
    ///
    /// False means "a call that would prompt is denied instead", which the
    /// public docs describe in two places with one behaviour:
    ///
    ///   * `--permission-prompts none` (headless, "Turn off permission
    ///     prompts in unattended runs"): "your run doesn't consult the host
    ///     or wait on it. Anything that would prompt is denied unless a
    ///     `PermissionRequest` hook allows it";
    ///   * `permissions.denyInsteadOfPrompting` (settings-reference): the
    ///     same refusal, for every session kind rather than one `-p` run,
    ///     and explicitly including the permission HOSTS -- "Claude Code
    ///     doesn't ask your `canUseTool` callback or
    ///     `--permission-prompt-tool`."
    ///
    /// Both are OR-ed here so there is exactly one predicate the approval
    /// gate consults, and so neither can ever widen what the other refused:
    /// this answers "no approver" or "the configured approver", never "allow".
    pub fn noApprovalSurface(self: *const Config) bool {
        if (self.deny_instead_of_prompting) return true;
        return std.mem.eql(u8, self.permission_prompts, "none");
    }

    pub fn validate(self: *const Config) !void {
        if (self.default_provider.len == 0) return error.InvalidProvider;
        if (self.default_model.len == 0) return error.InvalidModel;
        if (self.model_context_window == 0) return error.InvalidModelContextWindow;
        if (self.reserved_output_tokens > self.model_context_window) return error.InvalidReservedOutput;
        if (self.reserved_reasoning_tokens > self.model_context_window) return error.InvalidReservedReasoning;
        if (self.reserved_output_tokens + self.reserved_reasoning_tokens > self.model_context_window) return error.InvalidReservedOutput;
        // max_history_turns = 0 is valid and is the default: it means "no
        // turn-count cap, the token budget is the window" (see
        // prompt_helpers.historyWindowStart). Rejecting 0 used to make the
        // flat 24-turn cap impossible to opt out of.
        if (self.max_tool_rounds == 0) return error.InvalidMaxToolRounds;
        if (self.instruction_file_cap_bytes == 0) return error.InvalidInstructionFileCap;
        if (self.provider_timeout_ms == 0) return error.InvalidProviderTimeout;
        if (self.provider_retry_count == 0) return error.InvalidProviderRetryCount;
        if (!isKnownUiDensity(self.ui_density)) return error.InvalidUiDensity;
        if (self.ui_leader_key.len == 0) return error.InvalidLeaderKey;
        if (self.ui_prompt_label.len == 0) return error.InvalidPromptLabel;
        if (ui_theme.parseThemeSetting(self.ui_theme) == null) return error.InvalidTheme;
        if (self.output_style.len == 0) return error.InvalidOutputStyle;
        if (self.instruction_total_cap_bytes == 0 or self.instruction_total_cap_bytes < self.instruction_file_cap_bytes) {
            return error.InvalidInstructionTotalCap;
        }
        if (self.instruction_import_max_depth == 0) return error.InvalidInstructionImportDepth;
        if (self.control_plane_policy_sync and self.control_plane_url.len == 0) {
            return error.InvalidControlPlaneUrl;
        }
        if (self.control_plane_managed_settings_sync and self.control_plane_url.len == 0) {
            return error.InvalidControlPlaneUrl;
        }
        if (!isValidEgressAllowlist(self.egress_allowlist)) return error.InvalidEgressAllowlist;
        // The deny list shares the allowlist entry syntax (bare host or
        // "*.example.com"); reuse the same validator.
        if (!isValidEgressAllowlist(self.egress_denylist)) return error.InvalidEgressDenylist;
        if (self.api_profile.len > 0 and !isKnownApiProfile(self.api_profile)) return error.InvalidApiProfile;
        if (self.api_role.len > 0 and !isKnownApiRole(self.api_role)) return error.InvalidApiRole;
        const api_oidc_any =
            self.api_oidc_issuer.len > 0 or
            self.api_oidc_audience.len > 0 or
            self.api_oidc_hs256_secret.len > 0 or
            self.api_oidc_jwks_json.len > 0 or
            self.api_oidc_jwks_file.len > 0 or
            self.api_oidc_jwks_url.len > 0;
        const api_oidc_complete =
            self.api_oidc_issuer.len > 0 and
            self.api_oidc_audience.len > 0 and
            (self.api_oidc_hs256_secret.len > 0 or
                self.api_oidc_jwks_json.len > 0 or
                self.api_oidc_jwks_file.len > 0 or
                self.api_oidc_jwks_url.len > 0);
        if (api_oidc_any and !api_oidc_complete) return error.InvalidApiOidcConfig;
        if (self.api_oidc_jwks_url.len > 0 and !isValidSecureOrLoopbackUrl(self.api_oidc_jwks_url)) {
            return error.InvalidApiOidcConfig;
        }
        if (self.api_auth_required and self.api_bearer_token.len == 0 and !api_oidc_complete) {
            return error.InvalidApiAuthConfig;
        }
        if (self.preprocessor_enabled) {
            if (self.preprocessor_provider.len == 0) return error.InvalidPreprocessorProvider;
            if (self.preprocessor_model.len == 0) return error.InvalidPreprocessorModel;
            // Previously only checked non-empty. A typo like
            // `--preprocessor --preprocessor-provider ollma` (should
            // be "ollama") silently fell through to runtime where
            // the preprocessor warn-logged "UnsupportedProvider" and
            // continued WITHOUT the user's explicitly-requested
            // feature. Catch unknown provider names up front.
            if (!isKnownProvider(self.preprocessor_provider)) return error.InvalidPreprocessorProvider;
        }

        // Provider name validation.
        if (!isKnownProvider(self.default_provider)) return error.InvalidProvider;

        // Sandbox profile validation.
        if (self.sandbox.len > 0 and !isKnownSandboxProfile(self.sandbox)) return error.InvalidSandboxProfile;

        // Approval mode validation.
        if (self.approval_mode.len > 0 and !isKnownApprovalMode(self.approval_mode)) return error.InvalidApprovalMode;

        // Range warnings (soft validation - log but do not block).
        if (self.provider_timeout_ms < 5_000) {
            std.log.warn("config: provider_timeout_ms ({d}) is very low, consider >= 5000", .{self.provider_timeout_ms});
        }
        if (self.provider_timeout_ms > 300_000) {
            std.log.warn("config: provider_timeout_ms ({d}) is very high, consider <= 300000", .{self.provider_timeout_ms});
        }
        if (self.provider_retry_count > 10) {
            std.log.warn("config: provider_retry_count ({d}) is very high, consider <= 10", .{self.provider_retry_count});
        }
    }

    fn isKnownProvider(name: []const u8) bool {
        for (known_providers) |k| {
            if (std.mem.eql(u8, name, k)) return true;
        }
        return false;
    }

    pub fn isKnownSandboxProfile(name: []const u8) bool {
        const known = [_][]const u8{
            "workspace-write", "read-only", "no-network", "danger-full-access", "none",
        };
        for (known) |k| {
            // Case-insensitive: accept `DANGER-FULL-ACCESS` from a
            // user who copy-pasted from a shell transcript that
            // upcased it. Downstream consumers compare against the
            // canonical lowercase form, so applyCliOverrides /
            // merge path normalizes on assignment via normalizeAscii.
            if (std.ascii.eqlIgnoreCase(name, k)) return true;
        }
        return false;
    }

    pub fn isKnownApprovalMode(name: []const u8) bool {
        // `default` is the reference's BASELINE mode name ("Manual mode ...
        // appears as `default` in SDK options and settings"), which
        // `permission_decision.isReferenceModeName` deliberately excludes so
        // that "did the user name a reference mode explicitly?" stays
        // answerable. It is still a perfectly valid value to hold -- it is
        // what `config_parse.applyHeadlessManualDefault` installs for a
        // `--print` run and what `permissions.defaultMode: "default"` means
        // -- so the validator has to know it.
        const known = [_][]const u8{ "tiered-auto", "manual", "strict", "default" };
        for (known) |k| {
            if (std.ascii.eqlIgnoreCase(name, k)) return true;
        }
        // cli-flags-01: Claude Code's own reference-spelled permission modes
        // (acceptEdits, plan, bypassPermissions/bypass, dontAsk/dont-ask) are
        // already fully implemented end-to-end by permission_decision.zig +
        // approval.zig (see approval.evaluate's isReferenceModeName branch) --
        // this validator was simply never told about them, so a perfectly
        // functional `--approval-mode acceptEdits` was rejected at startup.
        return permission_decision.isReferenceModeName(name);
    }

    fn isKnownUiDensity(name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(name, "full") or std.ascii.eqlIgnoreCase(name, "clean");
    }

    fn isKnownApiProfile(name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(name, "read-only") or
            std.ascii.eqlIgnoreCase(name, "readonly") or
            std.ascii.eqlIgnoreCase(name, "editor") or
            std.ascii.eqlIgnoreCase(name, "full");
    }

    fn isKnownApiRole(name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(name, "none") or
            std.ascii.eqlIgnoreCase(name, "viewer") or
            std.ascii.eqlIgnoreCase(name, "auditor") or
            std.ascii.eqlIgnoreCase(name, "editor") or
            std.ascii.eqlIgnoreCase(name, "owner");
    }

    fn isValidEgressAllowlist(value: []const u8) bool {
        var it = std.mem.splitScalar(u8, value, ',');
        while (it.next()) |raw_entry| {
            const entry = std.mem.trim(u8, raw_entry, " \t\r\n");
            if (entry.len == 0) continue;
            if (std.mem.indexOf(u8, entry, "://") != null) return false;
            if (std.mem.indexOfScalar(u8, entry, '/') != null) return false;
            if (std.mem.eql(u8, entry, "*.")) return false;
        }
        return true;
    }

    fn isValidSecureOrLoopbackUrl(value: []const u8) bool {
        if (std.ascii.startsWithIgnoreCase(value, "https://")) return true;
        if (!std.ascii.startsWithIgnoreCase(value, "http://")) return false;
        const rest = value["http://".len..];
        const host = if (std.mem.startsWith(u8, rest, "["))
            rest[0 .. (std.mem.indexOfScalar(u8, rest, ']') orelse return false) + 1]
        else
            rest[0..(std.mem.indexOfAny(u8, rest, ":/") orelse rest.len)];
        return std.ascii.eqlIgnoreCase(host, "localhost") or
            std.mem.eql(u8, host, "127.0.0.1") or
            std.mem.eql(u8, host, "[::1]");
    }

    pub fn isManagedLocked(self: *const Config, key: []const u8) bool {
        var it = std.mem.splitScalar(u8, self.managed_locked_keys, ',');
        while (it.next()) |raw| {
            const entry = std.mem.trim(u8, raw, " \t\r\n");
            if (std.mem.eql(u8, entry, key)) return true;
        }
        return false;
    }

    pub fn setOwnedString(_: *Config, allocator: std.mem.Allocator, target: *[]u8, value: []const u8) !void {
        const next = try allocator.dupe(u8, value);
        allocator.free(target.*);
        target.* = next;
    }

    /// Render all config fields as a formatted text dump for `/config`.
    /// Groups fields by prefix (provider, ui, etc.) with one field per
    /// line in `key = value` format. Sensitive fields (api_key, token)
    /// are masked. Caller owns the returned slice.
    pub fn renderAll(self: *const Config, allocator: std.mem.Allocator) ![]u8 {
        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        const w = out.writer();

        const groups = [_]struct { label: []const u8, prefix: []const u8 }{
            .{ .label = "Provider", .prefix = "default_" },
            .{ .label = "Provider", .prefix = "provider_" },
            .{ .label = "Provider", .prefix = "fallback_" },
            .{ .label = "Provider", .prefix = "local_" },
            .{ .label = "Model", .prefix = "model_" },
            .{ .label = "Model", .prefix = "reserved_" },
            .{ .label = "Model", .prefix = "available_" },
            .{ .label = "UI", .prefix = "ui_" },
            .{ .label = "Approval", .prefix = "approval_" },
            .{ .label = "Approval", .prefix = "sandbox" },
            .{ .label = "Session", .prefix = "session_" },
            .{ .label = "Session", .prefix = "audit_" },
            .{ .label = "Session", .prefix = "max_" },
            .{ .label = "Instructions", .prefix = "instruction_" },
            .{ .label = "Instructions", .prefix = "prompt_cache" },
            .{ .label = "Preprocessor", .prefix = "preprocessor_" },
            .{ .label = "Advanced", .prefix = "control_plane_" },
            .{ .label = "Advanced", .prefix = "cloud_" },
            .{ .label = "Advanced", .prefix = "egress_" },
            .{ .label = "Update", .prefix = "update_" },
            .{ .label = "API", .prefix = "api_" },
            .{ .label = "Advanced", .prefix = "mcp_" },
            .{ .label = "Advanced", .prefix = "browser_" },
        };

        var last_group: []const u8 = "";
        for (groups) |group| {
            const info = @typeInfo(Config).@"struct";
            inline for (info.field_names, info.field_types) |field_name, field_type| {
                if (std.mem.startsWith(u8, field_name, group.prefix)) {
                    if (!std.mem.eql(u8, last_group, group.label)) {
                        if (last_group.len > 0) try w.writeByte('\n');
                        try w.print("# {s}\n", .{group.label});
                        last_group = group.label;
                    }
                    try writeFieldLine(w, self, field_name, field_type);
                }
            }
        }

        // Catch fields not matched by any group prefix
        const all_info = @typeInfo(Config).@"struct";
        inline for (all_info.field_names, all_info.field_types) |field_name, field_type| {
            var matched = false;
            for (groups) |group| {
                if (std.mem.startsWith(u8, field_name, group.prefix)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                try writeFieldLine(w, self, field_name, field_type);
            }
        }

        return out.toOwnedSlice();
    }

    fn writeFieldLine(w: anytype, self: *const Config, comptime name: []const u8, comptime T: type) !void {
        const is_sensitive = std.mem.indexOf(u8, name, "api_key") != null or
            std.mem.indexOf(u8, name, "token") != null or
            std.mem.indexOf(u8, name, "secret") != null;
        if (T == []u8) {
            const val = @field(self, name);
            if (is_sensitive and val.len > 0) {
                try w.print("  {s} = ***\n", .{name});
            } else {
                try w.print("  {s} = {s}\n", .{ name, if (val.len == 0) "(empty)" else val });
            }
        } else if (T == bool) {
            try w.print("  {s} = {}\n", .{ name, @field(self, name) });
        } else if (T == u8 or T == u16 or T == u32 or T == usize) {
            try w.print("  {s} = {d}\n", .{ name, @field(self, name) });
        }
    }

    /// Look up a single config field by name and return its value as a string.
    /// Returns null if the field name is not recognized.
    pub fn getFieldValue(self: *const Config, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        const info = @typeInfo(Config).@"struct";
        inline for (info.field_names, info.field_types) |fname, ftype| {
            if (std.mem.eql(u8, key, fname)) {
                const is_sensitive = std.mem.indexOf(u8, fname, "api_key") != null or
                    std.mem.indexOf(u8, fname, "token") != null or
                    std.mem.indexOf(u8, fname, "secret") != null;
                if (ftype == []u8) {
                    const val = @field(self, fname);
                    if (is_sensitive and val.len > 0) return try allocator.dupe(u8, "***");
                    return try allocator.dupe(u8, if (val.len == 0) "(empty)" else val);
                } else if (ftype == bool) {
                    return try std.fmt.allocPrint(allocator, "{}", .{@field(self, fname)});
                } else if (ftype == ?bool) {
                    // Tri-state config field (e.g. auto_memory_enabled): show
                    // the user's explicit choice, or "(unset)" when null so a
                    // "default applies" state reads differently from false.
                    const v = @field(self, fname);
                    return try allocator.dupe(u8, if (v) |b| (if (b) "true" else "false") else "(unset)");
                } else if (ftype == ?usize) {
                    // Optional numeric config field (e.g.
                    // telemetry_cardinality_limit): "(unset)" when null so an
                    // unbounded default reads differently from an explicit 0.
                    const v = @field(self, fname);
                    return if (v) |n| try std.fmt.allocPrint(allocator, "{d}", .{n}) else try allocator.dupe(u8, "(unset)");
                } else if (ftype == ?[]const []const u8) {
                    // Optional string-list config field (e.g.
                    // telemetry_attribute_allowlist): render as a comma-joined
                    // list, or "(unset)" when null so "no allowlist" reads
                    // differently from "empty allowlist".
                    const v = @field(self, fname) orelse return try allocator.dupe(u8, "(unset)");
                    var buf: std.ArrayListUnmanaged(u8) = .empty;
                    defer buf.deinit(allocator);
                    for (v, 0..) |item, i| {
                        if (i != 0) try buf.appendSlice(allocator, ", ");
                        try buf.appendSlice(allocator, item);
                    }
                    return try buf.toOwnedSlice(allocator);
                } else if (ftype == std.array_list.Managed(EnvPair)) {
                    // Settings-sourced env (settings-02): render as a
                    // comma-joined NAME=value list, or "(empty)" when none.
                    const list = @field(self, fname);
                    if (list.items.len == 0) return try allocator.dupe(u8, "(empty)");
                    var buf: std.ArrayListUnmanaged(u8) = .empty;
                    defer buf.deinit(allocator);
                    for (list.items, 0..) |pair, i| {
                        if (i != 0) try buf.appendSlice(allocator, ", ");
                        try buf.appendSlice(allocator, pair.name);
                        try buf.append(allocator, '=');
                        try buf.appendSlice(allocator, pair.value);
                    }
                    return try buf.toOwnedSlice(allocator);
                } else if (ftype == ModelOverrideList) {
                    // `modelOverrides`: render as a comma-joined
                    // `<model id> -> <provider id>` list, or "(empty)" when
                    // none, so `/config` shows which routing is in force
                    // rather than a pointer.
                    const list = @field(self, fname);
                    if (list.items.len == 0) return try allocator.dupe(u8, "(empty)");
                    var buf: std.ArrayListUnmanaged(u8) = .empty;
                    defer buf.deinit(allocator);
                    for (list.items, 0..) |entry, i| {
                        if (i != 0) try buf.appendSlice(allocator, ", ");
                        try buf.appendSlice(allocator, entry.model_id);
                        try buf.appendSlice(allocator, " -> ");
                        try buf.appendSlice(allocator, entry.provider_model_id);
                    }
                    return try buf.toOwnedSlice(allocator);
                } else if (ftype == ModelSettingsList) {
                    // `modelSettings`: render each model's saved level and cap
                    // as `<model>: level=<l> max=<m>`, or "(empty)" when no
                    // scope named one, so `/config` shows which per-model
                    // level and cap are in force rather than a pointer.
                    const list = @field(self, fname);
                    if (list.items.len == 0) return try allocator.dupe(u8, "(empty)");
                    var buf: std.ArrayListUnmanaged(u8) = .empty;
                    defer buf.deinit(allocator);
                    for (list.items, 0..) |entry, i| {
                        if (i != 0) try buf.appendSlice(allocator, ", ");
                        try buf.appendSlice(allocator, entry.model);
                        try buf.appendSlice(allocator, ": level=");
                        try buf.appendSlice(allocator, if (entry.effort_level.len == 0) "(unset)" else entry.effort_level);
                        try buf.appendSlice(allocator, " max=");
                        try buf.appendSlice(allocator, if (entry.max_effort_level.len == 0) "(unset)" else entry.max_effort_level);
                    }
                    return try buf.toOwnedSlice(allocator);
                } else {
                    return try std.fmt.allocPrint(allocator, "{d}", .{@field(self, fname)});
                }
            }
        }
        return null;
    }
};

pub const LoadedConfig = struct {
    config: Config,
    paths: paths.PathSet,
    workspace_config_path: []u8,
    user_config_found: bool,
    workspace_config_found: bool,
    /// Dangerous keys found across the managed file + drop-ins (settings-03).
    /// null when no managed file was applied. main.zig consults this for the
    /// accept/reject approval gate before starting the REPL.
    managed_dangerous: ?managed_security.DangerousSummary = null,

    pub fn deinit(self: *LoadedConfig, allocator: std.mem.Allocator) void {
        self.config.deinit(allocator);
        self.paths.deinit(allocator);
        allocator.free(self.workspace_config_path);
        if (self.managed_dangerous) |*d| d.deinit();
    }
};

// ---------------------------------------------------------------------------
// Tests -- validation / data-model tests stay here; parsing tests moved to
// config_parse.zig.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "validate rejects invalid token reservations" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    cfg.model_context_window = 100;
    cfg.reserved_output_tokens = 101;
    try testing.expectError(error.InvalidReservedOutput, cfg.validate());
}

test "validate rejects enabled policy sync without URL" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    cfg.control_plane_policy_sync = true;
    try testing.expectError(error.InvalidControlPlaneUrl, cfg.validate());
}

test "validate rejects enabled managed settings sync without URL" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    cfg.control_plane_managed_settings_sync = true;
    try testing.expectError(error.InvalidControlPlaneUrl, cfg.validate());
}

test "validate rejects invalid API profile and role" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    try cfg.setOwnedString(allocator, &cfg.api_profile, "admin");
    try testing.expectError(error.InvalidApiProfile, cfg.validate());

    try cfg.setOwnedString(allocator, &cfg.api_profile, "full");
    try cfg.setOwnedString(allocator, &cfg.api_role, "superuser");
    try testing.expectError(error.InvalidApiRole, cfg.validate());
}

test "validate requires API auth material when API auth is enabled" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    cfg.api_auth_required = true;
    try testing.expectError(error.InvalidApiAuthConfig, cfg.validate());

    try cfg.setOwnedString(allocator, &cfg.api_bearer_token, "secret");
    try cfg.validate();
}

test "validate requires complete API OIDC settings" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    try cfg.setOwnedString(allocator, &cfg.api_oidc_issuer, "https://issuer.example");
    try testing.expectError(error.InvalidApiOidcConfig, cfg.validate());

    try cfg.setOwnedString(allocator, &cfg.api_oidc_audience, "zcode");
    try cfg.setOwnedString(allocator, &cfg.api_oidc_hs256_secret, "shared-secret");
    try cfg.validate();

    try cfg.setOwnedString(allocator, &cfg.api_oidc_hs256_secret, "");
    try cfg.setOwnedString(allocator, &cfg.api_oidc_jwks_file, "/etc/zcode/oidc-jwks.json");
    try cfg.validate();

    try cfg.setOwnedString(allocator, &cfg.api_oidc_jwks_file, "");
    try cfg.setOwnedString(allocator, &cfg.api_oidc_jwks_url, "https://issuer.example/.well-known/jwks.json");
    try cfg.validate();

    try cfg.setOwnedString(allocator, &cfg.api_oidc_jwks_url, "http://issuer.example/.well-known/jwks.json");
    try testing.expectError(error.InvalidApiOidcConfig, cfg.validate());
}

test "validate rejects malformed egress allowlist entries" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    try cfg.setOwnedString(allocator, &cfg.egress_allowlist, "https://api.example.com");
    try testing.expectError(error.InvalidEgressAllowlist, cfg.validate());

    try cfg.setOwnedString(allocator, &cfg.egress_allowlist, "api.openai.com,*.anthropic.com");
    try cfg.validate();
}

test "validate rejects malformed egress denylist entries" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    // Scheme in a denylist entry is malformed (same rule as allowlist).
    try cfg.setOwnedString(allocator, &cfg.egress_denylist, "https://evil.com");
    try testing.expectError(error.InvalidEgressDenylist, cfg.validate());

    // A path in a denylist entry is malformed.
    try cfg.setOwnedString(allocator, &cfg.egress_denylist, "evil.com/path");
    try testing.expectError(error.InvalidEgressDenylist, cfg.validate());

    // Well-formed denylist passes.
    try cfg.setOwnedString(allocator, &cfg.egress_denylist, "evil.com,*.bad.example");
    try cfg.validate();
}

test "validate rejects zero instruction import depth" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    cfg.instruction_import_max_depth = 0;
    try testing.expectError(error.InvalidInstructionImportDepth, cfg.validate());
}

test "validate accepts valid default config" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    try cfg.validate();
}

test "validate accepts every Claude Code reference permission-mode spelling (cli-flags-01)" {
    const allocator = testing.allocator;
    const reference_modes = [_][]const u8{
        "acceptEdits", "accept-edits", "plan",   "bypassPermissions", "bypass", "dontAsk", "dont-ask",
        // zcode's own legacy modes must keep validating too.
        "tiered-auto", "manual",       "strict",
    };
    for (reference_modes) |mode| {
        var cfg = try Config.init(allocator);
        defer cfg.deinit(allocator);
        allocator.free(cfg.approval_mode);
        cfg.approval_mode = try allocator.dupe(u8, mode);
        cfg.validate() catch |err| {
            std.debug.print("approval_mode '{s}' unexpectedly failed validate(): {s}\n", .{ mode, @errorName(err) });
            return err;
        };
    }
}

test "validate rejects an approval_mode that is neither a zcode mode nor a reference mode" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);
    allocator.free(cfg.approval_mode);
    cfg.approval_mode = try allocator.dupe(u8, "not-a-real-mode");
    try testing.expectError(error.InvalidApprovalMode, cfg.validate());
}

test "bench-r7: noApprovalSurface is true for either documented switch and one-way in both" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    // Nothing set: a prompt still has somewhere to go (the stdin gate, the
    // SDK host relay, or `--permission-prompt-tool`).
    try testing.expect(!cfg.deny_instead_of_prompting);
    try testing.expect(!cfg.noApprovalSurface());

    // `--permission-prompts host` is the documented default and the flag's
    // other spelling; neither removes the approver.
    try cfg.setOwnedString(allocator, &cfg.permission_prompts, "host");
    try testing.expect(!cfg.noApprovalSurface());

    // `--permission-prompts none`: one headless run with nobody to ask.
    try cfg.setOwnedString(allocator, &cfg.permission_prompts, "none");
    try testing.expect(cfg.noApprovalSurface());

    // `permissions.denyInsteadOfPrompting`: the same refusal for every
    // session kind. Crucially it cannot be UNDONE by the flag's permissive
    // spellings -- "false: the same as unset", never "ask after all".
    try cfg.setOwnedString(allocator, &cfg.permission_prompts, "host");
    cfg.deny_instead_of_prompting = true;
    try testing.expect(cfg.noApprovalSurface());
    try cfg.setOwnedString(allocator, &cfg.permission_prompts, "");
    try testing.expect(cfg.noApprovalSurface());

    // And the key's own `false` is inert, not a grant: with the flag on,
    // turning the key off leaves the run without an approver.
    cfg.deny_instead_of_prompting = false;
    try cfg.setOwnedString(allocator, &cfg.permission_prompts, "none");
    try testing.expect(cfg.noApprovalSurface());
}

test "init sets empty defaults for the new CLI-flag-carrier fields" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    try testing.expectEqualStrings("", cfg.permission_mode);
    try testing.expectEqualStrings("", cfg.allowed_tools);
    try testing.expectEqualStrings("", cfg.disallowed_tools);
    try testing.expectEqualStrings("", cfg.tools_allowlist);
    try testing.expect(!cfg.tools_flag_set);
    try testing.expectEqualStrings("", cfg.additional_directories);
    try testing.expectEqualStrings("", cfg.session_id);
    try testing.expectEqualStrings("", cfg.permission_prompts);
    try testing.expect(!cfg.no_session_persistence);
    try testing.expect(!cfg.await_initialize);
    try testing.expect(!cfg.allow_dangerously_skip_permissions);
    try testing.expect(!cfg.verbose);
    try testing.expect(!cfg.disable_slash_commands);
    try testing.expectEqualStrings("", cfg.system_prompt_override);
    try testing.expect(!cfg.safe_mode);
    try testing.expect(!cfg.brief);

    // Every field is independently freeable without touching the others.
    try cfg.validate();
}

test "validate rejects empty provider" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    allocator.free(cfg.default_provider);
    cfg.default_provider = try allocator.dupe(u8, "");
    try testing.expectError(error.InvalidProvider, cfg.validate());
}

test "validate rejects empty model" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    allocator.free(cfg.default_model);
    cfg.default_model = try allocator.dupe(u8, "");
    try testing.expectError(error.InvalidModel, cfg.validate());
}

test "validate rejects zero context window" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    cfg.model_context_window = 0;
    try testing.expectError(error.InvalidModelContextWindow, cfg.validate());
}

test "setOwnedString frees previous value" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    try cfg.setOwnedString(allocator, &cfg.default_provider, "anthropic");
    try testing.expectEqualStrings("anthropic", cfg.default_provider);
}

test "validate rejects enabled preprocessor without provider" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    cfg.preprocessor_enabled = true;
    try testing.expectError(error.InvalidPreprocessorProvider, cfg.validate());
}

test "validate rejects enabled preprocessor without model" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    cfg.preprocessor_enabled = true;
    allocator.free(cfg.preprocessor_provider);
    cfg.preprocessor_provider = try allocator.dupe(u8, "openai");
    try testing.expectError(error.InvalidPreprocessorModel, cfg.validate());
}

test "validate accepts enabled preprocessor with provider and model" {
    const allocator = testing.allocator;
    var cfg = try Config.init(allocator);
    defer cfg.deinit(allocator);

    cfg.preprocessor_enabled = true;
    allocator.free(cfg.preprocessor_provider);
    cfg.preprocessor_provider = try allocator.dupe(u8, "openai");
    allocator.free(cfg.preprocessor_model);
    cfg.preprocessor_model = try allocator.dupe(u8, "gpt-4.1-mini");
    try cfg.validate();
}
