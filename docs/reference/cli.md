# CLI reference

Generated from `zcode --help` by `scripts/generate_docs_reference.sh`. Do not
edit by hand -- `scripts/ci/check_docs_commands.sh` fails CI when this file and
the binary disagree.

Per-subcommand help is available by running the subcommand with no arguments,
for example `zcode config`, `zcode keychain`, `zcode mcp`.

See also:

- [Getting started](../getting-started.md)
- [Slash-command reference](slash-commands.md)
- [Configuration reference](configuration.md)

## `zcode --help`

```text
zcode - Enterprise coding agent CLI

Getting started (60 seconds):
  1. Provision a provider key:  zcode keychain set anthropic <your-key>
  2. Try a one-shot prompt:     zcode run "list Zig files in src/"
  3. Start an interactive session: zcode
  4. Machine-readable output:   zcode exec --json "<prompt>" | jq .
  5. Install shell completion:  zcode completion zsh > ~/.zfunc/_zcode

Per-command help: run a command group with no arguments, e.g.
`zcode config`, `zcode keychain`, `zcode mcp`, `zcode trust`.

Usage:
  zcode                            Start interactive session
  zcode --continue                 Resume most recent session
  zcode -c "prompt"                Resume latest session with initial prompt
  zcode --resume <id>              Resume session by ID
  zcode version                    Print version
  zcode run "<prompt>"             Run one-shot prompt
  zcode exec --json "<prompt>"     Run one-shot and emit JSON
  zcode keychain set|get|delete|list [provider] [secret]
  zcode completion bash|zsh|fish
  zcode config show|path|schema
  zcode models list|test [model]
  zcode agents list|show [name]
  zcode hooks list
  zcode marketplace sources|add|remove|refresh [name] [url] [sha256]
  zcode plugins list|show|marketplace [name]
  zcode plugins install|uninstall|update <name>
  zcode commands list|show|run|marketplace [name]
  zcode commands install|uninstall|update <name>
  zcode skills list|show|run [name]
  zcode skill <name> [args]
  zcode trust status|allow|revoke [path]
  zcode trust hooks|hook-allow|hook-revoke [path]
  zcode trust marketplace|marketplace-allow|marketplace-block|marketplace-unblock [prefix]
  zcode doctor enterprise [--json]
  zcode prompt inspect [--json] [--summary] [--no-packets] [prompt]
  zcode auth jwks refresh
  zcode providers login|logout|status [provider]
  zcode session list|resume|compact [session_id]
  zcode session export|checkpoint|checkpoints|restore|share|import|undo|fork [session_id|bundle]
  zcode daemon start|status|stop
  zcode daemon handoff <session_id> [label]
  zcode mcp list|tools|resources|prompts|add|remove|test [server]
  zcode mcp read <server> <uri>
  zcode mcp prompt <server> <name> [json-args]
  zcode mcp auth login|status|logout [server]
  zcode policy show|validate
  zcode audit verify [path]        Verify the tamper-evident audit log chain
  zcode api schema|serve
  zcode review [working|commit <sha>|branch <base>]
  zcode update | upgrade           Check for updates and self-update
  zcode install [target]           stable | latest | an exact version (pinned installs not yet supported)
  zcode doctor [enterprise]        General installation health check, or managed-policy checks
  zcode ps                         List background (--bg) sessions
  zcode kill|stop <id|pid>         Stop a background session (conversation kept; `attach` reopens it)
  zcode rm <id|pid>                Delete a background session's registry entry
  zcode attach <id|pid>            Reopen a background session's conversation interactively
  zcode logs <id|pid>              Dump a background session's captured output
  zcode respawn [id] [--all]       Stop background session(s) so they can be restarted on this version
  zcode project purge [path] [--dry-run] [--yes]  Delete a project's .zcode/ workspace state
  zcode benchmark run
Flags:
  -m, --model <id>
  -p, --provider <name>
  -n, --name <name>               Name this session (shown in zcode ps and session list)
      --agent <name>
      --agents <json>             Inline custom agent definitions for this process only (not persisted)
      --profile <name>
      --approval-mode, --permission-mode <mode>
                                  default (the default) | tiered-auto | manual | strict |
                                  acceptEdits | plan | bypassPermissions | dontAsk |
                                  auto (approximated: no cloud classifier)
      --dangerously-skip-permissions   Alias for -y/--yolo (a spelling also used by other agentic CLIs)
      --allow-dangerously-skip-permissions  Permit (but do not itself enable) bypassing permission checks
      --sandbox <profile>         read-only | workspace-write | no-network | danger-full-access
      --cwd <path>
  -w, --worktree [name]           Create (or reuse) an isolated worktree for this session
                                  (a WorktreeCreate hook replaces the default git logic)
      --tmux[=classic]            Spawn a detached tmux session rooted at the worktree (needs --worktree)
      --add-dir <dir>             Additional directory to allow tool access to (repeatable)
      --allowedTools, --allowed-tools <tools...>      Pre-approve these tool calls (no prompt); does NOT narrow the tool set
      --disallowedTools, --disallowed-tools <tools...>  Comma/repeatable deny-list of tool names
      --tools <tools...>          Restrict the available tool set; "" disables all, "default" is unrestricted
      --restricted                Restricted mode for evaluation harnesses: removes WebFetch and the built-in tools that run commands or code (name one in --tools to keep it)
                                  Also a lockdown: loads only managed settings and --settings, refuses bypassPermissions, and loads no workspace hooks, .mcp.json, plugins, commands, subagents or skills
      --mcp-config <json-or-path> Load MCP servers from a JSON file or inline JSON string (repeatable)
      --strict-mcp-config         Only use --mcp-config servers, ignoring .mcp.json/managed config
      --plugin-dir <path>         Load a plugin from a directory for this session only (repeatable)
      --plugin-url <url>          Fetch a plugin .zip for this session only (repeatable)
      --session-id <uuid>         Pin the session identifier for this run
      --system-prompt <text>      Full replacement for the default system prompt
      --system-prompt-file <path> Read --system-prompt from a file
      --safe-mode                 Disable CLAUDE.md/skills/plugins/hooks/MCP/commands/output-styles for this run
      --exclude-dynamic-system-prompt-sections
                                  Move per-user context (auto-memory location, cwd, platform, date) out of the system prompt into the first user message, for prompt-cache reuse across users and machines
      --init-only                 Run Setup and SessionStart hooks, then exit without starting a conversation
      --init                      Run Setup hooks with the "init" matcher before the session (--print only)
      --maintenance               Run Setup hooks with the "maintenance" matcher before the session (--print only)
  -d, --debug[=filter]            Enable debug-level logging, optionally with a category filter
      --debug-file <path>         Write debug logs to a file instead of stderr (implies --debug)
      --disable-slash-commands    Disable skills and custom slash commands for this run
      --no-session-persistence    Do not persist this session to disk (--print only)
      --betas <betas...>          API beta headers to include in Anthropic requests (repeatable)
      --chrome | --no-chrome      Override the Chrome bridge for this process only
      --fallback-model <model[,model...]>  Fall back to another model on overload (--print only)
      --effort <level>            low | medium | high | xhigh (degrades to max) | max
      --autocompact <auto|N[k]>   Auto-compact window size (auto, or 100k-1M tokens)
      --ax-screen-reader          Alias for --accessible
      --await-initialize          Block on an `initialize` control_request first (--input-format stream-json only)
      --permission-prompts <host|none>  Who answers permission prompts under --print (default host)
      --brief                     Enable the SendUserMessage agent-to-user-communication tool
      --settings <file-or-json>   Path to a settings JSON file, or inline JSON, loaded as the flag settings source
      --setting-sources <list>    Comma-separated: user,project,local -- restrict which config layers load
      --scope <user|project|local>     Target scope for a settings-writing subcommand
      --output-style <name>       Output style/persona to render responses with
      --permission-prompt-tool <name>  MCP tool name that answers permission prompts non-interactively
  -j, --json                      Emit a single JSON object on stdout (machine-readable mode)
      --print                     Run one prompt non-interactively and exit (headless).
                                  No short alias: -p stays bound to --provider in zcode,
                                  a deliberate divergence from other agentic CLIs' -p, --print.
      --output-format <fmt>       text | json | stream-json (headless; honored with --print/run/exec)
      --input-format <fmt>        text | stream-json (headless; honored with --print/run/exec)
      --max-turns <n>             Cap tool-call rounds (headless); exceeding emits error_max_turns
      --max-budget-usd <x>        Cap estimated spend in USD (headless)
      --json-schema <schema|@file>  Constrain output to a JSON schema (headless)
      --fork-session              Fork the resumed session before running (headless)
      --thinking | --max-thinking-tokens <n>  Set reserved reasoning-token budget (headless)
      --include-partial-messages  Emit per-chunk stream_event messages (stream-json; headless)
      --include-hook-events       Emit hook-lifecycle system events (stream-json; headless)
      --replay-user-messages      Re-emit accepted user messages on stdout (stream-json; headless)
      --forward-subagent-text     Forward subagent text and thinking blocks as assistant/user messages with parent_tool_use_id set (only works with --print and --output-format=stream-json)
      --prompt-suggestions [value]  Enable prompt suggestions. In print/SDK mode, emits a prompt_suggestion message after each turn with a predicted next user prompt
  -V, --version                   Print version and exit
      --no-color                  Disable ANSI colors (also honors the NO_COLOR env var)
      --no-fullscreen
      --no-spinner
      --no-thinking-summary
      --no-stream                 Collect each provider reply in one request instead of streaming it. For a provider or proxy that cannot do server-sent events; costs the per-token output and the salvageable partial on a dropped connection, and spends provider_timeout_ms waiting for the first byte, which on this path is the whole generation
      --preprocessor | --no-preprocessor
      --preprocessor-provider <name>
      --preprocessor-model <id|provider/id>
      --preprocessor-base-url <url>
      --preprocessor-api-key <key>
      --preprocessor-max-output-tokens <n>
      --prompt-label <text>
      --transcript-max-lines <n>
      --append-system-prompt <text>         Inline text appended to system prompt for this run
      --append-system-prompt-file <path>    Read append-system-prompt from a file
      --append-subagent-system-prompt <text>       Text appended to every subagent's system prompt
      --append-subagent-system-prompt-file <path>  Read append-subagent-system-prompt from a file
      --strict
      --approve-high
  -y, --yolo                      Auto-approve high-risk tool calls (use with care)
  -v, --verbose                   Log extra diagnostic info to stderr.
                                  Some other agentic CLIs bind -v to --version; zcode keeps -V for
                                  --version and reserves -v for --verbose, EXCEPT a lone `zcode -v`
                                  (no other args) still prints the version, for compatibility with
                                  scripts written against those CLIs' `-v`-prints-version shape.
  -q, --quiet                     Suppress non-essential output (spinner, thinking summary)
      --log-level <level>         debug | info | warn (default) | error
      --log-format <text|json>    Log format on stderr (json is aggregator-friendly)
      --accessible                Screen-reader friendly: no color, no spinner, no fullscreen, no reasoning-summary animation
      --list-env                  Print every environment variable zcode reads, with current value (secrets redacted)
  -c, --continue                  Resume most recent session
  -r, --resume <id>               Resume specific session by ID

Exit codes:
  0    Success.
  1    Runtime error (provider failure, tool error, non-config problem).
  2    Invalid configuration, flags, or arguments; strict-mode violation.
  130  Interrupted by user (SIGINT / Ctrl+C).
```
