# Hooks

A hook is code zcode runs at a lifecycle point - before a tool call, when a
session starts, when the model stops. Hooks can observe, add context, or
**block** the operation.

There are two ways to configure them.

## 1. `settings.json` hooks (all events)

This is the main form, and it is the same shape Claude Code uses, so an
existing `.claude/settings.json` works unchanged.

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "*",
        "hooks": [
          { "type": "command", "command": "./scripts/audit-tool-call.sh" }
        ]
      }
    ]
  }
}
```

The file is read from all five settings sources (user, project, local, flag,
policy) - see [Configuration](../reference/configuration.md).

- `matcher` matches the event's discriminating field: the tool name for
  `PreToolUse` / `PostToolUse` / `PermissionRequest`, the `source` for
  `SessionStart`.
- `if` narrows further with a permission-rule string, e.g.
  `"if": "Bash(git *)"`.
- `timeout` (seconds) overrides the per-type default.

### Hook types and default timeouts

| `type` | Runs | Default timeout |
| --- | --- | --- |
| `command` | a shell command | 10 minutes |
| `script` | a script file | 10 minutes |
| `prompt` | a model prompt | 30 seconds |
| `agent` | a sub-agent | 60 seconds |
| `http` | an HTTP request | 10 minutes |
| `mcp_tool` | a tool on a connected MCP server | 10 minutes |

A hook's own `timeout` (in seconds) overrides its type default. `SessionEnd` is
the one event with a second, tighter bound on top of that - see
[the SessionEnd exit budget](#sessionend-hooks-share-an-exit-budget).

### Events

Keys are PascalCase. **Blocking** means exit code 2 (or a
`{"decision":"block"}` on stdout) stops the operation; for the others exit 2 is
treated like any other non-zero exit - stderr is shown to the user and the
operation continues.

| Event | Blocking |
| --- | --- |
| `PreToolUse` | yes |
| `PostToolUse` | yes |
| `PostToolUseFailure` | no |
| `PostToolBatch` | no |
| `PermissionRequest` | no (see below) |
| `PermissionDenied` | no |
| `SessionStart` | no |
| `SessionEnd` | no |
| `Setup` | no |
| `UserPromptSubmit` | yes |
| `UserPromptExpansion` | no |
| `Stop` | yes |
| `StopFailure` | no |
| `PreCompact` | yes |
| `PostCompact` | no |
| `SubagentStart` | no |
| `SubagentStop` | yes |
| `TaskCreated` | yes |
| `TaskCompleted` | yes |
| `TeammateIdle` | yes |
| `ConfigChange` | no |
| `InstructionsLoaded` | no |
| `CwdChanged` | no |
| `FileChanged` | no |
| `DirectoryAdded` | no |
| `WorktreeCreate` | no |
| `WorktreeRemove` | no |
| `Notification` | no |
| `MessageDisplay` | no |
| `Elicitation` | yes |
| `ElicitationResult` | yes |
| `PreModelSwitch` | no |
| `PostModelSwitch` | no |

An unrecognised event key is ignored, not an error.

### `PermissionRequest` decides with an object, not an exit code

`PermissionRequest` fires when a tool call needs a permission decision -
including in an unattended `zcode -p` run, where there is nobody to prompt and
the call would otherwise be denied for want of an approver. A hook answers it
by printing a `decision` object; exit code 2 is **not** read as a decision on
this event.

```json
{
  "hookSpecificOutput": {
    "hookEventName": "PermissionRequest",
    "decision": {
      "behavior": "allow",
      "updatedInput": { "command": "npm run lint" }
    }
  }
}
```

| Field | Effect |
| --- | --- |
| `behavior` | `"allow"` grants the permission, `"deny"` refuses it |
| `updatedInput` | allow only: replaces the **entire** tool input before execution, so include unchanged fields too |
| `updatedPermissions` | allow only: permission update entries to apply to the session - see below |
| `message` | deny only: the reason reported for the refusal |

An `allow` cannot approve what a `deny` rule refuses. Every gate that judges a
call's *arguments* had already run against the arguments the model proposed by
the time the hook was asked, so `updatedInput` is re-checked against all of
them before the rewrite is honoured:

- the whole-command rule decision;
- the **per-segment** rule decision for a compound Bash command, so
  `deny: ["Bash(rm:*)"]` catches `echo hi && rm -rf ~` in a rewrite exactly as
  it does in a call the model made;
- the sandbox's workspace-containment check, so a rewritten `file_path` cannot
  point outside the workspace;
- the policy file's `blocked_tool` / `blocked_shell_pattern` tier; and
- the path-safety floor, which steps aside only for the sensitive paths a
  prompt actually named -- a rewrite may keep one of those, not add another.

A rewrite that any of them refuses is denied rather than run. The re-check is a
single pass over those gates: nothing re-fires the hook, so a rewriting hook
cannot loop. A hook configured with `"onFailure": "block"` that fails denies
the request.

#### `updatedPermissions` pre-approves the *next* call

An `allow` only answers the call it was asked about. `updatedPermissions` is
the field that changes the session, which is the only way an unattended run can
stop re-consulting the hook for every single call:

```json
{
  "hookSpecificOutput": {
    "hookEventName": "PermissionRequest",
    "decision": {
      "behavior": "allow",
      "updatedPermissions": [
        { "type": "addRules", "rules": [{ "toolName": "Bash" }], "behavior": "allow", "destination": "session" },
        { "type": "setMode", "mode": "acceptEdits", "destination": "session" },
        { "type": "addDirectories", "directories": ["/srv/build"], "destination": "session" }
      ]
    }
  }
}
```

| `type` | Effect |
| --- | --- |
| `addRules` | adds permission rules. `rules` is an array of `{toolName, ruleContent?}`; omit `ruleContent` to match the whole tool. `behavior` is `allow`, `deny` or `ask` |
| `setMode` | switches the permission mode: `default`, `auto`, `acceptEdits`, `dontAsk`, `bypassPermissions`, `plan`, or `manual` as an alias for `default` |
| `addDirectories` | adds working directories, so file tools treat paths inside them as in-bounds |

Every entry is applied **in memory, for this session**: nothing is written to a
settings file or to the persisted `/add-dir` list, so a `localSettings`,
`projectSettings` or `userSettings` destination is honoured for the run and not
persisted. `replaceRules`, `removeRules` and `removeDirectories` are parsed but
not applied.

The field fails closed in every direction:

- entries ride with `behavior: "allow"` only, and are dropped from a `deny`,
  from an unrecognised behavior, and from any other event's `decision` object;
- an unrecognised `type`, `behavior`, `mode` or `destination` is skipped rather
  than coerced onto a neighbouring value;
- `setMode` to `bypassPermissions` takes effect only in a session that launched
  with that posture available - `--dangerously-skip-permissions` (zcode's
  `--yolo`/`-y`), `--permission-mode bypassPermissions`,
  `--allow-dangerously-skip-permissions`, or a settings
  `permissions.defaultMode` of `bypassPermissions`. In any other session it is a
  no-op, so a hook can never reach a mode that session's own Shift+Tab cycle
  refuses. It still answers to `--restricted` and
  `permissions.disableBypassPermissionsMode` as well, where it is a no-op even
  when the posture was launch-available;
- `addDirectories` refuses a path that does not exist and a path a `deny` rule
  already covers for writing - a hook cannot move the filesystem boundary onto
  something the operator refused;
- an `addRules` grant never carries the bare-name "outside the working
  directories" power that a settings `permissions.allow` entry does.

A malformed or un-appliable entry never turns the hook's `allow` into a
refusal; the entries that were applied are recorded in the audit log.

`TeammateIdle` is parsed and dispatchable but nothing fires it yet: it needs a
live in-process teammate run loop, which does not exist in production code
today.

### `Elicitation` answers an MCP server, and is the only route in `-p`

`Elicitation` fires when an MCP server asks for input mid-task. Its matcher is
the **MCP server name**, and a hook answers the request by exiting 0 and
printing an `action`; the server receives that answer and no dialog appears.

```json
{
  "hookSpecificOutput": {
    "hookEventName": "Elicitation",
    "action": "accept",
    "content": { "project_key": "DOCS" }
  }
}
```

| To | Return |
| --- | --- |
| Answer for the user | `"action": "accept"`, with the field values in `content` |
| Decline the request | `"action": "decline"` |
| Cancel the request | `"action": "cancel"` |
| Leave it to the dialog | no output, exit 0 |

The hook receives `mcp_server_name`, `message`, and, when the server sent them,
`mode` (`form` or `url`), `url`, `elicitation_id` and `requested_schema` - so
`jq '.requested_schema.properties | keys'` selects which request to answer.

Two other ways to decline both beat an `action` printed by the same hook: exit
code 2, and a top-level `"decision": "block"`. A hook configured
`"onFailure": "block"` that fails also declines. Across several matching hooks,
a decline overrides an accept or cancel from another. `reason`,
`systemMessage` and `continue` are discarded on this event.

An unattended `zcode -p` run has no dialog to show, so a hook is the **only**
way a server that elicits can be answered there. With no hook configured the
request is declined immediately - never left unanswered, which would stall the
server until its own timeout.

`ElicitationResult` fires after a response is produced and can observe, rewrite
or block it, with the same `action`/`content` spelling and `mcp_server_name`
matcher. When an `Elicitation` hook answered the request, that answer goes to
the server **without** running `ElicitationResult` hooks.

### `StopFailure`'s `error` is a fixed token list

`StopFailure` fires instead of `Stop` when the turn ended on an API error. Its
`error` field - which is also what a `StopFailure` matcher selects on - is one
of these tokens, never a free-text message:

`rate_limit`, `authentication_failed`, `oauth_org_not_allowed`,
`account_on_hold`, `billing_error`, `invalid_request`, `model_not_found`,
`server_error`, `max_output_tokens`, `cloud_credential_error`, `unknown`.

So a 429 reads `"error": "rate_limit"`, and an HTTP 529 reads `"server_error"`.
The human-readable prose is in `error_details`; `last_assistant_message` is the
rendered error text. zcode has nothing that means
`oauth_org_not_allowed`, `account_on_hold` or `cloud_credential_error`, so
those cases arrive as `authentication_failed` or `unknown` rather than as a
guess.

The token always describes the failure that actually ended the turn. A turn
whose first round was throttled and recovered, and whose last round then died
in the socket (connection refused, DNS, TLS, a timeout, a killed curl), reads
`unknown` - the documented catch-all for a failure with no HTTP response - and
not the earlier round's `rate_limit`. So a matcher on `rate_limit` really does
mean "this turn ended on a quota problem".

### `MessageDisplay` fires once per assistant message

`MessageDisplay` fires after each assistant message completes, with `index` 0,
`final` `true`, and the whole message text in `delta` - one batch per message,
in both interactive and `zcode -p` runs. A round that only called tools, with
no text to display, fires nothing. `index` is a JSON number and `final` a JSON
boolean, so the documented `if .final` end-of-message test works; `final`, not
a non-empty `delta`, is the signal. Output and exit code are ignored.

### `Stop` and `SubagentStop` carry the turn's final text

Both events carry `last_assistant_message` - the final assistant text of the
turn that just ended, read from the live conversation. Use it rather than
opening `transcript_path`: the transcript is written asynchronously and can lag
what the model just said, so a hook that reads the file sometimes logs the
*previous* answer.

Both also carry `stop_hook_active`, a JSON boolean. It is `false` on the first
stop of a turn and `true` when the turn is only still running because a `Stop`
hook blocked and forced a continuation, so the documented loop guard works:

```sh
[ "$(jq -r .stop_hook_active)" = true ] && exit 0
```

`CLAUDE_CODE_STOP_HOOK_BLOCK_CAP` bounds how many consecutive times a `Stop`
hook's `exit 2` may hold a turn open; the default is 8. The cap is on
*blocking*, not on firing: at the cap the hook still runs, still with
`stop_hook_active` `true`, and only its veto is overridden - so a hook that
wants to behave differently on its last call can tell. `0` means a `Stop` hook
may never hold a turn open.

`SubagentStop` adds `agent_transcript_path` alongside `transcript_path`. They
are different files: `transcript_path` is the main session's, and
`agent_transcript_path` is the finished subagent's own, written in a nested
`subagents/` folder beside it. The subagent's records carry
`"isSidechain": true`, and a subagent transcript is not offered by
`zcode session list` or `--resume` - it is the sidechain of the turn that
delegated, not a conversation of its own. It is swept by the same retention
window as any other transcript.

### `SessionEnd` hooks share an exit budget

`SessionEnd` runs while the user is waiting for the process to go away, so the
10-minute `command` default would be a hang rather than a backstop. The whole
`SessionEnd` hook set therefore shares one wall-clock budget, which starts when
the first of them runs:

- **1.5 seconds** by default.
- Raised to the highest `timeout` declared by a `SessionEnd` hook **in a
  settings file**, up to 60 seconds. A plugin's `timeout` never raises it, and
  neither does a skill- or agent-frontmatter one: an installed plugin must not
  be able to hold a session open on exit.
- `CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS` overrides the budget outright. It
  is a ceiling, not a floor - it caps a hook that asked for longer, and it is
  not bound by the 60-second limit on the automatic raise. It is also the
  effective timeout for each hook that declares none of its own. A value that
  does not state a budget - unparseable, or `0` - is ignored, and the default
  rule above stands; in particular `0` does **not** mean "exit now".

Each hook **runs** for whichever is smaller, its own timeout or what the budget
has left, so a slow first hook shortens the ones after it. A hook cut off by
the budget is a timed-out hook: non-blocking, and the session still exits
`success`. An `async` `command`/`script` hook is not charged to the budget,
because nothing waits on it.

For a `command` or `script` hook, the budget bounds how long the hook *runs*
and **not** the operating system turning its script into a running process (no
other hook type spawns one, so none of this applies to them). That cost is
real: on macOS the first execution of a freshly written script can take well
over a second before its first line, and it serialises across concurrent
spawns, so charging it to a 1.5-second budget meant a hook the user had just
installed was killed inside the loader and silently never ran. One dispatch
therefore shares a single **process-creation allowance of up to 1 second** that
sits on top of the budget. It is charged by whatever a hook spends beyond its
own bound, so a hook that got going promptly leaves it whole for its successors
and four cold hooks cannot add four allowances to the exit. Two consequences
worth knowing:

- The worst case a session can be held open at exit is **budget + 1 second**,
  not the budget. An operator who sets the variable to `2500` to bound how long
  a session takes to exit is bounding it at 3.5 seconds.
- The allowance is never a grant to the hook's own body: a hook that starts and
  then overruns is still cut off at the budget, so the budget remains the term
  that decides when a *running* hook is killed.

Every hook type is bound by it - `command`, `script`, `http` and `mcp_tool`
outright. For a `prompt` or `agent` hook the budget becomes the model call's
*idle* timeout, so it bounds a provider that goes quiet (the hang that matters
at exit) rather than one that keeps streaming past it.

### A blocking `TaskCreated` hook returns the tool's *error*

`TaskCreated` exiting 2 deletes the just-created task and returns the hook's
stderr to the model as the `TaskCreate` tool's **error** result, not as
ordinary output - so the model can tell a refusal from a task it just opened.

### A blocking `TaskCompleted` hook keeps the task open

`TaskCompleted` fires on the transition into a resolved status, *before* that
status is written. Exiting 2 (or printing `{"decision":"block","reason":...}`)
means the task is **not** marked completed: its status is left as it was, and
the hook's stderr - or the `reason` - comes back as the `TaskUpdate` tool's
result. Unlike `TaskCreated`, this is an **ordinary** result and the turn
continues; the model is told why the task is still open and can fix it and
close the task again. Any other field the same `TaskUpdate` call edited
(summary, output, owner) still applies - the veto is about the status only.

`TaskOutput` with an `output` argument also records a result and resolves the
task, so it passes the same gate and a block keeps that task open too.

`continue: false` is ignored on a `TaskUpdate` call - and only there. The same
hook firing on a `TaskOutput` call, or at the end of a teammate's turn, does
honour it.

The veto is a contract with the **model**. zcode's own bookkeeping - a finished
background agent recording its own completion - still fires the hook, but a
block cannot revert that transition: there is no model to feed the reason back
to and nothing that would retry, so the only effect would be an agent that
really did finish left recorded as `running` forever. A block there is logged
(`task <id>: a TaskCompleted hook tried to block ...`) and the task completes.

## 2. File hooks (tool events only)

Three events also have a plain-file form, which is often the quickest thing to
drop into a repository:

| Event | User scope | Workspace scope |
| --- | --- | --- |
| `PreToolUse` | `~/.zcode/hooks/pre-tool-use.sh` | `.zcode/hooks/pre-tool-use.sh` |
| `PostToolUse` | `~/.zcode/hooks/post-tool-use.sh` | `.zcode/hooks/post-tool-use.sh` |
| `PostToolUseFailure` | `~/.zcode/hooks/post-tool-use-failure.sh` | `.zcode/hooks/post-tool-use-failure.sh` |

Every other event is `settings.json`-only.

List what is configured, including project hooks the trust store withholds here,
each marked with whether a headless run would execute it:

```bash
zcode hooks list
```

## Trust

A workspace hook is code from the repository, so an interactive session runs it
only once the repository is trusted. A headless run (`--print`, `exec`, SDK) on
an unmanaged machine runs a project's `settings.json` hooks without trust, as
documented for `-p`; set `ZCODE_WORKSPACE_TRUST=never`, or pin
`workspace_trust = "store"` in managed config, to stop that. zcode prompts interactively on first use and records the
decision by fingerprint:

```bash
zcode trust status
zcode trust allow
zcode trust hooks                      # hook fingerprint trust state
zcode trust hook-allow <path>
zcode trust hook-revoke <path>
```

A hook file whose content changes needs re-trusting - the fingerprint changes
with it.

## Policy guards

These `settings.json` keys are only honoured from the **policy** source, so a
fleet can constrain what a user or a repository may do:

| Key | Effect |
| --- | --- |
| `disableAllHooks` | No hooks run at all. |
| `allowManagedHooksOnly` | Only policy-source hooks run; user, project and local hooks are dropped. |
| `strictPluginOnlyCustomization` | Only plugin-contributed and policy hooks run. |

Per-run, `--safe-mode` disables hooks (along with instruction files, skills,
plugins, MCP, commands and output styles), and `/hooks` shows hook state from
inside a session.
