# Troubleshooting

Start with these three. Between them they explain most "it is not doing what I
configured" reports:

```bash
zcode doctor            # installation health
zcode config show       # the resolved config, secrets redacted
zcode config path       # which files are read, in precedence order
zcode --list-env        # every environment variable zcode reads
```

Inside a session: `/doctor`, `/status`, `/config`, `/context`,
`/errors` (the in-memory error ring, which is what to paste into a bug report).

## A setting has no effect

1. Look for `config warning: unknown key '<name>' (ignored)` at startup. An
   unknown key is a warning, not an error, so a typo is silent apart from that
   line.
2. Run `zcode config show` and check the resolved value.
3. Run `zcode config path`. A managed config
   (`/Library/Application Support/zcode/managed.toml` on macOS, plus
   `managed.d/*.toml`) is **strict and highest precedence** - a key set there
   cannot be overridden by user config, workspace config, a flag, or an
   environment variable. This holds for the whole session: a flag that would
   widen a locked `approval_mode` or `sandbox` exits 2 and names the key, and
   `/config set` refuses the same change. `zcode doctor enterprise` reports
   managed-lock state.
4. For `permissions` / `hooks` / `env` / `availableModels`, the layer is
   `settings.json`, not `config.toml`. See
   [Configuration](reference/configuration.md).

## The build fails

- `zig version` must print **0.17.1**. Zig 0.15 and 0.16 cannot build the tree
  (the build system was reworked and the `**` operator was removed). Homebrew
  may still track an older release; install 0.17.1 from
  <https://ziglang.org/download/> and put it first on `PATH`.
- `binary operator '*' has whitespace on one side, but not the other` is the
  misleading parse error for the removed `**` operator. It is not a formatting
  complaint. See [docs/MIGRATION_0.17.md](MIGRATION_0.17.md).
- `error: import of file outside module path` means something is compiling a
  file with `zig test <path>` instead of through `build.zig`. Source imports go
  through the named `zcode_runtime` module, which a bare `zig test` never
  configures.

## `zcode version` prints nothing and exits 137 (macOS)

"Killed: 9" with zero output, even for `zcode version`. Overwriting the
installed binary **in place** with `cp` can invalidate its ad-hoc code
signature. Always replace the inode:

```bash
rm -f ~/.local/bin/zcode && cp zig-out/bin/zcode ~/.local/bin/zcode
```

`cmp zig-out/bin/zcode ~/.local/bin/zcode` reporting "differ" right after a
`cp` is the tell. Running `zig-out/bin/zcode` directly confirms the build
itself is fine.

## Arrow keys type `[A` into the prompt (ssh, mosh, tmux, screen, serial)

An arrow key is `ESC [ A`. The terminal emulator writes all three bytes in one
`write()`, but over a remote link they cross a socket and can be segmented
anywhere -- including between the `ESC` and the `[`. zcode waits
`ZCODE_ESCAPE_TIME_MS` (default 50) for the rest of a sequence when an `ESC`
arrives with nothing behind it; the same knob as tmux's `escape-time` and vim's
`ttimeoutlen`. Raise it on a slow or badly jittery link:

```bash
ZCODE_ESCAPE_TIME_MS=150 zcode
```

Set it to `0` to opt out of the wait entirely, which makes a bare `Esc` land
with no latency at all. That is right on a local terminal and wrong on a remote
one: with no grace period a segmented arrow key is read as a bare `Esc`
followed by a literal `[A`. Values are capped at 2000 ms.

## Shell tools are refused

```
sandbox requires an enforced shell isolation backend (sandbox-exec on macOS
or bwrap on Linux). Set ZCODE_ALLOW_UNISOLATED_SHELL=1 only for unsafe
legacy fallback.
```

`read-only`, `workspace-write` and `no-network` fail **closed** when the OS
sandbox is on and no real isolation backend is present. Install bubblewrap on
Linux (`apt-get install bubblewrap`); `sandbox-exec` ships with macOS. The
env-var escape hatch is for manual compatibility testing only and `zcode
doctor` warns while it is set.

The sandbox is off by default, and a session that never turned it on is never
refused for this reason. You see this message because something asked for it:
`"sandbox": {"enabled": true}` in a `settings.json`, a `sandbox = "..."` key in
a `config.toml`, or `--sandbox <profile>` on the command line.

Other sandbox refusals and what they mean are in
[Permissions and sandboxing](guides/permissions-and-sandbox.md). `no-network`
blocks `WebFetch`, `WebSearch`, `HttpRequest`, `OpenPR`, `mcp_invoke` and every
`mcp::*` tool; `read-only` blocks mutating tools and mutating shell commands;
an unknown profile name is refused outright rather than treated as permissive.

## A tool call is denied and I added an allow rule

A `deny` beats an `allow` **at match time**, not by source order, so a rule in
a later or more specific settings source cannot re-allow something a policy
denied. `/permissions` shows the effective rules.

Under `--approval-mode strict` nothing prompts: a call that would need approval
is blocked. Under `--strict` a denied or blocked action makes the process exit
non-zero, which is the intended CI behaviour.

## zcode exits 2 immediately

Exit 2 is "invalid configuration, flags, or arguments". Common causes:

- Contradictory flag pairs are rejected up front rather than silently
  resolved: `--verbose --quiet`, `--yolo --strict`, `--approve-high --strict`.
- A subcommand missing a required positional argument prints
  `error: <cmd>: missing <arg>` and a one-line usage.
- An unrecognised subcommand prints
  `error: unrecognized subcommand. Run 'zcode --help' for available commands`.
- A malformed policy file. Policy parsing is strict: unknown keys, invalid
  booleans, empty blocks and control bytes all fail closed. Check with
  `zcode policy validate`.

## Session encryption errors

- `the session encryption key is missing` - encrypted sessions exist but their
  key does not. Restore the keychain entry `zcode/__session_key__` (with the
  file store: `keychain.seed` and `keychain/__session_key__.bin`), or set
  `ZCODE_SESSION_KEY` to the old key. To abandon those sessions, run
  `zcode session rotate-key --replace-lost-key --yes`.
- `the session encryption key is in a locked keychain` - unlock the keychain
  and run zcode again. zcode does not create a replacement key.
- `the session encryption key is not a valid 32-byte key` - it must be 32
  bytes, as raw hex (64 chars), `hex:<64-hex>`, base64 (44 chars) or
  `base64:<value>`, and not all zero.
- `N record(s) cannot be used` - records of that session were altered, moved,
  or sealed under a key this machine does not have. `--allow-partial`
  continues with the records that open.
- `zcode session rotate-key` needs `--yes`. It refuses to run while
  `ZCODE_SESSION_KEY` is set, because the env var would silently shadow the
  keychain-stored rotation.

## Provider and network errors

| Error | What to do |
| --- | --- |
| `ConnectionRefused` | Is the server running? Check `local_base_url` / `provider_base_url`. |
| `ConnectionTimedOut` | The connection went quiet, not "the reply took too long": `provider_timeout_ms` is an idle budget, so a long generation that keeps producing output is never cut off by it. Check the network, or raise `provider_timeout_ms` if the provider sits silent for a long time before its first token. |
| `DnsResolutionFailed` | Check connectivity, or put an IP in the base URL. |
| `SslError` | Behind a TLS proxy? Set `CURL_CA_BUNDLE` or `SSL_CERT_FILE` to your CA bundle, then `zcode doctor`. |
| `CircuitBreakerOpen` | The provider circuit breaker tripped. Wait for the cooldown or `/model` to switch. |
| `MaxTokensOverflow` | Input plus `max_tokens` exceed the model context limit. zcode lowers `max_tokens` and retries; `/compact` if it persists. |
| `RequestTooLarge` / `StreamTooLong` | A size cap was hit. `/compact`, or trim what the prompt is pulling in (`/context` shows what is consuming the window). |

A URL refused by the egress chokepoint reports `UrlPolicyDenied` /
`NonHttpsUpdateUrl`: plaintext HTTP to a non-loopback host, an SSRF-blocked
target (RFC1918, link-local, cloud metadata), or a host outside the managed
`egress_allowlist`. `RedirectRefused` means the endpoint answered with a
redirect to another origin (or one the egress check refused); the warning above
it names the target. Point the URL at that final address if you trust it.

Run **`zcode doctor`** to find out which. Its `provider_base_url` check names
the URL a run would actually use, where it came from, and what the host
resolves to — a `.local` name resolving to a public address, a name that does
not resolve at all, and "the URL is fine but this provider has no private-LAN
grant" all look identical in the error and are distinct in the check.

The last case is the common one for an on-prem server: a self-hosted
OpenAI-compatible endpoint over plain HTTP needs the `openai-compatible`
provider, which permits it when the host resolves to loopback or a private LAN
address. See [reference/providers.md](reference/providers.md).

## Reading an error

- `error: <Name> (provider=..., model=...)` followed by advice is a provider or
  network failure: the model request did not succeed.
- `error: <Name>` with no provider is a local failure (disk full, permission
  denied or a read-only home, another zcode process holding a state file
  locked, a closed output pipe), or an internal error, which the message says
  is not a model failure and asks you to report.
- Both exit with status 1. Errors go to stderr. A failed `--print` run in text
  mode also prints the failure as its result on stdout (as Claude Code does);
  when stdout is captured or piped, the one-line reason is repeated on stderr
  so a script's log shows it.

## Provider key not picked up

Resolution order is **environment variable** (e.g. `ANTHROPIC_API_KEY`) →
**keychain entry** → **plaintext config**. An env var therefore shadows the
keychain. `zcode keychain list` shows which providers are provisioned, and a
key still sitting in plaintext config produces a startup warning until you
move it.

## Corrupt state files

These fail closed with a targeted message rather than silently resetting:

- `trust: trust store is not valid JSON` - fix or delete
  `~/.zcode/trust/repos.json`; a new empty store is created on the next
  `zcode trust allow`.
- An oversize (over 256 KiB) or unparseable `settings.json` is skipped rather
  than fatal, so a single bad file cannot stop a session starting - but it also
  will not take effect. `zcode config show` is how you notice.

## zcode crashed, or a command outlived it

- A crash signal (SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP, SIGSYS)
  first puts the terminal back (cooked mode, mouse reporting, bracketed paste
  and the alternate screen off), then prints one line,
  `zcode crashed: <signal> ... Please report this at
  https://github.com/Softorize/zcode/issues`, and the process then dies by
  that signal, so a shell sees status 128 + the signal number (139 for
  SIGSEGV, 133 for SIGTRAP on macOS).
- SIGHUP, SIGQUIT and SIGTERM end the session with status 129, 131 and 143.
  SIGINT ends a headless run with status 130; in the interactive screen it
  cancels the current turn. However zcode ends, `/exit` included, the tool
  commands, hooks and MCP/LSP servers it started are sent SIGTERM, and any
  still running half a second later are sent SIGKILL. A hook that passes its
  timeout is stopped the same way.
  `kill -9` of zcode itself cannot be caught, so after one its children are
  not cleaned up.

## Nothing above matches

`zcode --list-env`, `/errors` and `zcode doctor --json` (plus
`zcode doctor enterprise --json` on a managed machine) are the three things
worth attaching to an issue, along with `zcode version`.
