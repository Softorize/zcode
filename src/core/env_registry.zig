const std = @import("std");

/// One documented environment variable zcode reads.
pub const EnvEntry = struct {
    name: []const u8,
    category: Category,
    description: []const u8,
    sensitive: bool,

    pub const Category = enum {
        provider_key,
        provider_endpoint,
        zcode_config,
        xdg,
        system,

        pub fn label(self: Category) []const u8 {
            return switch (self) {
                .provider_key => "provider API keys",
                .provider_endpoint => "provider endpoints",
                .zcode_config => "zcode config",
                .xdg => "XDG base dirs",
                .system => "system",
            };
        }
    };
};

/// Authoritative list of env vars zcode reads. Keeping it here rather
/// than scanning source at runtime means users always get the same
/// list regardless of code path; adding a new env lookup should be
/// accompanied by a new entry here so `/env` and `--list-env` stay
/// accurate.
pub const entries = [_]EnvEntry{
    // ── Provider API keys (sensitive) ─────────────────────────────
    .{ .name = "OPENAI_API_KEY", .category = .provider_key, .description = "OpenAI SDK key", .sensitive = true },
    .{ .name = "ANTHROPIC_API_KEY", .category = .provider_key, .description = "Anthropic SDK key", .sensitive = true },
    .{ .name = "GEMINI_API_KEY", .category = .provider_key, .description = "Google Gemini key", .sensitive = true },
    .{ .name = "DEEPSEEK_API_KEY", .category = .provider_key, .description = "DeepSeek key", .sensitive = true },
    .{ .name = "GROQ_API_KEY", .category = .provider_key, .description = "Groq key", .sensitive = true },
    .{ .name = "OPENROUTER_API_KEY", .category = .provider_key, .description = "OpenRouter key", .sensitive = true },
    .{ .name = "AZURE_OPENAI_API_KEY", .category = .provider_key, .description = "Azure OpenAI key", .sensitive = true },
    .{ .name = "OPENAI_COMPAT_API_KEY", .category = .provider_key, .description = "Generic OpenAI-compatible endpoint key", .sensitive = true },
    .{ .name = "ANTHROPIC_AUTH_TOKEN", .category = .provider_key, .description = "Anthropic OAuth/gateway bearer token (sent as Authorization: Bearer instead of x-api-key)", .sensitive = true },
    .{ .name = "ZCODE_API_KEY_HELPER", .category = .provider_key, .description = "Command whose stdout is the provider credential; re-run on a TTL and on 401/403", .sensitive = true },
    .{ .name = "ZCODE_API_KEY_HELPER_TTL_MS", .category = .provider_key, .description = "How long a credential from ZCODE_API_KEY_HELPER is reused (default 300000, max 3600000)", .sensitive = false },

    // ── Provider base URLs (not sensitive) ────────────────────────
    .{ .name = "OPENAI_BASE_URL", .category = .provider_endpoint, .description = "Override OpenAI base URL", .sensitive = false },
    .{ .name = "ANTHROPIC_BASE_URL", .category = .provider_endpoint, .description = "Override Anthropic base URL", .sensitive = false },
    .{ .name = "GEMINI_BASE_URL", .category = .provider_endpoint, .description = "Override Gemini base URL", .sensitive = false },
    .{ .name = "DEEPSEEK_BASE_URL", .category = .provider_endpoint, .description = "Override DeepSeek base URL", .sensitive = false },
    .{ .name = "GROQ_BASE_URL", .category = .provider_endpoint, .description = "Override Groq base URL", .sensitive = false },
    .{ .name = "OPENROUTER_BASE_URL", .category = .provider_endpoint, .description = "Override OpenRouter base URL", .sensitive = false },
    .{ .name = "OPENROUTER_SITE_URL", .category = .provider_endpoint, .description = "Site URL sent to OpenRouter for rate-limit attribution", .sensitive = false },
    .{ .name = "OPENAI_COMPAT_BASE_URL", .category = .provider_endpoint, .description = "Base URL for a generic OpenAI-compatible endpoint", .sensitive = false },
    .{ .name = "OLLAMA_BASE_URL", .category = .provider_endpoint, .description = "Base URL for local Ollama server", .sensitive = false },
    .{ .name = "AZURE_OPENAI_RESOURCE", .category = .provider_endpoint, .description = "Azure OpenAI resource name", .sensitive = false },
    .{ .name = "AZURE_OPENAI_API_VERSION", .category = .provider_endpoint, .description = "Azure OpenAI API version", .sensitive = false },

    // ── zcode runtime config ──────────────────────────────────────
    .{ .name = "ZCODE_VERBOSE", .category = .zcode_config, .description = "Truthy value enables verbose diagnostic logging (same as --verbose)", .sensitive = false },
    .{ .name = "ZCODE_SESSION_KEY", .category = .zcode_config, .description = "32-byte AES-256-GCM key for encrypted session storage (hex:, base64:, or raw)", .sensitive = true },
    .{ .name = "ZCODE_DAEMON_TOKEN", .category = .zcode_config, .description = "Shared secret for the remote-daemon auth check", .sensitive = true },
    .{ .name = "ZCODE_SESSIONS_DIR", .category = .zcode_config, .description = "Override the base sessions directory; the live-process registry lives under <dir>/registry/ (used by zcode ps; tests point this at a tmp dir)", .sensitive = false },
    .{ .name = "ZCODE_SESSION_KIND", .category = .zcode_config, .description = "Session kind a spawned child self-registers as (interactive|bg|daemon|daemon-worker); a --bg/daemon spawner sets it in the child env, defaults to interactive when unset", .sensitive = false },
    .{ .name = "ZCODE_SESSION_LOG", .category = .zcode_config, .description = "Path of the per-session log file a --bg child redirects stdout/stderr into; the spawner sets it and the child records it in the live-process registry (used by zcode logs)", .sensitive = false },
    .{ .name = "ZCODE_SESSION_NAME", .category = .zcode_config, .description = "Display name a spawned child self-registers under (the -n/--name value); a --bg spawner sets it in the child env so the detached session names itself in zcode ps and session list", .sensitive = false },
    .{ .name = "ZCODE_BG_INITIAL_PROMPT", .category = .zcode_config, .description = "Queued [prompt] a /background (or /bg) invocation forwards to the detached --resume child; the child answers it once headlessly (no stdin read) before idling", .sensitive = false },
    .{ .name = "ZCODE_STDIN_WAIT_MS", .category = .zcode_config, .description = "How long a headless run waits on silent piped stdin before giving up: before the first byte (default 60000, or 600000 when no prompt was given, since stdin is then the only prompt) and between later bytes (default 600000); setting it applies to every phase (0 does not wait, -1 waits forever)", .sensitive = false },
    .{ .name = "ZCODE_FILE_READ_MAX_TOKENS", .category = .zcode_config, .description = "Cap for Read-tool output in tokens; over it a Read returns the head of the window plus a paging note instead of the whole thing", .sensitive = false },
    .{ .name = "CLAUDE_CODE_FILE_READ_MAX_OUTPUT_TOKENS", .category = .zcode_config, .description = "Reference-compat alias for ZCODE_FILE_READ_MAX_TOKENS: \"Override the default token limit for file reads, which is 25,000 tokens.\" The zcode spelling wins when both are set", .sensitive = false },
    .{ .name = "ZCODE_FILE_READ_MAX_BYTES", .category = .zcode_config, .description = "Cap for Read-tool output in bytes", .sensitive = false },
    .{ .name = "CLAUDE_CODE_FILE_READ_MAX_BYTES", .category = .zcode_config, .description = "Reference-compat alias for ZCODE_FILE_READ_MAX_BYTES", .sensitive = false },
    .{ .name = "ZCODE_FILE_READ_MAX_LINES", .category = .zcode_config, .description = "Lines a Read that names no limit delivers before it asks the model to page with offset/limit (default 2000, the page size the Read tool's own description advertises) -- a whole-file read, or a window from an offset to EOF. A window that names its own limit, and a read with allow_large: true, are not bound by it", .sensitive = false },
    .{ .name = "ZCODE_FILE_READ_ALLOW_LARGE_MAX_BYTES", .category = .zcode_config, .description = "Ceiling on a Read called with allow_large: true, in bytes. Unset, such a read is sized against the room left in the session's context window instead of ZCODE_FILE_READ_MAX_BYTES", .sensitive = false },
    .{ .name = "ZCODE_FILE_WRITE_MAX_BYTES", .category = .zcode_config, .description = "Cap for Write-tool input in bytes", .sensitive = false },
    .{ .name = "ZCODE_SKIP_READ_BEFORE_EDIT", .category = .zcode_config, .description = "Truthy: skip the mandatory Read before Edit", .sensitive = false },
    .{ .name = "ZCODE_ALLOW_BASH_BANNED", .category = .zcode_config, .description = "Truthy: allow bash commands on the default-banned list", .sensitive = false },
    .{ .name = "ZCODE_BASH_DEFAULT_TIMEOUT_MS", .category = .zcode_config, .description = "Default bash timeout in ms", .sensitive = false },
    .{ .name = "ZCODE_BASH_MAX_TIMEOUT_MS", .category = .zcode_config, .description = "Maximum bash timeout in ms", .sensitive = false },
    .{ .name = "ZCODE_MAX_LINE_BYTES", .category = .zcode_config, .description = "Max bytes per line in the REPL input", .sensitive = false },
    .{ .name = "ZCODE_DEBUG_SCROLL", .category = .zcode_config, .description = "Truthy: enable scroll-handler debug logging", .sensitive = false },
    .{ .name = "ZCODE_MOCK_RESPONSE", .category = .zcode_config, .description = "For tests: return this string as the model response", .sensitive = false },
    .{ .name = "ZCODE_MOCK_RESPONSES", .category = .zcode_config, .description = "For tests: JSON array of mock responses", .sensitive = false },
    .{ .name = "ZCODE_OVERRIDE_DATE", .category = .zcode_config, .description = "For tests: override `today's date` in prompts", .sensitive = false },
    .{ .name = "ZCODE_UPDATE_MANIFEST_URL", .category = .zcode_config, .description = "Override the self-update manifest URL", .sensitive = false },
    .{ .name = "ZCODE_UPDATE_PINNED_VERSION", .category = .zcode_config, .description = "Enterprise hold: pin the updater to a specific X.Y.Z release; newer releases are refused", .sensitive = false },
    .{ .name = "ZCODE_ALLOW_UNSIGNED_UPDATE", .category = .zcode_config, .description = "Truthy: let zcode update install without a verified signature or checksum entry; ignored when update_require_signature = true", .sensitive = false },
    .{ .name = "ZCODE_UPDATE_ALLOW_DOWNGRADE", .category = .zcode_config, .description = "Truthy: let zcode update install a release older than the running build", .sensitive = false },
    .{ .name = "ZCODE_UPDATE_REQUIRE_SIGNATURE", .category = .zcode_config, .description = "Truthy: updater fails closed when cosign signature verification cannot complete", .sensitive = false },
    .{ .name = "ZCODE_REDUCE_MOTION", .category = .zcode_config, .description = "Any non-empty value disables the thinking spinner animation", .sensitive = false },
    .{ .name = "ZCODE_API_PROFILE", .category = .zcode_config, .description = "Restrict zcode api serve methods: read-only, editor, or full", .sensitive = false },
    .{ .name = "ZCODE_API_ROLE", .category = .zcode_config, .description = "Minimum role for zcode api serve when no OIDC role claim is supplied: none, viewer, auditor, editor, owner", .sensitive = false },
    .{ .name = "ZCODE_API_AUTH_REQUIRED", .category = .zcode_config, .description = "Truthy: require each JSONL API request to include auth.bearer, auth.id_token, or Authorization: Bearer", .sensitive = false },
    .{ .name = "ZCODE_API_BEARER_TOKEN", .category = .zcode_config, .description = "Shared bearer token accepted by zcode api serve when API auth is required", .sensitive = true },
    .{ .name = "ZCODE_API_OIDC_ISSUER", .category = .zcode_config, .description = "Expected issuer for OIDC/JWT tokens accepted by zcode api serve", .sensitive = false },
    .{ .name = "ZCODE_API_OIDC_AUDIENCE", .category = .zcode_config, .description = "Expected audience for OIDC/JWT tokens accepted by zcode api serve", .sensitive = false },
    .{ .name = "ZCODE_API_OIDC_HS256_SECRET", .category = .zcode_config, .description = "Shared HS256 secret for API OIDC/JWT validation", .sensitive = true },
    .{ .name = "ZCODE_API_OIDC_JWKS_JSON", .category = .zcode_config, .description = "Pinned JWKS JSON for RS256 API OIDC/JWT validation", .sensitive = true },
    .{ .name = "ZCODE_API_OIDC_JWKS_FILE", .category = .zcode_config, .description = "Path to a pinned JWKS JSON file for RS256 API OIDC/JWT validation", .sensitive = false },
    .{ .name = "ZCODE_API_OIDC_JWKS_URL", .category = .zcode_config, .description = "HTTPS or loopback JWKS URL for RS256 API OIDC/JWT validation; cached with last-good fallback", .sensitive = false },
    .{ .name = "ZCODE_API_OIDC_JWKS_CACHE_TTL_SECONDS", .category = .zcode_config, .description = "TTL for the cached API OIDC JWKS URL response", .sensitive = false },
    .{ .name = "ZCODE_DAEMON_ROLE", .category = .zcode_config, .description = "Role assigned to valid daemon bearer-token requests: none, viewer, auditor, editor, owner", .sensitive = false },
    .{ .name = "ZCODE_TELEMETRY", .category = .zcode_config, .description = "Override the telemetry toggle on unmanaged workstations: off (default) or on; managed config wins when present", .sensitive = false },
    .{ .name = "ZCODE_MANAGED_CONFIG", .category = .zcode_config, .description = "Path to an administrator-managed config (locks fleet policy keys above the user's ~/.zcode/config.toml); ignored once a managed config is deployed at the OS path", .sensitive = false },
    .{ .name = "ZCODE_MANAGED_SETTINGS_JSON", .category = .zcode_config, .description = "Test builds only; a release binary ignores it and always reads the OS-standard managed-settings.json", .sensitive = false },
    .{ .name = "ZCODE_KEYCHAIN_BACKEND", .category = .zcode_config, .description = "Force a specific keychain backend (file|macos|linux|windows) instead of OS detection", .sensitive = false },
    .{ .name = "ZCODE_SMALL_FAST_MODEL", .category = .zcode_config, .description = "Cheap small-fast model for background work like compaction summaries; bare id or provider/model; falls back to the preprocessor model then the active model", .sensitive = false },
    .{ .name = "ZCODE_DEBUG_INPUT", .category = .zcode_config, .description = "Path to a file that receives raw terminal input bytes for debugging; unset to disable", .sensitive = false },
    .{ .name = "ZCODE_TRANSCRIPT_CLASSIFIER", .category = .zcode_config, .description = "Truthy: run the handoff safety classifier on a sub-agent's output in auto mode and prepend a SECURITY WARNING when flagged", .sensitive = false },
    .{ .name = "CLAUDE_CODE_COORDINATOR_MODE", .category = .zcode_config, .description = "Truthy: run the top-level session as a swarm coordinator (orchestrator persona, delegates all engineering work to AgentRun workers)", .sensitive = false },
    .{ .name = "CLAUDE_CODE_EFFORT_LEVEL", .category = .zcode_config, .description = "Override the reasoning-effort level for the session (low/medium/high/max, or auto/unset to clear); wins over the persisted /effort setting", .sensitive = false },
    .{ .name = "CLAUDE_CODE_SYNTAX_HIGHLIGHT", .category = .zcode_config, .description = "Diff-content syntax highlighting toggle; on by default, set to a falsy value (0/false/no/off) to render diff code lines without language colouring", .sensitive = false },
    .{ .name = "CLAUDE_CODE_TMUX_TRUECOLOR", .category = .zcode_config, .description = "Set (any value) to skip the under-tmux truecolor->256 palette clamp; use only if your tmux is configured with `terminal-overrides ,*:Tc` so truecolor passes through", .sensitive = false },
    .{ .name = "CLAUDE_CODE_AUTO_COMPACT_WINDOW", .category = .zcode_config, .description = "Clamp the effective context window (tokens) at which auto-compaction triggers; takes precedence over the /autocompact command, the --autocompact flag and the autoCompactWindow setting", .sensitive = false },
    .{ .name = "DISABLE_AUTO_COMPACT", .category = .zcode_config, .description = "Set to 1 to disable automatic compaction, which the context window otherwise triggers; overrides the autoCompactEnabled setting (/compact and the model-requested compaction still work)", .sensitive = false },
    .{ .name = "DISABLE_COMPACT", .category = .zcode_config, .description = "Set to 1 to disable ALL compaction: the automatic kind DISABLE_AUTO_COMPACT covers plus /compact, a model-requested compaction and a rewind's summarize options. Overrides the autoCompactEnabled setting, and no PreCompact/PostCompact hook fires because no compaction runs. Also the switch that lets CLAUDE_CODE_MAX_CONTEXT_TOKENS apply to a model id zcode recognises", .sensitive = false },
    .{ .name = "CLAUDE_CODE_MAX_CONTEXT_TOKENS", .category = .zcode_config, .description = "Override the context window (tokens) the session assumes for the active model; applies to a model id zcode does not recognise and that carries no [1m] suffix, which is the gateway/custom-deployment case", .sensitive = false },
    .{ .name = "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", .category = .zcode_config, .description = "Percent (0-100) of the effective window at which auto-compaction triggers, capped at the default buffer threshold; for testing", .sensitive = false },
    .{ .name = "CLAUDE_CODE_BLOCKING_LIMIT_OVERRIDE", .category = .zcode_config, .description = "Force the absolute-token blocking limit (tokens) for the context warning UI; for testing", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_WEB_FETCH", .category = .zcode_config, .description = "Truthy: remove the WebFetch tool from the advertised tool set (WebSearch stays available)", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_CRON", .category = .zcode_config, .description = "Truthy: disable session-scoped scheduled tasks -- the /loop skill and the CronCreate tool become unavailable and already-scheduled tasks stop firing", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS", .category = .zcode_config, .description = "Set to 1 to remove the bundled skills from the session for one run; skills from plugins, .claude/skills/ and .claude/commands/ are unaffected, and /doctor stays typable (hide it with DISABLE_DOCTOR_COMMAND). Per-session equivalent of the disableBundledSkills setting, which it cannot be turned back on by", .sensitive = false },
    .{ .name = "DISABLE_DOCTOR_COMMAND", .category = .zcode_config, .description = "Set to 1 to hide the /doctor setup checkup and its /checkup alias from a session: both become unrecognized commands and drop out of the published init inventory. The `zcode doctor` terminal command still runs", .sensitive = false },
    .{ .name = "CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS", .category = .zcode_config, .description = "Truthy, and only in bypassPermissions mode: run Bash rm/rmdir commands that target a critical path (the filesystem root, your home directory, your working directory and its parents) with no prompt. Read from the launch environment only", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_SUBSTITUTION_RM_PROMPT", .category = .zcode_config, .description = "Truthy: stop treating a recursive rm whose target is only command-substitution output (`rm -rf \"$(pwd)\"`) as a critical-path removal. Read from the launch environment only", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_INLINE_SHELL_RM_PROMPT", .category = .zcode_config, .description = "Truthy: stop treating a critical path typed directly in a `sh -c` script as a critical-path removal. Read from the launch environment only", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_MOUNTED_DRIVE_RM_PROMPT", .category = .zcode_config, .description = "Truthy: stop the mounted-drive check on a recursive rm of /Volumes, /media, /run/media, /mnt or /System/Volumes paths; the critical-path checks beside it still apply. Read from the launch environment only", .sensitive = false },
    .{ .name = "CLAUDE_CODE_ENABLE_TASKS", .category = .zcode_config, .description = "Which task-tracking tools the session gets: default is TaskCreate/TaskUpdate/TaskGet/TaskList; set to a falsy value (0/false/no/off) for the legacy TodoWrite instead", .sensitive = false },
    .{ .name = "CLAUDE_CODE_ENABLE_TODO_TOOLS", .category = .zcode_config, .description = "Truthy: provide the task-tracking tools on every model and every provider, including a model the default set leaves them out of (Opus 4.7 / Sonnet 4.6 / Haiku 4.5 and earlier have them by default; a gateway model id does not)", .sensitive = false },
    .{ .name = "ZCODE_DISABLE_CONTEXT_WINDOW_DISCOVERY", .category = .zcode_config, .description = "Truthy: skip the startup /v1/models probe that reads the window the model is actually served with (vLLM max_model_len, llama.cpp context_length) and keep model_context_window from config", .sensitive = false },
    .{ .name = "CLAUDE_CODE_GLOB_NO_IGNORE", .category = .zcode_config, .description = "Set to a falsy value (0/false/no/off) to make the Glob tool respect .gitignore patterns; by default Glob returns all matching files including gitignored ones", .sensitive = false },
    .{ .name = "CLAUDE_CODE_TMPDIR", .category = .zcode_config, .description = "Override the temp root zcode's own temp files use; the private directory `claude-<uid>` is created under it at startup and the session refuses to start when that directory is unsafe or cannot be created", .sensitive = false },
    .{ .name = "CLAUDE_CODE_STARTUP_FAILURE_RESULTS", .category = .zcode_config, .description = "Set to 1 so a --output-format stream-json run also writes an error_during_execution result naming why it refused to start (startup_failure_reason, zeroed totals, the message in errors)", .sensitive = false },
    .{ .name = "CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS", .category = .zcode_config, .description = "Set to 1 to add system/session_state_changed messages to the stream so a host can tell 'still working' from 'waiting for you'; zcode reports the running and idle states (not requires_action). Requires --print with --output-format stream-json and --verbose", .sensitive = false },
    .{ .name = "USE_API_CLEAR_TOOL_RESULTS", .category = .zcode_config, .description = "Truthy: opt in to native Anthropic context-management clearing of read-tool results (clear_tool_uses); requires the matching anthropic-beta token", .sensitive = false },
    .{ .name = "USE_API_CLEAR_TOOL_USES", .category = .zcode_config, .description = "Truthy: opt in to native Anthropic context-management clearing of tool uses (excluding write tools); requires the matching anthropic-beta token", .sensitive = false },
    .{ .name = "API_MAX_INPUT_TOKENS", .category = .zcode_config, .description = "Trigger threshold (input tokens) for native API context-management clearing; default 180000", .sensitive = false },
    .{ .name = "API_TARGET_INPUT_TOKENS", .category = .zcode_config, .description = "Keep target (input tokens) after native API context-management clearing; default 40000", .sensitive = false },
    .{ .name = "CLAUDE_CODE_MAX_OUTPUT_TOKENS", .category = .zcode_config, .description = "Ceiling on every request's max_tokens; lowers a caller's cap but never raises it (reserved_output_tokens still sets the main loop's cap, since it also sizes the prompt window), and is itself lowered to 128000 if higher", .sensitive = false },
    .{ .name = "MAX_THINKING_TOKENS", .category = .zcode_config, .description = "Fixed extended-thinking budget (budget_tokens), applied even at the default effort; capped one token below max output tokens and never below 1024, and 0 turns thinking off", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_THINKING", .category = .zcode_config, .description = "Truthy: omit the thinking parameter from every request; compatibility option for proxies and gateways that reject it", .sensitive = false },
    .{ .name = "CLAUDE_CODE_EXTRA_BODY", .category = .zcode_config, .description = "JSON object merged into the top level of each model request body, for a gateway parameter with no flag of its own; a key the CLI computes (system/messages/tools/model/max_tokens/...) is refused, so it can only add a parameter", .sensitive = false },
    .{ .name = "CLAUDE_CODE_GATEWAY_HINT_HEADERS", .category = .zcode_config, .description = "1 to send the gateway hint headers (x-claude-code-request-class: main/subagent/compaction/auxiliary) on a custom base URL or any non-Anthropic backend, where they are off by default because a proxy that rejects unknown headers would fail the request; 0 to stop them on every connection, including a direct connection to the Anthropic API, where they are sent by default", .sensitive = false },
    .{ .name = "CLAUDE_CODE_MAX_RETRIES", .category = .zcode_config, .description = "One ceiling on the requests a failing API call may cost: divided across the adapter's own retry loop and the turn-level one where they nest, spent whole on the streaming path where they do not; replaces provider_retry_count when set", .sensitive = false },
    .{ .name = "CLAUDE_CODE_MAX_TURNS", .category = .zcode_config, .description = "Cap the agentic turns when no --max-turns flag is passed; exceeding it ends the run with the error_max_turns subtype, and the flag wins when both are set", .sensitive = false },
    .{ .name = "ENABLE_TOOL_SEARCH", .category = .zcode_config, .description = "Whether a connected MCP server's tools are deferred behind ToolSearch: unset or true defers them all (the default), false loads them all upfront, auto or auto:N loads them upfront only while their definitions total under N percent (default 10) of the context window; a server's alwaysLoad entry and a tool's _meta anthropic/alwaysLoad override it per server and per tool", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS", .category = .zcode_config, .description = "Truthy: keep MCP tool search off whatever ENABLE_TOOL_SEARCH says, so every MCP tool loads upfront", .sensitive = false },
    .{ .name = "CLAUDE_CODE_MCP_ALLOWLIST_ENV", .category = .zcode_config, .description = "Truthy: spawn stdio MCP servers with only a safe baseline environment (PATH, HOME, USER, SHELL, TMPDIR, locale, TERM) plus the server's own configured env and the CLAUDECODE/MCP markers, instead of inheriting the whole shell environment. Unset, falsy or unrecognised keeps the default, which is to inherit", .sensitive = false },
    .{ .name = "CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", .category = .zcode_config, .description = "Idle window in milliseconds for an MCP tool call: a server that sends no response and no progress notification for this long has the call aborted with an error instead of holding it to the MCP_TOOL_TIMEOUT wall clock. Replaces the per-transport defaults of 1800000 (30 minutes) for stdio and 300000 (5 minutes) for network servers; 0 disables the check, a value below 1000 is raised to one second, and the window is capped at the effective MCP_TOOL_TIMEOUT and floored at a per-server timeout of at least 1000", .sensitive = false },
    .{ .name = "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", .category = .zcode_config, .description = "Truthy: strip credentials from the environment of every subprocess zcode starts (Bash commands, hooks, stdio MCP servers), recognised by variable name or by value, leaving GitHub tokens and proxy settings in place. Also what puts CLAUDE_CODE_SCRIPT_CAPS in force", .sensitive = false },
    .{ .name = "CLAUDE_CODE_SCRIPT_CAPS", .category = .zcode_config, .description = "JSON object capping how many times named scripts may be invoked this session, in force only while CLAUDE_CODE_SUBPROCESS_ENV_SCRUB is set. Keys are substrings matched against the command text, values integer call limits, e.g. {\"deploy.sh\": 2}; a command past its cap is refused as an error result instead of being spawned. Runtime fan-out through xargs or find -exec is not counted, so this is defence in depth", .sensitive = false },
    .{ .name = "CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH", .category = .zcode_config, .description = "One character count that replaces BOTH MCP description limits -- the 4,096 on server instructions and on a tool loaded upfront, and the 16,384 on a tool loaded through tool search; text past the cut never reaches the model. A zero or non-numeric value is ignored", .sensitive = false },
    .{ .name = "MAX_STRUCTURED_OUTPUT_RETRIES", .category = .zcode_config, .description = "Number of attempts a --json-schema run allows the model to satisfy the schema (default 5: a first attempt plus four retries); after that many non-conforming responses the run ends with the error_max_structured_output_retries subtype, and a pinned 0 or non-numeric value is ignored", .sensitive = false },
    .{ .name = "ZCODE_DISABLE_INSTRUCTION_FILES", .category = .zcode_config, .description = "Truthy: load no instruction/memory files at all this run (project and user scope, ZCODE.md/CLAUDE.md/AGENTS.md/GEMINI.md and their .local variants, plus the auto-memory taxonomy/MEMORY.md index/recalled entries); a defined-falsy value forces them back on", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_CLAUDE_MDS", .category = .zcode_config, .description = "Alias for ZCODE_DISABLE_INSTRUCTION_FILES: set to 1 to keep every CLAUDE.md memory file (user, project and auto memory) out of context", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_FILE_MENTIONS", .category = .zcode_config, .description = "Set to 1 to stop expanding `@path` file mentions: no mentioned file is opened, and the model gets the mentioned paths with a note to read them with its file tools instead. Covers a typed mention and the selection a connected IDE pushes, since both go through the same expansion. Cannot be set from a project or local settings `env` block", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_ATTACHMENTS", .category = .zcode_config, .description = "Set to 1 to disable attachment processing: an `@path` file mention is sent as plain text instead of being expanded into file content, and the model gets the mentioned paths with a note to read them with its file tools instead. Wider in scope than CLAUDE_CODE_DISABLE_FILE_MENTIONS but the same effect on a mention. Cannot be set from a project or local settings `env` block", .sensitive = false },
    .{ .name = "CLAUDE_CODE_PERFORCE_MODE", .category = .zcode_config, .description = "Set to 1 in a Perforce workspace: Edit, Write, MultiEdit and NotebookEdit then refuse to change a read-only file and tell the model to run `p4 edit` first, instead of clearing a checkout state the depot still believes in", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS", .category = .zcode_config, .description = "Set to 1 to remove the built-in commit and PR workflow instructions (the Bash tool description's git section) and the git status snapshot from context; takes precedence over the includeGitInstructions setting whenever it is set, so a defined-falsy value forces both back on", .sensitive = false },
    .{ .name = "CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD", .category = .zcode_config, .description = "Set to 1 to load memory files (CLAUDE.md, .claude/CLAUDE.md, .claude/rules/*.md, CLAUDE.local.md) from the roots added with --add-dir; by default an added directory grants file access only and contributes no instructions", .sensitive = false },
    .{ .name = "DISABLE_PROMPT_CACHING", .category = .zcode_config, .description = "Set to 1 to disable prompt caching for every model and provider: the request carries no cache_control breakpoint anywhere, which is what a gateway or non-Anthropic upstream that rejects those blocks needs. Takes precedence over per-model settings", .sensitive = false },
    .{ .name = "DISABLE_PROMPT_CACHING_SONNET", .category = .zcode_config, .description = "Set to 1 to disable prompt caching for the default Sonnet model (the id the sonnet alias resolves to, plus any other Sonnet model); the blanket DISABLE_PROMPT_CACHING takes precedence and the other families keep caching", .sensitive = false },
    .{ .name = "DISABLE_PROMPT_CACHING_OPUS", .category = .zcode_config, .description = "Set to 1 to disable prompt caching for the default Opus model; same shape as the Sonnet arm", .sensitive = false },
    .{ .name = "DISABLE_PROMPT_CACHING_HAIKU", .category = .zcode_config, .description = "Set to 1 to disable prompt caching for the default Haiku model, wherever it runs; same shape as the Sonnet arm", .sensitive = false },
    .{ .name = "DISABLE_PROMPT_CACHING_FABLE", .category = .zcode_config, .description = "Set to 1 to disable prompt caching for Fable models; family-wide, since no ANTHROPIC_DEFAULT_FABLE_MODEL pins one", .sensitive = false },
    .{ .name = "MAX_MCP_OUTPUT_TOKENS", .category = .zcode_config, .description = "Token ceiling on one MCP tool result (default 25000): a successful result with no image content from a tool that declares no anthropic/maxResultSizeChars is written to a file and replaced by its path once it passes the ceiling. It can only lower the threshold -- the 50,000-character rule holds whatever the ceiling is -- and a zero or non-numeric value is ignored", .sensitive = false },
    .{ .name = "CLAUDE_CODE_PROMPT_CACHE_TTL", .category = .zcode_config, .description = "Set 5m or 1h, the only values accepted, to choose how long the prompt cache holds the main conversation; outranks the promptCacheTtl setting and ENABLE_PROMPT_CACHING_1H, and FORCE_PROMPT_CACHING_5M outranks it. 1-hour cache writes are billed at a higher rate", .sensitive = false },
    .{ .name = "ENABLE_PROMPT_CACHING_1H", .category = .zcode_config, .description = "Set to 1 to ask for the 1-hour prompt cache TTL instead of the default 5 minutes; the lowest authority in the chain, so CLAUDE_CODE_PROMPT_CACHE_TTL and the promptCacheTtl setting both override it", .sensitive = false },
    .{ .name = "FORCE_PROMPT_CACHING_5M", .category = .zcode_config, .description = "Set to 1 to force the 5-minute prompt cache TTL even where the hour would otherwise apply: overrides CLAUDE_CODE_PROMPT_CACHE_TTL, ENABLE_PROMPT_CACHING_1H and the promptCacheTtl setting", .sensitive = false },
    .{ .name = "CLAUDE_CODE_SUBAGENT_MODEL", .category = .zcode_config, .description = "Default model for subagents that are not assigned one another way (alias such as haiku, or a full model name); a model passed with the Agent call and the agent definition's own model field both outrank it, and 'inherit' is the same as unset", .sensitive = false },
    .{ .name = "CLAUDE_CODE_SUBAGENT_MODEL_FORCE", .category = .zcode_config, .description = "Set to 1 alongside CLAUDE_CODE_SUBAGENT_MODEL to apply that one model to every subagent, teammate and workflow agent: the model field in a subagent definition is ignored and a model passed with the Agent call is ignored too, inverting the unforced precedence. A /subtask fork still runs on the conversation's model, and a force with no usable CLAUDE_CODE_SUBAGENT_MODEL changes nothing", .sensitive = false },
    .{ .name = "CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH", .category = .zcode_config, .description = "Number of subagent layers allowed below the main conversation (default 3); 1 turns nesting off, and a non-positive or non-digit value is ignored so the limit can be adjusted but not removed", .sensitive = false },
    .{ .name = "CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS", .category = .zcode_config, .description = "How many subagents may run at once in one session before the Agent tool refuses to spawn another (default 32, above the documented floor of at least 20); accepts a positive whole number in plain digits, anything else is ignored so the cap can be adjusted but not removed. A /subtask fork takes a slot but is never refused", .sensitive = false },
    .{ .name = "CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL", .category = .zcode_config, .description = "Set 5m or 1h, the only values accepted, to choose the prompt cache TTL for requests outside the main conversation (subagents and background work); outranks the subagentPromptCacheTtl setting, CLAUDE_CODE_PROMPT_CACHE_TTL and ENABLE_PROMPT_CACHING_1H for those requests, FORCE_PROMPT_CACHING_5M outranks it, and the main conversation keeps its own lifetime", .sensitive = false },
    .{ .name = "CLAUDE_CODE_SUBAGENT_EFFORT", .category = .zcode_config, .description = "Default effort level for subagents and workflow agents (low/medium/high/xhigh/max); an agent definition's own effort field outranks it, a maxEffortLevel cap still binds, and the main conversation keeps the level it was given", .sensitive = false },
    .{ .name = "CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS", .category = .zcode_config, .description = "Truthy: disable the built-in Explore and Plan subagents, in every kind of run. An Agent call for either type is refused before the nested loop starts, so it comes back as a tool error rather than quietly running; a custom subagent of your own named Explore or Plan shadows the built-in one and still runs", .sensitive = false },
    .{ .name = "CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS", .category = .zcode_config, .description = "Truthy: disable ALL built-in subagent types in non-interactive mode -- the wider sibling of CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS, for an SDK host whose only subagents are the ones it shipped. Refused the same way, before the nested loop; your own agent definitions are unaffected and an interactive session is not touched", .sensitive = false },

    // ── XDG base dirs ─────────────────────────────────────────────
    .{ .name = "XDG_CONFIG_HOME", .category = .xdg, .description = "Config directory root (default: ~/.config)", .sensitive = false },
    .{ .name = "XDG_DATA_HOME", .category = .xdg, .description = "Data directory root (default: ~/.local/share)", .sensitive = false },
    .{ .name = "XDG_CACHE_HOME", .category = .xdg, .description = "Cache directory root (default: ~/.cache)", .sensitive = false },
    .{ .name = "XDG_STATE_HOME", .category = .xdg, .description = "State directory root (default: ~/.local/state)", .sensitive = false },

    // ── System conventions ────────────────────────────────────────
    .{ .name = "HOME", .category = .system, .description = "User home directory (POSIX)", .sensitive = false },
    .{ .name = "NO_COLOR", .category = .system, .description = "Any non-empty value disables ANSI colour (https://no-color.org)", .sensitive = false },
    .{ .name = "FORCE_COLOR", .category = .system, .description = "FORCE_COLOR=0 disables colour (treated like NO_COLOR); other values are a force-on hint", .sensitive = false },
    .{ .name = "COLORTERM", .category = .system, .description = "truecolor/24bit advertises 24-bit colour support; drives the base terminal colour level", .sensitive = false },
    .{ .name = "TERM", .category = .system, .description = "Terminal type; a *-256color value selects the 256-colour base level and feeds capability detection", .sensitive = false },
    .{ .name = "TERM_PROGRAM", .category = .system, .description = "Terminal emulator identity (iTerm.app/vscode/ghostty/...); used for colour-level boost and capability detection", .sensitive = false },
    .{ .name = "TMUX", .category = .system, .description = "Set by tmux itself; triggers the truecolor->256 palette clamp so backgrounds render correctly through tmux", .sensitive = false },
    .{ .name = "NO_HYPERLINK", .category = .system, .description = "Any non-empty value disables OSC 8 terminal hyperlink escapes", .sensitive = false },
    .{ .name = "NO_PROXY", .category = .system, .description = "Comma-separated hosts that should bypass HTTP(S)_PROXY (inherited by curl-based fetches)", .sensitive = false },
    .{ .name = "HTTP_PROXY", .category = .system, .description = "Proxy URL for plaintext HTTP requests, inherited by every curl-based fetch (provider HTTP, MCP HTTP, web/http_request tools, marketplace, updater)", .sensitive = false },
    .{ .name = "HTTPS_PROXY", .category = .system, .description = "Proxy URL for HTTPS requests, inherited by every curl-based fetch (same set of call sites as HTTP_PROXY)", .sensitive = false },
    .{ .name = "CURL_CA_BUNDLE", .category = .system, .description = "Path to a CA bundle curl uses to verify TLS certificates; lets corporate MITM proxies trust the inspected certs", .sensitive = false },
    .{ .name = "SSL_CERT_FILE", .category = .system, .description = "Path to a CA bundle file (OpenSSL convention); curl honors this when CURL_CA_BUNDLE is unset", .sensitive = false },
    .{ .name = "NODE_EXTRA_CA_CERTS", .category = .system, .description = "Additional CA certs file (Node.js convention); DISPLAY-ONLY -- curl ignores it and zcode does not forward it, because Node ADDS this root while curl's cacert REPLACES the trust store. Use CURL_CA_BUNDLE", .sensitive = false },
    .{ .name = "ZCODE_CLIENT_CERT", .category = .system, .description = "Client certificate (PEM) for mutual-TLS gateways; passed to curl via its config file, never argv. Sent only to provider and control-plane endpoints, never to a model-chosen URL (http_request) or an MCP server", .sensitive = false },
    .{ .name = "ZCODE_CLIENT_KEY", .category = .system, .description = "Private key for ZCODE_CLIENT_CERT", .sensitive = false },
    .{ .name = "ZCODE_CLIENT_KEY_PASSPHRASE", .category = .system, .description = "Passphrase for ZCODE_CLIENT_KEY; travels in curl's 0600 config file so it stays off the command line", .sensitive = true },
    .{ .name = "ZCODE_TEMPERATURE", .category = .provider_endpoint, .description = "Sampling temperature (0-2) for agent-loop model calls; overrides a model's recommended value but not one its API pins, and never the deliberate value an internal call names (compaction and the summarizers stay at 0). Ignored if unparseable or out of range", .sensitive = false },
    .{ .name = "ZCODE_CUSTOM_HEADERS", .category = .provider_endpoint, .description = "Newline-separated 'Name: Value' headers added to every provider request (gateway routing/tenant attribution)", .sensitive = false },
    .{ .name = "ANTHROPIC_CUSTOM_HEADERS", .category = .provider_endpoint, .description = "Alias for ZCODE_CUSTOM_HEADERS, so a gateway runbook written for the Anthropic env names works verbatim", .sensitive = false },
    .{ .name = "ZCODE_ANTHROPIC_BETA", .category = .provider_endpoint, .description = "Comma-separated anthropic-beta tokens appended to the header zcode builds, for opting into an API beta it has no native switch for", .sensitive = false },
    .{ .name = "ANTHROPIC_BETAS", .category = .provider_endpoint, .description = "Alias for ZCODE_ANTHROPIC_BETA (the documented spelling); both are read, and a token listed twice is sent once", .sensitive = false },
    .{ .name = "CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS", .category = .zcode_config, .description = "Time budget in ms the whole SessionEnd hook set shares at session exit, and the timeout for each of those hooks that sets none of its own. Default 1500, raised to the highest per-hook timeout declared in settings files up to 60000; a plugin's timeout never raises it. Setting this outranks a per-hook timeout rather than acting as a floor under it", .sensitive = false },
    .{ .name = "CLAUDE_CODE_STOP_HOOK_BLOCK_CAP", .category = .zcode_config, .description = "Maximum number of consecutive times a Stop hook may block the turn from ending before zcode overrides it and ends the turn anyway (default 8). The cap bounds blocking, not firing: at the cap the hook still runs (carrying stop_hook_active) and only its exit-2 veto is ignored. 0 means a Stop hook may never hold a turn open; an unparseable value falls back to the default", .sensitive = false },
    .{ .name = "REDUCE_MOTION", .category = .system, .description = "Any non-empty value disables animations (same effect as ZCODE_REDUCE_MOTION)", .sensitive = false },
    .{ .name = "PATH", .category = .system, .description = "Searched when launching subprocesses (shell tool, MCP servers)", .sensitive = false },
    .{ .name = "PATHEXT", .category = .system, .description = "Windows-only: executable-extension search list used by zcode's PATH-lookup helper", .sensitive = false },
};

const display_safe = @import("display_safe.zig");

/// Re-export of `display_safe.sanitize` so existing tests that pin
/// the helper name keep working. New callers should import
/// `core/display_safe.zig` directly.
fn sanitizeEnvValue(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    return display_safe.sanitize(allocator, value);
}

/// Render the full env-registry as a plain-text table. Caller owns the
/// returned slice. Sensitive values are shown as `[REDACTED]` when set,
/// `(unset)` otherwise; non-sensitive values render their actual value
/// after sanitizing any C0 control bytes (see sanitizeEnvValue).
pub fn renderTable(allocator: std.mem.Allocator) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    // Group by category for readability.
    const categories = [_]EnvEntry.Category{ .provider_key, .provider_endpoint, .zcode_config, .xdg, .system };
    for (categories) |cat| {
        try w.print("── {s} ──\n", .{cat.label()});
        for (entries) |entry| {
            if (entry.category != cat) continue;
            const raw = @import("env.zig").getenv(entry.name);
            var sanitized: ?[]u8 = null;
            defer if (sanitized) |s| allocator.free(s);
            const value_display = blk: {
                if (raw == null or raw.?.len == 0) break :blk "(unset)";
                if (entry.sensitive) break :blk "[REDACTED]";
                sanitized = try sanitizeEnvValue(allocator, raw.?);
                break :blk sanitized.?;
            };
            try w.print("  {s: <30} {s}\n    {s}\n", .{ entry.name, value_display, entry.description });
        }
        try w.writeAll("\n");
    }
    var list = out.toArrayList();
    return list.toOwnedSlice(allocator);
}

const testing = std.testing;

test "sanitizeEnvValue escapes newlines, ESC, DEL" {
    const alloc = testing.allocator;

    const plain = try sanitizeEnvValue(alloc, "http://127.0.0.1:11434");
    defer alloc.free(plain);
    try testing.expectEqualStrings("http://127.0.0.1:11434", plain);

    const with_newline = try sanitizeEnvValue(alloc, "evil\nhack");
    defer alloc.free(with_newline);
    try testing.expectEqualStrings("evil\\x0ahack", with_newline);

    const with_esc = try sanitizeEnvValue(alloc, "red\x1b[31m");
    defer alloc.free(with_esc);
    try testing.expectEqualStrings("red\\x1b[31m", with_esc);

    const with_del = try sanitizeEnvValue(alloc, "a\x7fb");
    defer alloc.free(with_del);
    try testing.expectEqualStrings("a\\x7fb", with_del);

    // High-bit UTF-8 bytes pass through unchanged.
    const unicode = try sanitizeEnvValue(alloc, "caf\xc3\xa9");
    defer alloc.free(unicode);
    try testing.expectEqualStrings("caf\xc3\xa9", unicode);
}

test "registry documents every ZCODE_* / NO_* / proxy env var the code reads" {
    // Every env var referenced from production code (not tests / fuzz /
    // doc comments) must appear in `entries` so `zcode --list-env` stays
    // authoritative. When adding a new getenv, add a matching entry here
    // or this test fails in CI.
    const expected = [_][]const u8{
        // System.
        "NO_COLOR",
        "NO_HYPERLINK",
        "NO_PROXY",
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "CURL_CA_BUNDLE",
        "SSL_CERT_FILE",
        "NODE_EXTRA_CA_CERTS",
        "PATH",
        "PATHEXT",
        "HOME",
        "FORCE_COLOR",
        "COLORTERM",
        "TERM",
        "TERM_PROGRAM",
        "TMUX",
        // ZCODE_.
        "ZCODE_VERBOSE",
        "ZCODE_SESSION_KEY",
        "ZCODE_DAEMON_TOKEN",
        "ZCODE_SESSIONS_DIR",
        "ZCODE_SESSION_KIND",
        "ZCODE_SESSION_LOG",
        "ZCODE_SESSION_NAME",
        "ZCODE_BG_INITIAL_PROMPT",
        "ZCODE_STDIN_WAIT_MS",
        "ZCODE_FILE_READ_MAX_TOKENS",
        "CLAUDE_CODE_FILE_READ_MAX_OUTPUT_TOKENS",
        "ZCODE_FILE_READ_MAX_BYTES",
        "CLAUDE_CODE_FILE_READ_MAX_BYTES",
        "ZCODE_FILE_READ_MAX_LINES",
        "ZCODE_FILE_READ_ALLOW_LARGE_MAX_BYTES",
        "ZCODE_FILE_WRITE_MAX_BYTES",
        "ZCODE_SKIP_READ_BEFORE_EDIT",
        "ZCODE_ALLOW_BASH_BANNED",
        "ZCODE_BASH_DEFAULT_TIMEOUT_MS",
        "ZCODE_BASH_MAX_TIMEOUT_MS",
        "ZCODE_MAX_LINE_BYTES",
        "ZCODE_DEBUG_SCROLL",
        "ZCODE_DEBUG_INPUT",
        "ZCODE_TRANSCRIPT_CLASSIFIER",
        "ZCODE_MOCK_RESPONSE",
        "ZCODE_MOCK_RESPONSES",
        "ZCODE_OVERRIDE_DATE",
        "ZCODE_UPDATE_MANIFEST_URL",
        "ZCODE_UPDATE_PINNED_VERSION",
        "ZCODE_ALLOW_UNSIGNED_UPDATE",
        "ZCODE_UPDATE_ALLOW_DOWNGRADE",
        "ZCODE_UPDATE_REQUIRE_SIGNATURE",
        "ZCODE_REDUCE_MOTION",
        "ZCODE_API_PROFILE",
        "ZCODE_API_ROLE",
        "ZCODE_API_AUTH_REQUIRED",
        "ZCODE_API_BEARER_TOKEN",
        "ZCODE_API_OIDC_ISSUER",
        "ZCODE_API_OIDC_AUDIENCE",
        "ZCODE_API_OIDC_HS256_SECRET",
        "ZCODE_API_OIDC_JWKS_JSON",
        "ZCODE_API_OIDC_JWKS_FILE",
        "ZCODE_API_OIDC_JWKS_URL",
        "ZCODE_API_OIDC_JWKS_CACHE_TTL_SECONDS",
        "ZCODE_DAEMON_ROLE",
        "ZCODE_TELEMETRY",
        "ZCODE_MANAGED_CONFIG",
        "ZCODE_MANAGED_SETTINGS_JSON",
        "ZCODE_KEYCHAIN_BACKEND",
        "CLAUDE_CODE_AUTO_COMPACT_WINDOW",
        "DISABLE_AUTO_COMPACT",
        "DISABLE_COMPACT",
        "CLAUDE_CODE_MAX_CONTEXT_TOKENS",
        "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE",
        "CLAUDE_CODE_BLOCKING_LIMIT_OVERRIDE",
        "CLAUDE_CODE_TMUX_TRUECOLOR",
        "CLAUDE_CODE_EFFORT_LEVEL",
        "USE_API_CLEAR_TOOL_RESULTS",
        "USE_API_CLEAR_TOOL_USES",
        "API_MAX_INPUT_TOKENS",
        "API_TARGET_INPUT_TOKENS",
        "ZCODE_DISABLE_INSTRUCTION_FILES",
        "CLAUDE_CODE_DISABLE_CLAUDE_MDS",
        "CLAUDE_CODE_DISABLE_BUNDLED_SKILLS",
        "DISABLE_DOCTOR_COMMAND",
        "CLAUDE_CODE_DISABLE_FILE_MENTIONS",
        "CLAUDE_CODE_DISABLE_ATTACHMENTS",
        "CLAUDE_CODE_PERFORCE_MODE",
        "CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS",
        "CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD",
        "DISABLE_PROMPT_CACHING",
        "DISABLE_PROMPT_CACHING_SONNET",
        "DISABLE_PROMPT_CACHING_OPUS",
        "DISABLE_PROMPT_CACHING_HAIKU",
        "DISABLE_PROMPT_CACHING_FABLE",
        "MAX_MCP_OUTPUT_TOKENS",
        "CLAUDE_CODE_PROMPT_CACHE_TTL",
        "ENABLE_PROMPT_CACHING_1H",
        "FORCE_PROMPT_CACHING_5M",
        "CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL",
        "CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS",
        "CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS",
        "CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS",
        "CLAUDE_CODE_EXTRA_BODY",
        "CLAUDE_CODE_GATEWAY_HINT_HEADERS",
        "CLAUDE_CODE_MAX_RETRIES",
        "CLAUDE_CODE_MAX_TURNS",
        "ENABLE_TOOL_SEARCH",
        "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS",
        "CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH",
        "CLAUDE_CODE_MCP_ALLOWLIST_ENV",
        "CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT",
        "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB",
        "CLAUDE_CODE_SCRIPT_CAPS",
        "MAX_STRUCTURED_OUTPUT_RETRIES",
        "ZCODE_ANTHROPIC_BETA",
        "ANTHROPIC_BETAS",
        "CLAUDE_CODE_GLOB_NO_IGNORE",
        "CLAUDE_CODE_TMPDIR",
        "CLAUDE_CODE_STARTUP_FAILURE_RESULTS",
        "CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS",
        "CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS",
        "CLAUDE_CODE_STOP_HOOK_BLOCK_CAP",
    };

    for (expected) |name| {
        var found = false;
        for (entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("env var {s} is read from code but not listed in env_registry.zig\n", .{name});
            try testing.expect(false);
        }
    }
}

test "renderTable covers every category and redacts sensitive values" {
    const alloc = testing.allocator;
    const out = try renderTable(alloc);
    defer alloc.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "provider API keys") != null);
    try testing.expect(std.mem.indexOf(u8, out, "XDG base dirs") != null);
    try testing.expect(std.mem.indexOf(u8, out, "ZCODE_SESSION_KEY") != null);
    try testing.expect(std.mem.indexOf(u8, out, "OPENAI_API_KEY") != null);

    // Simulate a set sensitive value: ZCODE_SESSION_KEY commonly set in
    // real envs. If it IS set in the test env, we should see [REDACTED]
    // and not the actual value.
    if (@import("env.zig").getenv("ZCODE_SESSION_KEY")) |v| {
        if (v.len > 0) {
            try testing.expect(std.mem.indexOf(u8, out, v) == null);
            try testing.expect(std.mem.indexOf(u8, out, "[REDACTED]") != null);
        }
    }
}

test "DOCS-32: the ZCODE_KEYCHAIN_BACKEND description lists exactly the values the parser accepts" {
    const keychain = @import("keychain.zig");
    for (entries) |e| {
        if (!std.mem.eql(u8, e.name, "ZCODE_KEYCHAIN_BACKEND")) continue;
        const open = std.mem.indexOfScalar(u8, e.description, '(').?;
        const close = std.mem.indexOfScalar(u8, e.description, ')').?;
        var it = std.mem.splitScalar(u8, e.description[open + 1 .. close], '|');
        var n: usize = 0;
        while (it.next()) |value| : (n += 1) {
            const want: keychain.Backend = if (std.mem.eql(u8, value, "file"))
                .file_fallback
            else if (std.mem.eql(u8, value, "macos"))
                .macos_security
            else if (std.mem.eql(u8, value, "linux"))
                .linux_secret_tool
            else if (std.mem.eql(u8, value, "windows"))
                .windows_dpapi
            else
                return error.TestUnexpectedBackendName;
            try std.testing.expectEqual(@as(?keychain.Backend, want), keychain.Backend.fromName(value));
        }
        try std.testing.expectEqual(@as(usize, 4), n);
        return;
    }
    return error.TestEntryMissing;
}
