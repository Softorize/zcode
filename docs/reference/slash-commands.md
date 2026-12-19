# Slash-command reference

Generated from the `GROUPS` table in `src/cli/repl_help.zig` by
`scripts/generate_docs_reference.sh`. Do not edit by hand --
`scripts/ci/check_docs_commands.sh` fails CI when this file and the source
table disagree.

These are the commands available at the interactive prompt. Inside a session,
`/help` shows the same catalogue, `/help all` includes the entries marked
*extra* below, and `/help keys` shows the keyboard reference.

Entries marked *extra* are zcode-only commands (or alternative spellings of a
canonical command). They are fully dispatchable; they are just hidden from the
default `/help` screen to keep it scannable.

## Getting started

| Command | Description |
| --- | --- |
| `/help` | Show this screen |
| `/help keys` | Show the fullscreen keyboard and leader-key reference |
| `/help commands` | Show the full slash-command catalog |
| `/help all` | Show the full catalog, including zcode-only extras hidden by default |
| `/exit, /quit` | Exit the session |
| `/version, /v` | Print the zcode build version |
| `/whoami` | One-line provider/model/agent/version |
| `/pwd` | Show the current shell working directory |
| `/cd [path]` | Change shell cwd (default: ~). Subsequent tools run there. |
| `/! <cmd>` | Run an interactive terminal command attached to your terminal |
| `/init` | Drop a starter ZCODE.md skeleton in the current cwd |
| `/config [key]` | Show config; /config set <key> <value> to change |
| `/features` | Show feature gates and kill switches |
| `/context` | Show what is consuming the context window |
| `/fast [on|off]` | Toggle between fast (sonnet/flash) and quality (opus/pro) models |
| `/brief [on|off]` | Toggle compact brief view for the fullscreen transcript |
| `/color <name|default>` | Set the session prompt-bar accent color (or on|off for ANSI) |
| `/status` | Show runtime config (provider, model, policy) |
| `/session` | Show session id and turn count |
| `/doctor` | Run diagnostics on the zcode installation |
| `/errors` | Show recent errors recorded in the in-memory ring (for bug reports) |
| `/clear` | Clear the current conversation |
| `/reset` | Reset the session to a fresh state |
| `/usage` | Show token and budget usage summary |
| `/cost` | Show session cost estimation |
| `/compact` | Force a conversation compaction snapshot |
| `/copy [N]` | Copy the last assistant response (or the Nth-latest) to the clipboard |
| `/transcript` | Open the transcript pager with search, export, and scrollback dump *(extra)* |
| `/todos` | Show the current open-task checklist |
| `/tasks, /bashes` | List and manage tracked background tasks |
| `/teams` | Show local team metadata and recent team message status *(extra)* |
| `/bridge` | Show browser and MCP bridge status for this local runtime *(extra)* |
| `/files` | List files the model has Read or Edited this session *(extra)* |

## Input & keyboard

| Command | Description |
| --- | --- |
| `? on empty prompt` | Open the shortcuts panel with palette/model/density/runtime controls |
| `Ctrl+X H` | Open the command palette (fullscreen) |
| `Ctrl+X A` | Open the runtime and automation panel (fullscreen) |
| `Ctrl+X S` | Open the session switcher (fullscreen) |
| `Ctrl+X M / F / G / T / P / B` | Leader actions: model, files, search, tasks, theme, density |
| `Tab Tab` | Toggle clean/full density when no picker or completion is active |
| `Shift+Enter` | Insert newline (multiline compose) |
| `Ctrl+J` | Insert newline -- works in every terminal with no setup |
| `Shift+Tab` | Cycle mode: execution / planning / brainstorm |
| `Tab` | Autocomplete slash commands and @file references (fullscreen) |
| `Ctrl+R` | Search previous prompts for the current workspace (fullscreen) |
| `Ctrl+Shift+F` | Search the workspace with file/line preview (fullscreen) |
| `Ctrl+L` | Force a clean redraw of the fullscreen UI |
| `Ctrl+E` | Open the transcript pager; inside it Ctrl+E toggles compact/expanded view |
| `Ctrl+O` | Collapse or restore the transcript pane (fullscreen) |
| `Ctrl+T` | Open the live todo checklist overlay (fullscreen) |
| `Ctrl+Shift+B` | Toggle brief mode (dense transcript with collapsed assistant replies) |
| `Shift+Up` | Open message actions for recent transcript items (fullscreen) |
| `Ctrl+V` | Paste an image from the clipboard into the prompt as a temp PNG path |
| `/! command` | Launch vim/less/ssh/top-style commands outside the transcript UI |
| `Esc / i / a / dd / yy / p` | Core vim insert/normal editing when /vim is enabled |
| `Ctrl+_ / Ctrl+Shift+-` | Undo the last prompt edit (fullscreen) |
| `Ctrl+G / Ctrl+X Ctrl+E` | Edit the current prompt in $VISUAL / $EDITOR |
| `Ctrl+X Ctrl+K` | Press twice to stop tracked background tasks |
| `Ctrl+S` | Stash the current prompt, or restore the stashed draft |
| `Ctrl+P / Ctrl+Shift+P` | Quick open files with preview (fullscreen) |
| `Alt+P` | Open the model picker (fullscreen) |
| `Alt+O` | Toggle fast mode (fullscreen) |
| `Alt+T` | Open the reasoning-summary dialog (fullscreen) |
| `Ctrl-U / Cmd-Backspace` | Clear the current input line |
| `Ctrl-W / Alt-Backspace` | Delete the previous word |
| `Paste / drag-drop` | Paste text or image paths; large text pastes auto-store to temp files |

## Modes & planning

| Command | Description |
| --- | --- |
| `/mode [name]` | Show or set the mode: execution, planning, brainstorm or review *(extra)* |
| `/density [full|clean]` | Show or set fullscreen UI density |
| `/brief` | Toggle brief mode for the fullscreen transcript |
| `/focus` | Toggle focus view: just the recent exchange, not the full scrollback |
| `/vim` | Toggle vim editing for the fullscreen prompt *(extra)* |
| `/tui [default|fullscreen]` | Show or report the terminal UI renderer |
| `/plan <action>` | Plan actions: approve | discuss | cancel |
| `/approve` | Approve the saved plan and run it *(extra)* |
| `/approve-plan` | Same as /approve *(extra)* |
| `/advisor [on|off]` | Advice only: zcode reads but changes nothing *(extra)* |
| `/autofix-pr` | Review this branch against main and fix what is found *(extra)* |
| `/yolo` | Open the auto-mode dialog (fullscreen) or toggle YOLO inline *(extra)* |
| `/effort [level]` | Show or set reasoning effort (auto|low|medium|high|max) |
| `/format json <schema>` | Enforce a JSON schema on the next response |
| `/format clear` | Clear any pending response schema |

## Models & providers

| Command | Description |
| --- | --- |
| `/models` | List models for the active provider *(extra)* |
| `/model` | Choose the model |
| `/model current` | Show active provider / model |
| `/model <id>` | Switch active model (or provider/model) |
| `/fast` | Toggle fast mode for the current model |
| `/memory` | Show or edit persistent memory entries |
| `/theme` | Open the theme picker (fullscreen) or list themes inline |
| `/theme current` | Show the current theme setting and resolved palette |
| `/theme syntax on|off` | Persist code-block syntax highlighting on or off |
| `/preprocessor` | Show session preprocessor settings |
| `/preprocessor on|off` | Enable or disable the preprocessor |
| `/preprocessor list [prov]` | List preprocessor models |
| `/preprocessor <id>` | Switch preprocessor model |
| `/lang` | Show the preferred response language |
| `/lang <language>` | Set the preferred response language (e.g. Spanish, ja) |
| `/lang clear` | Clear the preferred language (default to English) |

## Sessions

| Command | Description |
| --- | --- |
| `/new` | Start a new session |
| `/resume [id]` | Resume a session by id, or open the interactive picker with no id (alias /continue) |
| `/rename <label>` | Rename the current session |
| `/export [path]` | Export the current session bundle |
| `/rewind [n]` | Open the rewind selector in fullscreen, or rewind the last n assistant turns |
| `/session checkpoint [name]` | Save a workspace-aware checkpoint |
| `/session checkpoints` | List checkpoints for the current session |
| `/session restore [name]` | Restore a checkpoint and switch sessions |
| `/session fork [name]` | Fork the current session |
| `/branch [name]` | Create a branch of the current conversation at this point |
| `/fork [prompt]` | Copy this conversation into a new background session and keep working here |

## Agents, skills & styles

| Command | Description |
| --- | --- |
| `/agents` | List available agents |
| `/agent current` | Show the active agent *(extra)* |
| `/agent <name>` | Activate an agent for this session *(extra)* |
| `/agent none` | Clear the active agent *(extra)* |
| `/skills` | List available skills |
| `/skill <name> ...` | Show or run a skill *(extra)* |
| `/hooks` | List installed hooks |

## Plugins & commands

| Command | Description |
| --- | --- |
| `/plugins` | List installed plugins |
| `/plugin <name>` | Show plugin details |
| `/plugin install <name>` | Install a marketplace plugin |
| `/plugin uninstall <name>` | Remove an installed plugin |
| `/plugin update <name>` | Reinstall a plugin from its catalog |
| `/commands` | List reusable commands *(extra)* |
| `/command <name> ...` | Show or run a reusable command |
| `/command install <name>` | Install a marketplace command |
| `/command uninstall <name>` | Remove an installed command |
| `/command update <name>` | Reinstall a command from its catalog |

## Marketplace

| Command | Description |
| --- | --- |
| `/marketplace sources` | List registered marketplace catalogs |
| `/marketplace add <name> <url> [sha256]` | Add and refresh a source |
| `/marketplace remove <name>` | Remove a marketplace source |
| `/marketplace refresh [name]` | Refresh marketplace caches |

## MCP (Model Context Protocol)

| Command | Description |
| --- | --- |
| `/mcp` | List MCP servers |
| `/mcp tools <server>` | List tools discovered from an MCP server |
| `/mcp resources <server>` | List resources from an MCP server |
| `/mcp templates <server>` | List resource templates |
| `/mcp read <server> <uri>` | Read an MCP resource |
| `/mcp prompts <server>` | List prompts from an MCP server |
| `/mcp prompt <server> <name>` | Get an MCP prompt (optional JSON args) |
| `/mcp subscribe <server> <uri>` | Subscribe to resource updates |
| `/mcp notifications [server]` | Show queued MCP notifications |
| `/mcp auth login <server>` | Set MCP auth (token or oauth:url) |
| `/mcp auth logout <server>` | Remove MCP auth |

## Git & review

| Command | Description |
| --- | --- |
| `/review [target]` | Review working changes, commit, or branch *(extra)* |
| `/commit [context]` | Stage changes and create a git commit *(extra)* |
| `/pr [context]` | Push branch and open a pull request via gh *(extra)* |
| `/pr-comments [target]` | Fetch PR review comments *(extra)* |
| `/pr-status` | Show PR review state (approved/pending/changes_requested) *(extra)* |
| `/diff [target]` | Show a unified diff for working changes |
| `/open, /quick-open` | Open the quick-open file picker (fullscreen) *(extra)* |
| `/security-review` | Run the security review flow |
| `/worktree [path]` | Show or switch git worktree context *(extra)* |

## Trust, policy & sandbox

| Command | Description |
| --- | --- |
| `/trust` | Show repo trust status *(extra)* |
| `/trust hooks` | Show hook fingerprint trust state *(extra)* |
| `/trust hook allow <path>` | Trust a workspace hook fingerprint *(extra)* |
| `/trust hook revoke <path>` | Revoke a trusted hook fingerprint *(extra)* |
| `/trust marketplace` | Show marketplace allow/block policy *(extra)* |
| `/trust marketplace allow <prefix>` | Allow a remote source prefix *(extra)* |
| `/trust marketplace block <prefix>` | Block a remote source prefix *(extra)* |
| `/policy` | Print the effective policy *(extra)* |
| `/permissions` | Show and manage approval permission rules |
| `/sandbox` | Show the current sandbox configuration *(extra)* |
| `/sandbox-toggle` | Cycle through sandbox profiles *(extra)* |

## Workspace & setup

| Command | Description |
| --- | --- |
| `/init` | Initialize zcode in the current workspace |
| `/onboarding` | Run the first-launch onboarding flow *(extra)* |
| `/add-dir <path>` | Add a directory to the workspace scope |
| `/env` | Show detected environment info (platform, shell, cwd, ...) *(extra)* |
| `/env list` | List session env vars applied to spawned shell commands *(extra)* |
| `/env set NAME=VAL` | Set a session env var for subprocess children *(extra)* |
| `/env unset NAME` | Drop a session env var *(extra)* |
| `/env clear` | Clear all session env vars *(extra)* |
| `/env registry` | List every environment variable zcode reads (provider keys redacted) *(extra)* |
| `/keybindings` | Open the context-aware keybindings file in your editor |
| `/styles, /style [name]` | Open the output style picker (fullscreen) or list/switch styles inline *(extra)* |
| `/reload` | Reload prompt-side keybindings from disk without restarting *(extra)* |
| `/reload-plugins` | Rescan and reload installed plugins |

## Updates & feedback

| Command | Description |
| --- | --- |
| `/upgrade` | Upgrade zcode to the latest release |
| `/update` | Alias for /upgrade |
| `/release-notes` | Show release notes for the current version |
| `/changelog` | Show the project changelog |
| `/feedback` | Send feedback to the maintainers |
| `/issue [title]` | Open a GitHub issue for the project *(extra)* |

