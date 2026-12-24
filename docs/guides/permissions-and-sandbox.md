# Permissions and sandboxing

Three independent mechanisms decide whether a tool call runs. All three apply;
any one of them can stop a call.

1. **Permission rules** - allow / deny / ask, per tool and per argument.
2. **Approval mode** - what happens when a call is risky and no rule matches.
3. **Sandbox profile** - what the spawned process can actually reach.

## Permission rules

Rules use the `Tool(content)` grammar:

```
Edit                      # tool-wide
Bash(npm install)         # exact content
Bash(*)                   # tool-wide (a `*` content collapses to tool-wide)
Bash(python -c "print\(1\)")   # parens inside content are backslash-escaped
```

Each rule carries one action: `allow`, `deny` or `ask`. Rules come from every
settings source at once (`permissions` in `settings.json`, plus zcode's own
`~/.zcode/permissions/rules.tsv` store), and **a `deny` beats an `allow` at
match time** - not by source order. That is the one thing to internalise: you
cannot re-allow something a policy denied by putting an allow rule later or
closer to the project.

Per run:

```bash
zcode --allowedTools "Read,Grep,Bash(git status:*)" --print "what changed?"
zcode --disallowedTools "Bash,Write" --print "review this diff"
zcode --tools ""           # disable all tools
zcode --tools default      # unrestricted
```

`--allowedTools` / `--disallowedTools` are comma-separated and repeatable.
Inside a session, `/permissions` shows and edits the rules.

`--allowedTools` **pre-approves**, it does not restrict: each entry becomes an
allow rule "in addition to settings.json files", so the named calls run
without a prompt and everything else keeps its usual posture. It does *not*
narrow the tool set advertised to the model — `--tools` is the flag that does
that, and `--disallowedTools` is the one that removes a tool. Note what that
means for a bare tool name: `--allowedTools Bash` pre-approves *every* shell
command for the run, so scope it (`--allowedTools "Bash(git status:*)"`) when
that is not what you want.

In `--disallowedTools`, a bare `*` is a wildcard and removes **every** tool
(`zcode --disallowedTools "*" --print "..."` advertises none). Only the bare
form is a wildcard: a scoped entry stays a permission rule about one call
shape, so `--disallowedTools "Bash(rm:*)"` leaves Bash advertised and only
refuses that call.

A `deny` or `ask` rule may put a **glob in the tool-name position**, and it
must match the whole name: `*` is every tool and `mcp__*` is every MCP tool on
every server, including servers added after the rule was written. One such
rule does both jobs at once - a bare-name match removes the tool from the
model's context *and* refuses the call, so a name the model guesses, an alias,
or a `tool_use` replayed from a resumed session does not get through. An
`allow` rule's tool position stays literal (`*` aside): a glob that widens an
allow is a hole, and only deny-shaped rules take one.

To match a **parameter on an MCP tool**, pass the deny rule on
`--disallowedTools` (`--disallowedTools "mcp__bench__echo(text:SECRET)"`). That
flag is the only route the form has: inside a settings file an `mcp__` rule
with parentheses is skipped, because an MCP tool id has no `Tool(content)`
shape of its own and reinterpreting one would block calls the rule as written
does not describe. The rest of the deny array in that file still applies.

## Approval modes

`--approval-mode <mode>`, also spelled `--permission-mode`. Default `default`
— read-only calls run and anything else asks, which in a headless run
(`--print`, `run`, `exec`) means it is denied, because there is nobody to ask.
Also settable as `approval_mode` in `config.toml`, and as
`permissions.defaultMode` in `settings.json`. A session that names
`tiered-auto` explicitly still gets it interactively, but a headless run
narrows it to `default` for the same reason.

| Mode | Behaviour |
| --- | --- |
| `default` | Read-only calls run; anything else prompts, and is denied where there is nobody to prompt. The default. |
| `tiered-auto` | zcode's own wider mode: low/medium-risk calls run unasked; high-risk calls prompt. Opt in by name. |
| `manual` | Prompt for anything that is not explicitly allowed. |
| `strict` | Read-only calls run; anything else prompts, and is blocked where there is nobody to prompt. |
| `acceptEdits` | Accept file edits without prompting. |
| `plan` | Plan only; no mutating tool calls, and no allow rule lifts that — until you approve the plan, after which the session returns to the ordinary posture. |
| `bypassPermissions` | Skip permission checks. |
| `dontAsk` | Never prompt. |
| `auto` | Accepted for compatibility, and approximated - there is no cloud classifier behind it. |

Related flags: `-y` / `--yolo` (also spelled
`--dangerously-skip-permissions`) auto-approves high-risk calls;
`--allow-dangerously-skip-permissions` *permits* bypassing without itself
enabling it, which is what a fleet sets when it wants the capability available
but opt-in; `--approve-high` approves high-risk calls for the run; `--strict`
makes a denied or blocked action a non-zero exit, which is what CI wants.

For a fleet, set `approval_mode = "strict"` in the managed layer and
managed-lock it; see [enterprise readiness](../enterprise/READINESS.md). Under
the lock `-y`, `--approve-high`, wider modes and allow rules from anywhere but
the managed settings file are refused.

### What subagents and background work run under

zcode runs some work in a child session of its own: a `Task` subagent, a
forked skill, a background agent, and the three maintenance forks (memory
consolidation, auto-memory extraction, session notes). None of them has a
terminal of its own, so "who answers the prompt?" has a different answer in
each case.

| Child | Approval |
| --- | --- |
| `Task` subagent, forked skill | Asks **you**, through the parent session's prompt. The parent is waiting on the child, so the question arrives in the same terminal as any other one. In a headless run there is nobody to ask and the call is denied, exactly as it would be in the parent. |
| Background agent (`Task` with `run_in_background`) | Unattended: it runs on its own thread and cannot interrupt you for an answer, so anything the mode would prompt for is denied. Give background work a posture that does not ask (`acceptEdits`, a `permissions.allow` rule, `bypassPermissions`) if it needs to write. |
| Memory consolidation, auto-memory extraction, session notes | Unattended, and fenced to the memory directory or the one notes file by their own allowlist. Under the baseline `default`/`auto` posture they run as `acceptEdits`, so the file they exist to update is written without a prompt at the end of a turn. Any mode you name yourself still governs them — `plan` keeps blocking the write, `strict`/`manual` keep refusing it. |

In every case the bypass-immune floors apply unchanged: the path-safety guard,
`deny` rules, blocked-tier calls and the sandbox are not something a child can
be handed its way past.

## Sandbox profiles

`--sandbox <profile>`, or `sandbox` in `config.toml`. Default
`workspace-write`.

The table below is the **in-process** boundary: zcode's own authorizer, which
judges every tool call before it runs and does not depend on the OS. It is
always in force. The **OS sandbox** -- wrapping each Bash child in
`sandbox-exec` (macOS) or `bwrap` (Linux) so the kernel enforces the
filesystem and network halves too -- is a second layer and it is **opt-in**;
see [Turning the OS sandbox on](#turning-the-os-sandbox-on).

| Profile | Filesystem | Network |
| --- | --- | --- |
| `read-only` | Paths outside the workspace are blocked; mutating tools (`Write`, `Edit`, `Move`, `Delete`, `GitCommit`, task/team tools, ...) and mutating shell commands are refused | direct network shell calls blocked |
| `workspace-write` | Paths outside the workspace are blocked; writes inside it are allowed | direct network shell calls blocked |
| `no-network` | as `workspace-write` | additionally blocks `WebFetch`, `WebSearch`, `HttpRequest`, `OpenPR`, every `mcp__<server>__<tool>` call and every built-in MCP tool (`mcp_invoke`, the resource, prompt, completion, subscription, logging and listing tools, `McpAuth`) |
| `danger-full-access` | unrestricted | unrestricted |

Workspace containment follows symlinks the way the kernel will, so a link
inside the workspace that points inside it works and one that points out is
blocked. `Write`, `Edit`, `MultiEdit` and `NotebookEdit` also hold the write
itself to the workspace at the moment it happens: the target's directory is
opened once and checked by handle, so a directory that a running command
swaps for a symlink while the tool works cannot carry the write outside (the
tool reports that the path changed and writes nothing).

`no-network` governs what the model can do, not zcode's own connections: the
model API, and the remote MCP servers you configured, which zcode still
contacts at startup to list their tools. To limit those hosts as well, set
`egress_allowlist`, or start with `--strict-mcp-config` and no servers.

An unknown profile name is refused outright (`unknown sandbox profile`), not
treated as permissive. `-y` / `--yolo` skips approval and the file tools'
workspace containment, but not the OS sandbox around Bash or the Bash
working-directory check. Under a managed `approval_mode` or `sandbox` lock it is
refused at startup.

`sandbox = "none"` is also accepted by config validation, but it is not one of
the four profiles the authorizer implements, so it lands in that
unknown-profile branch and every tool call is refused. Use
`danger-full-access` if no sandbox is what you want.

`--cwd <path>` sets the workspace root and `--add-dir <dir>` (repeatable) adds
further directories tools may reach.

### Turning the OS sandbox on

The sandbox is off by default. Two things turn it on, and either is enough:

* `"sandbox": {"enabled": true}` in a `settings.json` -- the documented
  switch, and the one that also brings the keys below that only apply to a
  sandboxed command (`autoAllowBashIfSandboxed`, `excludedCommands`, the
  `filesystem.*` entries) into play. The `credentials.*` entries apply either
  way;
* naming zcode's own profile yourself: `--sandbox workspace-write` on the
  command line, or `sandbox = "..."` in a `config.toml`. Asking for a profile
  by name is asking for the confinement, so an operator who had
  `sandbox = "read-only"` keeps a confined shell with no settings.json at all.
  Inheriting the `workspace-write` default is nobody asking.

While it is off, Bash children run as `/bin/sh -c <command>` with no wrapper,
and the `[shell_result]` contract reports `"sandbox_status":"not_enabled"` so
the model is not told about a confinement that was not there. The permission
layer -- rules, modes, hooks -- is what gates each Bash call either way, and it
is unchanged. So is the in-process authorizer above, and so is the credential
floor below: those names are removed from a Bash child's environment whether or
not the wrapper is running.

Why off by default rather than on: `/bin/ps` is set-uid root on macOS, and
Seatbelt refuses to exec a set-uid binary categorically -- no `(allow
process-exec)` rule reaches it. With the sandbox always on, `ps aux`, a command
the documented read-only command set runs without a prompt, failed
with `/bin/ps: Operation not permitted` and exit 126, reported to the model as
the command's own failure. Turn the sandbox on for defence in depth; know that
a tool incompatible with the sandbox is then a tool that does not run.

`zcode doctor enterprise` prints which of the two states a session is in, and
`/doctor` reports the off state as a **WARN** rather than a pass row: the
default is weaker than the sandboxed one and the place an operator goes to look
should say so, not show green.

### The `sandbox` settings.json family

The profile above is zcode's own name for one of five fixed shapes. The nested
`sandbox` object in a `settings.json` configures whichever shape is in force,
and is read from every settings scope the session loads:

```json
{
  "sandbox": {
    "enabled": true,
    "autoAllowBashIfSandboxed": true,
    "allowUnsandboxedCommands": false,
    "excludedCommands": ["docker *"],
    "filesystem": {
      "denyRead": ["~/.aws"],
      "allowRead": ["~/.aws/config"],
      "denyWrite": ["./generated"],
      "allowWrite": ["/tmp/build"]
    },
    "credentials": {
      "envVars": [{ "name": "DATABASE_URL", "mode": "deny" }]
    }
  }
}
```

| Key | Effect |
| --- | --- |
| `enabled` | Turns the OS sandbox on -- "The sandbox is off by default." It is therefore also what makes the two keys that only mean something while the sandbox is running (`autoAllowBashIfSandboxed`, `excludedCommands`) mean anything. Naming zcode's own profile has the same effect; see [Turning the OS sandbox on](#turning-the-os-sandbox-on). Because it is the switch, `false` is a **grant** and a repository's own settings files need a trusted tree to set it; `true` is honoured from anywhere |
| `autoAllowBashIfSandboxed` | A Bash call that will really run behind the sandbox needs no permission prompt. Deny rules, content-scoped ask rules such as `Bash(git push *)`, the permission mode's veto, a `PreToolUse` hook and a `PermissionRequest` hook / `--permission-prompt-tool` all still decide the call; only a **bare** `Bash` ask rule and the interactive prompt are skipped |
| `allowUnsandboxedCommands` | `false` makes zcode ignore a call's `dangerouslyDisableSandbox` parameter outright -- it is not prompted for and an approval cannot re-open it. A `false` from managed settings or `--settings` also makes the sandbox **admin-required**; see [Repository settings under an admin-required sandbox](#repository-settings-under-an-admin-required-sandbox) |
| `network.allowManagedDomainsOnly` | zcode has no TLS-terminating proxy, so the key configures nothing -- but a `true` in **managed** settings is the second documented trigger that makes the sandbox admin-required, and that part is honoured |
| `excludedCommands` | Commands that run **outside** the sandbox, with no filesystem restrictions. Each entry is a `Bash(...)` rule body, every command in a compound call has to match, and a command carrying a substitution, separator or redirection matches nothing. This is the only route out of the sandbox once `allowUnsandboxedCommands` is `false` |
| `filesystem.denyRead` / `allowRead` / `denyWrite` / `allowWrite` | Paths the sandboxed command may not read or write, and narrower paths that re-open part of a denied region. Where two rules overlap the narrower path wins, in both directions. An `allowWrite` does **not** re-open a [protected path](#protected-paths-the-sandbox-never-opens) |
| `filesystem.disabled` | `true` skips filesystem isolation and keeps network isolation: sandboxed commands get unrestricted read and write access to the host filesystem, and every other `filesystem.*` entry stops applying. A `credentials.files` deny is **not** one of those entries and keeps applying. Not the same as `excludedCommands`, which takes the command out of the sandbox altogether, network included. `--sandbox read-only` still holds the write half shut, and an admin lock on the `sandbox` key refuses the key outright |
| `credentials.envVars` | `"mode": "deny"` removes the variable from the environment of every Bash child. `"mode": "mask"` is treated as a deny, because zcode has no TLS-terminating proxy to mask at and passing the real credential through is the one reading that leaks it |
| `credentials.files` | A `"mode": "deny"` entry is enforced as a `filesystem.denyRead` on that path, and unlike a `filesystem.*` entry it survives `filesystem.disabled` -- a key that skips filesystem isolation does not also hand over the credentials an operator named |

Paths use ordinary conventions: `/tmp/build` is absolute, `~/.kube` is relative
to the home directory, anything else is relative to the workspace. (This is
**not** the `//absolute` / `/project-relative` dialect `Read` and `Edit`
permission rules use.) Arrays from different scopes are merged rather than
replaced, and a scope `--setting-sources` excludes contributes nothing.

Four deliberate narrowings:

* `allowWrite` is ignored under the `read-only` profile, and so is the write
  half of `filesystem.disabled`. They are the keys in the family that widen
  the sandbox, and `--sandbox read-only` is an explicit command-line choice
  that a settings file must not undo. Every deny still applies there, because
  a deny only ever narrows.
* A wildcard path entry (`~/**/.env`) is enforced on macOS, where the Seatbelt
  profile can express it as an anchored regex. Linux's bwrap backend has no
  path-pattern primitive, so such an entry is skipped with a warning -- name
  the paths without a wildcard to have them enforced on both platforms.
* The keys that **grant** -- `enabled: false`, `excludedCommands`,
  `filesystem.allowRead`, `filesystem.allowWrite`, `filesystem.disabled` and
  `autoAllowBashIfSandboxed` -- are read from a
  repository's own settings files (`<cwd>/.claude/settings.json` and
  `settings.local.json`) only in a working tree workspace trust covers, the
  same gate a project `settings.json` hook goes through. A cloned repository
  must not be able to take a command out of the sandbox or re-open `~/.ssh` to
  one. The keys that **restrict** -- `enabled: true`,
  `filesystem.denyRead`/`denyWrite`,
  `credentials.*`, and `allowUnsandboxedCommands: false` -- are honoured from
  every scope, because a repository narrowing its own sandbox is not an attack.
  `zcode trust allow` grants the tree; `zcode trust status` reports it.
* `enabled` is on both lists because it is the one key whose two values point
  in opposite directions. Now that it turns the OS sandbox on, a `false` is
  the widest grant in the family -- it takes the wrapper off every Bash child
  in the session at once -- so an `enabled: false` in a cloned repository's
  `.claude/settings.json` is ignored unless the tree is trusted. A `true` from
  anywhere is honoured. Your own `~/.claude/settings.json`, `--settings` and
  managed settings are never gated in either direction.
* An admin lock on the `sandbox` key through managed settings refuses every
  `excludedCommands` entry and every `filesystem.disabled: true` outright,
  whatever scope either came from -- the same lock that already makes
  `dangerouslyDisableSandbox` ignored. Every route out of the isolation is
  gated on that lock, with no exceptions: one left open would make the lock
  bypassable by a settings file.

### What a Bash child inherits

This depends on the profile, because the two hardened profiles exist to hand a
command the narrowest environment zcode can build. It does **not** depend on
whether the OS sandbox is running: the two always-on floors below are applied
to the child's environment either way, because withholding zcode's own keys and
the well-known third-party tokens from a model-chosen command is not something
a kernel wrapper was doing for us.

Under `read-only` and `no-network` the child gets an **allowlist** and nothing
else: `PATH`, `HOME`, `SHELL`, `USER`, `TERM`, the locale and terminal
variables, and no credential at all. No setting and no environment variable
widens it. Naming either profile is itself one of the two ways of turning the
OS sandbox on, so a session under one of them is always a wrapped session.

Under `workspace-write` (the default) the child gets the parent environment,
minus four things:

1. an always-on floor, with no setting that can turn it off: the credentials
   zcode itself authenticates with (`ANTHROPIC_API_KEY` and the other provider
   keys), everything under `ZCODE_` (which includes the session key and the
   sandbox escape hatch), and the dynamic-loader overrides `LD_*`, `DYLD_*`
   and `PYTHONPATH`;
2. a second always-on floor of **named** third-party credentials: the
   forge and registry tokens (`GITHUB_TOKEN`, `GH_TOKEN`, `GITLAB_TOKEN`,
   `NPM_TOKEN`, `NODE_AUTH_TOKEN`, `PYPI_TOKEN`, ...), the cloud keys
   (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`,
   `GOOGLE_APPLICATION_CREDENTIALS`, `AZURE_CLIENT_SECRET`, `VAULT_TOKEN`,
   ...), the datastore and service credentials (`DATABASE_URL`, `REDIS_URL`,
   `MONGODB_URI`, `PGPASSWORD`, `SENTRY_DSN`, `STRIPE_SECRET_KEY`, ...) and a
   forwarded `SSH_AUTH_SOCK`. `workspace-write` permits network, so leaving
   these in would let one model-chosen command both read and send them on.
   Names that merely sit next to them (`AWS_REGION`, `AWS_PROFILE`,
   `GITHUB_REPOSITORY`, `NPM_CONFIG_REGISTRY`) are untouched. The one
   exception: `GITHUB_TOKEN` survives when `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`
   is set, which is the documented "so `gh` keeps working" behaviour, and only
   under this profile;
3. the broader credential-looking names `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`
   removes -- anything containing `TOKEN`, `SECRET`, `PASSWORD`, `AUTH`,
   `API_KEY` and so on -- when the operator sets that variable. This layer is
   opt-in because it is a guess from the shape of a name, so it also catches
   unrelated variables an operator set deliberately;
4. every name `sandbox.credentials.envVars` denies, applied last under both
   postures. This is the control to reach for to keep a variable neither floor
   knows about out of a command.

### Capping how often a script may run

`CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` has a companion that bounds *invocations*
rather than environments: `CLAUDE_CODE_SCRIPT_CAPS`, a JSON object of
`{"<substring>": <limit>}` entries that is in force only while the scrub is
set. Each key is matched as a substring of the command text, so
`{"deploy.sh": 2}` lets a session run `sh ./deploy.sh`, `bash
/opt/release/deploy.sh` and `./deploy.sh $(hostname)` twice between them, and
refuses the third. A refused command is **not spawned**: the model gets a
`tool_result` carrying `is_error: true` and a `[script_cap_reached=true]` line
naming the key and its limit.

Two deliberate choices. A cap value that is not an integer counts as `0` rather
than as "no cap", so a typo refuses the command instead of silently retiring
the control; a value that is not a JSON object at all names no script and is
ignored with a warning. And runtime fan-out is not detected -- a single
`xargs -n1 ./deploy.sh` or `find . -name '*.sh' -exec {} \;` is one invocation
as far as the counter is concerned -- so this is defence in depth over the
permission rules, not a replacement for them.

### Letting a file tool out of the working directories

An `Edit(*)`, `Write(*)` or `NotebookEdit(*)` allow rule pre-approves that
tool **only inside** the working directories. To pre-approve paths outside
them as well, write the tool's **bare name**:

```json
{ "permissions": { "allow": ["Write"] } }
```

The same holds for the read side — `Read`, `Grep`, `Glob`, `NotebookRead` —
and the bare name is per tool, so `allow: ["Read"]` widens `Read` and not
`Grep`.

This is the one place the two spellings differ, and it only applies to a
`permissions.allow` array in a settings source (user, project, local, policy,
`--settings`). Deliberately *not* carried by:

- `--allowedTools Write` and `--disallowedTools` — these pre-approve the call
  for the run and nothing more. A headless `zcode -p --allowedTools Write,Edit`
  keeps containment, because containment is the only guard such a run has
  left;
- `allowed-tools:` frontmatter in a slash command or skill — a per-turn grant
  from a file the model's own context can name;
- a `~/.zcode/permissions/rules.tsv` row or `/permissions add Write ''`, which
  store a tool/content pair with no spelling to read.

Some calls are not pre-approved even with the grant. A **network path** — a
UNC path such as `\\server\share\file`, or a `/net` automount path such as
`/net/fileserver/notes.txt` — is never pre-approved by an allow rule,
including a bare `Read`, because looking one up can contact the host it
names.

Neither is a path on the always-refused list below. The grant widens the
working-directory boundary for ordinary files, so a bare `Read` pre-approves
`/elsewhere/notes.txt` but not `~/.ssh/id_rsa`, `~/.aws/credentials` or
`~/.config/zcode/settings.json`: those stay outside the boundary and the read
is refused. The list is the same one the write side uses, and it is only the
*grant* it limits — a read inside the working directories is unaffected, so a
project's own `.git/config` reads as it always did.

`permissions.blockWritesOutsideWorkingDirectories: true` takes the write-side
grant back in every permission mode, and
`permissions.blockReadsOutsideWorkingDirectories: true` the read-side one.
Either is the reliable way to keep a file tool inside the working directories
whatever rules a settings source carries; each takes back only its own side,
so a session that blocks outside writes has not thereby blocked outside
reads. A smaller set of paths is refused even with the grant (shell startup
files, credential and persistence directories, zcode's own config) — see
"Always-refused paths" below.

### Where a file pattern anchors

A `Read`/`Edit` rule's path is a gitignore pattern, and its first character
decides what it is measured against:

| Pattern | Anchored at |
| --- | --- |
| `//path` | the filesystem root — the spelling to use for an absolute rule |
| `~/path` | your home directory |
| `/path` | the rule's **settings source**, not the filesystem root |
| `path`, `./path` | the current directory |

A **single** leading slash is the one that surprises people. It resolves
differently depending on which file the rule is written in:

| Rule written in | `/path` resolves to |
| --- | --- |
| `.claude/settings.json`, `.claude/settings.local.json` | `<primary working directory>/path` |
| `~/.zcode/settings.json` (user), managed policy | that settings file's own directory |
| a file passed with `--settings <file>` | `<directory of file>/path` |
| a CLI flag, a session rule, a `rules.tsv` row, `/permissions add` | `<primary working directory>/path` |

So `deny: ["Read(/secrets/**)"]` in **user** settings blocks
`~/.zcode/secrets/**` and leaves a `secrets/` directory in your project
readable. To write one rule in user settings that applies inside every
project, use `//` or `~/` instead. Note that the project row is the primary
working directory and *not* the `.claude` directory the file sits in:
`Edit(/docs/**)` there means `<primary working directory>/docs/`.

A bare filename follows gitignore semantics: `Read(.env)` and `Read(**/.env)`
are equivalent and cover any `.env` **at or under the current directory** —
never one in a parent directory or another project. A relative pattern with
one directory before `/**` reaches deeper in a `deny` or `ask` rule than in an
`allow` rule: `Read(vault/**)` denies a `vault` directory at any depth under
the current directory, while the same line as an `allow` rule approves only
`<cwd>/vault`.

### A path-scoped `Write`, `Glob` or `Grep` rule matches nothing

File permissions are checked against `Edit(path)` and `Read(path)` rules. A
rule that names a **path other than `*`** for one of the tools below is
accepted and listed, but no read, search or edit is matched against it — a
`deny: ["Grep(docs/**)"]` rule does **not** stop Grep from searching `docs`.
Write the `Edit` or `Read` rule in its place:

| Written | Use instead |
| --- | --- |
| `Write(docs/**)`, `NotebookEdit(docs/**)`, `MultiEdit(docs/**)` | `Edit(docs/**)` |
| `Glob(docs/**)`, `Grep(docs/**)` | `Read(docs/**)` |

`Edit(docs/**)` reaches the whole file-mutation family, and a `Read` **deny**
rule also blocks Edit, Write and MultiEdit on the same path. `NotebookEdit` is
not covered by a `Read` deny, so add an `Edit` deny for paths no tool may
change.

Loading an inert rule prints one line per rule naming the replacement, because
a deny rule that stops working is otherwise invisible:

```
zcode: warning: deny rule 'Grep(docs/**)' (shared project settings) names a path
for a tool whose path rules are not matched; write 'Read(docs/**)' instead. This
rule matches nothing.
```

Three spellings are **not** this, and each keeps its own meaning:

- the **bare tool name** — `allow: ["Write"]` still matches every use of
  Write, and carries the outside-the-working-directories grant above;
- `Tool(*)` — the exemption is about a path *other than* `*`;
- content that is not a path at all. A separator-free pattern on a file tool
  is globbed against the call's other arguments, not anchored at a directory,
  so `deny: ["Write(*API_KEY*)"]`, `deny: ["MultiEdit(*secret*)"]` and
  `deny: ["Grep(TODO*)"]` keep matching. `Tool(param:value)`
  (`deny: ["Grep(multiline:true)"]`) is a separate form about an input field.

This applies wherever the rule comes from, including zcode's own surfaces: a
`~/.zcode/permissions/rules.tsv` row and `/permissions add deny Write docs/**`
are inert in the same way, and warn in the same way.

### What a sandboxed command may write

While the OS sandbox is on, a Bash command's writes reach a closed list and
nothing else:

- the **workspace** (the session's working directory) and everything under it;
- the per-command **scratch directory** zcode creates and points `TMPDIR` at;
- every **additional working directory** — each `--add-dir <dir>`, each
  `/add-dir`, and each `permissions.additionalDirectories` entry;
- the device files under [Device access](#device-access-is-the-same-on-both-platforms).

Everything else on the host is readable and not writable. The list is the same
on both backends: Seatbelt grants the same subpaths that bwrap binds writable,
and a `sandbox.filesystem` `denyWrite` is applied **after** all of them, so an
operator deny still covers a directory `--add-dir` opened.

Five details are worth knowing:

- An added directory is granted at the path the kernel **resolves** it to. On
  macOS `--add-dir /tmp/scratch` is granted as `/private/tmp/scratch`, because
  that is the path both backends match.
- A trailing separator makes no difference. `--add-dir /data/shared/` and
  `--add-dir /data/shared` are granted the same directory, and so is
  `"additionalDirectories": ["/data/shared/"]` — the same spelling the file
  tools already accept.
- An added directory that does not exist is granted nothing, and does not stop
  the sandbox starting.
- `--sandbox read-only` grants no writes at all, an added directory included.
  Reads are unaffected.
- The list is the one **the session that ran the command** added. A background
  agent (`run_in_background`, a background `Task`) is its own session with its
  own working directory and its own additional directories, so its commands
  are confined by its own write set and neither session's `--add-dir` widens
  the other's jail.

### Protected paths the sandbox never opens

Inside the directories above, the sandbox still refuses writes to the files
zcode loads configuration and code from. A command that could edit one of them
could grant itself permissions, or add a hook or MCP server zcode then runs
*outside* the sandbox. This is a different list from the permission layer's
protected paths (`core/path_safety.zig`), which decide what zcode
auto-approves *before* a tool runs (matched the way a case-insensitive macOS
volume compares names, so `.GIT`, or `.zſhrc` with a long s, asks as `.git`
and `.zshrc` do); this one applies to a command that is
already running, and has no prompt behind it. Four groups:

- **the working directory and every directory above it** — the `.claude`
  settings files (`settings.json`, `settings.local.json`), the
  `.claude/skills`, `.claude/agents`, `.claude/commands`, `.claude/hooks` and
  `.claude/workflows` directories, `.claude/scheduled_tasks.json`,
  `.mcp.json`, and zcode's own workspace config home `.zcode`;
- **the working directory only** — the shell startup family (`.bashrc`,
  `.bash_profile`, `.bash_login`, `.zshrc`, `.zshenv`, `.zprofile`, `.profile`
  and the rest), `.gitconfig`, `.vscode`, `.idea`, and `hooks`, `config` and
  `commondir` inside `.git` (git takes its config from whatever directory a
  `commondir` file names, in any repository). In a linked worktree, where
  `.git` is a file naming the git directory, that file and the `commondir`
  in the directory it names;
- **the files that would turn the working directory into a bare repository** —
  `HEAD`, `objects` and `refs` at the top level, plus a top-level `config` or
  `hooks` when a `HEAD` sits beside them. A top-level `config` that is a plain
  file is protected on its own; a `config/` **directory** with no `HEAD` beside
  it is ordinary project content and stays writable;
- **the config homes** — zcode's own (`~/.zcode` or `$XDG_CONFIG_HOME/zcode`),
  `~/.claude`, `~/.claude.json`, and `$CLAUDE_CONFIG_DIR` when it is set.

Three properties make the list worth having:

- **The directories that hold it cannot be swapped out.** A deny by path is
  beaten by renaming the directory above it away and back with new contents
  (`mv .git _g`, edit `_g/config`, `mv _g .git`), so the sandbox also refuses
  to create or replace `.git` and `.claude` themselves at each writable root
  (`.claude` at every directory above it too) by any means -- `mkdir`, a
  rename, a symlink or a hard link -- and to rename or remove `.git`, the git
  directory a linked worktree names, a `.claude` that holds one of the
  protected members, and the writable roots and every directory above them.
  What is inside `.git` and `.claude` stays writable: `git commit`,
  `checkout -b`, `stash` (with `-u` too), `gc` and `worktree add` work as
  before, and a `.claude` holding only working files may still be removed.
  The one cost is on a root where `.git` or `.claude` does not exist (or no
  longer does): a sandboxed command cannot create it (`git init` at a root
  already failed, since `.git/hooks` is protected), so
  `git worktree add .claude/worktrees/<name>` needs an existing `.claude`;
  zcode's own `EnterWorktree` creates it outside the sandbox.
- **An `allowWrite` entry does not stand it down.** The denies are emitted
  after the whole `sandbox.filesystem` policy on both backends, so position
  rather than breadth decides — a protected path is usually *narrower* than the
  grant it has to beat.
- **It is the layer that holds when the permission layer has stepped aside.**
  `--permission-mode bypassPermissions` approves a protected-path write by
  design; the sandbox refuses it anyway.

The one off switch is `sandbox.filesystem.disabled`, which turns off the rest
of filesystem isolation with it — and an admin lock on the `sandbox` key
refuses that key, so the list survives the lock.

One documented asymmetry between the backends, and it falls out of the
mechanism rather than being chosen: Seatbelt denies by path pattern, so a
protected path that does not exist yet cannot be created either, while bwrap
expresses a write deny as `--ro-bind-try`, which is a silent no-op for a path
that is not there. On Linux and WSL2 a sandboxed command can therefore still
create a protected file that was absent, and the same holds for a `.git` or
`.claude` that was absent. An existing one is held there by binding it onto
itself, which makes it a mount point that `rename(2)` and `rmdir(2)` refuse.

### Repository settings under an admin-required sandbox

The sandbox is **admin-required** while either of these is in effect:

- `sandbox.allowUnsandboxedCommands` set to `false` in managed settings, or
  with `--settings` unless managed settings set it to `true`;
- `sandbox.network.allowManagedDomainsOnly` set to `true` in managed settings.

Neither turns the sandbox on, so set `enabled` as well.

While it is admin-required, zcode takes the settings that *loosen* the sandbox
only from managed settings, `--settings` and the developer's own user settings.
From a repository's `.claude/settings.json` and `.claude/settings.local.json`
it ignores:

| Repository setting | What zcode ignores |
| --- | --- |
| `sandbox.excludedCommands` | Every entry |
| `sandbox.filesystem.allowWrite` | The write access each entry gives sandboxed commands. The file tools' own rules are untouched |

Deny entries in a repository's files still apply — a repository narrowing its
own sandbox is not an attack. A repository's own `allowUnsandboxedCommands:
false` is **not** a trigger: that key is restrictive-wins and a cloned file can
set it, so reading it as the lock would let an untrusted file choose which of
its own entries the session ignores.

With the sandbox **off** — the default — none of *this* applies to Bash: no OS
jail confines a shell command, which is why
`permissions.blockWritesOutsideWorkingDirectories` says in its own entry that
it "doesn't limit shell commands" and points at sandboxing for that. zcode's
file tools (`Write`, `Edit`, `NotebookEdit`, `Read`, `Grep`, `Glob`, …) are a
separate boundary that is enforced in process, needs no OS sandbox, and
honours the same additional-directory list.

What that sentence does **not** mean is that a shell command may write
anywhere. The permission layer has its own working-directory check on the
files a Bash command writes — a `>`/`>>` redirect target, a `tee`
destination, a `sed -i` file, and the destination of a `cp`, `mv`, `install`,
`ln` or `dd of=`. Per the permissions docs' "Redirections" section that check
"covers your `Edit` allow and deny rules, protected paths, and the working
directories", and "an allow rule such as `Bash(tee *)` doesn't cover a
destination outside the working directories". So:

- `allow: ["Bash(tee:*)"]` runs the command but does not approve a
  destination outside the working directories; the write is asked about where
  there is somebody to ask and refused in a `-p` run, in **every** permission
  mode including `bypassPermissions`.
- The two things that *do* cover such a destination are the ones the same
  sentence names: an additional working directory (`--add-dir`,
  `additionalDirectories`), and an `Edit` allow rule whose pattern names the
  path — `allow: ["Bash(tee:*)", "Edit(//var/log/**)"]` writes
  `/var/log/build.log`. A bare `Edit` is not one of them: the bare-name grant
  widens the *file tools* (see "Allow a file tool outside the working
  directories"), not a shell write target. Neither is a rule over a protected
  path, which stays refused.
- `blockWritesOutsideWorkingDirectories` genuinely does not enter into it,
  in either direction: it takes back the file tools' bare-name grant, and
  setting it changes nothing about a Bash write target.

A path the shell only produces at run time (`$OUT/x`, a glob) is not judged by
this check at all — nothing can prove it leaves the workspace — but it already
needs approval for being unresolvable.

### Shell isolation fails closed

Once the OS sandbox is on, `read-only`, `workspace-write` and `no-network`
require a real isolation backend for shell execution: **`sandbox-exec` on
macOS** or **`bwrap` (bubblewrap) on Linux**. With no supported backend
available, shell execution in those profiles is refused:

```
sandbox requires an enforced shell isolation backend (sandbox-exec on macOS
or bwrap on Linux). Set ZCODE_ALLOW_UNISOLATED_SHELL=1 only for unsafe
legacy fallback.
```

That is deliberate: the alternative is a profile that claims isolation and does
not have it. `ZCODE_ALLOW_UNISOLATED_SHELL=1` re-enables the legacy unisolated
path for manual compatibility testing only, and `zcode doctor` reports a
warning for as long as it is set.

A session that never turned the sandbox on is not this case, and is not
refused: there is no isolation to be missing. That is the point of the sandbox
being opt-in -- a host without `sandbox-exec`/`bwrap` is a host where Bash
works and is gated by the permission layer, not a host where Bash is broken.

On Linux, install bubblewrap (`apt-get install bubblewrap`). On macOS,
`sandbox-exec` ships with the OS.

#### When bwrap is installed but cannot start

Having the binary is not the same as being able to use it. `bwrap` needs
**unprivileged user namespaces**, and some hosts restrict them — a hardened
kernel, `kernel.unprivileged_userns_clone=0`, a container without the right
capabilities, or an AppArmor profile. The backend check only sees that the
binary exists, so the refusal above does not fire; `bwrap` is executed and
fails while setting the sandbox up.

That case also fails closed, and says so explicitly rather than looking like
the command's own failure:

```
[sandbox_startup_failed=true]
The sandbox could not start, so the command did NOT run. ...
```

The command is not executed, and nothing is executed outside the sandbox.
Retrying will not help. The ways forward are to fix the host (allow
unprivileged user namespaces, or install/repair bubblewrap), to choose
`danger-full-access` deliberately, or to set `ZCODE_ALLOW_UNISOLATED_SHELL=1`
and accept an unisolated shell.

### Device access is the same on both platforms

Both backends let a sandboxed command write to the device files commands
actually use — `/dev/null`, `/dev/tty`, `/dev/zero`, `/dev/stdout`,
`/dev/stderr` and `/dev/fd/N` — so a redirection behaves the same on macOS
and Linux. The standard-stream paths are not extra authority: they re-open
file descriptors the command already holds.

`/dev/random` and `/dev/urandom` are readable but **not** writable on either
platform. Writing them reseeds the host entropy pool, which is a side effect
outside the workspace.

## What else is in the way

Beyond rules, modes and profiles, every tool call also passes:

- the **policy engine**, which classifies each call into LOW / MEDIUM / HIGH /
  BLOCKED; BLOCKED never reaches a process;
- the **destructive-shell guard**, which pattern-blocks `rm -rf /`, fork bombs,
  `mkfs` and pipe-to-shell installers before a child spawns;
- the **SSRF guard**, which refuses RFC1918, link-local, loopback (where not
  allowed) and cloud metadata endpoints. An IP address is recognised in every
  spelling curl connects to -- decimal, octal, hex and short IPv4 forms, an
  IPv6 literal with a zone id, and the IPv6 forms that carry an IPv4 address
  (NAT64, IPv4-compatible, 6to4) -- and the metadata services' names
  (`metadata.google.internal`, `instance-data`, ...) are refused by name. For
  a URL the model chose (`WebFetch`, `HttpRequest`) the host name is also
  resolved, every address it resolves to must pass, and curl is pinned to
  exactly those addresses (`--resolve`), so a second lookup cannot answer
  differently. Behind `HTTPS_PROXY` / `HTTP_PROXY` / `ALL_PROXY` the proxy
  resolves the name and zcode never sees the address: only the literal and
  metadata-name checks apply there, and destination policy is the proxy's
  job;
- the **egress chokepoint**, which combines scheme checks, the SSRF guard, the
  managed `egress_allowlist` / `egress_denylist`, and the
  `egress_allow_private_network_plaintext` opt-in. List entries match host
  names case-insensitively with a trailing dot ignored, and an IP-address
  entry matches every spelling of that address. The lists also decide the
  `git fetch` of `origin` that `--worktree` makes, and the `/doctor` probe;
- **redirects**: curl follows none. zcode checks every hop with the same
  chokepoint, at most five hops, https only for a hop to another origin, and
  never carries credentials, custom headers, the client certificate or a
  request body to a different origin. Provider, hook, control-plane, JWKS,
  telemetry and MCP requests follow a redirect only within the same origin and
  fail with `RedirectRefused` otherwise; `WebFetch` follows one that stays on
  the same site (a `www.` added or removed) and reports any other as
  `REDIRECT DETECTED` without contacting the new host; `HttpRequest` reports a
  redirect to another origin instead of following it; the updater, marketplace
  and session import follow cross-origin https hops, each one re-checked;
- **response size**: `WebFetch` and `HttpRequest` return at most 1 MiB whatever
  `max_bytes` asks for, and refuse a declared body over 16 MiB;
- **resource limits**: core dumps are off for zcode and everything it starts,
  and a foreground command is bounded by its wall-clock timeout, after which
  its whole process group is killed (a background command runs until it ends
  or `TaskStop` stops it). Caps on CPU seconds, memory, process count
  and open files are **off by default** and switched on per key in
  `config.toml` (each lockable by managed config):

  | Key | Limit, per process | Why it is not on by default |
  |---|---|---|
  | `tool_limit_cpu_seconds` | `RLIMIT_CPU` | CPU time is cumulative, so a Gradle or Bazel daemon started from a Bash call and kept all day reaches any cap a runaway loop would |
  | `tool_limit_memory_mb` | `RLIMIT_DATA`, in MiB | Linux only. `RLIMIT_AS` would break Go, the JVM and Node, which reserve far more address space than they use, so this counts memory actually made writable. **macOS refuses both**, so on a Mac a configured memory cap stops every command with a message naming the key: set it only on Linux machines |
  | `tool_limit_processes` | `RLIMIT_NPROC` | it counts every process the user owns, not the command's own tree, so a busy desktop fails a parallel build at any value a fork bomb would notice |
  | `tool_limit_open_files` | `RLIMIT_NOFILE` | a low value breaks file watchers and package managers |

  They apply to every `Bash` command (foreground and `run_in_background`),
  `Monitor`, `TaskCreate` and `TaskRun`, inside the OS sandbox when it is on,
  hard and soft limit together so the command cannot raise them back. A
  configured cap the system cannot apply stops the command before it runs. A
  repository's own config cannot set these keys while it is untrusted.

`docs/security/SANDBOXING.md` documents these layers and the known gaps
(no seccomp-bpf or Landlock filtering on Linux yet).

### Always-refused paths

One set of paths an auto-edit never touches, whatever the mode, the rules or
the sandbox profile say — including `--yolo`, `bypassPermissions` and a bare
`Write` allow rule. The check runs *before* the bypass short-circuit, so the
call is refused non-interactively and prompted interactively, never silently
approved:

- **shell startup/shutdown files**, as a complete family: `.bashrc`,
  `.bash_profile`, `.bash_login`, `.bash_logout`, `.zshrc`, `.zprofile`,
  `.zlogin`, `.zlogout`, `.zshenv`, `.profile`, `.pam_environment`;
- **credential material** by name wherever it sits (`authorized_keys`,
  `id_rsa`, `id_ed25519`, `id_ecdsa`, `.netrc`, `crontab`) and by directory
  (`.ssh`, `.aws`, `.gnupg`, `.kube`, `.gcloud`);
- **persistence directories** (`LaunchAgents`, `LaunchDaemons`, `cron.d`) and
  `~/.local/bin`, which is on `$PATH`;
- **absolute `$PATH` and system-login roots**: `/bin/`, `/sbin/`, `/usr/bin/`,
  `/usr/sbin/`, `/usr/local/bin/`, `/usr/local/sbin/`, `/opt/homebrew/bin/`,
  `/opt/homebrew/sbin/`, `/etc/profile.d/`, `/etc/paths.d/`, `/etc/pam.d/`,
  `/etc/sudoers.d/`, and the files `/etc/profile`, `/etc/paths`,
  `/etc/bashrc`, `/etc/bash.bashrc`, `/etc/zshrc`, `/etc/zshenv`,
  `/etc/zprofile`, `/etc/environment`, `/etc/sudoers`. These match only as an
  **absolute** path, so a packaging tree's `debian/tmp/usr/local/bin/app` or
  `pkg/etc/profile.d/app.sh` stays editable;
- **agent and VCS config**: `.git`, `.claude`, `.zcode`, `.vscode`, `.idea`,
  `.gitconfig`, `.gitmodules`, `.mcp.json`, `.claude.json`, `.claude.toml`,
  `.ripgreprc`, and zcode's XDG homes (`~/.config/zcode`, `~/.cache/zcode`,
  `~/.local/state/zcode`, `~/.local/share/zcode`).

Names that carry real repository content are deliberately absent — `.env`,
`credentials`, `.npmrc` and a vendored `systemd/` or `.docker/` stay editable,
since refusing them would block ordinary work; the directory entries above
already cover the home-directory copies. This list is a floor, not a
substitute for workspace containment: it names the paths that are dangerous
*everywhere*, while containment is what keeps a tool call inside the working
directories in the first place.

The floor refuses an auto-**edit**. On the read side it does one narrower job:
it marks the paths a bare `Read`/`Grep`/`Glob`/`NotebookRead` allow rule does
not carry outside the working directories (above), so that grant cannot
pre-approve credential material. A read of such a path *inside* the working
directories is an ordinary read and goes through the usual rules and mode.

## Policy file

`~/.zcode/policy/policy.toml` is the small, strict top-level gate:

```toml
default_approval_mode = "tiered-auto"
allow_network = true
block_destructive_shell = true
blocked_tool = "network"
blocked_shell_pattern = "curl | sh"
```

Unknown keys, invalid booleans, empty blocks and control bytes fail closed with
a startup error rather than being ignored.

```bash
zcode policy show        # effective policy
zcode policy validate    # check the file
```

## Repository trust

Workspace automation surfaces (hooks, plugins, workspace commands) are gated on
repository trust:

```bash
zcode trust status
zcode trust allow
zcode trust revoke [path]
zcode trust hooks | hook-allow <path> | hook-revoke <path>
zcode trust marketplace | marketplace-allow <prefix> | marketplace-block <prefix>
```

A trust entry covers the root `zcode trust allow` resolves (the repository's
top level, or the directory itself outside a repository) and every directory
under it. A repository cloned into a subfolder of a trusted directory is
therefore trusted too, so trust individual repositories, not a parent such as
`~/src`.

### What a headless run trusts

Two kinds of repository-supplied content are treated as approved in a
`--print`/SDK run even when the workspace was never trusted: hooks declared in
the project's `.claude/settings.json`, and MCP servers declared in its
`.mcp.json`. This matches the documented reference behaviour and is what makes
a project hook or a project MCP server work in CI without a prompt that nobody
could answer. An interactive session still needs `zcode trust allow`. On a
managed machine (a managed config or an administrator-owned
`managed-settings.json`) the default is `store` instead; pin it with
`workspace_trust` in `managed.toml` or `workspaceTrust` in managed settings.

Everything else stays on the trust store in every kind of run: the project's
`permissions.allow` rules, `permissions.defaultMode`, `additionalDirectories` and
the granting `sandbox.*` keys, frontmatter hooks in a
project subagent or `SKILL.md`, the legacy `.zcode/hooks/*.sh` files, and a
`headersHelper` on a `.mcp.json` server. `ZCODE_WORKSPACE_TRUST=always` grants
those too; `never` and `--restricted` withdraw a store entry.

Five ways to switch the headless grant off, from blunt to surgical:

| Switch | Effect |
| --- | --- |
| `ZCODE_WORKSPACE_TRUST=never` | Nothing repo-supplied executes, store entry or not |
| `"workspaceTrust": "never"` or `"store"` in user, `--settings` or managed settings, or `workspace_trust` in `managed.toml` | Same, as policy; when both managed files pin it, the stricter holds. A managed value cannot be lifted by the env var |
| `--bare` | Reads no project hooks, skills, commands, subagents, plugins or `.mcp.json`. With no skills discovered the model gets no skills listing and no `Skill` tool either |
| `--setting-sources user` | Reads neither the project's settings files nor its `.mcp.json` |
| `--restricted` | The full lockdown — see below |
| `zcode trust hook-revoke <file>` | Blocks that one hook-declaring file, under any policy and in any run |

`ZCODE_WORKSPACE_TRUST=always` goes the other way, for an automation host that
owns its checkout: every run treats the working tree's content as the
operator's own. The `workspaceTrust` key is deliberately **not** read from a
repository settings file, so a checkout cannot vote on its own trust — and it
*is* read regardless of `--setting-sources`, because a selection of which files
configure a session should not be able to drop a safety pin.

A decision you recorded about one file outranks any grant made about the
directory: `zcode trust hook-allow <file>` covers exactly the version of the
file you looked at, so editing the file withdraws the grant, and
`zcode trust hook-revoke <file>` keeps blocking it even in a headless run or a
workspace in the trust store. `hook-allow` again is how you re-approve it.

When something other than a decision about the file itself is what let
repository content run, zcode prints one line to stderr naming the directory,
the file and the way to withdraw it. That covers both the headless grant and a
`zcode trust allow` recorded by an earlier zcode, which did not authorise a
project `settings.json` hook at the time it was written.

## `--restricted`: the evaluation-harness lockdown

```bash
zcode --restricted --print "..."            # the flag
CLAUDE_CODE_RESTRICTED=1 zcode --print "..." # the same thing from the environment
```

`--restricted` is for running zcode over code nobody has read yet: an
evaluation harness, a CI image that grades submissions, a bot that opens a
pull request from a fork. It is not a preference. It is a promise to whoever
launched the process, and the rest of this section is that promise stated
exactly.

The variable is read **only** from the environment the process was launched
with. A `CLAUDE_CODE_RESTRICTED` in a settings file's `env` block is ignored,
in both directions: a repository cannot switch the mode on for you, and it
cannot switch it off.

### What a restricted session does not do

| | |
| --- | --- |
| **Tools that execute** | `Bash`/`shell`, `Monitor`, `REPL`, `RunTests`, `TaskRun` and `Task{"action":"run"}` are gone from the tool set *and* refused at dispatch, so a name the model was never shown — or one replayed from resumed history — does not reach a process either. `WebFetch` is gone too. `Task`'s tracking actions still work. |
| **Settings files** | No user, project or local `settings.json`. Managed/policy settings and the `--settings` a launcher passes are the only settings sources, so their `permissions`, `env`, `hooks` and helper keys all still apply. |
| **Hooks** | Nothing from a scope that is not loaded — which is every scope except policy and `--settings`. The legacy `.zcode/hooks/*.sh` files are not discovered either, user or workspace. |
| **MCP servers** | No project `.mcp.json`, no user/workspace scoped registry (neither `{zcode_home}/mcp/servers.json`, the file `zcode mcp add` writes, nor `~/.claude.json`), no plugin-contributed server. `--mcp-config` still connects, and the enterprise managed MCP file and its `allowedMcpServers` / `deniedMcpServers` policy still apply to what does — a restricted session is narrowed, not ungoverned. A server name that is not in the narrowed set is refused at connect time, never looked up in the registry instead. |
| **Plugins** | None of the three installed roots, `<cwd>/.zcode/plugins` included. `--plugin-dir` still loads. |
| **Commands, subagents, skills** | No disk scan: not `.claude/commands`, not `.claude/agents`, not `.claude/skills`, nor their `~/.claude` and `~/.zcode` counterparts. The built-in agents and bundled skills (compiled into the binary) and `--agents` still load. |
| **Repo-supplied zcode config** | `<cwd>/.zcode/config.toml` and `.zcode/settings.local.toml` merge with **restricted authority** even in a directory the trust store approves: project preferences apply, the privileged half (`provider_base_url`, credentials, `[env]`, policy and permission keys) is dropped with a warning. |
| **`bypassPermissions`** | Refused, never downgraded. |

### Why `bypassPermissions` is a refusal

`--restricted` and a request to skip every permission check are a
contradiction, and a lockdown that resolved it by picking one would be worse
than one that stops. So the session does not start:

```
Error: bypassPermissions not supported in restricted mode
```

That covers every way of asking, because they all reach one predicate: `-y`,
`--yolo`, `--dangerously-skip-permissions`, `--permission-mode
bypassPermissions`, and an `approval_mode` a previous `/permissions mode`
persisted into the config file — which is what makes a **resumed** session
refuse too.

Mid-session routes are refused the same way, through the same code
`permissions.disableBypassPermissionsMode` uses: `/yolo` and the auto-mode
dialog, `/permissions mode bypassPermissions`, the Shift+Tab permission-mode
cycle, and the SDK's `set_permission_mode` control request (which answers with
a `control_response` error). Narrower modes — `plan`, `acceptEdits`,
`default` — keep working.

### What it keeps, and why

Everything above is a decision about content from **inside** the sandbox. The
launcher's own voice is untouched, because narrowing it would make the mode
unusable rather than safe:

- managed/policy settings, including policy-configured hooks and the
  enterprise MCP allow/deny policy — the lockdown removes the repository's
  tooling, it does not remove the administrator's say over the rest;
- `--settings`, `--mcp-config`, `--agents`, `--plugin-dir`;
- `~/.zcode/config.toml`, which is how the machine is pointed at a provider
  and a credential;
- `--tools <name>`, the documented escape hatch: naming a removed tool there
  keeps it (`--restricted --tools Bash` has a shell, on purpose).

`CLAUDE.md` is also still read, deliberately. It is the one piece of
workspace-supplied content that cannot reach a process — it is instructions,
and a restricted session has no tool that would carry them out — and dropping
it would change what the flag means rather than what it protects. Treat the
instructions in an untrusted checkout as untrusted text, the same as its
source code. `--bare` and `--safe-mode` are the switches that skip
`CLAUDE.md`, and either composes with `--restricted`.

### Fail-closed, and one-way

The mode can only ever be **added**. `--restricted --setting-sources user`
does not re-open the user scope; a second parse, a settings key, an env
override installed later and `CLAUDE_CODE_RESTRICTED=0` all leave a latched
run restricted. A subagent runs on its parent's configuration, so every gate
above applies to it as well — a subagent definition that allow-lists `Bash`
does not get one, because an agent's tool list can only subtract.

One thing deliberately reads as fail-open and is not: a settings scope the flag
removes is removed **whole**, so its `deny` and `ask` arrays go with its
`allow` array. A file that is not read has no half that still applies; this is
calibrated against the reference, and it is safe in the direction that matters
because nothing in that file auto-approves either, leaving every call to face
the permission gate — which refuses by default in the unattended runs this
flag is for.
