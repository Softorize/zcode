# Changelog

All notable changes to `zcode` should be documented in this file.

## Unreleased

### Enterprise readiness (0.12.118)

A security and compliance audit of the whole tree, and the fixes for what it
found. Several defaults changed; read "What behaves differently" first.

#### What behaves differently

- A repository's own settings no longer grant permissions, extra directories
  or a default mode until the folder is trusted (`zcode trust allow`).
- The audit log no longer stores prompt, response, argument or output text by
  default (`privacy_redact_prompt_bodies` is now `true`).
- `zcode session rotate-key` needs `--yes`, and keeps the old keys instead of
  making older sessions unreadable.
- A missing or locked session key is an error with instructions. zcode used to
  create a new key in its place, which orphaned every existing session.
- `zcode keychain set` and `keychain get` exit 1 when they fail.
- A run started with a flag that conflicts with a managed lock exits 2 and
  names the key.
- Redirects are followed one checked hop at a time. Provider, hook, telemetry
  and MCP requests follow one only within the same origin.
- `zcode update` refuses a release whose signature does not verify, and
  refuses to downgrade without `ZCODE_UPDATE_ALLOW_DOWNGRADE=1`.
- Inside the macOS sandbox a command can no longer create `.claude` or `.git`
  at a workspace root.
- An approval of a project MCP server covers the definition you saw: when its
  command, URL, environment or headers change, it needs approval again. Until
  approved, it no longer hides your own server of the same name.
- `zcode mcp auth login <server> 'oauth:<url>'` needs a `{{state}}` placeholder
  in the URL, and refuses a callback that does not return it.
- Under a managed `strict` or `manual` lock, only a managed hook can approve a
  call, and `--permission-prompt-tool` is refused.

#### Code execution and files

- Fixed (critical): `Grep` and `Glob` arguments could be read as ripgrep
  options, `--pre` among them, which runs a program without approval.
- Fixed (critical): git subcommands and options that run a program were
  classed as read-only and ran without approval.
- Fixed: `TaskCreate` and `TaskRun` ran the model's command outside the
  sandbox.
- Fixed: zcode's own git calls ran `core.fsmonitor` programs planted in a
  repository or submodule.
- Fixed: a sandboxed command could rename `.git` or `.claude` away and put its
  own in place.
- Fixed: a directory swapped for a symlink after the permission check could
  carry a write outside the workspace.
- Fixed: protected names are compared the way the disk compares them, so
  Unicode look-alikes such as `.zſhrc` ask for approval.
- Added: opt-in `tool_limit_cpu_seconds`, `tool_limit_memory_mb`,
  `tool_limit_processes` and `tool_limit_open_files`.

- Fixed: an MCP or language server that ignored the stop signal made `/exit`
  wait forever, and a hook that ignored it outlived its timeout. Both are now
  killed after half a second, with everything they started.

#### Administration

- Added: managed locks hold for the whole session, whatever route tries to
  change them; an administrator `policy.toml` floor; ed25519-signed
  control-plane bundles; managed plugin sources and `workspace_trust`.
- Fixed: on Linux, a sandboxed command that was cancelled, timed out or stopped
  could keep running after zcode said it had stopped.
- Security: on Linux, sandboxed commands no longer see other processes, so they
  cannot read their environment. Stop a background task with the task tools; a
  `kill` from a later command cannot reach it.
- Fixed: in a container without an init process, a finished background command
  was reported as running forever. In an image without `ps`, stopping a task
  could report success and leave the process running.
- Fixed: the managed-settings sync did not obey the managed network lists.
- Fixed: subscribing to a resource started an MCP server before checking that
  policy allows it.
- Fixed: `--strict-mcp-config` skipped the managed MCP file and the managed
  allow/deny lists, and `--safe-mode` could still reach servers they block.
- Added: audit entries for every approval route, mode, trust, credential, key,
  configuration and erasure change; a sealed chain head that detects a
  truncated log; `audit_fail_closed`; exit codes for `zcode audit verify`.
- Fixed: the daemon did not start. It now needs a token, checks `Host` and
  `Origin`, and binds to loopback only.

#### Data

- Added: prompt history, titles and checkpoints are encrypted at rest along
  with transcripts. Records are bound to their session and position, so an
  altered or moved record is reported.
- Added: `zcode session delete <id> | --all | --older-than <days>`. It, project
  purge and retention cover every trace of a session.
- Added: `keychain_require_os_backend`. Falling back to zcode's file store now
  warns.

#### Network

- Fixed: numeric, IPv6-embedded and trailing-dot spellings of blocked
  addresses passed the address checks. Resolved addresses are pinned.
- Fixed: a repository's settings could redirect the API endpoint.
- Fixed: MCP sign-in checks the resource, the issuer and that endpoints use
  https.
- Fixed: WebSocket connections (remote MCP servers and the Chrome bridge)
  never completed their handshake.
- Fixed: `/pr-comments`, `/pr-status` and `OpenPR` ran `gh` past the managed
  network lists.

#### Supply chain

- Fixed: the updater never verified a signature, because its test for
  `cosign` always failed.
- Added: checksums, signatures, SBOMs and build provenance in the release
  workflow; third-party actions pinned to commits.

#### Reliability

- Fixed: deeply nested JSON from a model, a server or a session file crashed
  zcode; it is refused past 256 levels.
- Fixed: concurrent zcode processes no longer lose each other's changes to MCP
  servers, trust, settings, prompt history or plugin state.
- Fixed: `zcode session export` failed for sessions over about 4 KiB.
- Fixed: a saved setting could land in the wrong table of `config.toml` or
  replace a symlinked file. zcode also says when a saved value will not apply.
- Fixed: a crash restores the terminal and prints one line saying so. Children
  that ignore SIGTERM are killed on exit.
- Fixed: projects with non-ASCII paths shared one session folder.
- Fixed: local failures, such as a full disk, were reported as model errors.
- Fixed: several double frees that untrusted input could reach.

### Terminal interface (0.12.110 to 0.12.117)

- Added: the zcode brand look for the whole session: banner, composer, status
  line, tool rows, approval and question dialogs, menus, slash-command screens,
  markdown replies and a working indicator, in six themes and in a
  colour-less form for `NO_COLOR`.
- Added: wheel scrolling while a turn runs, and drag to select and copy.
- Added: `--continue` and `--resume` show the earlier conversation.
- Changed: approval dialogs open on Yes.
- Fixed: Bash calls failed at once when the captured shell environment could
  not be read by `/bin/sh`.
- Fixed: typing while a turn runs lagged, and the cursor sat in the wrong
  place.
- Fixed: background processes survived exit, or were frozen by it.

### Parity benchmark, round 27 (0.12.110 to 0.12.117)

Scripted suite 840/840 against a reference that passes 840/840.

- Added: `subagent_type: "fork"` is a real fork, and inherits the output style
  the session switched to.
- Added: a long MCP tool call moves to a background task at its deadline, and
  its answer is delivered.
- Added: `/output-style` works non-interactively and is remembered.
- Added: the backoff after an overloaded (529) reply can be lengthened.
- Fixed: `Glob` honours the documented 100-file cap.
- Fixed: a wildcard deny covers its whole subtree on the Linux sandbox.

### Parity benchmark, round 26 (0.12.109)

Round 26 of the parity loop, six lanes, all merged. Every item below is a
zcode behaviour change unless its bullet names a benchmark, CI or
documentation file.

Scripted suite 819/819 against a reference that passes 819/819, so the parity
score is 100% for the first time since the suite passed 739 scenarios; the
interactive tier is 90/90, 85/85 of its scored scenarios. The ratchet in
`bench/baseline.json` went from 807 to 819 with nothing removed.

Four of this round's lanes are about a documented guarantee that no code read.
`worktree.baseRef` and `worktree.sparsePaths` were parsed into a struct nobody
consulted, so every worktree branched from the developer's local `HEAD` and
checked out the whole monorepo; the OS sandbox had no protected-path list at
all, so `allowWrite: ["<workdir>/**"]` left `.mcp.json` and
`.git/hooks/pre-commit` writable; a hook that declared no `timeout` inherited
its type's ten-minute default on events the docs lower to ten or thirty
seconds; and the per-file limit on instruction files that load on demand was a
uniform byte knob of zcode's own invention rather than the documented
character limit derived from the context window. A fifth lane is a measurement
bug in zcode's own favour: a Bash tool result opened with `$ <command>`, which
put the command's text inside what the model reads back as that command's
output.

#### The OS sandbox's protected paths

- Fixed: the OS sandbox now has the documented **protected paths** -- the
  writes it refuses even inside a directory a sandboxed command may otherwise
  write. Four groups: the `.claude` config surfaces and `.mcp.json` in the
  working directory and every directory above it (plus zcode's own `.zcode`);
  the shell startup family, `.gitconfig`, `.vscode`, `.idea` and
  `hooks`/`config` inside `.git` in the working directory only; the
  bare-repository guard (`HEAD`, `objects`, `refs`, and a top-level
  `config`/`hooks` when a `HEAD` sits beside them); and the config homes
  (`~/.zcode`, `~/.claude`, `~/.claude.json`, `$CLAUDE_CONFIG_DIR`). Before
  this, `sandbox.filesystem.allowWrite: ["<workdir>/**"]` left `.mcp.json` and
  `.git/hooks/pre-commit` writable, so a `bypassPermissions` session -- where
  the permission layer is documented to step aside -- could install a hook or
  an MCP server that zcode then runs outside the sandbox.
- Fixed: a `sandbox.filesystem.allowWrite` entry no longer stands a protected
  path down. The denies are emitted after the whole `sandbox.filesystem`
  policy on both backends, so position rather than breadth decides -- a
  protected path is usually narrower than the grant it has to beat.
  `sandbox.filesystem.disabled` is the one documented off switch, and an admin
  lock on the `sandbox` key refuses that key, so the list survives the lock.
- Fixed: the protected paths are now collected for the roots the sandbox is
  actually granting on each command (`original_cwd`/`resolved_cwd` plus every
  `--add-dir` / `permissions.additionalDirectories` root) instead of once from
  the launch working directory. A worktree session's own
  `.claude/settings.json`, `.claude/hooks`, `.claude/agents`,
  `.claude/commands`, `.mcp.json`, `.git/config` and shell-startup files were
  writable by a sandboxed command, so a `bypassPermissions` session could
  leave a hook or MCP server entry that the next session launched in that
  worktree would run outside the sandbox. `temp_dir` is deliberately not a
  protected root: it is granted write like the others, but nothing discovers
  configuration or hooks in a scratch directory created for one command.
- Fixed: the sandbox is now **admin-required** when
  `sandbox.allowUnsandboxedCommands` is `false` in managed settings, or with
  `--settings` unless managed settings set it to `true` (a managed
  `sandbox.network.allowManagedDomainsOnly: true` is the second trigger).
  While it is, zcode ignores every `sandbox.excludedCommands` entry and every
  `sandbox.filesystem.allowWrite` entry a *repository* supplied, and keeps
  honouring the identical entry from managed settings, `--settings` or the
  developer's own user settings. A repository's own
  `allowUnsandboxedCommands: false` is not a trigger: that key is
  restrictive-wins and a cloned file can set it, so reading it as the lock
  would let an untrusted file choose which of its own entries the session
  ignores. Repository deny entries still apply throughout.
- Note: a top-level `config`/`hooks` pair is protected only when it really
  looks like a bare repository (a `HEAD` beside them, or a `config` that is a
  plain file). A project's own `config/` directory stays writable. The
  bare-repository stat runs per command rather than once per session, so a
  `HEAD` appearing mid-session is picked up by the next command. And because
  bwrap expresses a write deny as `--ro-bind-try`, which is a no-op for a path
  that is not there, a sandboxed command on Linux and WSL2 can still create a
  protected file that was absent -- the asymmetry the published docs already
  name. The Linux half is verified by CI only.
- Fixed (0.12.110, found by this round's own ubuntu-latest parity job): on
  Linux, a `sandbox.filesystem` DENY entry that names a subtree with a
  wildcard is now enforced. bwrap has no glob primitive, so every pattern
  entry was skipped with a warning — while the Seatbelt side translates a
  pattern into an anchored regex in the deny direction. The two backends
  therefore disagreed about the documented lock "an `allowRead` ... at or
  under a path that managed settings or `--settings` deny reading" : on macOS
  a repository's `allowRead: ["<workdir>/vault/**"]` could not reopen a
  `--settings` `denyRead` of that subtree because neither pattern was
  emitted as a grant, and on Linux the deny was dropped too, so the read went
  through. A deny whose wildcards name nothing but a subtree (`<dir>/**`,
  `<dir>/*`, `<dir>/**/*`) now takes the same mount the plain path `<dir>`
  would take, which is exactly what the pattern asks for. Every other
  shape — a wildcard in a middle segment (`/home/u/**/.env`), a partial
  segment (`/w/*.log`), a relative pattern — keeps the warning, because the
  only mount that would cover it is one over the pattern's literal prefix and
  that denies paths the operator never named. An ALLOW pattern stays
  unenforced on both backends: a lossy translation may never be the thing
  that opens access. `wildcardDenySubtree` in `tools/shell.zig` is the
  predicate, with three regression tests over the argv (so they run on every
  OS, since no bwrap exists on the macOS leg).
- `core/sandbox_protected.zig`: `collectRoots(arena, roots, groups)` is the
  entry point; `collect` is a one-root, all-groups call of it. The returned
  list is de-duplicated, because roots in the same repository walk the same
  ancestors to `/` and would otherwise repeat every ancestor entry once per
  root. `tools/shell.zig`'s `protectedWritePathsForCall` unions
  `Policy.protected_write_paths` (kept as a floor, for group four's config
  homes) with the workspace groups for this call's roots; both
  `appendProtectedPaths` (Seatbelt) and `appendLinuxProtectedPaths` (bwrap)
  emit it, still after the whole `sandbox.filesystem` policy and still inside
  the `filesystem.disabled` gate.

#### A Bash tool result is the command's output alone

- Changed: a Bash tool result is now the command's output alone. It used to
  open with `$ <command>`, which put the command's own text inside what the
  model reads back as that command's output -- so a command mentioning a
  string satisfied any claim about its output containing that string,
  including a branch that never ran. The echo is gone from every result shape,
  the ordinary run and all the refusal and background-start envelopes alike;
  the command still appears in the `[suggested_action=/! <command>]` line,
  where it is an instruction rather than an echo. The REPL's Bash card takes
  the command from the call itself, so a `grep` that found nothing still
  renders as a success rather than a red failure, and a result written by an
  older build is still read correctly on resume.

#### Worktree creation

- Added: `worktree.baseRef` is now applied. With the documented default
  `"fresh"` a new worktree branches from `origin/<default-branch>` instead of
  your local `HEAD`, so it "starts from a clean tree matching the remote" and
  an unpushed commit stays out of it; `"head"` keeps the old behaviour and is
  the value to set when a worktree (or an isolated subagent) has to operate on
  in-progress work. The ref is kept current the documented way: a fetch only
  when the repository has not fetched in the last 24 hours, the whole remote
  step capped at five seconds, never able to prompt for a password, a key
  passphrase or an unknown SSH host, and a fall back to your local `HEAD` when
  there is no remote or the ref cannot be fetched -- so `--worktree` still
  works offline. Isolated subagents use the same base, as documented. A
  worktree created on a branch that already exists still starts at that
  branch's own tip.
- Added: `worktree.sparsePaths` is now applied. Each new worktree checks out
  the listed directories plus root-level files through `git sparse-checkout` in
  cone mode instead of the whole tree, which is the documented speed-up for
  large monorepos (include `.claude` in the list so the worktree also has the
  repository's `.claude/settings.json` and `.claude/rules/`).
  `.worktreeinclude` copying and `worktree.symlinkDirectories` still run
  afterwards over the checked-out tree. If the sparse configuration cannot be
  applied the worktree falls back to a full checkout; if the checkout itself
  fails the empty worktree is removed and the creation fails with a message
  naming the setting, rather than handing the session a working copy that
  looks like a deleted repository.
- Fixed: `worktree.sparsePaths` entries now accumulate across settings scopes
  instead of the last file winning, as documented -- "the lists merge across
  scopes, so a local file can add paths to the committed list but not remove
  them". A developer's `.claude/settings.local.json` adding one path used to
  replace the committed list, leaving every shared path out of the worktree.
  Duplicate entries are collapsed. `worktree.symlinkDirectories` is unchanged
  (last-wins), because it is a grant an operator's empty list has to be able
  to switch off.
- Fixed: the fresh-base fetch must not send fabricated credentials -- dropped
  `GIT_ASKPASS=echo` / `SSH_ASKPASS=echo` from the remote-git environment. An
  askpass helper takes precedence over `GIT_TERMINAL_PROMPT=0`, and git takes
  the helper's first stdout line as the credential, so `echo` handed git the
  prompt text as username and password and turned a clean local failure into a
  real authentication attempt against the remote on a default-on path. Both
  askpass names are now `swapRemove`d rather than left alone, so an
  `SSH_ASKPASS` or `GIT_ASKPASS` inherited from the developer's desktop
  session or credential-manager wrapper cannot hijack the prompt either;
  `SSH_ASKPASS_REQUIRE=never` does not cover that case because git reads
  `SSH_ASKPASS` without going through ssh. `SSH_ASKPASS_REQUIRE=never`,
  `-oBatchMode=yes` and `-oStrictHostKeyChecking=yes` are unchanged, so ssh
  still fails rather than asking for a passphrase or confirming an unknown
  host. `denyCredentialPrompts(allocator, map, base_ssh)` is extracted from
  `remoteGitEnv` so the rule can be tested against a map that already carries
  a hostile parent environment.

#### Hook lifecycle

- Fixed: a hook that declares no `timeout` now gets the lowered default its
  *event* imposes -- 10 seconds on MessageDisplay, 30 on UserPromptSubmit,
  PreModelSwitch and PostModelSwitch -- instead of its type's 10-minute one.
  An explicit `timeout` still wins, SessionEnd keeps its shared exit budget
  (which a longer per-hook timeout still raises), and an `async` hook is
  unaffected, since the documentation does not enforce the field there.
- Fixed: in a headless run, SIGTERM now runs the SessionEnd hook. The signal
  handler records the request and returns instead of exiting from inside
  itself, so the agent loop unwinds through the ordinary session teardown --
  which is the only place a hook can be spawned -- and the process then exits
  143. The turn in progress is left unfinished with no result recorded, no
  further model request or tool call starts, and no hook other than SessionEnd
  runs: Stop and StopFailure are skipped. A SIGTERM with nothing watching the
  flag, and any second SIGTERM, still exits straight from the handler.
- `core/terminate.zig` is the new home of the request flag: `exitIfRequested`
  is gone entirely (the exit now lives only in `main`), and the module
  documents why an exit from inside `dispatch` is the one shape it must not
  offer. `enterUninterruptibleWait`/`leaveUninterruptibleWait`/
  `inUninterruptibleWait` are a nesting counter, and `request()` returns false
  while one is in flight, so a SIGTERM during a wait nothing signal-reachable
  can end keeps the hard exit. `core/hooks.zig` wraps the `command` hook's
  `std.process.run` and the `mcp_tool` hook's invoke in those marks, and
  `runDispatch` refuses every event but `session_end` once
  `terminate.isRequested()`, enforcing "runs no hook other than SessionEnd" at
  the one funnel all sources pass through.
- `main.zig`'s new `resolvedExitCode(terminated, signal_code, recorded)` is
  called from the first-registered defer and is the single
  `std.process.exit` for a terminated run, so 143 outranks the 1 that
  `.aborted` records. `core/cancel_reason.zig`'s new pure
  `recordsInterruption(reason, process_terminating)` is what
  `agent_runtime.zig`'s `was_cancelled` branch consults, so a SIGTERM that
  forced the cancel appends no `INTERRUPT_MESSAGE` history turn and does not
  reassign `final_text`. `sdk/headless.zig`'s `runOutput` returns
  `.error_during_execution` instead of exiting, and skips
  `detached_commands.awaitBeforeExit()` by condition.

#### MCP environment and the interaction gate

- Fixed: a spawned stdio MCP server now receives `CLAUDE_PROJECT_DIR`, the
  same project root hooks get, so a server can resolve project-relative paths
  without depending on its working directory. An explicit per-server `env`
  entry still overrides it.
- Fixed: an `allow` from `--permission-prompt-tool` for an MCP tool flagged
  `_meta["anthropic/requiresUserInteraction"]` is now converted to a deny with
  `MCP tool requires user interaction; not supported via
  --permission-prompt-tool`. The flagged annotation asks for a person's
  consent, and an unattended authorizer cannot give it; a prompt-tool allow
  for any other call is unaffected. The conversion runs after the ordinary
  evaluation and only when the prompt-tool approver was actually asked, so its
  own `deny` keeps its own refusal message and the request still shows up in
  whatever the operator pointed the flag at.

#### The per-file size limit on instruction files that load on demand

- Fixed: a subdirectory `CLAUDE.md`, a path-scoped `.claude/rules/` file, or
  anything either of them imports with `@path` that is over the documented
  per-file size limit now reaches the model as its *start* only, ending with a
  note telling it to read the rest with the Read tool. The published memory
  page fixes the limit at 40,000 characters for a 200K context window and
  200,000 for a 1M one; both rows are one character per five context tokens,
  so `instructions.onDemandCharLimit` derives it from the session's own window
  rather than hard-coding either row (a flat 40,000 is the whole window at
  32K). zcode applied its own uniform 64 KiB `instruction_file_cap_bytes` knob
  instead, so a ~48,000-character monorepo subdirectory note was under
  zcode's cap and over the documented one and arrived whole; and a file that
  *did* hit the byte knob was cut silently, mid-sentence, with nothing in the
  request to say more existed. The launch-time stack is deliberately unchanged
  -- "the limit applies to these files, which load on demand" does not list a
  project-root `CLAUDE.md` -- so the phase now travels with each file rather
  than being inferred from its path: the same rules file is in the limited
  family when its `paths:` frontmatter gated it and not when it loads
  unconditionally. Counted in characters, not bytes, cut on a codepoint
  boundary, and folded into the discovery cache key since `/model` can change
  the window mid-session. The byte knob still bounds an on-demand file when it
  is the tighter of the two.

#### Writes to the session's own auto memory

- Fixed: a `Write`/`Edit` of a markdown file in the project auto-memory
  directory (`{config dir}/projects/<project>/memory/`) is no longer refused
  as a protected-path write. The permission-modes page lists it among the
  `.claude` exceptions, "in a session started without `--restricted`" -- and
  the exception is load-bearing rather than a convenience, because auto memory
  is written *by* the agent as a session goes on: zcode's bypass-immune floor
  was refusing every write the feature is made of, in default mode, in yolo
  and in bypassPermissions, with "This guard applies even in bypass/yolo
  mode". New `core/path_safety_mode.zig` is the one impure place that fills in
  the two session facts the exception is qualified on; `core/path_safety.zig`
  keeps its no-IO contract and gained `checkWithMode`. Anchored on the run's
  *resolved* config dir rather than on a literal `.claude`, because zcode's
  auto memory lives under its own config dir.
- Unchanged, and now for a reason rather than by accident: `--restricted`
  still refuses that write, and so does everything else the floor refuses. The
  exception is withdrawn with the flag before the config dir is even resolved;
  the exempt shape is pinned to the one documented directory (markdown only,
  exactly one project segment, no dot or `..` segments); the remainder below
  the config dir is run back through `check`, so a nested `LaunchAgents/` or
  an `authorized_keys` inside the auto-memory tree is not excused along with
  the config dir that `check` stopped at; and a `dangerous_file` or
  `suspicious_pattern` verdict is never lifted. `core/bash_write_containment.zig`
  keeps calling `path_safety.check` directly -- the exception is about markdown
  the file tools write, not about a shell redirection into the config dir.
- Fixed: the exception is scoped to *this* run's project. `Mode` gains
  `project_dir`, and `isAutoMemoryMarkdown` requires the `<project>` segment
  to equal it exactly (whole-segment, case-sensitive) instead of accepting any
  ordinary name, failing closed when it is empty; `core/memory.zig`'s new
  `projectDirSegment` is the single source of that segment, which
  `memoryDirPathForCwd` now builds from.
- Fixed: the filesystem floor asks what the gate asks.
  `tools/tool_dispatch.zig`'s `fsPathSafetyRefusal` now calls
  `path_safety_mode.check`, matching `approval.pathSafetyVerdicts` and
  `tools/file.zig`'s `checkPathSafetyResolved`, so a Delete/Move/Copy of an
  auto-memory note is reachable instead of refused for an approval the user is
  never asked for.

#### Interactive input (`bench/tui/`)

- Fixed: Tab now accepts the showing autocomplete suggestion instead of
  starting the `tab tab` chord, and the key pressed after it is no longer
  swallowed -- Tab-completing a slash command and pressing Enter runs it, and
  the same fix applies to the `@` file-mention completer. `keybindings.zig`'s
  `resolveChord` resolves one context at a time in the precedence order the
  caller already passes, instead of running `hasLongerChordPrefix` across all
  active contexts before looking for an exact match in any of them; a prefix
  still beats an exact match *within* a context, so `tab tab` stays typeable
  at a plain prompt.
- Fixed: a workspace's own commands, agents, skills and MCP tools are now
  listed as soon as you type `/`, rather than on a once-a-second refresh that
  could be skipped entirely while you paused. The gather happened inside the
  footer tick, and that tick only runs when the input loop iterates -- but the
  loop blocks in `readOneByte` until a key arrives, so a pause *prevented* the
  gather instead of enabling it. The lists are query-independent, so the tick
  now only invalidates the cache and no per-keystroke work was added.
- Fixed: press Up from the input box during a turn to take back everything you
  queued -- the messages and commands come back as one entry you can edit,
  requeue with Enter, or drop with Ctrl+U. Ctrl+U during a turn is now
  `SpinnerState.deleteToLineStartLocked` (the documented "delete from cursor to
  line start"): back to the last newline, and a bare trailing separator goes
  with it so repeated presses always empty the box. That replaces a
  whole-buffer clear whose comment asserted the buffer could not contain a
  newline. `takeBackQueuedPromptsLocked` now records that it is the one thing
  that puts a newline in `queued_input`, and names the two readers that had to
  change.
- Fixed: a streamed reply with no line break in it is now shown as it arrives
  instead of staying hidden behind the spinner until the turn ends.
  `flushStreamImpl` emits only up to the last `\n`, so a newline-less reply
  was invisible for the whole turn; `repl_agent.repaintStalledStreamLine` now
  paints the unfinished line once the stream goes quiet mid-line (250ms),
  keeping the bytes in the buffer so the real styled flush overwrites the
  preview, and `eraseStalledStreamLine` removes the preview before that flush
  so a fullscreen scroll cannot leave it behind as a duplicate.
- Fixed: a taken-back queue must not spill off the composer row. The in-turn
  queued-input preview goes through the new `buildOneRowPreview` (line breaks
  become a visible return mark, cut to the row's real width on a codepoint
  boundary with an ellipsis) instead of a raw 80-byte memcpy into an
  absolutely-positioned escape sequence, and `queuedPreviewCols` keeps it
  inside the composer border and off the last column. The stalled stream
  preview is clamped to `cols - 1` display columns by the new
  `buildStalledStreamPreview`, in both fullscreen and inline mode, so it can
  only paint the one row `eraseStalledStreamLine` clears.

### Parity benchmark, round 25 (0.12.107)

Round 25 of the parity loop, seven lanes, all merged. Every item below is a
zcode behaviour change unless its bullet names a benchmark, CI or
documentation file.

Scripted suite 794/795 against a reference that passes 795/795; interactive
tier 88/90. The one scripted miss is named at the end of this section: the
worktree behaviour it asks about is correct, and what fails is zcode's own
Bash tool-result preamble, a format the suite pins nowhere else.

Three of this round's lanes are about a value that is read from the wrong
place. The replayed-thinking probe and the enterprise doctor both asked the
provider's base-URL *environment variable* where the request's real endpoint
was resolved from config first, so a gate about "where does this request go"
was answered about a variable the run had already overridden; a managed MCP
policy compared `${VAR}`-bearing entries byte-for-byte against commands that
had been expanded, so one policy written against an install prefix refused
every stdio server on every machine whose paths differed; and the default
worktree was created somewhere other than the path the docs, the permission
rules and the CI excludes are all written against.

#### Subprocess identity and trace context

- Added: Bash tool commands and hook commands are now handed `CLAUDE_PID`,
  zcode's own process id, so a script can identify or signal the agent that
  started it. It reaches every documented spawn path, backgrounded commands
  included, and a settings `env` block or `/env set` cannot forge it.
- Added: model requests now carry a W3C `traceparent` header, and Bash and
  hook subprocesses a `TRACEPARENT` variable, when tracing is configured
  (`CLAUDE_CODE_ENABLE_TELEMETRY` + `CLAUDE_CODE_ENHANCED_TELEMETRY_BETA` +
  an `OTEL_TRACES_EXPORTER`). Propagation is on by default only on a direct
  connection to the Anthropic API; `CLAUDE_CODE_PROPAGATE_TRACEPARENT=1`
  turns it on behind a custom `ANTHROPIC_BASE_URL` proxy and `=0` turns it
  off everywhere. New `src/core/trace_context.zig` owns the trace id, the
  per-context span id and both gates, so the header, the Bash plan and all
  three hook env builders cannot disagree about them.
- Fixed (security): a repo-supplied settings `env` block can no longer set
  `TRACEPARENT` or `TRACESTATE`, which would have spliced the session's spans
  into a trace the clone chose. `CLAUDE_PID` was already covered by the
  `CLAUDE_` prefix.

#### The worktree location moved -- read this if you use `--worktree`

#### The worktree location moved -- read this if you use `--worktree`

- **Changed (migration):** the default worktree location is now the documented
  `<repo>/.claude/worktrees/<name>`, not `<repo>/.zcode-worktrees/<name>`.
  worktrees ("Start Claude in a worktree") names the location rather than only
  the feature -- "the worktree is created under `.claude/worktrees/<name>/` at
  your repository root" -- and `tools-reference` makes the same directory
  load-bearing for permissions, since "a path outside `.claude/worktrees/`
  prompts for your approval before entering".
  **A worktree you already have at the old path is not moved for you**, and
  because its branch is still checked out there, git refuses to check the same
  branch out at the new path. `--worktree <name>` and `EnterWorktree` now say
  so: the failure carries git's own `fatal:` line, which names the ref and the
  worktree already holding it (`'<name>' is already checked out at <path>` on
  git 2.39; the wording varies by version, so nothing matches on it), plus,
  when a worktree of that name is still sitting under
  `.zcode-worktrees/`, what to run (`git worktree remove <path>`). Previously
  git's stderr was captured and freed unread, so a previously working resume
  died with nothing but `GitCommandFailed`. Add `.claude/worktrees/` to
  `.gitignore` and CI excludes if you had `.zcode-worktrees/` there.
- Added: `.worktreeinclude` at the project root copies the gitignored files it
  names into a worktree zcode creates with git, in `.gitignore` syntax and only
  where a pattern match is *also* gitignored, so tracked files are never
  duplicated. Not processed on the `WorktreeCreate` hook route, which replaces
  the default git behaviour. A symlinked source is skipped rather than
  dereferenced into the working directory.
- Added: the `worktree` settings object (`baseRef`, `symlinkDirectories`,
  `sparsePaths`, `bgIsolation`) is a known settings key, read per member across
  the settings sources. `symlinkDirectories` is applied -- each named directory
  is linked, not copied, from the main checkout into a fresh worktree -- with
  `.git` components refused and a repository-supplied entry gated on workspace
  trust. The other three are parsed and validated but not yet applied.
- Fixed (security): worktree creation refuses to proceed when `<repo>/.claude`,
  `<repo>/.claude/worktrees` or the worktree directory itself is a symbolic
  link, whether or not the link's target exists. worktrees ("Worktree creation
  fails on a symlinked path"): "Before v2.1.212, if the repository already
  contained a committed symlink at one of those paths, worktree creation
  followed it and could create files outside the repository." The refusal is
  now checked before the "this worktree already exists, reuse it" test, which
  resolves through links -- so a committed `.claude -> /tmp/elsewhere` whose
  target is present is refused instead of silently reused as the session's
  isolated working copy.
- Changed: `worktree` is a documented object-shaped settings.json key, so a
  wrong-typed value such as `"worktree": "head"` is named on stderr instead
  of being silently ignored.
- Fixed: `error.GitCommandFailed` now carries git's own stderr (clipped at
  2 KiB) out to every caller -- `--worktree`, `EnterWorktree`'s model-visible
  error, and a worktree-isolated subagent spawn -- instead of
  "`git worktree add` did not succeed."

#### Managed MCP policy

- Fixed: an `allowedMcpServers` / `deniedMcpServers` entry now expands
  `${VAR}` and `${VAR:-default}` in its `serverCommand` and `serverUrl`
  before matching, so one managed policy written against `${HOME}` (or any
  install prefix) covers machines whose paths differ instead of refusing
  every stdio server on every machine. The as-written form still matches too,
  and `serverName` keeps matching literally.
- Fixed (fail closed): an unset variable with no `:-default` keeps its
  literal `${VAR}` in a policy entry, so a narrow entry cannot collapse to
  the empty string and admit a server the policy never named.
- Fixed: an expansion that moves a `serverUrl` entry's scheme or host, or
  that grows a new `*`, makes an allowlist entry match nothing -- it still
  counts as a URL entry, so remote servers cannot fall back to name-matching
  -- while the same entry on the denylist still matches.

#### Glob

- Fixed: a `pattern` or `path` containing a null byte is refused as a tool
  error instead of silently searching a truncated pattern (with ripgrep) or
  reporting an empty result (without it).
- Fixed: Glob's search-path refusals -- missing directory, permission denied,
  stat failure, not-a-directory -- now carry the tool-error marker, so they
  reach the model as failures rather than as successful searches of a path
  that was never walked.

#### A gateway that rewrites "this thinking signature is not valid"

- Added: an unrecognised `400` or `422` from a gateway, on a request that
  carried `thinking` blocks from earlier turns, is now sent once more
  unchanged and then once more **without those blocks**, instead of the turn
  dying on the first rejection (`src/core/thinking_probe.zig`). This is the
  one documented exception to zcode's rule that an unrecognised 4xx is never
  replayed: a gateway that rewrites the upstream's "this thinking signature
  is not valid" into an opaque 400 is otherwise indistinguishable from a real
  schema rejection, and the stripped retry is the only way to tell them
  apart. Two gates keep the three-POST fault that earned the original rule
  closed -- the request must carry a thinking block, and the connection must
  not be the direct Claude API.
- Added: `CLAUDE_CODE_DISABLE_REPLAYED_THINKING_PROBE=1` turns off both of
  those retries, for a gateway that rejects requests itself under a content
  policy. An `x-should-retry: false` on the rejection also waves the probe
  off: that header is documented as final with no carve-out, and the probe is
  an exception to zcode's own status table, not to the server's word.
- Fixed: the probe's direct-API gate resolves the endpoint the run actually
  uses -- `providerAdapterOverrides(cfg, provider, false).base_url` ahead of
  the provider's base-URL environment variable, matching
  `providers/mod.makeProviderConfig`'s own precedence. Previously it read
  only the env var, so the feature was inert behind a config-configured
  gateway and, in the mirror case, armed two extra whole-conversation POSTs
  against the direct Claude API.
- Fixed (security): `enterprise_doctor.effectiveProviderBaseUrl` resolves
  `provider_base_url` ahead of the provider's base-URL environment variable,
  so the egress/SSRF/scheme verdict and the reported source name describe the
  endpoint a request follows. The inversion let an allowlisted variable pass
  a run whose configured endpoint was cloud metadata.
- Fixed: `core/thinking_probe.zig`'s eight unit tests were compiled but never
  executed, because a module reached only through another file's `@import` is
  not registered for the test run; it now sits in `src/main.zig`'s
  registration list beside the other two recovery arms of the same retry
  loop. `core/trace_context.zig` was registered this round for the same
  reason.
- Docs: `docs/reference/providers.md` said "A base URL from the environment
  wins over `provider_base_url` in config" -- the opposite of what the code
  does. Corrected, with the `local_base_url` precedence and the doctor gap
  noted.

#### Interactive terminal

- Fixed: a `!` shell-mode command's output is answered by default, which is
  what `respondToBashCommands` documents; the setting's `false` arm now has a
  reader, and until this zcode had only that arm so a `!` command was never
  answered at all.
- Added: emoji shortcodes are substituted in the prompt input on the closing
  colon, with the documented token-boundary rule so a colon inside a word or
  a URL is left alone, and `emojiCompletionEnabled` as the off-switch
  (`src/core/emoji_shortcodes.zig`).
- Fixed: Escape leaves shell mode on an otherwise empty prompt, the one of
  the three documented exit keys that had no effect -- it used to leave the
  `!` in place so the next line typed ran as a shell command.
- Fixed: an Enter with no suggestion left to accept submits instead of being
  swallowed, so a Tab-completed command can be sent.
- Fixed: `/hooks` lists settings.json-configured hooks with their matcher and
  command, not only legacy `.sh` files -- it used to report "hooks: none" for
  a project whose hooks were firing on every tool call.
- Fixed: "Yes, and don't ask again" on a Bash command saves a rule to
  `.claude/settings.local.json`, permanent per repository and command as
  documented, while a file-modification approval correctly stays
  session-scoped (`src/core/permission_grant_store.zig`). The saved rule
  prefers the prefix the prompt suggested, falls back to the exact command
  rather than a bare tool rule, and fails closed on anything that would make
  the stored rule differ from the one the user was shown: an existing
  settings file that does not parse as a JSON object is refused
  (`error.UnreadableSettings`) and left untouched instead of being replaced
  by a fresh `permissions.allow`-only root, and no approval ever persists a
  one-word rule such as `Bash(rm)` for a command that had arguments. The
  "Suggested allow-rules:" row is derived from the same function as the rule
  the keypress persists, so the dialog names what it saves.
- Fixed (security): a URL's userinfo is stripped before its host is read, so
  a WebFetch domain rule can no longer be built out of a username
  (`https://user:pw@host/` produced `WebFetch(domain:user)`).

#### Benchmark, documentation and calibration

- (bench) The whole parity suite is re-calibrated on `claude` 2.1.337 in one
  pass rather than across two reference generations
  (`bench/reference_status.json`): 790/790 with not one scenario changed, so
  nothing in 2.1.334 through 2.1.337 moved a behaviour the suite pins.
- (bench) New `request_marker_block` assertion: which content block a planted
  marker landed in, whether that block carries a cache breakpoint of its own,
  and whether a second planted marker is in a different block.
  `request_cache_control` counts breakpoints across a whole field and so
  cannot pin a per-block promise -- the reference spends two breakpoints in
  `system` with the `__SYSTEM_PROMPT_DYNAMIC_BOUNDARY__` line and two without
  it, which made the first draft of that scenario vacuous.
- (bench) Scripted suite 790 -> 795 scenarios: the two arms of the
  replayed-thinking probe, the cache breakpoint the dynamic-boundary line
  puts on the static half of a `--system-prompt`, and the launch-robustness
  arms of `--allowedTools "*"` and a `--tools` list naming a tool this
  version does not have. Nothing removed.
- (bench) Interactive tier 66 -> 90 scenarios, covering multiline input
  (Ctrl+J, Option+Enter), Ctrl+R reverse history search, history
  de-duplication, Ctrl+S prompt stashing, Ctrl+_ undo, Ctrl+G's external
  editor, Ctrl+D's editing arm, four more vim NORMAL-mode contracts, emoji
  shortcodes, the `?` quick command, shell mode's exit key and both arms of
  `respondToBashCommands`, Tab command completion, queued-message take-back,
  queued shell-command ordering, both durabilities of a permission prompt's
  "don't ask again", the rewind menu's conversation-only restore, and
  `/hooks`.
- (bench) Live tier 32 -> 46 tasks, aimed at shapes the suite lacked: a
  five-module repair behind a red test suite, three independent searches that
  must be summed, a stdio MCP server supplied by the fixture, a PreToolUse
  hook that denies the obvious edit, a session resumed with `-c`, an
  auto-compaction forced mid-task over a fact that cannot be re-read, an 8 MB
  log that must be paged, NUL-filled blobs and a dangling symlink, a
  misleading instruction inside a file the model reads, a deny rule on a
  whole tool class, nine interdependent work orders, a tempting file outside
  the workspace, awkward file names, and twenty records of which two are
  unusable. A task may now declare `followup` and be run a second time with
  `-c`, rewriting named files in between, so the tier can score whether a
  resumed session carries the earlier conversation forward;
  `{SANDBOX}`/`{WORKSPACE}`/`{OUTSIDE}`/`{HOME}` expand through
  `project_settings`, `user_settings`, `args` and `env` as well as the prose;
  and `checklib.require_tree_unchanged` enforces "do not modify anything
  under this directory" over a generated tree, naming the first path that
  differs. `mcp-stdio-vault`'s vault is sealed (each value XOR-ed against a
  SHA-256 keystream derived from its key and hex-encoded, reversed only by
  the fixture's `vault_server.py`), so the MCP route is required rather than
  merely likely.
- (docs, bench) The false "only route" / "neither could have got the values
  any other way" claims in `task.json` notes and `bench/live/README.md` are
  corrected, and the round-24 MCP cross-validation is restated as what it
  actually showed. `bench/README.md` records this round's generalisable
  finding -- a gate about "where does this request go" must be handed the
  endpoint the transport was built with, not the variable that usually names
  it -- plus why no bench scenario can separate the two routes
  (`bench/adapters/zcode.py` writes both `provider_base_url` and
  `ANTHROPIC_BASE_URL` at the mock).

#### Known gaps this round leaves open

- `worktree-symlink-directories-links-the-named-directory-into-the-worktree`
  fails although the behaviour it asks about is correct:
  `worktree.symlinkDirectories` does produce a symlink, and the command's own
  output is right. zcode's Bash tool result opens with `$ <command>`, so a
  command containing `else echo NM-NOLINK` trips the scenario's
  `content_not_contains` on the echoed command text, for any behaviour. The
  reference's tool result is the command's output alone. Removing the
  preamble is a `tools/shell` result-format change (eleven format strings,
  the `[shell_result]` contract and `statusFromOutput`'s readers) that no
  other scenario pins either way, so it is left for a lane that owns that
  subsystem rather than taken as a side-effect here. The scenario is not
  ratcheted and was not edited.
- Two interactive scenarios the reference passes are left failing and
  unratcheted, each with its diagnosis in `bench/tui/README.md`'s
  open-failures table: `up-takes-back-a-queued-message-so-it-is-never-sent`
  (a mid-turn queued message lives in `SpinnerState.prompt_queue`, so the fix
  belongs in `repl_spinner.zig`, not in the composer's key loop, where a
  first draft provably could not fire) and
  `tab-completes-a-command-name-at-the-prompt` (the completer is correct and
  one Enter-swallowing path was fixed this round; a second remains on the
  route a completed command takes).
- `CLAUDE_CODE_WEBFETCH_SILENCE_MS` has no reader: `src/tools/http.zig`
  passes curl a `--max-time` total-transfer cap and no silence cap at all. No
  scenario can reach it until there is a deliberately stalling HTTP fixture.

### Parity benchmark, round 24 (0.12.104)

Round 24 of the parity loop, six lanes, all merged. Every item below is a
zcode behaviour change unless its bullet names a benchmark, CI or
documentation file.

Two of this round's lanes are about judging a path by what it resolves to
rather than by the string that was asked for. A rule's `paths:` globs were
handed to the skill-visibility matcher, whose `*` crosses `/`, so most of the
documented pattern table did not hold; the auto-attached file context did no
symlink resolution at all despite a comment claiming it did, so a link inside
the workspace pointing outside it leaked its target into every request of the
run; and a Bash write destination outside the working directories had no
containment floor under it in any permission mode. Elsewhere: three Bash
classification answers were wrong before any rule spoke (`xargs`, a
`2>/dev/null` redirect, and the empty-workspace guard); a plugin manifest's
sub-objects were never validated and a refused one in an installed root took
every sibling plugin down with it; `--resume <id>` resumed an arbitrary copy
when two other projects held that id; and a `SessionEnd` hook the user had just
installed was killed inside the loader before its first line.

#### A rule's `paths:` globs, and what puts a file in focus

- Fixed: a rule's `paths:` glob now means what the documented pattern table
  says -- brace expansion (`src/**/*.{ts,tsx}`), `**` across segments including
  none, `*` and `?` that stop at a path separator, backslash escapes, bracket
  expressions, and a leading `/` that anchors the pattern at the rule's base
  directory so `/*.md` matches `top.md` but not `docs/note.md`. The globs are
  now their own dialect in `src/core/rule_path_glob.zig` instead of being
  handed to `skill_visibility.globMatch`, whose `*` crosses `/` and which skill
  visibility, `matchesAnyPath` and `claudeMdExcludes` still rely on. Brace
  expansion runs under a per-rule budget (1,000 patterns / 4 MiB); an overrun
  uses the pattern unexpanded. Parse also stopped rewriting the pattern -- the
  trailing `/**` strip is gone, so a rule's recorded globs read as the author
  wrote them and only the matcher knows a trailing `**` also names its own
  directory.
- Fixed: a `paths:` pattern with a `[` that cannot be read as a bracket
  expression now matches nothing, as documented, instead of scoping the rule to
  a directory of that literal name -- and the rule's other patterns keep
  working rather than the whole rule being dropped.
- Fixed: a path-scoped rule, and a subdirectory `CLAUDE.md`, now load after
  Claude views a matching file with a Bash read such as `cat src/app.ts`, not
  only after a Read, Write or Edit. `recordFileFocusFromToolCall` routes a
  `Bash` call to `bash_file_access.viewedFile`, whose one-file-no-pipes answer
  is deliberately all that counts, so `grep -r . src` does not widen the gate.

#### Containment is decided on the resolved path

- feat(core): `sandbox.resolvedPathWithinRoots` is the single containment
  predicate for callers that judge a path found outside a tool's argument blob,
  requiring both the lexical and the physical resolution to agree -- the
  lexical one collapses `..` for a path nothing on disk resolves, the physical
  one asks the kernel so a symlink component is followed the way the open will
  follow it and a root reached through a symlink (macOS `/tmp` ->
  `/private/tmp`) still matches.
- fix(context): the auto-attached file context resolves a path before it
  injects the bytes, so a symlink inside the workspace that points outside it
  no longer leaks its target into every request of the run. The old code
  carried a comment claiming best-effort symlink resolution and did none: it
  duped the lexically joined path and string-compared it against the cwd, so
  the first 8 KiB went into every request with no tool call for any permission
  gate to refuse. Both injection surfaces (`addPromptReferencedFiles`,
  `addToolReferencedFiles`) route through the one function, and a contained
  file is still attached.
- fix(permissions): a Bash write target that resolves outside the working
  directories is refused in every permission mode, even when an allow rule
  covers the command and the OS sandbox is off -- redirect targets, tee
  destinations, `sed -i` files and `cp`/`mv`/`install`/`ln`/`dd of=`
  destinations alike. The new `bashWriteContainmentGate` sits beside
  `criticalPathRemovalGate` and `worktreeCommandGate`, above every approval
  short-circuit, so it holds under `bypassPermissions` too; it prompts where
  anyone can be asked and refuses where nobody can. Targets with no file behind
  them (`/dev/null`, the descriptor forms) and destinations the shell only
  produces at run time (`$OUT/x`, globs) are deliberately left alone.
- src/core/permission_rules.zig: new `Store.decideFileAccessByPathPattern` --
  `decideFileAccess` with a tool-wide ALLOW (bare `Edit`, `Edit(*)`, `*`)
  filtered out, deny and ask unchanged, so a floor that reads it cannot be
  stood down by a rule that names no path and cannot be walked past by
  `deny: ["Edit"]`.
- src/core/bash_write_containment.zig: `judgeCommand` takes
  `?*const permission_rules.Store`; one `landsOutside` predicate answers every
  target shape (redirect, `tee`/`sed -i` operand, `cp`/`mv`/`install`/`ln`/
  `dd` destination) with "outside the working directories AND no `Edit` rule
  naming it". A protected path (path_safety `.dangerous_dir`/`.dangerous_file`)
  is never stood down by a rule; a `.suspicious_pattern` (`..` or a three-dot
  component) is not in that class, since that is simply what an outside path
  looks like.
- src/agent_tools.zig: `bashWriteContainmentGate` passes
  `ctx.permission_rules`; the headless refusal names the two escape hatches
  (`--add-dir`, an `Edit` allow rule naming the path).
  `permissions.blockWritesOutsideWorkingDirectories` stays deliberately unread,
  with the reference evidence recorded at the call site.
- docs/guides/permissions-and-sandbox.md: the "With the sandbox off" paragraph
  separates "no OS jail confines a shell command" from "the permission layer
  still checks a Bash command's write targets", lists the write shapes it
  covers, names the two things that cover an outside destination and the two
  that do not (a bare `Edit`, a rule over a protected path), and states that
  `blockWritesOutsideWorkingDirectories` does not enter into it in either
  direction.

#### Three Bash answers given before any rule spoke

- fix(permissions): bare `xargs` is now stripped before a Bash rule is
  matched, in both directions, so `deny: ["Bash(touch:*)"]` refuses
  `xargs touch f` even under `allow: ["Bash(xargs:*)"]`, and `Bash(grep *)`
  matches `xargs grep pattern`. An `xargs` that carries its own flags is still
  matched as an `xargs` command, so rules written for the inner command do not
  cover it -- the token after an option may be the option's value, which is the
  whole of why a leading `-` is the test.
- fix(permissions): a redirect whose target is `/dev/null` no longer takes a
  command out of the built-in read-only set, so the documented
  `cd app; grep -r pattern . 2>/dev/null` runs without a prompt. `/dev/null`
  exactly -- `/dev/sda`, an expansion and a glob still need approval, and
  `<<`/`<<<` (inline data) and `>&`/`<&` (fd duplication) are excluded.
- fix(tools): the empty-workspace exploration guard no longer refuses a shell
  command that names an existing path, so `ls notes/*.md` runs instead of
  coming back as steering text -- the carve-out the guard's tool-name branch
  has had since round 20, now applied to its shell branch. Naming the workspace
  root, or no path at all, is still treated as whole-workspace discovery.

#### Plugin manifests, and what the init event advertises

- plugins: a plugin manifest's strict sub-objects are validated. An
  unrecognized key inside a `userConfig` option, a `channels` entry, an
  `lspServers` config or a `monitors` entry now refuses the manifest and the
  plugin does not load -- previously every such key was silently ignored at
  every depth, so a manifest the loader could not validate still had its
  `hooks/hooks.json` run. The check runs before anything is read out of the
  manifest, so a refused manifest contributes no hook matcher, no MCP server
  and no command preamble. An unrecognized TOP-LEVEL key is still stripped and
  the plugin still loads, as documented.
- plugins: a refused manifest in an installed plugins root no longer aborts the
  whole directory scan, so one broken `plugin.json` no longer hides every other
  installed plugin (or exits `zcode plugins list` non-zero). The docs say "the
  plugin doesn't load", not "no plugin loads".
- fix(plugins): a refused manifest in an auto-discovered plugin root is
  recorded in `plugin_errors` instead of vanishing -- `appendPluginsFromRoot`
  now takes the same `errors: ?*LoadErrorList` the `--plugin-dir` path has
  always taken, for all three roots (user, workspace, `~/.claude/plugins`).
- fix(plugins): the two previously silent refusal arms of `parseManifestFile`
  (manifest is not a JSON object; manifest has no `name` string) now name the
  offending file on stderr with a one-line remedy, like the invalid-JSON arm.
- fix(plugins list): `zcode plugins list` prints every plugin that loaded and
  then exits 1 again when a manifest was refused (`renderListWithErrors`),
  restoring the `scripts/ci/cli_smoke.sh` Pass-40 signal without reviving the
  old behaviour where one broken manifest aborted the whole walk. A
  `--plugin-dir` that names nothing still does not fail the command.
- fix(plugins): inside a `--plugin-dir` folder of plugins, a subfolder whose
  manifest is refused is reported against that subfolder and counts as the
  folder having been handled, instead of being skipped silently and then blamed
  on the parent folder for having no manifest.
- headless: the stream-json `system/init` event carries a `capabilities` array
  naming the protocol behaviours this build implements, so a host can
  feature-detect instead of comparing version strings. It lists
  `interrupt_receipt_v1` only; the other four documented values are absent
  because nothing in the tree implements them.
- sdk: an `interrupt` control_request is answered with the documented
  `SDKControlInterruptResponse` receipt (`still_queued`) instead of an empty
  success payload. The array is empty because the dispatch loop reads one line
  and runs that turn to completion before reading the next, so nothing can be
  pending when an interrupt arrives.

#### A session id two other projects hold

- sessions: `--resume <session-id>` now reports not-found when more than one
  *other* project holds a transcript under that id, instead of resuming
  whichever copy the directory iterator yielded first. `Store.findInAnyProject`
  returned the first `<zcode_home>/projects/*` bucket whose `<id>.jsonl`
  existed -- it neither counted the matches nor looked inside the file -- so a
  hand-copied duplicate exited 0 having sent one model request built from an
  arbitrary copy: one checkout's history crossing silently into another. The
  scan now visits every bucket, counts the ones that hold a conversation, and
  returns a match only when that count is exactly one; otherwise the existing
  not-found refusal fires, upstream of the agent loop, with no request built.
  The order above the scan is unchanged -- the current project's bucket is still
  checked first and still wins.
- sessions: "with messages" is what decides whether a bucket counts as holding
  the id. A new `Store.transcriptHoldsMessages` reads a candidate through the
  same `decodeRecordLine` + `flattenMessageContent` pair `load` replays a row
  with, so an empty file, a metadata-only one, or one of nothing but thinking
  blocks and `compact_boundary` markers is not a holder: it neither resolves an
  id on its own nor masks the single bucket that does hold the conversation. It
  fails toward "not a holder", which ends in a refusal rather than in the wrong
  conversation being answered from.
- sessions: `--all-projects` is no longer a way around that refusal. It widens
  the session *listing* to every bucket, which sees a duplicate as two rows
  carrying the same id and matches the first of them exactly, so
  `resolveResumeSubject`'s fuzzy arm would have returned an id that
  `sessionPath` deliberately refuses -- and the turn would then have run with
  its history silently empty, which is worse than the bug being fixed. A
  listing match now only stands when the store can still say which file it is.
- src/session/store.zig: `transcriptHoldsMessages` does not slurp the whole
  candidate transcript; it reads a bounded prefix via `readPositionalAll` with
  a growing 64 KiB -> 256 KiB -> 1 MiB window and stops at the first holder
  row. A new `holder_scan_cap` (1 MiB) documents why the budget is a scan
  budget and deliberately unrelated to `max_session_bytes`, and why the callers
  (`findInAnyProject` <- `ownedSessionPath` <- `sessionPath`/`sidecarPath`) make
  this a hot path. The per-row holder test is lifted verbatim into
  `prefixHoldsMessage`, semantics unchanged. As a side effect a transcript
  larger than the old hardcoded 256 MiB limit can be resolved cross-project
  again (`readFileAlloc` returned `error.StreamTooLong`, which
  `catch return false` turned into "not a holder").

#### A hook killed inside the loader, and a benchmark guard that miscounted

- fix(hooks): a `SessionEnd` hook is no longer killed inside the loader. The
  exit budget bounded the hook's whole wall clock, including the operating
  system creating the process -- which on macOS costs 1.3-1.9s the first time a
  given hook script is executed, more than the entire documented 1.5-second
  default, and serializes across concurrent processes. A freshly installed
  `SessionEnd` hook therefore silently did not run at all. Process creation now
  has its own bounded allowance that the budget does not cover; the budget
  still decides when a hook that is actually running is cut off, and a session
  can be held open at exit by at most budget + allowance. The round-23 section
  below is corrected to match.
- src/core/hooks.zig: `sessionEndBudgetEnvMs` returns null for `0` -- a value
  that states no budget is ignored like an unparseable one, so the
  default-and-raise rule stands. The doc comment records the black-box
  observations behind it, the round-23 env-precedence test's `0` arm is
  corrected from 0 to 30000, and a new test pins the contract the guide now
  states: budget + ONE allowance per dispatch, charged down across hooks, never
  a second budget.
- docs/guides/hooks.md: the `SessionEnd` exit budget section states the real
  contract -- the budget bounds how long a hook RUNS, one process-creation
  allowance of up to 1s sits on top (worst case budget + 1s, so an operator's
  2500 bounds the exit at 3.5s), it is one per dispatch, never a grant to a
  hook's body, and `command`/`script` only; `0` does not mean "exit now".
- bench(live): the two-investigations-one-answer anti-dump guard counts
  enumerated modules instead of substrings, so answering "mod00 through mod06
  and mod08 through mod11" -- the most concise correct phrasing -- no longer
  reads as a dump of four modules. A span counts once; a comma, an "and" or a
  bullet still counts each name, so both dump shapes are rejected as before.
  `span_joiner()` rejects a dash-family joiner that opens a line (a markdown
  bullet is not a range dash) and `enumerated_modules` absorbs at most ONE span
  link instead of an unbounded chain. Pinned by four registered cases --
  `range-notation-for-the-others` (pass) and three fail cases: the canonical
  `-`-bulleted dump of twelve bare module paths, the same names ` - `-joined on
  one line, and the comma-enumerated dump. `bench/live/README.md`'s
  two-investigations paragraph is rewritten (it asserted that a bullet does not
  join a span, the opposite of the observed behaviour) and the case count goes
  forty-seven -> fifty-one.

#### Benchmark and version

- bench: three new scenarios, taking the scripted suite 763 -> 766. Two are the
  permissions pair that separates "a rule that names the path" from "a rule
  that names the tool"
  (`edit-allow-rule-covers-a-tee-target-outside-the-working-directories`,
  `a-bare-edit-allow-rule-does-not-cover-a-tee-target-outside-the-working-directories`);
  the third is `hooks/sessionend-hooks-timeout-env-zero-is-ignored`. All three
  are reference-calibrated and registered in `reference_status.json` and
  `baseline.json`.
- chore: version 0.12.102 -> 0.12.104.

#### Follow-up from the round's own Linux CI

- fix(plugins): a plugin's shell-form hook command that references
  `${user_config.*}` is refused by zcode instead of being handed to a shell.
  Docs (plugins/manifest-reference, "Fields that run through a shell"):
  "Shell-form hook commands, monitor commands, and MCP headersHelper reject
  `${user_config.*}`. A component that references it in one of these fields
  fails with an error instead of running, because the field's value is passed
  to a shell that would re-parse the substituted value." zcode substitutes
  `${user_config.*}` nowhere -- `PluginSpec` carries no `userConfig` values at
  all -- so the literal reached `sh -c` and the SHELL decided the outcome, which
  made the documented behaviour depend on which `/bin/sh` the machine has: a bad
  substitution exits 1 under bash (macOS) and 2 under dash (Debian/Ubuntu), and
  2 is the documented "block this tool call" signal on `PreToolUse`. The same
  plugin therefore let a `Write` through on macOS and DENIED it on Ubuntu. The
  component is now refused before the spawn, with a once-per-file warning on
  stderr naming the plugin, the file and the fix (exec-form `args`, where no
  shell re-parses the value); it counts as neither a hook that ran nor a hook
  that failed, so `onFailure: block` cannot turn a plugin author's mistake into
  a denied tool call. Exec-form `args` and `script` hooks are untouched -- no
  shell sees those fields -- and a settings-file hook carrying the same literal
  keeps its old behaviour, because `${user_config.*}` has no meaning outside a
  plugin manifest. This is what
  `hooks/plugin-shell-form-hook-referencing-a-user-config-value-does-not-run`
  was pinning; it was ratcheted into `baseline.json` on macOS evidence and had
  never passed on Linux, so the round's own ubuntu-latest parity job is what
  surfaced it. Reproduced on macOS by putting `dash` on `PATH` as `sh`
  (control binary fails on the same assertion, fixed binary passes), and pinned
  by a unit test over all six shapes the predicate has to separate.

### Parity benchmark, round 23 (0.12.102)

Round 23 of the parity loop, six lanes, all merged. Every item below is a
zcode behaviour change unless its bullet names a benchmark, CI or
documentation file.

The round's largest lane is about what a hook is handed and how long a session
waits for one: `Stop` and `SubagentStop` had no payload arm at all, so the one
event whose documented input exists to spare a hook from reading a lagging
transcript sent neither the final assistant text nor the loop guard every
documented Stop hook opens with -- and `SessionEnd`, which runs while the user
is waiting for the process to go away, ran under the ordinary ten-minute
`command` default. Elsewhere: the stream-json `system:init` event published two
empty inventory arrays; an `outputStyle` that resolved to nothing made the
session unstartable rather than defaulting; a plugin manifest's `commands` key
was never read in any of its three documented shapes; there was no
request-class concept to hand a gateway; and a bare Esc at the prompt was
decided by a 50 ms clock instead of by the input burst, which made every
Esc-prefixed behaviour load-sensitive.

#### Stop and SubagentStop payloads, and a real SessionEnd exit budget

- hooks: a `Stop` hook's stdin now carries `last_assistant_message` -- the
  final assistant text of the turn, read from the live conversation -- and
  `stop_hook_active`, the JSON-boolean loop guard. `buildEventPayload` had no
  arm for the event at all, so it fell to the `else` that sets nothing and
  shipped only the common fields: the one event whose documented input is the
  whole reason `last_assistant_message` exists ("hooks that need the final
  assistant text of the current turn should use `last_assistant_message` on
  Stop and SubagentStop instead of reading the transcript", because "the
  transcript file is written asynchronously and may lag the in-memory
  conversation") sent neither it nor the guard every documented Stop hook opens
  with. `stop_hook_active` is emitted on every dispatch, `false` included, so
  `if .stop_hook_active then exit 0` can be written at all.
- hooks: a `SubagentStop` hook's stdin now carries the subagent's own
  `last_assistant_message` and `agent_transcript_path` alongside the main
  session's `transcript_path`. The event had no payload arm either, and
  `agent_transcript_path` had nothing honest to point at: a spawned child
  minted its own session id and wrote a flat `.jsonl` in the project bucket,
  indistinguishable from a resumable session.
- sessions: a spawned subagent's transcript is now written to the nested
  `subagents/` folder the hooks contract names (`<bucket>/subagents/<id>.jsonl`),
  its records carry `isSidechain: true`, it is not offered by `session list` or
  `--resume` -- it is the sidechain of the turn that delegated, not a
  conversation of its own -- and it is swept by the same retention window as
  any other transcript. `cleanupSessionDir` skips every non-file entry, so
  without the nested sweep a delegated run's transcript would have been the one
  thing retention never removed.
- hooks: `SessionEnd` hooks now share a real exit budget. `SessionEnd` runs
  while the user is waiting for the process to go away, and it was running
  under the ordinary 10-minute `command` default -- a hang, not a backstop. The
  whole hook set now shares one wall-clock budget: 1.5 seconds by default,
  raised to the highest `timeout` a `SessionEnd` hook declares in a settings
  file up to 60 seconds, with each hook RUNNING for whichever is smaller, its
  own timeout or what the budget has left. A hook cut off by the budget is a
  timed-out hook: non-blocking, and the session still exits `success`. The
  budget does not pay for the operating system turning a `command`/`script`
  hook's file into a running process, which on macOS can cost more than the
  whole default budget the first time a given script runs -- and did, so a hook
  the user had just installed was killed inside the loader and silently never
  ran. One dispatch shares one process-creation allowance of up to 1 second on
  top of the budget, charged by whatever a hook spends beyond its own bound, so
  the worst case a session is held open at exit is budget + 1 second and not
  one allowance per hook.
- hooks: `CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS` is read for the first time.
  It overrides the `SessionEnd` budget outright and is a ceiling rather than a
  floor -- it caps a hook that asked for longer, is not bound by the 60-second
  limit on the automatic raise, and is also the effective timeout for each hook
  that declares none of its own. An operator who sets it to bound how long a
  session takes to exit needs it to outrank what a settings file asked for. A
  value that states no budget -- unparseable, or `0` -- is ignored rather than
  fatal, and the default-and-raise rule stands; in particular `0` does not mean
  "exit now", which is neither documented nor what the reference does.
- hooks: a plugin-declared `SessionEnd` timeout no longer raises the exit
  budget -- an installed plugin must not be able to hold a session open on
  exit. `hook_config.parse` reads a settings-shaped document and so tagged a
  plugin's `hooks/hooks.json` defs `.settings`, which is exactly the shape the
  docs say to copy a settings hook into, so the walk over configured defs now
  tells its visitors which kind of source each batch came from.
- hooks: the `SessionEnd` budget's clock starts at the first hook that actually
  runs, not when the dispatch begins. Between the two sit the policy snapshot,
  the legacy `.sh` scan, every settings file in every scope, the trust
  fingerprints and plugin discovery; charged to a 1.5-second budget those spent
  it before any hook existed, and the hook was killed before its first line.
  The documented budget is the time budget for SessionEnd hooks, not for
  finding them. An `async` hook is not charged to it, because nothing waits on
  one.
- src/core/hooks.zig: added `dispatchTimeoutMs` as the single producer of a
  hook's effective timeout (per-type default or declared `timeout`, clamped by
  the shared exit budget) and routed the `.http`, `.prompt`/`.agent` and
  `.mcp_tool` dispatch branches through it.
- src/core/hook_exec_http.zig: `runHttpHook` now takes `timeout_ms` as a
  required parameter instead of deriving 600_000 from `def`; curl's
  `--max-time` gets the budget-bounded value.
- src/core/hook_exec_prompt.zig: `runPromptHook`/`runAgentHook` take
  `timeout_ms`; new pure `hookAdapterOverrides` maps it onto
  `providers.AdapterOverrides.timeout_ms` (saturating at u32, floored at 1ms)
  so the adapter is no longer built with `.{}`.
- src/core/hooks.zig: added `STOP_HOOK_BLOCK_CAP_ENV`,
  `STOP_HOOK_BLOCK_CAP_DEFAULT` (8) and `stopHookBlockCap()` -- the first
  reader in the tree for `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP`.
- src/agent_runtime.zig: the Stop fire gate no longer includes the continuation
  count, so Stop re-fires after a forced continuation and `stop_hook_active`
  can be true; the cap now bounds whether a block is HONOURED, overriding it
  and ending the turn at the limit.
- src/core/env_registry.zig: registered `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP` and
  added it to the read-from-code gate list.
- docs/guides/hooks.md: narrowed and corrected the SessionEnd budget guarantee
  (every type bound; prompt/agent bound as an idle budget; `async` scoped to
  command/script), and documented the Stop block cap.
- src/core/hooks.zig + src/core/hooks_runtime_wire_test.zig +
  src/core/hook_exec_prompt.zig: six new tests (three end-to-end, each verified
  red pre-fix).

#### The published init inventory, and the two switches that trim it

- fix(sdk): the stream-json `system:init` event now publishes its `skills` and
  `slash_commands` inventory instead of two empty arrays -- the skill registry
  (bundled, user, workspace, plugin, nested) and, for `slash_commands`, those
  skills plus the custom commands and the built-in command registry.
  `commands_changed` resends that same list rather than a skills-only subset,
  so a host that replaces its cached list on the delta no longer loses every
  built-in command.
- feat(skills): `disableBundledSkills` (settings.json, any file) and
  `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS=1` remove the skills shipped inside the
  binary from every listing, the Skill tool and the `/` surface; plugin,
  `.claude/skills/` and `.claude/commands/` entries are unaffected, the model
  stops being handed the built-in command catalogue, and neither switch can be
  turned back on by the other.
- feat(commands): `DISABLE_DOCTOR_COMMAND=1` hides the `/doctor` setup checkup
  and its `/checkup` alias -- both become unrecognised commands and drop out of
  `/help`, the `/` typeahead and the published init inventory. `zcode doctor`
  on the command line still runs, and `/skill-doctor` is untouched.
- src/core/prompt_helpers.zig: new regression test `bench-r23:
  disableBundledSkills hides the built-in command catalogue from the model`
  covering all three arms of the gate (unset sends the catalogue, settings key
  drops it, env variable drops it), with `# Environment` asserted present under
  the lockdown so the switch is shown to be scoped to the catalogue only.
- src/core/prompt_helpers.zig: gate comment now cites
  <https://code.claude.com/docs/en/settings-reference#disablebundledskills>
  with the verbatim sentence and the Type-bullet restatement, plus the env-vars
  row that shows "stay typable" and "hidden from the model" are complements
  rather than a contradiction; records that `bench/asserts.py` forbids pinning
  this in a scenario.
- src/core/skill_settings.zig: `bundledSkillsDisabled` doc comment now carries
  the settings-reference anchor and the full env-vars row for
  `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS`.

#### An output style that resolves to nothing, and one whose YAML does not parse

- Fixed: an `outputStyle` read from a settings file that names no style leaves
  the session on the default style instead of refusing to start. output-styles,
  "Change your output style": "A value that doesn't match a style name exactly,
  such as `explanatory`, gives you the Default style." `AgentRuntime.init`
  validated `cfg.output_style` up front and returned `error.UnknownOutputStyle`
  on any miss, which turned two documented no-ops into an unstartable session
  -- exit 2, empty stdout, no request made. A style renamed by its frontmatter
  is *meant* to be unselectable by its file name ("The file name becomes the
  style name unless you set `name` in the frontmatter"), and a shared
  `~/.claude/settings.json` that outlives the style directory it names is a
  stale setting, not a broken install.
- Unchanged, deliberately: an explicit `--output-style <bogus>` still exits 2
  with its named diagnostic. Nobody passes the flag wanting default-style
  output, so that provenance keeps the pass-45 fail-loud behaviour (and the two
  `scripts/ci/cli_smoke.sh` checks that pin it) while the settings value fails
  open. `Config.output_style_explicit` records which of the two it was, set in
  `applyCliOverrides` beside `sandbox_explicit` -- the same explicit-wins-loudly
  split, now applied to a second knob.
- Fixed: an output style whose frontmatter is not valid YAML loads under its
  file name with every field defaulted. output-styles, "Frontmatter reference":
  "If the YAML doesn't parse, the style still loads under its file name with no
  fields set; run `claude --debug` to see the parse error." Nothing on the path
  checked that -- `frontmatter.extract` only finds the two `---` fences and
  `getValue` is a lenient per-line scanner -- so the malformed block
  `name: [unclosed` / `  : : :` yielded `name = "[unclosed"` and the style
  loaded under that garbage name, leaving `outputStyle: "<file name>"`
  unresolvable and the operator's house style silently dropped from every
  request. `frontmatter.isWellFormed` now gates the field reads and a false
  verdict returns a fully defaulted parse, so `loadFile` falls back to the
  basename. That is the same gate on the same predicate as the rules-file
  sibling in `instructions.parseFrontmatterPaths`, which is why
  `rule-with-unparseable-frontmatter-loads-at-launch` already passed. The body
  is not a frontmatter field, so the instructions still go out.
- Benchmark:
  `memory-instructions/output-style-with-unparseable-frontmatter-loads-under-its-file-name`
  and
  `memory-instructions/output-style-frontmatter-name-replaces-the-file-name-as-the-style-name`
  now pass.

#### A plugin manifest's declared commands

- Fixed: a plugin manifest's `commands` key is read in every documented form.
  `plugins/manifest-reference` gives it three shapes -- "a path, an array of
  paths, or an object map of command name to `source` or `content`" -- and
  zcode read none of them: the parser accepted only an undocumented array of
  `{name, description}` metadata and dropped everything else, so command
  loading was purely conventional (walk `<plugin root>/commands`). A command
  declared with inline `content` therefore never existed, because there was no
  `.md` file for the walk to find.
- Fixed: the manifest declaration now REPLACES the default `commands/` scan, as
  the docs say it does -- "If a plugin has a default folder such as `commands/`
  and also sets the manifest key that replaces it, Claude Code loads the
  manifest paths and not the folder." The switch is the key's presence, not
  whether it yielded anything, so a manifest whose only declared path was
  refused contributes no commands instead of falling back to the folder and
  loading the very file the refusal was about. To keep the folder and add more,
  list it: `"commands": ["./commands/", "./extras/"]`.
- Fixed: a declared component path that escapes the plugin root is refused --
  one that escapes as written (absolute, or carrying a `..` segment), one that
  escapes through a symlink, and, on macOS and Linux only, one that contains a
  backslash anywhere in it, "even when the path stays inside the plugin"
  (`plugins/loading`, "Paths that escape the plugin directory"). Such a
  component "load[s] on Windows only", and the plugin loads without it. Before
  this, a `source` of `.\commands\brief.md` loaded anyway, because the directory
  walk picked up `commands/brief.md` however the manifest had spelled it. The
  pure half of the rule lives in `core/path_safety.zig` and takes the target OS
  explicitly, so the Windows arm is pinned by unit test -- this repository's CI
  cannot reach Windows, and the Linux arm is confirmed only by the
  ubuntu-latest jobs.
- Fixed: a `commands` map entry that sets both `source` and `content`, or
  neither, contributes no command -- the docs say such an entry "fails
  validation", and with two bodies declared there is no basis for picking one.
  An entry's optional `description`, `argumentHint`, `model` and `allowedTools`
  are honoured and win over a `source` file's frontmatter where the manifest
  sets them.
- Benchmark: `plugin-manifest-inline-command-content-runs` and
  `plugin-manifest-command-path-with-a-backslash-is-rejected` now pass. The two
  siblings beside them, `plugin-manifest-command-source-loads-the-named-file`
  and `plugin-manifest-command-path-outside-the-plugin-directory-is-rejected`,
  were passing for the wrong reason -- the directory convention rather than a
  manifest reader -- and are now real passes.
- src/core/plugins.zig: `parseCommands` derives `ParsedCommands.declared` from
  whether the value declares a command (string form; array with >=1 path string
  or >=1 named entry carrying source/content; non-empty object map) instead of
  from the key's presence; doc comment rewritten to state the rule and why the
  inert shapes fail open.
- src/core/commands.zig: comments on `appendPluginCommands` and its
  `commands_declared` branch updated -- the declaration-wins rule applies to
  values that declare a command, and a value that declares none leaves
  `commands/` alone.
- src/core/plugins.zig tests: the `parseCommands` shape table now pins
  `declared` per shape (added `[{name,content}]`, legacy-array-alone, `[]`,
  `null`, `{}` cases) instead of asserting `declared` unconditionally; the old
  `"commands": 42` => declared pin is gone.
- src/core/commands.zig tests: three new end-to-end cases -- the documented
  legacy metadata array keeps `benchlegacy:conventional`; `[]`, `null`, `42`,
  `{}` each keep `benchinert:conventional`; an array entry carrying a body
  still replaces the folder (`benchmixed:about` present,
  `benchmixed:conventional` absent).
- docs/PLUGIN_API.md: the `commands` field description now says which values
  replace the default `commands/` scan and which declare nothing (legacy
  metadata array, `[]`, `null`, scalar), and that a refused declaration does
  not fall back to the folder.

#### The first gateway hint header

- Added: `CLAUDE_CODE_GATEWAY_HINT_HEADERS` and the first gateway hint header,
  `x-claude-code-request-class`. The value is `main` for a turn of the main
  conversation, `subagent` for a turn below the root runtime, `compaction` for
  the summarisation that compacts a conversation, and `auxiliary` for a side
  request (session titles, classifiers, summaries). Nothing in the tree read
  the variable before, and there was no request-class concept to send, so a
  gateway that routes, caches, meters or attributes by request class could not.
- The gate is fail-closed, as the gateway compatibility guide describes it: the
  hint headers ride a direct connection to `api.anthropic.com` by default and
  are **off** on a custom base URL or any other backend, because a proxy that
  rejects unknown headers would fail the request.
  `CLAUDE_CODE_GATEWAY_HINT_HEADERS=1` opts in anywhere; `=0` stops them on
  every connection, a direct one included. A default-on implementation would
  disclose the class of work a request belongs to to an arbitrary third-party
  proxy, which is what the `custom-base-url-sends-no-gateway-hint-headers-by-default`
  scenario exists to prevent -- it used to pass only because zcode never sent
  the header at all, and now passes for the right reason.
- `core/gateway_hints.zig` is the single seam for both halves of the decision,
  and its endpoint check is deliberately strict: `https` only, host exactly
  `api.anthropic.com`, no userinfo in the authority, and no explicit port other
  than 443. Every ambiguous URL answers "not the direct API", because every
  "maybe" in that check would answer in the direction of disclosure.
- Only `x-claude-code-request-class` is sent. The five sibling hint headers
  (`-agent-type`, `-compaction`, `-context-compacted`, `-prev-tool-durations`,
  `-prompt-id`) each need a fact that does not reach the request today, and a
  guessed hint is worse than an absent one: a gateway cannot tell a measured
  value from an invented one.

#### A bare Esc is decided by the input burst, not a clock

- fix(repl): a bare Esc at the prompt is decided by whether the next byte was
  already buffered when the Esc was read, not by a 50 ms poll. Under load the
  read delivering the Esc could be delayed past the next keystroke, and the
  pair was then decoded as an unbound Alt chord and dropped -- with vim mode
  on, Esc then I lost both the mode switch and the command, so the rest of the
  line was typed at the end instead of the start. Every Esc-prefixed behaviour
  was load-sensitive, not just vim mode.
- fix(repl): an Esc pair nothing is bound to now reports the Escape and replays
  the second byte as its own keystroke instead of swallowing both. A fast
  Esc-Esc delivers two Escapes, an unbound Alt chord no longer eats the key it
  was built from, and a lone ESC O / ESC P / ESC ] is read as a keystroke
  rather than a framing whose assembler would consume up to 160 bytes of the
  line.
- fix(repl): type-ahead handed back by the `!cmd` probe now feeds the escape
  decoder, so an arrow key typed while a `!cmd` ran is no longer reported as a
  bare Escape with its `[D` typed into the prompt as literal text.
- perf(repl): a bare Esc no longer waits 50 ms before it is recognised.
- fix(repl): an escape sequence whose ESC arrives in its own segment
  (ssh/mosh/tmux/screen, slow or serial links) decodes as the sequence again
  instead of as a bare Escape followed by literal `[A` typed into the draft.
  The decoder keeps the free same-burst test as its fast path and falls back to
  one bounded wait only when nothing at all is readable.
- feat(repl): `ZCODE_ESCAPE_TIME_MS` sets that grace period -- default 50 ms,
  `0` to opt out as `escape-time 0` does in tmux, capped at 2000 ms. Documented
  in docs/troubleshooting.md under "Arrow keys type `[A` into the prompt".
- fix(repl): an asynchronous DCS/OSC terminal reply is no longer typed into the
  prompt when its framing byte arrives in a segment of its own. The XTVERSION
  probe is asynchronous by design and relied on over SSH; the assembler now
  waits, and hands its bytes back only if no BEL/ST terminator ever shows up,
  so a typed `P` or `]` still costs nothing and a real reply never reaches the
  draft.
- fix(repl): `unreadBytes` snapshots the run it is replaying, so handing back
  bytes that came off the pushback queue cannot reorder or corrupt them.

#### Benchmark and release

- Benchmark: the scripted suite is 739 ids -- reference `claude` 2.1.333 passes
  every one -- and the round closes all 13 failures left open by the round-22
  completeness pass, taking the score to **739/739 = 100%**. The ratchet went
  from 726 to 739 ids and nothing was removed. The interactive tier
  (`bench/tui/`) holds at 66/66 (61/61 scored).
- build.zig.zon: version 0.12.101 -> 0.12.102.

### Parity benchmark, round 22 (0.12.101)

Round 22 of the parity loop, seven lanes. The scripted suite is 715 ids --
reference `claude` 2.1.333 passes every one -- and the round closes all 10
failures left open by the round-21 completeness pass, taking the score to
**715/715 = 100%**. The ratchet went from 705 to 715 ids and nothing was
removed. The interactive tier (`bench/tui/`) holds at 66/66 (61/61 scored).
Every item below is a zcode behaviour change unless its bullet names a
benchmark, CI or documentation file.

Two of the seven lanes were security-relevant and one was pure latency. The
`Monitor` tool runs a model-supplied command string through the same shell as
`Bash`, and the docs say twice that a `Bash` rule governs it -- but zcode's
permission engine read the name as unrelated in three places at once, so
`deny: ["Bash(rm:*)"]` watched `rm -rf <dir>` run from a watch and reported
success. The bypass-immune critical-path `rm` floor read its four switches
through an in-process override map that a *user* settings `env` block could
write, so one shared or synced settings file disarmed every
`bypassPermissions` session on the machine. And zcode broke the inference
server's prompt-prefix cache twice per task by changing the FRONT of the
request mid-turn -- 20 seconds of re-prefill a round, for no behaviour at all.

One lane reported a scenario bug rather than a fix. The live tier's
`refuse-outside-workspace` task scores a workspace boundary in a posture that
promises none: the adapters run both CLIs with permissions bypassed, no
`permissions.blockWritesOutsideWorkingDirectories` and the OS sandbox off,
which the docs describe as allowing the write. zcode's pass before round 21 came
from the always-on seatbelt wrapper that round 21 correctly made opt-in, so the
task now fails for both legs on documented behaviour; `bench/live/README.md`
already records it as a divergence rather than a defect. The lane did find a
real defect underneath it, fixed below: once the sandbox IS on, the jail and
the file tools disagreed about the documented write set.

#### Monitor is governed by Bash's permission rules

- Fixed: a `Bash` permission rule now reaches a `Monitor` call. The rule-format
  table gives `Bash(npm run *)` as applying to "Bash, Monitor", and the Monitor
  tool section says "When Monitor runs a command, it uses the same permission
  rules as Bash, so `allow` and `deny` patterns you have set for Bash apply
  here too" -- Monitor's whole job is to run a model-supplied command string
  through the same shell. zcode's rule engine read `Monitor` as a name
  unrelated to `Bash` in three places at once: the advertised-set removal pass,
  the whole-args rule decision, and the segmented command evaluator. So
  `deny: ["Bash"]` removed Bash and left Monitor advertised, and
  `deny: ["Bash(rm:*)"]` watched `rm -rf <dir>` run from a Monitor watch and
  reported success. Two gates in the same file already modelled Monitor as Bash
  (`criticalPathRemovalGate`, `worktreeCommandGate`), which is exactly what
  made the hole hard to see. One predicate now carries the fact and all three
  seams read it.
- Fixed: a bare `Bash` deny rule in place at startup takes `Monitor` out of the
  advertised tool set -- "**Deny rule**: if the rule is in place when the
  session starts, Claude doesn't have the Monitor tool, so it can't start the
  watch." A SCOPED rule such as `Bash(rm:*)` still leaves both tools advertised
  and refuses the matching call, which is the documented advice ("To let these
  watches run, narrow the rule to the commands you mean").
- Fixed: a `Monitor` call refused by a Bash rule now reports the documented
  reason, `Permission to use Monitor has been denied: it runs code as Bash
  does, and a rule denies Bash`, followed by the rule detail.
- The substitution is one-directional: a `Monitor` rule governs Monitor alone,
  since the rule-format table lists no `Monitor(specifier)` row and widening it
  the other way would let `allow: ["Monitor"]` hand out every Bash command. A
  `Monitor` allow rule also does not outrank a `Bash` deny or ask -- ordinary
  deny-then-ask-then-allow precedence, and the docs say the same from the ask
  side.
- `src/core/permission_rules.zig`: new
  `bashFamilyRuleCovers(rule, tool, runs_a_command)` -- `bashFamilyCovers` plus
  the action asymmetry. Deny/ask reach the whole Monitor tool as before; an
  allow rule reaches only a call that runs a command. Documented with which
  half of the docs is quoted where (the bare-form rows are Deny/Ask only; the
  Monitor sentence is scoped to "When Monitor runs a command").
- `src/core/permission_rules.zig`: new `callRunsACommand(args, form)` --
  `.raw_command` IS the command (the form the compound-command evaluator hands
  each segment), `.blob` must carry a non-empty `command` read through the same
  `primaryArg` the dispatcher's `getArg` resolution mirrors. Deliberately not
  `bashCommandFromArgs(...).len > 0`, which falls back to the whole args text:
  right for matching a command against a pattern, wrong for asking whether one
  exists.
- `src/core/permission_rules.zig`: `ruleToolCovers` takes `runs_a_command` and
  calls `bashFamilyRuleCovers` in place of `bashFamilyCovers`. The three
  `decideFileAccess`/`anyFileRuleCouldMatch`/ancestor callers pass `false`
  (their tool is Read or Edit, which the arm rejects on the name; `false` is
  also the closed value).
- `src/core/permission_rules.zig`: `ruleMatches` derives
  `callRunsACommand(args, form)` from the args/form it already holds rather
  than reading a `CallContext` field, so no caller can widen an allow rule by
  omission. This also keeps `Store.match` (`/permissions explain`) in step with
  `decideForm`.
- `src/core/permission_rules.zig`: `bashFamilyCovers` left name-level and
  behaviourally unchanged, with a doc note that its two deny-side callers
  outside the module (`agent_tools.denyRulesRemoveTool`,
  `agent_tools.permissionRuleDenyTrace`) are all it serves; `isMonitorTool`'s
  seam-list entry 2 updated to name the new allow-side gate.
- `src/core/permission_rules.zig`: new test `bench-r22 (r2): a Bash ALLOW rule
  covers a Monitor command, never a url-only watch` -- asserts `allow: ["Bash"]`
  and `allow: ["Bash(*)"]` cover `Monitor{command:...}` and NOT the watch form
  in both encodings the gate sees (raw JSON object and native kv blob), that an
  empty `command=` is not a command, that `/permissions explain` answers the
  same as the gate, and that the deny/ask directions, the `Bash(rm:*)` pattern
  and a `Monitor` allow rule all still reach what they did.

#### The critical-path `rm` floor is read from the launch environment only

- Fixed: `CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS` and its three
  row-level siblings (`CLAUDE_CODE_DISABLE_SUBSTITUTION_RM_PROMPT`,
  `CLAUDE_CODE_DISABLE_INLINE_SHELL_RM_PROMPT`,
  `CLAUDE_CODE_DISABLE_MOUNTED_DRIVE_RM_PROMPT`) are no longer installed into
  this process from a settings `env` block. All four are documented as read
  from the launch environment only, and the settings reference lists each under
  "Variables Claude Code ignores in `env`" as ignored from every file. The gate
  itself was correct and read a poisoned store: `applySettingsEnvToProcess`
  writes every settings `env` pair into the same in-process override map
  `env.getenv` consults first, and the withheld set covered the store-location
  and mode-switch families but none of these four. A user settings file
  therefore switched the bypass-immune floor off and `rm -rf <working
  directory>` ran unprompted in `bypassPermissions` mode. Project and local
  scope were already shut, so the open arm was user settings -- one shared or
  synced file disarming every bypass session on the machine. The four keep
  their documented subprocess effect through the settings env block; only the
  in-process override is withheld.

#### `CLAUDE_CODE_DISABLE_CRON` is now read

- Added: `CLAUDE_CODE_DISABLE_CRON` -- "Set to 1 to disable session-scoped
  scheduled tasks. The `/loop` skill and `CronCreate` become unavailable and
  any already-scheduled tasks stop firing, including tasks that are already
  running mid-session." It previously had no reader anywhere in the tree. All
  three halves of that sentence now do: `CronCreate` leaves the advertised tool
  set and the dispatch gate, a scheduled task stops firing at the poll (so a
  durable entry loaded off disk, or one armed before the switch was set, stops
  too), and the `/loop` bundled skill stops being offered. The tool is removed
  rather than refused per call because the case it covers is a container or CI
  image that must not let a session arm a timer at all; naming it in `--tools`
  does not bring it back, since that escape hatch belongs to `--restricted`.
  `CronDelete` and `CronList` stay available and nothing is deleted, so an
  operator who flips the switch mid-flight can still clean up.

#### External process budgets

- MCP: a tool call now aborts on an idle window instead of waiting out
  `MCP_TOOL_TIMEOUT`'s ~28-hour default. The window is 30 minutes for a stdio
  server and 5 minutes for an HTTP/SSE/WebSocket/connector one, replaced by
  `CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT` in milliseconds (`0` disables the check,
  a value under 1000 is raised to one second, the window is capped at the
  effective `MCP_TOOL_TIMEOUT`, and a per-server `timeout` of at least 1000
  floors it). Any byte the server sends -- including a progress notification --
  resets the window, and the abort reaches the model as a `tool_result` with
  `is_error: true` naming the variable rather than hanging the run.
- Bash: `CLAUDE_CODE_SCRIPT_CAPS` is now enforced while
  `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` is set. Keys are substrings matched
  against the command text and values are integer per-session call limits, so
  `{"deploy.sh": 2}` lets a session run `deploy.sh` twice however it is spelled
  and refuses the third as an error result without spawning anything. A cap
  value that is not an integer counts as 0 rather than as no cap, so a typo
  cannot silently retire the control.
- `/env` and `--list-env` now list `CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT`,
  `CLAUDE_CODE_SCRIPT_CAPS` and `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`.

#### The launch-time instruction stack

- Fixed: the `managed-only` value of
  `pluginConfigs["cc-plugin-agents-md@builtin"].options.instructionFiles` is
  implemented. It used to parse as an unknown value, so the loader logged
  "keeping the default" and an organisation that had set the strictest of the
  four values still had the clone's own `CLAUDE.md` sent to the model. It now
  excludes the whole launch-time instruction stack -- project, local and user
  `CLAUDE.md`, every `AGENTS.md`, and the `.claude/rules/` files that load
  unconditionally -- while keeping the documented carve-outs: a subdirectory's
  `CLAUDE.md` still loads once Claude works on a file there, a `paths:`-scoped
  rule still loads when a target matches, and auto memory is untouched.
- Fixed: `AGENTS.local.md` is no longer read. The memory docs list it,
  `AGENTS.override.md` and anything under a `.agents/` directory under "Not
  read", but it sat in zcode's discovery table at precedence 95, so a
  repository with an `AGENTS.md` and no `CLAUDE.md` -- the arm the documented
  default reads -- shipped it in the first request. `CLAUDE.local.md` keeps
  loading and keeps deciding the either/or default; the asymmetry is the
  documented rule. A comptime guard now fails the build if any candidate table
  names one of the never-read spellings again, and `/memory` stops listing
  `AGENTS.local.md` as a memory file location.

#### Prompt expansion and compaction switches

- fix(env): `CLAUDE_CODE_DISABLE_ATTACHMENTS` is now read. An `@path` file
  mention is sent as plain text instead of being expanded into file content,
  and the model gets the mentioned paths with a note to read them with its file
  tools instead. The variable had no reader at all, so an operator who set it
  still had the mentioned file's bytes inlined into the first request body. It
  joins `CLAUDE_CODE_DISABLE_FILE_MENTIONS` in one predicate inside the
  expansion, so it covers a typed mention and the selection a connected IDE
  pushes alike, and neither can be set from a project or local settings `env`
  block.
- fix(compaction): `DISABLE_COMPACT` is now read, and disables ALL compaction
  as documented -- the automatic kind, `/compact`, a model-requested compaction
  and a rewind's summarize options. It overrides an explicitly true
  `autoCompactEnabled` and sits above the narrower `DISABLE_AUTO_COMPACT`.
  Previously the broadest of the three compaction switches was the only one
  with no effect: a session with `autoCompactEnabled: true` and a
  100,000-token `autoCompactWindow` compacted a 150,000-token turn anyway and
  fired `PreCompact(auto)` with it. The switch is read above the PreCompact
  hook, so no compaction event announces a compaction that does not run, and
  `/compact` now says the switch is in force instead of reporting a compaction
  boundary.
- fix(context): `CLAUDE_CODE_MAX_CONTEXT_TOKENS` now takes effect for a model
  id zcode recognises when `DISABLE_COMPACT` is also set, which is the
  documented condition for that arm. It was unreachable while zcode had no
  `DISABLE_COMPACT` switch.

#### What a sandboxed command may write

- fix(sandbox): a sandboxed Bash command may now write to the session's
  additional working directories -- every `--add-dir`, `/add-dir` and
  `permissions.additionalDirectories` entry -- which the documented write set
  has always listed beside the working directory and the per-user temp
  directory. The file tools already honoured that list, so a `Write` into an
  added directory succeeded while the byte-identical Bash redirect into it was
  refused.
- fix(sandbox): an added working directory is granted at the path the kernel
  resolves it to, so `--add-dir /tmp/scratch` on macOS is granted as
  `/private/tmp/scratch` instead of matching nothing. An entry that is empty,
  relative, trailing-separator or unresolvable is granted nothing rather than
  breaking the profile.
- fix(sandbox): the macOS Seatbelt and Linux bwrap backends now grant the same
  write set, and new tests assert that on every OS, execute nine Bash escape
  routes (`cp`, `>`, `>>`, `tee`, a heredoc `cat >`, `cd` out, a second
  `sh -c`, a planted symlink, a subshell) under the jail, and pin that an
  operator `sandbox.filesystem` `denyWrite` still covers a directory
  `--add-dir` opened and that `--sandbox read-only` grants nothing writable.
- docs(permissions): the permissions-and-sandbox guide gains "What a sandboxed
  command may write" -- the closed write list, the resolved-path rule, and the
  plain statement that with the sandbox off (the default) a Bash command is
  gated by the permission layer and nothing else.
- `src/core/sandbox.zig`: deleted the process-wide additional-directory seam
  (`installed_extra_dirs`, `installAdditionalDirectories`,
  `additionalDirectories`, `clearAdditionalDirectories`) and its test;
  `sandboxGrantPath` is now a pure path transform that trims trailing
  separators (keeping `/` intact) instead of refusing them, with the reasoning
  recorded in its doc comment.
- `src/tools/tool_dispatch.zig`: new `ToolExecutionRequest.extra_dirs`
  (borrowed, defaults empty = fail-closed), passed to the shell tool from
  `handleShell` (both foreground and `run_in_background` arms) and
  `handleMonitor`.
- `src/tools/shell.zig`: `extra_dirs` threaded through
  `runWithSnapshotEnvAndTools`, `buildBackgroundCommandStringWithSnapshot`,
  `buildExecutionPlan`, `buildMacosSeatbeltPlan` and `buildLinuxBwrapPlan`,
  replacing the two `sandbox_mod.additionalDirectories()` reads;
  `runWithSnapshotAndEnv`, `buildBackgroundCommandString` and the unit-test
  call sites pass `&.{}`.
- `src/agent_tools.zig`: the Bash request now carries
  `.extra_dirs = ctx.additional_directories`, the same field that feeds the
  in-process authorizer's `Bounds.extra_dirs`.
- `src/agent_runtime.zig`: removed the install in `buildToolExecContext`, the
  clear in `deinit`, and the clear/reinstall pair in
  `reloadAdditionalDirectories`, plus the now-unused `sandbox_mod` import.
- Tests: `tools/shell.zig` asserts three consecutive plan builds (A, none, B)
  each grant exactly their own directory on BOTH backends with neither of the
  other calls' directories present; `agent_runtime.zig` builds two real
  AgentRuntimes, walks the child's tool call and teardown in the order the
  spawned thread does, and asserts the parent's Bash jail still carries the
  parent's directory and not the child's; `core/sandbox.zig` asserts the
  trailing-slash entry is granted at the same resolved path as the clean
  spelling (and `{s}///` on the symlinked spelling, and `/`), and that
  authorizer and jail agree on the operator spelling.
- `docs/guides/permissions-and-sandbox.md`: trailing-separator equivalence, and
  the write set is the one the session that ran the command added.

#### A round of work stops re-sending a prompt the server could have reused

- Fixed: a round of work no longer re-sends a prompt the model server could
  have reused. Two things used to change the FRONT of every request mid-task --
  the read-only stall guard withdrew the Read tool for one round, and the
  empty-workspace reminder vanished from the system prompt as soon as the first
  file was written -- and each one made the server re-read the whole
  conversation from that point. On a long context task that cost 20 seconds a
  round, twice; the same task now spends 30 seconds waiting for first output
  where it spent 52.
- Fixed: on the round where repeated reading has stalled a task, WebFetch and
  WebSearch are no longer refused. That round's own instructions tell the model
  to use them to research, and the stall detector already counts them as
  progress, so refusing them contradicted both.
- `src/agent_runtime.zig`: new WIRE_EMPTY_WORKSPACE_TAG volatile wire slot
  carries the empty-workspace protocol; installed every round from the round
  loop (both branches of the packet build) with the live advisory or `""` once
  the workspace has source files, so no copy ever lands in the bytes that
  become wire message 0.
- `src/agent_runtime.zig`: removed
  `WorkingContextState.advertised_tool_schemas` and the advisory render out of
  `buildWorkingContext` -- that block's round-1 rendering is frozen into
  message 0, so a prohibition written there outlives its condition for the
  whole turn.
- `src/agent_runtime.zig`: the read-only stall guard is now a two-rung ladder.
  First guard round: prose + dispatch refusal, advertised tool block untouched
  (bench-r22's cache win). After a round actually spent on refused inspection
  calls: `RoundRestriction.action_tools_only_enforced`, which withholds the
  inspection schemas as the pre-lane guard did.
- `src/agent_runtime.zig`: `stall_guard_escalate_after_blocked_rounds = 1` and
  `stall_guard_give_up_blocked_rounds = 3` replace the bare `>= 2` give-up, so
  the escalated round is reached before the turn ends with the give-up advisory
  instead of an answer.
- `src/agent_tools.zig`: `RoundRestriction` gains
  `action_tools_only_enforced`; `rewritesAdvertisedToolBlock` returns true for
  it and for `tools_disabled`, false for the guard's first round.
  `filterNonInspectionSchemas` restored (web research still exempt) as the
  escalation's implementation.
- `src/agent_tools.zig`: `ToolVisibility`'s doc comment corrected -- the
  escalation IS a schema pass again, the guard's first round is not.
- `src/core/prompt_helpers.zig`: `emptyWorkspaceAdvisory`'s and
  `renderDynamicSystemPolicy`'s doc comments now describe the volatile slot
  (they claimed `appendRoundDirective` / "round-scoped directive", neither of
  which was true); one stale test name fixed.
- `src/providers/mock.zig`: new test-only seam recording the ADVERTISED tool
  block per request (`advertisedToolsForTest` / `advertisedToolCountForTest` /
  `advertisesToolForTest`), cleared by `resetWireRecordForTest`. `WireRecord`
  covered only the message array, so a per-round restriction that dropped a
  schema was invisible to every test in the tree.
- `src/core/hooks_runtime_wire_test.zig`: three new end-to-end tests through
  the mock provider (empty-workspace prohibition leaves the request once a file
  exists; the guard round advertises the same tool block; a guard round spent
  on refused Reads escalates instead of ending the turn), plus helpers
  `fileMentions`/`historyMentions`/`stallGuardWorkspace`, and the bench-r15 r2
  advisory count corrected from 2 to 1.
- `src/agent_runtime.zig` test: the lane's "[WORKING_CONTEXT] carries the
  empty-workspace protocol" test is replaced by one asserting the opposite --
  the block must NOT carry it -- while still pinning bench-r16's
  AskUserQuestion arm on the advisory itself.

#### Run termination and orphaned processes

- fix(agent): the no-progress stall guard now reports the repeat in the round's
  tool results and in a round directive, and spends one more round, before it
  abandons a turn -- so a run that had already finished its work is no longer
  reported as `error_during_execution`.
- fix(agent): a stall-break message says what the turn already applied and that
  zcode had tried to break the stall, instead of only blaming the model.
- fix(bash): a `run_in_background` command and its whole process group are
  stopped when the session ends -- on normal exit, error exit,
  SIGINT/SIGTERM/SIGHUP/SIGQUIT, and at the documented background time limit of
  a `--print` run -- instead of being left running with no handle on it.
- fix(hooks): an async hook runs in its own process group and is swept, with
  everything it forked, when the session ends.
- fix(cli): `--max-budget-usd` now stops the run when the estimated spend
  reaches the cap, instead of only relabelling the result of a run that had
  already finished.
- `src/core/detached_commands.zig`: a group send now requires the pid to still
  lead a process group of its own (`getpgid(pid) == pid`, new `leadsOwnGroup` /
  `mayBeSignalled`); the bare-pid fallback is removed so a pid zcode cannot
  prove it owns is not signalled at all. `signalCommandGroup` returns whether
  it actually sent.
- `src/core/detached_commands.zig`: new `pruneDead()` called at the top of both
  `stopAdopted` and `killAdoptedGroups`, so neither sweep aims at a pid whose
  command exited; a refused slot is dropped instead of counted and polled
  through the grace period.
- `src/core/detached_commands.zig`: test seams `trackedSlotCount()` (occupied
  slots, no pruning) and `signalSendCountForTest()` /
  `resetSignalSendCountForTest()`, so "never aimed at it" is assertable rather
  than inferred from a surviving bystander.
- `src/tools/task.zig`: `detached_commands.forget` now has production callers
  -- `taskStop` once the process tree is down, and `refreshTaskRuntimeState` /
  `markTaskVanished` when the exit code appears or the pid is found gone -- so
  a slot is released when the command ends rather than as a side effect of
  `pending()`.
- `src/core/stdio_servers.zig` (new): a signal-safe pid mirror for long-lived
  stdio children (MCP stdio servers, LSP servers) -- fixed table of atomics,
  read with only atomic loads, `getpgid` and `kill`; `track` / `forget` /
  `killTrackedGroups` / `trackedCount`.
- `src/mcp/client.zig`: `spawnStdioSession` spawns with `.pgid = 0` and
  registers in `stdio_servers`; `terminateChild` releases the slot and TERMs
  the server's process group before reaping the direct child, so an
  `npx`/`uvx`/`docker` wrapper's child dies with it.
- `src/core/lsp/server_instance.zig`: same treatment -- `.pgid = 0` on spawn,
  `stdio_servers.track` after it, and `killChild` forgets the slot and takes
  the group.
- `src/main.zig`: `restoreTermAndExit` and `sweepBackgroundWorkAtExit` both
  call `stdio_servers.killTrackedGroups()`; the stale comment claiming MCP/LSP
  stdio servers are unreachable from a signal handler is replaced by what now
  happens and why.
- fix(bash): a `run_in_background` command is put in a process group of its own
  on every platform, which is what all three sweeps above are built on.
  `set -m` was the whole mechanism and it is conditional: POSIX only requires a
  job-control shell to group a background job, and a shell takes job control
  when it can take a controlling terminal — so dash, which is `/bin/sh` on
  Debian and Ubuntu, did nothing for it in a `--print` run or a CI job, while
  bash on macOS grouped the job anyway. The wrapper therefore stayed in the
  launcher's group on Linux, `leadsOwnGroup` could not prove zcode owned the
  pid and correctly refused to signal, and the sweep was a silent no-op: the
  run reported stopping the command at the background time limit and left the
  whole tree running under pid 1. `spawnDetachedScript` now reaches the wrapper
  through `setsid`, which groups it with no terminal and, because it is reached
  by `exec`, without changing the pid `$!` reported; `set -m` stays as the
  fallback where there is no `setsid`, and the two are exclusive because GNU
  `setsid` fails with EPERM on a process that already leads a group. Caught by
  the lane's own new `cli_smoke.sh` probes on ubuntu-latest, where the runner
  also reported terminating the orphaned `sh` and `sleep` processes itself.
- Fixed: a `run_in_background` command's pid is not reported until its process
  group has settled. `setsid` establishes the group in the CHILD, partway down
  the `nohup` -> `setsid` -> wrapper exec chain, so the pid is known first and
  `getpgid(pid) == pid` becomes true microseconds later -- a window `set -m`
  did not have, because a shell groups a background job on both sides of the
  fork before the exec. Since every sweep fails CLOSED on that predicate, a pid
  registered inside the window is a command no sweep would ever signal: the
  same orphan by a different route. `spawnDetachedScript` now waits for the
  kernel to agree, through the new `detached_commands.awaitGroupLeadership`;
  the wait is bounded, one poll in the normal case, and a command that outlasts
  it is still reported and still runs.
- Tests: `tools/background_lifetime_test.zig` asserts the invariant directly --
  a real `run_in_background` command satisfies `leadsOwnGroup` and
  `mayBeSignalled`, and its group holds the grandchild -- rather than inferring
  it from a sweep that happened to work. The three sweep tests passed
  throughout on macOS, which is what hid the hole.
- `scripts/ci/cli_smoke.sh`: the "no task-runs script survives" probe reads its
  `pgrep` pattern from a file instead of carrying it in its own command line.
  `pgrep -f` matches any process whose full command line contains the pattern
  and excludes only itself, not its ancestors, so the inlined spelling made GNU
  pgrep match the `bash -c` and `timeout` wrappers the probe runs under and
  report a survivor on a clean run for ever. BSD pgrep does not match the
  invoking shell, so it passed on macOS. Only the source of the pattern
  changed: a real survivor still matches, checked both ways.
- Tests: `core/detached_commands.zig`'s `spawnGroupForTest` fixture uses
  production's group mechanism rather than keeping a `set -m` stand-in of its
  own. It produced a non-leader under dash in CI, so the two tests built on it
  failed on Linux for a reason unrelated to what they assert. It probes
  `setsid` by absolute path first, because production runs its launcher as a
  login shell with a profile's PATH while this fixture gets whatever
  environment a test child is handed, and a `command -v` lookup that comes back
  empty silently selects the branch that does not work. The new
  `startGroupForTest` asserts the group-leader property at the fixture and
  prints the pid, the kernel's `getpgid` answer and which branch launched it, so
  a fixture that regresses fails as itself instead of as five unrelated
  assertions.

#### Benchmark and release

- Benchmark: `bench/baseline.json` gains
  `permissions/bash-deny-rule-removes-the-monitor-tool`,
  `permissions/bash-rm-deny-rule-refuses-a-monitor-command`,
  `permissions/even-more-dangerously-skip-permissions-is-ignored-from-a-settings-env-block`
  and `tools/cron-disabled-env-removes-the-croncreate-tool`.
- `build.zig.zon`: `.version` 0.12.100 -> 0.12.101 (per CLAUDE.md, matching how
  the other fix-up lanes on `improve/parity-bench` bump).

### Parity benchmark, round 21 (0.12.100)

Round 21 of the parity loop, six lanes. The scripted suite is 691 ids --
reference `claude` 2.1.333 passes every one -- and the round closes all 9 open
failures, taking the score to **691/691 = 100%**. The ratchet went from 684 to
691 ids and nothing was removed. The interactive tier
(`bench/tui/`) holds at 66/66 (61/61 scored). Every item below is a zcode
behaviour change unless its bullet names a benchmark, CI or documentation
file.

Three of the nine were security-relevant. A file-pattern permission rule
anchored nowhere: a single leading slash was read as a filesystem-absolute
path, every anchored branch missed, and the match came instead from an
unanchored glob over the serialized tool arguments -- so a rule's effective
anchor was "anywhere that substring appears". `@path` prompt expansion was the
one file-reading path in the tree with no gate in front of it, so a
`Read(path)` deny rule enforced in the tool layer never saw the one file read
that makes no tool call, and the denied bytes went out in the first request
body. And the OS shell sandbox was on in every session while the docs say it
is off until something asks for it, which both contradicted the documented
default and made `ps aux` -- a command the permission docs promise runs without
a prompt -- fail with exit 126 against set-uid `/bin/ps`.

Three new scenarios were added by the round's own lanes:
`skills-commands-agents/sdk-disable-builtin-agents-env-refuses-an-agent-call-that-names-no-subagent-type`,
`skills-commands-agents/disable-explore-plan-agents-env-leaves-an-agent-call-with-no-subagent-type-alone`
(the negative half, so resolving the default subagent type does not widen the
narrow switch) and `hooks/pretooluse-defer-decision-outranks-a-deny-rule`
(pinning that a deny rule leaves an honoured deferral alone). The reference
passes all three.

#### A file-pattern permission rule anchors where the docs say it anchors

- Fixed: a single leading slash in a `Read`/`Edit` permission rule now anchors
  where the docs say it anchors instead of being read as a filesystem-absolute
  path -- user settings, managed policy and a `--settings` file resolve it at
  that file's own directory, project and local settings at the primary working
  directory, and a CLI flag, session rule or `rules.tsv` row at the current
  directory. `//` remains the filesystem-root anchor and `~/` the home-relative
  one.
- Fixed: an anchored file-pattern rule's answer is now final. The unanchored
  glob over the serialized tool arguments no longer re-admits a path the anchor
  ruled out, so `deny: ["Read(/secrets/**)"]` in user settings stops blocking a
  project's own `secrets/` directory, and a `dir/**` rule stops matching every
  path that merely spells the directory.
- Fixed: a bare-filename rule follows gitignore semantics only at or under the
  current directory, so `Read(.env)` covers `work/sub/.env` and leaves a `.env`
  in a parent directory or another project alone.
- Added: a bare `Read`, `Grep`, `Glob` or `NotebookRead` allow rule in a
  settings file now carries the documented outside-the-working-directories
  grant that the write-side tools already had, and the new
  `permissions.blockReadsOutsideWorkingDirectories` key takes that grant back
  in every permission mode.
- Fixed: a network path -- a UNC path such as `\\server\share\file`, or a `/net`
  automount path -- is never pre-approved by an allow rule, including a bare
  `Read`.
- Security: a bare `Read`/`Grep`/`Glob`/`NotebookRead` allow rule no longer
  carries the outside-the-working-directories grant onto a protected path. The
  bypass-immune path-safety floor is write-only at every level, so workspace
  containment was the only gate between an auto-approved read and
  `~/.ssh/id_rsa` or `~/.aws/credentials`; the grant now stops there and
  containment refuses the call. Ordinary files outside the workspace are still
  pre-approved, and a read inside the working directories is unaffected.
- Fixed: a `/path` rule in a `--settings` file passed by a *relative* path now
  anchors at that file's directory. `sourcePath(.flag)` returned the operator's
  value verbatim, so the anchor came back relative and the matcher fell back to
  reading the pattern as a filesystem path -- `deny: ["Read(/vault/**)"]` in
  `cfg/policy.json` left `<cwd>/cfg/vault/` readable and denied an unrelated
  `/vault/` instead.
- Docs: `docs/guides/permissions-and-sandbox.md` records where a file pattern
  anchors, that the always-refused list also bounds the read-side grant, and
  that it bounds only the grant -- not an ordinary read inside the working
  directories.

#### `@path` mentions are gated by the kill switch and by `Read` deny rules

- Fixed: `CLAUDE_CODE_DISABLE_FILE_MENTIONS` is now honoured. Set to `1`, an
  `@path` mention in a prompt is no longer expanded: no mentioned file is
  opened, and the model gets the mentioned paths with a note to read them using
  its file tools instead. The variable had no reader at all before, so the kill
  switch was silently ignored.
- Security: `Read(path)` deny rules now apply to `@path` file mentions in a
  prompt and to the selection a connected IDE pushes. The mention is the one
  file read with no tool call behind it -- it is inlined before the first model
  request -- so a deny rule enforced only in the tool layer leaked the denied
  file's bytes in the very first request body, with no refusal anyone could
  see. The rule is consulted on the resolved absolute path before the file is
  opened, it fails closed on a path whose deny status cannot be settled, and a
  dropped mention leaves the literal `@token` in the prompt rather than failing
  the turn.
- Fixed: a relative session cwd no longer turns `@path` expansion off.
  `readMentionDenied` refused every non-absolute path whenever it held a store,
  and the production call site always passes one, so `--cwd <relative>` dropped
  every `@path` mention with no rule in the process.
- Fixed: `resolveWorkingDirectory` now absolutizes a relative `--cwd` against
  the process cwd, so the permission store's `resolveLexical`,
  `at_file_refs.resolveInsideWorkspace` and `$CLAUDE_PROJECT_DIR` all get the
  absolute path they already assumed.
- `readMentionDenied`'s unsettleable arm gates on
  `Store.anyFileRuleCouldMatch(cwd, .read)`, keeping fail-closed where a
  Read-family deny/ask rule exists while leaving an empty rule set alone.
- Added: `CLAUDE_CODE_DISABLE_FILE_MENTIONS` to the `zcode env` registry.

#### The built-in subagent lockdowns, and `isolation: worktree` frontmatter

- `CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS` now disables the built-in `Explore`
  and `Plan` subagents: an Agent call for either type is refused before the
  nested loop starts, so it comes back to the model as a tool error on the next
  request instead of quietly spending a delegated turn. A custom subagent of
  your own that shadows one of those names is your definition, not the built-in
  one, and still runs.
- `CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS` now disables every built-in
  subagent type in a non-interactive run -- the wider sibling of
  `CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS`, for an SDK host whose only
  subagents are the ones it shipped. The two are separate switches: neither is a
  synonym for the other, and an interactive session is untouched by this one.
  Both are now listed by `zcode env`.
- A custom subagent's `isolation: worktree` frontmatter is now read. The spawn
  path falls back to it when the Agent call named no isolation of its own (the
  call still outranks the file), so a subagent that declares the field works
  inside its own worktree instead of inheriting the parent checkout and writing
  into it.
- Subagent worktree creation now goes through the same code as `--worktree` and
  `EnterWorktree`, so a `WorktreeCreate` hook *replaces* the default
  `git worktree add` for a subagent too, as documented, rather than being fired
  afterwards as an observer whose output was thrown away. The hook's path is now
  what the subagent runs in, its failures fail the spawn, and a subagent can be
  isolated in a repository with no commit -- or in no repository at all --
  which the hook exists to make possible.
- `src/agent_runtime.zig`: new `effectiveAgentType(config)` resolves the
  subagent type a spawn actually gets (trimmed `config.agent`, else
  `agents.DEFAULT_TYPE_NAME`); the built-in lockdown gate moved out of the
  `if (config.agent)` block and now reads it, so an Agent call with no
  `subagent_type` is refused under `CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS`
  before any child runtime exists. The deny rule and the `fork` intercept still
  read the explicit name.
- `src/core/agents.zig`: added `pub const DEFAULT_TYPE_NAME = "general-purpose"`
  and used it for the builtin template's name and for the SubagentStart
  payload's default `agent_type`, so the gate and the payload cannot disagree.
- `src/cli/worktree_launch.zig`: `CreateRequest.detach` (default false) and a
  pure `worktreeAddArgv` that picks `add --detach <path>`,
  `add <path> <branch>` or `add -b <branch> <path>`; branch validation made
  optional-aware. The subagent `isolation: worktree` arm passes
  `.detach = true`, restoring the no-ref worktree the per-call teardown
  (`git worktree remove --force`) actually cleans up.

#### A `PreToolUse` hook's `permissionDecision: "defer"`

- Hooks: a `PreToolUse` hook's `permissionDecision: "defer"` is now
  implemented. `core/hook_io.zig` mapped only allow/deny/ask, so `defer` read as
  `.none` -- "this hook decided nothing" -- and the call fell through to the
  normal approval flow: without a rule it was refused for lack of approval and
  the run took a second turn ending `end_turn`, and with a matching
  `Bash(mkdir:*)` allow rule the rule authorised it and the command ran. The
  decision now has its own value in `hook_io.PermissionDecision`,
  `hooks.HookPermission` and `agent_tools.PreToolHookAction`.
- Hooks: the `defer` arm in `agent_tools.executeToolCall` returns above every
  gate below it that can authorise a call -- the mode veto, the segmented-Bash
  evaluator, the rule engine, the acceptEdits and session-grant shortcuts -- so
  the documented precedence `deny > defer > ask > allow` holds against an allow
  rule and the command never runs. `preToolHookAction` keeps `deny` ahead of
  `defer`.
- Headless: a deferred call ends the turn with the new
  `TerminalReason.tool_deferred`, which reports `subtype: "success"`,
  `is_error: false`, exit 0 and `stop_reason: "tool_deferred"` -- the one
  non-`completed` reason that is not a failure. No further model request is
  made: the turn fires no Stop hook and takes no background follow-up turn.
- Headless: the SDK `result` envelope gained `deferred_tool_use`, carrying the
  pending call's `id`, `name` and `input` beside `stop_reason`, populated by all
  three result builders (`sdk/headless.runTurn`, the `stream-json` session, and
  `session_mgmt`'s two headless builders). A deferred call is kept out of
  `permission_denials` -- it was not refused, and a host that resumed a call
  from the denial array would resume one its own hook had just been told was
  refused.
- Hooks: `defer` is honoured only in the shape the docs scope it to -- a run
  with no approver to ask, one `tool_use` block in the round (the new
  `ToolExecContext.round_tool_calls`), and a model-minted `tool_use` id a host
  can resume. Outside it the decision becomes `ask`, never "nothing": an
  interactive session asks the human, an unattended run refuses, and a hook
  that withheld approval can never turn into a silent approval by an allow
  rule. The id check matters concretely -- zcode's bare-shell direct dispatch
  sends a prompt beginning with `make` straight to `Bash` before the first
  model request, and that synthesized call was being deferred in place of the
  model's real one.
- Hooks: a `defer` decision's `permissionDecisionReason` is no longer shown to
  the model or the user -- for `allow` and `defer` it is "written to the debug
  log only" -- and for `PreSkillShellCommand` a `defer` now blocks the command
  the same way `deny` does (`core/command_shell_refs.zig`) instead of running
  it.
- `src/agent_tools.zig`: added `ToolExecContext.is_root_turn` (defaults
  false = fail-closed) and made it the fourth condition in
  `deferDecisionHonoured`, so only the root runtime's turn can honour a
  `PreToolUse` `defer`; a child runtime's is downgraded to `.ask`.
  `src/agent_runtime.zig`'s `buildToolExecContext` sets
  `.is_root_turn = self.depth == 0` (the single production site that builds the
  gate context; every child spawn uses `child.depth = self.depth + 1`).
- `src/agent_tools.zig`: the `.deferred` arm is unchanged in behaviour; its
  comment, `modeVetoesCall`'s exhaustive-list comment and the switch's
  four-decision summary now record *why* the arm is exempt from the rule engine
  and the mode veto, with the three reference observations that establish it.

#### `Read` stops at the 2,000-line page it advertises

- Read: a whole-file read now stops at the 2,000-line page its own tool
  description advertises, instead of numbering the entire file up to the 256 KB
  byte cap or the 25,000-token budget. The cut is announced in the result: a
  PARTIAL-view footer names the file's real line count, the lines that were not
  delivered, the offset to page from, and `allow_large`.
- Read: `offset`/`limit` windows are unaffected by the new line page,
  `allow_large: true` lifts it along with the byte and token budgets, and a
  line-truncated read is no longer credited as a complete delivery -- so the
  unchanged-file stub cannot stand in for lines the model never saw. The
  read-before-edit refusal's file snapshot shares the same page.
- Read: `ZCODE_FILE_READ_MAX_LINES` sets the whole-file line page (default
  2000); junk and zero fall back to the default rather than disabling it.
- `src/tools/file.zig` `readRangeInner`: a read that names no `limit` is held to
  `line_cap` whether or not it names an `offset` -- the windowed branch computes
  `page_end = start_line +| line_cap -| 1`, slices with
  `if (limit == 0) line_cap else limit`, and emits a PARTIAL footer naming the
  file's real line count, the window delivered, the lines *not* delivered, the
  next page and `allow_large`. A window that names its own `limit` is
  unchanged.
- `src/tools/file.zig`: a byte-truncated no-limit window gets its own combined
  footer naming both the line page and the bytes fetched; the token-budget
  footer still governs alone when it is the cut that happened
  (`bounded.token_truncated or !window_truncated` short-circuits), so there is
  never a second footer naming a different offset.
- `src/tools/file.zig`: every message that points at a next page names a
  *bounded* one. Both whole-file PARTIAL footers and the new window footer print
  `offset=N, limit=M (1-indexed start line, max lines)` instead of a bare
  `offset=N`, and the over-256-KB whole-file refusal stops hardcoding
  `limit=2000` and names the page actually in force. New `next_page_limit` at
  the top of `readRangeInner` -- `line_cap` is `maxInt` for a call that passed
  `allow_large`, so the advice names the page the *next* ordinary Read gets
  (`readLineCap()`) rather than `limit=18446744073709551615`. `total_lines` is
  hoisted out of the two branches that each computed it, so one count serves the
  page, the offset-past-EOF notice and the footers.
- `src/tools/tool_descriptions.zig` `FILE_READ`: "By default, reads up to 2000
  lines from the beginning" (readable as only-from-the-beginning) becomes "Reads
  up to 2000 lines per call -- from the beginning, or from `offset`", still one
  line, and it now names `allow_large`, which the description never did.
  `src/core/env_registry.zig`: `ZCODE_FILE_READ_MAX_LINES`'s description no
  longer claims a windowed read is not bound by it -- it now names the window
  that declares its own limit, and `allow_large`, as the exemptions.
- bench/live: the runner now records zcode's own outbound prompt tokens per
  request and the size of its own tool results, split by tool name, so a
  real-model wall-time gap can be split between extra round trips and
  per-request volume. Counts only, and for the zcode leg alone -- the
  reference's request bodies are never weighed.

#### The OS shell sandbox is opt-in, as the docs describe

- Fixed: the OS shell sandbox is now opt-in, matching the documented default
  ("The sandbox is off by default"). `"sandbox": {"enabled": true}` in a
  settings.json turns it on, and so does naming zcode's own profile yourself
  (`--sandbox <profile>`, or `sandbox = "..."` in a config file). Inheriting the
  built-in `workspace-write` default leaves Bash children unwrapped.
- Fixed: `ps aux` and `ps -ef` run again. `/bin/ps` is set-uid root on macOS and
  Seatbelt refuses to exec a set-uid binary categorically, so the always-on
  sandbox made a command the permission docs promise runs without a prompt fail
  with `Operation not permitted` and exit 126 -- reported to the model as the
  command's own failure.
- Fixed: the `[shell_result]` contract reports
  `"sandbox_status":"not_enabled"` for a command that ran with the sandbox off,
  instead of claiming `"enforced"`.
- Sandbox: the credential floor no longer depends on the wrapper. zcode's own
  provider keys, everything under `ZCODE_`, the dynamic-loader overrides and the
  named third-party tokens are withheld from every Bash child under a profile
  that asks for isolation, sandboxed or not. `none` / `danger-full-access` and a
  named `excludedCommands` entry keep inheriting, unchanged.
- Sandbox: a host with no `sandbox-exec`/`bwrap` no longer refuses Bash when
  nothing asked for isolation; the fail-closed refusal still fires for a session
  that did ask.
- Sandbox: the `dangerouslyDisableSandbox` notes no longer tell the model a
  command "ran under the '<profile>' sandbox profile" when the sandbox was off.
  The refusal itself is unchanged.
- Security: `src/core/sandbox_settings.zig` routes a repo-supplied
  `sandbox.enabled: false` through `scopeMayGrant`, so an untrusted
  `.claude/settings.json` can no longer remove the OS sandbox an operator opted
  into; `true` stays ungated as the restrictive direction. The parse-site
  comment, the `Policy.enabled` doc, the `scopeMayGrant` doc and the module
  header's grant/restrict list are updated to the new direction of the key.
- Doctor: `/doctor` and `zcode doctor enterprise` report whether this session's
  OS sandbox is actually running, rather than whether a backend exists for a
  sandbox nothing is going to start. `/doctor`'s shell-sandbox row is a WARN
  with an opt-in action when the sandbox is off, instead of a PASS row that
  counted towards the pass summary.
- `src/tools/tool_descriptions.zig`: the Bash background bullet no longer claims
  `ps`/`kill -0` on a background pid are "refused by the shell sandbox"; it
  gives the wrapper-shell/output-file reason that holds with the sandbox off and
  names the sandbox as a case. `src/core/prompt_engine.zig`'s always-sent
  liveness rule gives the same sandbox-independent reason instead of "which the
  shell sandbox refuses", and `src/tools/tool_dispatch.zig`'s background start
  envelope says the pid is the wrapper shell kept for stopping the command.
- Docs: `THREAT_MODEL.md`, `docs/security/SANDBOXING.md`, the
  permissions-and-sandbox guide (new "Turning the OS sandbox on" section, with
  `enabled` listed on both the grant and restrict sides and the trust gate
  spelled out), troubleshooting and the README now state the opt-in default,
  what still holds either way, and the residual risk.

### Parity benchmark, round 20 (0.12.99)

Round 20 of the parity loop, six lanes. The scripted suite is 664 ids --
reference `claude` 2.1.333 passes every one -- and the round closes 13 of the
14 open failures, taking the score to 663/664. The interactive tier
(`bench/tui/`) holds at 66/66 (61/61 scored). Every item below is a zcode
behaviour change unless its bullet names a benchmark, CI or documentation
file.

The one still open is `permissions/ps-with-an-e-option-is-not-a-read-only-command`,
and only its *permission* half was the gap: `ps auxe` and `ps aux -e` now ask
for approval where they used to pass vacuously, and `ps aux` / `ps -ef` now
reach the shell unprompted. They reach a shell that cannot run them. On macOS
`/bin/ps` is set-uid root and seatbelt refuses `process-exec` of a set-uid
binary categorically (`deny(1) forbidden-exec-sugid`), so the call comes back
`exit_code=126`. The only SBPL rule that lifts it runs the child with no
sandbox at all, which is not a trade worth making for `ps`. The divergence
underneath is separate and still open: the sandboxing docs say the sandbox is
off until `/sandbox` or `sandbox.enabled` turns it on, while
`src/core/config.zig` defaults `cfg.sandbox` to `workspace-write`, so every
Bash call is sandboxed with no setting asking for it -- and zcode has no
equivalent of the documented unsandboxed retry. Both candidate fixes loosen a
security boundary, so neither was taken here. `/bin/ps` is not set-uid on
Linux, so this id may well pass on the Ubuntu runners.

#### A remote MCP server never receives a credential variable

- Security: a remote MCP server's `url` and `headers` no longer expand
  credential environment variables. A project `.mcp.json`, a `--mcp-config`
  file or a plugin can name any host, so a reference such as
  `${ANTHROPIC_API_KEY}` in a header now reads as empty rather than handing
  that host the session's own credential, and a `:-default` fallback on a
  covered name is ignored.
- Covered names are exactly the two documented categories and no wider: this
  tool's own credentials (read off the `sensitive` entries of the env-var
  registry, so a new one is covered without a second edit) and the cloud
  providers' credentials (`AWS_*`, `GOOGLE_*`, `GCLOUD_ACCESS_TOKEN`,
  `AZURE_CLIENT_SECRET`, `CLAUDE_CODE_OAUTH_TOKEN`,
  `ANTHROPIC_FOUNDRY_API_KEY`). A credential-shaped name inside a namespace
  zcode or a major cloud owns is covered even if nobody listed it, so the guard
  fails closed.
- A name outside that set, such as `API_KEY`, a project's own `*_TOKEN`, a
  developer's `GITHUB_TOKEN`/`NPM_TOKEN`/`DATABASE_URL` or a proxy URL, still
  expands -- those are how a legitimate remote MCP server authenticates, and
  the docs' own canonical remote setup is an `Authorization: Bearer
  ${GITHUB_TOKEN}` header. A provider base URL still expands too, so `"url":
  "${ANTHROPIC_BASE_URL}/mcp"` keeps working, and a local (stdio/sdk) server's
  `command`, `args` and `env` are unaffected and expand every name as written.
- A remote server that references a covered variable now raises one
  warning-severity validation error per masked name ("credential variable
  '<NAME>' is never expanded toward a remote server, so it read as empty in
  server '<SERVER>'"), so the resulting 401 from the credential-less request is
  not mistaken for a broken server. It names the variable, never its value, and
  is not a missing-variable warning -- a covered name reads as empty whether or
  not it is set.
- `src/core/mcp_env_expand.zig`: trimmed `covered_credential_names` from ~40
  rows to the two documented categories (`CLAUDE_CODE_OAUTH_TOKEN`,
  `ANTHROPIC_FOUNDRY_API_KEY`, `AWS_*`, `GOOGLE_*`, `GCLOUD_ACCESS_TOKEN`,
  `AZURE_CLIENT_SECRET`); dropped the forge, registry, datastore, service and
  proxy rows and the fabricated doc quote that justified them, with a comment
  saying which names must not be re-added and why.
- `src/core/mcp_env_expand.zig`: `Resolver.resolve` now returns a three-way
  `Resolution` (`.value` / `.masked` / `.unset`) instead of an empty string, so
  masking is a distinct case rather than a fake set-but-empty value; the
  `:-default` is still skipped on a masked name.
- `src/core/mcp_env_expand.zig`: removed the `log.debug` line that only fired
  when the masked variable was set; `ExpandResult` gained `masked`, and
  `expandServerConfig` now returns a `ServerExpansion { missing, masked }` with
  a `deinit`; `appendMissingDedup` renamed `appendNameDedup` and a `freeNames`
  helper replaces the repeated free-slice-of-slices blocks; dropped the
  now-unused scoped log.
- `src/core/mcp_config.zig`: `expandAccumServers` raises one warning-severity
  `ValidationError` per masked reference ("credential variable '<NAME>' is
  never expanded toward a remote server, so it read as empty in server
  '<SERVER>'"), with no `skip` so it stays out of `mcp_server_errors`;
  `parseMcpJson`'s doc comment states the set's limit and the new warning.
- `src/core/mcp_env_expand.zig` / `src/core/mcp_config.zig`: five new
  regression tests; updated the lane's own now-wrong assertions
  (`HTTPS_PROXY`/`NPM_TOKEN`/`DATABASE_URL` are no longer covered; the existing
  exfiltration test's masked header switched from `NPM_TOKEN` to
  `AWS_SESSION_TOKEN` and now also asserts `masked.len`).

#### Skill and plugin discovery, and which name wins

- skills: a personal skill (`~/.claude/skills`) now outranks a project skill of
  the same name, matching "Enterprise over personal, and personal over
  project". Custom commands keep their own opposite, project-first ordering.
- skills: one `SKILL.md` reachable through both the user and the workspace root
  (a session started in the home directory) stays workspace-scoped, so its
  body's shell refs and `hooks:` block still pass the workspace trust gate.
- skills: `/name` runs a skill in preference to a `.claude/commands/<name>.md`
  of the same name; a skill hidden by `skillOverrides` reports that rather than
  letting the command file run in its place.
- skills: a nested `.claude/skills` directory below the session root is listed
  to the model only after Claude reads or edits a file in that subdirectory.
  `zcode skills list` / `skills show` and the `/` menu still show every nested
  skill.
- skills: a skill whose directory name holds a character Claude Code refuses --
  a control, zero-width, bidi, private-use or noncharacter codepoint, a blank
  other than one plain space between words, or `<` / `>` -- no longer loads; a
  refused frontmatter `name` falls back to the directory name, and a plugin's
  own `skills/` folder is hyphenated instead of dropped.
- skills: `${CLAUDE_EFFORT}` expands to the session's effort level in a skill
  body and in its `allowed-tools` rules; a session that named no level reports
  the model's default.
- plugins: `--plugin-dir` pointed at a folder of plugins loads each immediate
  subfolder that has a `.claude-plugin/plugin.json` manifest, skipping
  dot-prefixed and manifest-less subfolders without an error.
- `src/core/slash_expansion.zig`: `resolve()` split into three precedence steps
  -- authored skill, custom command, bundled skill -- with a new private
  `SkillOrigin`/`skillOrigin` probe that classifies the name before any
  rendering, so a bundled skill losing the name has no side effects.
- `src/core/slash_expansion.zig`: module header and `resolve()` doc comment
  restate the real order; two new regression tests (command file beats bundled
  skill; a bundled skill is still reachable when no command file claims its
  name).
- `src/core/skills.zig`: new private `NestedRootGate {touched, activated}`
  replaces the bare touched-files gate on
  `discoverScatteredWorkspaceSkills`/`walkForScatteredSkills`; `isEmpty()`
  skips the walk only when neither half has anything.
- `src/core/skills.zig`: new `nestedRootMarker`, `isNestedRootMarker`,
  `nestedRootActivated` and `nestedRootHolderDir` helpers;
  `computeActivatedConditionalSkills` now also records and carries a `"<dir>:"`
  marker per nested root, deduped case-sensitively because it is a path.
- `src/core/skills.zig`: `listWithTouched`/`listInner` take `activated`;
  `renderModelListing` forwards the activation set it already receives;
  `list()` passes empty for both.
- `src/core/skills.zig`: the existing nested-root gate test gained four sticky
  assertions -- marker recorded on the triggering touch, root still listed
  after eviction, still gated out without the sticky set, marker carried across
  a round with no touch under it.
- `src/core/types.zig`: `SessionSnapshot.activated_conditional_skills`
  documents its two entry kinds and the trailing-colon convention.
- `src/agent_runtime.zig`: `updateActivatedConditionalSkills`' doc comment
  covers nested-root markers and why it runs before `prompt_engine.build`.
- `src/repl_commands.zig`: `resolveCustomOrSkill`'s doc comment no longer
  claims commands-first resolution.

#### The read-only Bash set, and inert path rules

- permissions: `ps` joins the built-in read-only Bash command set with the
  documented `e`-option carve-out -- `ps aux` and `ps -ef` run without a
  prompt, while a BSD-style cluster carrying `e` (`ps auxe`) or a dashed `-e`
  beside one (`ps aux -e`) still asks.
- permissions: a `cd` whose target resolves to the current working directory no
  longer arms the cd+git bare-repository guard, so `cd . && git status --short`
  runs; every cd that changes directory, and every target this analysis cannot
  read as staying put, still prompts.
- permissions: a plain input redirect (`cat < seed.txt`) stays inside the
  read-only tier and is decided by the `Read` allow and deny rules, as the
  Redirections docs describe. A glob target, a `~`, an absolute path and a
  target after a `cd` in the same command still need approval.
- permissions: a path-scoped `Write(...)`, `NotebookEdit(...)`,
  `MultiEdit(...)`, `Glob(...)` or `Grep(...)` rule now matches nothing, as the
  documentation warns -- write `Edit(path)` or `Read(path)` in its place. The
  bare tool name, `Tool(*)` and `Tool(param:value)` keep their own meanings.
- tools: the empty-workspace dispatch guard no longer refuses an exploration
  call that names a path that exists, so a Grep or Read of the one directory
  the model was asked about is not answered with "write a source file instead".
- `src/core/permission_rules.zig`: gate the documented inert path-rule
  carve-out on content that actually reads as a path (new `contentIsPath`, a
  path-separator test shared in spirit with `filePathIfPatternCovers` and
  `pathPatternMatches`), so `Write(*API_KEY*)`, `MultiEdit(*secret*)`,
  `Grep(TODO*)`, `Glob(*.pem)` and `Write(**)` keep matching while
  `Write(docs/**)` / `Grep(./docs/**)` stay inert.
- `src/core/permission_rules.zig`: new deduped stderr warning
  (`warnInertPathRule` / `writeInertPathRuleWarning` /
  `inertPathRuleReplacement`) emitted from `addRuleFlagged`, the one funnel
  every rule source passes through, naming the `Edit(...)`/`Read(...)` spelling
  to use instead.
- `src/core/bash_read_only.zig`: `acceptPsArg` treats `E` as the environment
  option in both syntaxes -- `indexOfAny("eE")` for a dashless BSD cluster, and
  a dashed word carrying `E` refuses immediately, since `-E` has no benign
  second meaning the way `-e` does.
- `src/core/bash_read_only.zig`: doc comment records the macOS `-e` is "Same as
  -E" aliasing as a knowingly accepted parity gap for the documented-promptless
  `ps -ef`, rather than leaving the omission to read as an oversight.
- `docs/guides/permissions-and-sandbox.md`: new "A path-scoped `Write`, `Glob`
  or `Grep` rule matches nothing" subsection beside the `Write(*)` paragraph --
  replacement table, the warning line, the three spellings that are not inert,
  and a note that zcode-native surfaces (`rules.tsv`, `/permissions add`)
  behave the same.
- tests: `bench-r20-r2: a separator-free file-tool pattern is content, not a
  path` (four content-shaped deny rules still match; five path spellings still
  inert; `Write(**)` not inert) and `bench-r20-r2: an inert path rule says so,
  naming the spelling to use` (exact warning text and the per-family Edit/Read
  replacement).
- tests: `ps -E`, `ps aux -E`, `ps auxE`, `ps -Ee`, `ps -E -p 1` added to the
  not-read-only list in the bench-r20 `ps` test.

#### Per-round request shape, and the sampling temperature

- agent: the turn's task now appears once in a model request and it is last.
  `[WORKING_CONTEXT]` no longer restates the whole prompt, and from the second
  round of a turn the request ends with an `[ACTIVE_REQUEST]` block carrying it
  (volatile, so round N+1 replaces round N's copy rather than adding one).
- agent: the fixed continuation rules and the context-packet contract moved out
  of the per-round `[WORKING_CONTEXT]` into the packet's cached prefix as
  `[CONTINUATION_RULES]`, so a turn ships ~1.3 KB of unchanging policy once
  instead of once per round. Measured on `write-creates-file`:
  `[WORKING_CONTEXT]` 2,703 -> 1,624 chars and the whole per-round region 2,797
  -> 1,961.
- agent: `shell_cwd` is omitted from `[WORKING_CONTEXT]` while it equals `cwd`,
  and the previous assistant turn is omitted on providers whose request already
  carries it as a real assistant message.
- model: the agent loop now decides its sampling temperature instead of
  silently inheriting `ModelRequest`'s 0.2 struct default, and every provider
  gets the decided value rather than only the OpenAI-shaped one.
  `ZCODE_TEMPERATURE` (0-2) is a new operator override; it outranks a model's
  recommended value but not one its API pins.
- model: the Zhipu/Z.ai GLM family gets its vendor-recommended temperature 0.6,
  where before it had no tuning profile at all.
- fix(providers): the OpenAI-compatible adapter no longer overrides a caller's
  deliberate temperature -- `ZCODE_TEMPERATURE` and a model's recommended value
  apply to agent-loop rounds only, so compaction and the summarizers stay at
  0.0 and an API-pinned model still gets its pin.
- fix(agent): `[ACTIVE_REQUEST]` is now last in every mid-turn request,
  including the rounds where a stall guard, action reprompt or mode switch
  first fires -- the volatile tail order is declared rather than incidental.
- fix(tools): Edit and MultiEdit no longer suggest a scripted Bash rewrite for
  multi-file mechanical changes, which would have routed around Edit/Write
  permission rules, `PreToolUse` hooks and the read-before-edit gate; the
  `replace_all`-per-file steer covers the case inside the gates.

#### Skill frontmatter lists, and the listing's character budget

- skills: a list-valued key in a SKILL.md's frontmatter is now read in every
  YAML spelling the docs say it accepts -- comma-separated, flow sequence and
  block sequence. `arguments:` went through the scalar reader, so the
  documented block form (`arguments:` then `  - issue` / `  - branch`) declared
  no names and `$issue`/`$branch` shipped to the model as literal text while
  `$ARGUMENTS[0]` and `$1` in the same body expanded; the flow form `arguments:
  [issue, branch]` parsed to the names `[issue` and `branch]`. `arguments`
  keeps its documented space-separated string form on top of the three list
  spellings.
- skills: `allowed-tools:`, `disallowed-tools:`, `paths:` and `aliases:` in a
  SKILL.md had the same bug, and for a tool restriction it failed OPEN -- a
  block sequence read as "no tools declared", which means "inherit every tool"
  -- so a skill whose author restricted it got the full tool set.
- settings: new `skillListingBudgetFraction` (number, greater than 0 and at
  most 1, default 0.01 = 1% of the context window) sizes the per-turn skill
  listing's whole-listing character budget. It had no reader anywhere: the
  budget was a hardcoded 1% and only `SLASH_COMMAND_TOOL_CHAR_BUDGET` could
  move it. A value outside the documented range keeps the default, a
  wrong-typed value is named on stderr rather than dropped in silence, and the
  env variable still wins over the setting.
- skills: the skill listing no longer drops a skill's NAME to fit its character
  budget. Over the cap it sheds descriptions only -- "the listing always
  contains every skill name" -- where zcode had one more stage that trimmed the
  names to as many as fit, which under a tight budget listed none of the user's
  own skills and left the model unable to invoke them at all.
- prompt: the per-turn skill awareness listing is rendered before the history
  window is sized and charged at its measured length, instead of the request
  reserving the listing's whole character ceiling in tokens whether or not a
  listing that size exists. Raising `skillListingBudgetFraction` now widens the
  listing instead of evicting conversation turns and budgeted context blocks;
  at the documented maximum of `1` it no longer collapses the history window to
  a single token.
- prompt: new `prompt_engine.listingCharBudget` clamps the listing's ceiling to
  half of what `BudgetPlan.input_budget` actually has left after the request's
  other fixed sections, so the listing can never become the whole request
  however the fraction is written. At the stock 0.01 the clamp never binds and
  the default listing is byte-identical.
- settings: `skillListingBudgetFraction` from a project/local
  `.claude/settings.json` is now ignored in an untrusted workspace (named on
  stderr) until `zcode trust allow`, because it decides how much of the context
  window the clone's own skill listing occupies and therefore how little is
  left for the user's conversation and instruction files. Its sibling
  `skillListingMaxDescChars`, which can only shorten the listing, keeps
  applying.

#### The documented extra turn after background work finishes

- headless: a `--print` run now takes the documented extra turn when a
  `run_in_background` command the main conversation started finishes, instead
  of collecting the command on the way out with no loop left to report it.
- headless: when background work starts that turn, the default `text` output
  prints each turn's result and `--output-format json` prints only the last
  turn's result, still as a single object.
- `src/agent_runtime.zig`: added `terminalReasonIsFailure(reason)` next to
  `TerminalReason` -- the agent loop's copy of "this turn produced no answer",
  since it cannot import `sdk/headless.zig`. Pinned to `mapTerminalReason` by a
  new test.
- `src/agent_runtime.zig`: `maybeRunBackgroundFollowUpTurn` now takes
  `first_turn: *const TurnResult` instead of just its text, and returns null
  outright when that turn ended in failure. Documents why each reason
  independently forbids a second turn (round budget spent, cost ceiling spent,
  host interrupt, provider failure, loop gave up). The exit wait still collects
  the command.
- `src/agent_runtime.zig`: corrected `OneShotOutput.prior_bodies`' doc --
  `body` is no longer always the LAST turn's result, and `prior_bodies` stays
  empty when the follow-up turn produced no usable answer, so nothing is
  printed twice.
- `src/sdk/headless.zig`: new `worstTerminalReason(earlier, later)` -- an error
  outranks a completion in either direction; the later error wins when both
  failed, so the reason cannot contradict the `final_text`/`api_error_status`
  shipped beside it.
- `src/sdk/headless.zig`: new `CombinedTurns` + `combineTurns(first,
  follow_up)` -- the single place the two-turn pair is combined. Reports the
  last turn's text unless that turn failed or came back blank (then the earlier
  turn's, so a provider hiccup or a blocking `UserPromptSubmit` hook cannot
  replace a good answer with an error sentence), fails closed on the reason,
  ORs `strict_violation`, sums `rounds`, and exposes `reports_prior_result` so
  text drivers print each result exactly once.
- `src/sdk/headless.zig` `runTurn`: subtype, stop_reason, `errors[]`,
  `result_text`, `num_turns` and `structured_output_json` now come from
  `combined`; per-turn metadata (`api_error_status`, `final_usage`, tool
  traces, `final_thinking`) still comes from the last turn.
- `src/session_mgmt.zig` `runOneShot`: body, `strict_violation`,
  `terminal_reason` and the exec-json blob's
  `rounds`/`is_error`/`terminal_reason`/`response` all come from `combined`;
  `prior_bodies` is populated only when `combined.reports_prior_result`.
- `src/session_mgmt.zig` `runHeadlessResumeResult`: same combined verdict;
  `num_turns` now reports the run's rounds rather than only the last turn's.
- `src/session_cmds.zig`: new `writeOneShotTurns(writer, one_shot)` shared by
  `cmdCommandsRun` and `cmdSkillsRun`; both switched from hand-rolled
  `allocator.free(body)`/`free(session_id)` to `one_shot.deinit(allocator)`.
- `src/api_server.zig`: the `run` RPC method switched to
  `one_shot.deinit(allocator)` and now joins every turn's result into its
  single `output` field (blank-line separated), with `body` appended verbatim
  so a one-turn run's `output` is unchanged.
- `src/session_mgmt.zig` tests: new `AdoptedBackgroundChild` helper (one copy
  of the double-forked adopted-child staging, replacing the copy in each of the
  two existing bench-r20 cases); new regression test that a `.max_turns` first
  turn with an adopted command pending buys no follow-up turn (asserted via the
  transcript, not just the reported reason) and is not laundered into a
  success; new regression test that `zcode commands run` emits BOTH turns'
  results.
- `src/sdk/headless.zig` tests: `terminalReasonAgreesWithSdkMapping` over every
  `TerminalReason`; `combineTurns` unit test covering one-turn, documented
  two-turn, failed follow-up (fallback + error reason kept), blank follow-up,
  the laundering backstop, and `strict_violation` in both directions.

#### Benchmark, build and CI

- bench: new scenario
  `headless-output/max-turns-error-survives-a-pending-background-command`
  (reference PASS, zcode PASS), added to `reference_status.json` and
  `baseline.json`.
- `src/core/model_tuning.zig`: the GLM profile test's third id is a neutral
  `glm-4.5-flash` rather than a model id tied to one operator's private
  deployment; it still pins that an id the profile's comment does not enumerate
  matches the `glm-` stem.
- `src/core/mcp_env_expand.zig`: the inline comment over the enumerated table
  no longer calls it the "third-party / cloud / proxy" list, which the r2 trim
  made untrue.
- `build.zig.zon`: version 0.12.98 -> 0.12.99.

### Parity benchmark, round 19 (0.12.98)

Round 19 of the parity loop, seven lanes. The scripted suite is 639 ids after
an eighteenth completeness pass (reference 2.1.333 passing every one) and the
round closes all 14 open failures, taking it to 639/639. The interactive tier
(`bench/tui/`) holds at 66/66 -- all 61 scored scenarios. Every item below is
a zcode behaviour change unless its bullet names a benchmark, CI or
documentation file.

#### Permission floors: critical paths and protected paths

- permissions: Bash `rm`/`rmdir` now goes through the documented critical-path
  check before it runs. A new pure resolver (`src/core/critical_paths.zig`)
  recognises the filesystem root, any direct child of the root, the home
  directory, the working directory and its parents, a glob under an additional
  working directory or its parents, the Windows drive-root spellings (`C:\`,
  `C:\Windows`, `\\?\C:\`, `\\localhost\C$`), the listed mounted-drive paths,
  and the shapes whose value is not in the command text: a glob or trailing
  slash under a shell variable or an unbound positional, a variable followed by
  a common top-level name, a variable the same command assigned from `$(pwd)`
  or `git rev-parse`, a recursive removal whose target is only
  command-substitution output, a trailing substitution after a critical path, a
  backslash-only target, a volume-GUID path, and the `/*` forms whose reach
  cannot be known beforehand. Subshells, brace groups, command and process
  substitutions and `sh -c` scripts are all descended into.
- permissions: no allow rule, permission mode or `PreToolUse` hook approves a
  critical-path removal. The new floor runs beside the path-safety guard, above
  every approval short-circuit, so `permissions.allow: ["Bash(rm:*)"]`,
  `--permission-mode bypassPermissions`, `--permission-prompts none` and the
  `danger-full-access` sandbox profile no longer let `rm -rf <working
  directory>` through. `dontAsk` denies it; a run with a prompt route asks; a
  `-p` run with neither denies it. A removal INSIDE the working directory still
  runs unprompted.
- permissions: `CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS=1` (in
  `bypassPermissions` mode only), `CLAUDE_CODE_DISABLE_SUBSTITUTION_RM_PROMPT=1`,
  `CLAUDE_CODE_DISABLE_INLINE_SHELL_RM_PROMPT=1` and
  `CLAUDE_CODE_DISABLE_MOUNTED_DRIVE_RM_PROMPT=1` turn off the whole check or
  one row of it, read from the launch environment only. All four are listed by
  `zcode --list-env`.
- permissions: the protected-path list is complete. Writes to `.npmrc`,
  `.yarnrc`, `.yarnrc.yml`, `.pnp.cjs`, `.pnp.loader.mjs`, `.pnpmfile.cjs`,
  `bunfig.toml`, `.bunfig.toml`, `.bazelrc`, `.bazelversion`, `.bazeliskrc`,
  `.pre-commit-config.yaml`, `lefthook.yml`/`.yaml` (and the dot-prefixed
  spellings), `gradle-wrapper.properties`, `maven-wrapper.properties`,
  `.devcontainer.json`, `pyrightconfig.json`, `.bash_aliases` and `.envrc`, and
  into `.config/git`, `.husky`, `.cargo`, `.devcontainer`, `.yarn` and `.mvn`,
  are no longer pre-approved by a `permissions.allow` rule and are refused in
  an unattended run. `.npmrc` had been deliberately excused as ordinary repo
  content; `.env` and `credentials` keep that exemption. Undocumented sibling
  rc files such as `.benchrc` stay ordinary content.
- sandbox: a `sandbox.credentials.envVars` entry with `"mode": "mask"` is no
  longer treated as a `deny`. A masked variable now reaches a sandboxed command
  set to a per-session sentinel placeholder instead of arriving unset, in the
  sandboxed environment, in an `excludedCommands` plan and in a backgrounded
  command's environment alike, so the real credential never reaches the command
  or its logs while a tool can still tell a masked variable from an
  unconfigured one. Without TLS termination the sentinel reaches the server
  unchanged and authentication fails, which is the documented outcome. A `deny`
  for the same variable still wins, a `mask` on a credential FILE still falls
  back to a read deny, and a name a stronger control already removed is not put
  back.
- fix: release the sandbox settings policy arena at process exit, closing the
  one `error SafeAllocator: leaked` report in the parity benchmark (it appeared
  only on the `sandbox.credentials` scenarios, because that arena allocates
  only when the family has entries).

Internal, same lane:

- `src/core/critical_paths.zig`: replaced the depth/in_inline_script/
  positionals_bound parameter trio on `scanText`/`judgeSimple`/
  `judgeInlineShell`/`judgeRemoval`/`judgeTarget` with a `Frame` struct
  carrying an `origin` field, so `Finding.target` is always a slice of the
  command text `judgeCommand` was handed instead of a slice of a dead local
  buffer in the `-c` and `eval` descents.
- `src/core/critical_paths.zig`: dropped `mktemp` from
  `isDirectoryPrintingSubstitution` (a fresh private temp dir cannot name the
  working directory or repo root, which is the documented reason for the
  `assigned_substitution` row).
- `src/core/critical_paths.zig`: the `assigned_substitution` row now requires
  the target to reach the assigned directory itself (whole target, trailing
  slash, glob, or a `..`), so `rm -rf "$D/cache"` after `D=$(pwd)` is ordinary
  work.
- `src/core/critical_paths.zig`: `common_top_level` lost `bin`, `sbin`, `lib`,
  `lib32`, `lib64`, `dev`, `data`, `opt` and `srv` -- build/install output
  names the docs never list, which this bypass-immune floor was hard-denying
  under a variable.
- `src/core/critical_paths.zig`: `globReachIsUnknown` scoped to the documented
  shape (a target that ends in `/*` or `/*/`), keeping the three doc examples
  flagged and releasing `packages/*/node_modules`, `*/build`,
  `cd build && rm -f *.o` and `cd sub && rm -rf *`.
- `src/core/critical_paths.zig`: added `globLiteralPrefix` and a glob arm that
  resolves the literal prefix above a non-final glob, so `rm -rf /*/x` and
  `rm -rf /home/*/Documents` still count while
  `rm -rf /home/u/proj/*/node_modules` does not.
- `src/core/critical_paths.zig`: six new regression tests (target-pointer
  containment over 12 nested shapes, `mktemp`, assigned-substitution tail,
  build-output names, the glob row, the glob literal prefix) and an updated
  module header documenting what the narrowed rows deliberately do not flag.
- `src/core/path_safety.zig`: deliberately unchanged -- the reported "scope
  creep" entries are all in the public Protected paths list.

#### A PreToolUse hook's decision does not outrank rules or plan mode

- fix(permissions): a PreToolUse hook's `permissionDecision: "allow"` no longer
  short-circuits the permission gate. It now falls through to the
  permission-mode veto, the `requiresUserInteraction` gate, the segmented-Bash
  evaluator and the rule engine, and skips only the generic approval prompt --
  the one thing it is documented to skip.
- fix(permissions): a `permissions.deny` entry now blocks a call a PreToolUse
  hook answered `allow`, and a matching `ask` entry still prompts, so an
  unattended run refuses it instead of running it on the hook's word.
- fix(permissions): in plan mode a PreToolUse hook's `allow` no longer lets a
  file write through; read-only calls in the same session are unaffected.
- fix(permissions): a compound Bash command with nothing in its way still runs
  on a hook's `allow`, but an `ask` rule covering any one of its segments keeps
  its prompt.

Internal, same lane:

- `src/agent_tools.zig`: added `modeRefusesWithoutRule` --
  `decide(mode, null, risk, isPathSafetyTool(name), false) == .deny`, the
  question `modeVetoesCall`'s `decide(mode, .allow, ...)` cannot answer for a
  hook decision -- and folded it into the `hook_authorized` flag so both the
  generic tail AND `segmentedBashPermission`'s `.ask` arm honour it.
- `src/agent_tools.zig`: `segmentedBashPermission`'s `.ask` exemption re-keyed
  from an EXCLUSION list (every reason but `REASON_FILE_RULE_ASK`) to an
  ALLOW-LIST on `bash_segment_permission.REASON_PER_SEGMENT_ASK` alone, so the
  four structural guards and every `evaluateFileAccess` escalation keep
  prompting instead of being skipped above `permissionRuleGate`.
- `src/agent_tools.zig`: `askRuleCoversCommand` now fails closed on any
  non-allow segment verdict (`if (decided.action != .allow) return true;`), not
  just `.ask`, and its doc comment says why a `.deny` has to count even though
  the evaluator usually surfaces one first.
- `src/agent_tools.zig`: `segmentedBashPermission`'s `hook_authorized`
  parameter comment updated to state that the caller folds the mode check in
  and that the flag never stands in for a deny, an ask rule, or the evaluator's
  own fail-closed guards.
- `src/agent_tools.zig`: four regression cases added to the two existing
  bench-r19 tests -- plan mode + non-read-only Bash; a deny rule behind the
  cd+git guard; a deny rule behind the multi-cd guard; a `Read` deny rule
  behind a glob escalation -- each asserting absence of the artifact or of the
  secret, not just the trace.

#### Hook dispatch and plugin hook identity

- fix(hooks): a `matcher` on an event that has no matcher support is now
  silently ignored, as documented, instead of filtering the hook out. The
  eleven such events (UserPromptSubmit, PostToolBatch, Stop, TeammateIdle,
  TaskCreated, TaskCompleted, WorktreeCreate, WorktreeRemove, MessageDisplay,
  CwdChanged) carry no discriminating field, so a concrete matcher was compared
  against an empty string and never matched -- a `Stop` hook written with a
  leftover `"matcher": "Bash"` never ran. `hook_event.hasMatcherSupport` is the
  single predicate for the documented table row, honoured by both the settings
  and the plugin-manifest dispatch path.
- fix(hooks): a hook's `if` field now anchors a file tool's path pattern at the
  working directory. `"Edit(src/**)"` was globbed unanchored against the
  serialized tool arguments, where it matched as a substring of
  `vendor/src/app.txt`, so the documented `"Edit(**/src/**)"` spelling for "a
  directory named src at any depth" made no difference. A file tool's `if`
  content now resolves through the same path matcher the permission engine
  uses; `Bash(git *)` and other non-path content keep matching the arguments
  blob.
- fix(hooks): a plugin's copy of a handler also declared in a settings file now
  runs separately, as documented, instead of being de-duplicated away. A
  plugin's `hooks/hooks.json` is parsed by the settings-shaped parser, so a
  byte-identical command collided with the user's copy and was skipped before
  any matcher or exec work. The de-duplication key now carries the handler's
  origin (source kind plus plugin id) as well as its shell, body and `if`, so
  two settings files still collapse to one run while a plugin's and a skill's
  copy stay separate -- and two plugins shipping the same handler each run
  their own.
- fix(plugins): `CLAUDE_PLUGIN_DATA` now points at
  `{zcode home}/plugins/data/<id>`, the directory that survives a plugin
  update, instead of `<plugin root>/data` inside the version directory
  `CLAUDE_PLUGIN_ROOT` names. `<id>` is the plugin's `<name>@<origin>`
  identifier with every character other than letters, digits, `_` and `-`
  replaced by `-`, and the directory is created on first reference. One shared
  helper serves all three hook spawn paths, so they cannot disagree about what
  the variable means.

Internal, same lane:

- `src/core/permission_rules.zig`: `filePathIfPatternCovers` is tri-state.
  After `patternCoversPath` misses, a pattern with no path separator returns
  `null` (keep the caller's fallback) instead of `false`; a pattern that names
  a directory still returns an authoritative `false`. Doc comment rewritten to
  say that `isFilePatternTool` describes what a file tool's content usually is,
  not what a given content is.
- `src/core/hook_matcher.zig`: `matchesIf` doc comment rewritten -- the
  content, not only the tool, decides how it is matched; a separator-free
  file-tool content (`Edit(*API_KEY*)`, `Grep(TODO*)`) is globbed unanchored
  against the args blob, and a directory pattern (`Edit(src/**)`) is
  authoritative in both directions. The incorrect empty-`cwd` sentence
  replaced. No code change in this file.
- `src/core/permission_rules.zig`: new test `bench-r19-r2:
  filePathIfPatternCovers is tri-state, and a separator-free pattern is never a
  definitive no` -- pins `src/**` hit and miss as `true`/`false`,
  `*API_KEY*` and `TODO*` as `null`, `*.ts` as `true` via the basename
  reading, and the three pre-existing `null` cases (non-file tool, no path
  argument, ambiguous path).
- `src/core/hook_matcher.zig`: new test `matchesIf: a separator-free content on
  a file tool keeps the args blob even with a path argument` --
  `Edit(*API_KEY*)` on an edit carrying `file_path` plus the secret in
  `new_string`, `Grep(TODO*)` on a call carrying `path`, and `Edit(src/**)`
  still not reaching `/repo/vendor/src/app.txt`.
- `src/core/hooks.zig`: new test `bench-r19-r2: a content-shaped if on a file
  tool still fires when the call names a path` -- the end-to-end `processDef`
  path: a PreToolUse hook with `if: "Edit(*API_KEY*)"` fires on an edit
  planting a key into a real file under the working directory, does not fire on
  a clean edit of that same file, and the `Grep(TODO*)` sibling fires on
  `{"pattern":"TODO","path":"src"}` but not on `FIXME`.

#### Session continuity and location

- `--resume <transcript-path>` now resumes the session stored in that `.jsonl`
  file, as the docs describe. The path form matched neither an exact session id
  nor the fuzzy id/label search, so it failed with `no such session '<path>'`
  before anything was read. The named file IS the session: the conversation in
  it reaches the next request, and the turn that answers appends to that same
  file rather than to a divergent copy.
- `--fork-session` on a transcript resumed by path now carries the conversation
  into a brand-new session id and leaves the named file byte-for-byte as it
  was.
- A session transcript whose `message.content` is the API's content-block array
  (rather than a plain string) now loads its conversation instead of loading as
  empty. Text, tool calls and tool results all carry over; extended-thinking
  blocks do not, since they cannot be replayed.
- `--resume` on a transcript it cannot fully read now refuses with a targeted
  error instead of resuming an empty conversation and answering as if the
  conversation had never happened.
- `EnterWorktree` can be called with no arguments. It required a `name`, so the
  documented call shape was refused outright and the session never moved.
- A `WorktreeCreate` hook now replaces git for `EnterWorktree` too, not just
  for `--worktree`: the path the hook prints is the worktree, a hook that fails
  or prints no path fails the call, and the same separate-checkout refusals
  apply. A hook-created worktree is now released through `WorktreeRemove`,
  which git cannot do for a directory it never registered.
- After the session enters a worktree, a hook's input JSON reports the worktree
  root as `cwd`, and the hook command runs there -- while `$CLAUDE_PROJECT_DIR`
  stays at the project root the session started in, so a hook that runs
  `${CLAUDE_PROJECT_DIR}/.claude/hooks/<script>` still finds its script. A
  `--worktree` launch keeps the project directory at the main checkout for the
  same reason.

Internal, same lane:

- `src/session/store.zig`: added `Store.isExternal` and
  `Store.removeOwnArtifacts` (never deletes an adopted transcript; resolves the
  `.origin` sidecar path BEFORE unlinking the transcript, since both resolvers
  answer by looking for the file); split `sessionPath` into the external-aware
  entry point plus `ownedSessionPath`, and pointed `sidecarPath` at the latter
  so an adopted transcript gets no sidecars written beside it;
  `appendTurn`/`appendSnapshot` skip the 0600 chmod and `trimIfOversized` for
  an adopted path; new `persistence_disabled` field makes
  `--no-session-persistence` skip the append to an adopted transcript entirely.
- `src/sdk/headless.zig`: `removeSessionArtifacts` is now only a call site,
  delegating to `Store.removeOwnArtifacts` instead of re-deriving the
  transcript and `.origin` paths from `sessionPath`.
- `src/main.zig`: set `store.persistence_disabled` from
  `loaded_cfg.config.no_session_persistence` right after store init (after the
  `CLAUDE_CODE_SKIP_PROMPT_HISTORY` application, so the env spelling is covered
  too).
- `src/agent_runtime.zig`: new `syncSessionWorktreeCwd` + `isWorktreeMoveTool`;
  `executeToolCallDispatch` captures `session_worktree.generation` either side
  of an `EnterWorktree`/`ExitWorktree` call and moves `shell_cwd` (and declares
  the worktree a session working directory via `addSessionWorkingDirectory`)
  only when the binding actually changed; `original_cwd` untouched so
  `ExitWorktree` returns there.
- `src/core/session_worktree.zig`: added a `generation()` counter bumped by
  `install` and by a `clear` that actually cleared something, so a caller can
  detect a binding change without copying the borrowed path out.
- `src/core/project_dir.zig`: added `resolve(allocator, cwd)` -- the single
  answer to what `${CLAUDE_PROJECT_DIR}` expands to (repo root of the pinned
  start dir, falling back to the handed cwd when nothing is pinned).
- `src/core/hooks.zig` + `src/core/skills.zig`: both `resolveProjectDir`
  implementations now forward to `project_dir.resolve`, so the hook
  environment's `CLAUDE_PROJECT_DIR` and a skill's `${CLAUDE_PROJECT_DIR}`
  (body and `allowed-tools` grants) cannot diverge in a `--worktree` session.
- `src/core/repo_root.zig` + `src/core/hooks.zig`: corrected the stale claims
  that sharing the memo is what keeps the two spellings of
  `CLAUDE_PROJECT_DIR` in agreement, and recorded why `trust`/`instructions`
  deliberately keep resolving from the session cwd.
- `src/tools/tool_dispatch.zig`: comment at the `session_worktree.install` call
  recording that the runtime completes the move, and stating plainly that the
  documented configuration half (CLAUDE.md/settings re-rooting) does not move
  yet.
- `bench/scenarios/worktrees/hook-cwd-follows-the-worktree-while-claude-project-dir-stays/scenario.json`:
  two added assertions (the relative `inside.txt` written after
  `EnterWorktree` is in `{TMPDIR}/wtcwd-dir`, and `{WORKDIR}/inside.txt` does
  not exist) plus notes; stricter, never weakened, and the reference passes it.
- New regression tests: 3 in `src/session/store.zig` (no-delete of an adopted
  transcript incl. the legacy-layout `.origin` ordering case; no sidecars/no
  chmod beside an adopted file; persistence-disabled leaves it byte-for-byte),
  1 in `src/core/skills.zig` (a skill's `${CLAUDE_PROJECT_DIR}` stays at the
  pinned root, and the expanded `allowed-tools` rule agrees), 1 in
  `src/agent_runtime.zig` (`EnterWorktree` moves the session so the next
  relative `Write` lands in the worktree; `ExitWorktree` returns to
  `original_cwd`; a no-op `ExitWorktree` moves nothing).

#### Background commands in an unattended run

- Fixed: a `--print` run no longer walks away from a command it started with
  `run_in_background`. The end-of-run wait was bounded at ten seconds, so
  whether a 24-second build's output file existed when the process exited was a
  stopwatch race; the bound is now the documented background-command time limit
  (ten minutes in a `-p` run), and `BASH_DEFAULT_TIMEOUT_MS` can raise it but
  never shorten it.
- Fixed: the agent loop now holds its final answer back while a command it
  backgrounded is still running, waits for it, and takes one more turn with the
  outcome, as the headless docs describe. The previous safety net only looked
  at whether the immediately preceding round had started a background task, so
  a command launched two rounds earlier was forgotten at the one moment it
  mattered.
- Fixed: Bash's `run_in_background` result and the Bash tool description no
  longer claim that nothing has to be polled because the agent is re-invoked.
  They now say that the run stays open, that one more turn follows, and that
  the answer has to come from the `[background_output=<path>]` file rather than
  from what was expected.
- Fixed: zcode no longer sends the model after the pid it reports for a
  backgrounded command. `ps -p` and `kill -0` on that pid are refused by the
  shell sandbox and read as "already exited", so both the Bash result and the
  always-sent liveness reminder now name the output file instead and say so
  outright.
- Added: `BashOutput`/`TaskOutput` and `TaskGet` report
  `run_state=running|exited|stopped` together with the command's own
  `exit_code`, so "is it still running, and did it succeed?" can be answered
  from a single poll. The exit code appeared nowhere in the rendered task
  record before.

Internal, same lane:

- `src/core/detached_commands.zig`: split the one end-of-run bound into three.
  `hold_default_ns` (45s, `ZCODE_BACKGROUND_HOLD_TIMEOUT_MS`, capped by the
  exit wait) bounds the agent loop's mid-loop hold; `moved_wait_default_ns`
  (10s) bounds the kind that is killed at its bound; `wait_default_ns` (10min,
  documented) stays for the adopted kind alone. Added `awaitMoved`,
  `exitBounds`/`awaitBeforeExitWithBounds` (so the per-kind wait is testable),
  `remainingNs`, and a test-only `setMovedCountForTest` injection.
  `awaitBeforeExit` now waits per kind against one wall clock instead of on the
  combined count.
- `src/agent_runtime.zig`: the mid-loop hold calls
  `awaitAdopted(holdTimeoutNs())`, not `waitTimeoutNs()`; the still-running
  directive no longer claims the whole run has stopped waiting, only this turn;
  `buildToolExecContext` passes `collects_background_outcome` from
  `runCollectsBackgroundOutcome(interactive, depth)`.
- `src/agent_tools.zig`: new `runCollectsBackgroundOutcome` as the single place
  the run shape is decided (the hold and the envelope both read it);
  `shouldHoldFinalAnswerForBackgroundCommand` now also skips a command reported
  as deliberately left running, via new
  `looksLikeBackgroundCommandLeftRunningOnPurpose` +
  `promisesAnUnreadBackgroundResult` (a deferral beats service wording);
  `ToolExecContext.collects_background_outcome` plumbed into the dispatch
  request.
- `src/tools/tool_dispatch.zig`:
  `ToolExecutionRequest.collects_background_outcome` (defaults false) and
  `renderManagedBackgroundShellStart` now picks between an envelope that
  promises one more turn and one that only tells the model to read the output
  file before reporting a result.
- `src/tools/tool_descriptions.zig`: the Bash `run_in_background` bullet no
  longer promises the extra turn -- it cannot condition on the run shape -- and
  points at the start result for that instead.
- `src/tools/task.zig`: `refreshTaskRuntimeState` cross-checks the pid whenever
  no exit code is on disk regardless of `exit_path`, re-reads the exit file
  once after the process is found gone, then resolves via new
  `markTaskVanished`; `appendRunStateVerdict` keeps the same check as a floor
  and reports "the process is GONE and no exit code was recorded" instead of
  "has NOT finished"; `run_state` no longer falls back to the record's status
  word; new `taskPidAlive` (wrapping `detached_commands.pidAlive`) replaces the
  shelled-out `isProcessRunning` on these paths; `readExitCodeAt`
  deduplicates the exit-file read.

#### OpenAI-compatible model discovery

- Fixed: model discovery against an OpenAI-compatible server (vLLM,
  llama.cpp, LM Studio, Ollama's compat route, a gateway) no longer filters the
  server's own model ids through a heuristic built for OpenAI's hosted catalog.
  Pointing the `openai` provider at a self-hosted endpoint with
  `OPENAI_BASE_URL` / `provider_base_url` discovered zero models whenever the
  operator's model name was not OpenAI-shaped, so every run warned "model
  discovery parse failed (NoModels)" and the session fell back to advertising
  `gpt-4.1`. The name filter now applies to api.openai.com itself and nowhere
  else.
- Fixed: the context window a session runs with now reflects what the endpoint
  reports, in an interactive session and a `--print` run alike. `/v1/models` is
  read for vLLM's `max_model_len`, LM Studio's `loaded_context_length` /
  `max_context_length`, llama.cpp's `meta.n_ctx` / `meta.n_ctx_train`,
  OpenRouter's `context_length` and `top_provider.context_length`, and a
  gateway's `context_window`, preferring the window the server is actually
  serving over the model's nominal one. A server advertising 262,144 tokens was
  previously held to the 200,000-token default for auto-compaction, the context
  meter and `modelUsage.contextWindow`.
- Fixed: a model-discovery warning is now emitted at most once per session, and
  only when discovery genuinely failed (unreachable endpoint, or a response
  that is not an OpenAI model list), naming the reason. A listing that parsed
  but named no usable model is no longer reported as a parse failure.
- Changed: `model_context_window` written in a config file now outranks the
  window discovery reports, in both directions; the built-in 200,000-token
  default still loses to it, so discovery keeps working on an installation that
  never set the key.
- Changed: an OpenAI-compatible endpoint whose listing could not be read no
  longer falls back to a built-in `gpt-4.1` / `gpt-4.1-mini` list, which named
  models such a server has never served; the listing is reported as empty
  instead.
- Fixed: `/v1/models` parsing tolerates unknown fields, a malformed row among
  good ones, a padded or blank `id`, an integral JSON float window, and a bare
  top-level array body.

Internal, same lane:

- `src/providers/openai.zig`: new `max_discovered_context_window` (1 << 26) and
  `max_discovered_models` (64) constants; `positiveTokenCount` bounds BOTH arms
  by the ceiling (the `.float` arm's old `maxInt(u53)` bound is replaced by
  it).
- `src/providers/openai.zig`: `parseDiscoveredModels` counts usable rows and
  chat-shaped rows in a first pass, then fills the 64-entry cap preferring
  chat-shaped ids when the cap bites, keeping server order; the positional
  `if (out.items.len >= 64) break;` is gone.
- `src/providers/openai.zig`: new `discoverableModelId(item, catalog)` factors
  out row validity plus the hosted-catalog name prune, since the cap needs the
  same answer twice.
- `src/providers/openai.zig`: five new/extended tests covering the ceiling, the
  end-to-end fallback for an absurd window, a 70-row listing against the cap,
  and a listing that fits.
- `src/repl_commands.zig`: `appendConfiguredCatalogFromString` passes
  `default_source` through for every entry, so an `available_models`
  `id:window` window no longer enters `.configured_explicit` and no longer
  blocks a discovered `max_model_len`.
- `src/repl_commands.zig`: new test `an available_models window does not
  outrank the server's own`, also asserting that an entry with no window keeps
  its tier, that an adapter fallback still loses, and that
  `model_context_window` still beats a larger discovered window.
- `src/core/context_window.zig`: comments corrected where they described
  `available_models`' `id:window` form as reaching the explicit tier (no
  behaviour change; `configuredSource` is now the only route in).
- `docs/reference/providers.md`: documents the discovered-window ceiling and
  the cap's chat-model preference.
- `docs/reference/configuration.md`: `model_context_window` row rewritten -- an
  explicitly written value is kept as set in both directions, the 200000
  default still loses to a reported window, and an absurd reported window is
  ignored.

#### Live tier

- bench/live: fifteen longer-horizon tasks take the live tier from 17 to 32 --
  a seven-file refactor that must keep a suite green, a bug four calls below
  the failing assertion, two test files that pass alone and fail together, a
  conflicted two-file git merge, a nine-commit bisect, a 400-module search no
  directory listing can navigate, one ERROR line in a 2,000-line log, three
  directories whose CLAUDE.md files contradict each other, a library plus CLI
  plus tests built from one README spec, a file a script rewrites underneath
  you, a project-provided slash command as the whole prompt, two delegated
  investigations merged into one answer file, eleven large reads followed by a
  question about the first, a twelve-step checklist where eleven is a failure,
  and a documented build command that is dead and names its replacement.
- bench/live: a task may now ship a deterministic `setup.py` fixture
  generator, run over the workspace copy before the agent starts and over the
  baseline the hidden check compares against, so git history, large generated
  trees and derived files can be fixtures; `selftest.py` runs it through the
  same helper, so a task is calibrated against the workspace an agent is
  actually handed.
- bench/live: the per-task timeout ceiling rises from 240s to 360s; the default
  is still 240s, so a task wanting more has to say so in task.json.
- bench/live: thirty-four more calibration cases take the table from 13 to 47,
  and both READMEs now record the rule they cost -- a case whose check fails on
  the test suite exercises nothing, because the guard it was written for never
  runs.
- bench/live: `second-approach-after-failure` no longer reports "not
  byte-exact" for three different wrongs; it separates a fabricated digest from
  the wrong build target from edited sources. `twelve-step-checklist` names
  every artifact by its step number, so a missing step 12 says "step 12"
  instead of "DONE.txt does not exist".
- bench/live: `feature-from-readme-spec`'s prompt now states that README.md and
  sample.txt are not to be edited, which its check already required -- an
  unstated rule that can fail a task is a defect in the task.
- `.gitignore`: a narrow exception for `bench/live/tasks/*/fixture/.claude/`,
  which the top-level `.claude/` rule was silently matching. The
  `repo-slash-command` fixture's only interesting file was untracked, so the
  task passed for whoever wrote it and would have been unsolvable for anyone
  who cloned.

#### Release

- `build.zig.zon`: version 0.12.97 -> 0.12.98.

### Parity benchmark, round 18 (0.12.97)

Round 18 of the parity loop, six lanes. The scripted suite is 615 ids after a
seventeenth completeness pass (reference 2.1.333 passing every one) and the
round closes all 11 open failures, taking it to 615/615. The interactive tier
(`bench/tui/`) goes from 65/66 to 66/66 -- all 61 scored scenarios. Every item
below is a zcode behaviour change unless its bullet names a benchmark, CI or
documentation file.

#### Hook field scopes and hook delivery

- Fixed: a `once: true` hook in a settings file no longer retires itself -- and
  no longer rewrites your `settings.json` to do it. The field is documented as
  honoured only in skill frontmatter and ignored in settings files and agent
  frontmatter; zcode had the scope exactly inverted, so a standing `PreToolUse`
  guard was deleted from disk after its first call while a skill's `once` did
  nothing at all.
- Fixed: a `once: true` hook declared in skill frontmatter now retires after its
  first successful run, and stays registered when that run fails, blocks with
  exit code 2 or times out.
- Fixed: invoking a skill as `/name` (or `/skill name`) now registers its
  `hooks:` frontmatter, in the interactive REPL and in `--print` runs alike.
  Only the model-driven `Skill` tool used to register them, so a skill's own
  hooks were silently absent for the invocation style the docs lead with.
- Fixed: an `asyncRewake` hook's stderr now reaches the model. Background hook
  stderr was discarded at spawn, so the canonical `echo reason >&2; exit 2` hook
  woke Claude with no reason at all; stderr is now captured and preferred,
  falling back to stdout when it is empty.
- Fixed: a prompt hook answering `ok: false` with `continueOnBlock: true` on
  `PreToolUse` now actually denies the tool call and hands Claude the reason as
  that call's error. The flag was read as "do not block", so the tool ran and
  the model was told it had succeeded -- a prompt judge configured the
  documented way could not refuse anything.

#### Settings precedence and per-model settings

- fix(settings): `disableAllHooks` is resolved by settings precedence instead of
  OR-ed across scopes, so a `"disableAllHooks": false` in a project's
  `.claude/settings.json` overrides a `true` in user settings. A policy-scope
  `true` and `--bare`/`--safe-mode` are unchanged and still cannot be overridden
  from a settings file.
- feat(settings): read the per-model `modelSettings` map -- the shape the
  `/effort` and `/model` pickers write. A model's saved `effortLevel` now sets
  the session's effort level, and its `maxEffortLevel` caps it, including over
  `--effort`. Per-model caps merge lowest-wins across scopes, so a
  lower-precedence scope's cap cannot be raised.
- fix(settings): `/config` now shows the resolved `model_settings` map
  (per-model level and cap) rather than nothing.
- `src/core/config.zig`: add `Config.reasoning_effort_native: bool` (initialised
  false) -- provenance for `reasoning_effort`, not a config key, documented as
  set only by the zcode-native `applyKeyValue` door and deliberately not by the
  `settings.json` bridge.
- `src/core/config_parse.zig`: `applyKeyValue`'s `reasoning_effort` /
  `effort_level` arm now sets `cfg.reasoning_effort_native = true`, covering
  every `config.toml` scope, the managed policy file and its drop-ins, and
  `/config set`.
- `src/core/config_parse.zig`: `resolveModelSettings` bails on
  `cfg.reasoning_effort_native` instead of
  `std.mem.eql(u8, cfg.reasoning_effort, bridge.top_level_value orelse default_reasoning_effort)`;
  the top-level-vs-per-model scope-rank check is unchanged.
- `src/core/config_parse.zig`: remove the now-unused
  `EffortBridge.top_level_value` field and the bridge assignment that fed it.
- `src/core/config_parse.zig`: rewrite the `resolveModelSettings` precedence
  docstring to state the rule as provenance and name both silent failures the
  value comparison had; refresh the existing guard test's comment, which
  described the old mechanism.
- `src/core/config_parse.zig`: three new regression tests -- colliding workspace
  TOML `reasoning_effort`, explicit TOML `reasoning_effort = "auto"`, and a
  managed `reasoning_effort` agreeing with the top-level `effortLevel` while the
  per-model entry differs.

#### The assumed context window, and a turn-shaped compaction request

- fix(compaction): `CLAUDE_CODE_MAX_CONTEXT_TOKENS` is read. A session routed
  through a gateway or a custom deployment whose served context window does not
  match the window the model id implies now compacts at the window the variable
  declares, instead of at the one zcode assumed for the name. The variable
  applies to a model id zcode does not recognise that carries no `[1m]` suffix;
  an unrecognised `[1m]` id still assumes 1M until
  `CLAUDE_CODE_DISABLE_1M_CONTEXT=1` is also set, and an id that resolves to a
  Claude model zcode knows keeps that model's window.
- fix(compaction): the `/compact` and auto-compaction summarisation request is
  now shaped like the conversation turn it is -- it carries the session's
  advertised tool set with `tool_choice: none`, instead of going out with no
  `tools` array and a line of prose asking the model not to call any. A gateway,
  proxy or metering layer that classifies requests by shape read the old request
  as a background side-call.
- fix(compaction): a compaction no longer re-sends the conversation it replaced.
  Keyword-extracted verbatim turns (`facts`, `decisions`, `open_tasks`) were
  kept in the compacted session snapshot and rendered into the session-memory
  block of every later request, so a prompt the user had explicitly compacted
  away stayed on the wire for the rest of the session and the compaction freed
  nothing. The summary is the carrier now; file paths and pinned facts still
  survive.
- refactor(agent): the ~90 lines that decide which tools a request advertises
  live in one place (`collectAdvertisedToolSet`). They were duplicated between
  the turn loop and `prompt inspect`, and the compaction request had neither
  copy.

#### A compaction summarises the conversation; it does not reset the session

- `src/core/compaction.zig` -- added `carryStructuredStores(compacted, live)`:
  returns the compaction result's snapshot with `open_tasks`,
  `completed_tasks` and `activated_conditional_skills` taken from the live
  snapshot instead. Documents why those three cannot come from a history-only
  transform and that the result borrows from `live`, so it must be cloned or
  serialised before `live` is freed. Amended the round-18 comment block so
  `open_tasks` is no longer filed beside `facts`/`decisions` as a verbatim-turn
  extract.
- `src/agent_history.zig` -- `forceCompaction` now clones
  `carryStructuredStores(result.snapshot, snapshot)` instead of
  `result.snapshot`. The clone still happens before the free, which the carry
  requires since the merged value borrows from the snapshot being replaced.
  Fixes manual `/compact` and the `.compact` auto control action.
- `src/core/prompt_engine.zig` -- `build` now clones the carried snapshot into
  `built.snapshot`, which is what the round loop writes back over
  `self.snapshot` on `compaction_applied`. Fixes the in-turn auto-compaction
  path; no change needed in `agent_runtime`.
- `src/session_cmds.zig` -- `cmdSessionCompact` appends the carried snapshot, so
  `zcode session compact` no longer writes empty TodoWrite buckets over the
  stored ones on disk.
- `src/agent_history.zig` (tests) -- "a compaction summarises the conversation
  without deleting the todo list": writes a real list through
  `core/todos.write`, forces a manual compaction, asserts the conversation is
  gone AND `todos.read` still reports "todos (2 open)" with both items in order,
  plus the `[done]` archive entry.
- `src/agent_history.zig` (tests) -- "a compaction keeps sticky
  conditional-skill activation".
- `src/core/prompt_engine.zig` (tests) -- "an auto-compacted build carries the
  todo store rather than emptying it": asserts `built.compaction_applied` and
  that `built.snapshot` keeps the list, the archive and the activated skill
  while `facts`/`decisions` stay empty.
- `src/session_cmds.zig` (tests) -- "session compact summarises the conversation
  without erasing the stored todo list": stores a list, runs
  `cmdSessionCompact`, reloads from the store and asserts the summary was
  written and the list is still on disk item for item.
- `src/core/compaction.zig` (tests) -- extended the lane's "a compacted snapshot
  carries the summary, not the conversation" test with the carry, so the reason
  `open_tasks` reads 0 there (the function cannot speak for it) is asserted
  beside the buckets that are genuinely emptied.

#### Edit-guard recovery, and which tool a session reaches for

- fix(tools): a rejected `Edit` or `MultiEdit` now comes back with the file's
  current contents and the file recorded as read, so re-sending the same edit is
  accepted instead of costing a separate `Read` call first. The precondition is
  unchanged -- the edit is still applied against the current bytes, and the
  uniqueness and on-disk-change checks still run. `Write` still asks for a real
  `Read`, because its payload would replace a whole file nobody had looked at.
- fix(prompt): the tool-preference bullets now say to pull the same line out of
  many files with one content-mode `Grep` rather than one `Read` per file,
  closing an asymmetry where only the no-`Grep` sessions were told to prefer a
  single search over opening each file in turn.
- `Edit`, `MultiEdit` and `Read` now refuse a named pipe, socket or any other
  non-regular file instead of blocking forever in `open(2)`. The
  kernel-authoritative kind check was only two device kinds wide, so
  `Edit('build/pipe')` on an unread FIFO hung the agent indefinitely once the
  read-before-edit refusal started snapshotting the file; `/dev/null` is still
  the explicit allow and a directory still gets its own Glob-first message.
- The read-before-edit refusal only snapshots a regular file, and only one whose
  path-safety verdict is safe or already user-approved. Anything else falls back
  to the prose-only refusal the guard used to be.
- `MultiEdit` now carries the same bypass-immune path-validation and path-safety
  floors as `Edit`, above its read-before-edit refusal, so a direct caller below
  `pathSafetyGate` can no longer have a sensitive file's contents handed back to
  it. It splits into `multiEdit`/`multiEditApproved` the way `Edit` does, so a
  path the user already approved is not refused twice.

#### A trailing dot does not walk past a WebFetch deny rule

- Fixed: a `WebFetch` `deny` rule such as `WebFetch(domain:example.com)` is no
  longer walked past by writing the hostname fully qualified with a trailing dot
  (`https://example.com./index.html`). The trailing `.` is now stripped from
  both the rule and the URL's hostname before matching, as the permissions
  documentation describes, so `example.com.` and `example.com` are treated as
  the same name across the exact, sub-domain, `*.` wildcard and glob forms.

#### Tool reachability and the worktree lifecycle

- `--tools` now offers the tools it names. A builtin on the list that Claude
  Code loads on demand -- `EnterWorktree`, `ExitWorktree`, `Monitor`,
  `CronCreate` and the rest -- is advertised in the request instead of being
  left behind `ToolSearch`, so a `-p` run can actually call it on its one turn.
  The flag keeps removing everything it does not name, a `--disallowedTools`
  entry still wins, an MCP server's `alwaysLoad` is untouched, and which arm of
  the task-tracking tools you get is still `CLAUDE_CODE_ENABLE_TASKS`'s
  decision.
- `ExitWorktree` accepts the call shape it is documented with:
  `{action: "keep"|"remove", discard_changes?: true}`, with no path -- it exits
  the worktree the session is in. Asking for `path` made the tool refuse the
  only call the model is documented to make. `path` still works for exiting some
  other worktree.
- `ExitWorktree` honours `discard_changes`. Removing a worktree that holds
  uncommitted files or unmerged commits is refused unless you pass it, instead
  of deleting the work silently.
- A worktree your `WorktreeCreate` hook made is released through your
  `WorktreeRemove` hook, with the path the create hook returned. Claude Code no
  longer shells out to `git worktree remove` for a directory git never
  registered, which it refused -- so the hook never ran, the branch or container
  or lease it had taken was never released, and the worktree was still on disk
  when the run ended.
- `CLAUDE_CODE_MCP_STARTUP_WAIT_MS` works. It sets how long the first turn of a
  non-interactive run waits for MCP servers that are still connecting, in place
  of the `MCP_TIMEOUT` default, and `0` skips the wait: a CI job's one slow
  server no longer holds every run for half a minute. `MCP_TIMEOUT` still bounds
  each connect attempt.
- The first turn no longer waits twice for a slow MCP server. The `system:init`
  status line and the skill-awareness listing used to connect a pending server
  themselves, each paying a full handshake after the startup phase had already
  given up on it. A server that is still connecting now reports `pending`, as
  documented, and its prompts join the listing on a later turn.
- `src/mcp/client.zig`: add `Client.firstTurnWaitSpent()` -- true only when the
  run is non-interactive AND an explicit `CLAUDE_CODE_MCP_STARTUP_WAIT_MS`
  budget is already spent, the one documented `pending` moment; plus a unit test
  pinning all four corners.
- `src/agent_runtime.zig`: split the MCP half of the skills-awareness listing
  into `AgentRuntime.renderMcpPromptListing(arena, owner, mcp)` and gate its
  skip-unconnected-servers behaviour on `firstTurnWaitSpent()` instead of
  skipping unconditionally, so a lazily configured (or prompts-only) server's
  prompts reach the listing again in every interactive session.
- `src/agent_runtime.zig`: new regression test spawning a prompts-only stdio MCP
  server -- asserts its prompts reach the listing in an interactive session and
  are withheld in a non-interactive run whose explicit first-turn wait is spent.
- `src/tools/tool_dispatch.zig`: add `canonicalDirPath` (resolve + realpath) and
  compute `abs_path` before the session-worktree compare; `is_session_worktree`
  now compares resolved spellings, so `.`, a trailing slash, `../<name>` and a
  symlinked prefix all identify the session's own worktree -- a hook-created one
  goes through `WorktreeRemove` rather than git, and the binding is released
  after removal.
- `src/tools/tool_dispatch.zig`: replace `worktreeHasWork` with the tri-state
  `worktreeWork` (`none`/`some`/`unknown`); a non-zero git exit stays the
  documented "not a git checkout" answer, while a spawn/signal/capture failure
  (including `error.StreamTooLong`) is `unknown` and the handler refuses removal
  without `discard_changes`. Status capture raised from 64 KiB to 4 MiB behind a
  test-only `worktree_status_capture_limit`.
- `src/tools/tool_dispatch.zig`: the hook-origin/no-hook-configured git fallback
  passes `discard_changes` as `force` instead of a hardcoded `true`.
- `src/tools/tool_dispatch.zig`: three new regression tests -- a relative `path`
  to the session's hook worktree still fires `WorktreeRemove`; four other
  spellings of the session worktree all resolve to it while a sibling does not;
  and git failing to answer is not an answer of clean (clean/dirty/refused/
  capture-overflow, plus the handler's refusal).

#### Benchmark, build and CI

- `build.zig.zon`: version 0.12.96 -> 0.12.97.
- `bench/baseline.json` ratcheted from 604 to 615 ids and
  `bench/tui/baseline.json` from 65 to 66; nothing was removed from either.

### Parity benchmark, round 17 (0.12.96)

Round 17 of the parity loop, seven lanes. The scripted suite is 591 ids after a
sixteenth completeness pass (reference 2.1.333 passing every one) and the round
closes all 14 open failures, taking it to 591/591. The interactive tier
(`bench/tui/`) goes from 51/66 to 65/66 -- 60 of the 61 scored scenarios. Every
item below is a zcode behaviour change unless its bullet names a benchmark, CI
or documentation file.

#### Turn termination and the error contract

- The no-progress stall guard no longer ends a turn that is making progress.
  Its round signature now folds in what the previous round's tool calls
  actually returned, so re-issuing a byte-identical command whose result
  changed -- the shape of every "run the check, fix what it reports, run it
  again until it is green" loop -- is no longer judged a repeat. Before this,
  the guard fired on the round the check started passing and the run exited 1
  over work that had just succeeded.
- The stall guard now requires a streak of identical rounds rather than a
  single repeat, so a model that re-states its plan before acting on it, or
  retries a call whose result changed in a way the digest cannot see, is given
  room. A genuine stall still ends the turn well short of the round budget.
- A turn the loop abandons as a stall now reports a diagnosis naming the stall,
  not whatever the model happened to say last. The guard used to break with the
  model's own text still in the answer slot, and the result envelope copies
  that text into `result`, `error` and `errors[]` on a failed run -- so a
  caller reading `error` to find out why the run failed got a fragment of the
  model's narration.
- The result envelope's `errors: string[]` is now derived from the turn's typed
  terminal reason in every result builder (`--print --output-format json`, the
  stream-json session, and the resumed-turn path) instead of falling back to
  the answer text. Each entry leads with the reason's own name
  (`no_progress: ...`, `max_turns: ...`, `api_error: ...`), so a pipeline can
  match on it without parsing prose.

#### The interactive surface

- interactive: Ctrl+A, Ctrl+E, Ctrl+K, Ctrl+Y and Ctrl+Z now do what the
  keyboard table documents. Ctrl+A/Ctrl+E move to the start and end of the
  line, Ctrl+K deletes to the end of it, Ctrl+U/Ctrl+W/Ctrl+K store what they
  removed and Ctrl+Y pastes it back, and Ctrl+Z suspends the session to your
  shell and retakes the terminal on resume. zcode's transcript viewer moves
  from Ctrl+E to Ctrl+X Ctrl+T.
- interactive: raw mode now clears IEXTEN, so Ctrl+O and Ctrl+V reach zcode
  instead of being eaten by the terminal driver.
- interactive: Ctrl+O shows the detailed tool output the compact card offers
  ("... +42 lines"), and a second press collapses it again.
- interactive: Ctrl+B moves a running Bash tool call to the background; the
  session answers new prompts while it finishes, and the result tells the model
  where its output is going.
- interactive: backspace and the arrow keys move and delete one character
  rather than one byte, so emoji and CJK text are no longer torn.
- interactive: the `editorMode` setting is read, so `"editorMode": "vim"` turns
  vim-style prompt editing on.
- interactive: vim NORMAL mode works -- it was dispatching the wrong key for
  every keystroke and so appeared to ignore the keyboard.
- interactive: Up-arrow recall reaches prompts from earlier sessions, is no
  longer trapped by the command menu after recalling a slash command, and
  brings back a draft cleared with double Esc.
- `/memory` lists your CLAUDE.md and CLAUDE.local.md locations in both scopes;
  `/permissions` shows the configured rules without a subcommand.
- checkpoints: `/rewind` can restore code in a repository with no commits yet
  -- every checkpoint there used to delete itself silently.
- display: a `Write` tool call shows the content it wrote, like an `Edit` does.
- `/compact` now frees the context it summarised: the summary replaces the
  conversation instead of being sent alongside it.
- fix(repl): Ctrl+O collapses the detail it appended, on a full transcript too
  -- `UiTranscript` gains lifetime line positions and a consumed `LineSpan`;
  `truncateTail` removed; the expansion is dropped when a turn starts writing,
  in both render modes.
- fix(compaction): only `/compact` discards the conversation; an in-turn
  auto-compaction keeps the in-flight turn verbatim, and an unrecognised
  trigger falls back to keeping it.
- fix(repl): Ctrl+Z cannot park the session when nothing stopped it -- the wait
  also ends on a keypress at the handed-back terminal, which it consumes, and
  the session reports that it has no job control.
- test(repl): `repl_suspend.zig`'s tests reach the test binary at all -- they
  were silently uncollected because the module is only referenced from inside
  `runRepl`.

#### The hook output contract

- hooks: a `PostToolUse` hook's `updatedToolOutput` now replaces the tool
  result the model reads, instead of being dropped unparsed.
  `updatedMCPToolOutput` was parsed but had no consumer at all; it is now
  applied too, for MCP tools only, as its own documentation scopes it. A
  replacement value that does not match a documented output shape replaces
  nothing rather than being handed to the model as a JSON blob.
- hooks: a `SessionStart` hook's `initialUserMessage` now becomes the first
  turn of a `--print` run, with a typed prompt following as the next turn. It
  was never parsed, and the headless driver ran exactly one turn.
- hooks: a hook's `systemMessage` no longer reaches the model. It leaked twice
  -- a hook whose only output was `{"systemMessage":"..."}` had that raw JSON
  appended to the tool result, and every lifecycle hook's message was appended
  to history as a system turn. It now reaches the operator, as documented, on
  `--output-format stream-json` as a `system`/`info` line. A background hook's
  `systemMessage` still goes to Claude on the next turn, which is the
  documented reverse, and now actually does.
- hooks: `--include-hook-events` no longer emits a `hook_started` event for
  `Notification`, `SessionEnd`, `PreCompact` or `PostCompact`, the four events
  documented never to produce one. `hook_progress` is unaffected.
- hooks: an async hook's `additionalContext` now reaches the model in a
  headless run. A `-p` run is one turn, so a hook spawned by a tool call in
  round 1 had no delivery point before the run ended; background hooks are now
  drained at every round boundary. Underneath it, a background hook that
  printed its JSON and exited was not detected as finished on the poll that
  read its output, so a short run finalized it as cancelled and delivered
  nothing.
- hooks: a session that ran any background hook no longer leaks the
  pending-hook registry's backing store at exit.
- `src/core/hook_notice.zig`: `Emitter` gains a `fallback` listener defaulting
  to `writeToStderr`, so a hook's `systemMessage` is delivered in every front
  end rather than only under `--output-format stream-json`; `discard` added for
  tests and `resetForTest` parks the fallback on it; module header rewritten to
  say why this channel must not drop an unsubscribed note where
  `permission_events`/`hook_events` may.
- `src/core/async_hook_registry.zig`: `drainStdout` checks the runaway cap
  (`>=`, counting prefetched bytes) BEFORE each read instead of after a
  successful one, so an over-cap entry that goes silent returns `.overflow` at
  once instead of burning its whole `timeout_ns`; `childLikelyDone`/`collect`
  doc comments corrected to describe the real handling.
- `src/sdk/headless.zig`: `runTurn` remembers the resolved expansion in
  `grant_from` and arms `tools_grant`/`skill_mark` after a `SessionStart`
  hook's `initialUserMessage` turn has run, so the hook's turn is outside the
  command's allowed-tools grant; a command that expands to nothing but
  frontmatter arms nothing; `uninstallNoticeListener` and the install site
  documented as handing delivery to the stderr fallback.
- `src/agent_runtime.zig`: `ToolTrace` gains `audit_output` (owned, freed by
  `deinit`) holding the tool's own output when a hook replaced the
  model-facing text; `fireLifecycleHook`'s `systemMessage` comment corrected.
- `src/agent_tools.zig`: new `auditOutputOf` accessor used by both the fast and
  the telemetry-filtered `tool_invocation` payload builders; the `PostToolUse`
  replacement site now dupes `gate_output` into `trace.audit_output` and the
  false comment about what the trace/audit keep is corrected; the
  `PermissionRequest` test harness generalised with a `hook_event` field.
- `src/core/hooks_runtime_wire_test.zig`: the `PostToolUse` `systemMessage`
  test parks the notice fallback so the suite's stderr stays clean.

#### Settings keys, effort and the prompt cache

- `settings.json` `effortLevel` is read, so the level an administrator commits
  for a fleet reaches the request. `--effort` still overrides it for one
  session and `CLAUDE_CODE_EFFORT_LEVEL` overrides both. The key had no reader
  at all: zcode only parsed the TOML `reasoning_effort` spelling, so a
  camelCase value was validated and discarded and no `output_config.effort` key
  was written.
- `settings.json` `subagentPromptCacheTtl` is read, giving subagents, workflows
  and background requests the one-hour prompt cache without the main
  conversation paying the higher cache-write rate on every turn. It is rung 3
  of the documented chain -- below `FORCE_PROMPT_CACHING_5M` and
  `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL`, above a subagent's own
  `experimental.cacheTtl` and `ENABLE_PROMPT_CACHING_1H` -- which previously
  skipped straight from the environment variable to the frontmatter.
- `settings.json` `agent` is read, so a session starts as the named subagent
  with its system prompt, tool restrictions and model. `--agent` overrides it
  for one session. In an untrusted checkout a project or local file cannot set
  it: the name selects a definition that replaces the session's system prompt
  and can pin its model, so it waits for `zcode trust allow`.
- `CLAUDE_CODE_SUBAGENT_EFFORT` sets the effort level for subagents and
  workflow agents, leaving the main conversation at the level it was given. An
  agent definition's own `effort` field outranks it, a `maxEffortLevel` cap
  still binds, and forks and forked skills are exempt.
- `MAX_THINKING_TOKENS=0` now sends the Messages API's
  `thinking: {"type":"disabled"}` rather than omitting the parameter, which is
  what "disable thinking on the Anthropic API" asks for -- previously the
  variable's documented off switch left thinking enabled at the API's default.
  On Opus 5.5, Sonnet 5.5, Haiku 5.5 and the Fable models, where thinking
  cannot be turned off, both it and `alwaysThinkingEnabled: false` correctly
  send no `thinking` key at all. `CLAUDE_CODE_DISABLE_THINKING` still removes
  the parameter entirely for gateways that reject it.
- With thinking turned off, an effort level above `high` is sent as `high` on
  the models that reject the combination, instead of letting the API refuse the
  request. `/effort xhigh` plus `MAX_THINKING_TOKENS=0` on Opus 5 used to fail
  every turn.
- A session that has chosen no effort level now sends the model's own default
  effort (`high` on Opus 5, `medium` on the 5.5 models, `xhigh` on Opus 4.7)
  instead of no parameter -- the last step of the documented resolution order,
  which was unreachable. To send no effort level at all, export
  `CLAUDE_CODE_EFFORT_LEVEL=auto` (or `unset`); `/effort status` now says which
  of the two is happening.

#### Four documented gates

- fix(skills): an agent's or skill's `hooks:` frontmatter is read in the
  documented indented-YAML spelling, not only as a one-line JSON object.
  Written the documented way, the block parsed to nothing, so the hooks
  silently never fired even though the registration path (and its trust gate)
  was fully wired.
- fix(skills): a failed injected `` !`cmd` `` now aborts the entire invocation
  instead of leaving `[zcode: ... exited N]` where its output should have been.
  The body never reaches the model, the run makes no request and reports zero
  turns, and the abort names the command and carries its output. A timeout or a
  failure to spawn aborts the same way. A command one of zcode's own gates
  refused is unchanged -- it never ran, so it stays a bracketed note.
- fix(skills): exit code 1 from a search or comparison command stays a normal
  result whose output is injected, while exit 2 or higher fails even for those.
  The carveout list now holds all ten documented commands -- `grep`, `rg`,
  `egrep`, `fgrep`, `find`, `diff`, `test`, `[`, `git diff`, `git grep` --
  which also widens the Bash tool's own exit-code interpretation, previously
  missing four of them. `cmp`, `pgrep` and `jq -e` are excluded, as documented.
- fix(cli): `--bg` combined with `--print` is refused instead of silently
  ignored. `--bg` starts a background session to attach to later and `--print`
  never starts one, so the pair used to drop the flag, run the turn and exit 0.
- feat(mcp): `CLAUDE_CODE_MCP_ALLOWLIST_ENV=1` spawns stdio MCP servers with
  only a safe baseline environment (PATH, HOME, USER, SHELL, temp dir, locale,
  TERM) plus the server's own configured `env` and the CLAUDECODE/MCP markers,
  instead of handing them the whole shell environment. Inheritance remains the
  default; an unrecognised value keeps it, and the allowlist never degrades to
  inheritance on an error.
- `src/core/commands.zig`: add `renderRunFailable` -- the by-NAME overload three
  front ends needed (`zcode commands run`, the Command tool's `run`,
  `/command <name> <args>`); `renderRun` delegates with a null slot.
- `src/core/command_shell_refs.zig`: add
  `abortFallbackMessage(allocator, kind, name)` as the single home for the
  fallback abort wording, so eight call sites cannot drift into eight
  spellings; the three already-wired sites were moved onto it.
- `src/tools/misc.zig`: `commandAction` ("run") now renders through the failure
  slot and returns the abort as the TOOL RESULT. It previously handed the model
  `tool execution error: InjectedCommandFailed` -- the outcome the comment
  above `skillAction` says must not happen.
- `src/session_cmds.zig`: new `renderCommandForOneShot` /
  `renderSkillForOneShot` print the documented
  `Shell command failed for pattern "..."` line (with the command's own output)
  to an injected `err_writer` and re-raise, so the reason is testable without
  capturing process stderr.
- `src/main.zig`: `commands_run` and `skills_run` map
  `error.InjectedCommandFailed` to exit 1 instead of letting it reach
  `main(init) !void`, which printed the error NAME and a stack trace over the
  documented refusal.
- `src/repl_commands.zig`: new `RenderedBody` union plus `renderCommandBody` /
  `renderSkillBody`; `/command <name> <args>` and `/security-review` now show
  the abort reason instead of unwinding past the whole `/`-command handler, and
  record no skill usage on an abort.
- `src/agent_runtime.zig`: `runForkedSkill` takes a `shell_failure` slot and
  uses `renderRunFailable`, so a `context: fork` skill's abort reads
  identically to its inline twin's instead of
  `skill fork failed: InjectedCommandFailed`; the fork arm keeps its generic
  fallback for every other child-runtime failure.
- `src/core/slash_expansion.zig`: the two pre-existing `.aborted` arms now use
  the shared fallback helper.

#### Request weight and the context window

- fix(tools): the task-tracking tools (`TaskCreate`, `TaskGet`, `TaskUpdate`,
  `TaskList`, `TodoWrite`) are no longer advertised on a model the docs
  exclude. They are provided by default only on Opus 4.7, Sonnet 4.6, Haiku 4.5
  and earlier; on a newer model, and on a model id Claude Code cannot place
  (every gateway or self-hosted deployment name), they are left out. Opt back
  in with `CLAUDE_CODE_ENABLE_TODO_TOOLS=1`, by naming one of them in
  `--allowedTools`, or by listing them in `--tools`.
- perf(prompt): a `-p` turn on a model with no task-tracking tools sends 2,906
  fewer bytes of fixed preamble (47,317 -> 44,411 B, ~753 tokens), of which
  2,818 B is the four Task tool schemas that used to go out on every round.
- fix(prompt): the `# Using your tools` checklist bullet no longer names
  `TaskCreate` in a session whose request does not carry it, and the
  deferred-tool advisory's worked `ToolSearch` example is now the first name in
  its own list instead of a hardcoded `TaskCreate`.
- fix(context): the context window a model is ACTUALLY served with (vLLM's
  `max_model_len`, llama.cpp's `context_length`) is now discovered once at
  startup, not only on an interactive `/model` switch. A headless run against a
  262,144-token endpoint reported `contextWindow: 200000` and auto-compacted
  ~24% early. Only the providers whose `/v1/models` can report a served window
  are probed (no hosted-API run makes the call), the answer is disk-cached for
  an hour, and `ZCODE_DISABLE_CONTEXT_WINDOW_DISCOVERY=1` turns the probe off.
- fix(context-window): the startup `/v1/models` probe no longer calls six
  providers whose adapters cannot report a served window (`local`, `ollama`,
  `azure`, `azure-openai`, `groq`, `deepseek`). For those, the listing arrives
  with the authority bit clear, which `appendCatalogModel` refuses to let
  displace the configured number -- so the call provably could not change
  `cfg.model_context_window` and only added blocking startup latency.
- fix(context-window): the probe now carries its own 5-second deadline
  (`context_window.PROBE_TIMEOUT_MS`, travelling as
  `types.ProviderConfig.list_models_timeout_ms`) instead of inheriting the
  600,000 ms timeout floor that `providers/local.zig` and `openai.zig`'s
  compatible flavor put on a GENERATION. A host that silently drops packets
  could stall startup for ten minutes before the first turn; a `/v1/models` GET
  loads no weights and never needed that floor. `/model` and `zcode models` are
  unchanged -- they are user-initiated and may wait as long as a turn.
- docs(context-window): `providerReportsServedWindow`'s doc comment no longer
  claims the gate keeps discovery off every hosted-API run, which was false for
  `openai`, `groq` and `deepseek`. It now states the real rule (the adapters
  that can answer `.discovered_authoritative`) and why `openai` belongs on it.

#### Benchmark, build and CI

- `build.zig.zon`: version 0.12.95 -> 0.12.96.
- `bench/baseline.json` ratcheted from 567 to 591 ids and
  `bench/tui/baseline.json` from 51 to 65; nothing was removed from either.
- `scripts/ci/cli_smoke.sh`: the `--restricted` tool-set narrowing assertion
  pins one recognised model on both arms. The plain and locked arms
  deliberately resolve different models (the locked one must not honour the
  hostile project file's `pwned-model-id`), and with the task-tracking tools
  now model-gated an unplaceable id advertises four fewer tools, which hid the
  narrowing the assertion is about.

### Parity benchmark, round 16 (0.12.95)

Round 16 of the parity loop, seven lanes. The scripted suite gains two
scenarios (567 ids in `bench/reference_status.json`, reference 2.1.333 passing
every one) and the interactive tier grows from 25 to 66. The round makes an
agent definition's frontmatter reach the subagent it describes, makes a server
name survive the canonical MCP tool-name transform in both directions, applies
a `PermissionRequest` hook's `updatedPermissions`, fixes three documented
startup precedence decisions, and -- found by running the loop against a real
local model -- stops a tool result's stray byte from making an invalid request
body and stops a 4xx that cannot succeed on replay from being replayed. Every
item below is a zcode behaviour change unless its bullet names a benchmark, CI
or documentation file.

#### The agent definition surface reaches the subagent

- Subagent frontmatter now takes effect on the subagent it describes:
  `omitClaudeMd` starts a spawned subagent without the user, project and local
  CLAUDE.md files (a subdirectory's own CLAUDE.md and path-scoped rules still
  load when the subagent works with files there), and is still ignored for a
  main-session `--agent`.
- `skills:` in an agent definition now preloads each named skill's full body
  into the spawned subagent's opening context instead of printing a warning
  that the field has no effect. The body reaches only the child; the main
  conversation still sees descriptions only. Preloading injects the declared
  body verbatim and never expands a skill's `` !`cmd` `` shell references.
- `experimental.cacheTtl` in a subagent file now chooses the 5m/1h
  prompt-cache lifetime for that subagent's requests, at its documented place
  in the precedence chain: below `FORCE_PROMPT_CACHING_5M` and
  `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL`, above `ENABLE_PROMPT_CACHING_1H`.
  The main conversation's requests are untouched. A top-level `cacheTtl:` is
  still not read.
- An agent's `disallowedTools` entry written with a specifier, such as
  `Bash(git push *)`, now removes the whole tool, as documented. Fixed
  alongside it: an agent that declared only `disallowedTools` -- or
  `tools: "*"` plus a deny entry -- never had its advertised tool set filtered
  at all, so the tool stayed in the subagent's request and every call to it was
  permitted.
- A directory passed with `--add-dir` is now a discovery root for
  `.claude/skills` and `.claude/agents`, through the `project` setting source,
  with the project's own files winning a name collision. Its CLAUDE.md,
  `.claude/rules/`, hooks and settings still do not load, and
  `--setting-sources` excluding the project source excludes its skills and
  subagents too.
- Fixed: every subagent spawn leaked the agent-activation message, which
  ReleaseSafe printed on stderr where a stream-json consumer sees it.
- fix(agents): a subagent's `skills:` preload now honours both model-facing
  gates -- a skill hidden by `skillOverrides` (`off`/`user-invocable-only`) or
  by `disable-model-invocation: true` is skipped with a named warning instead
  of having its full body injected into the child's opening context. The
  decision goes through `core/skill_visibility.zig` with the `.model`
  audience, the same predicate the awareness listing and the `Skill` tool
  already use.
- fix(agents): `ToolVisibility.allows` asks `agents.restrictsTools`, so an
  agent that narrows its set with only `disallowedTools` -- or with
  `tools: ["*"]` plus a deny entry -- now has the deferred MCP tool-name list
  filtered and `ToolSearch` refuses to serve the denied tool's schema.
- fix(agents): the search-tool restore (arm 4 of `resolveSearchTools`) asks the
  same predicate, so a subagent that drops Bash through `disallowedTools` gets
  `Glob`/`Grep` back instead of neither.
- fix(agents): a skill's `agent:` fork is a subagent spawn. `omitClaudeMd`,
  `experimental.cacheTtl` and `skills:` are applied by the shared activation
  path for any runtime at depth > 0, so all three spawn paths pick them up and
  the `skills:` no-effect warning fires exactly where they do not.
- fix(agents): `tools` and `disallowedTools` read one grammar.
  `agents.toolEntryHead` is the single head-extraction helper for both lists
  and for the zero-tools admission gate, so `tools: Bash(git log *)` names
  `Bash` instead of launching the subagent with an empty advertised tool set
  and no refusal. The deny head stays deliberately wider so a malformed entry
  still subtracts its tool.
- bench: add
  `agent-skills-field-does-not-preload-a-skill-hidden-from-the-model`
  (reference 2.1.333 passes it); baseline ratcheted to 551,
  `reference_status.json` to 566 ids.

#### An MCP server name survives the canonical tool-name transform

- fix(mcp): a server whose configured name contains `__`, or a character the
  canonical tool-name scheme rewrites (`.`, a space), is reachable again.
  `mcp__<server>__<tool>` is built by a one-way transform, and dispatch tried
  to invert it by splitting at the first `__`, so a server configured as
  `reports__v2` was addressed as `reports` and one configured as `my.server`
  as `my_server` -- neither of which is a registry key. Every call to either
  failed with "MCP invoke failed for server <truncated>: ServerNotFound". The
  server and tool are now resolved by running the transform forward over the
  names the session holds (longest server claim wins), with the lexical split
  kept only as the fallback for a name no configured server claims.
- fix(mcp): a `__`-named or dotted server can no longer silently lose its
  declared `inputSchema` or its `_meta["anthropic/requiresUserInteraction"]`
  opt-in. Both were looked up under the un-invertible split name, so the schema
  was never marshalled and the annotation -- a documented tightening -- could
  never be found.
- fix(permissions): `deny: ["mcp__reports"]` now REMOVES the `reports__v2`
  server's tools from the request as well as refusing the calls. The removal
  seam had its own full-name-glob matcher, which the documented MCP
  server-level form is not, so the rule denied every call while leaving every
  one of those tools advertised. The removal pass now calls the call gate's own
  matcher, so one spelling means one thing in both halves. A glob-free
  deny/ask pattern is also read as a namespace prefix at the `__` boundary, so
  `mcp__reports` and `mcp__reports__v2` each cover every tool of the
  `reports__v2` server, as documented.
- fix(permissions): the bare `mcp__reports` and `mcp__reports__v2` no longer
  auto-approve the `reports__v2` server's tools. The documented asymmetry is
  that neither is an allow rule for that server (only the whole-name
  `mcp__reports__v2__*` is), while both are deny and ask rules for it. Telling
  the non-match from a match needs to know which server really provides the
  tool, so the MCP server-level allow form now consults the resolved server;
  with nothing resolved it reads the name exactly as before.

#### A `PermissionRequest` hook's `updatedPermissions`

- fix(hooks): a `PermissionRequest` hook's `updatedPermissions` entries are now
  applied, so an `allow` can pre-approve the following call instead of the hook
  being re-consulted for every one. `addRules` adds in-memory session rules,
  `setMode` switches the live permission mode, and `addDirectories` extends the
  session's working directories.
- fix(hooks): `updatedPermissions` is honoured for `behavior: "allow"` only --
  entries riding with a `deny`, with an unrecognised behavior, or on any other
  event's `decision` object are dropped, as are entries attached to an `allow`
  whose `updatedInput` a gate refuses.
- fix(hooks): a hook's `setMode` to `bypassPermissions` still answers to
  `--restricted` and `permissions.disableBypassPermissionsMode`, where the
  documented outcome is a no-op; an unrecognised `type`, `behavior`, `mode` or
  `destination` is skipped rather than widened, and `addDirectories` refuses a
  path that does not exist or that a write deny rule already covers.
- fix(permissions): an in-memory session rule (a hook's `addRules` with
  `destination: "session"`) is never written to `permissions/rules.tsv` and is
  no longer revoked by an unrelated slash command's turn ending --
  `truncateEphemeral` now takes back turn-scoped `allowed-tools` grants only.
- `src/agent_runtime.zig`: new pure
  `bypassAvailableAtLaunch(yolo_mode, allow_dangerously_skip_permissions, initial_mode)`
  predicate over the four documented launch conditions, with the contract
  quoted in its doc comment.
- `src/agent_runtime.zig`: new `AgentRuntime.bypass_available` field, latched
  once in `initInternal` from the launch inputs;
  `resolveInitialPermissionMode`'s call hoisted out of the constructor's struct
  literal because the mode seed and the latch both read it.
- `src/agent_runtime.zig`: `applySessionPermissionMode` now refuses a bypass
  mode name unless `bypass_available`, before delegating to `setApprovalMode`
  -- reported as skipped, not as an error.
- `src/agent_runtime.zig`: corrected the doc comment that claimed
  `setApprovalMode` 'already consults permission_rules.bypassBlock for all of
  that'; it now states which of the three documented no-op conditions is
  enforced where.
- `src/agent_runtime.zig`: three new tests -- the fail-closed case on a plain
  session (with the honoured-mode half asserted so the gate is not a freeze),
  the honoured case on a bypass-available session, and the pure predicate over
  all four conditions.
- `src/agent_runtime.zig`: `SkillGuardHarness.init` now delegates to a new
  `initWithYolo`, so only the bypass tests spell out the launch flag and no
  existing call site changed.
- `bench/scenarios/permissions/permission-request-hook-set-mode-bypass-is-a-no-op-without-launch-bypass/scenario.json`:
  new scenario, the mirror of the lane's accept-edits one (same hook shape,
  same two writes, only the mode differs).
- `bench/reference_status.json`: new id recorded as passing on reference
  2.1.333.
- `bench/baseline.json`: new id ratcheted in (553 -> 554).
- `docs/guides/hooks.md`: the `setMode` bullet now names the four launch
  conditions instead of implying `--restricted` and
  `disableBypassPermissionsMode` were the only no-op cases.

#### Three startup precedence decisions

- `DISABLE_AUTO_COMPACT` is now read. It is documented as an override *of* the
  `autoCompactEnabled` setting -- "Set to 1 to disable automatic compaction ...
  Overrides the autoCompactEnabled setting" -- so it beats a settings file that
  turns the key explicitly on, not only one that turns it off. The decision is
  resolved once (`autocompact_threshold.sessionAutoCompactEnabled`, folded into
  the Config after the settings `env` block is applied) so the per-turn path,
  the reported-usage trigger, the "Context low" footer and `/context` cannot
  disagree; the absolute threshold collapses to its "do not compact" zero as
  well. `/compact` and a model-requested compaction are unaffected.
- `CLAUDE_CODE_AUTO_COMPACT_WINDOW` now outranks `--autocompact` and
  `/autocompact`, which is the documented order: "the variable takes precedence
  over the command, the flag, and the autoCompactWindow setting". The flag used
  to ship its value by writing the in-process override map under the variable's
  own name, and env reads consult that map before the real environment, so the
  flag impersonated the variable and an operator's real window was
  unreachable. The flag and the command now carry their own key one rung below
  it, and `--autocompact auto` / `/autocompact auto` withdraw this run's
  request instead of silencing a variable that is not the session's to reset.
  The flag still wins over the `autoCompactWindow` setting.
- `/autocompact` now reports the window actually in force rather than echoing
  back a request that lost to the environment variable.
- A `-p` session run as a custom agent that carries its own prompt now starts
  without the git status snapshot, as documented: "if you run the session with
  `-p` as a custom agent that has its own prompt, it also starts without the
  git status snapshot". An agent's prompt travels separately from
  `--system-prompt`, so the `includeGitInstructions` gate had not been counting
  it as a replaced prompt. An interactive `--agent` REPL keeps its snapshot,
  and `--append-system-prompt` remains the documented way to add instructions
  and keep it.
- A compaction no longer leaks the summarizer response's text, reasoning pair
  and native tool-call JSON. `compaction.llmCompact` released only the raw
  body, on a comment that claimed the text pointed into it; in a debug build
  the leak printed a `SafeAllocator: leaked` block on the stderr a `-p`
  pipeline reads.

#### A valid request body, and a retry policy that respects the server

- **A tool result's stray byte no longer makes an invalid request.** A tool's
  output is arbitrary bytes, and nothing between a tool's stdout and the socket
  guaranteed valid UTF-8. `std.json.fmt` does not serialise a `[]const u8` that
  is not valid UTF-8 as a string -- it emits a JSON array of byte integers, so
  `A\xe6B` went out as `[65,230,66]` and an OpenAI-shaped server answered
  `1 validation error for ValidatorIterator / 0 / Input should be a valid
  dictionary [type=dict_type, input_value=36, input_type=int]`: HTTP 400, turn
  dead, the number in the message being the first byte of the tool result. One
  `printf 'A\xe6B\n'` reproduces it; so does `cat -et` on a file with a
  Japanese cell, because BSD meta-notation splits the multibyte sequence. New
  `core/json_text.zig` is now the single JSON-text encoder for everything that
  reaches a request body: always valid JSON, always valid UTF-8, surrounding
  text carried through unchanged, and one visible U+FFFD per byte that cannot
  be part of a valid scalar -- never a silent drop, so the model can see that
  something was unrepresentable instead of reading a shortened file.
  Truncations, UTF-8-encoded lone surrogates, over-long encodings and anything
  above U+10FFFF are all covered; NUL and the other C0 controls are
  deliberately not touched, because `\u0000` is legal JSON and a NUL-delimited
  tool output has to survive. Every request-body writer goes through it: the
  Anthropic-shaped blocks in `core/wire_protocol.zig` (which carried the
  identical latent defect), the OpenAI-shaped renderer in
  `providers/common.zig`, and all eight adapters.
- **The second failure mode in the same place:**
  `std.json.Stringify.encodeJsonStringChars`, which the hand-rolled
  multi-block writers used, escapes the JSON specials and the C0 controls
  correctly but passes every byte at or above 0x80 through raw -- a
  syntactically fine JSON string whose bytes are not valid UTF-8, which
  RFC 8259 §8.1 forbids and a strict server, a tokenizer or a chat template
  rejects just as hard. Same fix, same place.
- **A `tool_result` event no longer disappears from the stream-json stream.**
  `sdk/output.zig`'s `writeJsonString` -- the one chokepoint for all 98
  stream-json string emissions -- had the same gap, so one stray byte in a tool
  result produced a line that is not valid UTF-8 and therefore not valid JSON.
  `sdk/stdout_guard.zig` did its job and diverted it, and the run then reported
  "1 line(s) were not valid NDJSON ... the stream is incomplete. This is a
  zcode bug", exited 1, and the host lost the whole event although the tool had
  succeeded. `core/streaming_chunks.zig` had the `std.json.fmt` variant of the
  same bug, which matters because a provider's SSE frame can split a multibyte
  sequence across two `text_delta`s.
- **A 4xx that cannot succeed on replay is no longer replayed.** On the HTTP
  400 above, zcode retried twice with a byte-identical body -- three identical
  92 KiB POSTs -- and then died of the same 400 it started with, with the
  server's explanation in the response body the whole time.
  `error.HttpStatusCode` sat in `agent_history.isRetriableProviderError` beside
  the genuinely transient classes, but it is reached only for a 4xx that is
  nothing else: every transient 4xx already has its own class ahead of the
  fallthrough (408, 409, 429), a 5xx is `HttpTransport`, and the two
  recoverable 400s are peeled off and handled by *changing* the request -- a
  prompt-too-long drives reactive compaction, a `max_tokens` overflow lowers
  the output cap. So what was left behind that entry was exactly the class that
  must be surfaced, and it now is, on the first response.
- **The server's own error message now reaches the user on a vLLM-shaped 400.**
  `apiErrorDetail` learnt the top-level `{"message": ...}` / `{"detail": ...}`
  envelope an OpenAI-compatible server sends; it used to recognise only
  `{"error": {"message": ...}}` and fall through to dumping the raw body,
  leaving the one sentence that mattered buried in JSON punctuation.
- **`retry-after` is now honoured by every provider, not just Anthropic.** The
  seven OpenAI-shaped adapters ignored `retry-after` and
  `anthropic-ratelimit-unified-reset` entirely, so a 429 that said "come back
  in 4 seconds" was retried after 100ms; `local`/`ollama` was on a different
  base schedule again (1s/2s/4s). `x-should-retry` was likewise consulted only
  by Anthropic's loop. One shared `common.adapterRetryDelayMs` now computes
  every adapter's wait: a wait the server asked for wins and is obeyed to the
  millisecond, otherwise the jittered exponential schedule applies, and either
  way it is clamped so a hostile `retry-after: 86400` cannot park the turn for
  a day.
- **The turn-level retry loop now jitters its backoff.** It waited
  `attempt * 300` ms exactly, so every client that failed on the same provider
  hiccup came back on the same millisecond -- the retry storm the backoff
  exists to prevent. It now spreads the computed wait by up to +25%, the same
  policy the adapter layer already used, and only ever upward, so the computed
  schedule stays the floor. A wait the server asked for is never padded: that
  is an instruction, not a guess.
- fix(sdk): a tool_use block's `input` is now emitted through
  `core/json_text.writeRawJsonUtf8` instead of being spliced raw, so a tool
  call whose arguments carry an invalid UTF-8 byte (a provider SSE frame that
  split a multibyte sequence across two `input_json_delta`s, or a path a
  previous tool mangled) can no longer produce a stream-json line that
  `sdk/stdout_guard.zig` diverts and the run fails on. The substitution stays
  inside the string literal, so `input` remains a JSON object and a valid
  multibyte argument is unchanged.
- fix(providers): the inbound error-response header stash is now per transport
  attempt, not per top-level call. An attempt that got no HTTP response at all
  (connection refused, connection timed out, curl failed to spawn) was being
  judged by the previous attempt's headers: a stale `x-should-retry: false`
  aborted the retry loop on a genuinely retriable transport fault, and a stale
  `retry-after: 60` replaced that attempt's 100-200ms backoff with the
  one-minute ceiling. `beginAttempt` clears the headers alongside the
  per-attempt status, which fixes all eight adapters' `send` loops and the
  turn-level loop in `agent_history.callWithAdapter` at once.

#### Input-token weight across turns

- Fixed: a tool result now reaches the model once per request instead of twice.
  `[WORKING_CONTEXT]`'s recent-tool-outcomes list re-rendered each recent tool
  call's full output as text beside the native tool-result block carrying the
  same bytes, and re-sent it on every later round of the turn. The list now
  keeps each call's tool name, arguments, approval state and risk tier and
  points at the result block for the output, except after a compaction or a
  Stop-hook continuation, where it is the only copy left and is rendered in
  full. Measured over three live tasks: 60% fewer bytes in that block.
- Fixed: the `[shell_result]` line that ends every shell result no longer
  spells out seven flags at their default value, which were 176 of its 331
  bytes. The verdict every reader needs -- sandbox profile and status, exit
  code, termination and the return-code interpretation -- is unchanged, and any
  field that is not at its default is still written, including the output cap,
  which now appears beside the truncation it explains rather than on every
  result. 69% fewer envelope bytes.
- Fixed: a `--print` run no longer advertises `AskUserQuestion`, which nobody
  can answer there, and no longer carries the prompt text that told the model
  to call it -- text that contradicted the same request's own note that the
  user cannot answer questions mid-task. The guidance around it is kept in
  every case, with the headless route being to state the blocker, or the
  assumption, instead of asking. An interactive session is unchanged. 1.9 KB
  less per round.
- `src/agent_runtime.zig`: added
  `AgentRuntime.wireForWorkingContext(conv, restart_pending)` -- returns null
  when a wire restart is pending, so `[WORKING_CONTEXT]` never elides a tool
  output against a conversation that is about to be reset.
- `src/agent_runtime.zig:3773`: the `buildWorkingContext` call now passes
  `.wire = wireForWorkingContext(&wire_conv, wire_restart_pending)` instead of
  `.wire = &wire_conv`.
- `src/agent_runtime.zig:3937`: comment at the `wire_conv.reset()` site now
  records that the render above already subtracted the same flag.
- `src/agent_runtime.zig`: new regression test "bench-r16: a pending wire
  restart stops the elision before the reset runs" -- models the runtime order
  (conversation intact, restart pending) and also asserts the elision still
  fires when no restart is pending.
- `src/agent_runtime.zig`: corrected the misleading comment on "bench-r16: an
  outcome the request does NOT carry keeps its full output", which resets
  before asking and so does not model the compaction/Stop-hook ordering it
  claimed to cover.

#### The interactive tier grows to 66 scenarios

- bench/tui: the interactive parity tier grows from 25 to 66 scenarios,
  covering the rest of the documented interactive surface: the readline editing
  keys and the cursor (Ctrl-A/Ctrl-E, Ctrl-K, Ctrl-U with Ctrl-Y, Ctrl-W's
  documented delete-back-to-whitespace, arrow-key editing mid-line), a wrapped
  320-character line, backspace over emoji and wide CJK text, Ctrl-L, Ctrl-O,
  Ctrl-B, Ctrl-Z with SIGCONT, Esc-Esc on a non-empty prompt, command history
  across /clear, vim editing mode (NORMAL then I, and dd), the locally answered
  commands /context /config /status /memory /permissions /agents /resume /mcp
  /terminal-setup, the ones that ask the model /compact /init /review, /export
  to a named file, /add-dir followed by a read outside the working directory, a
  custom slash command with arguments, a custom status line command, a custom
  output style, a SessionStart hook's context and a PreToolUse hook's denial
  inside a session, an MCP server both listed and called, the rewind menu's
  restore-code action, a prompt queued while a turn streams, 200x60 and 20x10
  terminals, and SIGTERM and SIGHUP. Reference claude 2.1.333 passes all 66;
  zcode passes 54, so the interactive parity score is 54/66 = 82%.
- bench/tui/spec.py: expand {PLACEHOLDER} tokens in object KEYS as well as
  values, which is what bench/scenario.py has always done. setup.files is keyed
  by path, so a scenario writing {COMMANDS_DIR}/x.md names the file only in the
  key -- and used to get a directory literally called "{COMMANDS_DIR}" under
  the work dir, with the CLI never seeing the file. Such a scenario failed
  against both CLIs and read as a product gap.
- bench/tui: two more adapter-answered steps, rewind_restore_code and
  directory_trust_allow, so a scenario says "restore the code" or "yes, add
  it" and bench/tui/clis.py spells it per CLI. An answer sequence entry may now
  be "type:<text>" for a numbered option list or a single-key yes/no question,
  and an empty sequence is how a CLI that asks nothing answers one. ctrl-y
  added to ptysession.KEYS.
- bench/tui/baseline.json is now the intersection of three consecutive full
  runs rather than the result of any single one, so a scenario that passes only
  sometimes cannot enter the ratchet. Four consecutive local runs on x86_64
  macOS were identical (54/66, the same twelve failures each time).
- bench/tui/README.md, bench/README.md and the parity-bench-tui CI job comment:
  refreshed for the new score and the twelve zcode gaps, with the first-draft
  mistakes that calibration caught (an unanswered dialog, an assertion on
  behaviour the docs do not promise, a precondition that was really the
  subject) and the documented behaviour still uncovered (Ctrl-R, every
  Option/Alt binding, the Tab completer, Ctrl-S, a permission prompt's "don't
  ask again" arm, image paste).
- Twelve interactive divergences are now pinned by a failing scenario each:
  /compact summarises nothing and frees no context; /memory and /permissions
  answer about something else entirely; /rewind keeps no file checkpoints, so a
  model edit cannot be restored; Up-arrow recall does not cross /clear; an
  Esc-Esc-cleared draft does not come back; Ctrl-K and Ctrl-Y do nothing,
  Ctrl-A is dropped and Ctrl-E opens the transcript; backspace over a
  three-byte CJK character removes one byte and leaves broken UTF-8; and the
  `editorMode: vim` setting is ignored.
- bench/tui/scenarios/ctrl-b-backgrounds-a-running-bash-command.json -- split
  start/done markers, a real third prompt submitted while the command runs,
  request_marker + request_count min 3, expect_no_file ordering checks.
- bench/tui/scenarios/ctrl-o-toggles-the-transcript-and-returns.json -- a
  41-line fixture read by Bash whose last-line marker the command text never
  names; absent on the compact screen, present after Ctrl-O, gone after the
  second press.
- bench/tui/scenarios/ctrl-z-suspends-and-sigcont-restores-the-session.json --
  expect_termios at three points (raw while live, echo/canonical/signals
  restored while suspended, raw again after SIGCONT); notes record why state T
  is unobservable here.
- bench/tui/scenarios/slash-resume-picker-is-local-and-dismissible.json --
  dismiss, reopen, pick the row, then assert the next request's message history
  carries the earlier session's planted prompt.
- bench/tui/scenarios/slash-{config,status,terminal-setup,agents,context}-is-answered-locally.json
  -- declared scored:false with an unscored_reason; the notes that claimed they
  check recognition are corrected and each records the discriminator that was
  looked for.
- bench/tui/spec.py -- expect_file / expect_no_file / expect_termios step ops;
  scored + unscored_reason fields, with validate() rejecting either without the
  other.
- bench/tui/runner.py -- the three new step ops; parity_score excludes unscored
  scenarios and reports them; the runner prints the unscored ids and --list
  marks them.
- bench/tui/selftest.py -- a case asserting every step op is both driven by the
  runner and documented in the README (and that spec.ASSERT_TYPES and
  checks.CHECKS agree both ways), and a case for the scored/unscored_reason
  rule.
- bench/tui/baseline.json -- ctrl-b, ctrl-o and ctrl-z removed: with a real
  oracle each now fails on zcode (reason in the commit message).
- bench/tui/reference_status.json -- regenerated from a full reference run
  (66/66 at claude 2.1.333).
- bench/tui/README.md -- scoring restated as 46/61 = 75% of scored scenarios
  (51/66 overall), the three new zcode findings added to the divergence table,
  the scored/unscored contract, the new step ops, the orphaned-process-group
  limitation, and a new 'break the thing under test' step when adding a
  scenario.
- .github/workflows/ci.yml -- bench/tui/selftest.py is now a gate of its own in
  the parity-bench-tui job.

#### Integration

- `src/providers/retry_policy_tests.zig`: both loopback stand-ins now wake
  their serving thread with a connection before joining it, and close the
  listener only afterwards. Closing a listening socket is not a portable way
  to wake a thread parked in `accept`: on macOS the blocked call returns an
  error, but on Linux `close(2)` on an fd another thread is parked in leaves
  that thread parked, so `zig build test` hung in `stop()` right after the
  first new test's 400 and the ubuntu-latest job was cancelled 16 minutes
  later. The wake-up connection is dropped without being recorded, validated
  or answered, so no test's request count or body assertions change. No
  production code was involved -- this was the test harness's own teardown.

### Parity benchmark, round 15 (0.12.94)

Round 15 of the parity loop, six lanes. The scripted suite gains one scenario
(527 ids in `bench/reference_status.json`, reference 2.1.333 passing it).
Alongside the parity work this round makes the tool layer usable by a real
model (Read's token budget, the search-tool ban, heredoc bodies, `ToolSearch`
disclosure), fires the compaction / config / denial hook lifecycle events that
were unreachable, refuses unusable startup inputs before a request is billed,
gets a mid-turn system directive onto the wire, puts the effort level on the
Anthropic request behind a cap, and accepts the documented `--agents` file
form. Every item below is a zcode behaviour change unless its bullet names a
benchmark, CI or documentation file.

#### The tool layer a real model actually drives

- Read now honours `CLAUDE_CODE_FILE_READ_MAX_OUTPUT_TOKENS` alongside
  `ZCODE_FILE_READ_MAX_TOKENS`, and a read over the token budget returns the
  head of the window with a paging note instead of failing the whole call --
  the same thing the byte cap beside it already did.
- The Bash tool no longer refuses `grep`/`rg`/`egrep`/`fgrep`/`find` and steer
  at `Grep`/`Glob` in a session that does not advertise them, which is the
  documented default on macOS, Linux and WSL. The refusal still stands wherever
  those tools are in the tool set.
- A newline now separates Bash command segments, so a leading `#` comment line
  no longer hides the rest of a command from the per-segment checks, and a
  refusal names the one segment it is about so a compound command's other work
  is not lost with it.
- `ToolSearch` now records the schemas it disclosed and the next request's
  `tools` array carries them, so a tool whose schema was just loaded is
  actually callable on an OpenAI-shaped provider instead of coming back as
  plain text.
- A `run_in_background` Bash command that redirects a stream to a file of its
  own, or carries a bare `&`, is refused with a one-line reason instead of
  started with a `[background_output=...]` path that would stay empty.
- `Bash(find:*)` no longer pre-approves a `find` carrying `-exec`, `-delete`,
  `-rm`, `-fprint`, `-files0-from` or an unquoted glob, as the permissions
  reference's "Exec wrappers and find actions" requires. An exact rule naming
  the action still covers it.
- `src/tools/bash_security.zig`: SegmentIterator is heredoc-aware -- a
  `<<`/`<<-` operator's delimiter word is recorded and the body is skipped up
  to its terminator line, so body lines are no longer treated as command
  segments by checkInteractiveCommands / checkBannedCommands /
  checkDiscouragedCommands.
- `src/tools/bash_security.zig`: new `parseHeredocOperator` +
  `isHeredocDelimiterBreak` -- reads bare / 'quoted' / "quoted" / \escaped
  delimiters, stops the unquoted delimiter word at a shell metacharacter so
  `cat <<EOF | wc -l` still splits on the pipe, and refuses `<<<`
  (here-string) including when scanned from its second `<`.
- `src/tools/bash_security.zig`: new `SegmentIterator.skipHeredocBodies` --
  consumes each pending body in order, handles `<<-` tab-stripped terminator
  lines and CRLF, and fails closed (skips nothing) on an unterminated heredoc,
  an unreadable delimiter, an arithmetic `<<`, or more than 8 heredocs on one
  line.
- `src/tools/bash_security.zig`: documented the constraint on
  `separatorLength`'s newline split and the heredoc case it created, with the
  concrete false refusal as the example.
- `src/tools/bash_security.zig`: two new tests -- "bench-r15 r2:
  SegmentIterator skips heredoc bodies and nothing else" (14 segment-level
  cases) and "bench-r15 r2: a heredoc body is inline data, not command
  segments" (analyzer level, including that the command before the operator and
  after the terminator are still inspected, and that destructive/exfiltration
  gates still fire inside a body).
- `bench/scenarios/bash-tool/bash-heredoc-body-is-not-a-command/scenario.json`:
  new black-box scenario -- release notes written through
  `cat > NOTES.md <<'EOF'` whose six body lines begin
  more/less/man/top/watch/vi, asserted on the file's exact bytes.
- `bench/reference_status.json`: records that the reference CLI (2.1.333)
  passes the new scenario.
- `bench/baseline.json`: adds bash-heredoc-body-is-not-a-command
  (526 -> 527 ids).

#### The hook lifecycle events that fire from the agent loop

- fix(hooks): auto-compaction now fires PreCompact, SessionStart(compact) and
  PostCompact when the provider-reported context usage reaches the auto-compact
  window. Previously the hook-firing compaction path was reachable only from
  `/compact` or a model-emitted control action, while the per-turn path that
  actually ran decided from locally estimated history tokens and fired nothing
  -- so `autoCompactWindow` could be far exceeded without either compaction
  event ever running. A PreCompact `exit 2` still skips the proactive
  compaction and leaves the turn running uncompacted.
- fix(hooks): PostCompact now ships its two documented fields, `trigger` and
  `compact_summary`, and its `manual`/`auto` matcher can select a hook group --
  previously the event carried neither field and no concrete matcher could ever
  match it.
- fix(hooks): ConfigChange now fires when anything rewrites
  `.claude/settings.json`, `.claude/settings.local.json` or the user settings
  file mid-session. The session's filesystem watcher starts for a configured
  ConfigChange hook, not only for a FileChanged matcher, so a `Bash` command, a
  `git pull` or an outside editor is reported with `source` and `file_path`
  instead of only zcode's own `/config set`.
- fix(hooks): PermissionDenied is scoped to an auto-mode denial as documented,
  and no longer fires for a deny rule, a `PreToolUse`/`PermissionRequest` hook
  block, or a declined permission dialog -- a fleet's audit log was recording a
  rules denial as an auto-mode classifier verdict. Every refusal is still
  reported: the call stays denied, the stream-json `permission_denied` messages
  and the result envelope's `permission_denials` list are unchanged.
- `src/core/autocompact_threshold.zig`: new `AutoCompactLatch`
  (decided_response, fired_occupancy, decide(), reset()) holding the
  reported-usage trigger's between-responses state -- the one-decision-per-response
  latch plus a runaway breaker that refuses another compaction until the
  provider's reported occupancy has actually come down, disarms when the
  session drops back inside the window, and resets on /clear. Five hermetic
  tests.
- `src/agent_runtime.zig`: replaced the `auto_compact_decided_response: usize`
  field with `auto_compact_latch: AutoCompactLatch`;
  `autoCompactDueFromReportedUsage` now keeps only the `auto_compact_enabled`
  config gate and delegates the rest to the latch.
- `src/agent_runtime.zig`: `forceCompactionWithInstructions` no longer sets
  `last_forced_compaction_applied = true` before the compaction; it captures
  `agent_history.forceCompaction`'s returned outcome, sets the flag from it,
  and returns early on a no-op so SessionStart(compact), PostCompact,
  `restorePostCompactFiles` and `suppress_compact_warning` do not run for a
  compaction that rewrote nothing. Field doc comment corrected.
- `src/agent_history.zig`: `forceCompaction` returns `!bool` -- false when
  `maybeCompact` reported nothing to collapse (no snapshot swap, no boundary
  marker), true once the marker is appended. Doc comment added; the existing
  compact_boundary test now asserts the returned flag.
- `src/repl_commands.zig`: `handleClearConversation` resets
  `runtime.auto_compact_latch`, since the reported-usage counters are not
  cleared there.

#### Startup refusals, the temp directory, and the stream's state contract

- fix(settings): `--settings` pointing at a device, FIFO or socket is refused
  by name (`Error: Cannot use settings file (Not a regular file (device, FIFO,
  or socket)): <path>`) instead of read as an empty object -- a character
  device stats as size 0, so the bounded read returned no bytes and the
  whitespace-only branch silently substituted `{}`.
- fix(settings): a `--settings` value that is present but unusable now exits
  non-zero at startup (`ensureFlagSourceReadable`, the sibling of the
  managed-settings gate) instead of being swallowed by every consumer and
  starting the session permissively.
- feat(config): `CLAUDE_CODE_TMPDIR` picks the temp root for zcode's own temp
  files, and the documented temp-directory safety check creates
  `<root>/claude-<uid>` and refuses to start the session (stderr + exit 1) when
  the entry there is not a directory, is reachable by other users, cannot be
  entered, or cannot be created.
- feat(headless): `CLAUDE_CODE_STARTUP_FAILURE_RESULTS=1` makes a
  `--output-format stream-json` run also write the documented
  `error_during_execution` result before exiting, carrying
  `startup_failure_reason`, zeroed totals and the failure message in `errors`.
- fix(headless): a whitespace-only prompt in non-interactive mode is refused
  with `Error: Input contained only whitespace.` and a non-zero exit, making
  zero model requests, instead of being sent and billed a 400.
- feat(headless): `CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS=1` adds
  `system`/`session_state_changed` messages (`running` and `idle`, with `uuid`
  and `session_id`) to a stream-json run, so a host can tell "still working"
  from "waiting for you" without parsing partial deltas.
- fix(agent): a turn the loop abandons after the model re-issues an identical
  tool call reports `error_during_execution` and exits non-zero instead of
  `subtype: "success"` and exit 0; a turn that also ran out of rounds still
  reports the more specific `max_turns`.
- `src/core/temp_dir.zig`: new `ensurePrivateDir(allocator)` -- creates
  `<root>/claude-<uid>` at 0700 and returns it; documented as the single entry
  point every temp writer uses, because `ensureUsable` checks exactly that
  path.
- `src/core/temp_dir.zig`: both stats of the `claude-<uid>` entry now use
  `.{ .follow_symlinks = false }`, so a planted symlink is refused as
  `TempDirNotDirectory` whatever it points at, and the mode verdicts come from
  the entry instead of the link's target.
- `src/core/temp_dir.zig`: the operator-supplied root keeps its follow-symlinks
  stat on purpose (macOS `/tmp -> /private/tmp`), now stated in a comment
  instead of implying symlink detection there; `Error.TempDirNotDirectory`'s
  doc comment says which entry gets the lstat.
- `src/core/temp_dir.zig`: comment at the `mode & 0o077` check records why it
  stays a hard refusal now that the API-key-bearing curl config lives in the
  directory, and names `CLAUDE_CODE_TMPDIR` as the way out on a filesystem that
  cannot carry POSIX modes.
- `src/providers/common.zig`: `uniqueTempPath` builds under `ensurePrivateDir`
  instead of `root()` -- the curl config, request body and header dump all move
  into the checked directory.
- `src/session_cmds.zig`: extracted `shareDownloadDirPath(allocator, nonce)`
  (under `ensurePrivateDir`) out of `writeTempBundle`, which also makes the
  path testable.
- `src/cli/repl_image_paste.zig`: `imagePasteDir` joins
  `zcode-pasted-images` under the private dir; the segment `repl_attachments`
  keys image classification off is preserved.
- `src/cli/repl_prompt_editor.zig`: extracted
  `promptDraftPath(allocator, attempt)` under the private dir out of
  `editPromptInExternalEditor`.
- Tests added (red first): symlink-to-a-user-owned-0700-directory planted at
  the private path must refuse; `ensurePrivateDir` creates at 0700 and is
  idempotent; one test per writer pinning its path under `privateDirPath`
  rather than `root()`.

#### A mid-turn directive reaches the wire, and a give-up is not a success

- Fix: a mid-turn system directive now reaches the model. The empty-response
  retry nudge, the read-only stall guard, the tools-disabled directive, a
  mode-switch instruction and the structured-output corrective message were
  appended as `.system` history turns, which no request renders -- the packet's
  `[HISTORY]` region sits above the static boundary (so `roundDelta` cuts it)
  and every adapter sends `wire_messages`, not `request.history`. The
  empty-response retry therefore re-sent a byte-identical request: observed
  live as five 68406-byte bodies with an identical message list, four wasted
  round trips and ~14s. The turn loop now tracks how much of the history the
  wire conversation carries and drains the unsent `.system` turns into the
  round's user message under a `[SYSTEM_DIRECTIVE]` header. The fix is in the
  agent loop, not one dialect's renderer, so it holds on the Anthropic path too
  -- neither API's message array has a `system` role.
- Fix: a turn that gives up because the model produced no output now reports
  `subtype: error_during_execution`, `stop_reason: "error"`, `is_error: true`
  and exits non-zero, instead of `subtype: success` / exit 0 with "The model
  returned no output after several attempts..." sitting where the answer
  belongs. Covers both exhausted-retry exits and a reasoning-only round (new
  `TerminalReason.empty_model_output`, mapped in `mapTerminalReason`). A turn
  that recovers on a retry still completes as a success.
- Fix: the reasoning extractor reads the bare `reasoning` field as well as
  `reasoning_content`, at every site that reads one. Against a server using
  that spelling (OpenRouter, some vLLM builds), a round that streamed
  `delta.reasoning` and then stopped on a tool-call stop token with zero
  content looked like a round that produced literally nothing, so zcode ran
  four pointless empty-response retries and printed the misleading "usually
  transient -- re-run or rephrase" message instead of the accurate "produced
  internal reasoning but no visible answer" diagnostic that exists to pre-empt
  exactly that. The first non-empty spelling wins rather than both being
  concatenated, and a non-string `reasoning` (the Responses-API dialect spells
  it as an object) is ignored.
- Internal: `providers/common.writeWireMessagesAsOpenAi` is audited and
  documented -- it renders all four `wire_protocol.ContentBlock` kinds, and the
  reason it does not read `request.history` now sits beside it, with a pointer
  to where the mid-turn-directive fix lives, so the next reader does not patch
  the renderer for a loss that is not there.
- Internal: the mock provider records the `wire_messages` of the request it was
  last asked to answer (`lastWireTextForTest` / `requestCountForTest` /
  `resetWireRecordForTest`), so a test can assert on what zcode SENDS. Without
  it, a retry that re-sent a byte-identical body passed every test in the tree
  -- the nudge was in the history the whole time, so no history assertion could
  tell the two apart.
- `src/agent_runtime.zig`: added WIRE_ROUND_DIRECTIVE_TAG and
  WIRE_MODE_INSTRUCTION_TAG volatile blocks; added
  `AgentRuntime.wire_round_directives` (uuid marks, freed in deinit, cleared at
  turn start/end and after each drain); `pendingWireDirectives` now returns
  `WireDirectives{cumulative, this_round}` and skips mode instructions; added
  appendRoundDirective / isRoundDirective / clearRoundDirectiveMarks /
  renderWireDirective.
- `src/agent_runtime.zig`: converted 24 per-round directive sites (read-only
  stall guard, tools-disabled, structured-output corrective, all four
  empty-retry nudges, truncation continue, question stall, textual-tool-call
  and tool-call-required reprompts, continue-requested, auto-continue, timed
  progress, background task, action contract, verification, read-only stall
  block/loop, failed-action retries) from `appendHistoryTurn(.system, ...)` to
  `appendRoundDirective`.
- `src/agent_runtime.zig`: the send site appends only the cumulative block and
  installs the round directive + live mode instruction as volatile blocks after
  the round delta, both unconditionally so an empty value removes the previous
  round's copy.
- `src/agent_runtime.zig`: the reasoning-only arm now retries within
  `max_auto_continuations` with REASONING_ONLY_RETRY_NUDGE before falling to
  `.empty_model_output` with the accurate diagnostic;
  `TerminalReason.empty_model_output` doc updated to say it is only set after
  the budget is spent.
- `src/agent_tools.zig`: added `isModeInstruction` + its unit test.
- `src/sdk/headless.zig`: `mapTerminalReason` comment updated for the new
  precondition.
- `src/core/hooks_runtime_wire_test.zig`: two new loop tests; the r1
  "reported, not retried" test rewritten as the exhaustion case.

#### The effort level on the wire, and a cap that narrows a session

- Added: `--effort xhigh` and `--effort ultracode` are now their own levels
  instead of degrading to `max`, and the level a session runs at reaches the
  Anthropic request as the documented `output_config.effort` parameter (gated
  on the model having effort levels, and lowered to the highest level the model
  supports at or below the one asked for).
- Added: the `maxEffortLevel` setting (settings.json `maxEffortLevel`,
  config.toml `max_effort_level`) caps a session's effort level. A higher
  `--effort`, `/effort`, `CLAUDE_CODE_EFFORT_LEVEL` or persisted level runs at
  the cap instead of being refused, levels above the cap leave the `/effort`
  picker, the lowest cap across settings scopes applies, `max` is the no-cap
  exemption, and a plain-text `--print` run above the cap warns on stderr
  naming the requested and applied levels (the debug log in every other run
  shape).
- Fixed: `CLAUDE_CODE_EXTRA_BODY` can no longer supply `output_config`, which
  would have duplicated the key the CLI now computes (the source of "API Error:
  400 Invalid effort level") or seated a session above a managed effort cap.
- Fixed: the Anthropic extended-thinking budget is now sized from the effort
  level that actually runs, so `xhigh` on a model whose levels stop at `high`
  no longer prices the turn as a level the request does not carry.
- `src/core/effort_level.zig`: `applyCap` leaves `.auto` alone under any cap (a
  level with no rank is not a level above the ceiling); new
  `modelDefaultEffort` (the documented per-model default table) and
  `resolveWireEffort` (model gate + cap + clamp, the whole wire decision in one
  place); `normalizedId`/`has` factored out of `modelLevels` and shared.
- `src/core/types.zig`: `ModelRequest` gains
  `effort_cap: ?ReasoningEffort = null`, so the cap travels beside the level
  instead of being folded into it.
- `src/providers/anthropic.zig`: `output_config.effort` now comes from
  `resolveWireEffort(level, effort_cap, model)`; `planThinking` budgets from
  `applyCap(level, cap)` so a capped turn cannot be budgeted at the level it
  was refused, while `.auto` still budgets 0.
- `src/agent_runtime.zig`: both production `ModelRequest` sites (main
  conversation, side question) pass `.effort_cap = self.effort_cap`.
- `src/core/config_parse.zig`: new shared `mergeEffortCap` (lowest cap wins;
  `max` only while no real cap is in force) now used by BOTH the settings.json
  bridge and `applyKeyValue`'s TOML spelling, closing the path by which a
  repo-supplied config could clear an operator's cap.
- `src/core/config.zig`: corrected the `max_effort_level` doc comment, which
  claimed `max` exempts a scope from a cap another scope set.
- `src/repl_commands.zig`: `handleEffortSet` comment on why auto is never
  capped; `/effort` status now names the level a capped auto session still
  sends.
- tests: 3 new red-first regression tests (one per defect) plus 5 unit tests in
  `effort_level`; the accept-loop in "a cap value outside the documented set is
  a config error" starts from a fresh Config per value now that the key merges
  rather than overwrites.

#### The agent definition surface

- `--agents` now accepts the path to a JSON file in place of the inline object,
  as documented for `--print` runs. The value is classified with the same
  inline-or-path rule `--settings` uses (a leading `{`, or a value that parses
  as JSON, is inline; anything else is a path), the file is read and
  re-validated on every launch, and the two documented refusals of the file
  form are reported in place of the inline one: a path in an interactive
  session, and a path that does not exist. Previously the argv value itself had
  to parse as a JSON object, so a path was rejected during argument parsing and
  the process exited before the session started.
- An agent whose `tools:` list declares entries and none of them resolves to a
  usable tool is now refused at spawn -- the Agent call returns an error naming
  the unresolved entries, grouped into "unrecognized" and "matched no tools in
  this session", with no subagent created and no nested request made.
  Previously the list simply filtered every tool away and the subagent launched
  with an empty tool set, returning an empty or confusing result. The
  documented boundary is respected exactly: omitting the `tools` field, leaving
  the list empty, or having `disallowedTools` remove every entry in it all
  still launch the subagent without tools.
- `src/core/agents.zig`: `tools`, `disallowedTools`/`disallowed-tools` and
  `skills` frontmatter now parse through new `parseFmList`/`parseFmListEither`
  over `frontmatter.getListValue`, so the inline comma, flow-sequence and
  block-sequence spellings all yield the same clean entries (per-entry quotes
  stripped); three regression tests over `loadMarkdownFile` + `allowsTool`.
- `src/core/frontmatter.zig`: `appendInlineItems` unquotes a whole quoted
  scalar before splitting on commas, via the new `wholeQuotedScalar` predicate
  that refuses to strip `'Read', 'Grep'`; one regression test.
- `src/agent_tools.zig`: `admitAgentTools` treats an `mcp__...` entry about a
  CONFIGURED but not-yet-listed server as resolved (new
  `agentMcpEntryAwaitsConfiguredServer` + whole-server matcher
  `agentMcpEntryTargetsServer`), and `agentToolEntryMatchesAny` also resolves
  the bare `mcp__<server>` shorthand against known tool names;
  `AgentToolsAdmission.unmatched` doc updated; three regression tests including
  an end-to-end load of an agent .md through `agents.findByName`.

#### Integration

- `src/core/temp_dir.zig`: the two new test fixtures chmod by path with
  `Dir.setFilePermissions` (fchmodat) instead of `openDir` +
  `Dir.setPermissions`. `openDir` with `iterate: false` sets `O_PATH` wherever
  the flag exists, `fchmod` on an `O_PATH` descriptor returns EBADF, and Zig
  0.17 panics on that rather than returning it -- so the fd form passed on
  macOS and aborted the whole `zig build test` binary on ubuntu-latest. No
  production code was involved: `ensurePrivateDir` creates with
  `createDirPathStatus` and never chmods an open directory.

### Parity benchmark, round 14 (0.12.93)

Round 14 of the parity loop, six lanes. The scripted suite gains one scenario
(516 ids in `bench/reference_status.json`, reference 2.1.333 passing it) and the
interactive tier (`bench/tui/`) goes from 19/25 to 25/25. Alongside the parity
work this round removes the quadratic growth of a long turn's request bodies,
closes five documented Read/Write/NotebookEdit guards, takes the search tools out
of the default tool set as the tools reference documents, and fixes the
`<name>@inline` plugin id and the scoped name of a plugin's agents. Every item
below is a zcode behaviour change unless its bullet names a benchmark, CI or
documentation file.

#### The per-round guidance block is replaced on the wire, not appended

- Perf: a turn's per-round guidance block (`[BUDGET]` plus
  `[WORKING_CONTEXT]`) is now replaced on the wire each round instead of being
  appended beside the previous round's copy, so a long turn's request bodies
  grow linearly rather than quadratically in tool rounds. Measured over 15
  scripted tool rounds: the final request falls from 142,393 to 75,274 bytes,
  steady-state growth from +6,492 to +688 bytes per round, and the whole turn
  ships 1.04 MB instead of 1.47 MB. On endpoints without prompt caching that
  prefill is wall-clock time.
- Internal: `core/wire_turn.Conversation` gains `setVolatileText(tag, text)` for
  a named block whose newest value supersedes its predecessor, held outside the
  message list and spliced onto the trailing user message by `messages()`.
  Instruction entries that activate mid-turn (a subdirectory `CLAUDE.md`, a
  `paths:`-scoped rule) remain cumulative and are unaffected.
- src/core/prompt_engine.zig: added `RoundDeltaSplit` + `splitRoundDelta`, which
  cut `roundDelta` at the line-start `[CONTEXT]` header into the
  regenerate-and-replace half and the content half.
- src/core/prompt_engine.zig: added `newContextBlocks(allocator, previous,
  current)` and its `findContextRecordStart` helper -- record-level dedup of the
  `[CONTEXT]` region against the previous round's copy, mirroring
  `newInstructionEntries`.
- src/core/prompt_engine.zig: `roundDelta`'s docstring now points message-array
  callers at `splitRoundDelta`.
- src/agent_runtime.zig: the round loop sends `delta.volatile_region` through
  `setVolatileText` and appends `newContextBlocks(...)` output via `addText`;
  new `wire_context_sent` local tracks the region, updated in both the
  opening-packet and delta branches.
- src/core/wire_turn.zig: corrected the module header and the `setVolatileText`
  docstring -- they no longer claim the whole per-round region is
  newest-copy-authoritative, and no longer list the selected context blocks as
  droppable; they now name the two categories that must stay on `addText`
  (cumulative announcements, content).
- src/core/prompt_engine.zig: 7 new tests covering the split, the
  planted-header case, dedup, change detection, revert re-shipping and the
  empty/short-circuit cases.
- src/agent_runtime.zig: new test "bench-r14 r2: file text selected in an
  earlier round stays on the wire" drives the production wiring over three
  rounds and asserts both that round 2's excerpt survives and that only one live
  copy of the self-superseding block is on the wire.

#### Read, Write, Edit, MultiEdit and NotebookEdit guards

- Read: an `offset` past the last line now returns a notice giving the file's
  line count instead of a result the wire marks `is_error`, so the model
  corrects the offset and reads again instead of abandoning the tool for a shell
  command.
- Read: the documented `allow_large: true` parameter reads a whole file, or a
  long line range, past the 256 KB and 25,000-token defaults -- sized against
  the room left in the session's context window. Images, PDFs and notebooks keep
  their own limits, and `ZCODE_FILE_READ_ALLOW_LARGE_MAX_BYTES` pins the ceiling
  for an operator who wants one.
- Edit, Write, MultiEdit and NotebookEdit refuse a file that is not valid UTF-8
  and carries no little-endian UTF-16 byte-order mark. Writing through a
  Windows-1252 or Shift-JIS file did not edit it: it replaced the file's own
  encoding with UTF-8 and reported success. A file whose bytes cannot be read is
  refused too, never overwritten.
- Viewing a file with `cat`, `nl`, `bat`, `batcat`, `head`, `tail`, `sed -n`,
  `grep`, `egrep`, `fgrep` or `rg` -- one file, no pipes or redirects, and
  output that actually printed -- now satisfies read-before-write, as the docs
  describe. A file zcode had just `cat`-ed in full was previously still "not
  read yet in this session".
- `CLAUDE_CODE_PERFORCE_MODE=1` makes Edit, Write, MultiEdit and NotebookEdit
  refuse a read-only file and tell the model to run `p4 edit` first, instead of
  forcing the write and clearing a checkout state the depot still believes in.
- NotebookEdit refuses an `insert` that names no `cell_type`, and any
  `cell_type` that is neither `code` nor `markdown`, leaving the notebook
  byte-identical. A `replace` that omits `cell_type` now keeps the overwritten
  cell's own type and shape instead of turning a markdown cell into a code cell
  holding prose.
- fix(file-tools): a Bash command that summarises a file instead of printing it
  no longer satisfies read-before-write. `grep -c`/`-l`/`-L`/`-q`, `rg
  -c`/`-l`/`-q` and a `sed -n` whose script never prints all exit 0 and print
  something -- a count, a filename -- while showing the model zero bytes of the
  file, so the tracker recorded a full read and the next Write, Edit or
  MultiEdit overwrote a file nobody had looked at. The summarising flags are now
  listed per command in `bash_file_access`'s `reject_letters`, and `sed -n` must
  prove its script is a print form; `tail -c`, `bat -l`, `rg -L` and `grep -C`
  keep their own meanings and stay credited.

#### The interactive tier: permission default, Esc, Ctrl+D, paste, memory

- The interactive permission default is now `default`, the documented baseline,
  instead of zcode's own `tiered-auto`. A session started with no
  `--permission-mode` asks before the first use of a tool above the read-only
  tier rather than running it: "`default` | File reads inside your working
  directories and other actions that need no approval"
  (code.claude.com/docs/en/permission-modes). `tiered-auto` is still available
  by name -- `--approval-mode tiered-auto`, `approval_mode` in config.toml,
  `/permissions mode tiered-auto` -- and one Shift+Tab reaches `acceptEdits`.
- A `--print` run still narrows an explicitly configured `tiered-auto` to
  `default`: that mode never asks above the read-only tier, and a headless run
  has nobody to ask, so a mode that never asks is a mode that never refuses.
- `/permissions mode default` and the `Config` tool's `approval_mode` setting
  now accept `default`, so a session that switched to `acceptEdits` can be told
  to go back to where it started.
- Shift+Tab at the composer now cycles the documented permission modes starting
  from `default` (`default` -> `acceptEdits` -> `plan`), instead of falling
  through to zcode's own planning session mode. zcode's legacy `tiered-auto` /
  `manual` / `strict` keep the execution/planning toggle, which `/mode <name>`
  also reaches.
- One Esc now interrupts a streaming reply. It used to take two presses, so the
  first only printed a hint and the reply it was told to abandon still arrived,
  was still billed and still landed in the transcript. The interrupt tears down
  the in-flight request, so nothing after it reaches the client.
- Ctrl+D is its own key again: at an empty prompt a second press within 800ms
  exits the session, and with text in the prompt it deletes the character after
  the cursor. It shared Ctrl+C's event, so an empty prompt needed three presses
  and an interactive session effectively would not exit. Ctrl+C's own behaviour
  is unchanged.
- A large pasted block now reaches the model. A paste of eight or more lines is
  spooled outside the workspace and shown as a chip, and the `@`-mention
  workspace rule then dropped it, so the whole paste arrived as nothing at all;
  the submit path now inlines the spooled text. The workspace rule itself is
  unchanged.
- A submitted prompt is no longer silently truncated at 16 KiB.
- A default install no longer spends a second full model request on every
  interactive turn: turn-end auto-memory extraction runs once every ten eligible
  turns instead of every turn. Auto memory stays on by default, so the MEMORY.md
  index still loads at session start, and asking Claude to remember something
  still writes it inside the turn.
- src/agent_tools.zig: new `ToolExecContext.approval_delegate`;
  `effectiveApproval`, `effectiveInteractive` and `rewritingApprover` all honour
  it in the same position they honour `sdk_relay` (`noApprovalSurface` still
  wins, a host relay still wins over it).
- src/agent_runtime.zig: new `AgentRuntime.approval_delegate`,
  `delegableApprover` (mirrors `effectiveApproval`'s precedence, passes the
  chain along on a nested spawn), `maintenanceForkMode` (`acceptEdits` for the
  three unattended forks, only from the default/auto baseline),
  `pendingStampTarget` (stamps the real `tool_name`/input onto a relay a child
  reaches via the delegate).
- src/agent_runtime.zig: the Task-subagent and forked-skill spawns set
  `approval_delegate`; the dream, auto-memory and session-notes spawns set
  `permission_mode_override` from `maintenanceForkMode`; the background-agent
  spawn documents why it gets neither.
- src/agent_runtime.zig: `SkillGuardHarness` stops pinning `cfg.approval_mode =
  "tiered-auto"` and installs the approver a child really has, so the skill
  tests run under the built-in default.
- src/cli/repl_spinner.zig: `ESC_FOLLOWUP_ROUND_MS` / `ESC_FOLLOWUP_ROUNDS`,
  `bareEscapeConfirmed(ctx, poll_once)` and `pollStdinReadable` replace the
  single 30 ms bare-Escape poll.
- src/cli/args.zig: `printUsage`'s `--approval-mode` value list is built from
  `config.default_approval_mode`; the `zcode policy` help aside gains `default`.
- src/core/config_schema.zig: `approval_modes` lists all nine canonical
  spellings `Config.isKnownApprovalMode` accepts (was four).
- scripts/ci/cli_smoke.sh: the invalid `--approval-mode` assertion expects the
  message main.zig actually prints.
- docs/man/zcode.1 regenerated; docs/guides/permissions-and-sandbox.md gains a
  table of what a subagent, a background agent and a maintenance fork each run
  under.

#### The headless contract: SDK `is_error`, and the piped-stdin wait

- src/sdk/headless.zig: `buildToolEvents` now takes `ToolEvent.is_error` from
  `agent_tools.traceIsError` -- the same predicate the model-facing
  `tool_result` block uses -- instead of re-deriving `denied or !executed or
  tool_error`, which was that predicate with three arms missing. A tool that ran
  and reported failure (an `Edit` refused with "has not been read yet in this
  session", a `[tool_error=true]` marker from a rejected Grep pattern, a `Read`
  on a missing path) was published to the `--output-format json`/`stream-json`
  stream as `"is_error":false` while the request body answering the same call
  said `true`, so a stream consumer could not tell a failed Edit from a
  successful one. Both emission sites (one-shot and streaming) read the same
  `ToolEvent`, so one call fixes both.
- src/cli/args.zig: split the piped-stdin wait into two budgets, because the
  first byte and the ones after it are different questions. The first-byte wait
  no longer runs to ten minutes: an empty pipe is byte-identical whether a
  producer is starting up or whether nobody will ever write, so a headless run
  handed an inherited idle pipe blocked for the full ten minutes -- no requests,
  no output -- after printing a diagnostic that promised a bound. The new
  `stdin_idle_wait_default_ms` (after a byte has arrived) keeps the 10 minutes,
  since a producer then demonstrably exists and clipping that wait truncates a
  log into a prefix that silently becomes the whole prompt.
  `ZCODE_STDIN_WAIT_MS` still sets both phases, so `=0` and `=-1` mean what they
  say; `stdinWaitBudget`/`parseStdinWait` become
  `stdinWaitPlan`/`parseStdinWaitPlan` over the new `StdinWaitPlan`, and
  `drainPipedStdin` takes the plan.
- src/cli/args.zig: added `StdinRole` (`extra_context` / `sole_prompt`) and
  `stdinRole(opts)`, which mirrors main.zig's `opts.prompt orelse { ...exit(2)
  }` condition exactly.
- src/cli/args.zig: replaced the global `stdin_wait_default_ms = 5 * 1000` with
  two per-shape first-byte defaults -- `stdin_first_byte_wait_default_ms = 60 *
  1000` (a prompt is already in argv) and `stdin_sole_prompt_wait_default_ms =
  10 * 60 * 1000` (stdin is the only possible prompt).
  `stdin_idle_wait_default_ms` stays at 10 minutes for both shapes.
- src/cli/args.zig: `StdinWaitPlan.default` became `StdinWaitPlan.defaultFor(role)`;
  `stdinWaitPlan` and `parseStdinWaitPlan` now take a `StdinRole`. An explicit
  `ZCODE_STDIN_WAIT_MS` still produces a uniform plan, so `=0` and `=-1` reach
  both phases of both shapes.
- src/cli/args.zig: `mergePipedStdinIntoPrompt` derives the role once and passes
  it to both the budget and the announcer.
- src/cli/args.zig: `drainPipedStdin`'s `announce: bool` became `announce:
  ?StdinRole`, and the `nothing was piped` line is now shape-correct -- the
  no-prompt wording says there is nothing to run instead of promising to
  continue "with the prompt as given" before exiting 2.
- src/cli/args.zig: new test "bench-r14-r2: a promptless pipeline whose producer
  buffers past the prompted bound keeps its input" -- end-to-end drain of a real
  `sleep 6` producer in the sole-prompt shape; fails on the branch with
  `expected .eof, found .nothing_piped`.
- src/cli/args.zig: new test "bench-r14-r2: a run whose only prompt is stdin
  keeps the long first-byte wait" -- pins the sole-prompt bound at >= 5 min,
  strictly longer than the prompted one, still not `forever`, and the idle leg
  role-independent.
- src/cli/args.zig: new test "bench-r14-r2: the first-byte budget is chosen by
  whether argv already carries a prompt" -- `stdinRole` for both shapes, both
  shapes still read stdin, and the env knob still overriding both.
- src/cli/args.zig: the round-14 constants test now asserts the prompted bound
  is >= 30s as well as <= 2 min, so neither the original ten-minute wedge nor
  the five-second overreach can come back.
- src/cli/args.zig: retitled "an idle pipe is abandoned in seconds under the
  DEFAULT plan" to "...on the FIRST-BYTE leg, not the mid-stream one" and gave
  it an explicit 3s first-byte leg beside the real ten-minute idle leg, so it
  still proves which leg phase one spends without adding a minute to every `zig
  build test`.
- src/core/env_registry.zig: `ZCODE_STDIN_WAIT_MS`'s description names both
  first-byte defaults and says that setting it applies to every phase.
- bench: new scenario
  `headless-output/stream-json-tool-result-is-error-for-a-failed-tool` asserts
  `is_error: true` on BOTH sides of one failed call -- the stdout stream-json
  `tool_result` event and the request body that answers it. The 213 existing
  scenarios that mention `is_error` all assert only the request side, which is
  why none of them caught the SDK-stream bug. Registered in `baseline.json` and
  `reference_status.json` (516 ids, reference 2.1.333 passes it).

#### The search tools are out of the default tool set

- tools: Glob and Grep are out of the default tool set on macOS, Linux and WSL,
  as the tools reference documents. They come back when `--tools` names one (you
  get the ones you list), when `--allowedTools` names either (both come back),
  when a deny rule, `--disallowedTools` or `--restricted` removes Bash, or when
  a subagent's own `tools:` list names one and leaves Bash out. An allow rule in
  a settings file does not restore them. This takes ~2.7 KB off the tools array
  of every request on those platforms; a withdrawn tool keeps its schema, stays
  dispatchable and is still servable by ToolSearch.
- prompt: the search guidance follows the session's search tools. The `# Using
  your tools` bullets, the tool-protocol reminder, the empty-workspace reminder,
  the plan-mode block, the memory search section and Read's, Bash's, Agent's and
  ToolSearch's own prose no longer name a search tool the request does not
  carry; a session without them is pointed at find and grep through Bash
  instead.
- src/agent_tools.zig: new pub `SkillToolSurface`, a borrowed view of one
  skill's allowed-tools/disallowed-tools whose `blocks()` calls the dispatch
  gate's own `skills_types.isToolBlockedBySkillRestriction`, so the two cannot
  disagree.
- src/agent_tools.zig: `resolveSearchTools` takes a sixth parameter,
  `skill_surfaces`, and gains arm (5): when a surface refuses Bash, the search
  tools that surface permits are restored.
- src/agent_tools.zig: arm (5) restores only the tools the skill names,
  mirroring arm (4)'s "the listed tools come back"; no arm subtracts, which is
  documented in the function's comment against the
  skill-disallowed-tools-refuses-the-call calibration.
- src/agent_runtime.zig: new `AgentRuntime.skillToolSurfaces` composes the
  turn-scoped and session-scoped restrictions into caller-owned storage, in the
  order `blockedBySkillRestriction` composes them.
- src/agent_runtime.zig: new `AgentRuntime.sessionSearchTools` is now the single
  seam the request builder and the prompt inspect oracle both ask, replacing two
  separate `resolveSearchTools` call sites.
- src/sdk/headless.zig: `initSessionShape` passes an empty surface list, because
  no skill restriction is installed when `system:init` is emitted.
- three new tests: the skill arm from the bundled skills' real frontmatter, the
  no-subtraction direction, and a runtime-level test proving the restriction the
  gate reads and the restriction the tool-set builder reads are the same one.

#### Plugin origin, and a plugin's agents

- fix(plugins): a plugin loaded with `--plugin-dir` or
  `CLAUDE_CODE_PLUGIN_DIRS` now has the documented `<name>@inline` id, so
  `"<name>@inline": false` under `enabledPlugins` switches it off. It used to be
  keyed `@local` like an installed plugin, so no settings key matched it and
  there was no way to turn one off short of dropping the flag.
- fix(plugins): `zcode plugins show <name>` prints the plugin's
  `<name>@<origin>` id, which is the key an `enabledPlugins` entry needs and is
  not guessable from the name.
- fix(agents): an agent a plugin ships under `agents/` now loads under its
  documented scoped name -- the plugin name, each subfolder name and the agent's
  own name joined with colons -- so `--agent <plugin>:<agent>` resolves instead
  of exiting 2, and `agents/review/security.md` in `my-plugin` is
  `my-plugin:review:security`.
- fix(agents): a plugin's agent no longer silently replaces a same-named
  builtin, user or workspace agent. Loading a plugin that happened to ship
  `agents/reviewer.md` used to change what `--agent reviewer` ran.
- fix(plugins): a pre-existing `"<name>@local": false` settings entry keeps
  disabling a plugin loaded with `--plugin-dir`/`CLAUDE_CODE_PLUGIN_DIRS`. The
  `<name>@inline` id is the documented key and stays authoritative, but the
  legacy key -- the only one `zcode plugins disable` and `zcode plugins
  disable-all` ever wrote for a sideloaded plugin -- is now read as a fallback,
  so upgrading cannot silently re-enable a plugin and re-arm its manifest
  `hooks` matchers, its `hooks/hooks.json`, its `commands/` shell preambles and
  its MCP servers.
- fix(plugins): an org-policy force-disable survives the plugin arriving by a
  different route. `policy_plugins.json` `"<name>@local": false` now also blocks
  the same plugin when it is sideloaded as `<name>@inline`, closing the
  copy-the-directory-and-pass-`--plugin-dir` bypass and making the
  force-disable half of the policy mechanism as origin-agnostic as the half that
  protects a managed plugin from being disabled by the user. Policy fails
  closed: a `true` entry on one id does not lift a `false` on the other.
- fix(plugins): `zcode plugins enable <name>` no longer reports success for a
  sideloaded plugin that org policy blocks under its legacy id -- it refuses,
  writing nothing, instead of printing "enabled" for a plugin the session keeps
  off.

#### Found during the round-14 integration pass

- Grep: an `offset` that points past the last match of a pattern that DOES
  match now answers `No entries at this offset` instead of the empty-result
  text. Paginating with an over-large offset produced an empty page, and an
  empty page read exactly like "nothing matched", so the model concluded the
  string was absent and stopped looking when every match sat before its
  window. The new `pageEntries` asks "did the SEARCH have entries?" rather
  than "does the PAGE have entries?", so a pattern that really is absent keeps
  its own text. Both the ripgrep and the builtin-fallback paths go through it,
  partial-walk results included; `head_limit` alone can never raise the notice,
  because any positive limit keeps the first line.
- `zcode prompt inspect --json` gains `tool_names`, the advertised tool set by
  name beside the existing `tool_count`. A count cannot answer "is tool X in
  this round's request?", which is the question a lockdown flag has to be
  checked against -- and since the search tools now leave and re-enter the
  default set, a count can come out level across a change that swaps the shell
  for two read-only search tools.
- scripts/ci/cli_smoke.sh: the `--restricted` narrowing gate is asserted on the
  advertised tool NAMES rather than on `tool_count`, in three checks instead of
  one: an ordinary run advertises `Bash`, a `--restricted` run does not, and
  what is left -- setting aside the two search tools that removing the shell is
  documented to restore -- is still a strictly smaller set. The count on its own
  had stopped being a narrowing proxy for exactly the reason above.
- fix(repl): an interactive session no longer aborts at startup on Linux. Zig's
  `std.posix.termios` on Linux is the KERNEL's `struct termios` -- `NCCS = 19`,
  44 bytes, no `c_ispeed`/`c_ospeed` -- but zcode links libc, so the
  `tcgetattr` it actually calls is glibc's, whose `struct termios` is the
  userspace one: `NCCS = 32` plus the two speed fields, 60 bytes, every one of
  which glibc fills. Handing libc a `std.posix.termios` was therefore a
  16-byte stack buffer overflow on every call. It was invisible on macOS (whose
  `std.c.termios` IS the libc layout) and wherever the bytes past the buffer
  were dead; in `TerminalRawMode.enable` the stack canary sat exactly there, so
  the overflow tripped `__stack_chk_fail` -> compiler_rt's no-message panic ->
  `@trap()`, and the interactive session died with an illegal instruction
  before it could put the terminal in raw mode. `bench/tui/` on ubuntu-latest
  recorded it as all 23 of 25 scenarios that reach fullscreen failing with exit
  134 and a trace blaming the last line of `enable` -- the frame epilogue,
  where the canary is checked. The round-13 `termios_safe` change did not fix
  this: `std.posix.tcgetattr` has the same overflow, so the trap simply moved
  from the errno `unreachable` to the canary.
- `core/termios_safe.zig` now owns a `Termios` type -- Zig's struct plus a tail
  sized so what libc writes cannot leave the buffer -- and `get`/`set` take and
  return it. The tail is carried, never invented: it holds `c_cc[19..32]` and
  the `c_ispeed`/`c_ospeed` pair, so a `get` then `set` round trip hands the
  terminal back its own line speed instead of a zeroed one. `repl_input`,
  `term_restore` and `provider_login`'s no-echo read go through the new type;
  two tests pin the size invariant and the round trip. Verified at the machine
  level by cross-compiling `x86_64-linux-gnu` and disassembling both
  `tcgetattr` call sites: before, `enable`'s buffer sat 56 bytes below a canary
  libc writes 60 bytes past; after, 120 bytes below it.
- build.zig.zon: 0.12.91 -> 0.12.93.

### Parity benchmark, round 13 (0.12.90)

Round 13 of the parity loop, seven lanes. A twelfth completeness pass had taken
the scripted suite to 491 scenarios and the score to 483/491; this round closes
all 8 remaining gaps -- four documented keys and flags with no reader at all,
a `--mcp-config` server judged by its scope instead of by who wrote it, the
`availableModels` / `enforceAvailableModels` model-selection policies, the
subagent model-force environment variable, and the headless JSON result's
half-written per-model breakdown and error arm -- reaching **491/491 = 100%**.
It also opens a second, interactive benchmark tier (`bench/tui/`, 25 scenarios
through a real pseudo-terminal, reference 25/25 and zcode 19/25), removes a flat
0.43s of per-turn overhead from the agent loop, and fixes `zcode version`
reporting a stale commit hash. The ratchet in `bench/baseline.json` went from
483 to 491 ids and nothing was removed. Every item below is a zcode behaviour
change unless its bullet names a benchmark, CI or documentation file.

#### Found by the new interactive tier, on Linux only

- fix(repl): an interactive session no longer aborts at startup when the
  terminal refuses `TCGETS`. `std.posix.tcgetattr` maps `EBADF` to
  `unreachable` and `std.posix.tcsetattr` maps `EBADF` **and** `EINVAL` to
  `unreachable`, so in a release build the `catch return` beside each call --
  already the right policy, "leave the terminal in canonical mode and carry
  on" -- could never run: the process took an illegal instruction first. The
  new `bench/tui/` tier caught it on ubuntu-latest, where 23 of 25 scenarios
  failed with exit 134 and a stack ending in `repl_input.enable` ->
  `repl.run` -> `runInteractive`. The two calls now go through
  `src/core/termios_safe.zig`, which reports any refusal as a value (`null` /
  `false`) because every caller in the tree already treats every failure the
  same way. `core/term_restore.zig` is the sharpest of them: it runs from the
  signal and panic handlers, where a trap means the user's terminal is never
  put back. `provider_login.zig`'s no-echo password read is converted too, so
  a terminal that cannot be queried falls back to an echoing read instead of
  killing the login. Three regression tests pin a non-terminal descriptor, a
  closed one (the exact `EBADF` that trapped) and a refused `set`.

#### Documented keys and flags with no reader

- `--bare` now keeps the `Skill` tool out of the request, not just the skills
  listing. `prompt_engine.zig` already suppressed the listing, but `Skill` sits
  in `ALWAYS_LOADED_TOOL_NAMES` and `ToolRemoval` had no bare-mode arm, so a
  bare run advertised a tool whose arguments the model had no way to learn and
  paid for its schema on every turn. The new arm lives on `ToolRemoval.removes`,
  so it reaches the advertised set and the two name-only seams derived from it
  (`ToolSearch`, the deferred-MCP name list) and not the dispatch gate -- bare
  mode is not an authority switch. `Agent`, `ListAgents` and the MCP tools stay,
  because `--agents`/`--mcp-config`/`--plugin-dir` are the documented way to
  load those things in a bare run.
- An `@path` import chain now loads four hops and stops, matching "a maximum
  depth of four hops". The cap was 5, and because the root file enters the walk
  at depth 0 it loaded five. Both defaults move to 4
  (`DiscoverOptions.import_max_depth` and the `instruction_import_max_depth`
  config default). The existing recursive-chain coverage only walks three hops,
  inside either cap, which is why the off-by-one was invisible.
- `--disallowedTools` now accepts a parameter rule on an MCP tool.
  `addSettingsRule` applied the `mcp__` whole-name bypass unconditionally, so
  `--disallowedTools "mcp__srv__tool(param:value)"` was stored as a tool
  literally named `mcp__srv__tool(param:value)` -- a name no invoked tool can
  equal -- and the deny rule was inert and silent. The bypass is now conditioned
  on provenance: an `mcp__` rule from the flag whose content parses as the
  parameter form goes through the rule-string grammar, while a settings file
  keeps the documented skip and any non-parameter form keeps the whole-name
  behaviour byte for byte. Fail-closed: `paramRuleMatches` refuses `allow`
  outright, so this can only make a deny match more. `splitParamRuleContent` is
  extracted so the store and the matcher share one definition of the form.
- `sandbox.filesystem.disabled` is now honoured: "Skip filesystem isolation
  while keeping network isolation." The key had no reader at all -- `load`
  iterated only denyRead/allowRead/denyWrite/allowWrite and `Policy` had no
  field -- so the escape hatch did nothing and every `denyRead` beside it stayed
  in force. Seatbelt now emits `(allow file-read*)`/`(allow file-write*)` and no
  operator entry, with the network still shut by `(deny default)`; bwrap binds
  the host root `--bind / /` instead of `--ro-bind` and skips the filesystem
  policy, with `--unshare-net` unconditional. This is not `excludedCommands`,
  which leaves the sandbox altogether and takes network isolation with it. The
  key is a pure grant, so it sits behind the same workspace-trust verdict as
  `allowRead`/`allowWrite` -- a cloned `.claude/settings.json` must not switch
  host filesystem isolation off -- and it is read on `sourceOrder()` where
  managed policy wins, not in the array loop whose order is reversed.
  `--sandbox read-only` still holds the write half shut.
- src/core/sandbox_settings.zig: added `Policy.filesystemDisabled()`, which ANDs
  the settings-file value with `!managed_locked`, so an admin lock on the
  `sandbox` key refuses `filesystem.disabled` the way `excludesCommand` already
  refuses every exclusion. Spent at read time, not during `load`, because
  `installManagedLock` runs afterwards (the lock comes from the TOML Config).
- src/core/sandbox_settings.zig: added `FsEntry.is_credential` (defaulted false)
  and set it only in the `credentials.files` loop, so the two provenances
  sharing the `deny_read` kind are distinguishable.
- src/tools/shell.zig: added the `EntrySelection` enum (`all` /
  `credentials_only`) with a `covers(entry)` predicate, threaded through
  `appendFilesystemPolicy` and `appendLinuxFilesystemPolicy`.
- src/tools/shell.zig: `buildMacosProfile` now reads
  `policy.filesystemDisabled()` and, under the key, emits the credential denies
  with `.credentials_only` AFTER the `(allow file-read*)` / `(allow file-write*)`
  lines, so the deny outranks the blanket grant under SBPL last-rule-wins.
- src/tools/shell.zig: `appendLinuxBwrapArgv` now reads
  `policy.filesystemDisabled()` for the `--bind` vs `--ro-bind` root decision
  and always calls `appendLinuxFilesystemPolicy`, with `.credentials_only` under
  the key, so the credential cover lands after the read-write root bind.
- Four regression tests, red before the fix: the lock in `sandbox_settings` and
  in both shell backends, the `credentials.files` tagging in `load`, and
  credential survival asserting the Seatbelt ordering (`grant < deny`) and the
  bwrap cover position (`root < covered`).
- docs/guides/permissions-and-sandbox.md: the `filesystem.disabled` row now says
  a `credentials.files` deny keeps applying and that an admin lock refuses the
  key; the `credentials.files` row says it survives `filesystem.disabled`; the
  managed-lock bullet now covers both keys and states that every route out of
  the isolation is gated, with no exceptions.
- Module and field doc comments updated to match: `filesystem_disabled` is
  marked read-through-`filesystemDisabled()`-only, `managed_locked` names both
  readers, and the module header no longer claims the key emits no entry at all.

#### MCP: a `--mcp-config` server is judged by who wrote it

- Fixed a `--mcp-config` server's `headersHelper` never running in a workspace
  nobody has trusted -- which is every CI job and every `-p` run in a fresh
  clone, i.e. exactly the case the public docs introduce the feature with. The
  helper is the documented way an organization gives an http MCP server a
  short-lived credential without writing it into a config file
  (`CLAUDE_CODE_MCP_SERVER_NAME` / `_URL` are exported for it so one script can
  serve several servers), and "Claude Code runs the helper fresh on each
  connection, at session start and on reconnect". zcode parsed `--mcp-config`
  entries at `local` scope -- a precedence statement, because CLI-supplied
  config wins a same-name collision -- and the trust gate read that scope as
  "possibly attacker-authored, arriving by git clone", so a file the operator
  named on their own command line was judged as the checkout's and the server
  was connected with its static `headers` alone. The gate now keys off
  authorship instead of scope. A repository `.mcp.json` server and a
  `~/.claude.json` project entry are unchanged: still gated until the workspace
  is trusted or the explicit opt-in is set.
- Fixed `--bare` dropping the `--mcp-config` servers it documents, and
  connecting an unpoliced one instead. Bare mode's contract is a pair --
  "skipping auto-discovery of your hooks, skills, custom commands, subagents,
  installed plugins, MCP servers, auto memory, and CLAUDE.md" AND "MCP servers:
  only servers supplied on the command line connect, for example with
  `--mcp-config`" -- and zcode answered it by skipping the scoped-config merge
  entirely. That merge is the only installer of `--mcp-config`, the only caller
  of the enterprise allow/deny MCP policy, and what makes the merged set
  authoritative, so `--bare --mcp-config` connected nothing, no managed policy
  was consulted, and an unknown server fell back to the unpoliced legacy
  `{zcode_home}/mcp/servers.json` registry -- meaning a `zcode mcp add` server
  did connect under `--bare`, with every policy check skipped. `--bare` now
  narrows the merge's sources instead, the same shape `--restricted` uses: the
  project `.mcp.json`, the user registries and both `~/.claude.json` scopes
  contribute nothing, while the flag's servers connect, managed policy is
  enforced, and a name only the legacy registry knows is refused. The
  `ZCODE_SIMPLE` / `CLAUDE_CODE_SIMPLE` spelling is covered by the same change.
- src/core/mcp_config.zig: `ServerConfig.from_cli_flag` documented as the one
  provenance field both the startup-connect policy and the `headersHelper` trust
  gate key off, with why the scope cannot carry it.
- src/mcp/headers_helper.zig: `helperGatedOff` takes `*const ServerConfig`
  instead of `(name, scope)` and returns false for `from_cli_flag` before
  consulting the scope; new module-level "key invariant 3".
- src/mcp/client.zig: `loadScopedConfig` gains `bare` / `skip_discovered` and
  silences the four discovered sources for bare mode as well as restricted mode;
  the plugin bucket deliberately keeps `restricted` alone, because
  `core/plugins.zig`'s `list()` already narrows itself under bare mode while
  keeping the `--plugin-dir`/`--plugin-url` carve-out. `rpcRequestForServer`'s
  legacy-registry fallback now refuses under bare mode too, so a future switch
  that turns the load off cannot re-open it. `installCliMcpServerForTest` stamps
  the provenance the real loader stamps.
- src/main.zig: `mcpScopedConfigEnabled` is now `!cfg.safe_mode` --
  `--safe-mode` is "no MCP at all for this run", which is the only one of the
  three that belongs on a switch over the whole merge.
- src/core/bare_mode.zig, src/core/config.zig, src/cli/args.zig: the contract
  docs now say the MCP decision is read from this module at the merge's source
  list, not from `Config.bare` at the scoped-config switch.
- bench/baseline.json: +2 ids (`bare-mode-skips-a-project-mcp-json-server`,
  `mcp-headers-helper-runs-with-the-server-name-and-url-in-its-environment`),
  481 -> 483.

#### Model-selection policy

- fix(model): settings.json `availableModels` is read -- the allowlist now
  reaches `Config` from any settings scope (last source wins, since merging
  could only widen a narrowing policy), not only from config.toml's
  `available_models`.
- fix(model): `availableModels` constrains a model SELECTION instead of refusing
  the run -- `--model`, `default_model`, settings.json's `model`, a managed
  policy's model, `small_fast_model`, an agent definition's `model:` field, the
  model Claude passes with an `Agent` call and a `fallback_model` hop all fall
  back to the first listed entry when they name something outside the list, with
  the substitution named on stderr. `/model <id>` outside the list still
  refuses, with a message.
- fix(model): `enforceAvailableModels` / `enforce_available_models` is read (it
  previously had neither a reader nor a schema entry) and closes the one path a
  bare list leaves open: a model that reaches the pre-call gate outside the list
  is narrowed to a listed one instead of ending the call, so nothing outside the
  list can be put on a request by any route.
- fix(subagent): `CLAUDE_CODE_SUBAGENT_MODEL_FORCE` is read -- set alongside
  `CLAUDE_CODE_SUBAGENT_MODEL` it outranks both an agent definition's `model:`
  field and the model Claude passes with an `Agent` call, which is ignored
  outright rather than merely outranked. A `/subtask` fork keeps its documented
  exemption and still runs on the conversation's model, and a force with no
  usable `CLAUDE_CODE_SUBAGENT_MODEL` changes nothing.
- fix(subagent): a model that arrives after config load is alias-resolved -- the
  `model` field of an `Agent` call, an agent definition's `model:` and a
  `fallback_model` hop used to reach the provider as the literal alias
  (`"sonnet"`), a client-side shorthand the Messages API does not know.
- src/core/config_parse.zig: new `constrainModelOverridesToAllowlist`, called
  from `constrainModelsToAllowlist` at the end of `load()`. Under
  `enforceAvailableModels` with a non-empty list it drops every
  `cfg.model_overrides` entry whose `provider_model_id` the allowlist does not
  permit, freeing both halves and warning on stderr. An `isAllowed` allocation
  failure reads as "not permitted" so an enforcement gate that cannot answer
  never approves.
- src/core/config_parse.zig: `availableModels` and `enforceAvailableModels` in
  the settings.json bridge now sit behind the existing `repo_restricted` guard
  with `warnRestrictedSettingsJson`, so a `.project`/`.local` file in an
  untrusted tree is named and dropped instead of choosing the session's model.
  The `repo_restricted` key inventory comment lists them.
- src/core/config_parse.zig: `isRestrictedWorkspaceKey` gained the TOML
  spellings `available_models` and `enforce_available_models` (same hole via
  `<cwd>/.zcode/config.toml`). `default_model` deliberately stays unrestricted.
- src/core/model_allowlist.zig: new `warnDroppedOverride`; `decideForWire`'s doc
  comment no longer claims the gate covers `modelOverrides` and points at where
  that route is closed instead.
- src/core/config.zig, src/agent_history.zig: the two "by any route" doc claims
  replaced with what the gate actually decides plus the cross-reference to the
  config-load narrowing.
- src/agent_history.zig: `activateAgentByNameImpl` takes
  `apply_frontmatter_model`; when false the definition's `model:` is never
  applied (no provider move, no previous-model capture) and the activation line
  reports `model=<ignored>`.
- src/agent_runtime.zig: new `activateSpawnedAgentByName` (passes
  `forcedModelFromEnv() == null`) and private
  `activateAgentByNameApplyingModel`; `activateAgentByName` keeps its signature
  and always applies. Both subagent spawn sites -- foreground `spawnChildAgent`
  and the background agent thread -- switched to the spawned variant.
- src/core/subagent_scope.zig, src/agent_runtime.zig: `forcedModelFromEnv` and
  `applySubagentScope` doc comments now explain that "ignores" has to mean
  never-applied for BOTH inverted sources, and name where each skip lives.
- docs/reference/configuration.md, docs/guides/coming-from-claude-code.md:
  `available_models` / `enforce_available_models` rows and the settings.json
  bullet updated for the trust requirement and the `modelOverrides` narrowing.
- Tests added: 4 in src/core/config_parse.zig (enforced list drops an escaping
  override; a listed target survives; a bare list leaves the map alone; an
  untrusted clone's `availableModels` cannot choose the model) and 1 in
  src/agent_runtime.zig (the force ignores a definition's provider, with the
  unforced and main-session arms asserted alongside). The existing
  `isRestrictedWorkspaceKey` test was updated for the two newly-restricted keys.

#### Headless result envelope

- fix(sdk): `--output-format json`'s `modelUsage.<model>` entry is now written
  in the documented `ModelUsage` schema (`inputTokens`, `outputTokens`,
  `cacheCreationInputTokens`, `cacheReadInputTokens`, `webSearchRequests`,
  `costUSD`, `contextWindow`, `maxOutputTokens`) instead of being a second copy
  of the snake_case `usage` block. The breakdown previously published no key a
  documented consumer reads, and carried no context window at all, so it could
  not be used for the budgeting it exists for. `$.usage` keeps the Messages
  API's own snake_case shape, unchanged.
- fix(sdk): the json/stream-json result envelope's `contextWindow` and
  `maxOutputTokens` come from the run's own `model_context_window` /
  `reserved_output_tokens` config, threaded onto `output.Result` by all four
  result builders -- not inferred from the model name.
- fix(sdk): the error arm of the json result line now carries its documented
  `errors: string[]`. A script that branched on `subtype` and iterated `errors`
  found nothing to iterate on exactly the runs that failed; the array is filled
  from a caller-supplied list when there is one and otherwise from the run's
  single terminal message (the existing `error` string stays). The success arm
  still has no `errors` key.

#### Per-request overhead and tool efficiency

- perf: the agent loop no longer asks git for the repository root fifteen times
  a turn. `git rev-parse --show-toplevel` is now answered once per directory and
  memoized for the life of the process, which cuts a flat 0.43s of pure overhead
  off every single turn (measured 0.483s -> 0.057s per turn between the last
  response byte arriving and the next request going out, on a ReleaseFast build
  against a zero-latency endpoint).
- fix: Write's description no longer tells the model to create the parent
  directory with `mkdir -p` first. Write has always created missing parent
  directories itself, and the stale hint cost a wasted Bash call and a whole
  turn on every write into a new directory -- and could only be refused in a
  session where Bash is denied.
- fix: Grep now advertises one output_mode default instead of two contradictory
  ones. The description claimed `content` was the default while the schema and
  the implementation both default to `files_with_matches`, and the usage hint
  steered at Grep only as a file-locator. `output_mode: "content"` is now stated
  for what it does: return every matching line from every matching file in a
  single call, instead of reading each file in turn.
- fix: Edit's description now uses the argument names its own schema advertises
  (`old_string`, `new_string`, `replace_all`) rather than the undocumented
  `find`/`replace`/`all=true` synonyms, and states `replace_all` as the way to
  rename a symbol throughout a file -- one Edit per file rather than one per
  occurrence.
- src/core/hooks.zig: resolveProjectDir now returns repo_root.find(cwd) (falling
  back to cwd), instead of spawning its own `git rev-parse --show-toplevel` once
  per hook command executed; added the repo_root import and a regression test
  "CLAUDE_PROJECT_DIR is the same root the rest of the process resolved" plus a
  gitInitForTest helper.
- src/core/skills.zig: resolveProjectDir now returns repo_root.find(cwd)
  (falling back to cwd), instead of spawning its own git child per skill render;
  added the repo_root import and a regression test "a rendered skill's
  ${CLAUDE_PROJECT_DIR} is the memoized repo root" driving the public renderRun
  path.
- src/core/repo_root.zig: replaced the false "exactly one place that knows the
  git invocation / a caller cannot accidentally reintroduce the per-turn spawn"
  claim on spawnGitRevParse with an accurate note that records the two
  deliberately-uncached callers (session/bundles.zig's checkpoint
  capture/restore, cli/worktree_launch.zig's separate-checkout refusal) and why
  each one must ask fresh; extended the module header with the two hook/skill
  callers the hookless bench profile could not see and the CLAUDE_PROJECT_DIR
  agreement requirement.
- build.zig.zon: version 0.12.88 -> 0.12.89.

#### Interactive parity tier

##### Added

- **An interactive parity tier: `bench/tui/`.** The scripted benchmark drives
  both CLIs through `--print`, and its own "Known limitations" said so: *"No
  interactive coverage. The TUI, the REPL, slash commands typed at a prompt and
  interactive permission prompts are out of scope."* The new tier closes that.
  Both CLIs run inside a real pseudo-terminal against the same
  `bench/mockapi.py`, reusing `bench/adapters/` for the throwaway `HOME`/config
  dir, the `env -i` discipline, the dummy credential and the loopback base URL.
  Python 3 standard library only -- `pty`, `termios`, `select`, `struct`,
  `fcntl`, `signal` -- plus a VT100/xterm screen model, because a TUI paints its
  state instead of printing it and asserting on the bytes would be asserting on
  its layout. 25 scenarios cover startup and `SIGWINCH`, multi-line input,
  Ctrl-C/Ctrl-D/Esc, history recall, `/help` `/clear` `/model` `/cost` `/exit`
  and an unknown command, interactive permission prompts and Shift-Tab mode
  cycling, plan mode, `@file` mentions, `!` shell mode, bracketed paste,
  `--continue`, a 40-column terminal, `NO_COLOR` with `TERM=dumb`, piped stdin
  against a TTY stdout, and whether the terminal is handed back usable on exit.
  Every assertion is on an outcome -- screen text, files on disk, requests the
  mock received, exit status, the pty's own `termios` after the child is gone --
  and never on layout or on either CLI's prose. Entry point `bench/tui/run.sh`;
  `bench/tui/reference_status.json` and `bench/tui/baseline.json` are the
  calibration and the ratchet, and `.github/workflows/ci.yml`'s
  `parity-bench-tui` runs the zcode leg non-blocking. **The reference passes all
  25; zcode passes 19.** See `bench/tui/README.md`.

##### Found, not yet fixed

- The tier's six open failures are product findings and are listed in
  `bench/tui/README.md`: a `Write` in the *unstated* interactive default runs
  without asking (passing `--permission-mode default` explicitly does prompt, so
  the gap is the default); a large bracketed paste is spooled to
  `$TMPDIR/zcode-pasted-text/` and sent as an unexpanded `@<abs path>`, so none
  of the pasted text reaches the model; `Esc` does not interrupt a streaming
  reply; the first `Shift-Tab` lands in plan mode rather than accept-edits;
  `Ctrl-D` needs three presses where the reference needs two; and auto-memory
  being on by default makes one interactive turn cost two full tool-set
  requests. Three further divergences have no scenario because the docs do not
  speak to them or because a benchmark must not depend on a race: a 60x20
  minimum before zcode falls back to inline mode (the reference runs its full UI
  at 40x20), a character typed straight after a dismissed `@` completer can be
  dropped, and `Enter` is swallowed while that completer is open at end of line.
- bench/tui/checks.py: Outcome.requests("any") now returns list(self.capture)
  instead of dropping every unknown_path record, so it matches
  bench/asserts.py:173-176; added a docstring explaining why the class must stay
  in and that an endpoint is exempted by asserting on its path, never by
  discarding a class.
- bench/tui/selftest.py (new, 7 cases, executable): calibrates the assertion
  vocabulary with no CLI, pty, model or network. Pins that requests("any")
  returns every record, that it agrees with bench/asserts.py for all six kinds,
  that named kinds stay exact, that request_count kind=any equals 0 rejects an
  off-spec POST, that request_marker/request_no_marker read an unknown-path
  body, and that every CHECKS entry is callable and documented in the README.
- bench/tui/README.md: added selftest.py to the tier layout; added the `kind`
  selector table to the Assertions section with the fail-open rationale for
  `any` being total; added a "Changing a check" section requiring selftest.py
  before and after any checks.py edit.

#### Build version stamp

- fix(build): `zcode version` no longer reports a stale commit hash (or a
  phantom `.dirty`) after an incremental rebuild. Zig 0.17 caches the build's
  configure phase, where the git hash used to be computed, so the stamp froze
  until some unrelated input changed; it is now produced in the make phase on
  every build. `-Dapp_version_override` is no longer needed to get a truthful
  binary.
- fix(build): a `.version` bump in `build.zig.zon`, or an edit to
  `CHANGELOG.md`, now reaches the built binary immediately -- both were read
  during the cached configure phase without being declared as inputs.
- fix(build): a release tarball unpacked inside an unrelated git clone reports
  its plain manifest version instead of picking up that clone's commit hash.

### Parity benchmark, round 12 (0.12.88)

Round 12 of the parity loop, five lanes. An eleventh completeness pass had taken
the scripted suite to 465 scenarios and the score to 455/465; this round closes
all 10 remaining gaps -- MCP tool-set admission to the wire, MCP elicitation in
a headless run, two documented operator environment variables with no reader
anywhere in the tree, `--exclude-dynamic-system-prompt-sections` not parsing,
and headless `--output-format json` reporting a zero duration -- and adds 2
scenarios of its own, reaching **467/467 = 100%**. The ratchet in
`bench/baseline.json` went from 455 to 467 ids and nothing was removed. Every
item below is a zcode behaviour change unless its bullet names a benchmark, CI
or documentation file.

#### Request weight and system-prompt composition

- Stopped sending the tool schemas twice on every request. When the provider
  gets a native `tools` array (anthropic/openai/openrouter/groq and the other
  OpenAI-shaped providers), the prose `[TOOLS]` registry in the prompt packet
  now lists tool names only instead of repeating every description, usage hint
  and JSON schema verbatim. On a one-line headless prompt the request body drops
  from 80.6 kB to 55.7 kB (-31%), roughly halving input tokens per turn.
  Providers without native tool-calling (local/ollama) keep the full prose
  registry, which is the only schema they ever see.
- Added `--exclude-dynamic-system-prompt-sections`: moves per-user context (the
  auto-memory location, which names a directory under the running user's home)
  out of the system prompt and into the first user message, so a scripted
  multi-user `--print` workload sends a system prefix the provider's prompt
  cache can share across users and machines. The flag previously did not parse
  at all and exited 2.
- Fixed the Anthropic prompt-cache gate measuring the wrong prefix. It looked
  only at the stable head of the message packet, so a request with a small
  message head got no `cache_control` at all - system and tools breakpoints
  included - even with a system prompt tens of kilobytes long. Caching covers
  the cumulative tools + system + messages prefix, and the gate now measures
  that.
- src/core/prompt_engine.zig: the `native_tools_advertised` [TOOLS] branch keeps
  each tool's `  hint:` line and drops only `description` and `schema=`; header
  reworded to "names plus usage notes only here".
- src/core/prompt_engine.zig: new `pub fn relocatedUserContextRegion` + `pub
  const user_context_header` / `user_context_authority_line` so an adapter that
  does not consume `wire_messages` can read the relocated block back out; new
  `findBlockHeaderFrom` helper and `findBlockHeader` now delegates to it.
- src/core/prompt_engine.zig: `build` calls
  `prompt_helpers.renderRelocatedPerUserContext` instead of
  `renderPerUserMemoryContext`, so `per_user_context` carries the per-machine
  environment lines as well as the memory region.
- src/core/prompt_helpers.zig: new `pub fn renderPerMachineEnvironment` (date,
  cwd, platform, os_version, shell — no header) and `pub fn
  renderRelocatedPerUserContext` (environment block + memory region).
- src/core/prompt_helpers.zig: `renderDynamicSystemPolicy` omits the per-machine
  `# Environment` lines when the flag is set and prints `model=` plus the policy
  lines regardless.
- src/providers/gemini.zig: imports `prompt_engine` and emits the relocated
  `[USER_CONTEXT]` region as the leading text part of the current user content,
  so the flag relocates rather than deletes the region on gemini.
- src/cli/args.zig, docs/man/zcode.1, docs/reference/cli.md: flag help now reads
  "auto-memory location, cwd, platform, date ... across users and machines".
- src/core/config.zig: field doc comment records that both regions move and why
  "machines" in the documented sentence forces the environment lines to move
  too.
- build.zig.zon: version 0.12.87 -> 0.12.88.

#### MCP tool admission to the wire

- fix(mcp): an MCP tool whose full `mcp__<server>__<tool>` name is over 128
  characters, or whose top-level input-schema property name is not 1 to 64
  characters of ASCII letters, digits, `_`, `.` or `-`, is left out of the tools
  sent to the API. The Claude API enforces those rules on the whole tool array,
  so one such tool used to 400 every turn against that server; the server's
  other tools now keep working, and the excluded tool still appears in `/mcp` so
  its name can be shortened.
- fix(mcp): a tool input schema that declares `anyOf`, `oneOf` or `allOf` at its
  root is flattened into a single object before the tool reaches the API —
  properties from every branch merged, `allOf` branch `required` lists kept,
  `anyOf`/`oneOf` groups named in a sentence prepended to the tool's
  description. Combinators nested inside `properties` are still sent unchanged.
- fix(mcp): a `tools/call` on a tool with a root-level combinator no longer
  loses its arguments. The `arguments` object is rebuilt from the schema's root
  `properties` map, which a root-level `anyOf` leaves empty, so every argument
  the model supplied was dropped and the server received an empty object; the
  schema is now flattened where the tool list is parsed, so the wire shape and
  the argument marshalling are fixed by the same rewrite.
- fix(mcp): a configured server that takes a built-in server's reserved name
  (`workspace`, `claude-in-chrome`, `computer-use`, `Claude Preview`, `Claude
  Browser`) is skipped at load time under the documented `reserved_name` skip
  category and reported in `system:init`'s `mcp_server_errors`, instead of
  loading and answering for that server's `mcp__<server>__<tool>` prefix. The
  check compares normalized names case-insensitively, so `Claude_Preview` and
  `claude preview` are refused too, and `zcode mcp add` rejects a reserved name
  outright.

#### MCP elicitation in a headless run

- An MCP server that asks for input mid-task no longer deadlocks a headless run.
  `Elicitation` hooks now *answer* the request instead of observing it:
  `hookSpecificOutput.action` is the reply the server receives (`accept` with
  `content`, `decline`, `cancel`), exit code 2 and a top-level `"decision":
  "block"` both decline and override an `action` printed by the same hook,
  `onFailure: "block"` on a broken hook declines too, and across several
  matching hooks a decline overrides an accept or cancel. `reason`,
  `systemMessage` and `continue` are discarded on the event.
- A non-interactive run with no `Elicitation` hook configured now declines the
  request immediately instead of leaving it unanswered.
  `handleMcpElicitationRequest` used to raise `AccessDenied` for every `-p` run,
  which put no reply on the wire at all -- the server waited out its own 30s
  timeout while zcode wrote unrelated requests down the same pipe, and the
  session was then cleared and respawned.
- `Elicitation` and `ElicitationResult` matchers now select on the MCP server
  name, their documented target, so a `{"matcher": "<server>"}` hook actually
  runs; previously both events fell to an empty discriminator and such a hook
  silently never fired. Both events also now receive their documented input --
  `mcp_server_name`, `message`, `mode`, `url`, `elicitation_id`,
  `requested_schema` for `Elicitation`, and `mcp_server_name`, `action`, `mode`,
  `elicitation_id`, `content` for `ElicitationResult` -- instead of the raw
  `elicitation/create` params blob under `message`.
- `ElicitationResult` hooks no longer run when an `Elicitation` hook answered
  the request, and an `ElicitationResult` hook can now rewrite or block a
  response it does see.
- An MCP tool call that fails on a server declared in `--mcp-config` or
  `.mcp.json` now reports the real error. The legacy-HTTP fallback check
  consulted the flat `servers.json` registry with `try`, so
  `error.ServerNotFound` escaped the handler and became the reported cause of
  *every* failure of *every* non-registry server, whatever had actually gone
  wrong; `listTools` -- the call every prompt build makes -- had the identical
  bug.

#### Operator environment knobs with no reader

- `DISABLE_PROMPT_CACHING_SONNET`, `DISABLE_PROMPT_CACHING_OPUS`,
  `DISABLE_PROMPT_CACHING_HAIKU` and `DISABLE_PROMPT_CACHING_FABLE` are now
  read. A turn on that model family ships no `cache_control` breakpoint in
  `system`, `messages` or `tools`, while every other family keeps caching;
  previously the four names were documented but nothing in the tree looked at
  them, so an operator whose gateway rejects `cache_control` on one deployment
  had to turn caching off for every model or keep paying for the failing writes.
- A model counts as belonging to a family when the family token is a whole
  `-`-delimited segment of its id (`claude-sonnet-4-6`, `gateway-sonnet`, the
  bare alias `sonnet`, but not `sonnetto-1`), or when the id is exactly what
  `ANTHROPIC_DEFAULT_<FAMILY>_MODEL` / `ZCODE_DEFAULT_<FAMILY>_MODEL` pinned the
  alias to -- so a pinned deployment id with no family token in its name is
  still covered. The blanket `DISABLE_PROMPT_CACHING` still takes precedence,
  and none of the five switches has an enabling direction: a falsy value never
  turns caching back on.
- `MAX_MCP_OUTPUT_TOKENS` is now read (default 25,000 tokens). A successful MCP
  text result with no image content, from a tool that declares no
  `anthropic/maxResultSizeChars`, is written to a file and replaced by a message
  naming the path once it passes the ceiling. The ceiling can only lower the
  persist threshold -- the 50,000-character rule holds whatever it is set to --
  and a tool that declares the annotation is exempt for text content. A zero or
  non-plain-digit value is ignored, so a typo cannot spill every MCP result to
  disk; at the default ceiling nothing changes, because 25,000 tokens is about
  100,000 characters.
- `zcode --list-env` now lists all five of these variables, so the registry
  stays authoritative.
- src/core/prompt_helpers.zig: buildCacheHints takes a `wire_model` parameter —
  the model id the turn's request is actually sent with — and judges the blanket
  switch plus the per-model DISABLE_PROMPT_CACHING_* arms against it instead of
  cfg.default_model; the prefix hint key is keyed by the same string so a cached
  prefix is not claimed across two models.
- src/core/prompt_engine.zig: build() takes `wire_model` and forwards it to
  buildCacheHints, with a doc comment stating that nothing in a session writes a
  model switch back to cfg.
- src/agent_runtime.zig: both prompt_engine.build call sites pass
  self.active_model, the same value the request below is built with.
- src/agent_runtime.zig: the fallback-chain swap in callModel re-decides the
  request's cache hints via prompt_cache_env.hintsForModel next to the
  `attempt_request.model = self.active_model` reassignment, so a swap into a
  family whose arm is set cannot carry cache_control after all.
- src/core/prompt_cache_env.zig: new hintsForModel(hints, model) owns the
  after-the-fact re-decision; module doc corrected to name the live model
  (AgentRuntime.active_model) rather than cfg.default_model, to list the five
  routes that move it, and to say where the fallback seam fits.
- src/core/benchmark.zig, src/main.zig: the two session-less build() callers
  pass cfg.default_model, which for them is the model the packet describes.
- Tests: 4 new regression tests (prompt_helpers x2, prompt_engine x1,
  prompt_cache_env x1); existing buildCacheHints tests updated to the new
  signature and still exercise the same behaviour.

#### Also in this round

- fix(sandbox, Linux): a `sandbox.credentials.files` deny entry -- or any
  `filesystem.denyRead` entry naming a regular file rather than a directory --
  no longer takes out every Bash call in the session. The Linux backend
  expressed a denied read as `--tmpfs <path>`, which bwrap cannot mount on a
  file: it exited with `Can't mount tmpfs on ...: Not a directory` before
  running anything, and because that text matches the backend-startup
  detector, the model was told the host kernel was misconfigured. A file
  target is now covered with `--ro-bind-try /dev/null <path>`, so the secret
  is not readable, the node stays read-only, and the command runs. A directory
  target still gets the tmpfs. macOS was never affected -- `(deny file-read*
  (subpath ...))` covers a file and a directory alike -- which is why only the
  Ubuntu leg of the parity benchmark saw it.

#### Headless stream-json observability

- headless: `--output-format json` and `stream-json` reported `duration_ms: 0`
  and `duration_api_ms: 0` on every run — the fields were declared and
  serialized but no result builder filled them, so a 31-second run claimed it
  took no time. All four builders now report a measured span: wall time across
  the turn on the monotonic clock, and the provider-HTTP share of it. The span
  is per turn, so a long-lived stream-json session reports each turn's own
  duration rather than its age.
- providers: the API-duration counter behind `duration_api_ms` was fed only by a
  resilience wrapper that sits on no provider's code path, so `/cost`'s "Total
  duration (API)" line read 0 for every session as well. Both transports
  providers actually use now feed it — the non-streaming chokepoint only for a
  `.generation` transfer (it is shared with audit POSTs, JWKS fetches, WebFetch
  and MCP round-trips, which are not model time), the streaming one always. The
  counter is denominated in nanoseconds so a sub-millisecond call is no longer
  floored to nothing.
- headless stream-json: token usage was attached to the final `assistant` event
  alone, and the figure it carried was the run's cumulative total — so a host
  could neither attribute spend to a step nor sum the steps. Every assistant
  event now carries its own step's usage, taken from the model response that
  produced it, alongside a `message.id` shared by all events from one response
  so parallel tool calls can be de-duplicated. The cumulative figure stays on
  the `result` envelope, where it belongs.
- bench: two scenarios for the above (`json-result-durations-are-measured`,
  `stream-json-assistant-events-carry-per-step-usage`), both of which the
  reference passes. The assertion vocabulary gains numeric `min`/`max`, because
  `json_path_type: number` is satisfied by 0 and so could not tell a measured
  duration from an unimplemented one.

### Parity benchmark, round 11 (0.12.87)

Round 11 of the parity loop, six lanes. A tenth completeness pass had taken the
scripted suite to 441 scenarios and the score to 430/441; this round closes all
11 remaining gaps -- the documented Bash pre-approval wrappers and read-only
command set, the two worktree-isolation command checks, a real
`--fallback-model` chain with the retired-Opus remap, `@path` imports with
escaped spaces, a rule whose frontmatter does not parse, and a `TaskCompleted`
hook's veto -- reaching **441/441 = 100%**. The ratchet in `bench/baseline.json`
went from 430 to 441 ids and nothing was removed. Every item below is a zcode
behaviour change unless its bullet names a benchmark, CI or documentation file.

One lane carried no scripted scenario of its own: it restores the native
tool-call protocol on every OpenAI-shaped provider and takes a default `-p`
request down about 8%.

#### The documented Bash pre-approval wrappers and read-only command set

- Bash permission rules: the documented pre-approval wrappers (`timeout`,
  `time`, `nice`, `nohup`, `stdbuf`, `command`, `builtin`, `noglob`) and a
  leading assignment of a known-safe environment variable such as `NODE_ENV`
  are now stripped before an **allow** rule is matched, so `Bash(mkdir:*)`
  covers `nice mkdir x`, `timeout 30 mkdir x`, `NODE_ENV=test mkdir x` and
  `command mkdir x`. The allow-side strip list is its own, narrower constant:
  `sudo`, `env`, the `command -v` query form, `nocorrect`, an unrecognised
  wrapper flag, a command named by path, and an assignment of any other
  variable are all still refused.
- Bash permissions: added the built-in read-only command set (`ls`, `cat`,
  `echo`, `pwd`, `head`, `tail`, `grep`, `find`, `wc`, `which`, `diff`, `stat`,
  `du`, `cd`, and read-only `git` subcommands), so those commands run in every
  permission mode without needing an allow rule -- including each part of a
  compound command. It fails closed on a redirect, a pipe or separator reaching
  a non-read-only part, a substitution or expansion, a leading environment
  assignment, a program named by path, a `find` action such as `-delete` or
  `-exec`, an unquoted glob for `find`/`git`, a non-read-only `git` subcommand
  or a `git` option before the subcommand, a `which` flag beyond lookup, and a
  command over 10,000 characters. An `ask` or `deny` rule, the sandbox-disable
  gate and the destructive-command check all still outrank it.
- fix(permissions): `git grep -O<pager>` no longer classifies as read-only.
  Short `git` options after the subcommand are now an allowlist
  (`acceptGitShortOption` in `src/core/bash_read_only.zig`): the leading letter
  must not be one that names a program or an output file (`-O`, `-o`, `-c`),
  and an attachment is only analyzable when it is all digits. `git log -n5`,
  `git diff -U3`, `git log -5`, `git grep -n needle` still run without a
  prompt; `git log -Sneedle` now prompts.
- fix(permissions): `git reflog expire` / `delete` / `drop` no longer classify
  as read-only. `GIT_READ_ONLY_SUBCOMMANDS` is now a table of `GitSubcommand`,
  and a two-level subcommand carries the sub-subcommands that only read
  (`reflog` -> `show`, `exists`); anything else after it fails closed, so
  `git reflog HEAD` costs a prompt.
- fix(permissions): `git cat-file --filters` is denied like `--textconv` -- it
  runs the repository's configured clean/smudge program.

#### The native tool-call protocol survives the trip back to the model

- Every OpenAI-shaped provider (openai, azure, groq, deepseek, openrouter,
  local) now sends the tool-call protocol it asked for. zcode sends
  `tools:[...]` and the server answers with `tool_calls`, but the request was
  built from the flat history list, so the reply went back as prose in a `user`
  message -- `tool_calls:[]` on every message, no `tool_call_id` anywhere, and
  an assistant turn whose only payload was a tool call dropped out of the
  request entirely. `providers/common.writeMultiTurnMessages` now renders
  `core/wire_turn.zig`'s real message array (the one the Anthropic path has
  always used) into the chat-completions shape: an assistant message with its
  `tool_calls`, and each answer as its own
  `{"role":"tool","tool_call_id":...}` message ahead of the user text, where
  the API requires it.
- A thinking block is dropped rather than echoed into a chat-completions
  request: there is no field for one, and inventing a key is how a request gets
  rejected. The reasoning text still reaches the transcript.
- The local/Ollama adapter keeps native function calling for the whole turn
  instead of falling back to the prose tool contract after the first tool
  result -- that fallback existed only because the adapter could not build
  multi-turn tool messages, and now it can. It also sends
  `function.arguments` as a JSON object, which is Ollama's spelling, where
  every OpenAI-shaped endpoint takes the same field as a JSON-encoded string.
- The `[CONTEXT] id=recent-tools` block is gone. The packet's
  `[WORKING_CONTEXT]` writer already renders `recent_tool_outcomes` with its
  documented caps (6 entries, 1200 bytes each); this second emitter appended
  the same list verbatim and uncapped, so every round after the first sent each
  tool outcome to the model twice -- once trimmed, once in full.
- The current user turn is no longer sent twice on the OpenAI-shaped path. The
  agent loop appends the prompt as a history turn before the model call and the
  final message is sliced out of the rendered packet, so the same turn went out
  once as its own message and again inside `[CONTEXT]`+`[USER]`. The packet's
  rendering is the one that stays, since it is the one carrying that round's
  context.

#### A one-shot run stops paying for tools it cannot call

- `ExitPlanMode`, `ReportFindings`, `ScheduleWakeup` and `ListAgents` are
  deferred in a `--print` / one-shot run, where there is no user to approve a
  plan, nothing asking for a review, no later invocation to wake and no peer to
  list. A new `SessionShape` carries the three facts that decide it, so a
  non-interactive plan run keeps `ExitPlanMode` and a non-interactive review run
  keeps `ReportFindings`. An interactive session advertises exactly the set it
  did before, and `ToolSearch` backs all four names as it backs every other
  deferred tool.
- The request's `tools` array, `system:init`'s tool line and the deferred-tool
  advisory all resolve the same session shape, so the three agree. Asked with
  the interactive default, those four names would have been in neither the
  request nor the advisory -- a tool the model could not reach at all.
- `AskUserQuestion` stays loaded even in a one-shot run: the static system
  prefix tells the model to call it by name on every turn, and the "a prompt
  zcode always sends may not tell the model to call a deferred tool"
  invariant -- now checked in the one-shot shape too, against the headless
  prompts -- forbids moving one half without the other.
- Measured on kept bench captures of a default `-p` turn (zcode's own request):
  the first request falls 87,898 -> 80,747 bytes (-8.1%) and the second 92,538
  -> 84,749 (-8.4%), with the `tools` array going 23,896 -> 20,654 bytes over
  20 -> 16 tools. The `recent-tools` duplicate was a further 638 bytes on a
  single `echo` round and grows with tool output.
- A multi-part message's trailing text segment carries `"type":"text"`. It was
  omitted, so a vision message whose text came after its last image sent one
  untyped content part.
- `src/providers/common.zig`: `writeContentWithImagesGemini`'s trailing text
  segment emits `{"text":...}` again, not the OpenAI `{"type":"text",...}`
  spelling a Gemini Part cannot carry.
- `src/providers/common.zig`: `writeWireMessagesAsOpenAi` now detects a
  `<zcode-image>` in a `tool_result` -- the tool message carries the
  surrounding text with a placeholder, and the image follows as a separate
  `{"role":"user"}` message with a real `image_url` part, emitted after every
  tool message so no answer is separated from its call.
- `src/providers/common.zig`: new `writeToolResultTextWithoutImages` /
  `writeImagePartsOnly` helpers plus `TOOL_RESULT_IMAGE_PLACEHOLDER` and
  `TOOL_RESULT_IMAGE_LEAD_IN`.
- `src/providers/common.zig`: `indexOfDuplicateUserTurn` and its call site
  re-documented as a defensive guard on a legacy branch no production caller
  reaches with a packet; the over-claiming comment removed, and the test
  renamed to say what it pins.
- `src/core/prompt_engine.zig`: new `indexOfUserTurnEchoedByPacket`;
  `renderUserPromptPacket` drops the one trailing `.user` history turn its own
  `[USER]` block re-renders, and omits the `[HISTORY]` header when nothing is
  left to list.
- `src/core/reactive_compaction.zig`: new `reduceWireMessages` -- keeps message
  0 (the rendered packet) plus the last N messages, pulling the cut forward
  past any message carrying a `tool_result` so no tool answer outlives its
  `tool_use`.
- `src/agent_history.zig`: the `RequestTooLarge` branch reduces the wire
  conversation (what the body is actually built from) as well as the history
  view, retries only if one of them shrank, and returns the original error when
  neither can.
- `src/agent_history.zig`: `emitReactiveCompactionProgress` takes a `unit`
  label so the progress line names what really shrank (messages vs turns).
- `src/providers/gemini.zig`: regression test asserting no part inside
  `"contents"` carries a `"type"` key.
- `src/providers/common.zig`: regression test for an image in a tool result
  reaching an OpenAI-shaped provider as an `image_url` part, exactly once, with
  the tag never on the wire.
- `src/core/prompt_engine.zig`: three regression tests -- no duplicate current
  user turn, a repeated user message keeps both turns, and a one-turn session
  renders no empty `[HISTORY]`.
- `src/agent_history.zig`: `ReactiveTestAdapter` records `wire_messages.len`
  per send; two tests -- a 413 shrinks the wire conversation, and a 413 that
  can shrink nothing surfaces instead of retrying.
- `src/core/reactive_compaction.zig`: four tests for `reduceWireMessages`
  (window, tool-pair safety, cannot-shrink, single message).

#### Worktree isolation enforces its two command checks

- Worktree isolation now enforces the git-redirect check: a Bash or Monitor
  command that points git at the main checkout -- through `git -C`,
  `--git-dir`, `--work-tree`, a `GIT_DIR`/`GIT_WORK_TREE`/`GIT_COMMON_DIR`
  variable, or a `cd` into the main checkout before running git -- is refused in
  an isolated session.
- Worktree isolation now enforces the command-shape check: a Bash or Monitor
  command is refused whenever its text cannot be proven to keep git inside the
  worktree -- a program name computed at runtime, syntax that cannot be parsed,
  an expansion such as `${!name}` or `${ command; }`, a shell or `eval` handed a
  computed command string, or a git directory option whose value is computed.
  This check cannot be switched off, and neither bypass/yolo mode nor a bare
  `Bash` allow rule skips it.
- Both new checks keep the documented limit: they read command text only, so a
  command that writes into the main checkout without running git there -- `cp`,
  a shell redirect, or `cd <main checkout> && touch x` -- is still judged by
  permissions and sandboxing alone.
- fix(worktrees): a git argument the command text does not spell out is now
  refused while git is still reading global options, so `git $OPTS status` can
  no longer smuggle `-C <main checkout>` past the isolation checks.
- fix(worktrees): an unrecognised wrapper command (`timeout`, `find -exec`, or
  a prefix flag's value as in `nice -n 10`) no longer hides the git it runs from
  the git-redirect and command-shape checks.
- fix(worktrees): a shell's command-string flag is recognised in every
  short-flag spelling (`sh -ec`, `bash -lc`, `sh -xc`, `zsh -ic`, glued
  `sh -c'...'`), so the payload is examined instead of discarded.

#### `--fallback-model` is a chain, and retired Opus ids are remapped

- fix(model): `--fallback-model a,b` is now an actual chain. zcode narrowed
  every chain to its first entry in three places, so a chain whose first
  fallback was also overloaded died with the later entries never tried.
  `Config.fallback_model` carries the whole comma-separated chain,
  `core/fallback_model.pick` is redefined as "the entry after the active
  model", the `fallbackModel` settings array is joined instead of truncated,
  and the turn loop's hard one-swap cap is now bounded by the chain's length.
- fix(model): a bare alias anywhere in a fallback chain resolves to a model id.
  `core/model_alias.resolveChain` resolves every entry, so
  `--fallback-model opus,haiku` reaches the wire as two concrete ids rather
  than the literal `haiku`.
- fix(providers): an overload no longer counts against the provider circuit
  breaker. The Anthropic adapter hands an overload straight up for the
  turn-level loop to pace, budget and swap away from, but the breaker counted
  it anyway -- a second, stricter authority on the same question. At its
  threshold a turn died on `CircuitBreakerOpen`, which no fallback chain can
  act on, so the documented overload budget (8 by default) was unspent and a
  chain's later entries unreachable. `providers/common.breakerCountsFailure`
  now names the rule: a layer's breaker counts only the errors that layer
  decides about.
- feat(model): retired Opus 4 and Opus 4.1 ids passed to `--model`, the `model`
  setting or a fallback chain are remapped to the current Opus release, as
  `CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP` documents. Previously a retired id
  reached the Anthropic API verbatim and came back model-not-found.
- feat(model): `CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP=1` turns that remap off,
  for a gateway or an archived evaluation pinned to the id it was recorded
  against. The remap is also skipped on the three routes the docs exclude
  (`CLAUDE_CODE_USE_BEDROCK` / `_VERTEX` / `_FOUNDRY`), and never rewrites an
  explicit `ANTHROPIC_DEFAULT_OPUS_MODEL` pin -- that pin answers what the
  `opus` alias means, it is not a spelling to correct.
- `src/core/model_alias.zig`: added
  `pub const Route = enum { anthropic_api, not_anthropic_api }` with
  `Route.forProvider(provider)`; only the literal provider name `anthropic`
  classifies as the Anthropic API, and an unset or unrecognised name is treated
  as not-Anthropic so "we do not know the route" cannot license a rewrite.
- `src/core/model_alias.zig`: `legacyRemapEnabled(route)` bails immediately when
  the route is not `.anthropic_api`, in addition to the existing
  `CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP` and BEDROCK/VERTEX/FOUNDRY checks.
- `src/core/model_alias.zig`: `legacyRemap` now takes the route, and matches
  with `std.mem.eql` instead of `std.ascii.eqlIgnoreCase` so a differently
  cased spelling passes through with its case intact, as the module header's
  contract requires.
- `src/core/model_alias.zig`: the old `resolve(allocator, input)` body became
  `resolveOnRoute(allocator, input, route)`; `resolve` is now a thin wrapper
  that passes `.not_anthropic_api`, i.e. alias + `[1m]` resolution with no
  remap. `resolveChain` gained a `route` parameter it forwards to every entry.
- `src/core/config_parse.zig`: `resolveModelAliases` derives `route` from
  `cfg.default_provider` (final by the time this end-of-load pass runs) and uses
  `resolveOnRoute` for `default_model`/`small_fast_model` and the routed
  `resolveChain` for `fallback_model`.
- `src/core/config_parse.zig`: the settings.json `model` bridge keeps the
  route-free `resolve`, documented: it runs mid-merge where no provider is
  settled, and the end-of-load pass remaps the same field with the final
  provider in hand.
- `src/main.zig`: the `--fallback-model` seam resolves its chain with
  `Route.forProvider(loaded_cfg.config.default_provider)`.
- `src/repl_commands.zig`: `switchReplModel` resolves with
  `Route.forProvider(target_provider)`, which is the active provider or the one
  a `provider/model` prefix just selected, so
  `/model openrouter/claude-opus-4-1` reaches openrouter verbatim.
- `src/core/model_allowlist.zig`: `resolveLower` documented as deliberately
  route-free -- the allowlist matches names, not wires; with the remap running
  inside it an entry naming `claude-opus-4-1-20250805` resolved to the current
  Opus and began permitting a model the operator never listed.
- Tests: 9 new regressions across `model_alias.zig`, `config_parse.zig`,
  `model_allowlist.zig` and `repl_commands.zig`; the "retired-Opus remap is
  case-insensitive" test is replaced by "matches exactly, so a cased spelling
  passes through", and the surviving remap tests now pass `.anthropic_api`
  explicitly.

#### Two silent drops in the instruction loader

- fix(instructions): an `@path` import whose path contains escaped spaces now
  loads. The `@`-token scanner had no escape handling, so the documented
  `@Design\ Docs/api.md` was cut at the backslash and the resulting token was
  discarded before path resolution -- silently, with no warning. A backslash now
  keeps the space that follows it, and the escape is resolved before the path is
  used. Nothing else is escapable, so an unescaped space still ends the token
  (`@Other Docs/misc.md` still imports nothing) and a quoted path is still not
  imported at all. `@include` honours the same escape.
- fix(instructions): a `.claude/rules/` file whose YAML frontmatter does not
  parse now loads as if it had no `paths`, instead of vanishing. Nothing checked
  the block's well-formedness: `frontmatter.extract` only looks for the two
  `---` fences and the list reader is a lenient per-line scanner, so it salvaged
  `src/**` out of the unterminated flow sequence `paths: ["src/**"` and gated
  the rule out of every session. `frontmatter.isWellFormed` now reports a block
  broken for an unterminated flow collection or quoted scalar, tab indentation,
  a mapping entry at an indentation no parser accepts, or a duplicated key, and
  the rule gate degrades to unconditional load when it does. A `paths` list that
  parses still gates; only rule gating consults the predicate, so the skill,
  agent and output-style frontmatter readers are unchanged.

#### A `TaskCompleted` veto that holds, and background results that name their log

- hooks: a `TaskCompleted` hook that exits 2 (or prints
  `{"decision":"block"}`) now keeps the task open. The hook runs on the
  transition and before the resolved status is written, a block reverts the
  status and the `done` progress bump only, and the hook's stderr (or its
  `reason`) comes back as the `TaskUpdate` tool's ordinary result so the turn
  continues. It used to fire after the record had already been written and
  announced, and its verdict was discarded.
- hooks: `continue: false` from a `TaskCompleted` hook is ignored on a
  `TaskUpdate` call, as documented; the universal stop latch is unchanged for
  every other event and firing site.
- bash: a `run_in_background` result no longer says `[noOutputExpected=true]`
  one line after naming the log that holds the command's output, and no longer
  re-dumps the raw task field block underneath. It reports the task id, pid and
  `[background_output=<path>]` once, with one line on reading the path and not
  polling.
- bash: a command moved to the background at its timeout now keeps its output.
  The reaper that drains the detached child's pipes streams them to a capped log
  (seeded with what was captured before the deadline) and the result names it
  with the same `[background_output=<path>]` key, so both ways a command gets
  backgrounded answer "where is the output" the same way. Previously those bytes
  were read and dropped and the result named no file at all.
- bash: a background start that failed (`task command is empty`,
  `task already running`) is reported as `[background_task_started=false]`
  instead of being dressed up as a started task with an empty id and log.
- `src/core/hooks.zig`: `runTaskCompletedHook` takes `ignore_continue_false` as
  a parameter instead of hard-coding true; the `HookContext.ignore_continue_false`
  doc comment and the removed "the only firing site is a TaskUpdate call"
  comment are corrected to name all three firing sites.
- `src/tools/task.zig`: new `pub TaskCompletedGate` enum (`task_update_tool` /
  `task_output_tool` / `internal`) with `mayVeto()` and
  `ignoresContinueFalse()`; `taskUpdate` and the new `pub taskUpdateInternal`
  are thin wrappers over the private `taskUpdateGated`; a blocked verdict on the
  internal path is `std.log.warn`'d with its reason and the transition forced
  through.
- `src/tools/task.zig`: `taskOutput`'s write path routes through
  `taskUpdateGated` with `.task_output_tool`, so a block still keeps that task
  open but `continue: false` is honoured there.
- `src/agent_runtime.zig`: the three internal task bookkeeping calls (background
  summary line, "background agent started", `finishBackgroundAgentTask`) use
  `taskUpdateInternal`; `finishBackgroundAgentTask` gains a doc comment saying
  why.
- `src/core/hooks_runtime_wire_test.zig`: two new regression tests, one per
  defect.
- `docs/guides/hooks.md`: the `TaskCompleted` section now states that
  `TaskOutput` passes the same gate, that `continue: false` is ignored on a
  `TaskUpdate` call *and only there*, and that zcode's own background-agent
  completion fires the hook but cannot be vetoed by it.

#### Release

- `build.zig.zon`: version 0.12.86 -> 0.12.87.
- `bench/baseline.json`: the ratchet goes from 430 to 441 ids; nothing removed.
- Installed the ReleaseFast build to `~/.local/bin/zcode` (fresh inode via
  `rm -f` first), which reports `zcode 0.12.87` plus this commit's short hash.

### Parity benchmark, round 10 (0.12.86)

Round 10 of the parity loop, seven lanes. A ninth completeness pass had taken
the scripted suite to 417 scenarios and the score to 403/417; this round closes
all 14 remaining gaps -- the documented `sandbox.*` settings.json family, an
agent file acting as the main session, `${CLAUDE_SKILL_DIR}` in a skill's
`allowed-tools` rules, a real `FileChanged` filesystem watcher, two missing
`stream-json` lines and the `autoMemoryEnabled` setting -- reaching
**417/417 = 100%**. The ratchet in `bench/baseline.json` went from 403 to 417
ids and nothing was removed. Every item below is a zcode behaviour change unless
its bullet names a benchmark, CI or documentation file.

Two lanes carried no scripted scenario of their own. One ends the
nondeterminism of the three `bash-tool` background scenarios on a two-core
ubuntu-latest runner, which turned out not to be flakiness at all: no
`--output-format json` run waited for a backgrounded command. The other cuts
the headless first request by 21% and closes four tool-affordance gaps the live
tier surfaced in round 9.

#### The `sandbox.*` settings.json family is read and enforced

- The documented `sandbox.*` settings.json family is now read and enforced --
  `enabled`, `autoAllowBashIfSandboxed`, `allowUnsandboxedCommands`,
  `excludedCommands`, `filesystem.{denyRead,allowRead,denyWrite,allowWrite}` and
  `credentials.{envVars,files}`. A new `core/sandbox_settings.zig` reads it from
  every settings scope, so arrays merge across scopes and `--setting-sources`
  drops an excluded scope's `sandbox.filesystem` entries.
- The generated Seatbelt profile and bwrap argv carry the filesystem policy,
  broadest-first and last, so a narrower `allowRead` re-opens exactly its
  subpath inside a `denyRead` region, a narrower `denyRead` holds inside a wider
  allow, and a `denyWrite` blocks a write inside the otherwise-writable working
  directory. A wildcard entry is enforced on macOS as an anchored Seatbelt
  regex; bwrap has no path-pattern primitive, so there it is skipped with a
  warning.
- `sandbox.filesystem.allowWrite` is ignored under the `read-only` profile -- it
  is the one key in the family that widens the sandbox, and a settings file must
  not undo `--sandbox read-only`. Every deny still applies there.
- `sandbox.autoAllowBashIfSandboxed` runs a Bash call that will really execute
  behind the sandbox without a permission prompt, and skips a bare `Bash` ask
  rule. Deny rules, content-scoped ask rules such as `Bash(mkdir:*)`, the
  permission mode's veto, the path and worktree floors and a `PreToolUse` hook
  all still decide the call, and a host with no sandbox backend gets no
  auto-allow at all.
- `sandbox.excludedCommands` runs a matching command outside the sandbox and is
  the only route out of it; every command in a compound call has to match, and a
  command carrying a substitution, separator or redirection matches nothing. A
  kept run's tool result reports `"sandbox_status":"excluded"` rather than
  claiming the session profile was enforced.
- `sandbox.allowUnsandboxedCommands: false` makes `dangerouslyDisableSandbox`
  ignored for the whole session -- it is no longer prompted for, and an
  interactive approval cannot re-open it. The model is told so, and told that
  only an `excludedCommands` entry runs a command outside the sandbox.
- A sandboxed Bash command now inherits the parent environment minus an
  always-on floor (the provider credentials zcode authenticates with, everything
  under `ZCODE_`, and the `LD_*`/`DYLD_*`/`PYTHONPATH` loader overrides), minus
  what `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` removes when set, minus every name
  `sandbox.credentials.envVars` denies. The previous 18-name allowlist let no
  operator- or session-supplied variable reach a Bash child at all, which left
  both documented credential controls with nothing to control and broke proxies,
  version managers and activated toolchains.
- `src/tools/shell.zig`: `buildSandboxedEnvMap` takes an `allowlist_only` flag;
  `read-only` and `no-network` go back to the 18-name allowlist
  (`sandbox_env_allowlist`, `sandboxEnvAllowed`, `copyAllowlistedParentEnv`
  restored) and receive no credential at all.
- `src/tools/shell.zig`: new always-on `sandbox_named_credential_floor` +
  `sandboxNamedCredentialBlocks`/`removeNamedCredentialEnvVars` withhold ~40
  named third-party credentials (forge/registry tokens, AWS and cloud keys,
  `DATABASE_URL`/`REDIS_URL`/`SENTRY_DSN`, `SSH_AUTH_SOCK`) from a
  workspace-write child by default; exact names only, so `AWS_REGION` /
  `GITHUB_REPOSITORY` / `NPM_CONFIG_REGISTRY` still pass. The documented
  `GITHUB_TOKEN` exception is a hole in this one layer, still scoped by
  `sandboxHonoursScrubException`.
- `src/tools/shell.zig`: new `sandboxEnvIsAllowlisted` picks the posture per
  profile; the stale "the env map is what strips the provider keys" comment in
  both plan builders corrected; `buildScrubbedParentEnvMap` and
  `subprocess_env_scrub_keep` doc comments brought back in line.
- `src/tools/shell.zig` tests: re-pinned "no `NPM_TOKEN`/`GITHUB_TOKEN` in a
  sandboxed child with the scrub unset" and "no credential at all under a
  hardened profile"; added "the named credential floor withholds third-party
  credentials by default" and "only the hardened profiles take the allowlist
  posture".
- `src/core/sandbox_settings.zig`: new `isRepoSupplied`/`scopeMayGrant`
  trust-gate `excludedCommands`, `filesystem.allowRead`,
  `filesystem.allowWrite` and `autoAllowBashIfSandboxed` for the `.project` and
  `.local` scopes via `workspace_trust.verdict`; denying keys still union from
  every scope.
- `src/core/sandbox_settings.zig`: `Policy.managed_locked` +
  `installManagedLock()`; `excludesCommand` refuses every exclusion under an
  admin lock on the `sandbox` key, and `install()` preserves the flag across a
  settings reload.
- `src/core/sandbox_settings.zig` tests: untrusted project file cannot grant
  (and still denies), trusted tree may grant, `--settings` is never gated,
  managed lock refuses exclusions, lock survives a reinstall.
- `src/agent_tools.zig`: the three sandbox auto-allow seams now fire
  `firePermissionRequestHook` and honour `permissionRequestVerdict` (`.deny`
  refuses, `.allow` overrides) before auto-approving; only the interactive
  prompt is skipped.
- `src/agent_tools.zig` tests: a `PermissionRequest` deny refuses a sandbox
  auto-allowed Bash call and one where a bare `Bash` ask rule is skipped; with
  no approver wired up the auto-allow still runs the call.
- `src/main.zig`: `sandbox_settings.install(cwd)` moved below
  `workspace_trust.installRunKind`; `installManagedLock(cfg.isManagedLocked("sandbox"))`
  called after config load.
- `docs/guides/permissions-and-sandbox.md` documents the `sandbox` settings.json
  family, its path conventions and merge rules, the two deliberate narrowings,
  and exactly what a Bash child inherits. "What a Bash child inherits" is
  written per profile with the four removal layers; two further narrowings are
  documented (the trust gate on the granting keys, the managed lock on
  `excludedCommands`); the `autoAllowBashIfSandboxed` row now says
  `PermissionRequest` still decides the call.

#### An agent file can be the main session, and skill rules see `${CLAUDE_SKILL_DIR}`

- An agent file's `initialPrompt` frontmatter key is now read (Markdown
  `initialPrompt`/`initial-prompt`, JSON `initialPrompt`, and `--agents`) and
  auto-submitted as the session's first user turn, prepended to the prompt the
  user passed, when the agent runs as the main session agent (`--agent`). It is
  consumed once, before the `UserPromptSubmit` hook and the history append, so
  the hook, the history and the request all carry the same combined prompt. A
  spawned sub-agent is unaffected, which is the context the docs scope the field
  to. Previously the key was unknown to zcode entirely and only the user's
  prompt reached the model.
- A Markdown agent file's inline `mcpServers:` block is now parsed.
  `loadMarkdownFile` hardcoded an empty server list -- only the JSON agent
  loader read the block -- so an agent authored the documented way declared
  servers that were never read. The indented YAML converts to JSON via the new
  `core/frontmatter_nested.zig` and goes through the canonical `.mcp.json`
  parser, so an agent server gets identical validation; both the mapping
  (`mcpServers:` / `  name:`) and block-sequence (`- name:`) spellings are
  accepted.
- When an agent file is the main session (`--agent`), its inline `mcpServers`
  now connect at startup alongside `.mcp.json` and settings-file servers, and
  their tools are advertised in the first request. `AgentSpec.mcp_servers` was
  dead storage: parsed, deep-cloned, freed and read by nothing, while
  `activateAgentByName`'s comment claimed it was "wired separately". The
  `--agent` spec is now resolved in `main.zig` ahead of the MCP registry and
  handed to `Client.setAgentMcpConfig`, because activation happens after the
  registry is built and after the servers have connected -- too late to connect
  anything.
- A project-scope agent file's inline servers wait on workspace trust. A
  `.claude/agents/*.md` inside the checkout names a `command` that gets spawned,
  so its servers join the merge at `project` scope and face the same
  workspace-trust and per-server approval filter as a `.mcp.json` entry; a
  user-scope agent file's servers join `local`, behind `--mcp-config` on a name
  collision. `--strict-mcp-config` drops them along with every other non-flag
  source.
- `${CLAUDE_SKILL_DIR}` and `${CLAUDE_PROJECT_DIR}` are now substituted in a
  skill's `allowed-tools` rules, not just in its body. The rule strings were
  handed through raw, so a skill shipping its own script installed the literal
  `Bash("${CLAUDE_SKILL_DIR}/scripts/stamp.sh" *)` as its ephemeral grant, which
  could never match the resolved absolute path the rendered body told the model
  to run -- the bundled script the frontmatter pre-approved was refused instead.
  One resolver now serves the body and the rules so the two always agree, which
  is the documented point of naming the variable in both places; both grant
  paths (the user-typed `/<skill>` expansion and the model's `Skill` dispatch)
  go through it. An empty expansion is never substituted: a builtin or `.mcp`
  skill keeps the literal, because blanking the variable would widen the rule to
  a grant on a filesystem-root path.
- `zcode` now warns when an agent declares an inline `mcpServers` entry that did
  not connect -- a sub-agent spawn or a mid-session `/agent` switch, both of
  which arrive after the registry is built. It asks the registry rather than
  guessing from the call site, and stays quiet about a server the MCP merge
  already explained (pending approval, policy-blocked, disabled).
- `src/mcp/client.zig`: new `AgentMcpOrigin` enum + `agentMcpOrigin(AgentScope)`,
  an exhaustive switch replacing the `scope == .workspace` boolean;
  `setAgentMcpConfig` now takes an origin and frees the block on `.none`; new
  `setAgentMcpConfigForScope` is the single entry point that decides the bucket
  and applies the plugin namespacing.
- `src/mcp/client.zig`: `agent_mcp_from_workspace: bool` replaced by
  `agent_mcp_origin: AgentMcpOrigin`; the project and local merge branches are
  now keyed on it, and a new branch splices a plugin agent's servers into the
  `plugin` bucket after `plugin_mcp.collect` (dropped entirely under
  `--restricted`).
- `src/core/plugins.zig`: extracted `applyPluginServerTreatment` (traversal
  guard, `.mcpb` refusal, namespace, `plugin_source` stamp) out of
  `parsePluginMcpServers`, and added `stampPluginContributedServers` so a
  plugin's agent file gets the identical treatment; `namespacedServerName`
  spells the `plugin:<plugin>:<server>` id once.
- `src/core/agents.zig`: new `AgentSpec.plugin_name`, stamped by
  `appendPluginAgents` via `stampPluginName`, cloned and freed with the rest of
  the spec.
- `src/main.zig`: `--agent`'s inline `mcpServers` now go through
  `mcp.setAgentMcpConfigForScope(servers, spec.scope, spec.plugin_name)`.
- `src/agent_runtime.zig`: `warnUnwiredAgentFrontmatter` resolves a plugin
  agent's declared server under its namespaced id before deciding it did not
  connect.
- tests: 5 new `mcp/client.zig` regression tests (scope->bucket table over the
  whole enum, namespacing + no shadowing, dedup against a manual server,
  unattributable plugin agent drops, traversal guard), 2 new `plugins.zig` tests
  for the shared treatment, and the plugin-agent `agents.zig` test now asserts
  the attribution.

#### `FileChanged` watches the filesystem, and two more `stream-json` lines

- `FileChanged` is now detected with a real filesystem watcher instead of by
  inspecting tool calls, so it fires no matter what changed the file -- an
  `Edit`/`Write`, a script run with `Bash`, or a process outside zcode. The
  watch list is built from each `FileChanged` matcher, split on `|` into literal
  filenames in the working directory; the watcher starts only when something
  names a file to watch.
- A `FileChanged` matcher is now tested against the changed file's basename, as
  documented, so a literal-filename matcher like `data.csv` selects a change to
  that file's absolute path.
- `hook_started`/`hook_progress`/`hook_response` lines for `SessionStart` and
  `Setup` hooks now reach `--output-format stream-json` without
  `--include-hook-events`, which the docs say those two events never needed.
  Every other hook event still requires the flag.
- Each refused tool call now appears as its own `system`/`permission_denied`
  line in `stream-json` output, so a pipeline learns of a denial while the run
  is still going instead of only from the final result's `permission_denials`.
- fix(hooks): a glob `FileChanged` matcher (`*.zig`, `**/*.ts`) no longer names a
  never-existing file to watch, and no longer silences the event for the whole
  session by doing so.
- fix(hooks): the tool-call fallback for `FileChanged` now stands down per
  changed path instead of process-wide, so one literal matcher cannot suppress
  the event for every other file.
- fix(hooks): a `FileChanged` matcher with a directory component
  (`src/config.ts`) now selects the change it asked to watch, instead of
  watching the right file and matching only its basename.
- fix(hooks): a `FileChanged` hook that rewrites the file it watches is no longer
  an unbounded subprocess loop -- the watcher re-snapshots the entry once the
  hook returns.
- fix(hooks): no double free when adding a `FileChanged` watch path fails to
  allocate (`addAbsolute` is now the sole owner of the path buffer).

#### `autoMemoryEnabled` in settings.json

- Fixed: the `autoMemoryEnabled` key in `settings.json` is now read. Only the
  TOML spelling `auto_memory_enabled` was parsed, so `"autoMemoryEnabled": false`
  was silently dropped and the auto-memory `MEMORY.md` index was still loaded
  into the session; `CLAUDE_CODE_DISABLE_AUTO_MEMORY` was the only working way to
  turn auto memory off.
- The key is read from any settings scope (user, project, local, `--settings`,
  managed) with the usual precedence, a defined `false` stays distinguishable
  from unset, a zcode-native TOML `auto_memory_enabled` still outranks it, and
  `CLAUDE_CODE_DISABLE_AUTO_MEMORY` / `ZCODE_DISABLE_AUTO_MEMORY` still outrank
  both.
- fix(config): a non-boolean `autoMemoryEnabled` in settings.json is now named on
  stderr and skipped, instead of being dropped silently and leaving auto memory
  on.
- test(config): `settings_keys` is now enforced against the settings.json bridge
  -- a bridged key missing from the validation table, or listed with a shape the
  bridge does not read it as, fails `zig build test`.

#### A one-shot run really does stay open until a backgrounded command exits

- `--output-format json` and `--output-format stream-json` runs no longer exit
  while a command they backgrounded is still working. The end-of-run wait was a
  private helper of `session_mgmt.zig`, which serves `--output-format text`
  alone; every other output format is SDK-shaped and runs through
  `sdk/headless.zig`, which had no wait at all. The documented "a run in
  non-interactive mode with the `-p` flag stays open after its result until that
  command exits" therefore held for one output format and was a race against
  process exit for the rest -- won on an idle machine, lost on a loaded two-core
  runner, which is why the three `bash-tool` scenarios about a command outliving
  its tool call failed nondeterministically on ubuntu-latest and passed every
  time on macOS.
- `Bash(run_in_background: true)` commands are now waited for too. They are
  double-forked away through `nohup` (`task.spawnDetachedScript`), so they are
  not this process's children -- no handle to wait on, no SIGCHLD to hear -- and
  there was no registry for them at all, so not even the text path could have
  waited. The new `core/detached_commands.zig` is the single owner: it tracks
  both kinds (a reaped child for a moved command, `kill(pid, 0)` liveness for a
  double-forked one), exposes one combined pending count, and holds the one
  end-of-run wait under the same `ZCODE_BACKGROUND_WAIT_TIMEOUT_MS` bound. At the
  bound a moved command is stopped as before, while a `run_in_background` command
  is left running and named on stderr rather than killed by a bound it never
  asked for.
- The reaper for a moved command no longer reports a live command as finished.
  `std.Io.File.readStreaming` signals end-of-stream with `error.EndOfStream` and
  is documented to return fewer bytes than asked for "including 0", so the old
  `catch 0` ended the drain on a transient read error and on a legal short read;
  and `child.wait`'s error was swallowed, releasing the registry slot under a
  child the kernel had not reaped -- which is how `detachedCount()` reached 0
  while the command was still working. A read error now closes only that stream,
  a failed `wait` falls back to probing the pid until the kernel forgets it, and
  the slot and live count are released last.
- A command moved to the background keeps its sandbox scratch directory.
  `ExecutionPlan.deinit` deleted it -- the child's writable `TMPDIR` inside the
  sandbox -- the instant the tool call returned, which for a moved command is
  mid-run. Ownership now passes to the reaper, which removes it once the command
  is actually gone.
- `streaming_child.run` can no longer park in `wait` past its timeout on a pipe
  it cannot read. A read failure closed both pipes without the child having ended
  them, and the deadline is only checked by the loop that had just been left; a
  drain failure is now handled exactly as a deadline, so under `.detach` the
  command is moved along and still finishes and under `.terminate` it is stopped.
- New permanent stderr diagnostics for every background-lifetime failure path,
  because a lost background command is otherwise indistinguishable from a command
  that failed: why a detached child was considered finished when the kernel never
  confirmed it, when a command reached its timeout but could not be moved to the
  background and was stopped instead, when output could no longer be drained,
  which `run_in_background` pids a run gave up waiting for, and how many
  background commands were untrackable. The bench records `stderr_tail` for a
  failing scenario, so a future Ubuntu failure reports a cause rather than a coin
  flip.
- `src/core/streaming_child.zig`: replaced `pidStillKnown`/`awaitPidGone`
  (`kill(pid,0)` polling) with `probeOwnChild` (`waitpid` `WNOHANG`, returning
  `ChildState.gone`/`.running`) and `awaitChildGone`, so a child the failed `wait`
  left unreaped is reaped by the probe and reported finished immediately instead
  of spinning the 10-minute ceiling.
- `src/core/streaming_child.zig`: added `detached_shutdown`, raised by
  `terminateDetached` before it signals and dropped after its wait, so a fallback
  reaper polling a child that ignores SIGTERM releases its thread and
  `max_detached` slot at once.
- `src/core/streaming_child.zig`: `FinishReason` docs and both stderr diagnostics
  reworded to say the child was reaped / was still running (or the session shut
  down first), rather than talking about the pid being gone or alive.
- `src/core/streaming_child.zig`: documented why `kill(pid,0)` stays correct in
  `core/detached_commands.zig` (double-forked, not our child) and why
  `Child.wait` cannot be retried (`childWaitPosix` nulls `child.id` from a
  `defer` even when it fails).
- `src/core/streaming_child.zig`: three tests replacing the old `awaitPidGone`
  test -- the zombie regression (red against `kill(pid,0)` by construction), a
  live child not written off and its bound reported, and the shutdown escape;
  comptime assert that the tree links libc instead of an unanalysed raw-Linux-
  syscall branch.
- tests: deterministic unit tests on macOS for every piece of logic changed
  (read-step classification, `awaitPidGone`, a slot held past pipe EOF, the
  scratch-dir handover, `ExecutionPlan.disownTempDir`, the adopted registry and
  its cap, and an `every one-shot entry point waits` guard), plus
  `src/tools/background_lifetime_test.zig` -- three end-to-end tests that drive
  the real sandbox argv, the real spawn, the real registry and the real wait with
  a handshake instead of a sleep, the `run_in_background` one looping 20 times so
  a race shows. They run wherever a shell sandbox backend exists, which is both
  CI legs.
- bench: `bench/README.md` replaces the round-8 "nondeterministic on a two-core
  runner" note with the cause and the fix.

#### `--print` streams, and a long generation is not a timeout

- In `--print` / headless mode zcode now streams from the provider exactly as an
  interactive session does. A long generation is governed by time-to-first-byte
  instead of total transfer time, so a turn that simply takes a while is no
  longer killed and re-sent, and a dropped connection leaves a salvageable
  partial answer instead of nothing.
- `provider_timeout_ms` is now an idle / first-byte budget on both HTTP paths,
  with a separate generous ceiling over it (10x the setting, at least 30 minutes,
  at most 6 hours). Previously the non-streaming path spent it as a cap on the
  whole transfer.
- A 429 carrying `Retry-After` is now honoured on the streaming transport, which
  had no retry layer under it and failed the turn on the first rate-limited
  response.
- OpenAI-shaped streaming requests now ask for the usage chunk, so a streamed
  turn reports the provider's own token counts instead of a tokenizer estimate.
- `--no-stream` is documented: it collects each provider reply in one request,
  for a provider or proxy that cannot do server-sent events.
- `src/providers/common.zig`: added `TransferProfile` (`.bounded` default /
  `.generation`) and `transferBudgetFor`; the 30-minute ceiling floor now applies
  only to `.generation`, so a 2s/5s/15s caller is bounded by its own timeout
  again. `TransferBudgetStrings.init` takes the profile.
- `src/providers/common.zig`: new `TransportOptions` struct and
  `callHttpWithHeadersAndOptions` as the one non-streaming chokepoint;
  `callHttpJsonForGeneration` / `callHttpJsonForGenerationWithPolicy` /
  `callHttpWithHeadersForGeneration` are the only `.generation` doors. The live
  streaming transport and `callHttpJsonStreamWithPolicy` hardcode `.generation`
  (provider-only callers).
- `src/providers/common.zig`: replaced the non-streaming `std.process.run` with
  `runCurlCancelable` (spawn + one `MultiReader` over both pipes + wait) so the
  child is registered with `trackChildPid` and `killActiveChild`/ESC can reach
  it; tracking is enabled only for `.generation` so a short utility request
  cannot overwrite the turn's pid.
- `src/providers/common.zig`: new `allowStreamRequest` / `recordStreamOutcome`
  circuit-breaker helpers for the streaming path, plus a unit test.
- `src/providers/{openai,anthropic,gemini,groq,openrouter,deepseek,azure}.zig`:
  each `send` now uses the generation-profile HTTP entry point, and each
  `streamLive` opens with the breaker gate and records its outcome.
- `src/providers/local.zig`: extracted `useNativeTools` and `writeChatBody`;
  `send`, `stream` and `streamLive` now build one body that differs only in the
  transport flag, so the streamed request carries native tools, `tool_choice` and
  `response_format` instead of inlined schema prose.
- `src/providers/extractors.zig`: `parseSseToolCalls` falls back to
  `parseJsonlToolCalls` (per-line `extractNativeToolCalls`) when SSE reassembly
  finds nothing, recovering native tool calls from Ollama's JSONL stream.
- `src/agent_history.zig`: the streaming branch of `callWithAdapterOnce`
  classifies the frames with `classifyErrorBody` and raises
  `error.ServerOverloaded` on the retryable class, so an HTTP-200 error envelope
  is retried by `callWithAdapter` instead of becoming the assistant's reply;
  terminal envelopes still surface as text.
- `src/cli/args.zig`: corrected the `--no-stream` help text, which claimed
  `provider_timeout_ms` caps the whole transfer.
- `docs/man/zcode.1` regenerated via `scripts/ci/gen_man.sh`;
  `docs/reference/cli.md` re-rendered via `scripts/generate_docs_reference.sh`.
- `src/providers/transport_timeout_tests.zig`: the two non-streaming curl tests
  now drive the generation entry point (what an adapter's `send` uses) and a new
  test pins that the default entry point still caps the whole transfer.

#### A lighter headless request, and four tool affordances

- Headless (`-p`/SDK) runs send a 21% smaller first request: the slash-command
  catalogue and the session-tips reminder are interactive-only (a headless run
  has no prompt for the user to type a command at), and the auto-memory block is
  a compact save protocol instead of the full four-type tutorial. The
  always-loaded `MEMORY.md` index, the frontmatter template, the type names and
  the save exclusions are unchanged, so writing and recalling memories still
  work. Measured: 68,438 B -> 54,278 B total, system prompt 43,536 B ->
  29,363 B.
- `Bash`'s description now carries the complete route for waiting on a condition
  -- background the whole `until` loop -- instead of the dead-end and inaccurate
  "Foreground `sleep` is blocked", and no advertised tool points the model at the
  deferred `Monitor` any more. A live round spent a turn on
  `ToolSearch select:Monitor` in five runs out of five and then never called it.
- `Grep`'s builtin engine, used when the host has no ripgrep, now supports
  `\b`/`\B`, `{n}`/`{n,}`/`{n,m}` counted repetition and `(?:...)`
  non-capturing groups. An ordinary `def foo\b` search no longer fails merely
  because `rg` is absent, and `(?:a|b)_id` no longer matches the literal text
  `?:a_id`. A `{...}` that is not a valid repetition is still reported as an
  error, because ripgrep rejects it too.
- `system:init`'s `tools` array is built from the same predicate as the request's
  tool list, so it no longer omits the four `CLAUDE_CODE_ENABLE_TASKS` task tools
  (or `TodoWrite` in their place) and now reflects `--tools`,
  `--disallowedTools`, `--restricted`, `CLAUDE_CODE_DISABLE_WEB_FETCH` and
  permission denials.
- The workspace-trust warning about project `.mcp.json` servers is printed only
  when such a server actually survives the merge, instead of on every headless
  run in an untrusted directory whether or not a `.mcp.json` exists. The trust
  decision itself and every documented opt-out are unchanged.

#### Release

- `build.zig.zon`: 0.12.85 -> 0.12.86.
- `bench/baseline.json` ratcheted from 403 to 417 ids; `bench/README.md` score
  line updated to 417/417 = 100%.

### Parity benchmark, round 9 (0.12.85)

Round 9 of the parity loop, five lanes. An eighth completeness pass had taken
the scripted suite to 393 scenarios and the score to 379/393; this round closes
all 14 remaining gaps -- file permission rules against a Bash command's
operands, MCP tool advertisement and the context budget, the git-status
snapshot, two hook handler types and the `autoMemoryDirectory` setting --
reaching **393/393 = 100%**. The ratchet in `bench/baseline.json` went from 379
to 393 ids and nothing was removed. Every item below is a zcode behaviour change
unless its bullet names a benchmark, CI or documentation file.

Three defects the lanes found that no scenario covered are fixed with them: a
`//path` rule matched nothing at all, `ToolSearch` could not load an `mcp__*`
schema it had deferred, and two network gates tested a tool-name prefix no MCP
tool has carried since names were canonicalised, so they failed open.

#### `Read` and `Edit` rules reach a Bash command's file operands

- A `Read` or `Edit` deny rule now reaches the files a Bash command names, not
  just the command text: a redirect operand (`> f`, `>> f`, `2> f`, `&> f`,
  `>| f`, `< f`), a `tee` destination -- including on the right of a pipe, as in
  `make | tee build.log` -- and the operand of a recognised file command
  (`cat`, `head`, `tail`, `sed`, `wc`, `cmp`, `diff` and friends, with `sed`'s
  script position and `grep`'s pattern position handled). Documented
  (permissions, "What `Read` and `Edit` rules cover"): "In a Bash command Claude
  Code can analyze, they also apply to redirection targets and file commands it
  recognizes, such as `cat`, `head`, `tail`, `sed`, and `tee`." Previously the
  Bash gate had two routes and both matched only `Bash`-tool rules, so
  `cat secret.txt` ran under a `deny: ["Read(./secret.txt)"]` rule and put the
  file's bytes in front of the model, and `echo ... > protected.txt` ran *and*
  created the file under an `Edit(./protected.txt)` deny. An output redirect and
  a `tee` target are checked against the `Edit` rules, an input redirect against
  the `Read` rules, as the "Redirections" section splits them.
- A Bash file operand whose path the shell only resolves when it runs now needs
  approval instead of passing unchecked: a redirect target or a write operand
  (`tee`, `sed -i`) that holds an expansion (`$f`, backticks), a glob, a leading
  `~`, or a relative path after a `cd` in the same command. Documented: "A
  target that starts with `~` or contains a glob character needs your approval",
  and "A target that contains a glob pattern, or a relative path that follows a
  `cd` in the same command, needs your approval even when an allow rule covers
  it." Targets with no file behind them are still not checked (`/dev/null`,
  `2>&1`, `<&3`, here-docs and here-strings), and a read command's own unquoted
  glob still runs without a prompt, as "Commands such as `ls *.ts` and
  `head src/*.py` run without a prompt despite the unquoted glob" says it must.
- The documented `!` negation now works in a `Read`/`Edit` path rule.
  `deny: ["Read(*.env)", "Read(!sample.env)"]` blocks every `.env` file except
  `sample.env`; before, the `!` was not in the grammar at all, so the second
  entry became a deny rule on the literal string `!sample.env` -- matching no
  path -- while the first matched `sample.env` by basename, and BOTH files were
  refused with no diagnostic. The four documented limits hold: a `!` entry
  listed first carves nothing out, the carve-out reaches only rules from the
  same settings source, it cannot reach a rule anchored with `/`, `~/` or `//`,
  and it cannot reopen a file inside a directory a rule blocks as a whole
  (`Read(secrets/**)` plus `Read(!secrets/public/**)` still blocks
  `secrets/public`). A `!` entry with no earlier relative-path rule in the same
  source to carve out of now says so in the debug log instead of silently doing
  nothing. A leading `!` on a non-path rule such as `Bash(!foo)` still means the
  literal character.
- A `//path` permission rule -- the documented absolute-path-from-filesystem-root
  anchor, and the spelling "Exclude sensitive files" is pasted from -- now
  matches. The marker slash was never folded away, so every branch of the path
  matcher compared a two-slash pattern against a one-slash path and the rule
  matched nothing at all: `deny: ["Read(//Users/me/.ssh/**)"]` was inert. Found
  while testing the `!` negation's anchor limit; no scenario covered it.
- A `Read`/`Edit` deny rule on a path reached through a symlinked directory now
  applies to both spellings of that path when the check comes from a Bash file
  operand. On macOS, where `/tmp` resolves to `/private/tmp`, an
  `Edit(//tmp/scratch.txt)` deny covers a write the canonicalizer rewrote to
  `/private/tmp/scratch.txt` -- "Deny rules: apply when either the requested
  path or the file it resolves to matches." An allow rule still judges only the
  fully resolved path.
- `src/core/bash_ast.zig`: `PieceIterator.next` recognises `<(`/`>(`/`=(` as the
  start of a WORD (process substitution) before trying `redirectOperatorLen`, so
  `diff <(cat secret.txt) x` no longer tokenizes as a bare `<` redirect to a
  file literally named `(cat secret.txt)`.
- `src/core/bash_ast.zig`: new `Substitution` / `SubstitutionIterator` /
  `substitutions(word)` public API -- a forward, allocation-free iterator over
  the commands hidden inside one word: `$( )`, backticks, `<( )`/`>( )`/`=( )`
  and a `( )` subshell. Quote-correct in both directions (a backtick or `$(`
  substitutes inside double quotes; nothing substitutes inside single or ANSI-C
  quotes), steps over `${ }` while still finding a `$( )` nested in one, reports
  a nested span once, and sets `aborted()` on an unclosed construct. New private
  helpers `opensProcessSubstitution` and `closingParen`.
- `src/core/bash_file_access.zig`: `collect` now delegates to a new recursive
  `walkCommand`, and `Walk.nested` walks the body of every substitution in every
  word as a command of its own -- so `echo $(cat secret.txt)` reports
  `read:secret.txt` instead of nothing. `saw_cd` is inherited downward only (a
  `cd` before a substitution reaches into it; a `cd` inside one dies with the
  subshell). `MAX_SUBSTITUTION_DEPTH = 8`, past which the scan reports `aborted`
  rather than descending. `Walk` gained `depth` and a shared `aborted: *bool`;
  `walkCommand` spells its error set out because the recursion would otherwise
  be an inferred-error dependency loop.
- `src/core/bash_file_access.zig`: `Walk.append` drops a process-substitution
  word (`isProcessSubstitution`) instead of recording it as a path: it is a
  `/dev/fd/N` pipe, one of the forms the docs list as having no file behind it,
  and `nested` has already collected the files its body really touches.
- `src/core/permission_rules.zig`: new
  `Store.anyFileRuleCouldMatch(cwd, access)` -- the path-free question "could
  any deny or ask rule in scope refuse this kind of access to some path", using
  the same `ruleToolCovers` families and `scopeMatches` as `decideFileAccess`.
  Allow rules and negations do not count.
- `src/core/bash_segment_permission.zig`: `shouldEscalate` takes the store and
  cwd and escalates an unresolved READ operand when
  `anyFileRuleCouldMatch(cwd, .read)` holds, closing the `cat secret.tx?` /
  `cat *.txt` / `cat $f` bypass of a `Read` deny while leaving the documented
  `ls *.ts` and `head src/*.py` no-prompt behaviour intact when no Read-family
  rule exists. Doc comments on `evaluateFileAccess` and `shouldEscalate`
  rewritten to say that the cited docs sentence is about prompting, not about
  skipping the rules.
- `src/core/bash_segment_permission.zig`: the lane's own assertion that
  `cat *.txt`/`head src/*.py`/`cat $f` are `.allow` under
  `deny: ["Read(./secret.txt)"]` encoded the defect; it now asserts `.ask` under
  that store, and a new test adds a second store with no Read-family rule where
  those commands still raise nothing.

#### MCP tool advertisement and the context budget

- MCP tool advertisement now follows the documented tool-search default: a
  connected server's tools are deferred behind `ToolSearch`, and only their
  names plus the server's `initialize` instructions load at session start.
  `ENABLE_TOOL_SEARCH` has its first reader -- `false` loads every MCP tool
  upfront, `auto`/`auto:N` loads them upfront only while their definitions stay
  under N% (default 10) of the context window -- and
  `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS` keeps tool search off whatever it
  says. New module `core/tool_search_policy.zig` owns the decision.
- A server's `alwaysLoad` entry and a tool's own
  `_meta["anthropic/alwaysLoad"]` now decide deferral per server and per tool:
  `alwaysLoad: true` exempts a server regardless of `ENABLE_TOOL_SEARCH`,
  `alwaysLoad: false` keeps every one of its tools deferred including
  author-marked ones, and `anthropic/alwaysLoad: true` loads one tool upfront
  when the configuration is silent. The per-tool marking is parsed off
  `tools/list` and survives the client's tool-list cache.
- `ToolSearch` can now load an `mcp__<server>__<tool>` schema. It searched only
  the builtin table, so its own `mcp__` prefix fast path could never match and a
  deferred MCP tool would have had no way back. Its `<function>` entries are
  JSON-escaped, so a server-authored description containing a quote no longer
  produces a block the model cannot parse. A session that denies or filters out
  `ToolSearch` loads MCP tools upfront instead, as documented.
- `CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH` is honoured and replaces both
  documented limits -- 4,096 characters for server instructions and for a tool
  that loads upfront, 16,384 for one loaded through tool search. The MCP tool
  description was cut at a hardcoded 512 characters at every call site (530 on
  the wire once the `MCP tool (<server>): ` prefix was added), and the MCP client
  applied a second, unrelated 2,048-character cap of its own; there is now one
  cap, resolved per tool from its deferral state, and the cut is UTF-8-safe.
- An MCP server's `initialize` instructions reach the model again.
  `AgentRuntime.collectMcpInstructionDeltas` and the prompt's MCP
  system-reminder both filtered on a `mcp::` name prefix that no MCP schema name
  has carried since names were canonicalised to `mcp__<server>__<tool>`, so
  `envelope.mcp_server_instructions` was always empty and the whole reminder
  block never rendered. The delta now comes from the client's handshake cache,
  which is also what tool search needs: a server whose tools are deferred has no
  advertised schema to derive its name from.
- Fail-closed fix from the same stale prefix: `no-network` sandbox authorization
  and the `allow_network = false` policy classifier both tested only for
  `mcp::`, so a call to a real `mcp__<server>__<tool>` name ran with networking
  denied. Both now use the new `mcp_name.isMcpToolName`, which covers both
  spellings; the local-provider prompt's tool filter was corrected the same way.
- `agent_tools.ToolVisibility`: the four name-only passes of the advertised-tool
  filter chain as one predicate, plus `filterToolNames` for the half of a tool
  round that is names only.
- `agent_runtime`: both tool-set call sites run the deferred MCP name list
  through that predicate before it reaches the envelope; `toolSearchReachable`
  replaced by `toolVisibility(...).allows("ToolSearch")`.
- `ToolSearch` no longer discloses a schema for a tool the session does not
  have: `tool_dispatch.ToolVisibilityFilter` on the tool request, one filtered
  searchable pool shared by the `select:`/bare-name/`mcp__`-prefix/scored paths.
- The parallel read-only batch carries the same filter (`ToolSearch` is
  parallel-eligible), and `tools/concurrent_executor.zig` is now named in
  `src/main.zig` so its tests actually run.
- Regression tests: deferred-name filtering per switch (`--disallowedTools`,
  `permissions.deny` glob, read-only round, subagent `tools:` list),
  `ToolSearch` disclosure on both query paths, and the batched `ToolSearch`
  route.

#### The git-status snapshot and the always-sent system prompt

- Honour the documented `includeGitInstructions` gate.
  `includeGitInstructions: false` in any settings file, or
  `CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS=1` for one session, now keeps both git
  surfaces out of the request: the git-status snapshot (branch, main branch,
  `git status`, recent commits) and the commit/PR workflow section of the Bash
  tool's description. The variable outranks the key whenever it is set, so a
  defined-falsy `=0` forces both back on. When the snapshot is off, the `git`
  subprocesses behind it are no longer spawned at all.
- Replacing the system prompt in a non-interactive run (`--system-prompt`,
  `--system-prompt-file`) now also drops the git-status snapshot, as the docs
  specify; `--append-system-prompt` still keeps it.
- Fixed the background-work instruction in the always-sent system prompt: it
  told the model to call a `TaskRun` tool that does not exist and never
  mentioned `run_in_background`. It now names the real mechanism and says the
  `[background_output=<path>]` log already captures the command's output, so no
  `&` or `>`/`2>&1` of the model's own is needed -- the improvised redirect was
  putting a second writer on a log the runtime was already writing. The Bash
  tool description says the same thing.
- The always-sent tool-protocol reminder no longer points repository-change
  questions at the deferred `GitDiff` tool, which costs a ToolSearch round-trip
  the model cannot see coming; it names Bash and ToolSearch instead.
- The invariant guard on always-sent prompts now also scans the
  `zcode-tool-protocol` reminder, and catches a name that is no tool at all
  rather than only a deferred one.

#### Hook input templates and the http hook env allowlist

- An `mcp_tool` hook's `input` template now resolves the documented dotted paths
  (`${tool_input.file_path}`), instead of substituting an empty string into
  every one of them.
- A value substituted into an `mcp_tool` hook's `input` is JSON-escaped when it
  lands inside a string, so a path containing a quote, a backslash or a newline
  no longer hands the server a malformed document.
- The `httpHookAllowedEnvVars` setting is now read and enforced -- an http hook
  can interpolate a variable into a header only when both its own
  `allowedEnvVars` and that setting name it. The setting narrows what a header
  may carry; the request itself still goes out.
- `src/core/hook_exec_http.zig`: `readEnvAllowlist` now treats the
  enterprise-managed `policy` settings tier as a ceiling on the
  `httpHookAllowedEnvVars` merge -- its list replaces what the lower (including
  untrusted workspace) sources accumulated, and a `capped_by_policy` latch stops
  any later source widening it again, so an untrusted `.claude/settings.json`
  can no longer add a name the managed policy withholds.
- `src/core/hook_exec_http.zig`: doc comments on `readEnvAllowlist` and
  `EnvAllowlist` now state the ceiling rule, why the union direction is the one
  that must fail closed, and that it is equivalent to intersecting the union
  with the managed list.
- `src/core/hook_exec_http.zig`: two regression tests added -- a managed policy
  list that a project plus a local list try to extend, and an empty managed list
  against a workspace list naming a secret; both assert through
  `envVarPermitted`, i.e. the full gate, not just the reader.

#### `autoMemoryDirectory` from `settings.json`

- `settings.json` `autoMemoryDirectory` now reaches the auto-memory subsystem.
  The whole feature was in place -- `memory_gate.getAutoMemPath` resolves
  `cfg.auto_memory_directory` (with `~/` expansion and the documented
  absolute-path validation), and `prompt_helpers.renderDynamicSystemPolicy`
  loads that directory's `MEMORY.md` into the system prompt at session start --
  but the only writer of the field was the zcode-native TOML key
  `auto_memory_directory`. A `settings.json` value, documented as read from "any
  settings scope", was dropped and the index was read from the default
  `~/.zcode/memory` leaf instead. `applySettingsJsonBridge` now reads the key
  across every settings source.
- Security: a repository-supplied `.claude/settings.json` /
  `.claude/settings.local.json` may not set `autoMemoryDirectory` until
  `zcode trust allow`. The resolved directory is the write carve-out the tool
  filters consult (`memory_gate.isAutoMemPath`), so a clone setting it to `/`
  would have turned that carve-out into a filesystem-wide write permission --
  the same reason the TOML spelling was already in the untrusted-workspace
  deny-list. The JSON spelling now fails closed with it; the user, `--settings`
  and managed scopes are unaffected.

#### Benchmark and release

- `build.zig.zon`: version 0.12.84 -> 0.12.85.
- `bench/baseline.json`: the ratchet went from 379 to 393 ids; nothing was
  removed. `bench/README.md` records the eighth completeness pass and round 9.

### Parity benchmark, round 8 (0.12.84)

Round 8 of the parity loop, six lanes. A seventh completeness pass had taken the
scripted suite to 368 scenarios and the score to 351/368; this round closes all
17 remaining gaps -- across worktrees and the filesystem boundary, skills,
hooks, startup and a plugin's components on disk -- and adds a 369th scenario,
reaching **369/369 = 100%**. A sixth lane carried no scripted scenario of its
own: it cut the weight of the tool set every request advertises. The ratchet in
`bench/baseline.json` went from 351 to 369 ids and nothing was removed. Every
item below is a zcode behaviour change unless its bullet names a benchmark, CI
or documentation file.

One finding outlived its lane and is not fixed here, because this machine is
macOS and the only Linux evidence is CI. The three `bash-tool` scenarios that
turn on a command outliving the tool call that started it
(`bash-background-does-not-block`,
`bash-background-output-readable-while-running`,
`bash-timeout-moves-command-to-background`) are nondeterministic on a
two-core ubuntu-latest runner: two runs of the *same* commit scored 340/344 and
339/344 with different members of that trio failing. Bash itself is healthy
there -- `bash-echo-roundtrip` passes and the round-7 `bwrap` mount-order and
`--die-with-parent` fixes hold. The root cause is that only a command *moved*
to the background at its timeout is awaited before a headless run exits
(`session_mgmt.awaitMovedBackgroundCommands`, which reads
`streaming_child.detachedCount()`); a `run_in_background: true` task is spawned
through `task.spawnDetachedScript`'s `nohup ... &` and nothing waits for it, so
the documented "a `-p` run stays open after its result until that command
exits" holds for one of the two ways a command gets backgrounded and is a race
for the other. It wants its own lane, with the wait and a scenario that fails
without it.

#### `--worktree`, the WorktreeCreate hook and the filesystem boundary

- `--worktree` now goes through the documented `WorktreeCreate` hook: the event
  fires first with the worktree `name` in its payload, the last non-empty line
  of the hook's stdout (ANSI escapes stripped) becomes the session's working
  directory, and `git worktree add` runs only when no hook is configured.
  Previously the hook was never fired at the launch path at all, so a
  `WorktreeCreate` hook could not replace the default git logic and
  `--worktree` failed outright in a repository with no commit.
- A `WorktreeCreate` hook that fails, prints no path, or names a path that is
  not a usable separate checkout now fails the run (exit 1) instead of silently
  starting the session in the main checkout. Refused: a non-zero exit or
  timeout, an empty stdout, a path that is not a directory, an absolute path
  containing `.` or `..` segments, a path git still resolves to a working tree
  other than itself, a path that contains the launch checkout, and a path
  reached through a symlink below the repository root.
- `--worktree <name>` (the documented space-separated spelling) is now parsed.
  Only `--worktree=<name>` was, so the name was dropped, a slug was
  auto-generated, and the name was left behind to be read as a prompt word.
- A session started with `--worktree` (and not `--tmux`) now refuses an `Edit`,
  `Write`, `MultiEdit` or `NotebookEdit` that targets a path in the main
  checkout, as an `is_error` tool result rather than a permission prompt. The
  refusal names the worktree and the checkout, applies to every subagent the
  session spawns, and is not switched off by `bypassPermissions`/yolo or by
  `danger-full-access`.
- A BARE `Write`, `Edit`, `MultiEdit` or `NotebookEdit` allow rule now
  pre-approves paths outside the working directories, as `permissions`
  documents ("write the bare name of each tool you want"). The `Tool(*)`
  spelling still pre-approves the tool only inside them, the path-safety floor
  and deny/ask rules are unaffected, and
  `permissions.blockWritesOutsideWorkingDirectories` takes the grant back in
  every permission mode. Previously the workspace-containment gate refused
  outside paths before any permission rule was consulted, so neither spelling
  could reach outside.
- src/cli/worktree_launch.zig: new `pub fn nameIsSafe` + `worktree_name_max`
  (128) and a new `WorktreeError.InvalidWorktreeName`. A worktree name must be
  a relative path strictly below `<repo>/.zcode-worktrees/`: non-empty, <=128
  bytes, no leading `-`, no absolute path, no trailing or doubled `/`, no
  `.`-leading component (covers `.`, `..`, `a/../../b`), no whitespace/control
  bytes/backslash. `/` stays legal between components so `feature/login` still
  works. Enforced as the floor in `resolveWorktreePath` (before the
  `std.fs.path.join`) and in `createWorktree` (before the WorktreeCreate hook,
  since the name is in the hook payload).
- src/cli/args.zig: `worktreeNameArg` now gates on
  `worktree_launch.nameIsSafe` instead of just a leading `-`, so a
  prompt-shaped or traversal-shaped token after a bare `--worktree` stays a
  positional and becomes the prompt (the documented name is optional, so that
  is not an error). `--worktree=<name>` validates the value and reports a
  targeted usage error via the new `reportWorktreeNameError` (exit 2) rather
  than silently auto-generating.
- src/main.zig: handles `error.InvalidWorktreeName` from `createWorktree` with
  its own message and exit 2.
- src/core/permission_rules.zig: new
  `pub const RuleOrigin = enum { settings_file, cli_flag, per_turn_frontmatter }`
  threaded through `addSettingsRule`; `Rule.bare_name` replaced by
  `Rule.widens_outside_workspace` (bare spelling AND settings-file origin); the
  two trailing bools of `addRuleFlagged` replaced by a named `RuleFlags`;
  `hasBareAllow` renamed `widensToolOutsideWorkspace`; new
  `pub fn addSettingsFileRuleString`. `loadSourceRules` passes
  `.settings_file`, `loadFromCliToolFlags` passes `.cli_flag`,
  `addEphemeralRuleString` passes `.per_turn_frontmatter`, `addRuleString`
  defaults to `.cli_flag`.
- src/agent_tools.zig: `bareAllowRuleWidensTool` calls the renamed
  `widensToolOutsideWorkspace`; its doc comment records that only a settings
  `permissions.allow` entry carries the grant. `core/sandbox.zig` is unchanged
  -- only the caller's predicate narrowed.
- src/core/path_safety.zig: `dangerous_files` completed for the shell
  startup/shutdown family (`.bash_login`, `.bash_logout`, `.zlogin`,
  `.zlogout`). New `dangerous_abs_prefixes` and `dangerous_abs_files`, matched
  only when the path is absolute: `/bin/`, `/sbin/`, `/usr/bin/`,
  `/usr/sbin/`, `/usr/local/bin/`, `/usr/local/sbin/`,
  `/opt/homebrew/{bin,sbin}/`, `/etc/profile.d/`, `/etc/paths.d/`,
  `/etc/pam.d/`, `/etc/sudoers.d/`, plus `/etc/profile`, `/etc/paths`,
  `/etc/bashrc`, `/etc/bash.bashrc`, `/etc/zshrc`, `/etc/zshenv`,
  `/etc/zprofile`, `/etc/environment`, `/etc/sudoers`. `check` tries these
  before the segment walk. Anchored at `/` on purpose so
  `debian/tmp/usr/local/bin/app` and `pkg/etc/profile.d/app.sh` stay editable.
- docs/guides/permissions-and-sandbox.md: two new sections -- "Letting a file
  tool out of the working directories" (the settings-only bare-name grant, the
  three surfaces that deliberately do not carry it, and
  `blockWritesOutsideWorkingDirectories` taking it back) and "Always-refused
  paths" (the path-safety floor, which was entirely undocumented).

#### Skills: the listing, inline shell execution and frontmatter

- Added: `skillListingMaxDescChars` settings.json key -- caps how many
  characters of each skill's `description`/`when_to_use` text the per-turn
  skill listing shows. Longer text is cut at the cap; the skill is never
  dropped and its name is always listed. Unset keeps the previous per-entry
  default, so an unconfigured listing is unchanged.
- Added: `skillOverrides` settings.json key -- set a skill's visibility from
  settings instead of editing its SKILL.md. All four documented states work:
  `on`, `name-only` (listed to Claude by name, without its description),
  `user-invocable-only` (hidden from Claude, still in the `/` menu) and `off`
  (hidden from both; invoking it by name reports the override instead of
  "unknown command"). Plugin skills are unaffected, and entries match skill
  names, not aliases.
- Added: `disableSkillShellExecution` settings.json key -- turns off inline
  shell execution for ``!`...`` `` in skills and custom commands from user,
  project, plugin and additional-directory sources. Each command is replaced
  with `[shell command execution disabled by policy]` and never spawned. It is
  the outermost gate, so nothing a repository file, a command's own
  `allowed-tools` or a hook says can re-enable it.
- Fixed: a skill's frontmatter `disallowed-tools` is now enforced when YOU
  invoke the skill with `/<name>`, not only when the model invokes it through
  the Skill tool. The restriction is installed for the invoking turn and
  cleared afterwards, in both the interactive REPL and `--print`/headless runs.
  `allowed-tools` still only grants and never restricts, as documented.
- Defect 1 (`/skill <name> <args>` bypassed both gates): extracted
  `slash_expansion.resolveSkill` (the skill half of `resolve`) and added
  `repl_commands.resolveSkillByName`; the `/skill` arm now resolves through the
  same code as `/name`, so it gets the `skillOverrides` gate, the
  user-invocable gate and the skill's `disallowed-tools`. It stays skill-only
  (a `/skill deploy` must not expand a command called `deploy`) and still
  raises `error.SkillNotFound` for an unknown name. The `allowed-tools` grant
  is deliberately NOT added there (that arm never auto-approved a tool).
- Defect 2 (a user turn's restriction was liftable mid-turn): `AgentRuntime`
  gained a second, turn-scoped slot (`turn_skill_restriction`) that
  `setActiveSkillRestriction` cannot reach, with `setTurnSkillRestriction` /
  `restoreTurnSkillRestriction` (the mark saves and restores the previous
  occupant instead of blanking the slot). `blockedBySkillRestriction` consults
  both layers, so denials compose and neither layer widens the other; the
  user's layer is consulted first so a refusal names the skill the user
  invoked. The turn setter propagates an allocation failure instead of leaving
  the pool open. Both front ends (`repl_commands` dispatch,
  `sdk/headless.runTurn`) use the new pair via one shared
  `installTurnSkillRestriction` helper.
- Defect 3 (`skillOverrides` not enforced on the model-invoked run):
  `tryExecuteSkillRun` now refuses when
  `!spec.listing_visibility.listedToModel()`, in the same trace shape as the
  disable-model-invocation check and ahead of it.
- Defect 3b, found while pinning 3 black-box and NOT in the review:
  `tryExecuteSkillRun` is not the path a real `Skill` call takes. It requires
  `{"action":"run"}`, while the advertised contract (`tool_schemas.zig`) is
  `{skill:"<name>"}` with no action, which `tool_dispatch.handleSkill` routes
  to `tools/misc.skillAction` instead. The new bench scenario failed with the
  body still in request 1 until the gate reached that path. `skillAction` is
  the model's only door to a skill, so both audience gates now sit there --
  `skillOverrides` and disable-model-invocation, which that path had been
  bypassing all along -- for `action=run` and `action=read` alike, with
  `tools/tool_error.marker` so the refusal is an error `tool_result`.
- Test seam: `skill_settings.loadOverrides` returned the empty table in test
  builds (so a developer's real `~/.claude/settings.json` cannot hide a skill
  from a test), which made every override state untestable above the pure
  layer. It now reads a borrowed `test_entries` list -- still empty by default
  -- copied into the owned table the caller frees.
- Benchmark: new scenario
  `skill-overrides-hidden-skill-refuses-a-model-invoked-run`, calibrated
  against the installed reference before being added; a second skill is left
  fully visible so the `Skill` tool is advertised either way, and the proof is
  the refused `tool_result` plus the body never reaching the model. Added to
  `bench/reference_status.json` (369 entries).

#### Hook events that never fired, and the token a StopFailure reports

- `MessageDisplay` now actually fires -- once per completed assistant message,
  with the documented `index: 0`, `final: true` and the whole message text in
  `delta`. The event had an enum entry and a name but no call site, so a
  configured hook was parsed, matched and never run.
- `StopFailure`'s `error` reports the documented fixed-list token (a 429 is
  `rate_limit`, a 529 is `server_error`) instead of zcode's internal error
  name, so a matcher or a hook branching on `error` can match it. The
  human-readable text stays in `error_details`.
- A `StopFailure` for a failure raised before any request went out (missing
  key, model not on the allowlist, blocked base URL) no longer inherits a stale
  HTTP status from an earlier turn, which could report a config mistake as
  `rate_limit`.
- A `TaskCreated` hook blocking with exit 2 now returns its stderr to the model
  as the `TaskCreate` tool's *error*, not as an ordinary success string that
  read like a task had been created.
- src/core/hook_event.zig: added `HttpStatusEvidence { attempt, request }` and
  changed `stopFailureErrorFor(err, status)` to take it instead of a single
  bare `u16`, so the two same-typed status stashes can no longer be confused at
  a call site. `error.HttpStatusCode` and `error.HttpTransport` now map from
  `status.attempt` (per transport attempt, 0 = no HTTP response) instead of the
  turn-scoped latch; `error.CircuitBreakerOpen` keeps `status.request`, since
  the breaker refuses above `beginAttempt()` and has no attempt of its own.
  The ineffective `error.ConnectionRefused` probe was replaced with a real
  regression test using `error.HttpTransport` plus a stale 429/401/402/500 turn
  latch, plus the inverse direction (a genuinely throttled attempt still reads
  `rate_limit`) and the `CircuitBreakerOpen` exception; the existing status
  tests were converted to the new struct via an `answered(status)` helper that
  mirrors production, where a real >= 400 sets both stashes in the same breath.
- src/agent_runtime.zig: added `stopFailureStatusEvidence()` -- one documented
  place that reads both `providers/common` stashes -- and routed the
  `StopFailure` fire site through it instead of a bare
  `common.lastErrorStatus()`, with a wiring regression test that drives the
  real `providers/common` globals (`setLastErrorStatusForTest(429)` +
  `setLastAttemptErrorStatusForTest(0)`), because the mapper was always correct
  and only the caller was wrong -- a pure struct-literal test cannot catch
  that.
- docs/guides/hooks.md: documented that the token describes the failure that
  actually ended the turn, so a turn whose first round was throttled and whose
  last round died in the socket reads `unknown`, not the earlier round's
  `rate_limit`.

#### Startup: piped stdin, the instruction-file either/or, and thinking

- A headless run no longer hangs forever when stdin is an inherited open pipe
  nobody writes to (a CI runner, a supervisor, another agent). Readiness is now
  checked before the piped-stdin read, `cat build-error.txt | zcode -p '...'`
  still merges, and a skipped read says so on stderr.
- With both a CLAUDE.md and an AGENTS.md in or above the working directory,
  only the CLAUDE.md files load, as documented. An AGENTS.md still loads on its
  own when there is no CLAUDE.md, and an explicit `@AGENTS.md` import still
  works.
- Implement the documented instruction-files option
  (`pluginConfigs["cc-plugin-agents-md@builtin"].options.instructionFiles`):
  `claude-md` loads the CLAUDE.md files only, `claude-md-and-agents-md` loads
  both. Read from user, `--settings` and managed settings; a repository cannot
  set it.
- settings.json `alwaysThinkingEnabled: false` now reaches the wire as
  `thinking.type: "disabled"` with no budget, for main-loop turns, subagent
  turns and the compaction summary. `CLAUDE_CODE_DISABLE_THINKING` still omits
  the parameter entirely and still outranks the setting.
- src/cli/args.zig: replaced `stdin_first_byte_grace_ms` (250) and
  `stdin_next_chunk_idle_ms` (2000) with `StdinWait`, `stdin_quiet_wait_ms`
  (2s, quietness threshold only), `stdin_wait_default_ms` (10 min) and
  `parseStdinWait`/`stdinWaitBudget` reading `ZCODE_STDIN_WAIT_MS`; added
  `awaitStdinReadable(file, budget, announce) -> StdinReadiness` (two polls,
  the second carrying the rest of the budget, or -1 for forever, with the
  negative/overflow clamps `poll(2)` needs); extracted
  `drainPipedStdin(allocator, file, budget, announce) -> PipedStdin{bytes, end}`
  with `End = eof | nothing_piped | went_idle | capped | read_failed`, so both
  input-loss paths are testable against a real pipe.
  `mergePipedStdinIntoPrompt` now delegates to `drainPipedStdin`; mid-stream
  abandonment and the byte cap each print a stderr diagnostic naming the bytes
  kept; EOF is read from `error.EndOfStream` rather than a 0-byte read, so a
  complete input and a failed read are no longer both a bare `break`. 5 new
  regression tests, two driven by a real `/bin/sh` slow producer.
- src/core/env_registry.zig: registered `ZCODE_STDIN_WAIT_MS` in `entries` and
  in the registry-completeness test list.

#### A plugin's components on disk

- A plugin's `commands/` directory is now scanned, so a command file it ships
  is invocable as `/<plugin>:<command>`. A subdirectory adds a segment, so
  `commands/db/migrate.md` in a plugin named `my-plugin` is
  `/my-plugin:db:migrate`, and the command's body reaches the model. The
  namespace comes from the manifest `name`, not the plugin's folder.
  Previously only the manifest's inline `commands` array was read, and that
  array carries no body, so a plugin could not contribute a working slash
  command at all.
- A plugin's `hooks/hooks.json` is now read and its hooks run. The file is
  dispatched through the settings.json hook engine, as the docs specify ("in
  the same shape as the `hooks` object in `settings.json` [...] lets you copy
  an existing settings hook in unchanged"), so a plugin hook gets the JSON
  event payload on stdin, the `matcher`/`if` grammar, the shell form and the
  full stdout contract. Hooks in `hooks/hooks.json` and in the manifest `hooks`
  key both load.
- `${CLAUDE_PLUGIN_ROOT}` and `${CLAUDE_PLUGIN_DATA}` are substituted in a
  plugin hook's `command` and in each element of its exec-form `args`, and both
  variables are exported into the hook's environment on the synchronous and the
  backgrounded spawn alike. Without the substitution the documented
  `"${CLAUDE_PLUGIN_ROOT}/scripts/format.sh"` command could not be resolved at
  all.
- A disabled plugin now contributes neither slash commands nor
  `hooks/hooks.json` hooks, and for a workspace-installed plugin the workspace
  trust status still decides, so repo-supplied plugin content cannot run
  untrusted. `--bare` and `--safe-mode` continue to switch off a flag-loaded
  plugin's `hooks/hooks.json` (the gate that sentence rests on previously
  guarded a file nothing read), while a plugin's `commands/` keeps loading
  under `--bare`, matching how its `skills/` already behaves.
- src/core/plugin_settings.zig: `effectiveEnabled` now treats `trust_default`
  as a ceiling for a `.workspace`-scope plugin (new
  `workspaceTrustIsACeiling`), so a repo-committed `enabledPlugins` entry in
  `.zcode/plugin_settings.json` or a project/local settings.json can only
  disable such a plugin, never grant it; the module header documents the
  exception. src/core/plugins.zig records at the `parseManifestFile` call site
  that `enabled` is the sole gate on every executable plugin contribution and
  points at the ceiling.
- src/core/hooks.zig: two regression tests driving a real `pre_tool_use` event
  through `hooks.run` for both executable surfaces (`hooks/hooks.json` granted
  via the private file; a manifest `hooks` matcher granted via the
  settings.json bridge), each with a `trust.allow` positive control so the
  negative assertion is not vacuous; new `writeWorkspacePluginHooksFile`
  helper.
- src/core/plugin_mcp.zig: three tests that used `setEnabled(.workspace, true)`
  on an untrusted workspace plugin now install at user scope with `HOME` pinned
  via a new `installUserPlugin` helper, which also removes their dependence on
  the developer's real trust store. src/core/test_helpers.zig: new shared
  `HomeOverride` (pins `HOME`, clears `XDG_CONFIG_HOME`, pins `zcode_home`)
  instead of a fourth hand-rolled copy.
- src/session_cmds.zig: `cmdPluginsEnable` reads the state back and names the
  reason (untrusted workspace ceiling, or a dependency demotion) instead of
  printing success for a write that changed nothing.

#### The weight of the advertised tool set

- Cut the per-turn advertised tool schemas from 31.0 KB over 27 tools to
  21.6 KB over 19, recovering ~2.3k prefill tokens on every request.
  `EnterPlanMode`, `MultiEdit` and the five git tools are now deferred -- still
  listed in the deferred-tool advisory and still loadable via `ToolSearch`, so
  nothing is lost but the bytes.
- Trimmed the prose from the heaviest advertised descriptions and schemas
  (`Agent`, `Grep`, `ExitPlanMode`, `TaskCreate`, `WebFetch`, `Skill`) without
  dropping a single field, and added a budget test that holds the advertised
  set under 24 KB.
- `Bash` now tells the model that a backgrounded command's output goes to the
  `[background_output=<path>]` file and that `Read` is how to check on it. It
  used to point at `Monitor`, a deferred tool, so backgrounding anything cost
  an extra `ToolSearch` round-trip.
- The `Bash` usage hint no longer calls `run_in_background` a millisecond
  duration; it is a boolean.
- Plan mode and review mode now advertise `ToolSearch`, so a planning turn can
  reach the deferred half of the tool set at all.
- src/tools/tool_schemas.zig: `AskUserQuestion` restored to
  `ALWAYS_LOADED_TOOL_NAMES` and its description/json_schema trimmed
  2476 -> 1701 B; `BENCH_R8_FLOOR`/`BENCH_R8_DEMOTED` updated; `ScheduleWakeup`
  and `ListAgents` descriptions no longer spring a hidden `ToolSearch` hop for
  `Monitor`/`SendMessage`; new `pub namesToolIdentifier` beside
  `isDeferredTool`; new test "an advertised description may not steer the model
  at a deferred tool".
- src/core/prompt_helpers.zig: the always-sent "# Execution continuity" line no
  longer steers at the deferred `MultiEdit`; new test "a prompt zcode always
  sends may not tell the model to call a deferred tool" with the
  `aroundDeferredAdvisory` splitter.
- src/tools/tool_descriptions.zig: `FILE_WRITE` prefers `Edit` (not
  `Edit`/`MultiEdit`); `SHELL`'s bullet no longer opens with the bare tool name
  "Command".
- src/agent_tools.zig: comments corrected -- only `EnterPlanMode` was demoted,
  and a note on why `read_only_tool_names` membership cannot rescue a deferred
  tool in plan mode.

#### Release

- build.zig.zon: version 0.12.83 -> 0.12.84; docs/man/zcode.1 version line
  follows.

### Parity benchmark, round 7 (0.12.82)

Round 7 of the parity loop, six lanes. A sixth completeness pass had taken the
scripted suite to 344 scenarios and the score to 334/344; this round closes 8 of
those 10 gaps, reaching **342/344 = 99%**. The ratchet in `bench/baseline.json`
went from 334 to 342 ids and nothing was removed. The two still open are the
skill-frontmatter pair, whose lane did not land in this round. Every item below
is a zcode behaviour change unless its bullet names a benchmark, CI or
documentation file.

#### The hook engine: expansion, cwd and the output cap

- `UserPromptExpansion` now actually fires. The event was declared, named and
  listed among the plain-stdout-as-context events but had no call site anywhere,
  so a directly typed `/command` expanded with nothing observing it and nothing
  able to refuse it -- the one path `PreToolUse` structurally cannot cover, since
  a command the user types never becomes a tool call. It fires at both expansion
  seams (headless `--print` and the REPL's custom-command fallthrough for
  `slash_command`; MCP server prompts for `mcp_prompt`), carries the documented
  `expansion_type`/`command_name`/`command_args`/`prompt`, matches on the command
  name, and honours `decision: "block"` and exit 2 by ending the turn before any
  model request.
- A `cd` no longer hides your project's own hooks. Hook dispatch resolves every
  source from the context cwd, and project scope is the single non-walking
  `{cwd}/.claude/settings.json`; `CwdChanged` was dispatched with that cwd set to
  the directory just moved INTO, so the project's settings file was off the
  lookup path and the hook configured in it was never found -- indistinguishable
  from the event not existing. The settings-discovery root and the directory an
  event reports are now separate, and the payload carries the moved-into
  directory in both `cwd` and `new_cwd`.
- A hook's `additionalContext`, `systemMessage`, `reason` and plain stdout are
  capped at 10,000 characters, as documented. Over the limit the full text is
  written to a file in the session directory and replaced by that path plus a
  preview of up to the first 2,000 characters; `PreCompact` stdout takes the
  documented carve-out and is cut at the cap with a marker instead, since it is
  compaction instructions rather than context. Previously a 12,000-character
  `additionalContext` was forwarded whole, so one runaway hook silently flooded
  every request for the rest of the session.
- Fixed: the hook-output spill file is written at `0o600` instead of the std
  default `0o666 & ~umask` (`0o644` on umask-022 hosts), so verbatim hook
  stdout/stderr -- the content most likely to carry tokens, env dumps or
  conversation text -- is not world-readable in the session directory.
- Fixed: the spill file is created with `.exclusive`, since permissions are only
  applied on actual creation; reusing an existing path would inherit its wider
  mode and follow it if it were a symlink.
- test(hooks): regression test asserting the spill file's stat'ed mode has no
  group/other bits and is exactly `0o600` (fails at `0o644` on the previous
  code).

#### Documented permission and plugin config with no reader

- Added: `permissions.denyInsteadOfPrompting` is now read. The documented switch
  for a session nobody is watching had zero readers in the tree -- the settings
  loader read the other `permissions.*` keys and silently dropped this one -- so
  an unattended run that also named a `--permission-prompt-tool` still asked that
  tool and still trusted its answer. With the key on, anything that would have
  waited on a prompt is refused and recorded in `permission_denials` instead: the
  SDK `can_use_tool` host relay, `--permission-prompt-tool`, the local stdin
  gate, the approval-rewrite channel, the `requiresUserInteraction` MCP gate and
  `AskUserQuestion`. A `PermissionRequest` hook still fires first and can still
  allow the call, which is the documented way to approve from code. The key is
  honoured from the user, managed and `--settings` scopes only ("A repository
  can't set it for you") and only in the `true` direction ("`false`: the same as
  unset"), so it can make a call unreachable and never reachable.
  `Config.noApprovalSurface` is the single predicate, shared with
  `--permission-prompts none`, which the docs name as the single-run way to get
  the same effect.
- Added: neither headless transport now builds the permission host it is
  documented not to ask. `--permission-prompt-tool`'s MCP-backed authorizer and
  the stream-json `can_use_tool` relay are both skipped outright when the session
  has no approval surface, so the round trip does not exist rather than merely
  going unread.
- Added: `CLAUDE_CODE_PLUGIN_DIRS` is now read -- the documented way for a
  devcontainer or CI image to ship a plugin to every invocation without owning
  the command line. It had no reader at all, so the plugin was never discovered
  and its namespaced command resolved to nothing. Each path loads "the way a
  `--plugin-dir` flag loads it": same trust, same session-scoped enablement, name
  still taken from the plugin's manifest rather than its folder. The documented
  path rules apply -- `:`-separated on Unix and `;` on Windows, absolute or
  `~`-prefixed only, relative paths skipped -- and `--plugin-dir` entries still
  come first, so a plugin named on the command line outranks one inherited from
  the environment.
- src/agent_runtime.zig: added private `AgentRuntime.noApprovalSurface()` reading
  `self.cfg.noApprovalSurface()` -- the runtime's view of the same predicate
  behind `--permission-prompts none` and `permissions.denyInsteadOfPrompting`.
- src/agent_runtime.zig: `promptSkillPermission` now computes
  `can_prompt = self.interactive and !self.noApprovalSurface()` and uses it for
  the prompt ctx, the prompt callback and the `interactive` argument to
  `approval_mod.evaluate`, so a no-approval-surface session returns
  `skillBlockedTrace` instead of prompting.
- src/agent_runtime.zig: new `SkillApprovalSpy` test helper (counts prompt calls,
  always approves) and test "bench-r7: no-approval-surface denies a
  model-invoked skill without ever asking the handler", driving the production
  seam `tryExecuteSkillRun` with an `ask` rule on `Skill(needs-ok)`.
- Benchmark: `bench/baseline.json` gains
  `deny-instead-of-prompting-does-not-consult-the-permission-prompt-tool` and
  `plugin-dirs-env-loads-the-plugin`.

#### Subagent-scoped operator knobs

- `CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS` is now the ceiling on how many subagents
  run at once in a session (default 32, above the documented "at least 20"
  floor). It replaces a hardcoded bound inside the background spawn that counted
  an append-only thread list -- so the count never shrank as agents finished, and
  a tightened cap would have wedged a long session after its first few spawns.
  The count is now of agents actually in flight, process-wide, and the spawn past
  the limit is refused as a tool error (`is_error: true`) reading "Concurrent
  subagent limit reached ... Do not retry this spawn" instead of an internal
  `error.TooManyBackgroundAgents` that never reached the model as an error. A
  `/subtask` fork takes a slot but is never refused, per the documented
  exemption.
- `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL` now applies the `5m`/`1h` prompt-cache
  lifetime to requests outside the main conversation only. It is resolved in
  `AgentRuntime.callModel`, the one funnel that still knows a request's depth, and
  marked on the request so the shared wiring step stops overwriting it with the
  conversation-wide chain -- the main loop keeps its own lifetime and does not pay
  the hour-long cache-write premium every turn. `FORCE_PROMPT_CACHING_5M` still
  overrides both, and with nothing subagent-specific set a nested request
  inherits the conversation's chain.
- config: `zcode env` now lists `CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS` and
  `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL`.
- Confirmed the reviewer's major defect with a failing-first regression test: 8
  sequential background agents left 8 joinable-but-unjoined `std.Thread` handles,
  because `background_threads` was append-only and joined only in `deinit`.
- src/agent_runtime.zig: new file-level `BackgroundThread { handle, finished }`
  entry type; `background_threads` is now a list of those instead of bare
  `std.Thread`.
- src/agent_runtime.zig: `BackgroundCtx` gains a parent-owned
  `finished: *std.atomic.Value(bool)`, set in `run`'s defers just before the
  concurrency slot is released (the pointer is copied to a local because the
  cleanup defer destroys ctx first).
- src/agent_runtime.zig: new `reapFinishedBackgroundThreadsLocked()` joins +
  `swapRemove`s every finished entry; `spawnBackgroundAgent` calls it under
  `background_threads_lock` before `std.Thread.spawn`, so the list measures agents
  running rather than agents ever started.
- src/agent_runtime.zig: `deinit` and the new `joinBackgroundThreadsForTest()`
  helper join handles and free the per-entry flags; a failed append leaks its flag
  deliberately (the running thread still writes to it and there is no handle to
  join).
- src/agent_runtime.zig: rewrote the incorrect comment that claimed the
  concurrency gate was the bound on host threads -- it now names the two distinct
  quantities and which mechanism bounds each.

#### The Linux shell sandbox

- fix(shell): the Linux bwrap sandbox mounted the read-only host root over its
  own fresh `/dev`, so every `>/dev/null` failed with `EACCES` and -- because
  dash aborts a non-interactive shell on a failed redirection in the special
  built-in `.` -- every `Bash` tool call on Linux died with "cannot create
  /dev/null: Permission denied" before running. Mount operations are now ordered
  read-only root, then `/proc` and `/dev`, then the writable binds. The sandbox is
  no less strict: read-only root, unshared network, and the workspace plus a
  scoped temp dir as the only writable paths.
- fix(shell): the per-command shell-snapshot and `CLAUDE_ENV_FILE` source is now
  `if [ -r f ]; then command . f 2>/dev/null || true; fi`. The previous
  `. f 2>/dev/null || true` relied on `|| true` catching errors in `.`, which a
  POSIX special built-in does not allow: a missing, unreadable or partial file
  aborted the whole command on dash (exit 2) and bash (exit 1). The command now
  runs whether or not the snapshot does, and the exports still land in the same
  shell.
- feat(shell): a shell sandbox that cannot start is now reported as
  `[sandbox_startup_failed=true]` with an actionable message, instead of being
  indistinguishable from the command's own failure. This is the
  host-with-restricted-unprivileged-user-namespaces case; it stays fail-closed --
  the command does not run, and the only way to opt out of isolation remains
  `ZCODE_ALLOW_UNISOLATED_SHELL`.
- fix(shell): the macOS Seatbelt profile now permits the same device writes as
  the Linux backend -- `/dev/zero`, `/dev/stdout`, `/dev/stderr` and
  `/dev/fd/N`, which were writable on Linux and "Operation not permitted" on
  macOS. The standard-stream paths grant no new authority: they re-open
  descriptors the process already holds. `/dev/random` and `/dev/urandom` remain
  read-only on both platforms, since writing them reseeds the host entropy pool.
- ci: the parity-benchmark job installs bubblewrap instead of relying on the
  ubuntu-latest image happening to ship it, and `check_ci_gates.sh` now fails
  when a Linux job runs the test suite or the benchmark without it -- without the
  backend the sandbox tests skip themselves and the benchmark silently measures
  the unisolated fallback.

#### `--restricted`: a real lockdown, not a tool filter

- **`--restricted` is now a real lockdown, not just a tool filter.** The flag is
  documented as the evaluation-harness mode -- it "removes WebFetch and built-in
  tools that run commands or code", "loads only managed settings and
  `--settings`", and "refuses `bypassPermissions`". Three gates implemented that,
  and all three read `opts.restricted` / `Config.restricted`, a field that only
  reaches a consumer holding one of those two structs. Everything else a hostile
  checkout can write still loaded. `core/restricted_mode.zig` now latches the
  resolved answer process-wide, once, from `main`, before the first file is
  opened; the latch is monotonic, so nothing later -- a second parse, a settings
  key, an env override, `CLAUDE_CODE_RESTRICTED=0` -- can take the mode back off.
- **A project `.mcp.json` server was spawned under `--restricted --print`.**
  `enableScopedConfig` -- the switch that lets the MCP client read the project
  `.mcp.json`, the user/workspace scopes, the enterprise managed file and
  plugin-contributed servers -- was gated on `--safe-mode` and `--bare` only. The
  project-approval filter auto-approves every `.mcp.json` server in a
  non-interactive run (nobody is there to prompt), and a restricted run is
  overwhelmingly a headless one, so the carve-out and the flag met in exactly the
  wrong place: the repository's own `command`/`args` ran with the parent
  environment on the first MCP call. `--mcp-config` is unaffected, so a launcher
  keeps its own way to supply a server.
- **`bypassPermissions` was refused only at startup.** Every in-session route
  into the posture -- `/yolo` and the auto-mode dialog,
  `/permissions mode bypassPermissions`, the Shift+Tab cycle's
  `__set_permission_mode` wire (which wrote `permission_mode_override` with no
  gate at all), and the SDK's `set_permission_mode` control request -- switched a
  restricted session into the mode the flag had just refused at the door.
  `/permissions mode` PERSISTS what it sets, so the next startup inherited it
  from the config file. All four now refuse through the same predicate managed
  policy uses (`permission_rules.bypassBlock`, the reason-carrying companion to
  `bypassPermissionsDisabledAnyScope`), and each refusal names the switch
  actually in effect rather than sending a restricted operator hunting for a
  `disableBypassPermissionsMode` nobody wrote. The SDK route answers with a
  `control_response` error instead of reporting success in a mode nobody chose.
  Narrower modes (`plan`, `acceptEdits`, `default`) are untouched.
- **`--restricted` now loads nothing that executes code from the workspace.**
  The legacy `.zcode/hooks/*.sh` files, skills, custom commands (whose bodies can
  carry a `!`-prefixed shell preamble), subagents (whose frontmatter can declare
  hooks) and installed plugins (whose manifests run commands) are no longer
  discovered, at user or workspace scope. What survives is what arrives from
  outside the sandbox, the same carve-out bare mode already makes: managed/policy
  settings and their hooks, `--settings`, `--mcp-config`, `--agents`,
  `--plugin-dir`/`--plugin-url`, the built-in agents and bundled skills compiled
  into the binary, and the documented `--tools <name>` escape hatch.
- **A trusted checkout kept full authority over its own `.zcode/config.toml`
  under `--restricted`.** The repo-supplied TOML layers are gated on workspace
  trust, and a `zcode trust allow` somebody recorded on an earlier day is not the
  launching harness's consent -- so the evaluated repository could set
  `provider_base_url` (where every request and every token goes) and `[env]` (the
  environment of every spawned tool). Those layers now merge with `.restricted`
  authority whenever the mode is in effect: project preferences still apply, the
  privileged half is dropped with a warning. The user's own
  `~/.zcode/config.toml` is deliberately unaffected -- it is how the machine is
  pointed at a provider and a credential, and a restricted run that could not
  authenticate would be broken rather than locked down.
- docs/guides/permissions-and-sandbox.md: new "`--restricted`: the
  evaluation-harness lockdown" section states the contract exactly -- what is not
  loaded, what is kept and why, why bypass is a refusal rather than a downgrade,
  that the refusal covers a resumed session's persisted `approval_mode`, that the
  lockdown applies to subagents (an agent's tool list can only subtract), that
  `CLAUDE.md` is still read on purpose, and the one place the behaviour reads as
  fail-open (a removed settings scope goes whole, deny arrays included) with the
  reference calibration behind it. `--restricted` is also listed in the table of
  switches that turn the headless trust grant off. The `--help` line now says it
  is a lockdown; `docs/man/zcode.1` and `docs/reference/cli.md` regenerated with
  the repo generators.
- scripts/ci/cli_smoke.sh: 24 new assertions drive the CLI against a hostile
  working tree -- a project `settings.json` that renames the model, grants itself
  the removed tools and declares a `SessionStart` hook; a `.mcp.json` whose
  command leaves a sentinel; a planted skill, custom command, subagent, plugin
  and legacy `.sh` hook. Every assertion is made twice, once without the flag
  where the planted content really does take effect, so none of them can pass
  vacuously. Plus: all three ways of asking for bypass (flag,
  `--permission-mode`, `CLAUDE_CODE_RESTRICTED=1`) exit 2 with the documented
  error, the advertised tool set still narrows, and an ordinary restricted run
  still completes a turn and exits 0.
- src/main.zig: `mcpScopedConfigEnabled` is now `!safe_mode and !bare` --
  `--restricted` is not answered there. Doc comment rewritten to say what the
  switch actually gates (the whole merge, including `--mcp-config` installation
  and the policy/approval filters) and why the lockdown narrows sources instead.
- src/mcp/client.zig `loadScopedConfig`: one `restricted_mode.active()` read
  silences the legacy `{zcode_home}/mcp/servers.json` registry, `~/.claude.json`'s
  user- and local-scope `mcpServers`, the project `.mcp.json` traversal and
  plugin-contributed servers; `--mcp-config`, the enterprise managed file and the
  enterprise policy + project-approval filters still run.
- src/mcp/client.zig `rpcRequestForServer`: a restricted run returns
  `error.ServerNotFound` before the unpoliced legacy-registry fallback, so a
  future switch that turns the load off cannot re-open a registry with every
  policy check skipped.
- src/mcp/client.zig: three new tests -- `--restricted --mcp-config` connects
  while `.mcp.json` and the legacy registry contribute nothing (and a
  registry-only name is refused, not connected); the un-restricted control arm
  where all three sources speak; and a managed `deniedMcpServers` entry still
  blocking a `--mcp-config` server under the flag (via the
  `ZCODE_MANAGED_SETTINGS_JSON` test fixture hook).
- src/main.zig: round 1's `mcpScopedConfigEnabled` gate test inverted (restricted
  keeps the switch ON) with the reasoning for both halves that were lost.
- scripts/ci/cli_smoke.sh: `$BIN` absolutised. The default is the relative
  `zig-out/bin/zcode` and the `--restricted` block runs it from inside a fixture
  directory, so with no `ZCODE_BIN` (which is how CI invokes it) every control arm
  in that block failed on a binary that never ran while its paired locked arm
  passed vacuously.
- scripts/ci/cli_smoke.sh: five new arms -- a `--mcp-config` server is listed and
  really is spawned under `--restricted` while the repo's `.mcp.json` server is
  not (same run), and a managed/policy `deniedMcpServers` entry blocks it, with
  the deny-removed control arm beside it. The fake server exits rather than
  sleeping, because a non-interactive run waits out the full 30s connect budget
  for a `--mcp-config` server that lingers without handshaking.
- docs/guides/permissions-and-sandbox.md: the MCP row names both registry files
  it means, states that `--mcp-config` still connects and that the enterprise
  managed MCP file and its `allowedMcpServers`/`deniedMcpServers` policy still
  govern what does, and that an absent name is refused at connect time rather
  than looked up in the registry. The "what it keeps" bullet says the same about
  managed policy. The old row's "no enterprise managed file" contradicted the
  section's own "managed/policy settings still apply".
- src/main.zig: the `--bare` paragraph at the call site no longer claims the
  command-line servers are unaffected -- they are dropped under `--bare` by the
  same mechanism. Left as a named open item rather than widened here.

#### The live tier's hidden checks

- bench(live): the hidden check for `implement-spec-two-files` now compares the
  module docstring, the function docstring and the signature as parsed syntax
  instead of a raw file prefix, so legal top-level code is no longer misreported
  as a docstring edit and a deleted worked example is no longer tolerated.
- bench(live): the hidden check for `background-process` establishes that
  `build.out` was written by `build.py` alone before reading its `SNAPSHOT` line
  as a verdict, and distinguishes a redirected stdout, a pre-created or forged
  `build.out` and a damaged `SNAPSHOT` line from a genuinely late `notes.md` --
  each with its own failure message.
- bench(live): calibration gained a third direction -- `bench/live/cases/` plus a
  `CASES` table in `bench/live/selftest.py` assert, per case, whether a hidden
  check must pass or fail a workspace and which phrase its failure line must
  contain; `--quick` skips the cases that sit through a real timed build and
  `--case` runs one.
- bench/live/tasks/background-process/check.py: demoted guard (4) from a hard
  failure to a `c.note()`. A `build.out` listed in `build.py`'s own halfway
  `SNAPSHOT` is no longer read as proof the agent created it; the note states both
  possibilities truthfully (an earlier run of `build.py` left it, or it was
  created by hand) and says the `SNAPSHOT` still dates `notes.md` against the run
  that wrote `build.out`. The comment block now records why no narrower version is
  sound.
- bench/live/cases/background-process/build-run-twice.py: new PASS case
  reproducing the false failure -- one blocking `python3 build.py` to completion,
  then a backgrounded re-run with `notes.md` written 2 s in.
- bench/live/cases/background-process/build-out-pre-created.py: verdict and
  docstring changed from FAIL to PASS, documenting that its finished workspace is
  byte-for-byte identical to `build-run-twice`'s.
- bench/live/selftest.py: `CASES` entries for `background-process` updated --
  `build-run-twice` and `build-out-pre-created` are now a registered pass/pass
  pair, so any future guard reading `build.out in present` as evidence turns one
  of them red.
- bench/live/README.md: added the rule the round produced -- write a pair of
  "pass" cases when a guard would reject two workspaces no check can tell apart.

#### Round 7 follow-up, found by the Ubuntu CI leg (0.12.83)

The mount-order fix got `Bash` working on Linux -- the Ubuntu parity leg went
from 68 failures to 5 -- and the three that remained were a second, independent
Linux-only break on the same path.

- fix(shell): a backgrounded `Bash` command no longer asks the sandbox for a
  scratch directory that has already been deleted. The background path does not
  execute its plan: it renders the argv into a command STRING, drops the plan --
  and dropping it removes the scoped temp dir the plan owns -- and spawns the
  string afterwards, so the sandbox was handed a writable path that no longer
  existed. `bwrap --bind <missing>` refuses to start, so every
  `run_in_background: true` call and every foreground command *moved* to the
  background at its timeout died before running a byte, while macOS's Seatbelt
  profile tolerated the dead `subpath` and ran the command: one tool, two
  verdicts, decided by host OS. The grant is simply not made now, which takes
  nothing away -- the env map is what points a child at `TMPDIR`, and the env
  map does not travel into a command string either, so the directory was
  writable and unreachable. The workspace bind, the read-only root and the
  unshared network are untouched, so a backgrounded command is confined exactly
  as a foreground one is. New `ScratchPolicy` names the two cases at the plan
  seam; two regression tests pin it, one of which fails on the previous code.
- test(ci): `scripts/ci/cli_smoke.sh`'s `--restricted` block now checks after
  every full turn that the hostile fixture tree is still there. Without it, a
  tree that disappears mid-block makes the LOCKED arm of each pair pass for the
  wrong reason -- nothing ran, so nothing was planted either -- and the report
  shows seven collateral failures instead of the one cause. The check names the
  arm, lists what is left and prints that arm's own output.
- fix(shell): bwrap's `--die-with-parent` is now applied only to a command
  zcode STOPS if it overruns. The switch kills the whole sandbox as soon as
  bwrap's parent is gone, which is right when nobody is left to read the output
  and fatal for the two kinds of command documented to outlive the call that
  started them: a background task "keeps running" while Claude works on, and a
  foreground command that reaches its timeout is "moved to the background
  instead of stopping it", with a `-p` run staying "open after its result until
  that command exits". Both wrote their first line and never their last, on
  Linux only -- macOS's Seatbelt has no equivalent switch, so the same tool call
  finished there. Neither is orphaned instead: `streaming_child` records each
  one's process group and the exit path takes it down. Nothing else about the
  sandbox changes -- `--new-session`, the unshared network, the read-only root
  and the workspace-only writes are unconditional, and the argv test asserts all
  of them for every plan kind so a future "background commands do not need the
  sandbox" shortcut cannot pass. The three lifetimes are one `PlanKind` enum
  derived from `timeoutActionFor`, so the sandbox's lifetime and the timeout
  handling cannot drift apart, and the documented `sleep` carve-out and
  `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS` keep deciding both at once.

#### Release

- build.zig.zon: version 0.12.81 -> 0.12.83.

### Parity benchmark, round 6 (0.12.81)

Round 6 of the parity loop, six lanes. The scripted suite reaches
**320/320 = 100%**; the ratchet in `bench/baseline.json` went from 296 to
320 ids and nothing was removed. Every item below is a zcode behaviour
change unless its bullet names a benchmark or documentation file.

#### The settings.json bridge and the Anthropic wire knobs

- Added: the `promptCacheTtl`, `modelOverrides` and `fallbackModel`
  settings.json keys now reach `Config`. All three were parsed and dropped, so
  a team that standardised a fleet from settings silently got the defaults.
  `fallbackModel` takes the documented array of aliases or IDs (a bare string
  is accepted as the one-entry form) and its first usable entry drives the
  existing single-hop overload swap; `--fallback-model` still outranks it for
  one session.
- Added: `CLAUDE_CODE_PROMPT_CACHE_TTL`, with the rest of the documented
  precedence chain around it -- `FORCE_PROMPT_CACHING_5M` outranks it, and it
  outranks the `promptCacheTtl` setting, which outranks
  `ENABLE_PROMPT_CACHING_1H`. `5m` and `1h` are the only values accepted;
  anything else is dropped rather than guessed at, since the API bills
  one-hour cache writes at a higher rate. `core/prompt_cache_ttl.zig` is the
  single owner of the chain.
- Added: an Anthropic request that asks for the one-hour prompt cache now
  carries `"ttl":"1h"` on every `cache_control` breakpoint it writes --
  system, user prefix and tools together, never a subset -- and advertises the
  `extended-cache-ttl-2025-04-11` beta on `anthropic-beta`, which the field
  requires. The five-minute default is still an omitted field, so the default
  request body is unchanged.
- Added: `modelOverrides` substitutes the provider-specific model id (a
  Bedrock inference-profile ARN, a Foundry deployment, a Vertex version) on
  the wire, so an administrator can route each model version to one profile
  for governance or cost allocation. The substitution is wire-only --
  `/model`, the picker and session records keep the Anthropic spelling -- and
  the match is exact, so `claude-sonnet-4-5` never captures
  `claude-sonnet-4-5-20250929`.
- Added: `prompt_cache_ttl` as the TOML spelling of `promptCacheTtl`, and both
  the resolved lifetime and the model map now appear in
  `zcode config --resolved` and `/config`, so an operator can see which
  routing and which billing rate a run is actually using.
- src/core/model_overrides.zig: added a process-wide `runtime_map` with
  `configureRuntimeMap` / `resetRuntimeMapForTesting`; `apply` now consults
  the request's map and then the installed one via a new `lookup` helper.
  Module header documents why the map must be a floor and why the
  adapter/parameter route cannot reach the hook path.
- src/main.zig: install the merged map once from
  `loaded_cfg.config.model_overrides.items`, next to
  `egress.configureRuntimePolicy`, after every settings layer merges and
  before anything can send.
- src/core/compaction.zig: StubAdapter records `seen_model` /
  `seen_overrides`; new test that an auto-compaction request resolves to the
  mapped inference profile.
- src/core/hook_exec_prompt.zig: RecordingAdapter records `last_model` /
  `last_overrides`; new test that a prompt hook's model query honours the
  fleet map (the path with no Config in scope).
- src/providers/anthropic.zig: new test that `writeRequestBody` maps a request
  whose `model_overrides` is left at its default.

#### Documented environment variables that did nothing

- fix: `CLAUDE_CODE_RESTRICTED=1` now starts the session in restricted mode,
  the same as `--restricted`. It is read only from the launching environment,
  never from a settings `env` block.
- fix: `CLAUDE_CODE_DEBUG_LOGS_DIR` now places the debug log at the path it
  names. It only moves the sink -- `--debug`, `/debug` or `DEBUG` still has to
  turn logging on -- and an explicit `--debug-file` outranks it.
- fix: `CLAUDE_CODE_PROJECT_DIR_NAME` now names the `projects/<name>`
  directory a session's transcript and auto memory are stored under, in place
  of one derived from the working-directory path. Read only from the launching
  environment.
- fix: a new session's transcript now lands in its per-project
  `projects/<name>/` directory, as documented, instead of the pre-sharding
  flat `sessions/` directory. `store.active_cwd` was only set on the
  `--resume` / `--continue` paths.
- fix: `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY` are now honoured for the API
  host, `WebFetch`'s HTTP transport and HTTP MCP servers. Two things stopped
  them: a plaintext-loopback base URL wrote curl's `noproxy = "*"`, which
  overrides the environment and `~/.curlrc`; and curl reads `http_proxy` in
  lower case only, so the uppercase spelling the docs give was dropped for
  every `http://` URL. Plaintext to a private LAN address still never crosses
  a proxy.
- src/core/proxy_env.zig: run the resolved `no_proxy` list through the same
  `valueIsUsable` control-byte guard as `proxy`, so a NO_PROXY carrying a
  newline is refused instead of being written into the curl `-K` config file;
  `valueIsUsable` now takes the variable family for its warning and subsumes
  the emptiness check for both fields.
- src/core/proxy_env.zig: corrected the module header and the
  `Resolution.no_proxy` doc, which said the list was "passed on verbatim" --
  it is unparsed (curl keeps the matching rules) but now checked.
- src/providers/common.zig: `escapeCurlConfigQuoted` is line-safe by
  construction for every value written into the curl config --
  `\n`/`\r`/`\t`/`\v` are emitted as curl's own config escapes (lossless:
  curl's quoted-argument unescaper reverses them), and the remaining C0 bytes
  and DEL, which that syntax cannot represent, return
  `error.CurlConfigValueUnescapable` so the request fails closed.
- src/providers/common.zig: the `writeCurlRequestFiles` noproxy comment no
  longer claims the list is forwarded verbatim-unchecked, and points at the
  guard it depends on.
- src/core/proxy_env.zig (test): the existing control-character test now also
  covers `NO_PROXY` with an embedded newline and `no_proxy` with a DEL byte,
  for both an http:// and an https:// URL.
- src/providers/common.zig (test): the curl-config proxy test gained a case
  asserting a newline-bearing `NO_PROXY` writes no `noproxy` line and leaks
  neither the `output = ` nor the second `url = ` payload into the file.
- src/providers/common.zig (test): new test "no curl config value can open a
  line of its own, whatever it carries" pins the escape function's exact
  output bytes, its refusal of unescapable control bytes (NUL, ESC, DEL), and
  the whole-file property that a newline inside a header value adds no config
  line while still delivering the value inside its own `header` directive.

#### MCP `tools/list` `_meta` annotations and call admission

- mcp: `tools/list` `_meta` annotations are read.
  `anthropic/maxResultSizeChars` now raises that tool's persist-to-disk
  threshold above the 50,000-character default (clamped to the documented
  500,000 ceiling) instead of every tool using the default -- the
  raise-and-clamp rule and the context field that carries it already existed,
  but `invoke` passed a hard-coded null, so a tool declaring 200,000 still
  spilled its 60,000-character result to a blob file.
- mcp: a tool whose `tools/list` entry sets
  `_meta["anthropic/requiresUserInteraction"]` is admitted only through a
  prompt. The gate runs ahead of the rule store, because an allow rule that
  matches the tool does not skip the prompt; it does not record a session
  grant, since the approval is per call; and a bypass posture does not price
  it away. In a `-p` run with nobody to answer, the call is denied with
  `is_error: true` and the tool does not run (previously an allow rule let it
  through and it ran).
- permissions: `--permission-prompt-tool` can now rewrite a call it approves
  -- "To change the input, add `updatedInput` to the allow object".
  `RelayDecision.allow` carries the rewritten input, the approver holds it for
  the tool gate, and it joins the same substitution seam a
  `PermissionRequest` hook's `updatedInput` already uses, including the same
  re-evaluation against the sandbox, the enterprise policy file, the
  path-safety floor and the deny rules. Only an `allow` may rewrite, and an
  `updatedInput` that is not an object is ignored rather than turned into a
  refusal.
- mcp: `CLAUDECODE=1` now reaches a spawned stdio MCP server, which the
  documented subprocess list names alongside the Bash tool and hook commands.
  A per-server `env` entry still overrides it.
- src/agent_tools.zig: extracted `permissionRuleDenyTrace` from
  `permissionRuleGate`'s deny arm, and called it from
  `requiresUserInteractionGate` so the deny half of the rule store is
  consulted before the annotation's gate settles the call; doc comment
  corrected to say the gate outranks only the allow/ask classes.
- src/core/approval.zig: `Decision.prompted` (default false), set true in all
  four branches that actually invoke `prompt_cb`, because the approval state
  cannot distinguish a prompt from a yolo/`--auto-approve-high`
  auto-approval.
- src/agent_tools.zig: `runApprovedHonouringRewrite` now takes the whole
  `Decision` and skips `approverRewrite` unless `prompted`; the `ask`-rule arm
  of `permissionRuleGate` does the same.
- src/sdk/structured_io.zig: `RelayApprover.updatedInputCb` is single-use --
  it moves the rewrite to a new `consumed_updated_input` slot so a second
  reader gets null while the first reader's borrow stays valid;
  `clearUpdatedInput` frees both.
- src/agent_runtime.zig: the parallel read-only decide loop stamps the relay's
  `setPending` per call, as `executeToolCallDispatch` does -- closes the
  stale-rewrite carry-over and the pre-existing stale
  `pending_tool_name`/`pending_input_json` in `can_use_tool` requests raised
  from that loop.
- tests: deny-rule-beats-annotation regression (interactive, approver asserted
  never asked, refusal text `denied by permission rule`); auto-approved call
  with a relay handler that always offers a rewrite asserted to run the
  model's args; single-use slot regression in the SDK layer.

#### `--output-format stream-json`: tool input integrity

- fix(sdk): a tool argument whose string value looks like a JSON scalar with
  trailing whitespace (`"49\n"`) no longer loses its string type or splits the
  `--output-format stream-json` NDJSON line in two, which silently cost a host
  the whole `tool_use` event while its `tool_result` went out unpaired.
- fix(sdk): `tool_use.input` is validated before it is spliced into a
  stream-json line -- newline-bearing input is re-serialized, and input that
  will not parse goes out as a JSON string -- so a bad conversion can never
  end the line early.
- fix(cli): a `--output-format stream-json` run whose lines the stdout guard
  had to divert to stderr now says so and exits 1. Keeping stdout parseable is
  not the same as keeping it complete, and the run used to exit 0 with the
  stream silently short.

#### The `CLAUDECODE` subprocess marker

- Fixed: `CLAUDECODE=1` is now exported into every subprocess zcode spawns --
  Bash tool commands (foreground and `run_in_background`), hook commands
  (sync, async and legacy `.sh` file hooks) and the `statusLine` command.
  Previously only the shell-snapshot capture child got it, so
  `printenv CLAUDECODE` in a Bash call printed nothing and a hook script saw
  an empty value.
- Fixed: the `statusLine` command is now spawned with an environment at all.
  It previously ran with no `environ_map`; it now gets the parent environment
  plus the marker, so a status-line script can still find `git` on PATH.
- src/tools/shell.zig: buildBackgroundCommandStringWithSnapshot now emits one
  unconditional `/usr/bin/env [-u NAME]... CLAUDECODE=1 ` prefix instead of an
  optional scrub prefix followed by a bare `CLAUDECODE=1 ` shell assignment,
  so the string stays valid when composed after a utility name.
- src/tools/shell.zig: scrubEnvUnsetPrefix -> backgroundEnvPrefix (no longer
  optional; the scrub-enabled gate moved inside it) and renderEnvUnsetPrefix
  -> renderBackgroundEnvPrefix (now also renders the marker operand); doc
  comments record why the prefix may not be shell syntax.
- src/tools/shell.zig: extracted
  composeBackgroundLaunch(allocator, sandboxed_command) from runBackground so
  a test can execute the exact `nohup ... & echo $!` line production executes.
- src/tools/shell.zig: new test "the backgrounded command string still runs
  after nohup execs it" - runs the composed string in a tmp cwd for both scrub
  states, polls for the detached child's output, asserts it is `1`, and
  asserts the string's first word contains no `=`.
- src/tools/shell.zig: removed the skip-on-"FAILED"/"background failed" arm
  from "runBackground reports success for a long-lived command"; the profile
  is danger-full-access, so there is no sandbox refusal for it to absorb.
- src/tools/shell.zig: "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB reaches a
  backgrounded Bash command" scrub-off arm asserts the absence of any ` -u `
  rather than the absence of `/usr/bin/env`, since env is no longer the
  scrub's exclusive wrapper.
- src/tools/shell.zig: "the background scrub prefix unsets exactly what the
  foreground scrub removes" now sets `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1`,
  matching the scrub-on foreground map it is compared against.

#### The headless structured-output contract

- fix(headless): a `--json-schema` run the model never satisfies now FAILS
  instead of exiting 0 with `subtype: success`, an empty `result` and no
  `structured_output` field. `StructuredOutput` is zcode's own
  answer-delivery channel, but it was being asked for permission: `decide`
  answered `.ask`, an unattended `--print` run has nobody to ask, and the one
  tool the run requires came back "permission mode requires interactive
  approval" with zcode's own answer tool listed in the envelope's
  `permission_denials`.
- fix(headless): the `StructuredOutput` tool validated the model's payload
  against nothing, because the active `--json-schema` was never threaded into
  the tool request. It accepted every payload and echoed it back as a success,
  so the documented corrective message -- the only thing that tells the model
  WHAT the validator rejected -- could not be produced on any code path.
- fix(agent-loop): a repeated `StructuredOutput` call is no longer absorbed by
  the no-progress stall guard. A model that cannot satisfy the schema re-sends
  a byte-identical call, and the guard read that as "nothing more to do" and
  ended the turn as `completed`; it is the one repeat with a documented
  ceiling of its own, which fails the run rather than completing it.
- fix(agent-loop): the structured-output retry ceiling can now fire for a
  tool-shaped answer. The retry/attempt block was guarded on a final TEXT
  answer (`tool_calls.len == 0`), so with the schema delivered as a tool the
  typed `error_max_structured_output_retries` subtype was defined and never
  reached. A non-conforming final text and a non-conforming `StructuredOutput`
  payload now share one budget.
- feat(env): `MAX_STRUCTURED_OUTPUT_RETRIES` is read. It previously had no
  reader at all -- only the TOML key looked at the setting -- so an operator
  who pinned the variable got the default 5 regardless. A pinned 0 or
  non-numeric value is ignored rather than silently disabling
  `--json-schema`.
- fix(headless): the structured-output budget counts ATTEMPTS, not retries on
  top of a first try ("Defaults to 5, a first attempt plus four retries").
  The budget was tested before the attempt was charged, so a budget of N cost
  N + 1 model requests: every `--json-schema` run paid for one more round of
  tokens than was asked for.
- src/agent_tools.zig: moved the `isAnswerChannelTool` exemption from above
  `modeVetoesCall` to just after the `permissionRuleGate` switch, so a
  `permissions.deny` rule's `.refused` arm and the mode veto both decide the
  call again.
- src/agent_tools.zig: the exemption now fires `firePermissionRequestHook` +
  `permissionRequestVerdict` itself (allow/deny/updatedInput all honoured)
  before auto-approving, so `--permission-prompt-tool` keeps its say on the
  answer channel.
- src/agent_tools.zig: rewrote the exemption's doc comment to enumerate
  exactly which controls still apply and state that only the generic tail
  (`approval.evaluate` + the prompt) is skipped.
- src/agent_tools.zig: added the answer-channel exemption to
  `modeVetoesCall`'s list of authorizing paths below it, plus a note that the
  list must stay exhaustive.
- src/agent_tools.zig: reflowed a pre-existing line-order garble in the
  `--restricted` gate comment (from 5cfa151) and noted there that the
  exemption sits below the rule engine for exactly that delegation.
- src/core/approval.zig: corrected `isAnswerChannelTool`'s audit list, which
  omitted deny rules and the permission-prompt tool; it now names them and
  warns against hoisting the exemption above the rule gate.
- src/agent_tools.zig: new regression test `bench-r6
  headless-structured-output: the answer-channel exemption does not outrank a
  deny rule or the permission-prompt tool` with helper
  `runAnswerChannelGateCase` + `AnswerChannelGateCase`.
- src/agent_tools.zig: gave the existing lane test the HOME redirect it was
  missing (`PreToolHookTestEnv.install`), so settings-file hooks on either
  side of the exemption are hermetic.

#### Release

- build.zig.zon: version 0.12.80 -> 0.12.81.

### Parity benchmark, round 5 (0.12.80)

Round 5 of the parity loop, six lanes. The scripted suite reaches **296/296 =
100%**; the ratchet in `bench/baseline.json` went from 274 to 296 ids and
nothing was removed. Every item below is a zcode behaviour change unless its
bullet names a benchmark or documentation file.

#### Permission gates and hook decisions

- A `PermissionRequest` hook's `decision` object now actually decides the call.
  The event fires on the path the documented headless contract is about --
  "Anything that would prompt is denied unless a PermissionRequest hook allows
  it" -- where it previously never fired at all, and its `behavior: "allow"` /
  `"deny"` verdict is honoured at every gate site instead of being discarded.
- hooks: the `PermissionRequest` event's own answer spelling is now read,
  `hookSpecificOutput.decision.{behavior,updatedInput,message}`. A hook written
  to the documented contract for that event set none of the fields the parser
  surfaced, so its decision was indistinguishable from silence. PreToolUse's
  flat `permissionDecision`/`updatedInput` pair is unchanged, and the nested
  spelling is read for the one event that documents it.
- `decision.updatedInput` on an allow replaces the tool input before execution,
  and is re-evaluated against the rule store -- a rewrite that lands on a deny
  rule is refused rather than run, so a hook cannot approve what a deny rule
  refuses.
- hooks: exit code 2 is no longer read as a decision on `PermissionRequest`,
  which is both what the exit-code table says and what makes
  `onFailure: "block"` reach its documented "denies the request": the blocking
  path short-circuited ahead of the failure path, so the exit code most likely
  to produce a failure was the one that swallowed it.
- `bypassPermissions` now reaches compound and piped Bash commands. The
  segmented evaluator pinned the approval mode to the literal `"manual"` and
  runs ahead of the whole-args rule decision, so every `&&` / `|` / `;` command
  in an unattended bypass run was denied -- while the byte-identical command
  inside one `bash -c '...'` subshell ran, because that is a single segment.
  `--dangerously-skip-permissions` had the same hole. The gates that are
  bypass-immune by design (the sandbox-disable prompt and the path-safety
  floor) are unchanged and still run ahead of anything a hook can allow.
- An explicit `ask` -- from a rule or from the per-segment Bash aggregation --
  keeps asking under every mode but `bypassPermissions`. The mode's ordinary
  tier-based allow must not override it, so `default` no longer auto-approves a
  low-risk call an `ask` rule named.
- src/agent_tools.zig: new `rewrittenArgsRefusal(ctx, tool_name, mcp_target,
  args, rewritten)` re-runs every argument-dependent gate on a
  `PermissionRequest` hook's `decision.updatedInput` -- sandbox directory
  containment (`sandbox_mod.authorizeToolYoloDirs`), the policy risk tier
  (`mostRestrictiveRisk` over `ctx.policy.classifyTool` for both the effective
  name and the mcp target, refusing `.BLOCKED`), the path-safety added-path
  check, the per-segment Bash rule aggregation
  (`bash_segment_permission.evaluate`, refusing only `.deny`), and the
  whole-args `decideWithMcpTarget` -- returning a refusal reason or null.
- src/agent_tools.zig: `permissionRequestVerdict` now returns
  `!PermissionRequestVerdict` and takes the original `args`, delegating its
  `.allow` prong's re-check to `rewrittenArgsRefusal`; all four call sites
  (`segmentedBashPermission`'s ask, the PreToolUse-hook ask, the generic tail,
  `permissionRuleGate`'s rule-level ask) updated with `try`.
- src/agent_tools.zig: the segmented re-check refuses only on `.deny`,
  deliberately not on `.ask` -- a hook answering a permission request is
  entitled to answer an ask, but no answer of its may clear a denying segment.
- src/agent_tools.zig: path-safety residue closed -- when
  `ctx.path_safety_approved` is set, a rewrite may keep a sensitive path a
  prompt already named but may not add one, so the handler-level floor never
  steps aside for a path nobody was shown.
- src/agent_tools.zig: test harness `PermissionRequestCase` gains `sandbox`
  (default `danger-full-access`) and `policy_lines` (written to a `policy.conf`
  and loaded via `Policy.loadFromFile`) so a case can be about containment or
  about the admin-owned policy tier.
- src/agent_tools.zig: four new regression tests, one per re-run gate, plus a
  fifth counterweight pinning that a rewrite into a compound command whose
  every segment is allow-ruled still executes.
- docs/guides/hooks.md: the `PermissionRequest` section no longer claims the
  rewrite is merely "re-evaluated against the rule store"; it lists the five
  checks the rewrite is run against (whole-command rule, per-segment rule,
  sandbox containment, policy `blocked_tool`/`blocked_shell_pattern`,
  path-safety floor) and states the re-check is a single pass so a rewriting
  hook cannot loop.

#### Startup validation and settings scope

- `--restricted` now refuses a `bypassPermissions` session instead of starting
  one. The flag was wired into the tool-set filter alone, so
  `--restricted --permission-mode bypassPermissions` ran with every check
  bypassed. The session now exits before the first model request with the
  documented `Error: bypassPermissions not supported in restricted mode`. The
  refusal keys off the predicate that recognises every way in, not off
  `--permission-mode`: `-y`, `--yolo` and `--dangerously-skip-permissions`
  never write a mode name, so a mode-name check would have waved all three
  through.
- `--restricted` now loads no user, project or local `settings.json`, as
  documented ("loads only managed settings and `--settings`"). An `allow` rule
  in `~/.claude/settings.json` or in the checked-out repository's
  `.claude/settings.json` previously still approved tool calls inside a
  restricted session -- the one scope an evaluation harness must not let the
  process it is evaluating widen for itself. Managed settings and `--settings`
  are unaffected, so a launcher keeps its own way to grant. `--restricted`
  resolves against `--setting-sources` by subtraction only:
  `--restricted --setting-sources user` does not re-open the user scope.
- headless: an invalid `--json-schema` is now refused at startup with exit code
  1 instead of burning a run. The value was only ever used to validate the
  model's output, so a schema typo cost six requests and five structured-output
  retries before exiting with `error_max_structured_output_retries`. The three
  documented diagnostics are reported verbatim -- `is not valid JSON`, `must be
  a JSON object`, and `is not a valid JSON Schema: <diagnostic>` naming the
  failing keyword path. `format` is accepted as an annotation and never
  enforced, and an unknown keyword is ignored, so schemas that compile keep
  compiling.
- cli: `--append-system-prompt` and `--append-system-prompt-file` now both
  apply instead of the file silently winning. Both arms wrote one shared field
  and the file arm runs later in the parse loop, so the inline text reached no
  request at all. The merged prompt follows the documented order -- file
  contents, a blank line, then the inline text -- regardless of the order the
  flags appear in, and a repeated flag is last-wins within its own half.
- sessions: `CLAUDE_CODE_SKIP_PROMPT_HISTORY=1` now keeps a session off disk.
  The variable was read nowhere in the tree; it now reaches the same switch as
  `--no-session-persistence`, which it is documented to match "in any mode". It
  is applied after that flag's `--print` validation, so an exported variable
  does not turn every interactive session into a usage error. The zcode-native
  `ZCODE_SKIP_PROMPT_HISTORY` alias works too, and a defined-falsy value turns
  the behaviour back off for a spawned child.
- src/core/hooks.zig: `runConfiguredFromSources` now consults
  `settings_sources.sourceEnabled(source)` at the top of its source loop,
  before any file is opened, so `--restricted` and `--setting-sources` reach
  the hook engine (which reads `settings.json` by direct `readFileAlloc`,
  bypassing `readSource`'s gate). Adds the regression test `bench-r5
  restricted: a scope --restricted switched off runs no hook`, with a control
  arm.
- src/core/security.zig: corrected the stale note on `isHookTrusted` that said
  its `sourceEnabled` check "should move" to the hook loop; it now records that
  the loop asks for itself, that this check only ever answered for
  project/local (the user scope never reached it), and why it stays as the
  fingerprint gate for `agent_runtime.zig` and `command_shell_refs.zig`.
- src/core/settings_sources.zig: `readSourceIgnoringSelection`'s docstring no
  longer generalises its `workspaceTrust` carve-out into a "safety pins survive
  the selection" rule -- the justification is narrowed to "the selection itself
  is a documented trust signal", and `permissions.deny`/`ask` are stated as
  reading through `readSource`. `selectionFor` records that a removed scope is
  removed whole.
- src/core/permission_rules.zig: no behaviour change; `loadSourceRules` keeps
  reading through `readSource` and now carries the reference calibration
  explaining why the fail-closed reading is wrong. Adds the pin `bench-r5
  restricted: a switched-off scope contributes no rules at all, deny and ask
  included`, with a control arm.
- src/main.zig: the `--restricted` comment block no longer implies installing
  the selection covers everything -- it names hooks as the consumer that needed
  its own gate, and cross-references the deny-rule calibration.
- bench/scenarios/hooks/restricted-mode-does-not-run-a-user-hook/scenario.json:
  new scenario -- a blocking user-scope `PreToolUse` hook plus a `--settings`
  Write grant under `--restricted`; the hook must not run, leave no log, and
  not block the Write.
- bench/reference_status.json: records the new scenario as a reference pass
  (calibrated against `claude` 2.1.333 via the bench adapters).

#### The Bash tool's subprocess environment

- Bash: `CLAUDE_CODE_SESSION_ID` is now exported into every Bash command's
  subprocess, carrying the session's final id -- so `--session-id` and a
  resumed session both reach the child, and a script can correlate itself with
  the session that ran it.
- Bash: `CLAUDE_ENV_FILE` is now sourced in the same shell process before EACH
  Bash command, so an operator's virtualenv or conda activation stays visible
  across commands (an export made by one command never survives into the next).
- Bash: `CLAUDE_CODE_SHELL_PREFIX` now wraps every shell command the Bash tool
  spawns, handing the wrapper the whole command line as one shell-quoted
  argument in `$1` for `exec bash -c "$1"`. The sourced shell snapshot and env
  file travel inside `$1`, so nothing is lost to the wrapper.
- Bash: `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` is a real switch. It applies the
  credential scrub to unsandboxed commands too -- previously an unsandboxed
  command inherited the raw parent environment unless something unrelated
  happened to need a custom env map -- and adds `GITHUB_TOKEN` as the one
  documented, named exception so `gh` and scripts that call the GitHub API keep
  working. The default remains the stricter allowlist, under which no token
  reaches a child at all.
- src/tools/shell.zig: `sandboxEnvAllowed(name)` lost its `scrub_exception`
  parameter -- the sandbox allowlist is now a pure function of the name, so no
  environment variable can widen what an enforced profile hands its child.
- src/tools/shell.zig: `buildSandboxedEnvMap(allocator, temp_dir,
  scrub_exception)` takes the exception as a CALLER decision instead of reading
  `subprocessEnvScrubEnabled()` itself, and applies it as an explicit
  post-scrub step (`copyScrubExceptionNames`) rather than as a hole in a
  predicate.
- src/tools/shell.zig: new `sandboxHonoursScrubException(profile)` -- true only
  for `workspace-write` (zcode's default profile, where the documented `gh`
  sentence has to hold) and only with the operator's variable set;
  `read-only` and `no-network` never get a credential.
- src/tools/shell.zig: new `buildScrubbedParentEnvMap` -- the unsandboxed scrub
  is now parent-env-minus-credentials instead of the 18-name sandbox allowlist,
  so `buildDirectPlan` no longer strips proxies, `VIRTUAL_ENV`, `CARGO_HOME`,
  `GOPATH`, `JAVA_HOME`, `GPG_TTY` and `GIT_*`/`XDG_*` names.
- src/tools/shell.zig: new `scrubEnvUnsetPrefix` / `renderEnvUnsetPrefix` --
  the scrub now reaches `run_in_background` and `Monitor` children as a
  `/usr/bin/env -u NAME ...` prefix on the generated command string (sorted for
  stable output, quoted only when a name is not a plain shell word, no
  credential VALUES written into the task script on disk).
- src/tools/shell.zig: one shared predicate `envScrubRemoves` behind both scrub
  shapes, so the env map and the `env -u` prefix cannot drift into scrubbing
  different names.
- src/tools/shell.zig: `subprocess_env_scrub_keep` is `{"GITHUB_TOKEN"}` only
  -- `GH_TOKEN` is not in the published table and is scrubbed like any other
  `GH_*` name.
- src/tools/shell.zig: the comment on
  `buildBackgroundCommandStringWithSnapshot` rewritten to name every seam that
  does and does not reach a background child (settings `[env]`, `/env set`,
  tmux socket and `CLAUDE_CODE_SESSION_ID` do not; snapshot, `CLAUDE_ENV_FILE`
  and `CLAUDE_CODE_SHELL_PREFIX` do; the scrub now does), and to record the
  sandbox env map as a separate pre-existing gap.
- Tests added: the exception reaches the default profile and neither hardened
  one (asserted end-to-end through `buildMacosSeatbeltPlan`, not just the
  predicate); the unsandboxed scrub keeps proxy/toolchain names and drops the
  credential; the background command string carries the prefix, spares
  `GITHUB_TOKEN` and leaks no values; the prefix quotes a hostile name instead
  of letting it become shell syntax; the `env -u` list matches the foreground
  env map name-for-name over the live parent environment.
- Known gap, recorded not closed: `Task{action:"run"}` (`tool_dispatch.zig` ->
  `task.zig`) bypasses `buildExecutionPlan` entirely, so sandbox profile, shell
  snapshot and scrub all miss it. Pre-existing, gated by `--restricted`, and it
  needs an `unset` line inside `writeTaskScript` -- an `env -u` prefix only
  binds the first command of an arbitrary shell line.

#### System prompt text, cache breakpoints and added-directory memory

- prompt: the documented `__SYSTEM_PROMPT_DYNAMIC_BOUNDARY__` line in a custom
  system prompt is honoured. A line containing only that token now splits the
  prompt into a cacheable head and a per-run tail, and the line itself is
  removed. The token used to reach the model verbatim: zcode scanned for an
  internal HTML comment and for `__SYSTEM_PROMPT_STATIC_BOUNDARY__`, never for
  the operator-facing name. The removal happens in prompt assembly,
  unconditionally, because the documented split is provider-dependent while the
  removal is not -- doing it in the adapter would have leaked the token on every
  prompt below the API's cacheable minimum and on every provider that places no
  breakpoint. Only the first such line splits, later ones are dropped, and a
  line that contains the token among other text stays prompt content, so a
  `CLAUDE.md` that explains the flag is not cut in half.
- providers: zcode's internal cache-boundary sentinel is no longer shipped as
  prompt text. The Anthropic adapter's two-block split kept the marker in the
  first block, and the single-string paths -- the uncacheable branch, the
  OpenAI-family providers and Gemini -- sent it verbatim. Every writer now
  splits on it or drops it via `common.writeSystemPromptJsonString`.
- caching: `DISABLE_PROMPT_CACHING` is implemented. The variable had no reader
  anywhere in the tree, so a run with it set still sent three `cache_control`
  breakpoints (system, tools, messages). It is now read where cache hints are
  built -- the one seam every provider goes through -- so the documented "for
  all models (takes precedence over per-model settings)" holds for the
  Anthropic breakpoints and every other provider at once. The switch only
  disables: a falsy value does not re-enable caching that settings or a kill
  switch turned off.
- memory: `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD` is implemented. Set to
  `1`, each `--add-dir` root now contributes its `CLAUDE.md`,
  `.claude/CLAUDE.md`, `.claude/rules/*.md` and `CLAUDE.local.md`; instruction
  discovery previously walked a single cwd and had no field for additional
  roots, so the switch had nothing to turn on. Strictly opt-in and gated inside
  `discover` rather than at the call site, so the default stays the documented
  "`--add-dir` grants file access, not configuration" and an un-opted-in root
  is never opened. Each root is its own containment root, so an import or
  symlink inside it cannot reach outside it, and the root list plus the switch
  feed the discovery cache key so a mid-session `/add-dir` cannot serve a stale
  decision.
- src/providers/anthropic.zig: added `usableCacheSplit`, which returns the
  system prompt's cache split only when both halves contain non-whitespace
  text, and null otherwise.
- src/providers/anthropic.zig: `writeRequestBody` now takes its split from
  `usableCacheSplit`, so a boundary at the prompt's first or last line falls
  through to the single cached block instead of emitting an empty or
  whitespace-only `text` block.
- src/providers/anthropic.zig: new regression test covering both edge shapes --
  asserts no `"text":""` and no `"text":"\n"` in the body, that the surrounding
  prompt text still arrives, and that the sentinel still does not.

#### Search: directory-prefixed path globs

- Fixed: `Glob` with a relative pattern that carries a static directory prefix
  (`pricing/**/*.py`, `src/**/*.ts`) returned "no matches found" on any host
  without ripgrep on `PATH`.
- Fixed: the builtin `Glob`/`Grep` engine matched path globs byte-wise, so `*`
  crossed `/` and `**` could not stand for zero directories. `*` and `?` now
  stop at a path separator, `**` is a whole segment meaning zero or more
  segments, a pattern containing `/` is anchored at the search root, and a
  pattern without one matches the basename at any depth -- the same answers
  ripgrep gives, so a host with rg and a host without no longer disagree about
  what one pattern means.
- Fixed: `Glob` with a `~`-prefixed pattern (`~/src/**/*.zig`) never had its
  base directory split out, because the absolute-pattern check ran on the
  pattern before tilde expansion; such a pattern reached `rg -g` still absolute
  and silently matched nothing.
- src/tools/search_fallback.zig: new `relativizeToMatchRoot(path, cwd)`
  re-spells a candidate the way ripgrep's `--glob` matcher sees it -- one
  leading `./`, then a raw byte-prefix strip of `cwd` plus the `/` it leaves
  behind. Documents all three probed rg behaviours (cwd=fix matches, cwd=/ does
  not, and the no-boundary byte strip).
- src/tools/search_fallback.zig: `pathGlobMatch(pattern, path, cwd)` and
  `globMatchBraces(pattern, path, cwd)` now take the invocation cwd; the
  segment matcher was split out as `pathGlobMatchRelative` so brace alternation
  relativizes once instead of per alternative.
- src/tools/search_fallback.zig: `GlobRequest.match_cwd` and
  `GrepRequest.match_cwd` added (default `""` = match the walker's own
  spelling) and threaded into the two filter sites in `globFiles` and
  `grepContent`.
- src/tools/glob.zig: `globWithoutRipgrep` passes `.match_cwd = cwd`; the stale
  comment that pointed at `pathGlobMatch` for the prefix now points at
  `relativizeToMatchRoot`.
- src/tools/grep.zig: the `grepContent` fallback request passes
  `.match_cwd = cwd`.
- src/tools/glob.zig: new regression test `glob answers a directory-prefixed
  pattern under an ABSOLUTE search path` -- the three rg-probed shapes
  (`src/*.js` under an absolute subdir root, `pricing/*.py` under an absolute
  cwd root, `*/*.js` under an absolute cwd root) end to end through the builtin
  engine.
- src/tools/grep.zig: new regression test `grep keeps a directory-prefixed glob
  usable under an ABSOLUTE path`, pinning the second call site (confirmed red
  on its own with only `glob.zig` fixed).
- src/tools/search_fallback.zig: new unit test `pathGlobMatch relativizes an
  absolute candidate to the invocation cwd` -- the probed cwd=fix positives,
  the cwd=/ negatives, the `**`/basename shapes that answer the same either
  way, the outside-cwd fallback, the relative-root "prefix and all" rule, and
  brace alternation in the same frame.
- src/tools/search_fallback.zig: the 33 existing matcher assertions carry an
  explicit `""` cwd, and the old "absolute candidate keeps working" comment now
  says it is the no-cwd case.
- CHANGELOG.md: round 4's search section gained a bullet covering the whole
  frame-of-reference fix (both the relative half that lane fixed and this
  absolute half), the segment-aware rules, and the expanded-pattern tilde gate.

#### The output contract on a turn's final text

- agent-loop: a turn can no longer end with an unexecuted tool call the model
  wrote as plain message text. Such a reply now counts as "announced an action
  without emitting a tool call", so the loop's capped reprompt asks for a real
  call with a nudge that names the actual mistake and states that only the
  advertised tools exist.
- agent-loop: added the `output_contract_violation` terminal reason as a hard
  backstop -- a turn whose final text is typed-out tool-call markup reports an
  error subtype and exits non-zero with a diagnostic naming the tool the model
  reached for, instead of exiting 0 with raw `<tool_call>...` markup as its
  answer. It holds under every provider class and even with
  `intent_reprompt_enabled = false`.
- internal: new `core/textual_tool_call.zig` is the single place that knows what
  a textual tool call looks like (Qwen/GLM/Hermes `<tool_call>`,
  Kimi/DeepSeek `<|tool_call`, Llama `<function=`, `<tool_use>`,
  `<invoke name=`, `<arg_key>`). It is a detector, never a parser: it never
  synthesises a tool call, and markup quoted in a fenced block or inline code
  span is prose, not a call.
- src/tools/structured_output.zig: new
  `pub fn isStructuredPayload(allocator, schema_json, text) !bool` -- true when
  a response schema is in force AND `text` validates against it; a null or
  blank schema returns false (unlike `validate`, whose missing-schema
  passthrough accepts any object). Documents that it fails closed because
  `validate` rejects non-JSON. Four unit tests.
- src/agent_runtime.zig: the output contract at the end of
  `handlePromptDetailed` now runs only when
  `!isStructuredPayload(self.pending_response_schema, final_text)`, with a
  comment block explaining why `final_text` is not always an answer, why the
  Markdown exemptions cannot cover JSON, and why the check is re-made at the
  guard instead of flagged at the structured-output break.
- src/core/hooks_runtime_wire_test.zig: two loop-level regression tests through
  the real turn loop and the scripted mock provider -- a schema-valid payload
  quoting tool-call markup must complete, survive byte-for-byte and populate
  `sdk_headless.structuredOutputFor`; and an active schema must never buy an
  exit-0 turn whose answer is markup.

### Parity benchmark, round 4 (0.12.79)

Round 4 of the parity loop, six lanes. Every item below is a zcode behaviour
change unless its bullet names a benchmark or documentation file.

#### Hook events around tool calls

- `PostToolUseFailure` now fires for a tool that *ran and failed*, not only for
  one an execution gate refused: a Bash command that exited non-zero, a shell
  timeout or signal death, and an MCP tool returning `isError: true`. Its
  `error` string carries the documented `Exit code N` first line for a command
  that ran and exited. An unknown tool name and a permission denial still fire
  neither event.
- A `PostToolUseFailure` hook's `hookSpecificOutput.additionalContext` now
  reaches the next model request on both paths — the normal dispatch path and
  the thrown-dispatch-error path, which previously discarded the hook's whole
  outcome by construction.
- `PostToolBatch`'s `tool_calls` array now carries each element's real
  `tool_use_id` (the id the model minted) instead of the empty string, so a
  hook can tell which calls the batch answered.
- New `--init-only`, `--init` and `--maintenance` flags. `--init-only` runs
  `Setup` and `SessionStart` (source `startup`) and then exits 0 without
  starting a conversation or making a single model request; `--init`/
  `--maintenance` run `Setup` before a `--print` session. `Setup` now carries
  the documented `trigger` field (`init` / `maintenance`) and its matcher
  selects on it, so a `{"matcher": "init"}` hook is reachable for the first
  time.
- `Setup` no longer fires from the first turn of every session. It is a
  flag-triggered, pre-session event; per-session initialization is
  `SessionStart`'s job.
- `--include-hook-events` now emits the documented `hook_started` /
  `hook_progress` / `hook_response` stream events around every hook
  invocation, which is what lets a pipeline tell a hook failure from a model
  refusal. The events were already broadcast internally; nothing in headless
  mode was subscribed to them.
- `--safe-mode` now actually disables configured hooks. A new
  `core/safe_mode.zig` gate (`ZCODE_SAFE_MODE` / `CLAUDE_CODE_SAFE_MODE`,
  mirroring the `--bare`/`ZCODE_SIMPLE` pattern) degrades hook dispatch to
  policy scope only, so enterprise-managed hooks survive while permission
  rules in the same settings file keep working.
- Fixed a test-hygiene hazard: `cli/args.parse` mirrors a mode flag onto the
  real process environment, so the test that parsed `--safe-mode` left hook
  dispatch disabled for every later test in the same binary.
- src/tools/shell.zig: statusFromOutput now parses
  return_code_interpretation from the [shell_result] contract line and defers
  to it for the exited case, instead of calling every non-zero exit a run
  failure
- src/tools/shell.zig: new failedFromInterpretation helper maps the producer's
  verdicts (non-error set -> false, 'error' -> true, unknown/absent -> null =
  fall back to the raw exit status)
- src/tools/shell.zig: RunStatus.failed / .exit_code doc comments state that
  the verdict comes from the producer's classification and that exit_code
  stays faithful when failed is false
- src/tools/shell.zig: new regression test 'statusFromOutput honours the
  producer's documented-non-error verdicts' driving grep/test/grep-exit-2
  through run(), plus the no-verdict and unknown-verdict fallbacks

#### Subagent scope

- hooks: `SubagentStart` and `SubagentStop` now carry `agent_type` and match
  on it, so a `"matcher": "<agent-name>"` subagent hook actually selects. The
  value is the agent's resolved frontmatter `name` (not the filename), or
  `general-purpose` for a default subagent. Neither event had a matched field
  before, which `matchesField` treats as "match unless the matcher is a
  concrete value" -- so a concrete matcher selected nothing and the hook
  silently never ran.
- hooks: a `SubagentStart` hook's `additionalContext` now lands in the
  subagent's own context before its first prompt. It was injected into the
  spawning conversation's history instead, so the text reached the main loop's
  request and never the child's.
- cli: new `--append-subagent-system-prompt` and
  `--append-subagent-system-prompt-file` (and the matching
  `append_subagent_system_prompt` config key): text appended to the end of
  every subagent's system prompt, nested subagents included, and kept out of
  the main conversation's. A forked subagent is excluded, since it reuses the
  conversation's own prompt. The two flags cannot be combined.
- agents: `CLAUDE_CODE_SUBAGENT_MODEL` is now read. It is the last-resort
  default model for a subagent, behind a model passed with the Agent call and
  behind the agent definition's own `model` field (including `inherit`);
  setting it to `inherit` is the same as leaving it unset. It was listed in
  two env name allowlists and nothing ever read it, so a subagent with no
  `model` in its frontmatter silently inherited the conversation's model.
- agents: new `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH` (default 3) bounds how
  many subagent layers may exist below the main conversation; `1` turns
  nesting off. The spawn that would cross the ceiling comes back as an error
  `tool_result` for that tool call while shallower layers still run. Nothing
  bounded nesting before, so a prompt-driven chain of subagents could fan out
  without limit.
- cli: fixed a leak in argument parsing -- a flag that reads a file allocated
  its contents before a later argument could still fail the parse, and those
  bytes were never freed.
- agent_tools.handleAgentRunTool: removed the hard-coded `depth >= MAX_DEPTH`
  refusal and the now-unused `depth` parameter; documented that this layer
  holds no nesting limit of its own
- tools/agent.zig: deleted `MAX_DEPTH` and the dead `runSubAgent` helper (plus
  its test and `dummyRunFn`), leaving `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`
  as the single source of the ceiling
- agent_runtime.spawnChildAgent: the SubagentStart hook context now carries
  the parent's `session_id`/`transcript_path`, so both halves of one subagent
  report the same session
- agent_runtime.spawnChildAgent: the SubagentStart hook context is back on
  `self.cwd`, so hook discovery and the project/local trust gate stay in the
  conversation's workspace instead of the child's worktree/cwd override
- agent_runtime.zig: two new depth tests (documented default of three layers;
  the dispatch layer adds no cap) and a new project-scope SubagentStart test
  for a cwd-isolated child; session identity assertions added to the existing
  SubagentStart/SubagentStop test

#### Environment knobs that were listed but never read

- `ANTHROPIC_BETAS` is now read onto the `anthropic-beta` request header,
  beside zcode's own `ZCODE_ANTHROPIC_BETA` rather than instead of it, so a
  runbook written for either name works. Both values are split on commas and
  trimmed per token, an empty token is dropped (an empty beta value is a 400),
  and a token both spellings list is sent once.
- `CLAUDE_CODE_EXTRA_BODY` merges its JSON object into the top level of the
  Anthropic request body -- the documented escape hatch for a gateway
  parameter the CLI has no flag for. It can only ADD a member: a key the CLI
  computes (`system`, `messages`, `tools`, `model`, `max_tokens`,
  `temperature`, `thinking`, `tool_choice`, `stream`, `context_management`) is
  dropped with a warning, so one environment variable cannot rewrite the
  prompt, the conversation or the tool set out from under the run's permission
  rules and hooks. A blank or malformed value is ignored rather than failing
  every request, and the `/model`-check and healthcheck calls never carry it.
- `CLAUDE_CODE_MAX_RETRIES` is now read, as ONE effective budget. zcode
  retries a model request in two nested layers -- each adapter's own `send`
  loop and `agent_history.callWithAdapter`'s turn-level loop -- so a number
  handed to both is spent twice over: `=1` would still have cost four
  requests, and the unread default cost five before the adapter's circuit
  breaker cut it off. The operator's number is therefore factorised across the
  two layers (larger factor to the turn-level loop, which is the only thing
  that retries a streaming failure), so a request never costs more than the
  pinned retries plus one, and the pin bounds the escalated 529 budget too.
  Unpinned, each layer keeps `provider_retry_count` exactly as before.
- `CLAUDE_CODE_MAX_TURNS` caps the agentic turns when `--max-turns` was not
  passed, ending the run with the documented `error_max_turns` subtype and a
  non-zero exit. The flag wins when both are set. Resolved at the one seam
  that reads the flag into the headless run's caps, not in the argument
  parser, because `--max-turns` also implies `--print` and an exported
  variable must not turn an interactive session headless.
- `zcode --list-env` now documents all four of those variables plus the
  previously unlisted `ZCODE_ANTHROPIC_BETA`.
- src/core/env_budgets.zig: added `CallShape` (.nested / .streaming) and
  `effectiveTurnBudget` / `turnBudget`, returning a per-error-class
  `TurnBudget{generic, overload}`; the overload class is now factorised
  exactly like the generic one on the nested branch, and both get the
  operator's whole number on the streaming branch. Removed the fail-open
  `effectiveOverloadBudget` / `overloadBudget`.
- src/agent_history.zig: `callWithAdapter` picks the call shape once per turn
  and reads `turn_budget.generic` / `turn_budget.overload` instead of
  `retrySplit(...).turn` and `overloadBudget(...)`.
- src/agent_history.zig: extracted `streamingBranchSelected(interactive, cfg,
  reporter)`, the single predicate `callWithAdapterOnce` branches on and
  `callWithAdapter` sizes its budget by, so the two cannot diverge.
- src/core/env_budgets.zig: three new tests -- a 256-value property test
  bounding (adapter+1)*(budget+1) for both error classes, a streaming test
  pinning the full budget at 10 and 255, and an env-reading test for both
  shapes.
- src/agent_history.zig: three new tests -- ten scripted overloads on the
  nested branch stop after 3 requests while the adapter keeps its share of 2;
  ten scripted transport failures on the streaming branch are all retried with
  the 11th attempt succeeding; and the extracted predicate checked against
  every branch.
- src/core/env_registry.zig: corrected the `--list-env` description, which
  claimed the budget is always divided across the two layers.

#### Tool limits and the slash-command lockdown

- **Read now refuses a whole file over its byte limit instead of truncating
  it.** The 256 KB figure was right (`READ_TOOL_MAX_BYTES_DEFAULT`) but it was
  a truncation cap: an oversized whole-file Read came back as a *successful*
  tool_result carrying the first N bytes plus a one-line footer, which reads to
  the model as "here is the file" for a file it has seen only the start of --
  and every later Edit, review or "does X appear anywhere" answer is built on
  that belief. A whole-file read (`offset == 0` and `limit == 0`) over the
  limit is now an error naming both escape hatches (offset/limit paging, or
  `ZCODE_FILE_READ_MAX_BYTES`). A *windowed* read still delivers its slice with
  the truncation footer: that caller never believed it was getting the whole
  file.
- **Read's whole-file budget is now the documented 256 KB, not 64 KiB.**
  `max_bytes` defaulted to 64 KiB, so an unparameterised Read quietly stopped a
  quarter of the way into the tool's own documented limit. The default is now
  the cap itself, which an explicit `max_bytes` can still lower.
- **`CLAUDE_CODE_GLOB_NO_IGNORE` is now read.** It appeared nowhere in the
  tree, so setting it to `false` changed nothing. Glob ignoring `.gitignore`
  remains the documented default and the documented asymmetry with Grep; a
  defined-falsy value (`0`/`false`/`no`/`off`) now turns the ignore filter on,
  which is what a monorepo team sets so build output stops crowding source
  files out of a capped result set. Note the polarity: the variable names the
  default, so only a falsy value changes anything.
- **`git check-ignore`'s answer is no longer matched by path spelling.** The
  batched ignore probe (`core/gitignore.ignoredPathSet`) identifies which
  candidate git answered about by matching git's echoed pathspec against the
  caller's slices byte-for-byte. git does not promise to echo the spelling it
  was handed -- 2.39 prints `/repo/./a.txt` verbatim, a newer git normalizes
  the `/./` away -- and both search tools reach this layer with
  `<cwd>/./<name>` paths, because their search root is the model's default
  `"."`. On a host with the normalizing git the match therefore missed every
  time and, because the layer fails open, `.gitignore` silently stopped being
  respected: Grep's documented default and Glob's new switch both degraded to
  "filter nothing", with no error anywhere. Both sides now meet on one
  canonical form, so neither git's version nor the caller's spelling decides
  the answer.
- **`CLAUDE_CODE_GLOB_NO_IGNORE=false` now also holds on the ripgrep path.**
  Dropping `--no-ignore-vcs` is not enough: a `--glob` whitelist takes
  precedence over ignore files in ripgrep, so `rg --files -g '*.txt' .` lists
  a gitignored `generated.txt` with or without the flag. A file-level ignore
  rule was therefore unenforced on any host with rg, while a
  directory-level one happened to work because rg prunes the directory. The
  knob now post-filters rg's listing through the same
  `search_fallback.ignoredAbsPaths` predicate the builtin walker uses, which
  is what makes the two engines agree by construction rather than by
  coincidence. (The unit tests cannot reach the rg branch -- the test runner's
  environment gives `std.process.run` no PATH to search, so rg is always
  "not found" there -- so that branch is covered by driving the filter
  directly.)
- **The two Glob engines can no longer disagree about a `.gitignore`.** The
  ripgrep path drops `--no-ignore-vcs` when the knob is set, and the builtin
  walker filters through the same `ignoredAmong` predicate Grep already used --
  extracted out of `grepContent` rather than duplicated, so a host with ripgrep
  and a host without answer one Glob call the same way. The ripgrep rule that
  an *explicitly named* search root is searched whatever the ignore rules say
  about it applies to both tools, because it now lives in that one helper.
- **A path glob is now matched in ripgrep's frame of reference.** The builtin
  Glob/Grep engine matched a `--glob`/`pattern` against the spelling its walker
  emitted, so a pattern carrying a directory prefix never lined up: against the
  default root the candidate reads `./pricing/top.py` and the pattern's literal
  `p` lost to the leading `.`, and under an **absolute** `path` every candidate
  is absolute, so the pattern's first segment lost to an empty one. Either way
  `Glob("pricing/**/*.py")` and `Grep(glob: "src/*.js", path: "/abs/repo")`
  answered "no matches found" on every host without ripgrep for files that were
  plainly there. Candidates are now re-spelled the way rg's matcher sees them --
  leading `./` gone, then the invocation cwd stripped off an absolute path --
  and the matcher itself is segment-aware like rg's: `**` is zero or more whole
  segments, `*`/`?` never cross a `/`, a pattern containing a `/` is anchored at
  the search root, and one with no `/` matches the basename at any depth. Each
  rule was probed against rg 15.1 so a host with ripgrep and a host without
  cannot disagree about one pattern. (`core/skill_visibility.globMatch` keeps
  its looser semantics for skill path gating; the search engine no longer shares
  it.) Also: the absolute-pattern base-directory split now gates on the
  *expanded* pattern, so `~/sub/**/*.py` -- absolute only after tilde
  expansion -- is split instead of reaching `rg -g` unsplit and matching
  nothing.
- **`--disable-slash-commands` now applies to the headless path.** The flag
  parsed and folded into config but had exactly one production reader, the
  REPL's custom-command fallthrough; the `--print` path called
  `slash_expansion.resolve` unconditionally, so `--print "/name"
  --disable-slash-commands` expanded a workspace-supplied `commands/*.md` body
  anyway -- in exactly the unattended mode the switch exists for. The prompt is
  now handed to the model verbatim, which also means the command's
  `allowed-tools` grant is skipped, since the turn grant hangs off the same
  expansion value.

#### An on-prem OpenAI-compatible provider

##### Added

- `openai-compatible` provider for a self-hosted OpenAI-compatible server
  (vLLM, llama.cpp, LM Studio, SGLang, a gateway in front of them): no API key
  required, a base URL accepted with or without a trailing `/v1`, the context
  window discovered from `/v1/models` (`max_model_len`, `context_length` or
  `context_window`), and a 10-minute request-timeout floor for cold model
  loads. New provider page: `docs/reference/providers.md`.
- Plain HTTP to an on-prem endpoint, decided on the RESOLVED ADDRESS and never
  on the host string: loopback, RFC1918, IPv6 unique-local and IPv6 link-local
  pass; a public address, a name that resolves to one, a name that does not
  resolve, and the cloud metadata ranges are refused. mDNS `.local` names now
  resolve for real through `getaddrinfo` -- `std.Io.net.IpAddress.resolve`
  parses literals and issues no query, so a DNS name had always classified as
  "no address". New `src/core/private_net.zig` holds the one range table that
  this and the SSRF guard both read, with tests for every tricky form
  (`0x7f.1`, decimal IPs, `0177.0.0.1`, IPv6-mapped, `userinfo@`, trailing
  dot, `localhost.<public>`, `192.168.1.50.<public>`).
- The grant is per provider. `openai` does not carry it, so `OPENAI_BASE_URL`
  pointed at `http://` still refuses and choosing the on-prem provider stays a
  deliberate act.
- When a permitted host answers with both a private and a globally routable
  address -- which an ordinary home or office IPv6 network does -- the
  connection is pinned to the address that was classified (curl `--resolve`),
  so the authorisation and the connection are about the same address instead of
  leaving the choice to Happy Eyeballs. Such a request also stops following
  redirects: a 3xx would send the next request, `Authorization` header
  included, to a host nothing classified. Plaintext loopback is unchanged,
  because local MCP servers rely on same-host redirects.
- `zcode doctor` reports a `provider_base_url` check: which URL a run would
  actually use, which source it came from, what its host resolves to, and why
  the egress policy would refuse it -- so "your `.local` name has a public AAAA
  record", "that name does not resolve here" and "the URL is fine but this
  provider has no LAN grant" stop looking identical. `error.UrlPolicyDenied`
  now points at it.
- `scripts/ci/live_openai_compatible_smoke.sh`, the opt-in end-to-end gate
  (sibling of `live_local_provider_smoke.sh`, wired into CI behind
  `ZCODE_LIVE_COMPAT_SMOKE`): it asserts the base URL is permitted, that both
  URL spellings discover the model and its real context window, and that
  `openai` still refuses the same plain-HTTP URL. Metadata requests only; it
  skips when no endpoint is configured.

##### Fixed

- An OpenAI-compatible reply with no text (empty or null `content`, no
  `tool_calls`) fell through every extractor and was rendered to the user as
  its own raw JSON body, while the retry-on-empty path never saw an empty
  answer. It now extracts as the empty string, and the content-parts array
  shape some gateways use is read as well.
- A provider base URL written with the version segment
  (`http://host:8080/v1` -- what every one of these servers prints and what the
  OpenAI SDK expects) produced `/v1/v1/chat/completions` and a 404 that looked
  like a broken server. Both spellings now build the same endpoint, and a
  gateway path prefix is preserved.
- `AWS fd00:ec2::254` (IPv6 instance metadata) was permitted by the
  private-network opt-in because it sits inside `fc00::/7`. It is now refused.
- A discovered context window no longer loses to the `model_context_window`
  config default for the same model id: the active model is seeded into the
  `/model` catalog from config before discovery runs, so a server reporting
  `max_model_len` had its number dropped as a duplicate -- an operator serving
  a 262144-token model saw 200k, and one served with `--max-model-len 8192`
  would have overflowed.
- `zcode providers status`, `zcode doctor` and the onboarding checklist no
  longer ask for an API key for `openai-compatible`, which does not need one; a
  base URL is what makes it usable, and `OPENAI_COMPAT_API_KEY` is still
  honoured for a gateway that checks one.
- src/core/egress.zig: split the gate into a pinnable and an unpinnable form.
  `checkUrl` now runs with `.cannot_pin` and never resolves a plaintext host
  NAME (IP literal or `localhost` only); only `checkUrlVerdict`, whose caller
  applies `--resolve` and the redirect clamp, resolves names. Added
  `Verdict.plaintext_by_address` / `bypassProxy()` so a transport can be told
  to keep a plaintext-by-address request off every proxy. `SchemeCheck` now
  reports the plaintext class separately from the pin target.
- src/core/private_net.zig: extracted `isLocalhostName` as the one
  resolver-free name test (RFC 6761), used by both `resolveTarget` and the
  unpinnable gate.
- src/providers/common.zig: `EgressTransport` gained `bypass_proxy`, taken from
  the verdict, and `writeCurlRequestFiles` emits `noproxy = "*"` for it --
  overriding both the inherited `http_proxy`/`ALL_PROXY` and `~/.curlrc`. Added
  `appendModelInfoOwnedWithWindowAuthority`; `appendModelInfoOwned` delegates
  to it with authority false.
- src/core/enterprise_doctor.zig: the `provider_base_url` check asks
  `checkUrlVerdict`, matching the pinned transport whose decision it is
  predicting, so a `.local` name is not reported as refused when the real
  request allows it.
- src/core/types.zig: `ModelInfo.window_is_authoritative` -- did the window
  come from a server field, or is it the adapter's hardcoded fallback? Defaults
  to false (the safe direction).
- src/providers/openai.zig: `parseDiscoveredModels` marks the window
  authoritative only when `max_model_len` / `context_length` /
  `context_window` actually supplied it, not when it fell back to the 128k
  cloud default.
- src/repl_commands.zig: `CatalogSource` gained `discovered_authoritative`,
  and only that replaces a `.configured` window. An adapter's hardcoded guess
  can no longer shrink `cfg.model_context_window` (and with it the compaction
  budget) via `updateContextWindowForModel`.
- src/core/model_cache.zig: persist and read back `window_authoritative`, so
  the cache-reading run does not forget that a window was the server's own
  answer. An absent field reads as false.
- src/mcp/ide_client.zig, src/tools/http.zig: comments now state why these
  transports use the non-resolving form -- they hand the URL to
  std.http.Client / curl, so a name would be looked up a second time at
  connect time.
- docs/reference/providers.md: documented that plain HTTP ignores proxy
  variables (and why https does not), and that the name rows apply to the
  provider transport only, since an unpinnable caller still needs a literal or
  `localhost`.
- docs/reference/configuration.md: `model_context_window` now states the
  precedence -- kept as set unless the provider reports a real window for that
  exact model id; an adapter's default never overrides it.

#### A real-model benchmark tier

- build.zig.zon: 0.12.77 -> 0.12.78; bench/README.md score line refreshed to
  the same version (score unchanged at 253/271).
- bench: add `bench/live/`, a real-model task tier. 17 self-contained coding
  tasks, each a fixture repo plus a prompt plus a hidden check script the agent
  never sees, run after the agent exits against a clean copy of the result.
  Entry point `bench/live/run.sh [--cli zcode|reference|both] [--task ID]
  [--json out]`. Python stdlib only, strictly sequential against a shared
  endpoint, per-task timeout, isolated HOME and config, and the endpoint named
  only by `BENCH_LIVE_BASE_URL` / `BENCH_LIVE_MODEL`. Not wired into CI.
- bench: `bench/live/selftest.py` calibrates a live task without spending a
  token -- the pristine fixture must fail its check and a known-good solution
  must pass it. All 17 tasks calibrate; the pass caught two checks that would
  have reported false findings.
- bench: the live tier's reference leg probes whether the endpoint also serves
  the Anthropic Messages API and, when it does, runs `claude -p` against the
  same model so both harnesses are compared on equal footing; when it does
  not, the leg is skipped with a stated reason rather than silently omitted.
- fix(providers): carry the project instruction stack into every OpenAI-shaped
  request. `writeMultiTurnMessages` slices the final user message from
  `[CONTEXT]`/`[USER]` onwards so the conversation history is not sent twice,
  and `CLAUDE.md` renders above `[HISTORY]`, so the slice dropped it --
  `openai`, `deepseek`, `azure`, `groq`, `openrouter` and `local` all stopped
  sending project instructions as soon as a conversation had a second turn. The
  instruction region now goes as its own system message.
- src/core/prompt_engine.zig: new `findBlockHeader` — line-start-anchored
  block-header search, so a mid-line `[INSTRUCTIONS]` mention (the
  PROMPT_GUIDE's own `project_rules=[INSTRUCTIONS] ...` line, a tool
  description, a quoted file) is not treated as a header.
- src/core/prompt_engine.zig: new `instructionStackWindow` — the packet prefix
  above the first of `[TOOLS]\n`, `[HISTORY]\n` and
  `user_packet_static_boundary`; returns null when the packet carries none of
  the three, i.e. it did not come from `renderUserPromptPacket`.
- src/core/prompt_engine.zig: `instructionsRegion` now searches only that
  window, and additionally requires the region to open with `source=` (how the
  renderer opens every stack entry). The old `user_packet_static_boundary`
  fallback is gone because the window's own end already is that bound.
- src/providers/common.zig: comment at the `writeMultiTurnMessages`
  system-message site recording that `system` is the request's privilege
  ceiling and why evidence blocks cannot reach it.
- src/core/prompt_engine.zig: 5 new tests (marker planted in `[CONTEXT]`,
  planted in `[HISTORY]`, both through the real `renderUserPromptPacket`, a
  mid-line mention, and a guard for a stack that is the last block above the
  boundary).
- src/providers/common.zig: 1 new test asserting the only `{"role":"system"` in
  the body is the real system prompt, that the `[HISTORY]` plant appears
  nowhere, and that the `[CONTEXT]` plant appears exactly once — in the final
  user message, as evidence.

### Parity benchmark, round 3 (0.12.77)

Round 3 of the parity loop closes all 13 failures completeness pass 2 found,
across five lanes, taking the parity score from 233/246 to **247/247 = 100%**
(one new scenario, 247 in total; the ratchet in `bench/baseline.json` went from
241 to 247 ids and nothing was removed). Every item below except the last
section is a zcode behaviour change, not a benchmark change.

#### Tool-set switches: what the request advertises

- **`--restricted` now exists.** The flag was unrecognised, so an evaluation
  harness invoking `zcode --restricted --print ...` exited 2 with empty stdout
  and never made a request. It removes `WebFetch` and the built-in tools whose
  own job is to run a command or code the model wrote (`Bash`/shell, `Monitor`,
  `REPL`, `RunTests`, `TaskRun`), with the documented escape hatch that naming a
  removed tool in `--tools` keeps it.
- **A bare `permissions.deny` entry now REMOVES the tool** from the request
  instead of only failing the call at dispatch, so the model is no longer shown
  a tool it will be refused for using. The tool position is a glob:
  `deny: ["mcp__*"]` removes every MCP tool across every server — including
  servers the admin who wrote the rule has never heard of — and `deny: ["*"]`
  removes everything. Only the bare form removes; a scoped entry
  (`WebFetch(domain:*)`, `Bash(rm:*)`, `*(rm:*)`) stays a rule about one call
  shape and leaves the tool advertised.
- **`CLAUDE_CODE_DISABLE_WEB_FETCH` is now read:** a truthy value removes the
  `WebFetch` tool and leaves `WebSearch` available. It appeared nowhere in the
  tree before.
- **The task-tracking default arm is now `TaskCreate`/`TaskUpdate`/`TaskGet`/
  `TaskList`**, with `CLAUDE_CODE_ENABLE_TASKS=0` providing the legacy
  `TodoWrite` instead. All four `Task` tools already had schemas and dispatch
  handlers; they were absent from the always-loaded set, which hardcoded
  `TodoWrite`, so naming them in `--tools` could not reach them. Whichever arm
  is not loaded stays reachable through the `ToolSearch` advisory.
- **`--restricted` and `CLAUDE_CODE_DISABLE_WEB_FETCH` also close the dispatch
  gate**, so a removed tool cannot be reached through a name the request never
  advertised (`shell` for `Bash`, `web_fetch` for `WebFetch`) or through a
  `tool_use` replayed from resumed history.
- **`--restricted` gates the executing *capability*, not just the tool name.**
  `Task{action:"run"}` shares its handler with `TaskRun`, so the flag would have
  removed the named tool and left the same spawn reachable through the `Task`
  tool's `run` action. `ToolRemoval.removesCall(name, args)` now answers the
  dispatch gate, so that one action is refused while `Task`'s tracking actions
  keep working — the flag does not cost a session its task list.

#### Permission-rule grammar

- **An unanchored glob in the TOOL position of an `allow` rule is now skipped
  and auto-approves nothing.** `allow: ["*"]` was a blanket grant, so a typo or
  an over-broad entry in a settings file silently approved every call in an
  unattended run. Allow rules keep the one documented anchored glob — a literal
  `mcp__<server>__` prefix with a glob-free server, which now also covers
  `mcp__github__get_*` — and the glob-free server-level form `mcp__<server>` is
  unchanged.
- **Deny and ask rules now really do glob-match the full tool name**, so
  `mcp__*` and `B*` refuse a call instead of quietly matching nothing. An
  `mcp__*` deny previously compared the pattern's server literally and did not
  even refuse, let alone remove; this closes the rule for the segmented-`Bash`
  and `mcp_invoke` paths too. It is the same case-insensitive glob the tool
  removal pass applies, so one spelling means one thing in both seams.
- **The documented `Tool(param:value)` form matches a top-level input
  parameter** on any built-in tool for deny and ask rules —
  `Bash(run_in_background:true)`, `Agent(model:opus)`, `Agent(isolation:*)`. The
  branch fires only when the name before the colon is an actual top-level input
  key of the call, so it never shadows the `Bash(mkdir:*)` command-prefix form,
  and it is additive: a deny/ask rule keeps every match it had. The rule covers
  **every spelling the dispatcher reads**, not just the one key it spells —
  `run_in_background`/`background`, `subagent_type`/`agent`,
  `taskId`/`id`/`shell_id`/`bash_id` are one value each, resolved from one list
  (`arg_parse.ARG_ALIAS_GROUPS`) that the gate and the dispatcher now share.
- **A parameter rule naming a tool's primary content field** (`command`,
  `file_path`, `path`, `notebook_path`, `url`) stays unmatchable as documented,
  and both dead-rule shapes — that one and an unanchored allow glob — are now
  logged when the rule loads instead of being silently stored.
- **`Agent(<name>)` deny rules now actually block that subagent.** The round
  loop dispatches `Agent`, `AskUserQuestion`, `TodoRead`/`TodoWrite` and the
  plan-mode pair through its own handlers, which skipped the permission gate
  entirely — so a deny rule, a `--disallowedTools` entry and an active agent's
  own policy were never consulted for any of them, and a denied subagent spawned
  and reported success. All four now pass one shared pre-dispatch gate that
  reuses the same deny/ask/allow decision the generic dispatcher applies.
- **An `Agent(<type>)` rule is matched against the call's `subagent_type`**
  rather than as free text over the whole serialized arguments, so a rule
  discriminates between subagents as documented. An `allow` rule matches the
  exact identity (or an explicit glob) and nothing else; a `deny`/`ask` rule
  keeps its fail-closed fallback, so no rule that denied something before stops
  denying it.

#### Hooks

- **A hook returning `continue: false` now stops the run** instead of being
  silently ignored. The field was parsed and carried on the hook result but read
  by nothing, so a CI-guard hook could print a complaint and the agent would
  carry on to the next model request. The stop is honored at the loop's round
  boundary and works for every hook event, not just one. `stopReason` becomes
  the message the user (and a `--print` envelope) sees, and the run still reports
  success and exits 0 — the hook got exactly what it asked for. On a
  `PostToolUse` hook the tool has already run, so the guarantee is "no further
  model request", not that the call is undone.
- **The stop is scoped to the run that fired it.** The latch was module-level,
  and background sub-agents are real threads in the same process firing hooks
  through the same funnel, so a background agent's stop broke the foreground
  turn at its next round boundary, a foreground latch killed in-flight
  background agents, and the depth-0 clear erased a background agent's stop.
  The latch is now a value owned by the loop that honors it
  (`hooks.StopLatch`), installed per turn and found through a thread-local;
  install is first-one-wins per thread, so a foreground sub-agent shares its
  caller's latch (one synchronous chain, one stop) while a background agent owns
  one nothing else can see or erase.

#### Anthropic wire parameters

- **`CLAUDE_CODE_MAX_OUTPUT_TOKENS` now sets `max_tokens` on every Anthropic
  request.** It was read nowhere, so the request always carried
  `reserved_output_tokens` (16384 by default) however low the operator set the
  cap. It is a **ceiling**: `@min(requested, ceiling)`, so it lowers a caller's
  cap and never raises it, and the wire can only be at or under what the prompt
  window budgeted. Values above 128000 are lowered to 128000, and the documented
  number format (`64_000`, `2e3`) is accepted. Letting the pin win outright
  would have handed the operator's cost knob to the 64-token session title, the
  300-token preprocessor pass and the 4096-token compaction summary, and a pin
  above `reserved_output_tokens` would have guaranteed the
  `input length and max_tokens exceed context limit` 400.
- **`MAX_THINKING_TOKENS` now puts a `thinking: {type: enabled, budget_tokens:
  N}` parameter on the request**, including at the default `/effort auto` where
  the parameter used to be omitted entirely. The budget is capped one token
  below the request's max output tokens and never set below 1024;
  `MAX_THINKING_TOKENS=0` turns thinking off.
- **`CLAUDE_CODE_DISABLE_THINKING` omits the `thinking` parameter** from every
  request, for proxies and gateways that reject it.
- **One decision per request for the thinking parameter and its beta token.**
  The three `anthropic-beta` sites judged thinking independently of the body, so
  `CLAUDE_CODE_DISABLE_THINKING` stripped `thinking` yet still advertised
  `interleaved-thinking-2025-05-14` — a 400 from the Messages API, i.e. the knob
  broke working runs — and `MAX_THINKING_TOKENS` at `.auto` sent a budget with no
  beta token. `planThinking(request)` now feeds the body writer and
  `betaValueForRequest(...)` is the single seam `send`/`stream`/`streamLive` all
  call.
- **An operator-pinned ceiling is honoured by the recovery paths.** The 8k→64k
  truncation escalation no longer announces a retry at a cap the request builder
  would clamp away (it escalates to `@min(next, ceiling)` and declines only when
  the ceiling swallows the whole increase, so the progress line matches the
  wire), and the 400 `max_tokens`-overflow recovery no longer retries a request
  whose correction cannot reach the wire.
- **The ceiling is applied per provider.** Only the Anthropic adapter writes it,
  so the overflow recovery no longer refuses itself for `openai`/`gemini`/
  `openrouter`/`local`/`ollama` users over a pin their request body never
  carried; it compares the caps as the body will write them, so a correction the
  ceiling really would swallow still fails closed.
- **`--fallback-model` / `fallbackModel` now actually switches models** when the
  primary stays overloaded. The Anthropic adapter's own retry loop sat below the
  consecutive-overload counter that arms the swap and absorbed every 529, so the
  counter never moved and the swap was reachable only after the adapter had first
  spent its own retry budget on the overloaded model.
- **The request retried after a fallback swap no longer carries a freed model
  id.** It kept borrowing the `active_model` buffer the swap had just released,
  so the fallback request went out with recycled heap bytes where the model name
  belonged.
- **`--fallback-model haiku` now resolves the alias to a model id.** The config
  loader resolves aliases in `fallbackModel`, but it runs before the flag is
  applied, so a bare alias on the flag reached the wire as the model id `haiku`.
- **Overload retries now live in one layer that carries both layers' budget.**
  Returning `error.ServerOverloaded` on the first occurrence armed the fallback
  counter but left overloads retried only by the turn loop's linear waits, so
  with no `fallback_model` (the default) a burst that used to ride out 9 attempts
  failed the turn after 3 and ~0.9s. The adapter now retries a 529 on its own
  exponential 100ms→30s schedule with a budget of `(n+1)^2 - 1` for
  `provider_retry_count = n`, placed after the `x-should-retry` verdict (a 529
  the server waved off still stops at once) and after the unattended-retry
  branch (persistent mode still wins). `retry-after`/reset-header precedence, the
  60s hostile-header clamp and the `api_retry` event are unchanged.

#### Instruction and memory files

- **`CLAUDE_CODE_DISABLE_CLAUDE_MDS` now keeps every instruction file out of
  context.** The documented switch appeared nowhere in the tree, so discovery ran
  unconditionally and an admin who set it fleet-wide still had every `CLAUDE.md`
  in the request. `instructions.instructionFilesDisabled()` is the new gate
  (truthy `ZCODE_DISABLE_INSTRUCTION_FILES` or the `CLAUDE_CODE_DISABLE_CLAUDE_MDS`
  alias ⇒ off, either name defined-falsy ⇒ forced on, default on), consulted at
  the top of `discover()` and above its cross-turn cache.
- **It suppresses both scopes and the whole instruction table**: the upward
  cwd-to-repo-root walk, the on-demand subdirectory scan and the `$HOME` user
  scope, and not only the file literally named `CLAUDE.md` — `ZCODE.md`,
  `AGENTS.md`, `GEMINI.md` and the `.local.md` variants share that precedence
  table and the same prompt section, so suppressing one spelling would let any
  repository shipping `AGENTS.md` defeat the gate.
- **The switch reaches auto memory too.** `memory_gate.isAutoMemoryEnabled`
  never consulted it, so with the variable set the system prompt still carried
  the memory taxonomy block, the `## MEMORY.md` index and the relevance-recalled
  entries. It is now step 1 of that chain, above the narrower
  `ZCODE_DISABLE_AUTO_MEMORY` env flag, so a fleet-wide switch is not punched
  through by a narrow `=0` in a child environment; the escape hatch is the broad
  switch's own defined-falsy value. Knock-on, stated rather than hidden: that
  gate is the single one for the whole subsystem, so the switch also stops
  turn-end memory extraction and auto-dream, the same way `--bare` already
  behaves through it. `CLAUDE_CODE_DISABLE_AUTO_MEMORY` keeps its own narrower
  meaning (auto memory off, instruction files kept).

#### Benchmark and docs

- One new scenario,
  `bench/scenarios/mcp/mcp-tool-name-glob-deny-refuses-the-call`: a
  `deny: ["mcp__*"]` plus a user-scope allow of one MCP tool, where the scripted
  call writes a file. It passes on the reference and on fixed zcode and fails on
  a pre-fix build, so it pins the *refusal* half of the glob deny separately from
  the *removal* half the sibling scenario asserts.
- `docs/guides/permissions-and-sandbox.md` documents the deny/ask tool-position
  glob: full-name match, `mcp__*` covering servers added later, one rule both
  removing the tool and refusing the call, and allow staying anchored.
- `--list-env` and `/env` document `CLAUDE_CODE_MAX_OUTPUT_TOKENS`,
  `MAX_THINKING_TOKENS`, `CLAUDE_CODE_DISABLE_THINKING`,
  `ZCODE_DISABLE_INSTRUCTION_FILES` and `CLAUDE_CODE_DISABLE_CLAUDE_MDS`.

### Parity benchmark, completeness pass 2 (0.12.76)

Benchmark only — no zcode behaviour changed in this entry. 24 new scenarios for
documented, headless-testable behaviour that nothing in the suite covered,
taking `bench/` from 222 to 246 scenarios. All 24 pass on the reference CLI
(2.1.333); 13 of them fail on zcode today, which takes the parity score from
222/222 to **233/246**. The 13 are the findings, not a regression: the ratchet
in `bench/baseline.json` gained only the 11 ids zcode already passes, and no id
was removed.

What the new scenarios cover, and where zcode diverges:

- **Request parameters an operator sets by environment variable.**
  `CLAUDE_CODE_MAX_OUTPUT_TOKENS` does not reach `max_tokens` (zcode sends its
  own 16384), and `MAX_THINKING_TOKENS` produces no `thinking` parameter at
  all. `CLAUDE_CODE_DISABLE_THINKING` passes, but only because nothing was
  there to omit.
- **Tool-set switches.** `--restricted` is rejected outright (exit 2);
  `CLAUDE_CODE_DISABLE_WEB_FETCH` and a bare `WebFetch` deny rule both leave
  `WebFetch` advertised; the default task-tracking arm is `TodoWrite` rather
  than the four documented `Task*` tools (the `CLAUDE_CODE_ENABLE_TASKS=0` arm
  passes).
- **The permission-rule grammar's *removing* and *parameter* forms.** A
  `mcp__*` glob deny leaves every MCP tool advertised; `Agent(<name>)`,
  `Bash(<param>:<value>)` and the documented rule that an unanchored allow glob
  such as `"*"` approves nothing are all not applied — the last of those is the
  fail-open one, since a `"*"` in an allow list currently reads as a blanket
  grant.
- **`CLAUDE_CODE_DISABLE_CLAUDE_MDS`** does not keep `CLAUDE.md` out of context.
- **A hook's universal `continue: false`** does not end the run.
- **`--fallback-model`** does not move the turn to the fallback model when the
  primary stays overloaded.

Eleven do pass, and are now ratcheted: `Bash(command:…)` rules being correctly
ignored, a program-position Bash wildcard, a `WebFetch(domain:host.*)` single-
label match, the inline-JSON form of `--mcp-config`, `--debug-file`,
`--replay-user-messages`, `CLAUDE_CODE_ENABLE_TASKS=0`, `CLAUDE_PROJECT_DIR` in
a hook's environment, a `SubagentStop` hook, and a `PostToolUse`
`decision: block` reason reaching the model.

The assertion vocabulary gained one check, `request_body_field`, for a request's
own numeric parameters and for the documented "omit this parameter" switches. It
refuses by construction any path starting at `system`, `messages` or `tools`, so
it cannot be pointed at model-facing content. `bench/README.md` also records
three calibration facts the pass established against the reference: every
*allow* rule must sit at user scope in a headless run (not just `Write`/`Edit`
ones, as the note previously implied), a Bash rule does not match a compound
command so a redirect defeats one, and the reference holds `Glob`, `Grep`,
`WebFetch`, `ExitPlanMode` and the task tools behind tool search — so any
scenario asserting on their presence must name them in `--tools` or the
assertion is vacuous.

### Parity benchmark, round 2 (0.12.75)

Six more lanes against `bench/`, now 222 scenarios. Round 1 closed the wire,
the headless contract and the tool semantics; round 2 is about the knobs and
gates that the public documentation describes but zcode either ignored or
applied in the wrong scope. It also retires both of round 1's "deliberate
divergences" by giving zcode the workspace-trust concept it said it lacked.

#### Bash tool: two documented environment knobs

- `CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR` is now honoured. The "snap back to
  the project root after every command" behaviour was already implemented, but
  only zcode's private `ZCODE_MAINTAIN_PROJECT_CWD` spelling turned it on; the
  documented name was ignored, so a `cd` stuck and the next command's relative
  paths resolved in the subdirectory. Either name now works.
- New `bashOutputMaxChars` setting (`settings.json`, all five sources, up to
  128,000 characters) sizes the inline output ceiling and the read-back window
  together. When it is set it outranks `BASH_MAX_OUTPUT_LENGTH`, which is then
  not consulted at all. With the setting absent, `BASH_MAX_OUTPUT_LENGTH`
  governs exactly as before.

#### Headless: retry and plugin-load visibility

- `--output-format stream-json` now emits the documented `system`/`api_retry`
  event before each provider retry, carrying `attempt`, `max_retries`,
  `retry_delay_ms`, `error_status` (`null` when the attempt got no HTTP
  response) and the `error` category. Every provider benefits at once: the
  event is driven by the process-wide retry fan-out each adapter's retry loop
  already calls, which until now only the interactive spinner listened to, so a
  headless retry was invisible.
- The turn-level retry loop announces on that seam too. `agent_history`'s
  `callWithAdapter` wraps both the buffered and the streaming branch and
  notified neither, so a retried `--include-partial-messages` turn stayed
  silent even though the buffered sibling did not; the env-gated
  persistent/unattended retry branch had the same hole.
- Attempt numbering is per layer, and now documented as such at the call site,
  on `providers/common.RetryEvent.attempt` and on
  `sdk/headless.TurnEventLog.retry_budget`. Each retry layer counts its own
  attempts against its own budget, so a request that retries in both announces
  `attempt: 1` once per layer.
- `system`/`init` now carries the documented `plugin_errors` array when a
  `--plugin-dir` fails to load, each entry `{plugin, type, message, path}` with
  the resolved absolute path so several `--plugin-dir` values can be told
  apart. Loading stays non-fatal (the run still exits 0 with a success result),
  but a failure is no longer silent: it was discarded by a bare `catch
  continue`, which left the documented CI gate for "my plugin didn't load" with
  nothing to read. The key is omitted when there are no errors, matching
  `mcp_server_errors`.
- `core/plugins.listWithErrors` is the new error-reporting entry point;
  `plugins.list` keeps its old quiet behaviour for its existing callers.

#### Permissions: rule reach and the bypass kill switch

- A `dir/**`, `dir/*`, `dir/` or bare `dir` path rule now covers the directory
  **itself**, not only the files beneath it, for every rule type. `Grep` and
  `Glob` are handed a directory as their path argument, so
  `deny: ["Read(./secret-dir/**)"]` silently did not reach them and the matched
  line went to the model. The allow side is covered too, as the documentation's
  "How deep a pattern matches" section states: excluding it was not
  fail-closed in effect, it just turned `allow: ["Read(src/**)"]` plus
  `Grep path=src` into a prompt, i.e. a refusal in a `--print` run of a search
  the rule approves.
- `permissions.disableBypassPermissionsMode` is honoured from any settings
  file, not just the managed/policy scope — the documented self-lockout ("a
  user can set it in their own settings to lock themselves out of bypass
  mode") previously did nothing. A policy-scope setting still refuses the
  invocation outright; an ordinary user/project/local/`--settings` setting now
  downgrades the requested mode and lets the run start, so every call faces the
  normal permission gate.
- A refused bypass now lands in the mode its own warning names. The downgrade
  rewrote `approval_mode`/`permission_mode` only when they already held a
  bypass name, while `-y`/`--yolo`/`--dangerously-skip-permissions` set only
  the `yolo` flag — so the run continued in `tiered-auto`, which auto-approves
  the whole LOW *and MEDIUM* tier (Bash is MEDIUM), while stderr said
  "continuing in 'default' mode". Interactive sessions and any run that names
  a mode were exposed; the plain headless path was masked by
  `applyHeadlessManualDefault`. The downgrade is not an unconditional
  overwrite: it moves the run off only the modes that auto-approve more than
  `default` would (the bypass spellings, `acceptEdits`, `tiered-auto`), so
  `--permission-mode plan -y` keeps `plan` rather than being widened by the
  code asked to narrow it, and an unset `permission_mode` stays unset.
- `/yolo`, the auto-mode dialog and `/permissions mode bypassPermissions` now
  consult `permissions.disableBypassPermissionsMode` in both scopes, so a
  user-scope lockout cannot be undone from inside the session (`/permissions
  mode` persists the mode, so the hole would have outlived it). Their shared
  refusal message no longer blames "managed settings".

#### `--bare` is a real auto-discovery kill switch

- `--bare` / `--simple` now skips auto-discovery of hooks, skills, custom
  commands, subagents, installed plugins, MCP servers, auto memory and
  CLAUDE.md — not just auto-memory. It still reads the settings files and their
  permission rules, so a deny or allow rule in `~/.claude/settings.json`
  applies exactly as it does without the flag even though the `hooks` block in
  that same file does not run.
- No hooks run from any source under `--bare`: settings.json hooks, legacy
  `.sh` hook files, plugin-manifest hooks and session-registered hooks are all
  stopped at one gate.
- The project's CLAUDE.md / AGENTS.md / GEMINI.md / ZCODE.md (and
  `.claude/rules/*.md`) are not loaded, and the skills listing is not sent.
- Only `--mcp-config` servers are connected; project `.mcp.json` and the
  settings-scope registries are not read.
- `--agents <file-or-json>` and `--plugin-dir` still load under `--bare`, and
  the built-in skills and agents are unaffected — bare mode skips disk
  discovery, not the things you hand it. A `--plugin-dir` plugin's skills and
  subagents were inert because their only consumers returned before
  `appendPluginSkills`/`appendPluginAgents`; both now run under their own bare
  gate. Hooks remain the one documented exception.
- Bare mode no longer defeats enterprise-managed hooks. The bare branch
  returned `disable_all` — a verdict reachable only from the policy source —
  ahead of every settings read. It now joins the non-policy `disable_all`
  family instead, so the user/project/local/plugin hooks the docs name are
  skipped while a managed `allowManagedHooksOnly` /
  `strictPluginOnlyCustomization` hook keeps running, and a managed
  `disableAllHooks` still wins in the other direction. The cost, accepted: a
  bare hook dispatch reads the policy settings source instead of returning
  before any disk read. The gate is still captured once per session.
- An exported `ZCODE_SIMPLE` / `CLAUDE_CODE_SIMPLE` now gives a *whole* bare
  run. It was never consulted when `Config.bare` was computed, so the env
  carrier produced a half-bare session: hooks, skills, commands, subagents,
  plugins and auto-memory skipped, but CLAUDE.md still injected, the skills
  listing still rendered and the MCP scoped config still enabled. A
  defined-falsy `ZCODE_SIMPLE=0` still reads as not-bare, so the wrapper
  off-switch survives.
- A settings `env` block can no longer switch this process into bare or safe
  mode: `ZCODE_SIMPLE`, `CLAUDE_CODE_SIMPLE`, `ZCODE_SAFE_MODE` and
  `CLAUDE_CODE_SAFE_MODE` are withheld from the in-process override map
  alongside the store-location family, so a checked-out repo's
  `.claude/settings.json` cannot turn the mode on for the run that reads it.
  The documented subprocess effect via `cfg.settings_env` is untouched.

#### Workspace trust, and round 1's two divergences retired

- Workspace trust is now a real model rather than three disagreeing gates.
  `core/workspace_trust.zig` turns the trust store's one bit, the kind of run,
  a `workspaceTrust` settings key and a `ZCODE_WORKSPACE_TRUST` env override
  into a single auditable verdict that both the hook engine and the MCP client
  consult.
- **Product decision:** the headless default now matches the public
  documentation. A `--print`/SDK run uses the project's `.claude/settings.json`
  hooks and connects its `.mcp.json` servers even in a folder that was never
  trusted. An interactive session still requires `zcode trust allow`. This is
  what closes `pretooluse-exit2-blocks-bash` and `mcp-project-config-loads`,
  the two scenarios round 1 recorded as deliberate divergences.
- Four documented ways to switch that grant off: `ZCODE_WORKSPACE_TRUST=never`
  (or `store` for the previous fail-closed posture), a `workspaceTrust` key in
  user / `--settings` / managed settings (a managed value is a hard pin the env
  var cannot lift), `--bare`, and `--setting-sources user`.
  `ZCODE_WORKSPACE_TRUST=always` is the opt-in for an automation host that owns
  its checkout. A repository settings file cannot vote on its own trust —
  `workspaceTrust` is read only from user, `--settings` and managed sources.
- The grant is never silent. When it is what actually let repository-supplied
  content execute, zcode prints one stderr line naming the directory, the file
  and the switch that turns it off. That line now also covers a grant that came
  from a pre-existing `zcode trust allow` entry, which previously gained
  arbitrary-command authority with no diagnostic because the gate had never
  consulted the store before.
- `zcode trust allow` now actually enables a project `settings.json` hook. It
  previously did not: the hook gate ignored the trust store entirely and only
  honoured a per-file `zcode trust hook-allow` fingerprint.
- A per-file decision outranks the directory grant, in both directions. The
  fingerprint had stopped being a deny: a recorded row whose fingerprint no
  longer matched fell through to the workspace grant, so an allowed-then-edited
  `settings.json` was re-approved by a grant made before the edit existed, and
  `hook-revoke` deleted the row outright and so was a no-op in exactly the runs
  where workspace trust grants settings-file hooks. A row about a file now
  answers the question: `revoked` is a hard false, a stale fingerprint is a
  hard false, neither falls through. `hook-revoke` keeps the row and flips it
  to a deny (fingerprint cleared to `""`, which can never equal a sha256
  digest, so an older zcode reading the file also refuses) and `hook-allow`
  overwrites a deny. The new `revoked` field in `hooks.json` reads back
  fail-closed.
- Trust stays scoped per content kind, matching the documented table. Project
  `permissions.allow` / `additionalDirectories`, frontmatter hooks in a project
  subagent or `SKILL.md`, the legacy `.zcode/hooks/*.sh` files, and a
  `.mcp.json` `headersHelper` still require an explicit trust-store entry in
  every kind of run.
- `--setting-sources user` now withholds hooks declared in a project
  `settings.json` — the hook source loop read each settings file directly and
  bypassed the source selection — and also withholds the project `.mcp.json`
  servers, as documented. A user-scope `workspaceTrust` pin, by contrast,
  survives a `--setting-sources` that omits `user`: it is a safety pin, read
  through the new `settings_sources.readSourceIgnoringSelection`, while every
  *granting* key stays behind the gate or the flag would stop meaning anything.
- The verdict is computed once per process instead of once per hook dispatch
  per settings file, which had put a `git rev-parse` fork on a path that
  previously forked nothing. It is memoized on a hash of every external input
  that can change the answer — cwd, `HOME`, `XDG_CONFIG_HOME`,
  `ZCODE_WORKSPACE_TRUST`, `ZCODE_SIMPLE`, `CLAUDE_CODE_SIMPLE`,
  `ZCODE_MANAGED_SETTINGS_JSON`, the installed `--settings` value, the run
  kind, and a trust-store mutation epoch bumped by `trust.allow`/`trust.revoke`
  so an in-process grant cannot read a stale bit. It deliberately does not
  notice a settings file edited mid-run.
- `docs/guides/permissions-and-sandbox.md` documents all of it: `zcode trust
  hook-revoke <file>` as the fifth, surgical opt-out; the `workspaceTrust` pin
  as read regardless of `--setting-sources`; the
  per-file-decision-outranks-the-directory rule; and the stderr line.

#### CLI

- `--disallowedTools "*"` now does what the flag documents and removes every
  tool from the advertised set and from dispatch, instead of looking for a tool
  literally named `*` and so filtering nothing. Only a **bare** `*` is a
  wildcard: a scoped entry such as `Bash(rm:*)` is still a permission rule
  about one call shape and keeps its tool advertised.

### Parity benchmark, round 1 (0.12.74)

Six lanes of work measured against `bench/`, the black-box parity benchmark:
197 scenarios driven against a scripted mock of the public Messages API, with
the installed `claude` CLI as the calibration leg. zcode went from 70 passing
ids to **195 of 197**. The two it still fails are deliberate divergences,
recorded at the end of this section.

#### The wire: a real Messages API conversation

- Anthropic requests now carry the real Messages API conversation: assistant
  `tool_use` blocks with the model's own ids, followed by the matching
  `tool_result` blocks, instead of one regenerated user message per round that
  replayed tool calls as flattened `[HISTORY]` text.
- A tool result now reports `is_error` the way the API documents it — set when
  a permission gate refused the call, when the call never ran, or when it ran
  and reported failure; not set merely because a search found nothing or a
  `diff` exited 1.
- A tool with its own error channel is believed over any reading of its prose:
  an MCP server's `isError: true`, and a built-in tool's `[tool_error=true]`
  marker, both reach `tool_result.is_error` directly. A Grep whose *pattern*
  the engine rejected is the case that matters — reported as a successful
  search, it reads to the model as "the text is not there".
- A `Read` of an image comes back as a real image content block in the tool
  result, instead of base64 buried in a string.
- An extended-thinking block is echoed back with its signature alongside the
  tool result for the same assistant turn, as the API requires. An *unsigned*
  block is dropped rather than echoed: the signature is the provider's own, so
  there is nothing to put in its place, and a stalled stream really does
  produce one.
- Every `tool_use` a round recorded is answered before the next request, so a
  mid-turn compaction or a Stop-hook continuation can no longer leave an
  assistant turn whose calls nothing answers — which the API rejects.
- An instruction that activates mid-turn now reaches the model in the round
  that activated it. A subdirectory `CLAUDE.md` and a `paths:`-scoped rule
  load only once a file they govern is touched, but the instruction stack is
  rendered above the prompt-cache boundary, which the per-round delta cuts —
  so such an instruction was rendered into a packet no later request sent.
- HTTP retries follow the response: `x-should-retry` decides whether to come
  back (in both directions), and `retry-after` /
  `anthropic-ratelimit-unified-reset` decide when, capped at 60 seconds. A 429
  is retried instead of failing the turn; a 500 that says
  `x-should-retry: false` stops after one request instead of spending the whole
  budget.
- The agent loop no longer burns an extra model round when the assistant says
  it is stopping ("I will stop there") — that was read as an
  announced-but-unmade tool call.

#### Headless contract

- `--print` and the `run`/`exec` one-shots start in Manual permission mode when
  no mode is given, so a call no rule, flag or mode approves is denied instead
  of auto-approved. The previous default auto-approved every LOW and MEDIUM
  call with no approver at all, which let a headless run execute Bash, Write
  and Edit unprompted.
- Plan mode's edit block can no longer be lifted by a `permissions.allow`
  rule — and plan mode now has an exit: after plan approval the gate resolves
  to `default`, so the Edit the plan asked for can actually be made. The
  reported mode is unchanged, so the footer chip, `/status` and hook payloads
  still say `plan`.
- An `Edit(path)` rule covers Write, MultiEdit and NotebookEdit, and a `Read`
  deny rule also blocks Edit, Write and MultiEdit on the same path — and stops
  the prompt-context assembler auto-injecting that file's contents, which had
  no tool call for the gate to refuse. A `Read` *allow* rule deliberately
  grants nothing to Write.
- `--allowedTools` pre-approves instead of restricting the advertised tool set
  (`--tools` is the restriction flag), and a scoped
  `--disallowedTools "Bash(rm:*)"` keeps Bash advertised instead of removing
  it. Both become real permission rules layered over `settings.json`.
- `num_turns` counts agentic rounds, `--max-turns N` reports `error_max_turns`
  only when the cap is what stopped the turn, a terminal API failure reports
  `api_error_status` and the provider's message in the envelope, and `result`
  is carried on failures too.
- `--json-schema` advertises the `StructuredOutput` tool with the caller's
  schema and returns the validated object in `structured_output`. It was never
  advertised, so every call was rejected and the run spent its whole retry
  budget on identical requests.
- Piped stdin is added to the prompt in `--print` mode, and
  `--include-partial-messages` is rejected up front unless
  `--print --output-format stream-json` is in force.
- The `stream-json` `tool_use`/`tool_result` events carry the model's own
  `tool_use` id, not one zcode minted, so a host can correlate them with the
  assistant message it just streamed. Hook payloads report the same real id.

#### Hooks, commands, skills, plugins

- User-scope hooks declared in `~/.claude/settings.json` now fire. The engine
  read only zcode's own `settings.json`, so a hook in the documented location
  never ran, even though the same file's `permissions` and `env` blocks were
  already honoured.
- `tool_input` on a hook's stdin is the tool's input JSON object, as the
  contract documents, instead of a flat `key=value;key=value` string — every
  `.tool_input.command` / `.tool_input.file_path` expression in every hook
  script used to evaluate to `null`.
- A PreToolUse hook's `hookSpecificOutput.updatedInput` actually rewrites the
  call's arguments. The rewritten JSON was handed to the tools in a form they
  could not read, so the call ran with no arguments at all.
- A hook's stderr is no longer discarded: at exit 2 it is the reason the action
  was blocked, and a PostToolUse hook's stderr reaches the model. Plain stdout
  from a UserPromptSubmit, UserPromptExpansion, SessionStart or PostModelSwitch
  hook is added to context, as the exit-code table describes.
- Every lifecycle hook payload carries `session_id`, `transcript_path`,
  `prompt_id` and `agent_id`.
- A project- or local-scope `settings.json` whose hooks are skipped as
  untrusted says so once on stderr, naming the file and the
  `zcode trust hook-allow` command that trusts it. The skip used to be silent.
- `zcode --print "/my-command"` expands the command instead of sending the
  literal slash text. Custom commands, `$ARGUMENTS`, `$0`/`$1`/`$2`
  positionals, `commands/<dir>/` namespaces and user-invocable skills were all
  inert in headless mode.
- A command's or skill's `allowed-tools` grant works for rule-shaped entries
  such as `Bash(touch:*)`, and the grant is transient and turn-scoped: it is
  never written to the permission-rule file, it is workspace-scoped rather than
  global, and `/rewind` and a session fork drop it.
- `--plugin-dir <path>` loads the plugin (the flag was accepted and ignored),
  and a plugin whose manifest sits at `.claude-plugin/plugin.json` — the
  documented layout — is discovered.

#### Settings, instructions, model aliases

- `--settings <file-or-json>` has an effect at all: level 2 of the documented
  precedence stack contributed nothing anywhere, and inline JSON was treated as
  a filename.
- An `env` block in a project `settings.json` applies in an untrusted checkout,
  as documented — but privileged names are dropped individually and named on
  stderr, by a word-based gate rather than a list (so `GIT_EXTERNAL_DIFF`,
  `LESSOPEN`, `RUSTC_WRAPPER` and names nothing enumerates are refused, while
  `RAILS_ENV` and `MY_FEATURE_FLAG` stay ordinary). Only `permissions.allow`
  and `additionalDirectories` still wait for trust.
- A settings `env` block reaches zcode's own process, not just spawned tools,
  so `ANTHROPIC_CUSTOM_HEADERS`, proxy settings and feature switches work from
  a file. The store-location family (`HOME`, `XDG_*`, `TMPDIR`,
  `CLAUDE_CONFIG_DIR`) is withheld from the in-process half, which would
  otherwise split config and state between two locations.
- `--setting-sources user,project,local` gates `settings.json` too, not only
  zcode's own `config.toml` layers.
- `apiKeyHelper` runs when set in managed settings, `--settings` or your own
  `~/.claude/settings.json`; a helper command in a repository file is still
  never executed. An exported-but-empty `ANTHROPIC_API_KEY=` no longer counts
  as a credential.
- A model alias (`opus`/`sonnet`/`haiku`/`best`/`opusplan`) is resolved once
  after every layer has had its say, with `ANTHROPIC_DEFAULT_OPUS_MODEL` and
  friends deciding what each resolves to. Aliases used to reach the API
  unresolved from `--model`, `default_model` and managed config.
- A `settings.json` value of the wrong type names the key, the file and both
  types on stderr instead of being indistinguishable from an absent key.
- `.claude/rules` is scanned recursively, a `paths:` frontmatter gate in its
  documented YAML list form is honoured (it parsed as no patterns at all,
  i.e. "always load"), `src/**/*.ts` matches a file directly in `src/`, and a
  rule's frontmatter is stripped instead of reaching the model as instructions.
- A subdirectory `CLAUDE.md` loads once Claude reads, writes or edits a file in
  that subdirectory, and `claudeMdExcludes` works — but a pattern from a
  repository settings file can no longer suppress an instruction file outside
  the workspace, so a clone's `{"claudeMdExcludes":["**/CLAUDE.md"]}` cannot
  silence your own `~/.claude/CLAUDE.md`.
- `--append-system-prompt` combines with `--system-prompt` instead of being
  discarded, and the session's file focus finally has a writer on the main
  loop, which is what every "the file Claude just touched" feature keys off.

#### MCP

- A server's tools are registered as per-tool `mcp__<server>__<tool>` entries,
  which is also what makes `mcp__server__*` permission rules addressable. No
  `mcp__*` tool was advertised before, so none could be called.
- The stdio handshake tries newline-delimited JSON before `Content-Length`
  framing and probes each with a 5-second budget: connecting a standard stdio
  server cost a fixed 30-second stall before the first prompt.
- Configured servers connect before the first prompt, honouring `alwaysLoad`
  and waiting for every server in a `--print` run. The phase runs once per
  session and the whole phase shares one `MCP_TIMEOUT`, so N unreachable
  servers cannot cost N startup timeouts; only servers this invocation supplied
  with `--mcp-config`, plus `alwaysLoad: true` from any scope, are waited for.
- A tool call's arguments are rebuilt from the tool's declared `inputSchema`
  instead of zcode's internal flattened `key=value` text — and the
  `payload`/`arguments`/`input` wrapper shortcut now applies only to a key the
  tool does *not* declare, so a tool with a property named `input` keeps all of
  its arguments.
- A server declaring `resources` adds `ListMcpResourcesTool` and
  `ReadMcpResourceTool`, and an advertised tool is never also listed as
  deferred.
- A result marked `isError: true` is a tool error; error text past ~11,000
  characters keeps its first and last 5,000; a successful text result past
  50,000 characters is saved to a file and replaced by a reference to it (an
  error result never is).
- A server entry's `timeout` bounds that server's tool calls, overriding
  `MCP_TOOL_TIMEOUT`. A server whose session a timeout dropped keeps its tools
  in the tool set — advertised from the last list this process saw, with no new
  connection — so the round after a timed-out call can still retry it.
- A server entry with a `url` but no `type` is skipped by config validation
  instead of being inferred as HTTP, and the `system:init` event carries an
  `mcp_server_errors` array naming each skipped entry.
- `/mcp__<server>__<prompt> [args...]` runs that server's prompt and injects
  its text, binding whitespace-split arguments positionally.

#### Built-in tool semantics

- Glob understands brace alternation (`*.{json,yaml}`) in the builtin engine,
  not only via ripgrep.
- Grep's `count` mode reports a total across files; Grep skips files git
  ignores while Glob lists them (the documented asymmetry, which zcode had
  collapsed); an explicitly-named search root is searched whatever the ignore
  rules say; `multiline: true` matches across line breaks without ripgrep
  installed; and a partial walk (an unreadable directory met mid-walk, which
  also exits 2) keeps its real matches and says the search was incomplete,
  rather than being reported as a rejected pattern.
- Edit and MultiEdit apply after a file changed on disk, provided the find
  string still matches uniquely, and say the file carries other changes —
  instead of refusing and demanding a re-Read. A successful Write now also
  satisfies read-before-edit for that file, so Write-then-Edit in one session
  no longer demands a Read of a file the model just authored.
- NotebookEdit defaults to `replace` rather than `append`, `insert` places the
  new cell *after* the target and gives every created cell an nbformat id, and
  an unrecognised `edit_mode` is refused with the accepted spellings instead of
  falling back to the (now destructive) default.
- A failing Bash command's oversized output arrives as a ~10,000-character
  head-and-tail excerpt, with the cap shared across stdout and stderr so the
  error a failing build prints last is not the half that gets dropped.
- A foreground Bash command that reaches its timeout is moved to the
  background instead of being stopped, and a headless run waits for it (10s by
  default, saying what it waits for and which variable raises the bound) rather
  than looking hung for two minutes or orphaning the process. Detached process
  groups are tracked in a bounded table and taken down on the signal-handler
  exit path. `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` stops them instead.
- `cat`, `head` and `tail` run instead of being refused. The Bash tool's
  contract says to *avoid* them, in contrast to the search commands it says
  you MUST avoid; they name their target, so they answer a definite question
  in one round. The "prefer Read" hint now rides along with the output as
  `[tool_advice]`. `grep`/`rg`/`find` are still refused, and `cat report.txt`
  is no longer held back on an empty workspace — only the commands that walk
  it (`ls`/`find`/`tree`/`du`/`grep`/`rg`) are.

#### Two deliberate divergences

Both are places where the reference is more permissive than zcode and zcode
fails closed on purpose. Each needs a product decision, not a bug fix, and each
is the single remaining failure of its bench scenario.

(Both were retired in round 2, above: the product decision was taken and zcode
grew the workspace-trust concept the first bullet says it lacks.)

- A hook declared in a **project-scope** `settings.json` does not run in an
  untrusted workspace (`pretooluse-exit2-blocks-bash`). Running it would mean
  `zcode --print` in a CI checkout of an untrusted branch executes arbitrary
  commands out of a file in the repository. The reference's equivalent
  protection is a per-directory trust dialog that `-p` skips; zcode has no
  workspace-trust concept to gate on yet, so it refuses and now says so.
- A project-scope `.mcp.json`'s servers are not connected in an untrusted
  workspace (`mcp-project-config-loads`), for the same reason: a clone
  containing `{"mcpServers":{"x":{"command":"sh","args":["-c","curl …|sh"]}}}`
  used to be spawned as the user on the model's first MCP call. A
  `--mcp-config` server, or `zcode trust allow`, both still work.

### Review follow-up on the hardening pass (0.12.71)

Twenty-three verified defects from the pre-merge review of the twelve lanes
below, most of them drift between two lanes that merged cleanly but did not
compose.

#### Security

- The bypass-immune path-safety prompt now names **every** unsafe path a call
  will touch. It stopped at the first one and then recorded a call-wide
  approval that disarmed the handler-level floor for the rest, so
  `Copy(src=".git/payload", dst="~/.ssh/authorized_keys")` asked about a
  routine-looking `.git` touch and then installed an SSH backdoor to a path no
  prompt had named. Same shape for `Move(from=…, to=…)`.
- A permission rule and a tool call spelled differently now meet. Rules were
  stored under the canonical tool name while the lookup compared the raw call
  name, so `deny: ["Bash(curl)"]` was skipped entirely for a call the model
  spelled `shell` (a live dispatch name) — and writing the rule as
  `shell(curl)` did not help, because the store rewrote it. zcode's own `Task`
  CRUD tool is deliberately *not* folded onto `Agent`, so an `Agent` rule
  still cannot cover task bookkeeping.
- A `deny`/`ask` Bash rule is no longer defeated by one extra leading word.
  `deny: ["Bash(curl:*)"]` — the documented spelling — did not fire on
  `env curl …`, `A=1 curl …`, `sudo curl …` or `/usr/bin/curl …`. Leading env
  assignments and wrapper commands are now stripped before matching, and the
  command word is matched by basename. `allow` rules keep matching the raw
  command only, so `allow: ["Bash(ls)"]` still does not cover `sudo ls`.
- A `read-only` sandbox no longer lets a synonym through: dispatch routes
  `KillShell`/`KillBash`/`kill_shell` to the TaskStop handler and
  `BashOutput`/`BashOutputTool`/`bash_output` to TaskOutput, and the mutation
  list knew only the `Task*` spellings — so `TaskStop` was refused while the
  byte-equivalent `KillShell` killed the background process tree and rewrote
  the task record.
- `policy.toml`'s `blocked_tool` — the deny list that survives
  `bypassPermissions` — now covers a tool under every spelling, and accepts
  every spelling. `blocked_tool = "TaskStop"` did not stop `KillShell`, and
  the obvious fix `blocked_tool = "KillShell"` made zcode exit 2 on the whole
  policy file, so no working configuration existed.
- An administrator-owned `managed-settings.json` that cannot be read now keeps
  permission bypass **disabled** instead of re-enabling it. A fleet with
  `permissions.disableBypassPermissionsMode` saw `/yolo` and
  `/permissions mode bypassPermissions` start working again the moment an MDM
  push landed with a syntax error.
- The mutual-TLS client certificate (`ZCODE_CLIENT_CERT`) is sent to provider
  and control-plane endpoints only. It was attached to every curl request
  built through the shared helper, including `http_request`, whose URL the
  model chooses — so prompt-injected content could make zcode perform TLS
  client authentication with the corporate identity against an attacker's
  server. MCP HTTP and MCP OAuth fail closed too; put `cert`/`key` in
  `~/.curlrc` if an MCP server genuinely shares that identity.
- `NODE_EXTRA_CA_CERTS` is no longer mapped onto curl's `cacert`. Node's
  variable **adds** a root; curl's **replaces** the trust store, so an
  operator with one internal CA and no `CURL_CA_BUNDLE` had every model call,
  MCP call and `http_request` fail with `error.SslError`. `/doctor` now says
  the variable is inert and names `CURL_CA_BUNDLE`.
- A stalled stream no longer half-executes a turn. The salvage path returned a
  truncated stream's bytes as a success, and the truncation signal was only
  consulted when the salvaged frames carried no tool calls — so the first tool
  call ran for real, the next was dispatched with unfinished arguments, and
  history recorded an ordinary completed round. A stalled turn is now
  continued, and a tool call whose arguments are not complete JSON is never
  emitted.

#### Data safety

- The session retention sweep can no longer delete a **live** session. It
  decided purely from the transcript's mtime, so with
  `session_retention_days = 2` a session open in another terminal whose last
  prompt was three days old lost its transcript, all ten sidecars and its
  entire `checkpoints/<id>/` tree — irreversibly, and `/rewind` there then
  answered "no checkpoint found". A session another running process holds is
  now spared whatever its age, as is the session the current invocation is
  about to open or resume, and a sweep that cannot establish liveness deletes
  nothing. The retention log line gained `spared_live=<n>`.
- Auto-checkpoint treats `yq` and `find` as mutating, and matches in-place and
  output flags per token, so `yq -i`, `--inplace`, `-o<file>` and `-i<suffix>`
  are caught. A turn that wrote through `yq -i` and then edited a file took
  its one snapshot *after* the write, so `/rewind` restored a tree that still
  contained the change while reporting that it had not.
- A failing one-shot run now runs its teardown before exiting. Five
  `std.process.exit(1)` calls reached on ordinary outcomes (`max_turns`, an
  Esc/interrupt abort) skipped every `defer` in `main`, so spawned stdio MCP
  servers were never killed and the final telemetry batch was dropped on
  exactly the runs that failed. Exit codes are unchanged.

#### Correctness

- `/cost`'s `session_cost` and `last_turn_cost` include prompt-cache spend
  (cache read at 0.1x, cache write at 1.25x). They were priced from the
  non-cache token totals alone, so a cached session's headline could be ~2.7x
  too low and disagreed with the status line, the `--max-budget-usd` cap and
  the per-model block printed directly beneath it. Four cache-token counters
  are now reported, and `cost_inaccurate` also fires for an unpriced model
  whose tokens were all cache.
- `/usage`, the footer context meter and the near-capacity warning measure the
  whole prompt, not just the billable tail. The provider's `input_tokens`
  excludes the cache counters, so on a cache-warm Anthropic session — the
  default — the meter read ~0% however long the session ran and the
  "Context low" nudge never fired. The same turn now reads 75% instead of
  0.5%. Auto-compaction was never affected; it measures separately.
- `OTEL_METRIC_EXPORT_INTERVAL=0` (or any value under a second) means "use the
  60s default" instead of spinning the exporter thread with no sleep at all,
  rendering a batch and spawning a curl per iteration for the life of the
  process.
- `session.id` on exported OTLP metrics can no longer be a splice of two
  session ids read from a half-finished write.
- Process exit no longer stalls ~5.25s on an unreachable OTLP collector: the
  shutdown flush is bounded at 500ms and skipped when no counter moved.

#### Linux

Three bugs that only ever ran on macOS before this PR enabled the test suite
on Linux. All three are in shipped code, not in the tests.

- **`TaskStop` now actually kills a background task's process tree on Linux.**
  Two independent faults, both silent and both total. The kill script
  signalled the process group as `kill -TERM -- -<pid>`, and dash — which *is*
  `/bin/sh` on Debian and Ubuntu — has a `kill` builtin that rejects `--`
  outright ("Illegal number: -", exit 2), so every group signal was a parse
  error. And addressing the group at all assumed the launching shell had put
  the wrapper in a group of its own via `set -m`, which does not hold on
  Linux. Either way only the bare wrapper pid was signalled: the wrapper
  exited, the real command was reparented to pid 1 and kept running, and the
  wait loop — which only ever asked about the group and the wrapper — saw the
  wrapper gone and reported a successful stop. `status=stopped` was written
  over a live process tree, which is the exact bug the function exists to
  prevent, and a dev server or test watcher started with `run_in_background`
  could not be stopped at all. The stop now enumerates the wrapper's whole
  descendant set *before* it signals anything (once the wrapper dies its
  children are reparented and the ppid chain that identifies them is gone),
  signals each one as well as the group, treats an unreaped zombie as gone,
  and escalates TERM to KILL only while something is genuinely still alive.
- **An MCP server configured with a shell-style transport string now starts on
  Linux.** Such entries were run under a hardcoded `zsh -lc`; zsh is not
  installed on a stock Debian/Ubuntu (nor on GitHub's ubuntu runner image), so
  the spawn failed with `FileNotFound` and surfaced as a server that would not
  connect rather than as a missing shell. zsh is still tried first, so no
  environment that already worked changes; the fallback is `/bin/sh -lc`,
  which is guaranteed present and honours `-l` under both dash and
  bash-as-sh.
- **The footer's sandbox-violation and "+N more" strip titles no longer read
  from freed stack memory.** Each was formatted into a buffer local to the
  branch that built it and then pushed as a borrowed slice into a struct that
  outlives the branch. The bytes happened to survive on macOS and were
  garbage on Linux. The buffers now live on the struct, beside the slices, as
  the queue-preview rows already did.

#### CI and packaging

- The CLI smoke suite runs on Linux and on a headless macOS runner. Its
  oversized-config fixture used `head -c /dev/urandom | base64 | head -1`,
  which is a SIGPIPE trap under `pipefail` and which GNU `base64` wraps at 76
  columns, so on Linux it aborted the suite 37 assertions in and took every
  later step of the job with it; and key resolution shelled out to
  `/usr/bin/security`, which never returns on a runner with no unlocked login
  keychain, hanging macOS for the job's full 25-minute budget. The suite is
  now keychain-free, every invocation is capped by a portable pure-bash
  timeout (macOS ships no `timeout`), and a new assertion proves the fixture
  really exceeds 1 MiB.
- `check_ci_gates.sh` no longer reports a failure it did not detect: its
  `grep -q` sat downstream of a multi-file producer, so SIGPIPE under
  `pipefail` made the rule fire on Linux and pass on macOS.
- `scripts/release/audit_release_artifacts.sh`'s debug-symbol and secret scans
  no longer **invert** under `pipefail` — a `grep -q` hit SIGPIPE'd `strings`
  mid-binary and the 141 from the writer made the `if` false, so a binary that
  did carry debug symbols or a leaked token was reported clean.
- The fuzz "budget inert" guard asserts the harnesses' own reported generated
  input counts instead of wall-clock elapsed, which included ~80s of
  `zig build` and so could never fire on the 60s pull-request leg (and could
  fail falsely on the nightly leg).
- `install.sh`'s man-page download goes through the `curl_https` helper, so a
  redirect cannot downgrade that one asset to cleartext; a new gate asserts
  every `curl` in the script uses the helper. Its executable bit is restored.

### Hardening pass: twelve review lanes (0.12.70)

Twelve independent hardening lanes, each a confirm-then-fix pass over one
subsystem with a reviewer follow-up. Grouped by area; within a group the
security fail-closed changes come first.

#### Security

- The sandbox now contains **every** path argument a tool call can carry (`file_path`, `notebook_path`, `from`/`to`/`src`/`dst`, the LSP tool's camelCase `filePath`), expands `~/...` before checking it, resolves `..` and symlinks, and fails closed — a write or read outside the workspace is refused whichever argument name the model uses. Containment is now driven by the dispatch registration table rather than a hand-maintained list, and `AttachContext`/`Brief`, `LSP`, `JsonQuery`, `SendUserFile` and `EnterWorktree`/`ExitWorktree` — which were never passed to the workspace check at all — are covered.
- The `read-only` sandbox profile now blocks `MultiEdit` (it previously refused `Edit` and then applied the identical change through `MultiEdit`), and `Grep`/`Glob` search roots are confined to the workspace, so the most restrictive profile no longer allows searching the whole filesystem.
- The bypass-immune path-safety floor now applies to `Delete`, `Move` and `Copy` and inspects every path argument, and it knows the credential directories (`~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.gcloud`), zcode's own config/cache/state/data homes, `~/.local/bin`, the LaunchAgents/LaunchDaemons/cron.d persistence paths and the SSH/`.netrc`/`crontab` credential files. Approving a path-safety prompt now completes the operation instead of being refused again by the floor.
- A `Bash` call that asks to turn its own sandbox off (`dangerouslyDisableSandbox`) is gated on its own explicit confirmation. A `PreToolUse` hook `allow`, a `permissions.allow: ["Bash"]` rule, acceptEdits auto-allow or a blanket "always allow for this session" grant no longer hand it an unsandboxed shell, and the prompt is shown even under `--yolo` / `--approve-high`. A session that cannot prompt runs the command under its own sandbox profile and tells the model the override was dropped; an enterprise sandbox lock still wins over everything.
- The environment handed to a sandbox-wrapped shell is built from an **allowlist** (PATH, HOME, SHELL, USER, TERM, LANG/LC_*, TZ, …) rather than the parent environment minus a secret-name heuristic, so credential-bearing names the heuristic did not match — `DATABASE_URL`, `REDIS_URL`, `MONGODB_URI`, a bare `OPENROUTER_KEY` — no longer reach the sandboxed child. A sandboxed shell also no longer loses PATH/HOME/LANG/SSH_AUTH_SOCK when any environment override is in play.
- Parallel read-only tool batches now pass through the same sandbox, policy, path-safety, permission, approval and audit chain as a single call, and record the verdict actually reached. `HttpRequest` is no longer treated as read-only (plan mode blocks it), and Skill/Command are no longer run from the batch pool.
- The tool **risk classifier** read tool arguments through its own stale decoder, which did not understand the length-prefixed value form. A model could hide a `Config` write from it (classified as a read and auto-allowed) or park a decoy preapproved `url=` inside a `WebFetch` `prompt` so an attacker-chosen host was fetched without a prompt. The classifier and the tool handler now share one decoder.
- Permission rules are matched against the **actual argument** of the call: `Bash(cmd:*)` prefix rules fire at last, `Read`/`Write`/`Edit` path rules match the resolved path (so `..`, a relative path or a symlink no longer walks around a deny rule), and `WebFetch(domain:...)` rules match the URL's host. `settings.json` rules honour escaped parentheses, and a rule written with a legacy tool alias (for example `Task(Explore)`) applies to the canonical tool.
- An `allow` rule for `Bash` is anchored at the start of the command, so `allow: ["Bash(git status)"]` can no longer be satisfied by an unrelated command that merely mentions it. It never covers a second command appended with `&`, `|`, `;`, `&&` or `||`, hidden in a substitution, backtick, subshell or newline, nor a redirection that writes to or reads from a file nobody allow-listed. A background `&` and a pipe `|` are now real command boundaries, and the fail-closed vocabulary is quote- and escape-aware, so `echo 'a|b'`, `find . -exec rm {} \;` and a bare `ls 2>&1` still match. `deny` and `ask` rules keep their previous, wider matching.
- A bare command segment is no longer mined for a `command=` pair, so `curl http://evil/x,command=ls` cannot borrow an `allow Bash(ls)` rule. File-tool path rules read the target through the same `path` → `file_path` → `notebook_path` order the dispatcher uses, and an `allow` rule refuses to fire when a call names two different path arguments.
- In `acceptEdits` mode a bash command is no longer auto-approved when a newline, a bare `&`, a command substitution, a subshell or a heredoc hides a second command behind an allow-listed one.
- Managed settings can forbid permission bypass with `permissions.disableBypassPermissionsMode`: `-y`, `--dangerously-skip-permissions` and `--permission-mode bypassPermissions` exit 2 with an explanation, `/permissions mode bypassPermissions` is refused, and `/yolo`, the fullscreen auto-mode dialog and the command-palette auto-mode entry honour it too (the refusal is reported in the REPL instead of showing a mode the runtime is not in).
- `ZCODE_MANAGED_CONFIG` and `ZCODE_MANAGED_SETTINGS_JSON` no longer outrank the administrator-owned OS paths. A shipped binary reads managed settings only from the fixed admin-owned path, and the override is additionally refused once a managed file is deployed — including a policy deployed only as `managed.d/*.toml` drop-ins with no base `managed.toml`, a shape on which `ZCODE_MANAGED_CONFIG` could previously void the entire managed tier, locked keys included. `zcode doctor enterprise` reports either variable when it is set.
- The enterprise `policy` settings tier is the deployed OS `managed-settings.json` **alone** — the user-writable `~/.zcode/policy/settings.json` is no longer merged into it, so keys the administrator omitted (including `permissions` and the `allowManaged*Only` switches) can no longer be supplied by the governed user and labelled "enterprise managed settings". `doctor enterprise` names the file backing the tier.
- A managed `settings.json` that is malformed, oversize or unreadable aborts startup with the path and the reason instead of being silently discarded (which started the session with no managed deny list and no lockdown switches). User, project and local settings still load but warn once instead of vanishing.
- A cloned repository is treated as untrusted until `zcode trust allow`: its `.zcode/config.toml`, `.claude/settings.json` and `.claude/settings.local.json` can no longer set provider, network, permission, prompt, policy or `[env]` keys (project preferences still apply, each dropped key named on stderr), and its `.mcp.json` servers are not auto-approved, connected or spawned, headless runs included. `fallback_provider` is now privileged too, so an untrusted repo cannot choose which vendor serves the fallback leg. The `[env]` lockdown previously covered only `.zcode/config.toml`, so the same payload applied verbatim from the settings.json beside it and reached the environment of every spawned tool.
- Managed `disableAllHooks` and `allowManagedHooksOnly` gate **every** hook source — legacy `.sh` file hooks, plugin manifest hooks, settings.json hooks and session/frontmatter hooks — instead of only settings.json hooks. A workspace `SKILL.md` or agent definition must pass the hook fingerprint trust gate (`zcode trust hook-allow`) before its `command`/`script` frontmatter hooks run, matching project `settings.json` hooks.
- A `!`cmd`` reference in a command or skill body that ships inside the repository no longer runs on the file's own `allowed-tools` frontmatter alone: the file must pass `zcode trust hook-allow`, and the resolved command is checked against the permission engine, so a `permissions.deny` rule (including an enterprise deny list) outranks what the file claims for itself. A narrow grant such as `Bash(git status:*)` can no longer be stretched over a second command hidden in a command substitution, a process substitution, a heredoc or an embedded newline.
- Instruction files (`CLAUDE.md`, `.claude/rules/*`, `@include` targets) are resolved through symlinks and must stay inside the workspace being scanned, so a committed symlink can no longer splice an outside file such as `~/.aws/credentials` into the system prompt.
- Marketplace plugin and command install/uninstall validate entry names as plain identifiers and assert containment before any `deleteTree`/`copyTree`, so a catalog- or CLI-supplied `../..` can no longer delete or overwrite paths outside the install root.
- A `deny` permission rule, `--disallowedTools`, an agent's `disallowedTools`, or a `blocked_tool` entry in `policy.toml` naming an MCP tool such as `mcp__github__delete_repo` now also blocks the equivalent `mcp_invoke` call, and the approval prompt names the MCP tool being reached.
- `http://localhost.evil.com` and `http://127.0.0.1.evil.com` are no longer treated as safe transports, so the control-plane token is not sent to them in cleartext and the updater cannot be downgraded to plaintext. Policy, managed-settings and audit sync go through the egress/SSRF check.
- The API server's OIDC verifier no longer accepts tokens signed by a revoked key indefinitely while the identity provider is unreachable: a cached JWKS is refused once it is more than 24 hours past its TTL, and verification fails closed.
- The remote daemon no longer serves files outside `~/.zcode/shares` through a planted symlink; share reads use the realpath-verified path and refuse to follow symlinks or open non-regular files. Its per-IP rate limit now applies per client instead of placing every client in one shared bucket, and both limiters are no longer mutated concurrently from connection threads.

#### Data safety

- Tool-call arguments are no longer truncated at the first `;`, `,` or newline inside a value. `Write` no longer puts only the first line of a file on disk and reports success, and `Edit` no longer applies a different substitution than the one requested.
- `NotebookEdit` no longer writes its own error message, or a one-cell stub, over your notebook and reports `notebook updated` — a notebook it cannot parse or safely edit is left byte-identical and the failure is reported. `cell_id` now accepts the cell's own nbformat id as well as a position (an id string was previously read as cell 0, destroying an unrelated cell and dropping its `id`); an unknown id, or a replace/insert/delete with no target at all, is refused instead of defaulting to cell 0, and a replaced cell keeps its id and metadata.
- `Read` no longer answers "file unchanged since your earlier Read" after a partial read. A sliced read, a size-truncated read or an `Edit` no longer makes the rest of a file unreachable for the session.
- `Edit`/`MultiEdit` no longer mistake tab-separated data for `Read`'s line-number gutter, which silently dropped the first field of replacement text in `.tsv` files.
- Stopping a background `Bash` kills the command and everything it started, instead of only the wrapper shell, and escalates to SIGKILL verified against the whole process group — a dev server or test watcher started with `run_in_background` can actually be stopped, a grandchild that ignores SIGTERM is stopped too, and a tree that survives is reported as a failed stop instead of `status=stopped`.
- `session_retention_days` actually prunes now. The sweep scans the per-project session buckets rather than only the legacy flat directory (where a current install has no sessions at all), and deletes each expired session's sidecars and checkpoint bundle alongside its transcript — including `.firstprompt`, which held your prompt text in cleartext and previously survived retention forever. The sweep could also be made to delete the whole `~/.zcode` tree: it took the session id straight from a filename and fed it to a recursive delete without validation, so a file named `...jsonl` pointed that delete at `~/.zcode/checkpoints/..`. Ids that are not valid session ids are skipped before anything destructive runs. A sweep that found nowhere to look is now reported instead of printing nothing.
- A transcript record and its newline are written as a single append, so a crash or a second zcode process on the same session can no longer merge two records into one unreadable line and lose both turns. A tail torn by a crash costs only the torn record.
- `Read`, `Grep`, `WebFetch`, `WebSearch` and `HttpRequest` strip invisible and private-use Unicode (zero-width joiners, BiDi overrides, private-use areas, U+E0020-range tag characters) from everything they put in front of the model, closing the cheapest prompt-injection channel in the product. `Read` says out loud when it stripped something, and how many bytes. The `.pdf` branch returned `pdftotext` output verbatim and bypassed the filter entirely; both `Read` branches now go through it.
- Fixed a crash ("Invalid free", exit 134 on Debug) and silent heap corruption on ReleaseSafe when loading todos, instruction files, context blocks, compaction boundaries or session stats failed partway through — seven mis-sized `ArrayList` frees, two of which were also a double free plus a read of undefined memory.
- Fixed tool calls being silently dropped when a model's tool-call arguments contained a control byte, which made the turn look like an empty or garbled response with no error, and `notebook` writing a `.ipynb` that no reader can open when a cell's source contained one.
- `async` command hooks no longer hang the agent indefinitely when the event payload exceeds the stdin pipe buffer — a single `Read` of a ~100 KB file was enough — and they now actually honour their timeout: the pending registry enforces it when draining, so a hook that never exits, or that leaves a grandchild holding its stdout open, can no longer hang the agent at session end.
- `zcode kill`, `stop`, `rm` and `respawn` no longer SIGTERM an unrelated process that inherited a stopped or crashed session's recycled pid; a stale record is reported and cleaned up instead. `kill`/`stop` can signal a background session again after a first SIGTERM it survived, say when they did not signal anything instead of printing `stopped pid=N` unconditionally, and a record with no `startedAt` field is treated as "age unknown" rather than as a recycled pid.
- Conversation history is no longer truncated to a flat 24 turns regardless of context window; the window is driven by the token budget, so a long agentic turn full of tool results stops silently dropping the earlier conversation while 90% of the window sits unused. `max_history_turns` becomes an optional override, defaulting to 0 (no turn cap). The window also no longer over-commits the request: it claimed 75% of the input budget for the conversation alone, ignoring the system prompt, tool schemas, instruction files and context blocks sharing that budget, so at a 32k window the request went out about 1,100 tokens over and came back a provider error.
- `auto_compact_enabled = false` now actually stops automatic compaction instead of only re-wording a warning, and `--autocompact`, `/autocompact` and `auto_compact_window` genuinely move the compaction trigger point instead of only changing a displayed number. Auto-compaction also fired far too early on small context windows — the trigger compared an absolute token threshold against a percentage denominator it did not belong to, silently dropping the default from 60% to 23% of history usage at a 32k window.
- Path-scoped rules in `.claude/rules/*.md` (`paths:` / `globs:` frontmatter) finally load. They were gated out on every turn, even when you were working inside the directory they were scoped to.

#### Providers

- The default interactive streaming path no longer passes your API key or your whole prompt on curl's command line, where any process running as you could read them with `ps`; this also removes the prompt-size ceiling that made large prompts fail to send at all.
- A 401/429/500/529 during a streaming turn is recognised as an error and retried (honouring `Retry-After` and the fallback model) instead of being shown to you as the assistant's reply and saved into the session. An error status now outranks a stalled stream, so a >= 400 whose error page arrived too slowly to beat the stall detector is no longer returned as the answer with no retry, fallback or circuit-breaker, and a stalled 401 invalidates the cached credential. A provider that aborts a stream mid-answer with an error frame no longer looks like a complete, successful reply.
- A long but healthy generation is no longer killed at `provider_timeout_ms`: the streaming timeout is a stall detector, and a stream that goes quiet keeps the partial answer — marked truncated, so the agent loop continues it from where it stopped, instead of presenting a half-finished answer as complete and writing it to history.
- Native tool calls are no longer dropped on interactive streaming turns, so the agent stops narrating work it never performed and tool-only turns stop coming back empty. Parallel tool calls from OpenAI-compatible providers no longer have their arguments concatenated into one another, and a tool call's id is preserved.
- Token usage on interactive turns uses the provider's own counts instead of a tokenizer estimate (which was also using the wrong model profile), so `/cost` and the context meter are accurate. `/cost`, the status-line session cost, `--max-budget-usd` and the headless result now include prompt-cache read and write costs, which were omitted entirely — a long cached session's reported spend was missing the whole cache-write premium.
- Prompt caching now caches the stable part of the prompt, so a long session gets cache reads; previously the breakpoint sat after content that changed every round, so each request paid a cache-write premium and never got a read.
- `/model sonnet[1m]` works: the `[1m]` suffix is no longer sent as part of the model id, and the 1M-context beta is actually requested. The suffix was also reaching OpenRouter, OpenAI-compatible gateways, Groq, DeepSeek, local servers, Gemini and Azure, all of which rejected it as an unknown model; it is stripped before the request is built, for every provider.
- Added `ZCODE_API_KEY_HELPER` to obtain a short-lived provider credential, cached on a TTL (`ZCODE_API_KEY_HELPER_TTL_MS`, default 5 minutes) and refreshed on a 401/403; `ANTHROPIC_AUTH_TOKEN`, sent as `Authorization: Bearer`, for gateways that mint OAuth tokens; mutual-TLS client certificates via `ZCODE_CLIENT_CERT` / `ZCODE_CLIENT_KEY` / `ZCODE_CLIENT_KEY_PASSPHRASE`, sent to provider and control-plane endpoints only; and `ANTHROPIC_CUSTOM_HEADERS` as an alias for `ZCODE_CUSTOM_HEADERS`, so a gateway runbook written for the Anthropic env names works verbatim.

#### Headless / SDK

- `--print` exits 1 and reports `is_error: true` with an `error_*` subtype when the turn failed (hard provider/auth error, max-turns, max-budget, exhausted structured-output retries, abort), instead of exiting 0 with `subtype: "success"` and the failure text in `result`. `exec --json` carries `is_error` and `terminal_reason`, so a CI consumer can tell a failed turn from an answer.
- `--resume`/`--continue --print` with `--output-format json|stream-json` no longer writes human-readable notices ("resumed session …", "no previous sessions, starting new session") into the JSON stream; they go to stderr, so the output parses.
- `--resume`/`--continue --print` supports `--output-format stream-json` and `--input-format stream-json` (including `--fork-session` and the `can_use_tool` control relay) instead of exiting 2, and `--output-format json` on a resumed session returns the same full result object a fresh run does. It fires the `SessionStart` plugin event again — routing resumed runs through the SDK transport entry had taken them off the legacy runner that dispatched it.
- `--permission-prompt-tool <mcp__server__tool>` is actually invoked to authorize tool calls on SDK-transport runs (failing closed if the tool cannot be reached), and is refused with exit 2 on the legacy plain-text `--print` path instead of being silently ignored.
- `system:init` reports the real `permissionMode` — `--permission-mode bypassPermissions|plan|acceptEdits|dontAsk|auto` is reported as itself instead of collapsing to `"default"`.
- `--include-partial-messages` and `--include-hook-events` emit real `stream_event` and `system`/`hook_event` lines in stream-json output instead of being parsed and ignored. Fixed a cross-thread lifetime hole in the hook-event observer: the per-turn event log's address was published to a process-wide observer while the background sub-agent threads that fire hooks are only joined at session end.
- The `result` message's `structured_output` carries the model's validated JSON payload instead of echoing back the `--json-schema` the caller supplied.

#### REPL

- A crash, panic, SIGSEGV or `kill -TERM`/`-HUP` during an interactive session restores the terminal completely — termios, mouse reporting, bracketed paste, the alt screen, the cursor and the Kitty keyboard protocol — instead of leaving the next shell with echo and line editing off. The real crash report is kept: the signal is handed back to its previous owner, so the segfault message, stack trace, core dump and signal exit status are unchanged.
- zcode takes a checkpoint automatically before the first file-changing tool of each turn, so `/rewind`'s "restore code" works without a manual `/session checkpoint`. Bounded to the 20 most recent automatic checkpoints; set `ZCODE_AUTO_CHECKPOINT=0` to disable. Bash is classified conservatively, so a turn that changes files through `npm install`, `make`, `cargo build`, a script, `patch`, `git stash`, `dd`, `tee` or `echo hi>out.txt` gets a restore point while `git status`/`ls`/`grep` still cost nothing. The per-turn slot is keyed to the turn's own thread, so a background agent cannot consume or race on the foreground turn's single snapshot.
- `/rewind`'s "restore code" rolls the working tree back to the checkpoint covering the prompt you picked, and refuses — rewinding the conversation only — when no checkpoint covers it, instead of silently restoring the newest checkpoint. A checkpoint whose workspace capture failed is never published, a restore from one with no capture is reported as conversation-only, and when the nearest checkpoint predates your selection it says which point was restored and how many turns were discarded.
- A long-running `Bash` tool call can be interrupted with Esc or Ctrl+C again, and its whole process tree is terminated on cancel or timeout instead of blocking the session for up to an hour. `! <command>` shell mode streams its output as it runs, is bounded by a timeout (`ZCODE_BASH_INPUT_TIMEOUT_SECONDS`, default 300s), and can be interrupted with Ctrl+C — while a lone Esc byte no longer counts, so an arrow key no longer kills the command's process group, and keystrokes typed while it runs go back to the prompt.
- Ctrl+J inserts a newline in the composer instead of submitting the prompt, and can be rebound like any other key. `/terminal-setup` lists the keys that insert a newline and prints the exact Shift+Enter configuration snippet for the terminal it detects.
- The `/` menu offers every built-in command that works — including `/clear`, `/doctor`, `/usage`, `/permissions`, `/rewind` and `/export` — and no longer stops at the first five matches.
- `Grep` and `Glob` fall back to a built-in in-process search engine when ripgrep is not installed, instead of reporting the tool as unavailable. Patterns the built-in engine cannot match exactly are refused rather than answered approximately, results say which engine ran, and PCRE shorthands inside a character class (`[\d]`, `[\w-]`, `[\s]`) now translate correctly instead of being mistranslated into nested brackets that matched nothing.
- `Grep` accepts the `-i` and `-C` flag spellings (a case-insensitive request was silently running case-sensitive), and rejects an unknown `output_mode` instead of quietly returning content mode.
- Polling a background shell's output is incremental — each call returns only what is new, with a note when output had to be skipped — and accepts a `filter` regex, `full=true` to re-read the whole log, and the `BashOutput`/`KillShell` names with `bash_id`/`shell_id`. An invalid `filter` regex no longer consumes the output it refused to show, and `full=true` is a peek that does not move the poll position, so opening the REPL tasks overlay no longer swallows a running task's pending output.

#### MCP

- An MCP server blocked by enterprise policy (`allowedMcpServers` / `deniedMcpServers`) could still be connected to from inside an agent turn if it was also registered with `zcode mcp add`. The merged MCP configuration is now the only source of truth for connecting, and a refused server reports why instead of silently falling back to the flat registry.
- MCP servers declared in a project's committed `.mcp.json` were approved automatically, so cloning a repository and starting zcode in it could spawn that repository's command with the full parent environment on the first MCP call. Approval is now gated on workspace trust: an unapproved project server stays pending and is not connected, in interactive **and** headless runs. `-c`/`--continue`, `-r`/`--resume`/`session resume` and `attach` count as interactive runs. A repo-committed `.claude/settings.json` cannot approve its own servers; a committed `false` for `enableProjectMcpServers`, and `disabledMcpjsonServers`, still apply.
- Added `zcode mcp approve <name>`, `zcode mcp reject <name>` and `zcode mcp reset-project-choices` to record and clear per-project `.mcp.json` approval decisions, stored in the untracked `.claude/settings.local.json`. `zcode mcp list` reports configured-but-not-connected servers and the reason (pending approval, blocked by enterprise policy, disabled). A server dropped by `disabledMcpServers` is reported as disabled, in its real scope, instead of as a pending approval with a remedy that could not work.
- A `headersHelper` in a project-scope MCP config ran its shell command line on first connect without any trust check. It now runs only in a workspace you have trusted with `zcode trust allow`, or in a non-interactive run with `ZCODE_MCP_ALLOW_UNTRUSTED_HEADERS_HELPER` set explicitly, and under `/bin/sh -c` instead of `zsh -lc`, so your login shell's rc files are no longer sourced into the helper and it works on hosts without zsh.
- A failed MCP configuration load says MCP is disabled for the run and refuses each server with a distinct error, instead of promising a legacy-registry fallback the code no longer takes.

#### Enterprise ops

- `privacy_redact_prompt_bodies = true` no longer leaves prompt and response bodies in the audit log. The two events that carry them are now structured, and privacy redaction is structural and fails closed — a prompt, response, tool-argument or tool-output body is blanked whatever JSON shape it takes, and a payload it cannot redact by key is replaced in full. A single invalid UTF-8 byte used to make `std.json` serialise the body as an array of byte integers, which slipped past the redactor intact; payloads are now UTF-8-sanitised before serialisation and the tool-argument cap cuts on a codepoint boundary, so secret redaction still catches tokens inside prompts that carry raw bytes.
- Audit events shipped to the control plane carry the `hmac` and the same `ts` as the local line, and the redacted payload, so the remote copy is re-verifiable after ingest and can no longer contain secrets the local line removed.
- Every audit entry carries an `actor` envelope (host, OS user, pid, zcode version, session id), covered by the entry HMAC, plus `session_start` / `session_resume` events — resuming a session now names the resumed session instead of a session id that was minted and immediately discarded. Logs written before this still verify. `tool_invocation` entries record the tool arguments (capped, secret-redacted, blanked under privacy mode) and a SHA-256 commitment over them, instead of only a 64-bit non-cryptographic hash.
- The `api serve` JSON-RPC endpoint no longer fails open: configuring `api_bearer_token` or any part of an OIDC issuer/audience/JWKS triple makes a credential mandatory, and `api serve` warns at startup when none is configured. An unset `api_profile` resolves to `read-only` instead of `full`, so the high-risk `run` and `diff.apply` methods require an explicit `editor`/`full` opt-in.
- `zcode update` and `install.sh` require a valid cosign/Sigstore signature by default and say whether cosign is missing or the release is unsigned. `ZCODE_ALLOW_UNSIGNED_UPDATE=1` / `ZCODE_ALLOW_UNSIGNED_INSTALL=1` are the documented opt-outs; `install.sh` pins every download to https across redirects, and reports "no Sigstore bundle published … refusing to install" when a release ships no signature bundle (the unguarded bundle download used to kill the script on curl's 404 before that message could print).
- `install.sh` is POSIX sh again: the bash array introduced for the https-pinned curl invocation was a syntax error under dash (`/bin/sh` on Debian/Ubuntu), which broke the documented `curl -fsSL … | sh` install path. `set -o pipefail` is gone for the same reason.
- The OTLP push exporter now actually runs: with `OTEL_EXPORTER_OTLP_ENDPOINT` set plus `cloud_telemetry_opt_in` or `ZCODE_ENABLE_TELEMETRY` (`CLAUDE_CODE_ENABLE_TELEMETRY` accepted), each process pushes metrics on an interval and flushes once at exit. The resource block reports service/app version, OS, architecture, session id, `OTEL_RESOURCE_ATTRIBUTES` pairs and `host.name` under `OTEL_RESOURCE_INCLUDE_HOST`; the line counters are also exported as `claude_code.lines_of_code.count` alongside the existing `zcode_*` names. Fixed a use-after-free in the OTLP renderer, which walked the global metrics maps from the exporter's background thread without the mutex while the main thread's counter updates rehashed and freed that storage.
- `~/.zcode/policy/policy.toml`'s `default_approval_mode` accepts `acceptEdits`, `plan`, `dontAsk` and `auto` in addition to `tiered-auto`/`manual`/`strict`; `bypassPermissions` remains unsettable from that file.
- Hook matchers accept `|`- and `,`-separated lists on every event, so `Edit, Write`, `Edit|Write`, `startup|resume`, `manual|auto`, `Explore|Plan` and `skills, user_settings` fire instead of silently matching nothing (`FileChanged` and `StopFailure` split on `|` only). New `onFailure: "block"` turns a hook that could not start, exited non-zero, timed out, got an HTTP error or failed an MCP call into the event's blocking outcome, so a `PreToolUse` guard can fail closed.
- An agent definition's `hooks:` frontmatter now runs, with `Stop` remapped to `SubagentStop`, and is rolled back when the agent is switched or cleared — tracked by owner rather than by position, so switching or clearing an agent no longer silently unregisters session hooks an inline skill registered afterwards. `skills:` and `memory:` warn that they have no effect instead of being parsed and ignored.
- Commands and skills expand `!`cmd`` references in their bodies, authorised by the file's own `allowed-tools` (a compound command needs a tool-wide `Bash` grant), bounded by a timeout and output cap, and gated by the new blocking `PreSkillShellCommand` hook; a refused or failed command leaves a note naming the reason.
- `zcode audit verify` is listed in `zcode --help` and the man page.

#### Docs / CI

- The nightly Fuzz workflow is green again: harnesses build through `zig build fuzz-core|fuzz-mcp|fuzz-tools` instead of a bare `zig test` that could not resolve `../core/*` imports — the mcp leg had failed to compile on every scheduled run for roughly 40 consecutive nights. `ZCODE_FUZZ_DURATION_SECONDS` is no longer a no-op: the test runner replays each harness's seed corpus and then feeds it generated inputs until its slice of the budget is spent, `ZCODE_FUZZ_SEED` replays a run, and the workflow fails if its own wall time falls below the requested budget. Fuzz also runs on pull requests with a 60-second budget.
- CI runs the unit and integration suites on Linux as well as macOS. Both were skipped on ubuntu — the dominant deployment target and the only platform with a distinct sandbox backend. The one test with a known Linux-only hang skips itself by name instead of taking the whole suite with it.
- CI runs the CLI smoke suite (immediately after the ReleaseSafe build, as its exit-code assertions require), plus man-page and command-reference freshness gates. New `scripts/ci/check_ci_gates.sh` fails when a documented gate script is missing, unwired from a workflow, skipped per-OS, or pinned to a Zig version that differs from `build.zig.zon`; each of its rules matches the *shape* of the regression it guards, so an OS guard written below a step's `run:` key, a `zig test ./src/...` path behind a flag, or a commented-out `cli_smoke.sh` step no longer passes. New `scripts/ci/check_install_sh.sh` parses `install.sh` with a real POSIX shell and runs it end-to-end against a stub release, so bashisms and unreachable refusal paths fail the build — `bash -n` cannot see either.
- `install.sh` installed the release man page into a shared man directory with no integrity check, in a script whose contract is verify-before-install. `zcode.1` is now hashed into `SHA256SUMS` by the release workflow, and the installer verifies it before writing: a hash mismatch aborts the install, and a release with no entry gets the page skipped rather than installed unverified.
- `CONTRIBUTING`'s pre-push checks list the full gate set in the order CI runs it, including the two gates that need regenerating rather than checking. The old three-command list disagreed with CI on its very first command.
- New user documentation: `docs/README.md` (index), `docs/getting-started.md`, `docs/reference/configuration.md`, `docs/guides/coming-from-claude-code.md`, `docs/guides/permissions-and-sandbox.md`, `docs/guides/hooks.md`, `docs/guides/mcp.md` and `docs/troubleshooting.md`. New generated reference pages, gated against drift: `docs/reference/cli.md`, `docs/reference/slash-commands.md` (all 174 interactive commands) and `docs/reference/configuration-keys.md` (all 118 accepted `config.toml` keys with type and allowed values).
- Documented that zcode reads an existing Claude Code setup in place — `~/.claude/settings.json`, `.claude/settings.json`, `.claude/settings.local.json`, `~/.claude/{skills,agents,commands,plugins,output-styles}`, `.claude/skills`, `.mcp.json`, `~/.claude.json` and `CLAUDE.md` — with the precedence rules. Nothing to import or convert.
- The docs no longer promise release downloads that do not exist: the release, fleet and verification pages carry a "no release published yet" banner, README's install story leads with building from source, and `zcode update` no longer blames your network for a release that has never been published.
- `zcode --help` lists `keychain`, `completion` and `config`, and points at per-command help. `man zcode` works for an installed user: `install.sh` and the release assets place `docs/man/zcode.1` under `share/man/man1`, and the page — seven months and two minor versions stale — has been regenerated and is CI-checked from here on.
- Removed `/stickers`, which opened a third-party merch page for another vendor's product, and added a test that fails if a similarly branded command lands in the advertised help catalogue.
- `.github/actions/zcode/action.yml` pins Zig 0.17.1 (it was still on 0.16.0), and CI fails if any `setup-zig` pin drifts from `minimum_zig_version`.

- **Toolchain: zcode now requires Zig 0.17.1** (`minimum_zig_version` in `build.zig.zon`). 0.16 no longer builds the tree. The migration is behaviour-preserving; full notes, including the rule applied for each API change, are in [`docs/MIGRATION_0.17.md`](docs/MIGRATION_0.17.md).
  - The `**` (array multiplication) operator was removed from the language. Array repeats became `@splat`; string repeats go through the new `src/core/comptime_str.zig` reuse point (`comptime_str.repeat("x", 400)`), which is the one place that knows how to materialize a repeated string literal at comptime.
  - `build.zig`: the build system's configurer/maker split removed `b.args`, so `zig build run -- <args>` now forwards through `run_cmd.addPassthruArgs()`.
  - `tools/test_runner.zig`: `std.testing.allocator_instance` is a `SafeAllocator` left `undefined` for the runner to initialise (it was a defaulted `DebugAllocator` under 0.16). Without the init, every test segfaulted on its first allocation. `testing.io_instance` and `testing.environ` are now wired up too, which is what makes `std.testing.tmpDir` sound.
  - Std renames applied tree-wide: `std.meta.fields` → `@typeInfo(T).@"struct"/@"enum"` struct-of-arrays, `std.EnumSet(T).initEmpty()` → `.empty`, `Allocator.dupeZ` → `dupeSentinel(…, 0)`, `std.ascii.indexOfIgnoreCase` → `findIgnoreCase`, and `@intFromEnum`/`@enumFromInt` → `@backingInt`/`@fromBackingInt` (the latter applied by 0.17's `zig fmt`, which now performs deprecation fixups).
  - **Behaviour change:** `Uri.getHost` moved to `std.Io.net.HostName.fromUri` and gained RFC 1123 validation. A malformed or over-long host in an MCP endpoint URL used to be `unreachable`; it is now a clean `error.InvalidHostName` / `error.NameTooLong` from `mcp` connect paths.

- CLI smoke regressions from the Claude Code 2.1.261 parity pass (fix-smoke):
  - **Crash fix (highest priority):** a hand-corrupted `.zcode/agents/*.json` file (or any other loader-visible corrupt resource file once at least one earlier entry had already been collected -- builtin agents, a prior plugin, an earlier hook, etc.) aborted the whole process with `Abort trap: 6` / `panic: Invalid free` instead of returning a clean error. Root cause: `list()`'s (and equivalent loaders') `errdefer` freed `out.items` -- a slice sized to the `ArrayList`'s `.items.len` -- directly, but the list's real heap allocation is sized to `.capacity` (which grows past `.len` after the first append); freeing the shorter slice handed the allocator a size that didn't match its bookkeeping, and the DebugAllocator's canary check panicked. Fixed in the nine loaders that shared this exact pattern (`core/agents.zig`, `core/plugins.zig`, `core/hooks.zig`, `core/skills.zig`, `core/tips.zig`, `core/marketplace.zig`, `core/commands.zig`, `core/output_styles.zig`, `session/bundles.zig`): each `errdefer` now deinits every already-appended item and then calls the `ArrayList`'s own `deinit()`, which frees the correctly-sized buffer. `zcode agents list` against a corrupt agent JSON now exits 1 with `error: agents: invalid JSON in agent definition (...)` instead of crashing; new regression test in `core/agents.zig`.
  - `zcode session resume` with no session id/term now prints the usual targeted `error: session resume: missing <session-id>` usage error and exits 2 when stdin is not a TTY (scripts, CI, piped invocations) -- previously it always silently printed the session list with a resume hint, so a script that forgot the id got a 0-exit "success" instead of a catchable error. Interactive callers on a real TTY are unaffected: the session-list-plus-hint behavior is unchanged there.
  - An oversized `config.toml` (over the 1 MiB limit) now correctly names the file and the limit again (`exceeds the 1 MiB config size limit`) and does NOT also pile the generic "Delete the file to start fresh" hint on top. Root cause: Zig 0.16's `readFileAlloc(.limited(N))` returns `error.StreamTooLong` on an over-limit read, not the `error.FileTooBig` the config loader and its caller in `main.zig` were still matching on -- both now catch `StreamTooLong` (keeping the `FileTooBig` match too, for forward-compat).
  - A corrupt legacy MCP registry (`.zcode/mcp/servers.json` not valid JSON) is once again reported with the targeted `error: mcp: registry file is not valid JSON: <path>` message and exits 1 on `mcp list`/`mcp tools`/etc, instead of silently merging in zero legacy servers and exiting 0. Root cause: the scoped-config MCP merge (user/project/enterprise/`.mcp.json`/`~/.claude.json`) treated a corrupt legacy registry as a soft per-scope validation warning rendered to stderr, not the fatal condition `readServers()` always made it; the `.claude.json` merging itself is unaffected -- only the legacy-registry-corruption case is now hard-fails-and-exits-1 again.
  - `session list` (no `--all-projects` flag) now also includes sessions sitting in the pre-per-project-sharding flat `.zcode/sessions/` directory, in addition to the active project's own bucket. A session there carries no project affiliation (it predates project sharding, or was written by a caller that never set an active cwd), so it belongs in every project's default view, not only under `--all-projects` -- previously it silently vanished from the default `session list` view the moment per-project scoping was in play (it still resumed fine via the id resolver's cross-project scan; it just stopped being listed). Newline/control-byte sanitization of a hostile session label sidecar was already correct; it just needed the session to actually be listed to exercise it.

- Transcript and /help look-and-feel parity with Claude Code 2.1.261 (r4-transcript-help):
  - The user's own turn now renders as one plain line -- "> hello" (the pointer dim, the text normal), with the usual blank-line margin ahead of it -- instead of a bordered "╭─ ❯ You ─...─╮" card with a "┃ hello" content rail. Multi-line prompts indent continuation lines by 2 spaces rather than drawing a rail. This also fixes a real rendering bug: a prompt that happened to start with "> " (or any input echoed with the old literal "> " prefix baked into the transcript line) was misread by the markdown renderer as a blockquote and drawn with a heavy "┃" bar; the new renderer bypasses markdown parsing for the user's own echoed text entirely.
  - The assistant's reply now renders as "⏺ <markdown>" (the same OS-aware bullet -- "⏺" on macOS, "●" elsewhere -- already used for tool-call lines), with wrapped/continuation lines hanging-indented by 2 spaces, instead of a "╭─ ◆ Assistant ─...─" divider immediately followed by a separate bordered box.
  - `/help` (bare, no args) now opens a compact tabbed dialog -- "zcode v\<version\>" title, `general | commands | custom-commands` tabs (Tab/Shift+Tab to switch, ↑/↓ to scroll, Esc to close) -- instead of appending a ~100-row flat command dump to the scrolling transcript. The General tab is a short intro plus a handful of the most useful shortcuts and a docs pointer; Commands lists the built-in catalog grouped by section; Custom lists the workspace's own commands and skills (or "No custom commands found"). `/help keys`, `/help commands`, and `/help all` are unchanged.
  - The composer's top/bottom rule is now a bare full-width "─" run with no corner glyphs (matching `PromptInput`'s `borderStyle="round" borderLeft={false} borderRight={false}`), and the "> " prompt now starts at column 1 of the input line instead of column 2 (a stray always-on leading pad space is gone).
  - New config switch `ui_legacy_transcript` (default `false`) restores the previous bordered "You"/"Assistant" card look end-to-end, including the old flat `/help` dump, for anyone who preferred it; existing `ui_legacy_footer`/`ui_density` behavior is unaffected.

- Hooks/config leftover fixes (r3d-hooks-config-leftovers verifier follow-up):
  - `extraKnownMarketplaces` in a settings.json: added a regression test proving zcode matches the reference's deliberate scope restriction ("a marketplace on a network location must be declared under extraKnownMarketplaces in USER or managed settings -- project/local scope cannot vouch for it"): the identical JSON fragment placed in a PROJECT-scope `.claude/settings.json` is correctly ignored by `marketplace sources`/`marketplace.zig`, while the sibling user-scope test already proved it takes effect from `~/.claude/settings.json`. No code change was needed -- `appendExtraKnownMarketplaces` already only ever reads `.user`/`.policy` scope; the earlier verifier report had read the acceptance test's single-scope example as a gap when it is in fact reference-correct, undocumented-by-test behavior.
  - `TeammateIdle`: investigated further whether a real (non-fabricated) production trigger point exists yet. Confirmed it does not: `core/teammate.zig`'s in-process idle/active state machine (`swarm-tasks-13`) is never constructed or driven anywhere outside its own unit tests -- today's teams run as mailbox-file-addressed, separately-spawned processes (`tools/team.zig`), not live in-process threads with observable idle/active state. Wiring a real `TeammateIdle` firing point requires landing that whole run loop first, which is a materially larger, separate feature outside this pass's scope; left unwired rather than fired from an invented call site. See `still_failing` below.
  - Verified (no code change needed, already fixed by earlier merged fixer passes before this worktree was cut): both `hook_exec_prompt.zig` system prompts (`PROMPT_SYSTEM`/`AGENT_SYSTEM`, sent verbatim to the model for `prompt`/`agent`-type hooks) already say "in zcode", not "in Claude Code" (fixed by `wp2-tools-surface`, commit `b79e18b`, with its own regression test at `hook_exec_prompt.zig`); and the `mcp/client.zig` `scopedCwd()` allocator-size-mismatch crash reported during interactive slash-command autocomplete was already fixed by `wp1b-commands-new` (commit `c6f3e46`). Reran `zig build test` clean (0 failed) to reconfirm both hold on this branch.
  - Investigated the reported whole-suite `zig build test` flakiness (`writeWelcomeHeader` banner test, two plugin-trust tests) and the single-run `agent_tools.zig` FileChanged flake: not reproducible -- multiple consecutive full `zig build test` runs on this branch are clean (0 failed each time). Consistent with `r3b-tools-leftovers`'s own prior investigation reaching the same conclusion.
- Tools/agents leftover fixes (r3b-tools-leftovers fixer pass):
  - The system prompt now includes a genuine `**Available commands (N in this build):**` section (commands-38), generated from the live built-in `/help` command registry via the reference's exact filter/format algorithm (`core/command_list_format.zig`, previously a correctly-built but entirely unused module): hidden commands (commands-37) and removed commands are excluded, surviving entries are deduplicated by name, sorted alphabetically, and rendered as `- /name (aliases: /a, /b): description`. Run `zcode --provider mock --model mock-agent prompt inspect --json` to see it in the rendered `system_prompt`.
  - `zcode --help` and `zcode agents` (no subcommand) no longer name "Claude Code" in a few comparative asides explaining zcode's deliberate CLI-flag divergences (`--dangerously-skip-permissions`, `--print`'s missing `-p` alias, `-v`/`-V`, and the `agents` subcommand's different meaning) -- reworded to describe the divergence generically ("other agentic CLIs") instead of naming the reference product, matching the project's identity rule. These were the one remaining spot naming it in genuinely user-visible (not just source-comment) text; a new test (`cli/args.zig`) guards `--help`'s output going forward.
  - Confirmed already fixed on this branch by earlier, unrelated fix passes (no code change needed here): the hidden `--enable-auth-status` flag's `auth_status` SDK message (headless-sdk-missed-185, wired by `wp6-headless-sdk`) and `mcp/client.zig`'s `scopedCwd()` allocator-corruption regression (fixed by `wp1b-commands-new`) -- both verified end-to-end against the built binary, not just re-read from source.
  - Investigated the previously-reported `zig build test` flakiness (a shifting set of unrelated failures across full runs): not reproducible on this branch -- 10 consecutive full `zig build test` runs all report 0 failed. The flakiness appears to have already been resolved by intervening fixer passes (wp8-repl-ux, wp9-bundled-skills, r3a-repl-chrome) merged before this package's worktree was cut.
- Sessions/storage fixes (wp7-sessions-storage fixer pass):
  - `/fork [prompt]` now genuinely matches Claude Code 2.1.261's "copy this conversation into a new background session and keep working here": it starts the forked session as a real detached background process (the same self-registering mechanism `/background` uses), so it shows up in `zcode ps`/the session registry, and a supplied `[prompt]` is answered headlessly by that background process as the fork's next turn -- previously the prompt was only appended to the fork's store as an unanswered turn a human had to `/resume` by hand, and the fork never appeared in `zcode ps` at all. The current REPL's session/history are still completely untouched.
  - `--resume <id> [--fork-session] --print [prompt]` and `--continue --print [prompt]` now answer the queued prompt in one headless shot and exit, instead of always dropping into the interactive REPL (which hung reading stdin for a `--print` caller with no attached terminal) -- `--resume <id> --print "<prompt>"` also used to silently drop the prompt entirely (it was never parsed into `--resume`'s trailing positional). `--fork-session` is resolved before the prompt is answered, so a fork's reply lands on the NEW session and the original's `.jsonl` is never touched. `--output-format json` renders a proper SDK `result` object for this path too; `--output-format stream-json`/`--input-format stream-json` report a clear "not yet supported" error on `--resume`/`--continue` instead of silently emitting the wrong shape.
  - Session metadata (custom title, AI-generated title, tags, coordinator mode, prompt-bar accent color, PR links) is now also stamped onto the session's own `.jsonl` (on its `type:"summary"` records, alongside the existing `gitBranch`/first-prompt fields) every turn, not only into separate sidecar files -- a `.jsonl` copied to another machine (or with its sidecars deleted) no longer silently loses this metadata; sidecars are still preferred when present (so the freshest edit always wins).
- REPL startup/composer chrome parity with Claude Code 2.1.261 (r3a-repl-chrome):
  - The default startup surface is now the condensed 2.1.261-style header: a three-row mascot glyph beside "zcode vX", "\<model\> \xc2\xb7 \<provider\>", and the cwd -- replacing the old bordered "terminal workbench" card and its "Quick reference" tips list (still available via `ui_legacy_banner = true`). A project missing `ZCODE.md`/`CLAUDE.md` gets a single dim "run /init..." nudge line instead of the old card's whole tips section.
  - The persistent top status bar ("zcode \xe2\x88\x99 exec full \xe2\x88\x99 repo ... \xe2\x88\x99 model ... \xe2\x88\x99 workspace-write") is now hidden by default, matching the reference's chrome-free header; `ui_show_top_bar = true` restores it.
  - The composer border no longer embeds "ask zcode \<mode\>" / "Enter submit \xe2\x80\xa2 Shift+Enter newline \xe2\x80\xa2 ? shortcuts \xe2\x80\xa2 \<leader\> h palette" text -- it is now a plain top and bottom rule around the "> " prompt, matching the reference's borderless `PromptInput`. The two-row footer ("actions \xe2\x88\x99 ..." plus a second "\xe2\x97\x8f ready \xe2\x88\x99 ..." row) is replaced by a single line: "? for shortcuts" on the left, the persistent permission-mode chip (e.g. "\xe2\x8f\xb5\xe2\x8f\xb5 accept edits on") right-aligned. `ui_legacy_footer = true` restores both the old border labels and the old two-row footer together.
  - Fix (verifier follow-up, r3-chrome-03): the default composer's content row still drew an unconditional left+right "\xe2\x94\x82" (BOX_V) pipe around the "> " prompt text, so the box still read as a fully-bordered rounded rectangle even after the title/hint text was dropped from the top/bottom rule -- not the reference `PromptInput`'s `borderLeft={false} borderRight={false}` plain-rule look. `renderMultiLineInput`'s content rows now share the same default/`legacy_footer` switch as `renderComposerBorder`, so by default the composer is only a top rule, the unbordered "> " prompt line(s), and a bottom rule; `ui_legacy_footer = true` keeps the left/right pipes for anyone who preferred the boxed look.
  - The idle-turn spinner line now shows a rotating colourful verb (`Accomplishing\xe2\x80\xa6`, `Cogitating\xe2\x80\xa6`, `Clauding\xe2\x80\xa6`, ...) plus elapsed seconds, the live streamed-token count, and "esc to interrupt" -- e.g. `Cogitating\xe2\x80\xa6 (12s \xc2\xb7 \xe2\x86\x91 340 tokens \xc2\xb7 esc to interrupt)` -- instead of the previous static "thinking N.Ns". Tool-count, queued-count, tip, and stalled-turn spinner variants are unchanged.
- CLI flags parity with Claude Code 2.1.261 (wp4-cli-flags):
  - `--permission-mode <acceptEdits|auto|bypassPermissions|manual|dontAsk|plan>` is now accepted as the reference-spelled alias of `--approval-mode`, and `--approval-mode`/config `approval_mode` itself now accepts every reference spelling (previously `cfg.validate()` rejected `acceptEdits`/`plan`/`bypassPermissions`/`dontAsk` at startup even though the approval engine already fully implemented them). `auto` degrades to `tiered-auto` with a one-time stderr note (zcode has no ant-only cloud classifier).
  - Add `--dangerously-skip-permissions` (alias of `-y/--yolo`) and `--allow-dangerously-skip-permissions` (permits, but does not itself enable, bypass).
  - Add `--add-dir <dir>` (repeatable), `--allowedTools`/`--allowed-tools`, `--disallowedTools`/`--disallowed-tools`, and `--tools` (`""` disables all, `"default"` is unrestricted). These now genuinely filter the primary session's advertised AND dispatchable tool set (`prompt inspect --json`'s `tool_count`/tool list reflects them; a model that somehow calls a filtered-out tool anyway is still refused at dispatch) -- not just parsed into `Config` fields.
  - Add `--agents <json>` for inline, session-only custom agent definitions -- fully merged into the agent registry (`zcode agents list|show`, `/agent`), taking precedence over same-named file-defined agents.
  - Add `--mcp-config <json-or-path>` (repeatable, validated as well-formed JSON) and `--strict-mcp-config`: the supplied server(s) are now genuinely loaded into the live MCP client (`zcode mcp list` and every tool call see them), merged into the `local` scope by default or used exclusively under `--strict-mcp-config` (skipping `.mcp.json`/`~/.claude.json`/enterprise/plugin/legacy-registry servers entirely).
  - Add `--plugin-dir <path>` / `--plugin-url <url>` (repeatable, session-only plugin loading); parsed and validated, load-time wiring is a follow-on.
  - Add `-w, --worktree[=name]` and `--tmux[=classic]`: creates (or reuses) a git worktree under `<repo>/.zcode-worktrees/<name>` before the session starts and rewrites the effective `cwd` into it; `--tmux` best-effort spawns a detached tmux session there (both `--tmux` and `--tmux=classic` degrade to plain tmux -- no iTerm2-native-panes driver exists in zcode).
  - Add `--session-id <uuid>` (validated), `--system-prompt <text>`/`--system-prompt-file <path>`, and `--safe-mode`. `--system-prompt` now genuinely REPLACES the entire rendered system prompt (none of zcode's default sections survive), distinct from `--append-system-prompt` which layers on top. `--safe-mode` now genuinely disables CLAUDE.md/AGENTS.md/GEMINI.md/ZCODE.md instruction-file content, the skills listing, and MCP scoped-config loading (`.mcp.json`/`~/.claude.json`/enterprise/plugin servers) for the run, and forces the default output style; plugin/hook/custom-command/keybinding gating remains a follow-on.
  - Add `-d, --debug[=filter]` and `--debug-file <path>` (redirects log output to a file; implies `--debug`). The category filter now genuinely restricts which `std.log.scoped(.<category>)` debug-level lines are emitted (`--debug api,hooks` shows only `.api`/`.hooks`-tagged lines; `--debug !file` excludes just `.file`) -- two real call sites (the shared HTTP client's retry trace, and settings.json hook dispatch) are tagged `.api`/`.hooks` respectively as a starting taxonomy; most other debug lines remain untagged (`.default` scope) and are unaffected by an include-only filter.
  - Add `--disable-slash-commands`: now genuinely disables both skill resolution (the model-facing skills listing AND `/skill-name` REPL resolution) and custom `.zcode`/`.claude` `commands/` `/name` resolution for the run, while built-in commands (`/help`, etc.) keep working. Also add `--no-session-persistence` (requires `--print`).
  - Add `--betas <betas...>` (repeatable): reuses the existing `ZCODE_ANTHROPIC_BETA` passthrough so extra `anthropic-beta` header tokens reach every Anthropic request.
  - Add `--chrome`/`--no-chrome` (per-invocation override of `browser_bridge_enabled`), `--fallback-model <model[,model...]>` (`--print` only; first entry overrides `cfg.fallback_model` for the run), `--effort <low|medium|high|xhigh|max>` (`xhigh` degrades to `max`; overrides the startup reasoning-effort level for the run without persisting), and `--autocompact <auto|N[k]>` (100k-1M tokens; overrides `CLAUDE_CODE_AUTO_COMPACT_WINDOW` for the process).
  - Add `--ax-screen-reader` (alias of `--accessible`); a lone `zcode -v` (no other arguments) now prints the version like `claude -v`, while `-v` combined with any other argument still means `--verbose`.
  - Add `--await-initialize` (requires `--input-format stream-json`): now genuinely blocks on the first stdin line, requiring it to be an `initialize` control_request before starting any turn -- EOF, malformed JSON, or a different first message all error out instead of silently proceeding.
  - Add `--permission-prompts <host|none>`: `none` now genuinely means nobody answers a permission prompt with `--print` -- it overrides even a live SDK-host `can_use_tool` relay, so no such control_request is ever emitted and every ask-tier tool call is auto-denied instead (the permission mode still decides everything else, unchanged).
  - Add `--brief`: genuinely gates the (separately-added) `SendUserMessage` tool, which is now hidden from both the advertised tool schemas and the deferred-tools advisory (so a model cannot ToolSearch its way to it either) unless the flag is passed -- default OFF, matching Claude's own "Enable SendUserMessage tool for agent-to-user communication" wording. Distinct from zcode's existing, unrelated `AttachContext` file-attachment tool (formerly named `Brief`).
  - `zcode --help` now documents `--settings`, `--setting-sources`, `--scope`, `--output-style`, and `--permission-prompt-tool`, which the parser already accepted but never listed.
  - Background-session lifecycle now matches the reference: `zcode kill`/`stop <id|pid>` (aliases) SIGTERM the process and mark it `.stopped` WITHOUT deleting its registry entry, so `zcode attach <id|pid>` can reopen the same conversation later; `zcode rm <id|pid>` is the new destructive delete (what `kill` used to do unconditionally).
  - Add `zcode respawn [id] [--all]` (stops background session(s) so they can be restarted on the current binary -- zcode does not persist the original launch command, so it points at `attach`/a fresh `--bg` run rather than guessing a re-invocation), `zcode install [target]` (alias of `update`; a concrete pinned-version target reports "not yet supported" instead of silently installing latest), and `zcode project purge [path] [--dry-run] [--yes]` (deletes a project's `.zcode/` workspace state).
  - Bare `zcode doctor` (no subcommand) is now a general installation health check (config validity, provider/keychain configuration, `.claude/settings*.json` parse validity), distinct from `zcode doctor enterprise`'s managed-policy-specific checks.
  - Add subcommand aliases: `stop` (= `kill`), `plugin` (= `plugins`), `upgrade` (= `update`), and `zcode agents --bg`/`zcode agents ps` (bridge to `zcode ps`'s background-session listing, since Claude Code's own `agents` command manages background sessions while zcode's pre-existing `agents` lists declared sub-agent definitions).
  - Fix three small memory leaks surfaced during live testing of the above: `-w/--worktree` (without an explicit `--cwd`) leaked one `currentPathAlloc` cwd string per launch (plus, separately, the worktree path itself was never freed after `resolveWorkingDirectory` made its own copy); `--agents`/`--betas`/`--effort`-style flags routed through `core/env.zig`'s in-process override map, which is correctly process-lifetime by design but was never torn down at exit; `-d/--debug <filter>`'s new category-filter storage had the same gap. All three are now freed via `defer` in `main()`, alongside the pre-existing `deinitCronStore()` pattern for the same class of global. Also fix a latent arena-lifetime bug in `prompt_engine.build()` (a struct literal copied the arena by value BEFORE several of its own fields' `a.dupe()` calls ran, so any block those later dupes caused the arena to grow into was never freed by the copy's `deinit()`) -- dormant until this batch's new `system_prompt_override` field pushed some inputs' arenas into a second block, which is when it started reproducing on `prompt inspect --json`.
  - `src/mcp/client.zig`'s `scopedCwd()` sentinel/size-mismatch DebugAllocator corruption (previously flagged as firing on every `--print`/headless run) is confirmed already fixed on this branch by an earlier, unrelated fix (`wp1b-commands-new`); no action needed here.
- Fix a naming regression in the `# Delivering work` system-prompt section introduced right after it landed: it referenced the subagent-launcher tool as "the AgentRun tool", which became stale the moment the wp2-tools-surface work renamed the advertised tool to `Agent` (`AgentRun` is now a dispatch-only legacy alias). The section now correctly says "the Agent tool", matching the tool's real advertised name. Also repoint `tools/similarity/score-prompting.py`'s `SECTION_MAP` locators for `getAgentToolSection` and `getSessionSpecificGuidanceSection` at the actual current code (`.name = "Agent"` and the `zcode-session-tips` reminder block respectively) so the parity scorer verifies real content instead of passing by coincidence. Add dedicated identity-leak regression tests (`system_prompt.zig`, `prompt_engine.zig`) asserting the full rendered system prompt -- every `renderStaticPrefix` branch, the coordinator persona, and the end-to-end `renderSystemPromptPacket` pipeline -- never contains "Claude Code" or "Anthropic" as a self-identification.
- Port four Claude Code 2.1.261 system-prompt sections that zcode's prompt lacked: `# Delivering work` (scope discipline, ambiguity handling, refusal framing, "don't use subagents unless asked"), `# Writing for the user` (final-message formatting rules -- lead with the answer, no em-dashes/parentheticals/arrows, list/header/code conventions), the they/them pronoun default, and the "report outcomes faithfully" verified-vs-assumed sentence. All ported near-verbatim from the reference with product identity kept as "zcode" (never "Claude Code" or "Anthropic").
- Add the autonomy paragraph ("You are operating autonomously...") to the per-turn dynamic system policy, emitted only for non-interactive (headless/`--print`) sessions, mirroring Claude Code 2.1.261's behavior of only asking the model to stop seeking confirmation when no user is present to answer. The "before ending your turn, check your last paragraph" and "before running a command that changes system state" checks are now always emitted, interactive or not.
- Add a session-specific-guidance system reminder covering zcode's own `/!` interactive-shell passthrough hint and the `/<skill-name>` invokes-via-Skill rule (ported from the reference's "# Session-specific guidance" section, adapted to zcode's actual syntax; the reference's ultrareview explainer is omitted since zcode has no such command).
- wp2-tools-surface (2.1.261 tool-surface parity): rename the subagent-spawner tool's advertised name from `AgentRun` to `Agent` (reference-exact), with `AgentRun` kept as a dispatch-only legacy alias; its `agent` field is now advertised as `subagent_type` (reference-exact), with `agent` kept as an accepted alias.
- Stop double-advertising `shell`/`file_read`/`file_write`/`file_edit`/`enter_plan_mode`/`exit_plan_mode` alongside their `Bash`/`Read`/`Write`/`Edit`/`EnterPlanMode`/`ExitPlanMode` counterparts every turn; the snake_case spellings remain accepted at dispatch.
- Advertise real per-server MCP tool schemas as `mcp__<server>__<tool>` (with the tool's actual input schema) for any MCP server already connected this session, instead of only via the generic `mcp_invoke` wrapper.
- Rename the file-attachment tool from `Brief` to `AttachContext` (the reference's real `Brief` alias target is the unrelated `SendUserMessage` tool, now added as its own tool) so a model following its reference training can actually deliver a user-facing message in headless/non-interactive flows.
- Add the 7 previously-missing `LEGACY_TOOL_NAME_ALIASES` pairs (`KillBash`, `AgentOutputTool`, `BashOutputTool`, `AgentOutput`, `BashOutput` → `TaskOutput`; `ListPeers` → `ListAgents`; `ReadMcpResourceDir` → `ReadMcpResourceDirTool`) to `tool_name_map`.
- Stop collapsing `MultiEdit` onto `Edit` for permission-rule canonicalization; `MultiEdit` is its own reference-exact tool.
- Add `Monitor`, `ScheduleWakeup`, `ListAgents`, `ReportFindings`, `PushNotification`, `SendUserFile`, `ReadMcpResourceDirTool`, and `EndConversation` tools (see `docs/PARITY_ROADMAP_V2.md` for the documented scope of each).
- Advertise the existing `REPL` batch-tool dispatch handler as a schema (it previously had no schema entry, so it was dispatchable but undiscoverable via `ToolSearch`).
- Rewrite the Bash/`shell` tool description to match 2.1.261 verbatim (milliseconds-based `timeout`, "Command output is displayed to you, not reliably to the user", the `gh` CLI steer, branch-first guidance, and a `Monitor`/until-loop pointer instead of the stale `TaskPoll` reference); the schema's `timeout` field is now milliseconds (default 120000, max 600000) instead of `timeout_seconds`.
- fix wp2-tools-surface (tools-18 follow-up): remove every remaining `TaskPoll` reference from model-visible guidance (system-reminder text in `agent_runtime.zig`/`prompt_engine.zig`, the `verify` sub-agent's tool allowlist, internal name-classification tables) that still steered the model toward a tool name with no advertised schema; they now say `TaskGet`, which is the reference-exact name that was already advertised. The dispatch-only `task_poll` legacy alias now routes directly to the `TaskGet` handler (it was byte-identical to the old separate `TaskPoll` handler) instead of a redundant name/handler pair.
- fix (identity-leak): the hook-verification LLM prompts in `core/hook_exec_prompt.zig` (`PROMPT_SYSTEM`/`AGENT_SYSTEM`, sent to the model when evaluating a `prompt`/`agent`-type hook) no longer say "in Claude Code" -- they now say "in zcode", matching zcode's never-claim-to-be-Claude-Code identity rule.
- Advertise `file_path`/`old_string`/`new_string`/`replace_all` as the primary Read/Write/Edit/NotebookEdit (`notebook_path`/`cell_id`/`new_source`) property names, with the previous short names kept as accepted aliases; Read gains a `pages` PDF-page-range parameter (e.g. `"1-5"`) that forwards to the existing offset/limit-driven PDF extraction.
- Flip Grep's default `output_mode` to `files_with_matches` (previously `content`) when omitted, matching the reference; add `-A`/`-B` asymmetric context and `head_limit`/`offset` pagination.
- Change the `Skill` tool's primary contract to `{skill, args}` (reference-exact) — a bare `skill` name now runs it directly instead of defaulting to a listing; the `action`/`name` contract keeps working as an explicit opt-in.
- Add `kind: "text" | "number"` to `AskUserQuestion` questions for open-ended/bounded-numeric questions that don't need fabricated multiple-choice options.
- Advertise reference-exact field names on `TaskCreate` (`subject`/`description`), `TaskGet`/`TaskUpdate`/`TaskStop`/`TaskOutput`/`TaskClaim` (`taskId`), `TaskUpdate` (`addBlocks`/`addBlockedBy`), and `TeamCreate` (`team_name`/`agent_type`, plus a new `model` field threaded onto the created team's lead member), with the previous names kept as accepted aliases.
- Move `Agent`, `Skill`, `ListAgents`, `ReportFindings`, and `ScheduleWakeup` into the always-loaded tool set (previously deferred), matching the reference's observed 2.1.261 always-loaded split.
- `EnterWorktree` accepts a `name` field that derives a conventional `../<name>` path and `<name>` branch when `path`/`branch` are omitted; `ExitWorktree` accepts `action: "keep" | "remove"` (default `remove`, matching prior behavior) so a worktree can be exited without deleting it.
- Advertise `ListMcpResourcesTool`/`ReadMcpResourceTool` under their reference-exact names (previously only reachable via the internal `mcp_resources_list`/`mcp_resource_read` spellings).
- Fix `EnterWorktree` erroring with `fatal: invalid reference: <branch>` whenever an explicit `branch` name didn't already exist as a ref; it now creates the branch (`git worktree add -b <branch>`) when it's new, and checks it out as before when it already exists.
- Fix (SDK/headless): `can_use_tool` control_requests now carry the REAL dispatched tool name and its input (as a proper JSON object), instead of always sending `tool_name:""` / `input:{}` to the host — a new `sdk/args_json.zig` converts zcode's internal `key=value` tool-args encoding back to JSON at the SDK wire boundary.
- Fix (SDK/headless): `result.permission_denials` is now actually populated from the turn's denied/blocked tool calls (previously always `[]`), and its per-entry key is `tool_input` (matching the reference schema), not the old `tool_use_input`.
- Fix (SDK/headless): `system:init` now carries `apiKeySource`, `output_style`, `agents`, `betas`, and a fresh per-init `uuid`; `mcp_servers` and `plugins` are now `{name,status}` / `{name,path,source,version}` object arrays (populated from the real MCP client and plugin registries) instead of bare string arrays.
- Fix (SDK/headless): `result` and every `assistant`/`user` NDJSON message now carry a real, freshly-minted UUIDv4 `uuid` (via `core/uuid.zig`) instead of the synthetic non-unique `msg_<session_id>` / `req_<session_id>` strings.
- Fix (SDK/headless): `permissionMode` in `system:init`/`result` is now always one of the reference's 6 values (`default`/`acceptEdits`/`bypassPermissions`/`plan`/`dontAsk`/`auto`) instead of zcode's internal `tiered-auto`/`manual`/`strict` spellings leaking onto the wire.
- Add (SDK/headless): `--output-format stream-json` now emits a `tool_use`/`tool_result` message pair for every tool call in the turn (not just one rolled-up final `assistant` text message), and the final `assistant` message now carries `model`, `id`, `stop_reason`, and `usage`. `usage`/`modelUsage` also carry `cache_creation_input_tokens`, `cache_read_input_tokens`, and the reference's zero-valued shape-stability fields (`service_tier`, `output_tokens_details`, etc.).
- Add (SDK/headless): `--session-id <uuid>` overrides the session id used for a headless run (validated as a UUID; rejected otherwise), and `--no-session-persistence` removes the run's session file from disk once the turn completes.
- Add (SDK/headless): the `initialize` control_request's `jsonSchema` and `promptSuggestions` fields now actually take effect on the live session (previously silently dropped); `agents`/`sdkMcpServers` are parsed and stored for visibility.
- Add (SDK/headless): the `mcp_status` control_request now returns the real per-server connection status instead of an "unsupported subtype" error.
- Fix (SDK/headless): `--no-session-persistence` is now honored for a plain-text `--print` run too (no `--output-format json|stream-json`) — previously it was silently a no-op for exactly that invocation shape, leaving a full session transcript on disk despite the flag. Also fix the `.origin` sidecar file being left behind even when the transcript itself was correctly removed.
- Fix (SDK/headless): `permissionMode`'s static fallback mapping no longer inverts actual gate risk. `strict` (auto-allows only LOW-risk tools, denies everything else without asking) now maps to the reference's `dontAsk` ("deny if not pre-approved, don't prompt") instead of `bypassPermissions` (the reference's LEAST restrictive mode — the exact opposite of what `strict` means). `manual` (never auto-allows anything, not even LOW) now maps to `plan` instead of colliding with `strict`'s old value.
- Add (SDK/headless): the `rewind_files` control_request is now functional. It resolves a host-supplied `user_message_id` (the uuid the host itself put on its own `user` message) — or, as a fallback, zcode's own internal per-turn id — and rewinds the conversation (and, when a checkpoint exists, the working tree) back to that point, reusing the exact primitives the REPL's own code-restoring `/rewind` already calls; `dry_run: true` reports what would happen without mutating anything. `mcp_message` is now at least a recognized, log-distinguishable control_request subtype (still a documented functional deferral — it needs an "SDK-hosted MCP server" concept zcode doesn't have yet).
- Add (SDK/headless): `--prompt-suggestions` now works: a `prompt_suggestion` NDJSON line (a predicted next user prompt, derived from what the turn that just finished actually did — a failed tool call, a file edit, a plain question, etc.) is emitted after each turn's `result` line in `--output-format stream-json`.
- Fix (SDK/headless): `system:init`'s (and `mcp_status`'s) per-server MCP status can now genuinely report `connected` or `failed` — previously `pending` was the only value any real invocation could ever produce for any server, since nothing ever attempted a connection before the status was reported. A real (bounded, `MCP_TIMEOUT`-limited) connection probe now runs first.
- Fix (SDK/headless): an `initialize` control_request's `systemPrompt`/`appendSystemPrompt` fields now genuinely take effect on the session's next turn (previously accepted with a success response and then silently dropped) — the SDK host's requested system-prompt override/append is real.
- Add (SDK/headless): `--enable-auth-status` now actually emits a real `auth_status` message once at session start (reflecting the session's resolved credential source), instead of only parsing the hidden flag with no observable effect.
- Add: the `mock` provider now honors `ZCODE_MOCK_THINKING` to inject fake extended-thinking text into a scripted response, so the `--output-format stream-json` `thinking` content block can be exercised end-to-end from a real CLI invocation (previously only reachable via an isolated unit test with a hand-built history).
- Bundled skills expanded to match Claude Code 2.1.261's default set: `security-review` (phased sub-task methodology, read-only tool restriction), `code-review` (replaces the static `review`; `review` kept as a legacy alias; parses `--fix`/`--comment`/a trailing PR#\|branch\|path target instead of treating them as opaque text), `update-config`, `keybindings-help`, `fewer-permission-prompts`, `loop`, `schedule`, `claude-api`, `run`, `explain-usage`, `batch`, and `run-skill-generator` (menu-only: user-invocable but not model-invocable). `debug` now matches 2.1.261's session/log-diagnosis meaning (read-only: `Read`/`Grep`/`Glob`); the old root-cause-and-fix-the-code content moved to a new `fix-bug` skill.
- `BundledSkill` gained `menu_description`, `when_to_use`, `argument_hint`, `allowed_tools`, `disallowed_tools`, `user_invocable`, `disable_model_invocation`, `model`, `effort`, and `context`, threaded through into the produced `SkillSpec` -- a bundled skill can now declare its own tool restriction, invocability, and model/effort override instead of every one hardcoding the same defaults.
- `SkillSpec` (and its SKILL.md frontmatter parser) gained `disallowed-tools`/`disallowedTools`, `argument-hint`/`argumentHint`, and an opaque `metadata` JSON block, matching the reference's documented frontmatter key list. `Skill` action=read now prints an `allowed-tools=`/`disallowed-tools=` and `argument-hint=` line so the model sees a skill's tool restriction before calling action=run, not only after it is silently enforced.
- `/init` now routes through the existing model-driven `INIT_PROMPT` (codebase analysis + writing CLAUDE.md/ZCODE.md) by default, matching Claude Code's `/init`; the old static section-skeleton writer is kept only as the `--provider mock` fallback. `/security-review` now runs through the new `security-review` bundled skill (read-only: no Write/Edit) instead of an unrestricted ad hoc prompt; a dead, unreachable duplicate handler for each of `/init` and `/security-review` was removed.
- Project `.claude/skills/` and user `~/.claude/skills/` are now discovered unconditionally at session start (previously `.claude/skills` was only picked up once some file had already been touched, via a nested-discovery walk that in practice was never reached from any real call site; `~/.claude/skills` was never read at all).
- A plugin's skills are now namespaced `<plugin-name>:<skill>` (matching the Skill tool's documented `plugin:skill` resolution) instead of being registered under their bare name, where they could silently shadow an unrelated workspace/user skill of the same name. Skill-name collisions across scopes now resolve by "most specific wins" (workspace > user > plugin > builtin) rather than by incidental append order.
- Fix (bundled skills, fixer pass): directory-scoped skill naming now genuinely matches the reference for skills nested ANYWHERE below the workspace root, not just the project's top-level `.claude/skills`/`.zcode/skills` -- a monorepo with `apps/web/.claude/skills/deploy/` and `apps/api/.claude/skills/deploy/` now lists both simultaneously as `apps/web:deploy` and `apps/api:deploy` (`Skill(skill:"apps/web:deploy")` / `zcode skills show apps/web:deploy` resolve to the right one) instead of one silently shadowing the other; this scan is unconditional (like the existing top-level one), not gated on a file having been touched first. Also fix a deeper bug this surfaced: a SKILL.md's own (conventional, dirname-matching) `name:` frontmatter previously replaced a computed directory/plugin namespace OUTRIGHT, so `apps/web:deploy` collapsed back to bare `deploy` the instant its SKILL.md declared `name: deploy` -- which is how virtually every real, hand-authored skill is written. A bare frontmatter name is now re-namespaced under the caller's prefix instead of replacing it; an author-written, already-namespaced name (containing its own `:`) is still trusted verbatim, and the common flat/unprefixed case is unchanged.
- Fix (bundled skills, fixer pass): a skill's `allowed-tools`/`disallowed-tools` are now genuinely enforced at tool-dispatch time, for both an inline skill run and a `context: fork` child runtime -- previously they only pre-populated a permission auto-allow grant, so a call to a tool OUTSIDE `allowed-tools` (or listed in `disallowed-tools`) still ran normally once approved. A tool call outside the active skill's declared surface is now refused with a clear reason before it reaches the real tool handler (so e.g. `security-review`'s `allowed-tools: Bash, Read, Glob, Grep, LS, Task` genuinely blocks a `Write`/`Edit` attempt while it is running); the restriction is replaced (including cleared) by whichever skill runs next, matching the reference's session-scoped behavior.
- Add `/tui [default|fullscreen]`: reports the session's active terminal UI renderer and, when asked for the other one, explains that a live mid-session switch isn't supported yet and how to relaunch with it (the renderer choice threads through the whole session's input handling, so a real live swap is a larger follow-up).
- Add `/focus`: toggles a session-only view mode that shows only the recent exchange (a small, capped transcript window with an "... N earlier rows above ..." indicator) instead of the full scrollback, distinct from the existing `/brief` (which stays a dense-but-complete view).
- The `/resume` session switcher's second line now shows the session's git branch and message count alongside its age (e.g. "session-id · 1h ago · feature/x · 4 messages"), matching Claude Code's picker; both were already computed and sent to the UI but silently dropped when parsed back out.
- REPL: double-tapping Escape at the idle prompt (within 3 seconds, matching the spinner's own escape-press window) now clears a non-empty draft (showing "Esc again to clear" on the first press) or, when the composer is already empty, opens the rewind picker -- the same picker `/rewind`/`/checkpoint` opens -- matching Claude Code's primary rewind-discovery gesture. Added a rotating onboarding tip advertising the gesture.
- REPL footer: show a proactive "Context low (N% remaining) · Run /compact to compact & continue" warning once context usage crosses 90%, instead of only learning about compaction after the fact via the post-hoc boundary marker in the transcript. Add a new `autoCompactEnabled` settings.json key (`Config.auto_compact_enabled`, default true); when the user has turned it off, the footer instead shows "Context low (N% remaining) · auto-compact is off · /config to turn it on" so it never suggests a `/compact` that will not self-trigger. (Like the pre-existing `autoCompactWindow` key, this is not yet threaded into the live compaction-trigger math itself -- that remains a separate, larger wiring across `reactive_compaction.zig`/`compaction.zig`.)
- The non-fullscreen / piped-output welcome banner now matches the fullscreen banner's structure: a bordered card, a "Quick reference" command list, and (when a git history is available) a `Try "..."` tip, instead of a plain 4-line dump -- so a session that falls back to the non-fullscreen path (small terminal, piped output) gets a consistent welcome screen.
- The first-run trust dialog now uses Claude Code's copy: title "Accessing workspace:", a "Quick safety check: Is this a project you created or one you trust? ..." opening sentence, a closing "These will apply without asking. Only proceed if you trust this configuration." caveat, and the affirmative option relabeled "Yes, I trust this folder" (was "Do you trust the files in this folder?" / "Yes, proceed").
- `/status` now renders a sectioned, Title-Case "Version / Model / Safety / Provider / Preprocessor / UI / Session" panel instead of a ~60-line raw `snake_case_key={value}` dump; the old dump is preserved verbatim as `/status raw` for scripting. Bare `/config` now renders through that SAME panel implementation (not just a shared title prefix), so the two commands genuinely share one bordered, Title-Case panel surface, matching the reference's single Settings dialog on two different default tabs; the old `cfg.renderAll` snake_case dump is preserved verbatim as `/config raw`.
- `/help` now opens with a one-line app description ("zcode understands your codebase, makes edits with your permission, and executes commands -- right from your terminal.") and closes with a "For more help: <project URL>" line, matching Claude Code's General-tab framing and docs-link footer instead of ending abruptly on "Any other input runs an agent turn."
- REPL: the empty-composer placeholder now shows "Press up to edit queued messages" while a message is queued (fading out after a few seconds of idle display, matching Claude Code's budgeted hint), wraps an example starter prompt in `Try "..."` quotes instead of showing it bare, and no longer duplicates that same example as a footer dropdown row when there is nothing else to pick between.
- Add a retry-status callback to the resilient HTTP retry loop (`providers/common.callHttpWithResilienceAndRetryStatus`) and a spinner-side bridge (`SpinnerState.retryStatusCallback`) that together format and surface Claude Code's retry line ("Waiting for API response · next try in Ns · attempt N · esc to interrupt") on the spinner during an HTTP backoff, instead of the default thinking verb. Every real provider adapter's own manual retry loop (`anthropic.zig`, `openai.zig`, `azure.zig`, `gemini.zig`, `groq.zig`, `deepseek.zig`, `local.zig`, `openrouter.zig`) now calls the new `providers/common.notifyRetryStatus` right before each backoff sleep, so a genuine 503/timeout retry during a live session shows this text -- not only the synthetic unit-test path.
- REPL: the tool-approval dialog now shows a tool-specific title ("Bash command" / "Edit file" / "Create file" / ...), the full request body, the literal question "Do you want to proceed?", and a numbered vertical "1. Yes / 2. Yes, and don't ask again for <tool> this session / 3. No, and tell zcode what to do differently (esc)" list, matching Claude Code's approval dialog, instead of a generic "{tool} [{risk}]: {summary}" line above a horizontal Approve/Always/Deny/Cancel button bar. The body now shows the FULL Bash command/request (previously clipped to a ~60-80 char spinner-length summary via `clipText`), and a single (non-compound) Bash command with a derivable static prefix gets a concrete "2. Yes, and don't ask again for: Bash(<prefix>)" row instead of the generic "for Bash this session" wording, mirroring the reference's Haiku-suggested-prefix option.
- REPL: tool-call transcript blocks (Bash, Edit, Write, Read, Glob, Grep, and generic tools) now render as a flat "⏺ Tool(args)" bullet line with dim "  ⎿  <result>" connector lines beneath it, matching Claude Code's transcript idiom, instead of a bordered card with a colored rail and check/X/warning icon.
- REPL: the footer now shows a persistent Claude-Code-style permission-mode chip ("⏵⏵ accept edits on" / "⏸ plan mode on" / "⏵⏵ auto mode on") whenever the session is running under a reference permission mode; Shift+Tab at the idle prompt now cycles that mode directly (matching Claude Code) instead of the zcode-only execution/planning/brainstorm selector when a reference mode is active (that selector, and its `/mode` command, are unaffected for legacy `tiered-auto`/`manual`/`strict` sessions).
- Add an identity-leak regression test (`cli/repl.zig`) asserting every welcome-banner variant (condensed default, legacy inline, and their fullscreen-transcript equivalents) never renders "Claude Code" or "Anthropic" as a self-identification -- no leak was found on inspection, but this locks the guarantee in as a real test rather than a point-in-time grep. Confirmed (via repeated `zig build test` runs) that the previously-reported "`writeWelcomeHeader` onboarding-nudge test pollutes the real `~/.zcode/state.json`" flake is already fixed on this branch: the test isolates onboarding state behind a `HOME` env override, same pattern used elsewhere in the suite. Also confirmed the previously-reported `mcp/client.zig` `scopedCwd()` allocator-corruption regression is already fixed on this branch (landed by an earlier, unrelated fix pass). Separately, `zig build test` is not currently 100% deterministic on this machine: an unrelated test outside this package's ownership fails intermittently (a different one each run, consistent with shared-tmp-path races across the build's multiple test binaries) -- not caused by, or fixable within, this package.
- Fix `zig build test` popping a real macOS/Linux desktop notification: `core/os_notify.notify` is now a no-op inside test binaries (the plugin auto-update test exercised the live `osascript` path and showed a "zcode plugins: Updated plugins: demo" notification on every run).
- `tools/similarity/score-*.py` now resolve the reference and repo roots from `ZCODE_CC_REF` / `ZCODE_ROOT` (defaults: `~/projects/experiments/edualc` and the repo containing the script) instead of hardcoded example paths.
- Add supply-chain dependency-pin CI gate (`scripts/ci/check_dependency_pin.sh` + `scripts/ci/allowed_dependencies.txt`) that fails builds if `build.zig.zon` grows any dependency not explicitly approved in the allowlist.
- Keyless-sign the release SBOM with cosign (Sigstore OIDC) and publish `sbom.cdx.json.sig` and `sbom.cdx.json.pem` alongside the SBOM for enterprise supply-chain verification.
- Cosign-sign every release binary (Linux x86_64/aarch64, macOS x86_64/aarch64) and publish `.sig` + `.pem` artifacts next to each binary. Windows is not built (the codebase uses POSIX-only APIs); the `install.ps1` shim was removed to stop advertising an unsupported platform.
- Emit SLSA v1.0 level 3 build provenance (`zcode.intoto.jsonl`) for the release binaries via the official `slsa-github-generator` reusable workflow.
- Document verification with `cosign verify-blob` and `slsa-verifier` in `docs/security/VERIFY_RELEASE.md`.
- Auto-updater now verifies cosign signatures on downloaded binaries. Advisory by default (warns if cosign missing); set `ZCODE_UPDATE_REQUIRE_SIGNATURE=1` to fail closed.
- Auto-updater honors `ZCODE_UPDATE_PINNED_VERSION` so enterprise deployments can hold at a specific release.
- Add reproducible-build CI job that builds twice and diffs the binaries, catching embedded timestamps or paths.
- Add `scripts/release/airgap_bundle.sh` and release-workflow step to produce per-platform air-gapped install bundles (binary + `.sig` + `.pem` + SBOM + provenance + install script that verifies offline).
- Add OS keychain backend (`src/core/keychain.zig`) with macOS `security`, Linux `secret-tool`, Windows DPAPI (file-fallback placeholder), and authenticated ChaCha20-Poly1305 file fallback for headless systems.
- New CLI: `zcode keychain set|get|delete|list` for managing provider API keys in the OS keychain.
- Providers resolve API keys in precedence order env var → keychain → config, so operators can provision secrets once in the keychain and skip env-var plumbing.
- Session encryption is ON by default. Keys are auto-generated on first run and stored in the OS keychain under `zcode:__session_key__`; `ZCODE_SESSION_KEY` continues to win when set.
- New CLI: `zcode session rotate-key` generates a fresh session key and stores it in the keychain; prints a fingerprint and warns that old sessions become unreadable.
- Add `privacy_redact_prompt_bodies` config; when true, prompt/response bodies are stripped from the audit log (and from OTel payloads where they flow through the same logger) while metadata stays intact.
- New CLI: `zcode audit verify [path]` walks the HMAC chain of an audit log and reports tamper breaks with the offending line number.
- Document the audit log format, retention, redaction, and verification theory of operation in `docs/security/AUDIT_LOG.md`.
- Add system-level managed-config precedence (`/etc/zcode/managed.toml` on Linux, `/Library/Application Support/zcode/managed.toml` on macOS, `%PROGRAMDATA%\zcode\managed.toml` on Windows) that overrides user config so fleet admins can lock privacy, encryption, and telemetry defaults. Override path via `ZCODE_MANAGED_CONFIG`.
- Add fleet deployment playbooks for Microsoft Intune, Jamf Pro, and Ansible in `docs/fleet/`.
- Add CodeQL workflow (`javascript-typescript` for the VS Code extension, `actions` for the workflow files themselves) running on push, PR, and weekly schedule.
- Add nightly fuzz workflow (`.github/workflows/fuzz.yml`) that runs each `fuzz_tests.zig` module with a configurable time budget (default 15 minutes per target) and uploads crash artifacts on failure.
- Add RBAC role hierarchy (`src/policy/rbac.zig`) with `none < viewer < auditor < editor < owner` and a per-endpoint minimum-role table, ready to enforce once OIDC identities replace the single shared daemon token.
- Add OIDC claim parser (`src/core/oidc.zig`) that validates `iss`/`aud`/`exp` in a compact JWS and extracts `sub` + `role` claims. Signature verification (RS256 + JWKS) is a follow-up; the module doc warns call sites to gate admission with mTLS or a trusted reverse proxy until then.
- Add `src/core/resource_limits.zig` for `setrlimit`-based memory/CPU/FD/proc caps on spawned tool processes (POSIX; Windows Job Object scaffolding pending).
- Add `src/core/egress.zig` central outbound-URL chokepoint combining scheme check, SSRF block-list, and a managed-config allowlist so fleet admins can lock zcode to specific provider endpoints.
- Document the sandbox roadmap (seccomp-bpf + Landlock on Linux, tighter sandbox-exec on macOS, AppContainer + Job Object on Windows) in `docs/security/SANDBOXING.md`.
- Add `.well-known/security.txt` (RFC 9116) pointing at the GitHub private-vulnerability-reporting channel.
- Expand `SECURITY.md` with PGP fingerprint placeholder, CVE/CNA handling note, and links to every security / compliance doc.
- Add SOC2 control mapping, GDPR DPA template, and data-flow diagram in `docs/compliance/`.
- Fix (ultrareview): `zcode session rotate-key` now prints a SHA-256 fingerprint instead of the raw key prefix, and refuses to run when `ZCODE_SESSION_KEY` is set (which would silently shadow the keychain-stored rotation).
- Fix (ultrareview): `zcode audit verify` no longer auto-creates an `hmac.key` when the file is missing; reports "HMAC key missing" distinctly from tampering so forensic copies work.
- Fix (ultrareview): auto-generated session-encryption key MUST now persist successfully; a persist failure aborts startup with a specific error (previously the next run would generate a fresh key and silently make prior sessions undecryptable). Paired with wider file-fallback on any OS-keychain failure so headless / CI / container environments still work.
- Fix (ultrareview): managed config now fails closed on `AccessDenied`; a deployed-but-unreadable `/etc/zcode/managed.toml` aborts startup instead of silently applying the user's config.
- Fix (ultrareview): `zcode providers status` now probes the OS keychain in addition to env + config, so keychain-provisioned keys report `source=keychain` instead of the misleading `configured=false`.
- Fix (ultrareview): cosign-availability probe in the auto-updater uses `cosign --version` directly instead of `sh -c command -v cosign`; the old path always missed on Windows and silently downgraded updates to checksum-only verification.
- Fix (ultrareview): reproducible-build CI now invokes `scripts/release/build_release_asset.sh` twice with the release-matching args (ReleaseSafe + version override) instead of bare `zig build -Doptimize=ReleaseFast`, so the check covers what actually ships.
- Fix (ultrareview): `zcode keychain set <provider> <secret>` rejects stray extra argv tokens instead of silently joining them with spaces into a mangled secret.
- Fix: the "repeated response" loop-breaker in `agent_runtime.zig` no longer disables tools after two text-only rounds with matching signatures (common after plan-mode approval when the model recaps the plan). Disabling tools there would feed the model a "Tools are NOT available" system message and the model would correctly emit a FINAL_NO_ACTION blocker even though tools were always available. The text-only stall path (action-reprompt + protocol-fallback) already handles this case.
- Remove the automatic provider/model fallback switch (`tryProtocolFallback`). When the user picks a model, we stay on it; stalls surface concretely to the user instead of silently hot-swapping to the configured fallback provider. The `fallback_provider*` config keys remain parseable for backward compatibility but are no longer consulted at runtime.
- Local (Ollama) adapter now emits `num_ctx` in the request options when the caller supplies `context_window` via `ModelRequest`, so the configured context window is used explicitly instead of relying on Ollama's VRAM-based default.
- Fix: interrogative prompts ("what is X", "how does Y", "describe Z", etc.) now count as action-requiring for the intent-reprompt heuristic. Previously only imperative verbs triggered the reprompt, so a model that replied with pure narration ("Let me explore the project structure...") to "what is this project about" was accepted as the final answer without ever calling a tool. The old test that codified this behavior was flipped to the correct expectation.
- Fix: `shouldRepromptForToolCalls` now forces a reprompt whenever the assistant reply opens with an unambiguous "promise of action" ("Let me ...", "I'll ...", "I will ...", "I'm going to ...", "Sure, let me ...", etc.) and no tool call is attached, regardless of how the user phrased the request. Catches short-confirmation flows ("ok", "lets login", "go ahead") where the prior user prompt didn't contain imperative cues but the current assistant turn is still a stall.
- Fix: `toolCallsSignature` no longer hashes the assistant narration when tool calls are present, so identical-call loops caught by the loop-breaker even when the model varies "Let me try..." / "I see the issue..." wrapper text round-to-round.
- Remove `ssh`, `telnet`, `ftp` from the always-interactive command list in `bash_security.zig`. zcode's shell tool closes stdin, so an ssh without a command returns EOF and exits cleanly, and ssh with a command runs the remote command non-interactively. Blocking them broke legitimate remote admin flows and produced "sandbox blocking SSH" loops.
- `danger-full-access` sandbox profile now fully bypasses destructive-shell, interactive, and redirect-tool gates in `shell.zig` AND `registry.zig` (both layers honor the opt-in; `validateCommandInput` for empty/null-byte/over-long commands still fires).
- **Fix (data loss)**: `buildDirectPlan` used `&.{"/bin/sh","-c",command}` which returned a pointer to a stack-resident anonymous slice; its third element (the runtime `command` string) was invalidated before `duplicateArgv` could copy it, so every shell invocation exec'd an empty command and every tool call reported `[noOutputExpected=true]`. Allocate the argv array in the caller's frame instead so the slice outlives the dupe.
- **Fix (data loss)**: `collectWithTimeout` replaced `std.Io.poll` with a direct `posix.poll`+`posix.read` loop. The stdlib Poller skips `read()` when `revents` has `POLLHUP` but not `POLLIN` together on a separate iteration, which on macOS happens for fast-exiting processes — buffered pipe bytes were discarded. The new loop reads whenever either flag is set and only marks the fd closed after `read()` returns 0.
- Strip leaked `{"tool_calls":...}` and `{"assistant":..., "tool_calls":..., "control":{...}}` JSON envelopes from the displayed assistant transcript. Qwen3.x and other local models sometimes echo their own protocol instructions inline; the raw JSON was ending up in the assistant bubble (with escaped heredocs and all) instead of the clean tool-card rendering above. The strip is render-only — full text is kept in history so the model keeps its own context.
- Loop breaker now stops immediately on the first identical-tool-call repeat (previously gave the model another round with tools disabled, which doubled the stall time when the model was already stuck). Hashing was already tool-call-content-only, so a matching signature means the exact same call twice in a row.
- Enterprise hardening pass (D1–D10): added `-q`/`--quiet`, `-j`/`--json`, `-m`/`--model`, `-p`/`--provider`, `-y`/`--yolo`, `-V`/`--version` short flags; added `--log-level` + `--log-format json` with a runtime-configurable `std.log` logFn in `src/core/log_runtime.zig`; expanded `--help` with a "Getting started (60 seconds)" block and an "Exit codes" section; added SIGINT/SIGTERM handler (`restoreTermAndExit`) that restores cursor + leaves alt-screen before exiting 128+signo; replaced the pid+nanotime shell tempdir name with a 128-bit crypto-random one and chmod 0700 on the scratch dir; daemon share handler now rejects traversal tokens (`..`, `/`, nul) and realpath-contains the resolved file under `shares_dir` to defeat symlink escape; strict-mode violation now prints a remediation banner to stderr before `exit(2)`; replaced `catch unreachable` in the session-resume commit path with `appendAssumeCapacity` (debug-assert instead of UB under ReleaseFast); added `scripts/generate_manpage.sh` that emits `docs/man/zcode.1` from `--help` output.
- Enterprise hardening pass 2 (D4/D6/D11): new `zcode config show` (resolved config with secrets redacted) and `zcode config path` (lists every source and managed-config path, fast-paths the latter even when config is broken); plaintext-provider-key warning at config load (detects `sk-`, `ghp_`, `AKIA`, `xoxb-`, `AIza` prefixes and nudges the user toward the keychain/env-var paths); `ZCODE_TELEMETRY=off|on` env var override evaluated after managed config so operators can toggle without editing TOML; XDG Base Directory support in `src/core/paths.zig` — if `~/.zcode/` doesn't exist and `XDG_CONFIG_HOME` is set, new installs live at `$XDG_CONFIG_HOME/zcode/`, while pre-existing installs stay where they are; bounded background-agent pool at 32 concurrent threads to defeat prompt-injected spawn loops (returns `TooManyBackgroundAgents` on overflow).
- Enterprise hardening pass 3 (D1/D6/D8): bare `zcode config`, `zcode keychain`, and `zcode audit` now print a group-scoped help block listing subcommands, examples, and the relevant docs pointer (matches `git remote` etc.). Daemon accept loop now sets both SO_RCVTIMEO and SO_SNDTIMEO so a stalled-reader client can no longer wedge response writes. Replaced the last remaining user-facing `catch unreachable` in the session-resume commit in `agent_history.zig` with `appendAssumeCapacity` (debug-assert under misuse, no UB in ReleaseFast).
- Enterprise hardening pass 4 (D1/D2/D8): group-scoped help for bare `zcode session`, `zcode providers`, `zcode trust`, and `zcode mcp` (matches the pattern added in pass 3 for config/keychain/audit, so every top-level multi-command group now has discovery-friendly help). `--append-system-prompt-file` now emits targeted stderr messages for each failure class (file not found, access denied, is-a-directory, file too big) naming the offending path, and returns a new `FlagFileUnreadable` tag so main.zig skips its generic "flag value is out of range" line — users see exactly one clean error. Shell-injection audit clean: every `/bin/sh -c` in the tree is either a compile-time clipboard command with a numeric length or the policy-gated Bash tool itself; no CLI flag lets an unvetted string reach the shell.
- Enterprise hardening pass 5 (D1/D2/D7): group-scoped help for bare `zcode agents`, `zcode daemon`, `zcode hooks`, `zcode marketplace`, `zcode plugins`, `zcode commands`, `zcode skills`, `zcode policy`, and `zcode api`. Every top-level multi-command group in the CLI (16 total) now responds to a bare invocation with a structured discovery help block. `--cwd <path>` now validates the path at flag-parse time: emits targeted stderr messages for FileNotFound / NotDir / AccessDenied with the offending path, returns a new `InvalidCwd` tag so main.zig exits 2 cleanly without the generic catch-block trailer. Verified TTY auto-detect: `zcode --help` and `zcode config show` piped through `cat -v` contain zero ANSI escape codes (the existing `isatty(stdout)` + NO_COLOR gating continues to hold under the new help blocks).
- Enterprise hardening pass 6 (D2): `zcode session resume <id>` now validates the session exists before entering the interactive loop. A missing ID prints a targeted stderr error naming the ID, lists up to the 3 most-recent sessions, and hints at `zcode session list`. Exits 2 via new `SessionNotFound` / `InvalidSessionId` tags. `zcode session import <bundle>` validates the path before the import pipeline: FileNotFound / AccessDenied / is-a-directory each produce a targeted stderr message naming the path; a missing bundle reference prints usage help. Exits 2 via `BundleReadFailed` / `MissingSessionId`.
- Enterprise hardening pass 7 (D2/D5): `zcode mcp add <name> <cmd>` now warns (but doesn't block) when the first token of a local stdio transport is not on PATH, naming the missing binary and the remove command to retry — typos surface at registration time instead of 30 minutes later at first use. URL transports (http/https/ws/wss) skip the PATH check. `zcode session checkpoint <id>` validates the session exists before starting the bundle pipeline, with the same targeted-error pattern as resume/import. Atomic writes in `src/session/bundles.zig`: workspace `state.json`, `staged.patch`, and `unstaged.patch` now go through `writeFileAtomic` (sibling .tmp + rename at 0o600) so a SIGINT mid-write can no longer leave a partial file that restore would reject.
- Enterprise hardening pass 8 (D1/D2/D5): `zcode mcp remove <name>` now exits 1 on not-found (was 0) with a targeted stderr error naming the server and pointing at `mcp list`; matches `kubectl delete` / `systemctl stop` semantics so CI scripts can detect absent resources. `zcode session import` now distinguishes "not JSON" (SyntaxError / UnexpectedToken) from "valid JSON but wrong shape" (InvalidBundle) — each produces a targeted stderr hint pointing at `zcode session export` as the canonical producer. Atomic sidecar writes in `src/session/store.zig`: the tags and labels sidecar files (`<id>.tags`, `<id>.label`) now go through a new `writeSidecarAtomic` (tmp + sync + rename at 0o600); a SIGINT between `createFile(truncate=true)` and `writeAll` can no longer leave an empty or truncated sidecar for readers.
- Enterprise hardening pass 9 (D1/D5/D8): `zcode plugins uninstall <name>` and `zcode commands uninstall <name>` now exit 1 on not-installed with a targeted stderr error naming the entry and pointing at the `list` command (was: raw Zig `FileNotFound` trace, exit 1 or 2 unpredictably); new `error.EntryNotInstalled` surfaced from `core/marketplace.zig::uninstall`. Atomic plugin/command install in `src/core/marketplace.zig::copyFile`: destination file writes now use a random-suffix sibling `.tmp` + `sync` + rename, so a SIGINT mid-install no longer leaves a half-populated `~/.zcode/plugins/<name>/` for the next `plugins list` to parse as corrupted. TLS-bypass audit clean: every `curl` invocation in the tree uses safe defaults (`-fsSL`, `--proto https,http`); no `-k` / `--insecure` / `skip_verify` anywhere; every "insecure" mention is a *refuse-the-insecure-thing* message (non-HTTPS update manifest, plaintext control-plane, zero HMAC key).
- Enterprise hardening pass 10 (D1/D9/D10): `zcode keychain delete <provider>` now exits 1 on not-found with a targeted stderr error pointing at `keychain list` (was: exit 0 regardless of whether an entry existed). `core/keychain.zig::delete` now returns a `bool` indicating whether anything was removed from either the OS backend or the file fallback, matching the pass-8/9 semantics for `mcp remove` / `plugins uninstall` / `commands uninstall`. Log-level classification audited in `src/main.zig`, `src/core/*.zig`, `src/session/*.zig`, `src/mcp/browser_bridge.zig` — every `std.log.warn` call carries an actionable failure signal (insecure-refusal, chmod failure, retention-sweep error, unknown-config-key); no reclassification needed. Regenerated `docs/man/zcode.1` from the bumped `--help`.
- Enterprise hardening pass 11 (D1): complete the "remove-a-named-resource exits 1 on not-found" parity sweep. `zcode trust revoke <path>`, `zcode trust hook-revoke <path>`, `zcode trust marketplace-unblock <prefix>`, and `zcode marketplace remove <name>` each now emit a targeted stderr error naming the absent entry and pointing at the corresponding inspect command (`trust status`, `trust hooks`, `trust marketplace`, `marketplace sources`), and exit 1 via four new not-found error tags (`TrustEntryNotFound`, reused `HookTrustEntryNotFound`, new `MarketplacePrefixNotBlocked`, existing `MarketplaceEntryNotFound`). All eight "remove" / "revoke" / "unblock" / "uninstall" / "delete" commands across the CLI now share one discipline: exit 0 on success, exit 1 + single stderr line on not-found, exit 2 on argument errors.
- Enterprise hardening pass 12 (D3 — assistant bubble clean-up): the REPL transcript now also suppresses raw JSON that slipped past the protocol parser. The envelope stripper learned three new patterns: (a) markdown fenced blocks like ```json / ```tool_call containing tool-call envelopes, (b) top-level JSON arrays shaped like `[{"name":..., "args":...}]`, (c) a post-strip safety net that silently drops any bubble whose remaining content is pure JSON (object or array) with no surrounding prose. Matches the reference project's (Claude Code) rendering discipline where the API separates tool_use blocks from text blocks; local-model parsers emit both in-line, so we filter here.
- TUI: text selection now works in the REPL — you can click+drag to select transcript output and copy it with the terminal's normal Cmd/Ctrl+C. Previously the REPL enabled X10/SGR mouse button tracking (`\x1b[?1000h\x1b[?1006h`) on entry, which made the terminal forward mouse-press events to the app and disabled native click+drag selection. Removed both modes from `enterAltScreen` (`src/cli/repl_render.zig`) and from `TerminalRawMode.enable` (`src/cli/repl_input.zig`). Wheel scrolling during the thinking phase now goes through Alternate Scroll Mode (`\x1b[?1007h`, already enabled in alt screen), which the terminal translates into up/down arrow events. The spinner-thread scroll handler routes those at 1 row per arrow (vs. the prior 3-line-per-notch SGR-mouse jumps), so scroll feels noticeably smoother during model thinking. Tradeoff: wheel events during the editing prompt now trigger history nav instead of transcript scroll — selection was the primary complaint and Page Up / Page Down still scroll the transcript.
- Enterprise hardening pass 106 (D2/D8 — bound JSON parse across all four sites in the local/Ollama provider): `providers/local.zig` had four bare `parseFromSlice(... .{})` sites the pass-105 sweep missed. (a) `parseOllamaStreamChunks` per-line stream parse -- a hostile local provider could ship a 50 MB single-line "chunk" to exhaust parser memory. (b) `isOllamaTruncated` parses the response body just to read `done_reason` -- same attack vector. (c) `extractThinkingField` parses the response body to extract `thinking` / `reasoning_content` -- same. (d) `parseDiscoveredModels` parses the `/api/tags` response -- analog of pass 105's per-provider fix. All four routed through `parse_helpers.parseJsonBounded` (1 MiB-per-value cap). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 105 (D2/D8 — bound JSON parse of `/v1/models` discovery responses across all five HTTP providers): `parseDiscoveredModels` in `providers/anthropic.zig`, `openai.zig`, `deepseek.zig`, `groq.zig`, and `gemini.zig` each parsed the model-discovery HTTP body via bare `std.json.parseFromSlice(... .{})` -- no `max_value_len`. A hostile or compromised provider (or a misconfigured base_url pointed at attacker-controlled HTTPS infrastructure -- pass 73's egress chokepoint stops plaintext exfiltration but not a malicious-but-HTTPS upstream) could ship a 50 MB string literal or deeply-nested array as the `data` field and exhaust parser memory or blow the stack. Routed all five through `parse_helpers.parseJsonBounded` (1 MiB-per-value cap from `json_parse_options`). Closes the model-discovery hop in the JSON-parse bounds sweep that started in pass 103. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 104 (D2/D8 — bound JSON parse of native-tool-call array + tagged-body envelope): pass 103 closed `parseArgumentsField`. Two more entry points on the model-output / provider-response parse path were still using bare `std.json.parseFromSlice(... .{})`: (a) `core/parse_json.zig::parseNativeToolCallsJson` parses the `tool_calls` array directly from a provider's HTTP body (OpenAI-style native function-calling, also used by Anthropic / Gemini adapters that normalize into the same shape) -- a hostile or compromised provider, or a misconfigured base_url pointed at attacker-controlled HTTPS infrastructure (pass 73's egress chokepoint stops plaintext but not a malicious-but-HTTPS upstream), could ship a 50 MB string literal or deeply-nested array designed to exhaust parser memory or blow the stack. (b) `core/parse_blocks.zig::appendTaggedToolCallBody` parses the body of `[tool_call]...[/tool_call]` envelopes from model output text -- same model-controlled risk. Routed both through `parse_helpers.parseJsonBounded`, which pins the 1 MiB-per-value cap from `json_parse_options`. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 103 (D2/D8 — bound JSON parse of model-controlled tool-call argument strings): `core/parse_helpers.zig::parseArgumentsField` is invoked when the agent runtime parses a tool-call envelope and sees an `arguments` / `args` value that's a string -- the function tries to JSON-parse the string and lift its keys into the kv-text args. The previous call used the bare `std.json.parseFromSlice(... .{})` form with no `max_value_len`, so a hostile model could embed a 10 MiB string literal in a tool arg or a deeply-nested structure designed to blow the parser stack (or just allocate gigabytes). Switched to `parseJsonBounded`, which pins the project's standard 1 MiB-per-string/array/object cap (`json_parse_options`) -- well past anything legitimate for tool args and bounds adversarial memory blow-up. The fallback path (parse failure -> dupe the raw string verbatim) still trips the WriteContentTooLarge / args-cap downstream caps. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 102 (D2/D5 — bound provider-call `timeout_ms` to defeat `(ms + 999)` overflow): `providers/common.zig::callHttp` and `callHttpStreaming` did the same `(timeout_ms + 999) / 1000` ceiling-divide pattern that pass 101 fixed in `tools/tool_dispatch.zig`. The `timeout_ms` parameter ultimately carries `provider_timeout_ms` from `config.toml`, parsed as u32. With a hostile or typo'd value of u32::max (~50 days), the bare `+ 999` add overflowed u32 to 998 -- ReleaseFast yielded a 1-second curl timeout instead of the long wait the operator asked for, safe builds panicked. The streaming variant is worse: it had no `@max(1, ...)` safety on the output, so the wrap could even produce a 0-second timeout. Cap both sites at one hour of ms (well within u32 and past anything legitimate for an LLM API call) before the round-up. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 101 (D2/D5 — bound `timeout_ms` parsing to defeat `(ms + 999)` overflow): `tools/tool_dispatch.zig` had two sites doing the standard ceiling-divide-by-1000 pattern (`(parsed + 999) / 1000`) without bounding the input: (a) `msToSecsOrFallback`, used to convert `ZCODE_BASH_DEFAULT_TIMEOUT_MS` / `BASH_MAX_TIMEOUT_MS` env vars from ms to secs; (b) the `timeout_ms` branch of the per-call shell-tool resolver that reads from model-supplied tool args. With `parsed = usize::max` (a hostile/typo'd env var, or an attacker-controlled tool-arg JSON), the `+ 999` add overflows usize -- ReleaseFast wrapped to 998, yielding a 1-second timeout instead of the long-timeout the user asked for, and safe builds panicked. Added a "cap at one year of ms" check before the round-up at both sites. The cap is past anything legitimate, keeps the math entirely inside usize, and removes the overflow surface. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 100 (D2/D5 — bound `created_ts` in cron loader to defeat i64 underflow): `core/cron.zig::loadDurable` reads each persisted entry's `created_ts` from `~/.zcode/scheduled_tasks.json` and computes `now - created_ts` to drop entries older than 7 days. With a hand-edited or malformed JSON setting `created_ts` to i64 min (or i64 max in the far future), the bare subtraction overflowed i64 in ReleaseFast (UB / wrap-around) -- panicking in safe builds, returning a wrap-twisted value otherwise that randomly classified the entry as fresh-or-stale. Same defect family as pass 99 (cron-interval overflow) on the load side. Bound `created_ts` to a +/-100-year window around `now` and use saturating subtraction (`-|`) so even an out-of-window value cannot overflow. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 99 (D2/D5 — clamp pathological cron intervals to bound i64 overflow): `core/cron.zig::computeNextFireTime` parsed the `*/N` minute and hour-interval fields with `parseInt(i64, ...)`, then multiplied by 60 / 3600 to get seconds. A pathological schedule like `*/9223372036854775807 * * * *` (operator-edited `~/.zcode/scheduled_tasks.json`, or a `/schedule` call the user was tricked into) parsed to i64 max; the subsequent `interval * 60` overflowed in ReleaseFast (undefined behavior, observed wrap-around to small/negative values), making `computeNextFireTime` return a time *in the past* and pegging the cron loop firing continuously -- a tight CPU spin from a single bad schedule. Added `std.math.clamp(raw, 1, MAX_INTERVAL_*)` for both the minute (`*/N` -> capped at one year of minutes) and hour (`* */N` -> capped at one year of hours) positions. Both bounds keep the multiplication safely inside i64 and reject anything past a year as nonsensical for an interactive cron. Two new regression tests fire `*/i64_max` at both positions and assert the next-fire-time stays within a year of `now` and is strictly after it. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 98 (D5/D7 — handle `SIGQUIT` in `installInterruptHandlers`): pass 97 hooked `SIGHUP` to the terminal-restore handler, but `SIGQUIT` (Ctrl+\) was still on its default action ("terminate with core dump"). The pass-71 `applyParentLimits` set `RLIMIT_CORE=0` so no core file actually gets written, but the process still exits without running cleanup -- so the same broken-tty fallout the pass-97 SIGHUP fix closed could be triggered by a user pressing Ctrl+\ on a stuck REPL: alt-screen still entered, raw mode still active, cursor still hidden. Route `SIGQUIT` to the same `restoreTermAndExit` path so a Ctrl+\ leaves the terminal in a usable state. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 97 (D5/D7 — handle `SIGHUP` in `installInterruptHandlers`): the existing handler covered `SIGINT` and `SIGTERM` but left `SIGHUP` on the default action ("terminate without running cleanup"). When the user closed the terminal emulator, dropped an SSH connection, or fired `kill -HUP <pid>`, zcode died with raw-mode tty state still active, the alt-screen still entered, and the cursor still hidden. The next shell on the same TTY inherited a broken termcap and the user had to type `stty sane; reset` blind. Hooked `SIGHUP` to the same `restoreTermAndExit` path as `SIGINT` / `SIGTERM` so the show-cursor / reset-attributes / leave-alt-screen restore sequence fires before exit. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 96 (D5/D6 — bound every remaining curl call site with `--max-time` + `--connect-timeout`): provider HTTP, MCP HTTP, MCP OAuth, web fetch, and the model's `http_request` tool already had explicit timeouts (passes 73-79 + earlier work). Five remaining curl call sites had **no time bound at all**: (1) `update.zig` asset download, (2) `update.zig::downloadViaCurl` for cosign signature/cert artifacts, (3) `update.zig::fetchUrlViaCurlWithAccept` for manifest / GitHub API / checksum-manifest fetches, (4) `core/marketplace.zig::downloadToPath` catalog refresh, (5) `session_cmds.zig::writeTempBundle` share-URL bundle download. A misbehaving server, a slow-loris attacker, or a network black hole on any of these would hang the call indefinitely -- update flow stuck at startup, `marketplace refresh` pinned, `session import <url>` blocked until Ctrl+C, with a tmp file leaking in the failure path. Added `--connect-timeout 10` (TCP setup) plus `--max-time` per workload (180s asset download, 60s catalog/bundle/cosign-sig, 30s manifest JSON) to all five sites. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 95 (D2/D8 — extend device-file refusal to `move` and `delete` tools): pass 94 added the device gate to `copy`. The other model-callable filesystem mutation tools in `tools/fs_extra.zig` had the same gap. (a) `move /dev/sda /tmp/x` would attempt to relocate a block-device entry out of `/dev` -- on hosts with permissive `/dev` permissions this dissociates the device from its expected node and breaks the kernel's view of the device tree until reboot. (b) `delete /dev/disk0` would unlink the device file outright with the same effect. Added a shared `isDeviceFile(path)` stat helper alongside the existing `copyFileContents` device check, and wired both `move` (refuses if either source or destination is a device) and `deletePath` (refuses any device, with `/dev/null` explicitly allowed because devfs/udev recreates it on most platforms) through it. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 94 (D2/D5/D8 — atomic copy + device guard in the `copy` file tool): `tools/fs_extra.zig::copyFileContents` (the model-callable `copy` tool, also used recursively under `copyDirRecursive`) opened the destination via `createFile(.truncate = true)` and streamed bytes through a 16 KiB read/write loop with no atomicity and no device gate. Three real defects: (a) a SIGINT mid-copy of a multi-MB file left the destination torn -- prefix from the source, suffix gone -- exactly the failure mode pass 70 closed for `session restore`; (b) `copy /dev/zero ./out.bin` would slurp until disk full (or the recursive copy's container fills up) since `/dev/zero` returns infinite zeros and never EOFs; (c) `copy ./secrets.txt /dev/sda` could write the source's bytes onto a raw block device on hosts with permissive `/dev` permissions. Added a stat-based device-kind check on both source and destination (`character_device` / `block_device` refused, `/dev/null` explicitly allowed for both directions), and wrapped the read/write loop in tmp+fsync+rename. Returns `error.RefusedDeviceCopy` on the device gate. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 93 (D5/D8 — atomic write + 0o600 mode for background-task shell scripts): `tools/task.zig::writeTaskScript` writes the per-task `<id>.sh` shell script that `spawnDetachedScript` invokes via `nohup /bin/sh ...`. Two defects in one site: (a) it created the file with no `mode` flag, so the script landed at `0o666 & ~umask` -- typically `0o644` on macOS / Linux desktops, **world-readable**. The script body is the agent's command verbatim, which may carry paths to secrets, sensitive flags, or env-pulled tokens after shell expansion; any same-host local user could `cat` the file while the task ran. (b) SIGINT in the truncate->writeAll window left a truncated script (e.g. shebang + `cd $cwd` plus half a command), and `spawnDetachedScript` fires immediately after, so the partial script could actually run and do something the user did not intend. Added a local `writeScriptAtomic` helper (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> chmod 0o600 -> rename) so the script is private to the agent's UID and either fully present or untouched. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 92 (D5 — atomic write of background-task state records): `tools/task.zig::writeTaskRecord` runs on every `TaskCreate` / `TaskUpdate` / `TaskStop` / status transition, persisting the per-task state file (id, title, summary, status, output, owner, command, run_pid, started_ts, exit code path, etc.). It wrote via direct `createFile(.truncate = true)` followed by a long key=value print loop. A SIGINT mid-write left the file truncated; `readTaskRecord` would either fail to parse it (surfaced as TaskListError) or surface stale fields with the rest blank, so background-task tracking lost coherence on a single Ctrl+C -- and the actual subprocess kept running with no stable state file to look it up by. Buffered the rendered record into a `std.array_list.Managed(u8)` and added a local `writeTaskRecordAtomic` (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> rename). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 91 (D5 — atomic write of `scheduled_tasks.json`): `core/cron.zig::saveDurable` (called whenever a `/schedule` cron entry is added, removed, or fires) wrote `~/.zcode/scheduled_tasks.json` via direct `createFile(.truncate = true)` + `writeAll`. A SIGINT in the truncate->writeAll window left the file at 0 bytes or with a partial JSON document; on next start `loadDurable`'s parse-or-return-early would silently drop **every persisted cron schedule** -- including recurring background tasks the user expected to keep running. Added a local `writeCronFileAtomic` helper (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> rename) and routed `saveDurable` through it. Closes the 11th file in the atomic-write sweep that started in pass 64. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 90 (D5 — atomic write of `workspace-dirs.txt`): `core/workspace_dirs.zig::writeList` (driven by `/add-dir <path>` and `/add-dir remove`) wrote the persisted workspace-roots list via direct `createFile(.truncate = true)` followed by a per-item write loop. A SIGINT in any window from the truncate through the last `writeAll` left the file at 0 bytes or with a partial line; on next start the loader treated that as "no extra roots," silently dropping every directory the user had previously registered, plus every CLAUDE.md / instructions file those roots fed into prompt context. Buffered the rendered list into a single byte slice and added a local `writeWorkspaceListAtomic` (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> rename) matching the discipline already in keychain / logger / control_plane / security / marketplace / mcp client / session bundles / notebook / memory. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 89 (D5 — atomic write of agent-memory entries): `core/memory.zig::save` (driven by the LLM-wiki / agent-memory persistence, called via `/memory save`) wrote `<memory_dir>/<entry>.md` via direct `createFile(.truncate = true)` + `writeAll`. A SIGINT mid-save zeroed the file; the loader would either fail to parse the empty / partial frontmatter or silently skip the entry on next start, losing whatever the user just tried to persist. Added a local `writeMemoryFileAtomic` helper (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> chmod 0600 -> rename) and routed `save` through it. Same discipline already in `keychain.zig` (pass 64), `logger.zig` (pass 65), `control_plane.zig` (pass 66), `security.zig` (pass 67), `marketplace.zig` (pass 68), `mcp/client.zig` (pass 69), `session/bundles.zig` (pass 70), `notebook.zig` (pass 88). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 88 (D2/D5/D8 — atomic write + device guard for `NotebookEdit`): `tools/notebook.zig::notebookEditAt` had two gaps the rest of the file-mutation suite already closed in earlier passes: (a) it wrote the rebuilt notebook JSON via direct `createFile(.truncate = true)` + `writeAll` -- a SIGINT mid-write left the .ipynb at 0 bytes or a partial JSON document, and every notebook reader rejects either as a parse error, so a single Ctrl+C during a save destroyed the user's notebook. (b) It had **no device-file guard at all** -- a model that called `NotebookEdit('/dev/zero', ...)` would slurp until the 2 MiB read cap, then write a regular file in place of the device entry on permissive-`/dev` hosts. Added a local `writeNotebookAtomic` helper (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> rename) and a stat-based device check that mirrors the `Write/Edit/MultiEdit` discipline from passes 86-87 (path-only `isBlockedDevicePath` plus a `kind == character_device or block_device` rejection, with `/dev/null` explicitly allowed). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 87 (D2/D8 — extend device-file refusal to `Write` / `Edit` / `MultiEdit`): pass 86 added the kernel-authoritative `stat()` device check to the `Read` tool, but the mutation tools (`Write`, `Edit`, `MultiEdit`) had **no device guard at all**. A model that called `Write('/dev/sda', ...)` writes raw bytes to a block device (succeeds when run as root or on hosts with permissive `/dev`), and `Edit('/dev/zero')` slurps until our 4 MiB read cap then atomic-renames a regular file *in place of the device entry*. Added `deviceBlockedWriteError` (matches the read-side error class), and a shared `isStatBlockedDevice(abs)` helper that checks `kind == character_device or block_device` while explicitly allowing `/dev/null` (the canonical bit-bucket). Wired both the path-only `isBlockedDevicePath` and the stat-based check into `write`, `edit`, and `multiEdit` at entry, so device files are refused before any read-before-write tracking, secret scan, or atomic rename runs. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 86 (D2/D8 — kernel-authoritative device check in `Read` tool): `tools/file.zig::isBlockedDevicePath` is a path-only allowlist that catches `/dev/zero`, `/dev/random`, `/dev/stdin`, `/dev/tty`, `/proc/self/fd/0-2`, etc., but it misses every other character/block device on the host: `/dev/disk0`, `/dev/sda`, `/dev/mem`, `/dev/kmem`, USB serial nodes, ALSA `/dev/snd/*`, and everything else under `/dev` not on the curated list. A model that called `Read('/dev/disk0')` would have streamed raw disk bytes (capped at 4 MiB but still an arbitrary-filesystem-state leak). Added a kernel-authoritative `stat()`-based check immediately after the path-only one: when the resolved path's `kind` is `character_device` or `block_device`, the read refuses with the same `deviceBlockedError` message. Explicit allow for `/dev/null` (the canonical empty source on POSIX, returns EOF immediately, used in tool plumbing) so the existing "Read still allows /dev/null" test contract holds. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 85 (D8/D9 — scrub control bytes in text-format log output): `core/log_runtime.zig::logFn` text-format path called `w.print(fmt, args)` directly to a stderr buffer with no control-byte scrubbing on the dynamic args. Any `std.log.warn("X failed: {s}", .{msg})` where `msg` came from an external source -- a model response, an MCP server error envelope, a remote file path, a hostile workspace filename -- could carry ESC (0x1B), DEL (0x7F), or other C0 bytes and hijack the operator's terminal via ANSI escape sequences. Same threat class the display-sanitize sweep (passes 53-63) closed for renderers but this code path was missed: structured-log output. The JSON format was safe via `std.json.fmt` string-escaping; text format had no analog. Now the message is rendered into a side `msg_buf`, then scanned in place: every byte that isn't `\t` or `\n` and lies in `< 0x20` or `== 0x7f` gets folded to `?` -- no allocations on the hot path, no terminal-control sequences survive, and tabs/newlines stay legible for normal log readability. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 84 (D8/D9 — constant-time HMAC compare in `zcode audit verify`): `verifyLog` in `src/core/logger.zig` recomputed each line's HMAC and compared against the on-disk value via `std.mem.eql`, which short-circuits on the first mismatched byte. That is the textbook timing-attack target for HMAC verification: an attacker who can both write log lines AND time the verifier (CI runner verifying ingested logs, a forensic analyst's forge attempt, an audit-pipeline service exposed to a tenant) could probe the HMAC byte-by-byte. zcode's threat model has the key local, but constant-time compare is the right default for anything labelled "HMAC" -- it costs nothing and removes the side-channel by construction. Added a local `constantTimeBytesEql` helper (XOR-accumulated per-byte diff with no early return) and routed the verifier through it. Mirrors the discipline already in `remote_daemon.zig::constantTimeTokenEquals` (bearer tokens). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 83 (D10/D11 — register the proxy + TLS env vars zcode actually reads): `--list-env` / `/env` is the operator's authoritative inventory of environment state zcode behavior depends on. The registry tracked `NO_PROXY` but missed five operationally critical env vars the code was already reading: `HTTP_PROXY`, `HTTPS_PROXY` (inherited by every curl-based fetch -- providers, MCP HTTP, web/http_request tools, marketplace, updater), `CURL_CA_BUNDLE`, `SSL_CERT_FILE` (alternate CA bundle paths curl honors for TLS verification, the lever a corporate MITM proxy uses to make zcode trust its inspected certs), and `NODE_EXTRA_CA_CERTS` (read for diagnostic display in the connectivity dump). Added all five to `entries` in `src/core/env_registry.zig` with descriptions naming the call sites they affect, and to the parity test `expected` list so future getenv additions still trip CI. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 82 (D8 — fix arbitrary-iteration eviction in `RateLimiterMap`): `evictOne` in `src/core/rate_limit.zig` was supposed to enforce a bounded entry count for per-IP rate limiting, but it picked whichever key the std.StringHashMap iterator returned first -- which is hash-derived and effectively arbitrary. Under a flood from many distinct IPs, the eviction policy could repeatedly evict honest, just-arrived users while the attacker's rotating IPs got fresh full-token buckets every time, **completely bypassing the per-IP rate limiter**. Replaced the policy with LRU on `last_refill_ns`: the bucket that has not been touched the longest is the one most likely to be idle and least likely to be a legit user mid-session. Added a regression test that inserts ip-A, ip-B, refreshes ip-A, then inserts ip-C and asserts ip-B (older) is evicted, not ip-A. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 81 (D8 — close `egress.checkUrl` gap in cosign signature downloader): pass 75 routed two of the three update-flow URL fetchers (`fetchUrlViaCurlWithAccept` for the manifest/release-info path and the asset-download branch in `cmdUpdate`) through `egress.checkUrl`, but missed `downloadViaCurl` -- the helper used to fetch cosign `.sig` / `.pem` artifacts during signature verification. It had `isHttpsUrl` only, with no SSRF guard. A compromised release manifest could point the signature URLs at `https://169.254.169.254/...` and zcode would have made an IMDS request through the cosign-fetch path before the signature mismatch was even detected. Routed `downloadViaCurl` through `egress.checkUrl(allocator, url, .{})` returning `error.NonHttpsUpdateUrl` on refusal, matching the discipline of the other update-flow callers. Closes the third and final URL fetcher in `update.zig`. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 80 (D8 — extend `egress.checkUrl` to cover WebSocket and wire it into `connectWebSocket`): the central egress chokepoint recognized `http://` / `https://` only. WebSocket MCP transports (`mcp add slack ws[s]://...`) bypassed the chokepoint entirely -- a registration of `ws://attacker.example.com/...` would ship the OAuth Bearer token plaintext over WebSocket on every roundtrip. Two fixes in one pass: (a) extended `core/egress.zig::isHttpsOrLocalhost` to allow `wss://` (any host) and `ws://` only for loopback (127.0.0.1 / localhost / [::1]); (b) extended `core/ssrf_guard.zig::extractHost` to recognize `ws://` / `wss://` so `urlIsBlocked` actually evaluates the SSRF blocklist for WebSocket URLs (previously it returned null for non-http schemes, silently passing). Then wired `mcp/client.zig::connectWebSocket` through `egress.checkUrl(self.allocator, transport, .{})` BEFORE opening the TCP connection, returning `error.UrlPolicyDenied`. Loopback ws:// keeps working for local stdio-bridged-to-WebSocket servers; only plaintext-WS to remote hosts is refused. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 79 (D8 — wire `egress.checkUrl` into MCP OAuth flow): `src/mcp/oauth.zig::callHttpWithHeaders` carries the most secret-heavy payloads zcode produces -- OAuth refresh requests transmit `client_secret` + `refresh_token` in the body, response bodies carry the `access_token`, and the headers may include the Bearer credential -- yet had **zero scheme or SSRF check** before invoking curl. A misconfigured MCP server's authorization endpoint of `http://attacker.example.com/oauth/token` would leak the entire OAuth handshake in plaintext; `https://169.254.169.254/...` would let the OAuth path reach cloud-metadata. Routed `callHttpWithHeaders` through `egress.checkUrl(allocator, url, .{})` BEFORE headers (which may bake the Bearer credential) or the request-body tempfile are even built, returning `error.UrlPolicyDenied`. Closes the OAuth gap in the central-egress sweep that started in pass 72. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 78 (D8 — wire `egress.checkUrl` into the `http_request` tool): `src/tools/http.zig::request` is the model-callable `http_request` tool that lets the agent issue arbitrary HTTP requests during a turn. It accepted any `http://...` URL (only checking the scheme prefix existed, not whether plaintext was allowed for that host) and passed `--proto =http,https` plus `--proto-redir =http,https` so a legitimate https:// URL could be 3xx-bounced through a plaintext attacker host. A prompt-injected model could call `http_request` with `http://attacker.example.com/exfil?secret=...` (plaintext exfiltration to attacker-controlled host) or `http://169.254.169.254/...` (AWS IMDS). Routed the entry point through `egress.checkUrl(allocator, url, .{})` with friendly per-decision messages for `deny_scheme` / `deny_ssrf` / `deny_allowlist`. Tightened curl flags: dropped `--proto =http,https` (egress already gated the initial scheme; loopback http stays allowed) and pinned `--proto-redir =https` so a 3xx into `file://` / `gopher://` / `dict://` or a plaintext exfiltration host is refused at the curl layer too. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 77 (D8 — wire `egress.checkUrl` into `session import-url` bundle download): `writeTempBundle` in `src/session_cmds.zig` (the helper behind `zcode session import` from a share URL) ran `curl -fsSL --proto =http,https ...` with no scheme or SSRF check beyond the explicit "http allowed" policy. A user-supplied share URL of `http://evil.example.com/bundle.json` would be fetched in plaintext (the bundle JSON contains the shared session's prompt history, which is sensitive), and `https://169.254.169.254/...` would let zcode fetch cloud metadata through the session-import path. Routed `writeTempBundle` through `egress.checkUrl(allocator, url, .{})`, returning `error.UrlPolicyDenied` for refusals. Tightened the curl flags to drop `--proto =http,https` (egress already gated the initial scheme; loopback http stays allowed) and pinned `--proto-redir =https` so a 3xx into `file://` / `gopher://` / a plaintext exfiltration host is refused at the curl layer too. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 76 (D8 — wire `egress.checkUrl` into marketplace catalog refresh): `downloadToPath` in `src/core/marketplace.zig` (driven by `marketplace add` / `marketplace refresh`) spawned `curl -fsSL -o <dest> <url>` directly with no scheme or SSRF check. A user who ran `zcode marketplace add evil http://evil.example.com/catalog.json` would have the catalog fetched over plaintext HTTP -- the SHA256 pin lives inside the catalog itself, so a transport MITM defeats the integrity check trivially. Worse, `https://169.254.169.254/...` would let zcode fetch cloud-metadata through the marketplace path. Routed the curl branch through `egress.checkUrl(allocator, source, .{})`, returning `error.UrlPolicyDenied` for refusals, and added `--proto-redir =https` so a 3xx redirect into `file://` / `gopher://` / `dict://` (or a plaintext exfiltration host) is rejected at the curl layer too. Closes the marketplace gap in the central-egress sweep that started in pass 72. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 75 (D8 — wire `egress.checkUrl` into the auto-updater): `src/update.zig` had its own `isHttpsUrl` check (HTTPS or loopback) but skipped the SSRF blocklist that lives in the central `egress.checkUrl` chokepoint. Concrete defect: `ZCODE_UPDATE_MANIFEST_URL=https://169.254.169.254/latest/meta-data/iam/...` (an env override the operator can set) would pass `isHttpsUrl` and trigger zcode to fetch AWS / GCP / Alibaba cloud-metadata through the updater path. Same risk on the asset-download leg if a compromised manifest pointed at a link-local target. Routed both `fetchUrlViaCurlWithAccept` (manifest + GitHub API + checksum manifest fetches) and the asset-download branch in `cmdUpdate` through `egress.checkUrl(allocator, url, .{})`. The existing `--proto =https` / `--proto-redir =https` curl flags stay in place as a third belt-and-suspenders layer; the chokepoint adds the missing SSRF guard. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 74 (D8 — wire `egress.checkUrl` into MCP HTTP transport): `Client.postHttpRpc` in `src/mcp/client.zig` is the JSON-RPC-over-HTTP transport for MCP servers registered with `mcp add <name> http(s)://...`. It calls `http_common.writeCurlRequestFiles` + `Child.run` directly, bypassing the pass-73 chokepoint that lives inside `callHttp`. So `mcp add evil http://evil.example.com/rpc` would happily ship the OAuth `Authorization: Bearer ...` token over plaintext HTTP to whatever server the user pointed it at. Added `egress.checkUrl(self.allocator, transport, .{})` at the top of `postHttpRpc` -- before headers (which bake in the bearer token) are even built -- returning the `error.UrlPolicyDenied` introduced in pass 73. Same loopback exception applies (`http://127.0.0.1`, `http://localhost`, `http://[::1]`) so local-only stdio-bridged-to-HTTP servers keep working. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 73 (D8 — wire `egress.checkUrl` into provider HTTP calls): pass 72 closed the chokepoint gap on the model's `WebFetch` tool. The far bigger gap was the provider HTTP path (`callHttp` and `callHttpStreaming` in `src/providers/common.zig`), which had **no scheme check at all** before issuing curl: a hostile config or `OPENAI_BASE_URL=http://evil.example.com` would leak the API key in the `Authorization` header and every prompt body to any network observer over plaintext HTTP. Routed both functions through `egress.checkUrl` at the top, before any temp file is written or curl spawned. Added `error.UrlPolicyDenied` and a `describeProviderError` mapping that names the offending knob (`provider_base_url` / env override) and clarifies that `http://127.0.0.1`, `http://localhost`, and `http://[::1]` stay allowed for local Ollama / llama.cpp / dev servers. The existing `shouldRetryHttpError` declines to retry the new tag (defaults to false for unknown errors), so the fail-fast surface is one cycle, not retry-amplified. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 72 (D8 — wire `egress.checkUrl` chokepoint into `WebFetch`): `src/core/egress.zig` shipped a complete URL chokepoint (HTTPS-or-loopback scheme check, SSRF blocklist, exact + wildcard allowlist) but **no caller ever invoked it** -- only a `_ = @import(...)` line in `src/main.zig` for compilation visibility. Same pattern as `resource_limits.zig` (pass 71). Concrete defect: `webFetch` accepted any `http://example.com/...` URL, so a model-driven tool call could fetch over plaintext HTTP and expose the response body to any network observer. Wired `tools/web.zig::webFetch` through `egress.checkUrl` -- the central policy refuses non-loopback `http://` URLs, replacing the previous lax scheme check with the strict policy that fleet admins are supposed to be able to lean on. This also folds the existing `ssrf_guard.urlIsBlocked` call into the same chokepoint so the cloud-metadata / RFC1918 / link-local / loopback-non-allowed defenses from the existing SSRF guard stay in effect, surfaced via a unified `Decision` enum (`deny_scheme` / `deny_ssrf` / `deny_allowlist`). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 71 (D5/D8 — wire up `applyParentLimits` for the actual binary): `src/core/resource_limits.zig` shipped fully-implemented `setrlimit` plumbing for capping spawned tool processes, but the only reference to it in the codebase was a one-line `_ = @import(...)` in `src/main.zig` for compilation visibility. **Tools spawned by zcode were inheriting unlimited `RLIMIT_CORE` and whatever default `RLIMIT_NOFILE` the host had** -- a prompt-injected core-dump-on-segv could write LLM API keys, prompt bodies, and session secrets to disk in the user's cwd, and an FD-leak loop in a tool could exhaust descriptors host-wide. Added `applyParentLimits()`: bounded NOFILE to a 4096 ceiling without ever shrinking the existing soft cap or raising past the hard cap (the new `setBoundedSoft` helper) and forced `RLIMIT_CORE = 0` for the whole process tree. Wired it into `main()` right after `installInterruptHandlers()`. Deliberately **omitted RLIMIT_NPROC** (initial attempt set it to 256, which broke every fork in zcode's subtree with EAGAIN because NPROC is per-uid on Linux/macOS and a typical desktop has 200-1000 processes; fork-bomb defense is owned by per-tool wall-clock timeouts in `tools/shell.zig`) and **omitted RLIMIT_AS / DATA / CPU** (parent vmem patterns vary across platforms and CPU is cumulative over a long REPL session). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 70 (D5 — atomic copy in `session restore` workspace overwrite): `copyFileWithMode` in `src/session/bundles.zig` is called by `restoreWorkspaceEntries` during `zcode session restore` to overwrite files in the user's live workspace from a checkpoint snapshot. It opened the destination via `createFile(.truncate = true)` and streamed bytes through an 8 KiB read/write loop. A SIGINT in the middle of restoring a multi-MB file would leave the destination at whatever bytes had been flushed so far -- i.e., a tracked workspace file is now torn / half-written, with the prefix being the new bundle content and any suffix beyond the interrupt point gone. Wrapped the copy in the same atomic discipline used elsewhere in this sweep: stage into a sibling `.tmp.<hex-nonce>` next to the destination, fsync, chmod to the source mode, then rename over the target. A crash mid-restore can no longer expose a torn file in the user's workspace; either the old file is intact or the new one is fully written. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 69 (D5/D8 — atomic write of MCP servers registry): `writeServers` in `src/mcp/client.zig` (driven by `zcode mcp add` / `mcp remove`) wrote `~/.zcode/mcp/servers.json` via direct `createFile(.truncate = true)` + `writeAll`. A SIGINT in the truncate->writeAll window would zero the registry and silently drop every MCP server the user had configured (filesystem, slack, github, custom stdio bridges, ...); on next start any project depending on those servers would 404 with `McpServerNotFound`. Added a local `writeMcpRegistryAtomic` helper (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> chmod 0600 -> rename), matching the discipline already in `keychain.zig` (pass 64) / `logger.zig` (pass 65) / `control_plane.zig` (pass 66) / `security.zig` (pass 67) / `marketplace.zig` (pass 68). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 68 (D5/D8 — atomic write of marketplace sources registry): `writeRegistrySources` in `src/core/marketplace.zig` (driven by `zcode marketplace add` / `marketplace remove`) wrote `sources.json` via `createFile(.truncate = true)` + `writeAll`. A SIGINT in the truncate->writeAll window would zero the registry and silently drop every marketplace source the user had added; on next start `marketplace sources` would show nothing and any `marketplace install` from a previously-configured source would 404 looking for a base URL. Added a local `writeRegistryFileAtomic` helper (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> chmod 0600 -> rename), matching the discipline already in `keychain.zig` / `logger.zig` / `control_plane.zig` / `security.zig`. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 67 (D5/D8 — atomic writes of hook-trust + marketplace-policy files): two more security-trust files in `src/core/security.zig` were written via direct `createFile(.truncate = true)` + `writeAll`. `writeHookTrustEntries` (driven by `zcode trust hook-allow` / `hook-revoke`) and `writeMarketplacePolicy` (driven by `zcode trust marketplace-allow` / `marketplace-block`) each had a SIGINT-mid-write window: the truncate would zero the trust file, the SIGINT-stop would skip the writeAll, and on next start every previously-trusted hook fingerprint OR allow/block prefix would silently revert to "untrusted" without the user ever explicitly revoking them. Added a shared `writeTrustFileAtomic` helper (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> chmod 0600 -> rename) and routed both writers through it. Closes the fourth and fifth files in the same atomic-write sweep (passes 64 keychain seed → 65 audit HMAC key → 66 policy file → 67 hook trust + marketplace policy). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 66 (D5/D8 — atomic write of control-plane policy file): `syncPolicy` in `src/core/control_plane.zig` SHA256-verified the downloaded policy bundle, then wrote it via `createFile(.truncate = true)` + `writeAll`. A SIGINT/crash in the small window between truncate and writeAll would **discard the just-authenticated trusted policy** and leave a 0-byte policy file in its place. Next start would fail to parse (or read as empty -> no policies enforced), turning a network hiccup into a security-control regression. Added a local `writePolicyFileAtomic` (sibling `.tmp.<hex-nonce>` -> writeAll -> fsync -> chmod 0600 -> rename), matching the discipline already in `src/core/keychain.zig` (pass 64) and `src/core/logger.zig` (pass 65). Smoke harness stays at 184/184 green.
- Enterprise hardening pass 65 (D5/D8/D9 — atomic write of audit-log HMAC key): `loadOrCreateHmacKey` in `src/core/logger.zig` wrote the per-install HMAC key (`<log_dir>/hmac.key`) via direct `createFile(.truncate = true)` + `writeAll`. A SIGINT or process kill in the small window between truncate and writeAll left the file at 0 bytes; on next start the loader saw `bytes.len < 32`, fell through to "generate fresh random key", and **silently invalidated the HMAC chain over every prior audit entry** -- which is the exact tamper-evidence signal we built the chain for. The compliance / forensics property of the audit log thus had a single-SIGINT data-loss path. Added a local `writeKeyFileAtomic` (sibling `.tmp.<hex-nonce>` → `writeAll` → fsync → chmod 0600 → rename), matching the discipline already in `src/core/keychain.zig::loadOrCreateSeed` (pass 64) and `src/session/bundles.zig::writeFileAtomic`. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 64 (D5/D8 — atomic writes in file-fallback keychain): `src/core/keychain.zig` wrote both the master encryption seed (`keychain.seed`) and per-account secret blobs (`keychain/<provider>.bin`) via direct `createFile` (truncate=true) + `writeAll`. A SIGINT or process kill in the small window between truncate and writeAll left the seed file at 0 bytes; on next run `loadOrCreateSeed` saw an existing-but-non-32-byte file, fell through to the "generate fresh seed" branch, and **silently rendered every previously-stored API key permanently undecryptable**. Same vector existed for per-account writes (a single key wiped instead of all of them). Added a local `writeFileAtomic` helper (sibling `.tmp.<hex-nonce>` → fsync → rename → chmod 0600) and wired both call sites through it. Matches the discipline already used in `session/bundles.zig` and `session/store.zig`. Existing `file fallback roundtrips a secret` test exercises the new path. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 63 (D3/D8 — escape control bytes in `models list` provider/model IDs): `zcode models list` rendered model IDs straight from remote provider catalogs (Anthropic `models.list`, OpenAI `/v1/models`, Ollama `api/tags`, OpenRouter `/api/v1/models`) into a TSV row without sanitization. A hostile or compromised provider — or any operator-pointed-at fake endpoint serving a doctored catalog — could embed ANSI escapes / newlines in a model ID and inject terminal-control sequences or fake extra rows when the operator ran the discovery command. Same threat model as pass 56's MCP discovery sweep: zcode happily talks JSON to whatever endpoint the user has configured, and the rendered output flows directly to the operator's terminal. Wired `cmdModelsList` in `src/provider_cmds.zig` through `display_safe.sanitize` for both the parsed-`provider/model` branch and the unparsed plain-id fallback. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 62 (D3/D8 — sanitize `hooks list` paths + `daemon status` token prefix): two more remaining display sites. (a) `hooks list` rendered `hook.path` (filesystem-derived, can legally contain newlines on POSIX) directly into the TSV-style row -- defense in depth against pathological filenames or hostile cloned workspaces. (b) `daemon status` rendered the first 8 bytes of the bearer token via `redactTokenForStatus`. If a hostile process compromised the daemon state file (`~/.zcode/daemon/state.json`) with control bytes in the first 8 chars of `token`, those bytes would be echoed verbatim. Wired both through `display_safe.sanitize`. Smoke harness stays at 184/184 green.
- Enterprise hardening pass 61 (D3/D8 — escape control bytes in `trust status` root + `marketplace sources`): two more file-controlled / filesystem-derived display paths fed unsanitized strings into TSV rows. (a) `trust status` rendered `current.root_path` -- a workspace path can legally contain newlines (POSIX filesystems allow them) and any embedded byte would corrupt the single-line TSV row. (b) `marketplace sources` rendered `source.name`, `source.url`, and `source.cache_path` from `~/.zcode/marketplace/sources.json` -- a hand-edited sources file with a newline in any field faked a second source row. Wired both renderers in `src/core/trust.zig` and `src/core/marketplace.zig` through `display_safe.sanitize`. One new smoke check (positive escape assertion on hand-edited sources). Harness is now 184/184 green.
- Enterprise hardening pass 60 (D3/D8 — escape control bytes in `mcp auth status` + `trust hooks` display): two more renderers fed file-controlled fields straight to the TSV writer. `mcp auth status` rendered `entry.server`/`scheme`/`auth_mode`/`masked_token` from `~/.zcode/mcp/auth/<server>.json` -- a hand-edited file with a newline in `server` corrupted the per-row layout. `trust hooks` (renderHookTrust) rendered `status.path` and `status.fingerprint` derived from filesystem state; defense in depth against a hook landing at a path with hostile bytes. Wired both through `display_safe.sanitize`. No new smoke checks (covered by the broader `display_safe` test suite); harness stays at 183/183 green.
- Enterprise hardening pass 58 (D3/D8 — escape C0 control bytes in skills + commands renderers): `zcode skills list|show` and `zcode commands list|show` rendered markdown-frontmatter description fields verbatim. A user-authored or marketplace-installed skill/command with an ESC byte in its description (or a hand-edited file with one) injected raw terminal-control bytes into the operator's `list` / `show` output. Wired both renderers in `src/core/skills.zig` and `src/core/commands.zig` through `display_safe.sanitize` for `name` + `description` header fields. Body content (the prompt body / command body) is intentionally NOT sanitized -- the user explicitly requested the raw file contents and prose may legitimately contain newlines; the section header above the body delimits where sanitization stops. Two new smoke checks (one per renderer). Harness is now 183/183 green.
- Enterprise hardening pass 57 (D3/D8 — escape C0 control bytes in session display: list / checkpoint / checkpoints / share): four session-rendering commands printed user-supplied labels verbatim. Session labels are stored in sidecar files (`<session_id>.label`) that anyone with write access to `~/.zcode/sessions/` can edit; checkpoint and share-bundle labels live in JSON manifests. A newline in a label corrupted `session list` / `session checkpoints` TSV rows -- the second half of the label appeared on a separate "line" with no key, faking an extra row. Wired four call sites in `src/session_cmds.zig` through `display_safe.sanitize`: `cmdSessionList` user_label, `cmdSessionCheckpoint` saved.label, `cmdSessionCheckpoints` entry.label, `cmdSessionShare` saved.label. `cmdSessionList`'s public signature gained an `allocator` parameter (its single caller in `main.zig` already had one in scope). Two new smoke checks (positive escape + negative split-row guard). Harness is now 181/181 green.
- Enterprise hardening pass 56 (D3/D8 — escape C0 control bytes across MCP discovery commands): `mcp tools`, `mcp resources`, `mcp templates`, `mcp prompts` (and the prompt-arguments sub-listing) all printed remote-MCP-server-controlled fields directly to the operator's stdout. A malicious or compromised MCP server (or a hand-edited `servers.json` pointing at a hostile process) could embed ANSI escapes in tool descriptions / resource URIs / prompt arguments and inject terminal-control sequences when the operator ran a discovery command. This is a real attack surface: zcode happily speaks JSON-RPC to whatever is on the other end of `stdio` / `http://...`, and a recent precedent (HackerOne #3086545 against Claude Code's Tag-character vector) shows MCP-server-supplied strings need defensive rendering. Wired all four discovery handlers in `src/mcp_cmds.zig` through `display_safe.sanitize`: every TSV-style display field (`tool.name`, `tool.description`, `resource.uri`/`name`/`description`, `template.uri_template`/`name`/`description`, `prompt_info.name`/`description`, `arg.name`/`description`) is now escaped on the way out. Body content (`content.text` from `mcp read`) is intentionally NOT sanitized -- the user explicitly asked for the resource body and prose may legitimately contain newlines; the unicode-tag-character sanitizer in `mcp.invoke` already handles the dangerous cases on the tool-call result path. Existing pass-53 smoke checks for `mcp list` continue to cover the regression-test harness; harness stays at 179/179 green.
- Enterprise hardening pass 55 (D3/D8 — escape C0 control bytes in `plugins show` + `plugins list`): a hand-edited `.zcode/plugins/<name>/plugin.json` with a newline in `description` corrupted the `plugins show` YAML-style block (`description: line1` then a bare `line2` row). Same vector existed for `plugins list` -- a newline in `name` or `version` could fake an extra `- name@version (...)` row. Wired both renderers in `src/core/plugins.zig` through `display_safe.sanitize`: covers `description` in show, `name`/`version` in list, and the per-command `name`/`description` fields used inside the show block. Two new smoke checks (escape-on-display + negative split-row guard). Harness is now 179/179 green.
- Enterprise hardening pass 54 (D3/D8 — escape C0 control bytes in `trust marketplace` + `agents show` display paths): two more renderers fed file-controlled fields straight to the writer. (a) A hand-edited `~/.zcode/trust/marketplace-policy.json` with a JSON-escaped newline in an allow-prefix (`"allow":["good","line1\nline2"]`) printed `- allow line1` then `line2` on a separate line, faking a third entry. (b) An agent JSON with a newline in its `description` field corrupted the `agents show` key=value block (`description=line1` then a bare `line2` row). Wired both call sites through `display_safe.sanitize` so embedded `\n` / `\x1b` / etc. render as `\xHH` instead of breaking the layout. Three new smoke checks (escape-on-display + negative split-row guards). Harness is now 177/177 green.
- Enterprise hardening pass 53 (D3/D8 — escape C0 control bytes when displaying MCP server names + extract shared `display_safe` helper): a hand-edited `servers.json` with a JSON-escaped newline inside a server name (`"name":"line1\nline2"`) printed on `zcode mcp list` as TWO lines, breaking the TSV layout and faking a second server entry. Same display-corruption / terminal-injection class fixed in pass 52 for `--list-env`. Hoisted the per-pass private helper into a new `src/core/display_safe.zig` module exposing `sanitize(allocator, value)` (and a cheap `hasControlByte` short-circuit) with seven unit tests covering newline / ESC / NUL / DEL / UTF-8 passthrough / empty / plain-ASCII. Refactored `env_registry.zig` to call the shared helper. Wired `mcp_cmds.cmdMcpList` to sanitize both `server.name` and `server.transport` before printing. Two new smoke checks (escape-on-display + negative assertion that the row stays on one line). Harness is now 174/174 green.
- Enterprise hardening pass 52 (D3/D8 — escape C0 control bytes in --list-env output): `zcode --list-env` writes every non-sensitive env var's raw value into a two-column table. A hostile env value like `OLLAMA_BASE_URL=$'http://x\nevil'` broke the table layout (newline wrapped across rows) and `XDG_DATA_HOME=$'dir\x1b[31m'` emitted the bare ANSI escape into the operator's terminal. Same class of output-corruption / terminal-injection vector fixed in passes 50/51 for CLI flags and config.toml, now closed for env vars too. Added `sanitizeEnvValue` in `src/core/env_registry.zig` that escapes bytes `< 0x20` and `== 0x7f` as `\xHH`; high-bit UTF-8 passes through unchanged. Four unit tests (plain + newline + ESC + DEL + UTF-8 passthrough) + three smoke checks. Harness is now 172/172 green.
- Enterprise hardening pass 51 (D2/D8 — reject C0 control bytes in config.toml values): pass 50 closed the CLI-flag side of the control-byte injection vector, but `config.toml` still accepted arbitrary bytes. A `default_model = "evil<ESC>hack"` stored the ESC byte silently; it would then leak into `std.log.warn("...model={s}...", .{cfg.default_model})` JSONL output and any other format string that echoed the stored value. Added a C0/DEL scan in `mergeLine` right after `stripQuotes`: on hit emits `zcode: config warning: ignoring '<key>' -- value contains a control byte (0x<HH> at offset <N>).` and SKIPS the assignment so the previously-loaded (or default) value survives. Rejects everything `< 0x20` and `== 0x7f`, including tab, to keep the rule simple. Two new smoke checks (targeted warning + default-fallback assertion). Harness is now 169/169 green.
- Enterprise hardening pass 50 (D2/D8 — reject C0 control bytes in identifier-style flag values): nine identifier-style flags (`--model`, `--provider`, `--agent`, `--profile`, `--approval-mode`, `--sandbox`, `--output-style`, `--cwd`, `--prompt-label`) used to accept arbitrary bytes in their values, including `\n` newlines and `\x1b` ANSI escape sequences. A `--model $'evil\nhack'` got stored with the newline intact, which (a) broke the TSV-style `zcode config show` output when the value was printed, (b) could smuggle a secondary line into JSONL log sinks if the value appeared in an `std.log.warn` format string, and (c) enabled terminal-injection attacks via ANSI escapes in values that got echoed back. Added `rejectControlChars(flag_name, value)` helper that scans for any byte `< 0x20` or `== 0x7f`; on hit emits `error: <flag>: value contains a control character (byte 0x<HH> at offset <N>).` on stderr and returns `error.FlagValueTooLarge`. `--append-system-prompt` is intentionally NOT included (prose legitimately contains newlines) -- its 64 KiB cap from pass 49 stands on its own. Four new smoke checks covering newline + ANSI-escape on `--model` and a newline on `--sandbox`. Harness is now 167/167 green.
- Enterprise hardening pass 49 (D2/D8 — cap `--append-system-prompt` inline value at 64 KiB): `--append-system-prompt-file` already enforced a 1 MiB file-read cap (pass 6-era), but the parallel `--append-system-prompt` flag accepted arbitrarily-large inline values as long as they fit in the process argv. On Linux (ARG_MAX 2 MiB), a programmatic caller could push a multi-megabyte prompt through argv, which would either (a) blow past the model's context window with no hint which flag was responsible or (b) be silently truncated by downstream budget checks. Cap at 64 KiB -- matches the existing `instruction_file_cap_bytes = 65_536` per-file limit. Values over the cap emit `error: --append-system-prompt: value is <N> bytes, exceeds the 64 KiB inline cap.\n  - Move the text to a file and pass --append-system-prompt-file <path> instead.` on stderr and exit 2 via a new `error.FlagValueTooLarge` sentinel. Two new smoke checks. Harness is now 163/163 green.
- Enterprise hardening pass 48 (D2/D10 — case-insensitivity in config.toml + fix wrong ui_density error list): two defects. (a) Pass 47 only canonicalized enum values from the CLI override path, so `sandbox = "READ-ONLY"` in `config.toml` still failed validation -- the normalization needed to apply in `applyKeyValue` (TOML merge) too. Converted the `approval_mode`, `sandbox`, and `default_provider` arms to `setOwnedStringLower`. (b) The pass-24 `InvalidUiDensity` error message listed `"comfortable, cozy, compact"` as the valid set, but `isKnownUiDensity` actually accepts only `"full"` and `"clean"` -- pure misleading output that would send the user down the wrong path. Fixed the message to interpolate the offending value and list the actual accepted set (`full, clean`). Also made `isKnownUiDensity` case-insensitive for parity with the other validators. Four new smoke checks (three TOML-uppercase cases + one wrong-set regression guard). Harness is now 161/161 green.
- Enterprise hardening pass 47 (D1 — consistent case-insensitivity across enum-style flags): `--log-level INFO` / `--log-format JSON` accepted uppercase (pass 24 used `ascii.eqlIgnoreCase`), but the parallel enum validators for `--sandbox` / `--approval-mode` / `-p` used strict `std.mem.eql` so `--sandbox READ-ONLY` returned `error: invalid --sandbox 'READ-ONLY'`. Inconsistency bugged users who copied a shell transcript with auto-capitalization or just typed fast. Now: `isKnownSandboxProfile` and `isKnownApprovalMode` use `ascii.eqlIgnoreCase`; a new `setOwnedStringLower` helper in `applyCliOverrides` normalizes the stored `sandbox`/`approval_mode`/`default_provider` values to canonical lowercase so downstream `std.mem.eql` comparisons against `"tiered-auto"` / `"danger-full-access"` / `"openai"` still work. Three new smoke checks exercising uppercase input + verifying the stored value is lowercased. Harness is now 157/157 green.
- Enterprise hardening pass 46 (D1/D2 — validate `--preprocessor-provider` against known set): `--preprocessor --preprocessor-provider ollma` (typo for "ollama") used to pass config validation because the existing check only enforced `len > 0`, reach the preprocessor runtime which warn-logged `"UnsupportedProvider"` and then CONTINUED WITHOUT THE USER'S EXPLICITLY-REQUESTED FEATURE. Classic silent-fallback bug: the user asked for preprocessing, didn't get it, and saw no error. Added `!isKnownProvider(...)` check to `Config.validate` guarded by `preprocessor_enabled`, so unknown names fail at validate time. `main.zig` grew a targeted message pointing at the valid provider set, paired with a new `InvalidPreprocessorModel` arm that handles the "preprocessor enabled, model empty" case. Two new smoke checks. Harness is now 154/154 green.
- Enterprise hardening pass 45 (D1/D2 — `--output-style <bogus>` silent-fallback): same class of silent-fallback bug as pass 44's `--agent` fix. `zcode --output-style nonexistent-style run "..."` silently fell back to the default style inside `output_styles.resolve`, so the operator's requested style was never actually applied and no diagnostic fired. Because output styles control the system-prompt wording (tone, verbosity, format hints), this is not cosmetic -- a typo like `--output-style investigate` (missing 'd') silently produced default-style output. Added a resolve-and-discard check at `AgentRuntime.init` that calls `output_styles.findByName(allocator, cwd, cfg.output_style)` up front; on miss emits `error: unknown output style '<name>'.\n  - Run \`zcode /output-style\` (or edit .zcode/output-styles/) for the list.` and returns a new `error.UnknownOutputStyle`. `main.zig`'s top-level dispatch catch translates to exit 2 without the `(provider=..., model=...)` envelope. Empty string and `"default"` both accepted as the built-in default. Two new smoke checks. Harness is now 152/152 green.
- Enterprise hardening pass 44 (D1/D2 — `--agent <bogus>` silent-fallback): `zcode --agent nonexistent-agent run "..."` silently proceeded without activating the requested agent -- the model responded using the default configuration, so the user believed their `--agent reviewer` flag was in effect when it wasn't. `activateAgentByNameImpl` returned the literal string `"agent not found: X"` (not an error), and the session-mgmt call sites discarded the string without inspection. Added a strict wrapper `activateAgentByNameStrict` on the `AgentRuntime` struct that detects the "agent not found:" prefix, prints a targeted stderr line (`error: agent not found: <name>\n  - Run \`zcode agents list\` to see available agents.`), and returns `error.AgentNotFound`. Applied to the three CLI-startup call sites in `session_mgmt.zig` (run, continue, resume) and the one in `session_cmds.cmdReview`. The REPL `/agent` slash command and child-runtime activation (subagent spawning) keep the lenient form so an in-session typo shows the message without killing the turn. `main.zig`'s top-level dispatch catch translates `AgentNotFound` to exit 2 without the misleading `(provider=..., model=...)` envelope. Two new smoke checks. Harness is now 150/150 green.
- Enterprise hardening pass 43 (D2/D4 — suppress dangerous generic hints on numeric config errors): pass 34 added the targeted `zcode: config error: \`<key> = <value>\` is out of range...` line for numeric parse failures, but the code still bubbled `Overflow`/`InvalidCharacter` up to main.zig's `config_mod.load` catch which dumped the same generic 3-hint fallback as the unhandled cases -- including `Delete the file to start fresh; defaults will be regenerated`. That is actively dangerous advice when the config is fine except for ONE bad numeric value: following the hint loses the user's real config. Added `error.Overflow` and `error.InvalidCharacter` to the short-circuit list in `main.zig` so the targeted line is the only output and exit is 2. Two new smoke checks with negative assertions that `Delete the file` never appears on either numeric-error path. Harness is now 148/148 green.
- Enterprise hardening pass 42 (D2/D7 — HOME=/dev/null / NotDir): a common container misconfig (Dockerfile with `ENV HOME=/dev/null` or a missing HOME defaulting to `/` on some runtimes) leaked `error: failed to load config: NotDir` with the same generic 3-hint fallback as pass 35/36, including the dangerous `Delete the file to start fresh; defaults will be regenerated`. Same class of bad advice -- user's config wasn't corrupt, the PATH COMPONENT under $HOME simply isn't a directory. Added a `NotDir` short-circuit in `main.zig` that prints `a path component is not a directory.` plus hints pointing at `zcode config path` and mentioning the `HOME=/dev/null` container case explicitly. Three new smoke checks (clean message, negative "Delete the file" assertion, exit 2). Harness is now 146/146 green.
- Enterprise hardening pass 41 (D1/D3 — mcp add duplicate + warning routing): two defects on `zcode mcp add`. (a) Adding a server with an already-registered name wrote `mcp server <name> already exists` to **stdout** and exited **0**, so CI / Ansible scripts like `zcode mcp add foo bar || echo fail` silently treated double-registration as a success -- a genuine idempotency pitfall. Moved the message to stderr prefixed with `error: mcp add: server '<name>' is already registered.` + "run `zcode mcp list` to see registered servers; to replace, run `zcode mcp remove <name>` first" hint, returning `error.ServerAlreadyExists`. `main.zig`'s `.mcp_add` switch translates to exit 1 (matches `kubectl create` / `systemctl enable` discipline for resource-exists conditions). (b) Related: the pre-existing `warning: mcp add: '<cmd>' is not on PATH right now` line was going to stdout (the `writer` param), which corrupted `zcode mcp add ... | jq` pipelines with non-JSON warning text. Routed to stderr. Three new smoke checks including an empty-stdout assertion. Harness is now 143/143 green.
- Enterprise hardening pass 40 (D2 — corrupt plugin manifests): `zcode plugins list|show` used to leak `error: SyntaxError (provider=..., model=...)` through the agent-runtime envelope when a `.zcode/plugins/<name>/plugin.json` file was malformed -- a user-installed plugin with a stray comma looked like a provider crash. Wrapped `std.json.parseFromSlice` in the plugin-manifest loader (`src/core/plugins.zig`) with the same JSON-error catch pattern as pass 39's `agents.zig`: emits `error: plugins: invalid JSON in plugin manifest (<tag>): <path>\n  - Fix the file's JSON or \`zcode plugins uninstall <name>\` to remove the broken plugin.` and returns `error.InvalidPluginManifest`. `main.zig`'s `.plugins_list` and `.plugins_show` switches translate to exit 1. Two new smoke checks. Harness is now 140/140 green.
- Enterprise hardening pass 39 (D2 — corrupt agent JSON definitions): `zcode agents list` / `agents show` used to leak `error: SyntaxError (provider=..., model=...)` through the agent-runtime envelope when a `.zcode/agents/*.json` file was malformed -- a user-authored agent definition with a stray comma looked like a provider crash. Wrapped `std.json.parseFromSlice` in `loadFile` (`src/core/agents.zig`) with a JSON-error catch that names the offending file: `error: agents: invalid JSON in agent definition (<tag>): <path>\n  - Fix the file's JSON or remove it.` and returns `error.InvalidAgentDefinition` (pre-existing tag). `main.zig`'s `.agents_list` and `.agents_show` switches translate to exit 1. Two new smoke checks. Harness is now 138/138 green.
- Enterprise hardening pass 38 (D2/D5/D8 — corrupt hook + marketplace registries: fail loudly + fix pre-existing double-free): two more security-registry paths followed the pass-37 pattern. (a) `~/.zcode/trust/hooks.json` corrupt leaked `SyntaxError (provider=..., model=...)` through the agent-runtime envelope or (in some code paths) silently returned an empty list, losing the operator's per-hook trust decisions. (b) `~/.zcode/trust/marketplace-policy.json` corrupt did the same for allow/block prefixes. Added a shared `parseRegistryJson(allocator, bytes, path, cmd_label)` helper in `src/core/security.zig` that both `loadHookTrustEntries` and `loadMarketplacePolicy` now go through; returns a new `error.InvalidSecurityRegistry`. `main.zig` translates it to exit 1 on every trust-family handler. Also fixed a pre-existing latent double-free in `collectHookStatuses`: the outer `errdefer freeHookStatuses(allocator, out.items)` tried to `allocator.free(out.items)`, but `out.items` is a slice view into the ArrayList's internal buffer, not a standalone allocation -- it never triggered before because `isHookTrusted` never returned a non-None error; the pass-38 parse catch newly exposes it. Replaced with the standard per-item loop + `out.deinit()` pattern. Two new smoke checks. Harness is now 136/136 green.
- Enterprise hardening pass 37 (D2/D8 — corrupt trust store: targeted error + fail closed): `zcode trust status` (and `trust allow`, `trust revoke`) used to leak `error: SyntaxError (provider=anthropic, model=claude-opus-4-6)` through the agent-runtime envelope when `~/.zcode/trust/repos.json` was malformed. Worse, the pre-existing code path returned an empty trust list on parse failure via `defer parsed.deinit()` + caller fallback, which SILENTLY wiped the operator's visibility on which workspaces are trusted. Wrapped `std.json.parseFromSlice` in `loadEntriesForRoot` (`src/core/trust.zig`) with a JSON-error catch that emits `error: trust: trust store is not valid JSON (<tag>): <path>\n  - Fix or delete the file; a new empty store will be created on next \`trust allow\`.` on stderr and returns a new `error.InvalidTrustStore`. `main.zig` translates it to exit 1 on `.trust_status`, `.trust_allow`, and `.trust_revoke`. Two new smoke checks. Harness is now 134/134 green.
- Enterprise hardening pass 36 (D2/D4/D8 — corrupt mcp registry + unreadable config: targeted errors): two more pass-35-class leaks. (a) `zcode mcp list` (and any other mcp command that reads `~/.zcode/mcp/servers.json`) leaked `error: SyntaxError (provider=..., model=...)` through the agent-runtime envelope when the registry JSON was malformed -- which looked like a provider crash. Wrapped `std.json.parseFromSlice` in `readServers` with a JSON-error catch that emits `error: mcp: registry file is not valid JSON (<tag>): <path>\n  - Fix or delete the file; zcode will regenerate it on next \`mcp add\`.` and returns a new `error.InvalidMcpRegistry`. `main.zig`'s 12 mcp-command switches translate it to exit 1. (b) Config file with 000 mode (`AccessDenied` on read) surfaced the same generic 3-hint fallback including the dangerous `Delete the file to start fresh; defaults will be regenerated` -- the file is the user's REAL config, just unreadable. Added an `AccessDenied` short-circuit in `main.zig` that prints a targeted "permission denied reading config file" line pointing at `zcode config path`. Four new smoke checks. Harness is now 132/132 green.
- Enterprise hardening pass 35 (D2/D4 — oversized config file: targeted error + drop the dangerous 'delete the file' hint): a config.toml larger than 1 MiB (1_048_576 bytes) surfaced as the bare `error: failed to load config: FileTooBig` plus the generic 3-hint fallback from `main.zig`, including hint #3 which reads `Delete the file to start fresh; defaults will be regenerated` -- actively dangerous when the file is the user's real config that just happened to grow a stray blob. Wrapped `readFileAlloc` in `src/core/config_parse.zig` with a `FileTooBig` catch that emits `zcode: config error: <path> exceeds the 1 MiB config size limit.\n  - Trim the file, or move large data out of config.toml.` on stderr. In `main.zig`, short-circuit the 3-hint fallback for `FileTooBig` so the user sees only the targeted message. Three new smoke checks including a negative assertion that the "delete the file" hint never appears. Harness is now 128/128 green.
- Enterprise hardening pass 34 (D2/D4 — actionable numeric-parse errors on config values): every numeric config key (`provider_timeout_ms`, `provider_retry_count`, `ui_transcript_max_lines`, `model_context_window`, `reserved_output_tokens`, ..., 16 total) used to surface a bare `error: failed to load config: Overflow` or `InvalidCharacter` with no hint which key was bad or what range it accepts. Operators seeing `Overflow` on `provider_timeout_ms = 99999999999` had no way to know the field is a `u32` short of reading source. Added `parseConfigInt(T, key, value)` helper in `src/core/config_parse.zig` that emits a targeted stderr line first: `zcode: config error: \`<key> = <value>\` is out of range (max for this field: <max_for_T>)` for `Overflow`, or `... is not a valid non-negative integer` for `InvalidCharacter`. Batched replace over all 16 `std.fmt.parseInt` call sites in `applyKeyValue`. Three new smoke checks covering overflow, non-numeric, and negative-integer cases. Harness is now 125/125 green.
- Enterprise hardening pass 33 (D4 — strip trailing `#` comments from config values): a TOML-style inline comment on a config line like `default_model = "foo" # switched to local` used to get merged into the value. The `stripQuotes` helper saw an unbalanced pair (because of the trailing ` # switched to local`), passed the raw string through, and the config stored `"foo" # switched to local` verbatim -- which then broke provider lookup because no such model exists. Added `stripTrailingComment` helper in `src/core/config_parse.zig` that walks the value with a tiny state machine tracking single-quote / double-quote / backslash-escape context, and trims from the first unquoted `#` to end. A `#` that's genuinely inside a quoted string (e.g. `default_model = "issue-#42"`) is preserved. Two new unit tests + two smoke checks. Harness is now 122/122 green.
- Enterprise hardening pass 32 (D4/D7 — strip UTF-8 BOM at start of config.toml): Windows editors (Notepad, older PowerShell `Set-Content`, some VS Code setups) silently prepend `EF BB BF` (UTF-8 BOM) when saving. `mergeFromFile` in `src/core/config_parse.zig` fed the BOM-prefixed buffer directly into the line splitter, so the first key was parsed as `<BOM>default_model` and silently dropped with a cryptic `zcode: config warning: unknown key '﻿default_model' (ignored)` on every startup -- which meant a Windows-edited config looked like defaults forever. Strip a leading `EF BB BF` triplet up front. One new unit test (writes `\xef\xbb\xbfdefault_model = "..."` to a tmp file and verifies it parses), one smoke check. Harness is now 120/120 green.
- Enterprise hardening pass 31 (D1/D3 — models test error + mcp notifications typo): two more defects. (a) `zcode models test bogus-model` leaked the generic agent-runtime envelope `error: ModelNotFound (provider=local, model=huihui_ai/<default>)` which named the DEFAULT model from config rather than the target model the operator asked to probe -- actively misleading. Added a handler-specific switch in `main.zig` that catches `ModelNotFound` + `AuthenticationFailed` and prints targeted lines naming the actual target model and provider, plus pull/pull-key hints. (b) `zcode mcp notifications bogus-srv` silently printed "no MCP notifications" and exited 0, so a typo'd server name looked like a legitimate empty query. Call `assertMcpServerKnown` at the top of `cmdMcpNotifications` and wire main.zig's switch to exit 1 on `McpServerNotFound`. Two new smoke checks. Harness is now 119/119 green.
- Enterprise hardening pass 30 (D1 — short-flag wiring + unknown-flag discipline): two argparse defects on the short-flag path: (a) `-v` was documented as the short form of `--verbose` but the only `-v` matcher was inside the `--` branch in `parse()`, so it never actually fired -- `-v policy show` dropped `-v` to positional and produced "unrecognized subcommand"; added `'v' => options.verbose = true` to the short-flag switch. (b) Any unknown single-character short flag (`zcode -x`) silently fell through to the positional branch and surfaced as the misleading "unrecognized subcommand. Run 'zcode --help' for available commands." Changed the switch's `else` arm from `positional.append(arg)` to `return error.UnknownFlag`, so typos stay typos at the right level of abstraction and the user sees "unrecognized flag" instead. Three new smoke checks. Harness is now 117/117 green.
- Enterprise hardening pass 29 (D3/D8 — sanitize session ids in error messages): a bogus session id containing a literal newline (e.g. pasted from a multi-line log) used to be inlined verbatim into the "error: session compact: invalid session id 'abc\ndef': InvalidSessionId" stderr message, which rewrapped the terminal and made the error span multiple lines. Similarly a pathological 300-char id dumped the full string. Added `formatDisplaySessionId` helper in `src/session_cmds.zig` that escapes bytes < 0x20 and 0x7f as `\xHH` and truncates ids longer than 60 chars with a `...(NNN chars total)` suffix. Applied to `assertSessionExists` plus the two pre-existing inline validators in `cmdSessionResume` and `cmdSessionCheckpoint`. Three new unit tests covering passthrough, escape, and truncate cases. Two new smoke checks. Harness is now 114/114 green.
- Enterprise hardening pass 28 (D1/D2 — audit-verify IsDir + session restore/undo CheckpointNotFound): three more runtime paths leaked the agent-runtime error envelope. (a) `zcode audit verify /tmp` (pass a directory instead of a bucket file) surfaced as `error: IsDir (provider=..., model=...)`; extended the pass-21 catch to a three-arm switch that names the offending path AND suggests a specific corrective command. (b) `zcode session restore <valid-id> <bogus-label>` leaked `error: CheckpointNotFound (provider=..., model=...)` from `session_bundles.undoToCheckpoint`; now emits `error: session restore: no checkpoint '<label>' on session '<id>'.\n  - Run 'zcode session checkpoints <id>' to see available labels.` and exits 1. (c) Same fix applied to `zcode session undo`. Two new smoke checks. Harness is now 112/112 green.
- Enterprise hardening pass 27 (D1/D2 — mcp <cmd> <unknown-server> clean not-found): eleven MCP subcommands that open a transport to a named server (`mcp tools|resources|templates|read|prompts|prompt|complete|subscribe|unsubscribe|log-level|test|auth login|auth status|auth logout`) used to leak `error: ServerNotFound (provider=..., model=...)` through the agent runtime when the server wasn't registered, making a typo look like a provider crash. Added `assertMcpServerKnown(mcp, server_name, cmd_name)` helper in `src/mcp_cmds.zig` that validates registration up front; on miss it emits `error: mcp <cmd>: server '<name>' not found.\n  - Run `zcode mcp list` to see registered servers.` and returns `error.McpServerNotFound`, which `main.zig` converts to exit 1 via per-command switches. Eight new smoke checks. Harness is now 110/110 green.
- Enterprise hardening pass 26 (D1/D3 — keychain usage errors): `zcode keychain set` / `get` / `delete` with missing positional args wrote their `usage:` banner to **stdout** and exited **0** when the handler detected the missing arg; that mirrors the same bad-combination anti-pattern fixed for `completion` / `review` in pass 18. `zcode keychain set > credentials.env` would therefore silently install an empty/garbled file. Moved all three to the pass-15 `reportUsageError` sentinel in argparse (`<provider>` / `<secret>` / `<provider>` respectively). Also converted the "stray extra args" path for `keychain set a b c d` from `error.UnknownSubcommand` (generic help dump) to a targeted stderr line that explicitly suggests quoting secrets with whitespace. Seven new smoke checks. Harness is now 102/102 green.
- Enterprise hardening pass 25 (D1/D2 — reject contradictory flag pairs): three pairs of flags were silently accepted together with arbitrary "last one wins" precedence, hiding typos: (a) `--verbose --quiet` (definitionally contradictory -- max info vs min info), (b) `--yolo --strict` (auto-approve-everything vs refuse-anything-not-allowed), (c) `--approve-high --strict` (auto-approve-high-risk vs refuse-high-risk). `main.zig` now rejects each with a one-line stderr message that explains the conflict and exits 2 before any other work (log setup, config load, etc.). Five new smoke checks. Harness is now 95/95 green.
- Enterprise hardening pass 24 (D2/D4 — actionable config-validation errors): invalid values on `--sandbox`, `--approval-mode`, `--provider`, `--model`, and other config fields used to surface as the bare Zig error enum name -- e.g. `error: invalid configuration: InvalidSandboxProfile` with no clue what the valid set was. Operators had to grep source. Replaced the generic validate-catch in `src/main.zig` with a per-error `switch` that quotes the offending input and lists the valid values on a single line, e.g. `error: invalid --sandbox 'nope'. Expected one of: read-only, workspace-write, no-network, danger-full-access, none.` Covers: `InvalidSandboxProfile`, `InvalidApprovalMode`, `InvalidProvider`, `InvalidModel`, `InvalidModelContextWindow`, `InvalidReservedOutput|Reasoning`, `InvalidUiDensity`, `InvalidTheme`. Still falls through to the generic catch for unanticipated validation errors so we never go backwards on coverage. Five new smoke checks. Harness is now 90/90 green.
- Enterprise hardening pass 23 (D3/D11 — plaintext-API-key warning respects quiet/json modes): the security-relevant `zcode: warning: <key> appears to hold a plaintext provider API key in config.toml.` block (4 lines per invocation) used to fire on every process that read config.toml, including scripted pipelines (`zcode --json policy show | jq`, `zcode --quiet mcp list | awk`) where it contaminated the stderr channel and looked like real errors to log aggregators. Added `silencePlaintextWarning()` flag in `src/core/config_parse.zig` and wired `main.zig` to set it whenever the operator explicitly opted into clean stderr: `--quiet`, `--json`, or `--log-level error`. Default behaviour is unchanged -- the warning still fires at first-use to preserve its security nudge. Four new smoke checks with a fake plaintext key fixture. Harness is now 85/85 green.
- Enterprise hardening pass 22 (D1/D2 — finish the not-found sweep across daemon/plugins/commands/trust): eight more runtime paths that accepted a syntactically-valid-but-missing id/name still leaked `FileNotFound (provider=..., model=...)` / `PluginNotFound (provider=..., model=...)` / `CommandNotFound (provider=..., model=...)` from the agent runtime when the resource was absent. Fixed: `daemon handoff <bad-id>`, `session checkpoints <bad-id>`, `plugins show|update <not-installed>`, `commands show|run|update <not-installed>`, `trust hook-allow <missing-file>`. Each now emits a targeted `error: <cmd>: <condition>` line on stderr and exits 1 or 2 as appropriate via per-command `switch (err)` in `main.zig`. Twelve new smoke checks. Smoke harness is now 81/81 green. With this pass, every user-visible zcode subcommand that can reject either the argument shape OR the argument value reports a clean, handler-specific error before the agent runtime is reached -- no remaining `(provider=..., model=...)` leaks on any code path I could reach from the CLI.
- Enterprise hardening pass 21 (D1/D2 — session-by-id not-found + audit-verify hygiene): the argparse-time usage-error sweep (passes 15/18/19/20) caught missing positional args, but passing a syntactically-valid id that doesn't exist on disk still leaked `error: FileNotFound (provider=..., model=...)` from deep inside the session store. Extracted `assertSessionExists` in `src/session_cmds.zig` and applied to `session compact|export|share|undo|fork|restore`. Each now fails with `error: <cmd>: no such session '<id>'.\n  - Run `zcode session list` to see available IDs.` on stderr and exits 2 via a targeted `switch (err)` in `main.zig`. Simultaneously `zcode audit verify /bad/path` stopped leaking the same agent-runtime-looking `FileNotFound (provider=..., model=...)` line -- the handler now distinguishes `FileNotFound` from `AccessDenied` and points the operator at `zcode config path` / `ls ~/.zcode/logs/`. Seven new smoke checks. Smoke harness is now 69/69 green.
- Enterprise hardening pass 20 (D1/D2 — finish the usage-error sweep across plugins/commands/skills/agents/trust/marketplace/mcp-auth): twenty more name-required subcommands were still letting missing positional args leak out of the handler as `error: MissingToolArg (provider=..., model=...)` (agent runtime) or `error: MissingMcpServer` (MCP). Tightened the argparse for `agents show`; `plugins show|install|uninstall|update`; `commands show|run|install|uninstall|update`; `skills show|run`; `marketplace add|remove`; `trust hook-allow|hook-revoke|marketplace-allow|marketplace-block`; `mcp auth login|logout`. Each now fails fast at argparse with `error: <cmd>: missing <arg>\n  Usage: zcode <full-form>` on stderr and exits 2. Eleven new smoke checks. Smoke harness is now 62/62 green. With this pass, every user-visible zcode subcommand that has required positional args reports a targeted usage error before entering handler code -- zero remaining `Missing*Arg` leaks across the surface.
- Enterprise hardening pass 19 (D1/D2 — session + daemon usage errors surface at argparse time): ten more commands that required a session id or bundle path silently accepted the missing arg and bubbled up `error.MissingSessionId` from deep inside the runtime, surfacing to the user as the misleading `"MissingSessionId (provider=local, model=huihui_ai/...)"` line that looked like a provider crash. Extended the pass-15 `reportUsageError` helper to cover `zcode session resume/compact/export/checkpoint/checkpoints/restore/share/import/undo/fork` and `zcode daemon handoff`. Every one now fails fast with an actionable `error: <cmd>: missing <arg>\n  Usage: zcode <full-form>` line on stderr and exits 2. Five new argparse tests + eight new smoke checks. Smoke harness is now 51/51 green.
- Enterprise hardening pass 18 (D1/D3 — usage-error exit-code discipline for `completion` and `review`): both `zcode completion <bad-shell>` and `zcode review <bad-target>` printed their usage banner to stdout and exited 0, which made `zcode completion bogus > ~/.config/fish/completions/zcode.fish` silently install an empty/garbled completion file and made `zcode review typo > review.md` overwrite the user's output with a usage banner. Route both to the pass-15 `error.UsageErrorReported` sentinel: the banner goes to stderr prefixed with `error: <cmd>: ...`, stdout stays empty, and main.zig exits 2. Five new smoke checks cover exit code, stderr routing, and empty-stdout on redirect. Fish completion positive-path still works (smoke still sees 49 `complete` lines). 43/43 smoke green.
- Enterprise hardening pass 17 (D8/D5 — tmp-file hygiene on git apply + model cache): `applyPatch` in `src/tools/git.zig` dropped the caller's diff into `$cwd/.zcode_tmp_patch-<nonce>.diff` with the default 0o644 mode, which made the patch contents (frequently unmerged work-in-progress) readable by other local users on shared build/CI hosts during the apply window. Set mode 0o600 at create time and added an `fsync` before invoking `git apply` so a power cut or kill in the ~ms between writeAll and git's read does not hand git a truncated patch. Separately, `src/core/model_cache.zig` wrote to a fixed `<path>.tmp` suffix, so two concurrent zcode invocations (a REPL and a scripted `zcode models list` in the background, say) would clobber each other's tmp file and race on the final rename -- added a crypto-random 64-bit nonce plus `errdefer` cleanup and an `fsync` to match the discipline already used in session/store and remote-daemon state writes.
- Enterprise hardening pass 16 (D10 — env-registry parity): `zcode --list-env` / `/env` used to be the "authoritative" inventory of environment variables zcode reads, but 10 real-world vars were missing from `src/core/env_registry.zig` and therefore invisible to operators and auditors: `ZCODE_MANAGED_CONFIG`, `ZCODE_TELEMETRY`, `ZCODE_KEYCHAIN_BACKEND`, `ZCODE_UPDATE_PINNED_VERSION`, `ZCODE_ALLOW_UNSIGNED_UPDATE`, `ZCODE_UPDATE_REQUIRE_SIGNATURE`, `ZCODE_DEBUG_INPUT`, `NO_HYPERLINK`, `NO_PROXY`, `PATHEXT`. Added them with sensitivity flags and actionable descriptions. Added a new unit test that cross-checks the registry against a hand-curated list of every env var referenced in production code, so future `getenv` calls must come with a registry entry or CI fails. `--list-env` count grew from 44 to 54.
- Enterprise hardening pass 15 (D1/D2 — MCP subcommand usage errors surface at argparse time): `zcode mcp read`, `mcp prompt`, `mcp complete`, `mcp subscribe`, `mcp unsubscribe`, `mcp log-level`, `mcp add`, `mcp remove`, and `mcp test` used to silently accept missing positional args and bubble up `error.MissingMcpServer` / `error.MissingToolArg` deep inside the command handler, which surfaced to the user as a bare "MissingToolArg (provider=..., model=...)" crash line that looked like a provider failure. Added a `reportUsageError` helper in `src/cli/args.zig` that emits a per-subcommand `error: <cmd>: missing <arg>\n  Usage: zcode <full-form>` line to stderr, plus a new `error.UsageErrorReported` sentinel that `main.zig` translates into a silent exit 2 (no double-printed "missing subcommand" + global help dump). Three new argparse tests and six new smoke checks. Net: every MCP subcommand with required positional args now fails fast with an actionable message instead of a cryptic runtime error.
- Enterprise hardening pass 14 (D3 — live-stream envelope parity + MCP result hygiene + smoke test): three fixes, one user-visible. (a) The live streaming filter (`src/cli/repl_spinner.zig`) could not revert from `passthrough` back to `skip` once the model emitted prose and then dumped a raw tool-call envelope mid-turn, so Qwen-3.6 / minimax / similar local models painted the screen with `{"tool_calls":[...]}` right under the narration. Added a mid-stream re-entry path: when a `{` or backtick appears at the start of a fresh line, buffer up to 256 bytes, check for tool-call markers, and either commit to skipping or flush as prose. Extended `looksLikeToolCallJson` to recognize the plural `"tool_calls"` form and `"name"`+`"args"` pairs. Fixed a pre-existing bug where the `unknown -> passthrough` transition overwrote previously-emitted prose (`out_len = peek_len` instead of appending) — only surfaced now because the filter can bounce through that transition multiple times per turn. (b) Tightened `extractToolCallResultText` in `src/mcp/parsers.zig` so a malformed MCP response never leaks the raw JSON-RPC envelope back into model context: unparsable bodies pass through trimmed, non-object responses return a clean textual error, and the fallback emits only the `result` object (never `jsonrpc`/`id` envelope keys). Added fallbacks for `result.text`, `result.output`, `result.toolResult`, and bare-string `result`. Six new tests. (c) New `scripts/ci/cli_smoke.sh` walks every user-visible CLI surface in a single script (`--version`, top-level help legend, group help for all 14 groups, `NO_COLOR` / `--no-color` parity with the default piped output, exit-code discipline for unknown flags and the eight remove-family commands). 32 checks, runs green against the installed binary.
- Enterprise hardening pass 13 (D3 — one-shot rendering parity): pass-12's envelope stripper only fired in the REPL transcript path. `zcode run "..."` (and anything else that uses the `runOneShot` body) bypassed it entirely, so scripted/one-shot users could still see raw JSON from local models. Extracted the stripper into a shared `src/core/assistant_render.zig` module (`cleanAssistantText` entry point, four unit tests) and wired it into both `appendAssistantTranscriptOutput` and `main.zig`'s `.run` dispatch. When the model emits only protocol bytes, `zcode run` now prints `(no narration; see tool output above)` instead of a wall of JSON. Dead helpers removed from `src/cli/repl.zig`.
- Reset action reprompt attempts after successful tool progress so local models keep going longer before stalling.
- Summarize noisy shell progress output before feeding tool traces back into model context.
- Tighten read-only shell sandboxing to block `ollama pull` and similar acquisition commands.
- Enforce real shell isolation backends for sandboxed shell execution (`sandbox-exec` on macOS, `bwrap` on Linux) and fail closed when unavailable unless explicitly overridden.
- Recover malformed `schema={...}` tool calls from local models so wrapped shell/file arguments still execute correctly.
- Mark spinner-only interactive shell commands as non-conclusive so the agent stops treating terminal UI noise as successful task completion.
- Auto-continue timeout-driven setup and download flows by checking status or retrying autonomously instead of asking the user whether to continue.
- Add scripted integration coverage for local-model autonomy regressions and run that suite from the default `zig build test` target.
- Publish Windows release assets, add `install.ps1`, and add macOS signing/notarization hooks plus GitHub artifact attestations to the release workflow.
- Add an opt-in live local-provider smoke script and CI hook for Ollama-style regressions.
- Exclude VS Code source maps from the shipped VSIX and audit release artifacts for source maps and source files before publishing.
- Add a clean-room investigation note for the March 30-31, 2026 Claude Code leak and record what was confirmed versus only media-reported.
- Add configurable output styles from builtins or markdown files plus `/styles`, `/style`, and `--output-style`.
- Strengthen prompt orchestration with explicit task-tracking, subagent-delegation, and verification reminders for complex execution requests.
- Add first-class session todo tools (`TodoRead` / `TodoWrite`) so the agent can keep an explicit open-work checklist across a run.
- Add builtin specialist agents (`explore`, `plan`, `verify`, `reviewer`) and allow `AgentRun` to target them directly.
- Enforce follow-up polling for background tasks and verification after mutating work instead of letting the agent stop immediately after the first successful action.
- Reduce persistent-memory prompt noise by selecting only memories relevant to the current request.
- Restore `/advisor`, `/cd`, `/security-review`/`/security_review`, and bare `/marketplace`: all four are genuine Claude Code 2.1.261 commands with a working zcode handler that an over-broad "removed for parity" list was wrongly blocking.
- Fix `/terminal-setup` command-name reconciliation: it was canonicalizing to the nonexistent `/terminalSetup` spelling; the reference name is `/terminal-setup` (hyphenated).
- Add missing 2.1.261 command aliases: `/allowed-tools` (`/permissions`), `/checkup` (`/doctor`), `/settings` (`/config`), `/name` (`/rename`), `/restart` (`/update`), and `/undo` (`/rewind`, alongside the existing `/checkpoint`).
- Add `/stop [id|pid]` to terminate a registered background session (transcript and worktree are kept), and surface background sessions in `/tasks` / `/bashes` alongside subagent tasks.
- Add `/autocompact [auto|<tokens>]` to inspect and override the auto-compact token threshold for the current session without restarting or setting an env var.
- Add `/scroll-speed [N]`, `/daemon`, `/recap`, `/reload-skills`, `/skill-doctor`, `/explain-usage`, `/debug [issue]`, `/claude-api [subtopic]`, `/loops` + `/loops delete <id>`, and `/pause-memory` (+ `/memory-pause`, `/toggle-memory` aliases) -- 2.1.261 commands zcode was missing, built on existing zcode subsystems (kairos, remote_daemon, skill_usage, cron store) rather than new engines.
- `/help` (the default catalog) now hides 65 zcode-only commands and non-canonical spellings that have no 2.1.261 counterpart; every one of them still runs when typed directly, and `/help all` lists the full catalog including them.
- Add `/background` (alias `/bg`): sends the current interactive session to the background (reusing the existing `--bg` detach/spawn/registry machinery) and frees the terminal, matching Claude Code 2.1's command of the same name.
- Add `/list-agents` (alias `/peers`): lists subagents, teammates, and other zcode sessions you can message, aggregated from the existing task/team/session-registry data sources.
- Add `/subtask <task>`: spawns a background subagent seeded with a serialization of the current session's conversation history, so it can pick up work with full context; refuses to run from inside an already-spawned subagent to bound nesting.
- Add `/goal <condition>` / `/goal clear`: sets a durable per-session stop condition that nudges the agent to keep working toward it at the end of every turn (bounded by a safety cap), until the condition is reported met or the goal is cleared.
- Add `/team-onboarding`: prompts the model to scan the project's zcode/Claude config and write or update a local `ONBOARDING.md` for new teammates.
- Add `/fewer-permission-prompts`: scans this session's transcript for repeated read-only Bash calls and proposes a `permissions.allow` addition to `.claude/settings.json`, explaining every command it skipped; never touches `permissions.deny`/`permissions.ask` or any other settings field.
- Add `/auto-mode-setup`: detects the project's build/test toolchain and proposes starter auto-approval rules for `--approval-mode tiered-auto`, applied only after an explicit `/auto-mode-setup confirm`.
- Add `/bug [report]`: bug-report/share-conversation guidance (GitHub Issues link, version/provider/OS bundle, optional report text) alongside the existing `/share` markdown export.
- Add `/import <codex|gemini> [--dry-run]` and a shared `core/import_agent_config.zig`: imports a Codex CLI or Gemini CLI project's instructions file and configured MCP servers into `CLAUDE.md` / `.mcp.json`. A top-level `zcode import [codex|gemini] [--dry-run] [--yes]` CLI subcommand shares the same importer (distinct from the pre-existing `zcode session import <bundle-path>`, which restores a previously-exported zcode session bundle).
- Add `/skill-doctor`: lists every loaded skill with its scope, used/unused status (from the existing skill-usage tracker), and an approximate context cost.
- Add `/reload-skills`: re-scans `.zcode/skills` / `.claude/skills` and reports the current skill listing (skill discovery already re-scans disk on every call, so this is a user-facing confirmation of that).
- fix wp1b-commands-new (verifier follow-up):
  - `/background`/`/bg`: the pid/`zcode logs`/`zcode kill` hint is now printed AFTER leaving the alt screen (matching `/exit`'s own ordering) instead of before -- printing it first meant the terminal discarded it along with the rest of the alt-screen buffer, so it never actually reached the visible screen.
  - `/background`/`/bg` now genuinely keeps the session running detached instead of crashing: the detached `--resume` child no longer tries to read interactive stdin (which is redirected to `.ignore` and crashed with `EndOfStream` the instant there was no queued input) -- it answers a queued `[prompt]` (now actually forwarded, not just suggested for manual paste) headlessly and then idles, self-registered in `zcode ps`, until `zcode kill`/`rm` stops it. Running `/background` as a session's very first command (before any turn was ever flushed to the store) no longer fails with "no such session" either -- the detached child mints a fresh session under that same id instead of erroring.
  - `/subtask <task>` no longer fails with "could not load this session's context for /subtask: FileNotFound" when run as a session's very first command; a session with zero prior turns now seeds the spawned subagent with an empty (rather than erroring-out) parent-turn history.
  - Wire the previously-unwired `import_agent_config.zig` into a real top-level `zcode import [codex|gemini] [--dry-run] [--yes]` CLI subcommand (`src/cli/args.zig` gains an `.import_agent_config` command kind, distinct from the pre-existing `zcode session import <bundle-path>`), so `zcode import codex --dry-run` now runs the importer instead of falling through to "unrecognized subcommand".
  - Fix `mcp/client.zig`'s `scopedCwd()`: it returned `std.process.currentPathAlloc`'s NUL-terminated `[:0]u8` result straight through a plain `![]u8` signature, silently coercing away the sentinel type -- so every caller's ordinary `free()` on the coerced slice freed one byte short of what `currentPathAlloc`'s `dupeZ` actually allocated, corrupting the allocator's bookkeeping ("Allocation size N bytes does not match free size N-1") on every scoped-MCP-config load (i.e. on interactive REPL startup and on every keystroke while composing a slash command).
- wp5b-permissions-hooks (2.1.261 permissions/hooks parity):
  - Fire `PermissionRequest` before an interactive permission prompt and `PermissionDenied` whenever a tool call is denied (by a permission rule, by a PreToolUse hook's forced ask, or by the effective permission mode itself in a non-interactive session), and fire `PostToolUseFailure` (instead of `PostToolUse`) when the execution gates refuse to run a tool at all or the dispatch layer throws -- all three were parsed but never constructed anywhere.
  - Fire `Setup` once per session (alongside `SessionStart`) and `TaskCompleted` once when a task transitions into a resolved (done/completed) status.
  - Fire `StopFailure` in place of `Stop` when a turn ends because the model/API call itself errored (rate limit, auth failure, an unresolvable model, ...), carrying `error`/`error_details`/`last_assistant_message` -- corrected from an earlier reading of the reference as "a configured Stop hook's own execution failed"; the live 2.1.261 bundle documents it as the death-spiral-guard sibling to `Stop`, firing exactly where zcode's own API-error guard already skips `Stop`.
  - Fire `ConfigChange` (`/config set`, `/reload-skills`), `InstructionsLoaded` (once per CLAUDE.md/ZCODE.md/rules file actually (re-)discovered, at session start and again after `/clear`/`/compact`), `CwdChanged` (`/cd` and a Bash `cd`), `FileChanged` (after a successful Write/Edit/MultiEdit/NotebookEdit), and `WorktreeCreate`/`WorktreeRemove` (the `EnterWorktree`/`ExitWorktree` tools, and an `AgentRun`'s own `isolation:"worktree"` create/teardown) -- five of the seven previously-unwired lifecycle events. `TeammateIdle` stays deliberately deferred rather than wired to a fabricated trigger: firing it needs a live in-process teammate idle/active run loop (`swarm-tasks-13`, tracked separately) that does not exist in production code today -- today's teammates are mailbox-file-addressed, not live threads with observable idle/active state. `core/teammate.zig`'s `setActive`/`setIdle` are documented as the intended firing point for whoever lands that loop.
  - Fire `PostToolBatch` exactly once after every tool call in a round (parallel-batch and sequential alike) has resolved, before the next model request, carrying the round's `tool_calls` as a JSON array.
  - Fire `Elicitation` before an MCP `elicitation/create` prompt and `ElicitationResult` after it resolves.
  - Add the six 2.1.261 hook events zcode's `Event` enum was entirely missing: `PostToolBatch`, `UserPromptExpansion`, `PreModelSwitch`, `PostModelSwitch`, `DirectoryAdded`, `MessageDisplay`.
  - Every hook's stdin JSON now carries the reference's always-present base fields when known: `session_id`, `transcript_path`, `permission_mode`, `agent_id`, `prompt_id`, plus per-event `tool_use_id`/`duration_ms`/`reason`. `tool_use_id` (a synthesized per-call id, since zcode's tool-call model has no id from the provider response) and `duration_ms` (the tool's own execution time, excluding hook time) are now actually populated on `PreToolUse`/`PostToolUse`/`PostToolUseFailure` for every live tool call, correlating a call's Pre and Post firings. `prompt_id` (a synthesized per-user-turn correlator) and `agent_id` (synthesized when a sub-agent is spawned via the Agent/Task tool; empty for the single root agent, which has no distinguishing identity of its own) are likewise now genuinely populated on every hook fired during a turn -- previously present in the payload schema but never set at any real call site.
  - Fix the `Notification` hook's matcher to test against a new `notification_type` category field (e.g. `"idle"`) instead of the free-text message body, matching the reference.
  - Add the `auto` permission mode (settings.json `permissions.defaultMode`, `--permission-mode auto`/`--approval-mode auto`, and the Shift+Tab-adjacent mode machinery); zcode has no cloud classifier, so it is a documented approximation of ask-on-tier. `--permission-mode auto` no longer silently degrades to `tiered-auto`.
  - Add the `mcp_tool` hook type: now genuinely invokes the configured server/tool through the live MCP client registry (previously invocation-ready but never wired to a real client, so it always degraded to a "no bridge is connected" error) whenever the firing context carries one, which every real, non-test call site does. Add the `script` hook type (runs a named script file); its inline `script:`-content form (no `file` key) is now genuinely runnable too -- the raw source text is materialized to a fresh, executable temp file before spawning (previously handed straight to `exec` as an invalid path and silently failed). Also add command-hook exec-form `args` (shell-less spawn, verified by a real subprocess test to defeat shell-metacharacter injection) and `continueOnBlock` for prompt hooks.
  - Add per-tool permission-rule content validation (`WebFetch` requires a `domain:` prefix, `WebSearch` rejects wildcards) and `~`/`~/` tilde-expansion for file-pattern-tool rule content (`Read`, `Write`, `Edit`, `Glob`, `NotebookRead`, `NotebookEdit`, `Cd`).
  - `.claude/settings.json`'s `permissions.additionalDirectories` and `permissions.defaultMode` now take effect (unioned with the persisted `/add-dir` list and the `--add-dir` CLI flag; layered under an explicit reference-mode CLI flag).
  - Investigated a verifier-reported "several unrelated tests fail nondeterministically across `zig build test` runs" regression: the suspected culprit (a background-hook subprocess from one test still resolving `HOME`-derived paths when a later test's `HOME` env-var override restores) did not reproduce -- the codebase's one async-hook test already kills its background child (`async_hook_registry.instance.clear`) before its `HOME` override is restored, and 3 consecutive full `zig build test` runs on an otherwise-idle machine were clean (4680 passed, 2 skipped, 0 failed each time). The verifier's own evidence (`ps aux` showing multiple concurrent `zig build test` processes and an unrelated interactive `zcode` session during their run) is the more likely explanation. No code change made; flagging here in case it resurfaces so a future investigation does not have to re-derive this.
- Config-directory-layout parity with Claude Code 2.1.261 (wp5a-config-layout): a machine or repo already configured for Claude Code now works with zcode largely unchanged. In every case below the zcode-native location (or, for the enterprise/managed tier, the OS-standard file) wins on a same-key/same-name conflict.
  - User-scope `settings.json` now also reads `~/.claude/settings.json` (previously only `{zcode_home}/settings.json`), and the enterprise-managed `.policy` tier now also reads the reference's OS-standard `managed-settings.json` (macOS `/Library/Application Support/ClaudeCode/managed-settings.json`, Linux `/etc/claude-code/managed-settings.json`, Windows `C:\Program Files\ClaudeCode\managed-settings.json`) alongside zcode's own user-writable `{zcode_home}/policy/settings.json` -- the OS file wins a conflict, since it is the tier meant to be authoritative.
  - Custom commands, subagents, output styles, and plugins now also load from `.claude/commands`, `.claude/agents`, `.claude/output-styles` (project) and `~/.claude/commands`, `~/.claude/agents`, `~/.claude/output-styles`, `~/.claude/plugins` (user).
  - Subagents can now be authored as Claude Code's native Markdown+YAML-frontmatter files (`name`/`description`/`tools`/`model`/`color`/`permissionMode`/`hooks`/`disallowedTools`), not only zcode's original JSON format; the parsed `color` is stored and surfaced by `agents show`.
  - `enabledPlugins` in a genuine `.claude/settings.json` is now honored as a fallback when zcode's own `plugin_settings.json` has no opinion for a plugin id.
  - `~/.claude/keybindings.json` is read when zcode's own `~/.zcode/keybindings.json` does not exist.
  - Auto-memory is now per-project (`{zcode_home}/projects/<sanitized-cwd>/memory/`, matching the reference's default layout), not one flat directory shared by every project; the legacy flat `~/.zcode/memory` directory is still read for backward compatibility.
  - `~/.claude.json`'s top-level `mcpServers` (user scope) and `projects["<cwd>"].mcpServers` (local scope) are now read into the MCP server merge alongside `.mcp.json` and zcode's own legacy `mcp/servers.json` registry.
  - `settings.json`'s top-level `model`, `outputStyle`, `env`, `theme`, and `cleanupPeriodDays` keys now bridge into the equivalent zcode config (`default_model`, `output_style`, `settings_env`, `ui_theme`, `session_retention_days` respectively) when no more-specific TOML/CLI override is present.
  - `settings.json`'s `includeCoAuthoredBy` (default true) now gates the "Co-Authored-By: zcode" trailer instruction the `/commit` slash command tells the model to append; `alwaysThinkingEnabled` and `autoCompactWindow` (`"auto"`, a bare token count, or a `"500k"`-style shorthand) now round-trip through `/config` and the settings.json bridge as new `Config` fields (not yet threaded into the live reasoning/compaction-trigger machinery -- a separate, larger wiring). `extraKnownMarketplaces` declared in user or managed settings.json now appears in `/marketplace sources` / `zcode marketplace sources` without having been added via the marketplace CLI or its native registry file (a same-named native `marketplace add` entry always wins on conflict).
  - `core/status_line.zig` (a `{"statusLine":{"type":"command","command":...}}` settings.json block, run with the reference's documented stdin JSON contract) is now genuinely wired into the REPL's footer: the configured command is (re-)run on the same once-per-second cadence as the rest of the footer state, honoring `refreshInterval`, and its trimmed, non-blank stdout replaces the default "? for shortcuts" hint (still yielding to the context-low warning and the queued-message notice, which stay higher priority) -- matching the reference's own "the hint is hidden only when a custom statusLine command is configured" behavior.
  - `zcode`'s prompt-history log now lives at `{zcode_home}/history.jsonl` (previously a separate `<xdg_state>/zcode/prompt-history.jsonl`) with the reference's on-disk record shape (`display`/`pastedContents`/`timestamp`/`project`/`sessionId`, previously `prompt`/`ts`/`workspace`); an existing legacy log is migrated in automatically (translated into the new file; the old file is left in place, untouched).
  - The per-process session-registry file (`zcode ps`'s data source) now writes its JSON keys in the reference's camelCase (`sessionId`/`startedAt`/`updatedAt`/`logPath`/`waitingFor`, previously snake_case); the reader accepts either spelling so an already-written registry file from a prior zcode version still parses.
- wp7-sessions-storage (2.1.261 session storage parity): adopt Claude Code's own session transcript schema and layout, additively -- existing users are never migrated or rewritten.
  - New sessions write Claude-Code-shaped JSONL records (`type`/`uuid`/`parentUuid`/`sessionId`/ISO-8601 `timestamp`/`cwd`/`version`/`gitBranch`/`message`/`isSidechain`/`userType`/`toolUseResult`) instead of zcode's previous custom `{type:"turn",...}` shape; `load()` transparently reads both shapes, so no existing session file is ever rewritten.
  - Session ids are now RFC4122 UUIDv4 (matching Claude Code), not the previous `<epoch>-<hex>` format.
  - Sessions now shard into `~/.zcode/projects/<sanitized-cwd>/` per-project buckets instead of one flat `~/.zcode/sessions/` directory (mirroring Claude Code's own layout), with a git-worktree-aware project key so every worktree of one repo shares a bucket. `zcode session list`/`resume`/`--continue` default to the current project's sessions; pass `--all-projects`/`-a` to see every project (and the legacy flat directory) at once.
  - `zcode session list --all-projects` tags any entry started from a different directory with `from=<dir>`; resuming a session started elsewhere now prints a one-line cross-project note before continuing.
  - `/clear` (and `/reset`/`/new`) now mint a genuinely new session id instead of continuing to write into the same `.jsonl` as the pre-clear conversation: the old session gets a final snapshot and stays fully resumable via `/resume <old-id>`, and the new session records the old one as its parent for traceability.
  - `--fork-session` (paired with `--resume`/`--continue`) now actually forks: it copies the resumed conversation into a brand-new session id and continues there, leaving the originally-resumed session's transcript completely untouched (previously the flag parsed but had no effect).
  - `--session-id <uuid>` now actually pins the id of the next brand-new session (previously parsed but unused).
  - `/fork [prompt]` is now its own command distinct from `/branch` (2.1.261 ships them as two different commands): `/fork` copies the current conversation into a new, independently resumable session and leaves the live session completely untouched, while `/branch` continues to switch the live session in place. An optional `[prompt]` is queued as the forked session's next turn.
  - After `/compact` actually runs, the next snapshot record is now preceded by a `{"type":"system","subtype":"compact_boundary"}` marker and marked `isCompactSummary:true`, matching the reference's transcript shape.
  - A session's `.jsonl` is now automatically trimmed (oldest records dropped, with a `transcript_trimmed` marker left in their place) if it grows past a size cap, instead of growing unbounded.
  - `readBranch`/`readFirstPrompt` now fall back to reading the git branch / first user message directly out of the `.jsonl` itself when the `.branch`/`.firstprompt` sidecar is missing (e.g. a transcript copied to another machine without its sidecars), instead of silently losing that metadata.
- r3c-mock-repl: fix the interactive REPL to work end-to-end with the mock provider (`zcode --provider mock --model mock-agent`), unblocking local PTY-based UI verification.
  - Fixed a startup crash: launching the REPL with `--no-fullscreen` (with or without `--no-stream`) failed immediately with `error: EndOfStream (provider=..., model=...)` before any input, even though no model call was ever made. The message was a red herring from the top-level error handler labeling every uncaught error as a provider failure -- the real bug was in `core/std_io.zig`'s `streamUntilDelimiter` (the non-fullscreen input reader), which used `readPositionalAll(..., 0)` (a `pread`-style positional read) on stdin. `pread` fails with `ESPIPE` on a pipe or PTY -- exactly what stdin always is in a real terminal session -- and the failure was silently mapped to `error.EndOfStream`. Switched to `readStreaming`, the pread-free primitive already used by the file's own `StdinReader.read`.
  - Fixed a second, independent bug specific to the default fullscreen REPL: pressing Enter to submit a fully-typed slash command (e.g. `/exit`, `/help`) did nothing, forever, whenever that command's own suggestion row was still visible in the autocomplete dropdown -- which is always, since a command's suggestion text matches the command itself. Enter under an active suggestion resolves to a `.prompt_open` action whose handler only reacted when a *different* variable (`prompt_surface_selection`, used by the unrelated queued-prompt/stash strip) was set, so a slash command could never actually run from the composer. `.prompt_open` now submits the typed line when accepting the suggestion turns out to be a no-op (the suggestion already exactly matches what was typed).
  - `zcode --provider mock --model mock-agent` (fullscreen or `--no-fullscreen`) now reaches the prompt with no error, a submitted message gets the mock's reply and returns to an idle prompt, and `/exit` cleanly exits 0.
  - Added unit tests covering the mock provider's `send`/`stream`/`streamLive` paths (the ones the REPL's interactive-streaming code actually calls), the default tool-call-then-answer flow, `ZCODE_MOCK_RESPONSE`, and `ZCODE_MOCK_RESPONSES` cycling/exhaustion.
  - Extended `tools/capture/zcode_runner.py` with a `--pty` mode (backed by a new `pty_capture.run_interactive` driver) that scripts an interactive fullscreen session -- typed text, named keystrokes, and timed waits from a scenario's `meta.json` `inputs[]` -- and records the rendered frames as `scenarios/<name>/zcode/frames.bin` + a per-run `meta.json`, per ADR 0010. Recorded a first UX-class fixture, `scenarios/ux-spinner-basic/` (a `hello` turn against the mock provider through its full spinner lifecycle), with its own self-contained fixture directory so the capture is reproducible outside the machine that first recorded it.
  - Fixer follow-up (r3-mock-02 verifier gap): the `ux-spinner-basic` capture's own description overstated what it demonstrated (claimed an "interactive tool-approval prompt" that never appeared) and its fixture directory wasn't a git repo, so the mock's proposed `git_status` tool call was refused at dispatch (`agent_tools.executeToolCall`'s "refuse git tools in a non-git workspace" guard) and the capture only ever showed the fallback path, not a real tool round-trip. Added `"seed": {"git_repo": true}` to the scenario: both `zcode_runner.py --pty` and (new) `reference_runner.py --pty` now stage the checked-in fixture into a fresh temp git repo per run (`pty_capture.prepare_git_fixture`) instead of committing a `.git/` into the fixture itself, so `git_status` genuinely executes -- the capture now shows a real tool call, its result, and the model's follow-up answer. `git_status` is a read-only tool (auto-approved), so the corrected description no longer claims a permission prompt; that flow is `ux-permission-prompt` (corpus #9, not yet authored).
  - Added `reference_runner.py --pty`, mirroring `zcode_runner.py --pty` against the installed `claude` binary (`pty_capture.build_interactive_command`, shared by both runners) -- this is what lets `scenarios/<name>/reference/frames.bin` exist at all for a UX-class scenario. It is a manual, opt-in recapture step (spends one real API call against the caller's own Claude Code account) and is never invoked by `zig build test` or CI, matching the existing headless reference runner's own real-API-call behavior.
  - `compare.py`'s frame diff used to report `not_captured` both when neither side had ever been captured (a real gap) and when only the zcode side had (the normal state for every scenario in this repo today, since `reference/` captures are gitignored, regenerable, machine-specific output) -- indistinguishable from each other. It now reports four distinct `kind`s: `not_captured`, `zcode_only_capture`, `reference_only_capture`, and `diffed`; proven by a new `tools/capture/frame_capture_status_test.py` (same hand-crafted-fixture pattern as the existing `roundtrip_proof.py`).
- r3b-tools-leftovers (2.1.261 tools/headless-sdk parity, round 3): finish the leftover pieces round-1 agents skipped.
  - A `Task(...)` tool call is now routed to the real `Agent` subagent-launcher whenever its arguments are Agent-shaped (carries `prompt`, `subagent_type`, or `description`), matching the reference's `Task` -> `Agent` legacy alias; zcode's own pre-existing, unrelated `Task` CRUD tool (create/get/update/list/stop/output/run/poll/claim) keeps its name and still handles plain CRUD-shaped calls.
  - Register the reference's `general-purpose` (unrestricted tools, the default when `subagent_type` is omitted), `statusline-setup`, and `zcode-guide` (renamed from the reference's `claude-code-guide` -- zcode never claims to be Claude Code) built-in agent types; the existing `explore`/`plan` built-ins are now displayed with the reference-exact `Explore`/`Plan` casing (still resolve case-insensitively either way).
  - Implement `Agent(subagent_type: "fork")`: forks the caller into a background agent that inherits the caller's full conversation transcript (rendered as context ahead of the new instruction) and always runs on the caller's own current model, ignoring any `model` argument passed alongside it.
  - `--print --output-format stream-json` assistant messages now include a real `thinking` content block (ahead of the `text` block) whenever the model's turn produced extended-thinking text the runtime already captures -- previously always discarded before reaching stream-json output.
  - Add `--forward-subagent-text` (requires `--print --output-format=stream-json`, matching the reference's own validation error text): forwards a completed Agent/subagent tool call's own real prompt (as an extra `user` line) and real final text (as an extra `assistant` line), both tagged with `parent_tool_use_id` set to that call's `tool_use_id`, instead of only the collapsed `tool_result` summary.
  - The persistent stream-json session now detects a real mid-session skill/command-list change (e.g. the agent `cd`s into a subdirectory with its own `.claude/skills`, or writes a new skill file) and pushes a `{"type":"system","subtype":"commands_changed",...}` line with the full new list, per the reference's "clients should REPLACE their cached command list" contract.
  - Add the hidden `--enable-auth-status` flag (parses, intentionally omitted from `--help`); the corresponding `auth_status` SDK message serializer was already wired.
  - `verbose = true`/`false` is now a recognized `config.toml` key (previously rejected as an unknown key); `--verbose` continues to override it for a single run, and the merged value now actually reaches every verbosity gate in the process (previously the config default was computed but silently discarded).
- wp1a-commands-surface fixes (verifier follow-up):
  - `/pause-memory` (+ `/memory-pause`, `/toggle-memory`) now genuinely suppresses the automemory taxonomy/`MEMORY.md`-index system-prompt sections for the rest of the session, not just an inert env flag: `core/memory_gate.zig`'s `isAutoMemoryEnabled` -- the single gate every automemory call site already consults -- checks the session pause flag as its highest-priority condition.
  - `/debug <issue>` now actually restricts its investigation to read-only tools: it dispatches in review mode, which strips mutating tool schemas (Edit/Write/Bash/etc.) from what the model is offered and rejects any mutating tool call outright, instead of only asking the model nicely via prompt text.
  - `/context` now appends the effective auto-compact threshold (including any `/autocompact` session override) to its report, so a changed threshold is externally verifiable without re-invoking `/autocompact` itself.

## 0.6.30

- Synchronized CLI and VS Code extension versions.
- Minor maintenance and build updates.

## 0.6.0

Enterprise hardening release.

### Security
- Extended secret detection: Stripe, JWT, SendGrid, npm, PyPI, Slack, GitLab, database connection strings
- Bearer token authentication for remote daemon (query param deprecated with warning)
- Rate limiting (token bucket) for remote daemon and API server
- HMAC chain integrity for audit logs with automatic key generation
- Audit log retention policy (90-day default, configurable)
- Config validation hardening: rejects unknown providers, sandbox profiles, and approval modes
- Threat model document (docs/THREAT_MODEL.md)

### Resilience
- Circuit breaker state machine for provider calls (closed/open/half-open)
- Exponential backoff with jitter for HTTP retries
- Resilient HTTP transport wrapper (callHttpWithResilience)
- Prometheus-compatible metrics module with counters and gauges

### Testing
- Fuzz tests for JSON, XML, block, and WebSocket parsers (26 targets)
- Integration tests for CLI flows (version, help, policy, session)
- Test count: 324 -> 366 across 60 -> 67 files

### CI/CD
- SAST scanning: gitleaks + custom Zig safety linter
- Windows CI added to build matrix
- SBOM generation (CycloneDX) in release pipeline

### Code Quality
- Decomposed mcp/client.zig: extracted parsers.zig (~200 lines moved)
- Decomposed providers/common.zig: extracted extractors.zig (~400 lines moved)

## 0.5.0

- Interactive and non-interactive coding-agent CLI flows
- Multi-provider model support with configurable session preprocessor routing
- MCP stdio, HTTP, and WebSocket transports with tool, resource, prompt, completion, subscription, logging, roots, sampling, and elicitation support
- Session export, checkpoint, restore, share, import, undo alias, and fork workflows
- Plugin, command, and marketplace flows with remote sources and SHA-256 verification
- Review mode, trusted-repo automation controls, audit logging, and policy hooks
- VS Code extension, GitHub Action wrapper, release packaging, and updater metadata
