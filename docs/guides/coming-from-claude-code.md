# Coming from Claude Code

zcode is **drop-in compatible with an existing `.claude` configuration**. It
reads `~/.claude` and `.claude/` directly - there is nothing to convert,
import, or copy. If a machine or repository is already set up for Claude Code,
`zcode` picks that setup up unchanged.

Every row below is a real code path with a test behind it; the "zcode
equivalent" column is the native location zcode also reads.

## What is read as-is

| Claude Code artifact | What zcode does with it | zcode's own location |
| --- | --- | --- |
| `~/.claude/settings.json` | Read as the **user** settings source, merged with zcode's own user file | `~/.zcode/settings.json` |
| `./.claude/settings.json` | Read as the **project** settings source (this is the only project path - there is no `.zcode/settings.json`) | - |
| `./.claude/settings.local.json` | Read as the **local** settings source | - |
| the OS managed-settings file | Read as part of the **policy** source | `~/.zcode/policy/settings.json` |
| `~/.claude/skills/` | Skills, user scope. Rescanned on every lookup, so a skill added mid-session is live on the next turn | `~/.zcode/skills/` |
| `./.claude/skills/` | Skills, workspace scope | `.zcode/skills/` |
| `~/.claude/agents/` | Sub-agent definitions, user scope | `~/.zcode/agents/` |
| `~/.claude/commands/` | Reusable prompt commands, user scope | `~/.zcode/commands/` |
| `~/.claude/plugins/` | Plugins (each a directory with its own `plugin.json`) | `~/.zcode/plugins/`, `.zcode/plugins/` |
| `~/.claude/output-styles/` | Output styles, user scope | `~/.zcode/output-styles/` |
| `./.mcp.json`, `~/.claude.json` | MCP server definitions, merged with the `zcode mcp add` registry | `~/.zcode/mcp/servers.json` |
| `CLAUDE.md` | Instruction file, discovered from the current directory up to the repo root | `ZCODE.md` (also `AGENTS.md`, `GEMINI.md`) |
| `./.claude/rules/*.md` | Reachable through `@path` imports from an instruction file | - |

## What wins when both exist

The rule is the same in every case: **zcode's own location wins a tie**, and
Claude Code's location is the fallback.

- `settings.json`, user scope: both `~/.claude/settings.json` and
  `~/.zcode/settings.json` are read and merged; on a shared key, the `~/.zcode`
  value wins.
- Policy scope: zcode's `~/.zcode/policy/settings.json` and the OS
  managed-settings file are both read; on a shared key the **managed** file
  wins, because that layer exists precisely to be unoverridable.
- Skills, agents, commands, plugins, output styles: the `.claude` root is
  scanned first and the `.zcode` root second, so a consumer that takes the
  first same-named match keeps favouring the zcode-native install.
- `config.toml` has no `.claude` equivalent at all. zcode-native keys live
  only in `config.toml` / the managed layer.

`zcode config path` prints the files this machine reads, and
`zcode config show` the resolved result. Those two commands settle any
question about precedence faster than this page can.

## What is honoured out of `settings.json`

The `settings.json` layer carries the things that are not zcode-native config:

- `permissions` - allow / deny / ask rules in the `Tool(content)` grammar
  (`Bash(npm install)`, `Edit`, `Bash(*)`, or a bare `Edit` for a tool-wide
  rule). A `deny` beats an `allow` at match time, not by source order.
- `hooks` - lifecycle hooks keyed by PascalCase event name
  (`PreToolUse`, `SessionStart`, ...). See [Hooks](hooks.md).
- `env` - environment variables applied to the session.
- `availableModels` - the model allow-list, plus `enforceAvailableModels`. The
  list constrains every model selection (`--model`, a `model` key in any
  settings scope, an agent definition's `model:`, the model Claude passes with
  an `Agent` call): one outside the list does not take effect and the listed
  model is used instead. `enforceAvailableModels` extends that to a model that
  reaches the pre-call gate by another route, and to a `modelOverrides` entry
  whose mapped id is not in the list. The pair selects the model the session
  runs on, so a project/local `settings.json` sets it only in a trusted tree.
- The policy-scope guards `disableAllHooks`, `allowManagedHooksOnly` and
  `strictPluginOnlyCustomization`.

Keys zcode does not recognise are ignored rather than fatal, and an oversize
(over 256 KiB) or unparseable `settings.json` is skipped rather than failing
the session - so a file written by a newer Claude Code will not stop zcode
starting.

## Things that differ

| | Claude Code | zcode |
| --- | --- | --- |
| `-p` | `--print` | **`--provider`**. zcode has `--print` with no short alias; `-p openai` selects a provider. |
| `-v` | `--version` | `--verbose`. `-V` is `--version`; a bare `zcode -v` with no other arguments still prints the version, for script compatibility. |
| import command | `claude import` | not needed - the `.claude` artifacts above are read in place. |
| native config | - | `config.toml` plus a strict managed layer (`managed.toml`, `managed.d/*.toml`) for fleet control. |
| providers | - | OpenAI, OpenAI-compatible, Anthropic, Gemini, DeepSeek, local (Ollama) and a deterministic `mock` provider. |

Permission modes accept the spellings you already use: `--permission-mode` is
an alias of `--approval-mode`, and `acceptEdits`, `plan`,
`bypassPermissions`, `dontAsk` and `auto` are all accepted alongside zcode's
own `tiered-auto` / `manual` / `strict`. `--dangerously-skip-permissions` is an
alias of `-y` / `--yolo`. `auto` is approximated: there is no cloud classifier
behind it.

## Trying it without touching anything

`--safe-mode` disables `CLAUDE.md`, skills, plugins, hooks, MCP, commands and
output styles for one run, which is the quickest way to tell whether a
behaviour comes from your existing configuration or from zcode itself:

```bash
zcode --safe-mode run "what provider and model am I on?"
```

`--setting-sources user,project,local` restricts which settings layers load at
all, and `--settings <file-or-json>` adds a one-off layer on top.

zcode is an independent project, not affiliated with or endorsed by Anthropic.
Claude and Claude Code are trademarks of Anthropic.
