# zcode data flow

Describes every path user data takes inside a zcode process, and every file
it leaves on disk. Useful as the technical backbone of a GDPR / DPA
discussion or a vendor security review.

The default deployment is a local single-user CLI. It does not require
application-level authentication because access is scoped by the operating
system user/session boundary. Bearer/OIDC authentication applies only when
operators expose the API, IDE bridge, or daemon-like surfaces beyond that
local boundary.

```
+---------------------+       +-----------------------+
|    User keyboard    |-----> |  Terminal input       |
+---------------------+       +-----------+-----------+
                                          |
                                          v
                            +--------------------------+
                            |   REPL / one-shot run    |
                            | (src/cli/repl.zig,       |
                            |  src/agent_runtime.zig)  |
                            +---+----------------------+
                                |
        +-----------------------+-----------------------+
        |                       |                       |
        v                       v                       v
+---------------+      +------------------+    +---------------+
| Session store |      | Provider adapter |    |  Tool dispatch|
| (encrypted at |      | (HTTPS to LLM    |    |  (permission  |
|  rest, on by  |      |  provider)       |    |   checks; OS  |
|  default)     |      +----+-------------+    |   sandbox     |
+-------+-------+           |                  |   opt-in)     |
        |                   |                  +-------+-------+
        v                   v                          v
+---------------+  +-----------------+         +-------+-------+
|  Audit log    |  | Control plane   |         |  Shell / Git  |
| (HMAC chain,  |  | (only when      |         |  / FS / HTTP  |
|  90 days)     |  |  configured)    |         |  + SSRF guard |
+---------------+  +-----------------+         +---------------+
```

## Trust boundaries

1. **User ↔ zcode process**: local. No trust issue beyond normal
   OS process isolation.
2. **zcode ↔ provider endpoint**: HTTPS, provider's TLS certificate
   chain. SSRF guard refuses private / link-local hosts.
3. **zcode ↔ control plane**: HTTPS + bearer token. Engaged when
   `control_plane_url` is set and any of `cloud_telemetry_opt_in`,
   `control_plane_policy_sync` or `control_plane_managed_settings_sync` is
   true. Policy sync contacts it on every start even with telemetry off.
4. **zcode ↔ tool processes**: in-process path and permission checks
   always. The OS sandbox (`sandbox-exec` on macOS, `bwrap` on Linux) is
   applied only when `sandbox.enabled` or an explicit `--sandbox` /
   `sandbox =` profile is set; it is off by default
   (`docs/security/SANDBOXING.md`).

## Data at rest

`~/.zcode` below means the zcode home (`$XDG_CONFIG_HOME/zcode` on an
install that started XDG-first). The zcode home is made owner-only (0700) on
every start; an install last run by 0.12.117 or earlier has its whole tree
tightened once (directories 0700, files lose every group/world bit).
Symlinks are never followed by that pass. Session, history, checkpoint, key
and tool-output files are created 0600; a few other state files (shell
snapshots, for one) still get the default umask, but nothing below the 0700
home is reachable by another user.

"Sealed" means AES-256-GCM with a random 96-bit nonce under the session key,
each item naming the key it was sealed under (a key id) and bound through
the associated data to what it is, so a sealed item moved somewhere else
fails to open. Sealing is on by default (`session_encryption_enabled`) and
applies whenever a session key exists.

### Conversation data

| Item | Path | Protection | Removed by |
|---|---|---|---|
| Session transcript | `~/.zcode/projects/<project-slug>/<id>.jsonl` (subagent runs: `<bucket>/subagents/<id>.jsonl`; sessions from before per-project buckets: `~/.zcode/sessions/<id>.jsonl`) | Sealed per record, bound to the session id and the record's position: a record altered, copied in from another session, reordered or removed from the middle makes resume and export fail (exit 1) unless `--allow-partial` is given; records cut from the very start or end are not detectable. Records written by 0.12.117 and earlier have no binding: they still open and are reported as unbound by `session export`. Records written while no key existed stay plaintext: transcripts are never rewritten in place. | `session delete`, `project purge`, retention |
| Title and first-prompt sidecars | `<bucket>/<id>.label`, `.aititle`, `.firstprompt` | Sealed (bound to session and kind). Plaintext ones from older releases are sealed in place by the first run of this release, or when next read. | same |
| Other sidecars | `<bucket>/<id>.origin`, `.branch`, `.mode`, `.color`, `.tags`, `.prlinks`, `.parent` | Plaintext, 0600: working-directory path, git branch, mode flags, user tags, PR URLs | same |
| Prompt history (REPL recall, Ctrl+R) | `~/.zcode/history.jsonl` (+ `history.lock`) | Each line sealed. Plaintext lines from older releases are sealed by the first run of this release. Bounded: cut to its newest 16 MiB once it passes 32 MiB. | `session delete` (the lines typed in that session's project that match one of its prompts or fall inside the span of its turns), `project purge` (all lines for the project), `session delete --all`, retention |
| Checkpoints | `~/.zcode/checkpoints/<id>/<bundle>.json` and `<bundle>.workspace/` (git patches, workspace state, file copies) | Sealed, each file bound to its place in the checkpoint tree. Checkpoints from older releases are sealed in place by the first run of this release and still restore. | `session delete`, retention |
| Share bundles | `~/.zcode/shares/*.json` | **Plaintext by design**, 0600: `session share` makes a copy to hand to someone, and says so when it runs | `session delete` (bundles made from that session), `--all`, retention |
| Large tool output and Bash spill files | `~/.zcode/sessions/<id>.artifacts/` | **Plaintext**, 0600 in a 0700 directory. The model is given the path and reads the file back with its ordinary Read and Bash tools, which cannot open a sealed file. Kept as long as the session. Output spilled before any session turn was recorded goes to `~/.zcode/tool-results/` (0700 / 0600). | `session delete`, `project purge`, retention; `--no-session-persistence` runs |
| Session-memory notes | `~/.zcode/sessions/session-memory/<id>.md` | **Plaintext**, 0600: the model edits this file with its file tools | `session delete`, retention |
| Plans (plan mode) | `<workspace>/.zcode/plans/*.md` | Plaintext, inside the repository | `project purge` |
| Exports | wherever `session export` output is redirected | Plaintext JSON (or Markdown): a deliberate copy for the data subject. A file the shell has just created for it is made 0600, and the command says so on stderr. | the user |

### Logs, metadata and keys

| Item | Path | Protection |
|---|---|---|
| Audit log | `~/.zcode/logs/audit-*.jsonl` | Plaintext + HMAC chain, 0600. Records who ran what and when (OS user and host name included), with lengths and SHA-256 digests of prompt, response and tool text. The text itself is written only with `privacy_redact_prompt_bodies = false`; secrets matching known patterns are redacted. Kept `audit_retention_days` (default 90). Erasure commands do not edit it (see `docs/security/AUDIT_LOG.md`). |
| Audit chain head | `~/.zcode/logs/audit.head`, mirrored in `~/.zcode/audit.head`; lock file `~/.zcode/logs/audit.lock` | The last entry's position and HMAC, so a truncated log is detected. No conversation content. 0600. |
| HMAC key | `~/.zcode/logs/hmac.key` | Plaintext, mode 0600 |
| Session key | Keychain item `zcode` / `__session_key__` (macOS login keychain, or the Secret Service via `secret-tool` on Linux); each key also under `__session_key_<key-id>__` | OS keychain when it works. Otherwise zcode's **file store**: `~/.zcode/keychain/<account>.bin`, ChaCha20-Poly1305 under a random key in `~/.zcode/keychain.seed` **in the same directory tree**, protected only by file permissions. A fallback write warns (once per run); `doctor enterprise` reports the file store as WARN; `keychain_require_os_backend = true` (managed-lockable) refuses it. `ZCODE_SESSION_KEY` overrides the keychain. |
| Key index | `~/.zcode/session-keys.json` | Key ids only (one-way fingerprints), 0600. Lets zcode tell "no key was ever made" from "the key is gone": a missing key is then an error with instructions, never silently replaced. |
| Provider API keys | Keychain item `zcode` / `<provider>` | As the session key |
| Cost records | `~/.zcode/cost_log.jsonl`, `~/.zcode/session_cost/<id>.json` | Plaintext 0600: timestamps, provider, model, token counts, cost. No prompt content. |
| Config | `~/.zcode/config.toml` | Plaintext, mode 0600 |
| Policy | `~/.zcode/policy/policy.toml` | Plaintext |
| Other state | `~/.zcode/state.json`, `~/.zcode/trust/repos.json`, `~/.zcode/sessions/registry/` | Plaintext 0600: startup counters, trusted repository paths, which process holds which session |

## Data in transit

| Path | Scheme | Notes |
|---|---|---|
| LLM provider | HTTPS | Provider's TLS. Every request carries the working-directory path in the system prompt. |
| Control plane | HTTPS | Bearer token; see trust boundary 3 |
| WebSearch tool | HTTPS to `api.duckduckgo.com` | The search query text |
| WebFetch tool | HTTP(S) to any URL the model fetches | Subject to `egress_allowlist` / `egress_denylist` and the SSRF guard |
| MCP server | stdio / HTTPS / SSE | OAuth where supported |
| Update fetch | HTTPS | cosign signature + SHA-256 |

## Retention and erasure

- **Sessions**: `session_retention_days` (default 0 = kept indefinitely).
  When set, the startup sweep removes each expired session with everything
  in the conversation-data table above, and also prompt-history lines,
  cost-log lines, spill files and share bundles older than the window.
- **Erasure on request**: `zcode session delete <id> --yes`,
  `zcode session delete --older-than <days> --yes`,
  `zcode session delete --all --yes`, and
  `zcode project purge <path> --yes`. A session open in another zcode
  process is refused, not half-deleted.
- **Audit**: `audit_retention_days`, default 90, rotated daily.
- **Keys**: no automatic expiry. `zcode session rotate-key --yes` makes a new
  key current and keeps the old ones, so nothing becomes unreadable; it is
  not an erasure mechanism.
- Provider logs: per provider's own policy (out of scope).
- Cloud telemetry: per operator's control-plane deployment (out of
  scope).
