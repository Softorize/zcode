# zcode sandboxing model

zcode runs tool processes (`shell`, `bash`, `fs_extra`, subagents)
under increasing layers of isolation. This doc maps what's in place
today and what the roadmap toward kernel-level privilege separation
looks like.

## Layers in effect today

1. **Policy engine** (`src/policy/policy.zig`). Classifies every
   tool call into one of four risk tiers (LOW, MEDIUM, HIGH,
   BLOCKED). BLOCKED calls never reach a process. HIGH requires
   interactive approval unless `--approve-high` / `yolo` is set.
2. **Sandbox profile** (`src/core/sandbox.zig`). A config-level
   mode: `read-only`, `workspace-write`, `no-network`,
   `danger-full-access`. Two separate boundaries come out of it.
   The in-process authorizer (workspace path containment, the
   `read-only` mutation refusals, the `no-network` tool refusals)
   is always in force. The OS wrapper -- `sandbox-exec` (macOS) or
   `bwrap` (Linux) around the child command -- is **opt-in**:
   `sandbox.enabled` in a `settings.json`, or the operator naming
   the profile themselves (`--sandbox`, or the `sandbox` key in a
   `config.toml`), switches it on. `sandbox_settings
   .shellIsolationRequested` is the single answer, and
   `sandbox.shellSandboxActive` is what the shell layer asks.
   The documented default is off ("The sandbox is off by
   default"), and it has to be: `/bin/ps` is set-uid root on macOS
   and Seatbelt refuses `forbidden-exec-sugid` categorically, so an
   always-on wrapper made `ps aux` -- a documented no-prompt
   read-only command -- impossible to run.
   Because `sandbox.enabled` is the switch, an `enabled: false`
   GRANTS (it removes the wrapper from every Bash child at once),
   so `sandbox_settings.load` reads it from a repository's own
   `.claude/settings.json` / `settings.local.json` only in a tree
   workspace trust covers -- the same gate `excludedCommands` and
   `filesystem.disabled: true` sit behind. An `enabled: true` is
   restrictive and is honoured from every scope.
   The **credential floor** is not part of the wrapper and applies
   either way (`shell.applyCredentialFloorToPlan`): zcode's own
   provider keys, `ZCODE_*`, the loader overrides and the named
   third-party tokens never reach a Bash child under a profile that
   asks for isolation.
3. **Destructive-shell guard** (`src/tools/bash_security.zig`).
   Pattern-blocks `rm -rf /`, `:(){:|:&};:`, `mkfs`, pipe-to-shell
   installers, etc., before the child ever spawns.
4. **SSRF guard** (`src/core/ssrf_guard.zig`). URL-level check
   that refuses RFC1918, link-local, loopback (where not allowed),
   and AWS/GCP metadata endpoints, in every IP spelling curl accepts
   (`inet_aton` forms, zone ids, NAT64 / IPv4-compatible / 6to4) and
   by the metadata names. URLs the model chooses are resolved, every
   address checked, and the connection pinned to those addresses;
   behind a proxy the proxy resolves, so only the literal and
   metadata-name checks apply.
5. **Egress chokepoint** (`src/core/egress.zig`). Central policy
   decision combining scheme checks, SSRF defense, managed-config
   allow/deny lists (case-insensitive, trailing dot ignored, IP entries
   compared as addresses), and private-LAN plaintext opt-in. curl
   follows no redirect: every hop passes this check again
   (`src/providers/redirects.zig`), and credentials, custom headers,
   the client certificate and the body never cross to another origin.
6. **Resource limits** (`src/core/resource_limits.zig`). On by
   default: core dumps disabled for zcode and every child, and a
   foreground command's wall-clock timeout, after which its whole
   process group is killed. **No memory, CPU-seconds, process-count or open-file
   cap is applied by default**: each of those breaks ordinary
   developer work at any value low enough to matter (see the module
   header). They are opt-in `config.toml` keys, lockable by managed
   config: `tool_limit_cpu_seconds`, `tool_limit_memory_mb` (Linux
   only; macOS refuses the limit, and a configured cap there stops
   every command), `tool_limit_processes` (counts all of the user's
   processes) and `tool_limit_open_files`. They apply to the
   commands the model runs (`Bash`, `Monitor`, `TaskCreate`,
   `TaskRun`) as hard limits set by the shell zcode starts, inside
   the OS sandbox when it is on.

## Known gaps (D14 roadmap)

### Linux: seccomp-bpf + Landlock

Today's `bwrap` profile isolates filesystem, network and process namespaces
but doesn't filter syscalls. A compromised tool that breaks out of
a chroot or accesses `/proc` via a clever path can still invoke
arbitrary syscalls.

Plan:
- Compile-time-gated `src/core/sandbox_linux.zig` that installs a
  seccomp-bpf allowlist in the child right before exec().
- Baseline allowlist covers: read/write/close, mmap/munmap,
  open*/fstat/getdents, rt_sigprocmask, exit_group, brk, futex.
- Add Landlock (kernel 5.13+) as a second layer for FS scoping,
  falling back silently on older kernels.

### macOS: tighter sandbox-exec profile

Current profile is coarse. Refinement plan:
- Start from Apple's `(version 1)(deny default)` and add only the
  minimum required operations per tier.
- Investigate direct `sandbox_init` via `@extern` so we can ship a
  profile not expressible in sandbox-exec's DSL.

## Why this order

- Kernel-level isolation matters most when the tool is high-risk
  and the user hasn't had a chance to review. The order above
  puts the cheapest, highest-leverage checks first (policy,
  destructive-shell) and defers the OS-specific work to the end
  because its value compounds only after everything above is
  already in place.
- Egress allowlists are managed policy for the connections zcode itself
  makes. Programs it starts (Bash commands, stdio MCP servers, command
  hooks, plugins, language servers) are not covered by them; use the
  `no-network` sandbox or a host firewall for those. Include every
  provider, update, MCP, marketplace, and internal control-plane host
  needed by the fleet before enforcing a non-empty list. A redirect
  hop is checked against the list too, so `zcode update` also needs
  GitHub's release asset hosts (`*.githubusercontent.com`).

## For operators

- Prefer `--sandbox no-network` for untrusted prompts.
- Lock `approval_mode = "strict"` in managed config for fleet
  deployments.
- Ship an egress allowlist via managed config once the provider
  endpoints you need are known.
- Watch `~/.zcode/logs/audit-*.jsonl` for policy-deny events; a
  spike usually indicates prompt-injection attempts.
