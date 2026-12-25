# zcode audit log

zcode writes a tamper-evident audit log to `~/.zcode/logs/`. Every entry
is HMAC-chained to the one before it, every day file is linked to the
previous day, and a sealed head records where the chain ends. Together
they make these detectable by `zcode audit verify`:

- an edited, inserted or reordered entry,
- entries removed from the end of a file (truncation),
- a whole day file removed from the middle or the end of the retained range,
- the log directory removed together with its key (the next session
  records that the chain was reset).

They are detectable as long as the person doing it does not hold the
HMAC key. **The key sits next to the log and is readable by the user who
runs zcode**, so anyone acting as that user -- including the agent itself
through a shell tool -- can read it and rewrite the log, the links and the
head consistently. What that attacker can and cannot do is set out under
"Threat model" below. Locally the log is evidence against accidents and
against tampering by anyone without the key; against the user themselves
it only becomes evidence once it has been shipped off the machine.

It is NOT a replacement for a centralized SIEM; for enterprise
deployments, ship the log to a remote collector via the control plane.

## Files

| Path | What it is |
|---|---|
| `~/.zcode/logs/audit-<day>.jsonl` | The entries, one file per UTC day (`day = unix_ts / 86400`) |
| `~/.zcode/logs/hmac.key` | 32 raw bytes, mode `0600`. zcode refuses to use a key it cannot read, that is not 32 bytes, or that group/world can access, and then records nothing (see "Write failures") |
| `~/.zcode/logs/audit.head` | The sealed head: day, line count, byte size and last-line hash of the newest file, the running sequence number, the retention cutoff, the key id; MAC'd with the key and rewritten after every append |
| `~/.zcode/logs/audit.lock` | The lock writers hold while appending |
| `~/.zcode/audit.head` | A copy of the sealed head outside the log directory, so removing the whole directory is noticed |

## Format

One JSON object per line (`JSONL`). Each line contains:

| Field | Type | Meaning |
|---|---|---|
| `ts` | integer | Unix seconds when the entry was written |
| `event` | string | Event type (see "Events") |
| `payload` | string | A JSON object, serialised as a string: a SIEM parses it in a second stage. Always valid JSON, already redacted (see "Bodies and redaction") |
| `hmac` | string (hex) | HMAC-SHA256 of `prev_hash || ts || event || payload || actor` |
| `actor` | object | Who/where this entry came from (see below) |

The `actor` envelope is stamped once per process and repeated on every
line:

| Field | Type | Meaning |
|---|---|---|
| `host` | string | Hostname of the machine the entry was written on |
| `user` | string | `$USER`/`$LOGNAME`, or `uid:<n>` when neither is set |
| `pid` | integer | Process id |
| `version` | string | zcode version that wrote the entry |
| `session` | string | Active session id (empty before a session exists) |

Where:
- `prev_hash` is the SHA-256 of the previous line (including its trailing
  newline). Line 1 of a day file is an `audit.chain` record whose
  `prev_hash` is the last line of the previous day (32 zero bytes for the
  first file a chain ever wrote), so the chain runs across days.
- the `actor` fields are folded into the HMAC in the order above,
  separated by `0x1f`, so an entry cannot be re-attributed to another
  host, user or session without breaking verification. An entry with no
  `actor` field contributes nothing to the HMAC, so logs written before
  the envelope existed still verify.

### Chain records

The logger writes three kinds of record about its own chain. They are
ordinary entries (HMAC'd, chained, shipped):

| Event | Written when | Payload |
|---|---|---|
| `audit.chain` | First line of every day file; also mid-file when a chain is reset | `prev_day`, `prev_line`, `prev_size`, `prev_hash` (where the chain ended before this file), `key_id`; `reset` when the writer had to mint a new key while an earlier log or head existed |
| `audit.anomaly` | The writer found something wrong before appending | `kind` and `detail`, see below |
| `audit.retention` | Retention removed old day files | `removed_days`, `cutoff`, `retention_days` |

`audit.anomaly` kinds: `truncated` (the file is shorter than the head
records), `day_file_emptied`, `day_file_missing`, `torn_line` (an
interrupted write left a partial line; it is closed off and left in
place), `head_missing`, `head_seal_broken`, `head_rolled_back`,
`key_replaced`, `write_failed` (earlier writes failed: `count`,
`first_ts`, the error). Each makes `audit verify` report the file.

## Writing

- **One chain across processes.** Every append takes an exclusive `flock`
  on `audit.lock`, reads where the chain ends (from the sealed head, or by
  reading the file when the head does not describe it), computes the
  entry and appends it with one `write` on a file opened `O_APPEND`, then
  moves the head. Two terminals, an IDE and the CLI, or sub-agents can all
  write at once without losing or tearing a line or breaking the chain.
- **A killed holder cannot deadlock the others**: the kernel releases a
  `flock` when its process dies. A writer that cannot get the lock within
  2 seconds (a stopped process holding it) writes without it and warns
  once; if the stopped process later writes too, `audit verify` shows the
  chain break.
- **The day is computed per write**, so a long-lived REPL or daemon moves
  to the next file at midnight UTC instead of writing to the day it
  started in.
- A write that fails part-way is cut back, so no half line is left for
  the next writer to chain on.

## Rotation and retention

- Default retention: **90 days**. Tune via `audit_retention_days` in
  `config.toml`; `0` disables cleanup.
- Cleanup runs once per process, under the lock, at its first write. It
  never removes today's file, so it cannot delete the file a sibling
  process is writing. What it removed is recorded in an
  `audit.retention` entry, and the cutoff goes into the sealed head, so
  `audit verify` can tell a day removed by retention from a day deleted.

## Events

| Event | Written when | Payload (beyond the bodies covered below) |
|---|---|---|
| `session_start` | A new session is created | `session`, `cwd`, `provider`, `model`, `interactive`, `permission_mode`, `bypass_permissions`, `auto_approve_high`, `strict`, `sandbox`, `persist_session`, `bodies_redacted` |
| `session_resume` | An existing session is reopened (`--resume` / `--continue`) | same as `session_start` |
| `model_prompt` | Each model round | `prompt_sha256` and `chars` of the whole rendered prompt, `prompt_offset`, `prompt_tail`, `prompt` |
| `model_response` | Each model round | `response_sha256`, `chars`, `response` |
| `tool_start` | Immediately before an approved tool runs, once every gate has let it through | `call_id`, `tool_name`, `args_sha256`, `args_chars`, `risk_tier`, `approval_state`, `approval_reason`, `start_ts` |
| `tool_invocation` | After a tool ran, or was refused | see "Tool records" |
| `permission_mode_change` | The permission mode changed mid-session: Shift+Tab, `/yolo`, an approved plan, the SDK `set_permission_mode` control or a hook's `setMode` | `from`, `to`, `source`, `bypass_permissions` |
| `permission_update` | A `PermissionRequest` hook's `updatedPermissions` were applied | `rules`, `mode_changes`, `directories`, `skipped` |
| `permission_grant` | A person chose "always allow" at a permission prompt | `tool_name`, `scope` (`local_settings` when the rule is written to `.claude/settings.local.json`, else `session`), `file`, `cwd` |
| `credential_change` | `zcode keychain set` / `keychain delete`, `zcode login`, `providers login` / `logout` | `command`, `subject` (the provider or account name; never the secret) |
| `data_erasure` | `zcode session delete`, `zcode project purge` | `command`, `subject` (the session id or path; empty for `--all` and `--older-than`) |
| `trust_change` | `zcode trust allow` / `revoke`, accepting the startup trust dialog, `trust hook-allow` / `hook-revoke`, `trust marketplace allow` / `block` / `unblock` | `command`, `subject` (the path or prefix) |
| `config_write` | `/config set` or the `Config` tool wrote a key to the user config file | `key`, `file` (never the value) |
| `key_rotation` | `zcode session rotate-key` | `command` |
| `policy_sync` | A policy bundle or managed settings were fetched from the control plane and applied | `kind`, `path` of the verified cache, `sha256` of the payload, `version`, `signature_verified` |
| `api.auth.denied` | The local API refused a request | `protocol`, `method`, `profile`, `role`, `reason` |
| `mcp_notification`, `mcp_instructions_delta`, `preprocessor_result` | As named | server/method, counts |

`session_start` and `session_resume` carry the same `session` value as
the `actor.session` on every following line, so a SIEM can join the
opening event to the session it opens. A resumed run emits
`session_resume` only.

### Approval states

`tool_invocation.approval_state` (and `tool_start`) says who or what let
the call run; `approval_reason` says it in words. The same names appear
in `exec --json` output and in session transcripts.

| State | Meaning |
|---|---|
| `user_approved` | A person answered the permission prompt (or the host's `--permission-prompt-tool` / SDK approver answered for one) |
| `session_approved` | Covered by an "always allow" a person gave earlier in this session |
| `rule_approved` | A settings or `--allowedTools` allow rule matched; for a compound Bash command, every part matched an allow rule or is a built-in read-only command |
| `hook_approved` | A `PreToolUse` or `PermissionRequest` hook allowed it |
| `flag_approved` | `--auto-approve-high`, or an approved plan, allowed a call that would otherwise have prompted |
| `bypass_approved` | Permission prompts were bypassed: `--dangerously-skip-permissions` or `bypassPermissions` mode |
| `auto_approved` | The permission mode or risk tier allowed it without asking (a LOW-tier read, `acceptEdits` on an edit, the sandbox standing in for the prompt) |
| `denied` | Refused by a rule, the mode, a hook or a person |
| `blocked` | Refused by policy or a hard gate (including `audit_fail_closed`) |

Until 0.12.117, `--dangerously-skip-permissions`, `--auto-approve-high`,
allow rules and hook allows were all recorded as `user_approved`.

### Tool records

`tool_invocation` carries:

| Field | Meaning |
|---|---|
| `call_id` | The `call_id` of the call's `tool_start`; `null` for a call refused before it could start |
| `tool_name`, `risk_tier`, `approval_state`, `approval_reason`, `exit_status`, `start_ts`, `end_ts` | What ran, how risky, who allowed it, how it ended |
| `args` | The argument string, truncated to 4096 bytes and secret-redacted; `[REDACTED-BODY]` when bodies are redacted |
| `args_truncated` | Whether `args` was cut at the cap |
| `args_chars`, `args_sha256` | Length and SHA-256 of the full, untruncated arguments |
| `output` | What the tool returned (secret-redacted); `[REDACTED-BODY]` when bodies are redacted |
| `output_chars`, `output_sha256` | Length and SHA-256 of the output |
| `args_hash` | Legacy 64-bit Wyhash, kept for existing consumers. Not a cryptographic commitment; do not rely on it as evidence |

Every call that runs gets exactly one `tool_start` and one
`tool_invocation`, so counting `tool_invocation` still counts tool calls.
A `tool_start` whose `call_id` never reaches a `tool_invocation` is a
call that did not finish while zcode was recording: zcode was killed (a
closed terminal, `kill -9`, an OOM kill) or crashed while it ran, or it
is still running. `audit verify` lists them.

## Bodies and redaction

**By default the log holds no prompt, response, argument or output
text.** `privacy_redact_prompt_bodies` defaults to `true`, and then the
values under the body-bearing keys (`prompt`, `text`, `content`, `input`,
`output`, `response`, `message`, `body`, `system`, `user_message`,
`assistant_message`, `args`, `params`, `focus`) are replaced with
`"[REDACTED-BODY]"`, at any depth and whatever their JSON type. What
remains is the decision trail: event, tool name, risk, approval state and
reason, exit status, timings, lengths and SHA-256 digests.
`--no-session-persistence` keeps bodies out whatever the setting says.

A digest lets someone holding the log confirm a guess at a short body (a
password typed as a prompt, say), even though it does not reveal it.

With `privacy_redact_prompt_bodies = false` bodies are written in
plaintext -- the audit log is **not** encrypted, unlike the session
transcript -- for 90 days by default. `model_prompt` then records only
the part of the rendered prompt that changed since the previous round of
the same session: the previous prompt's first `prompt_offset` bytes and
last `prompt_tail` bytes are unchanged, and `prompt` is what lies between
(`prompt = previous[0..prompt_offset] ++ prompt ++ previous[len - prompt_tail..]`;
both are 0 on the first round). A round adds its history in the middle,
so the log no longer grows with the square of the conversation.

Every payload is a JSON object: a payload that is not one is wrapped as
`{"text": ...}` before redaction, so privacy mode always has keys to work
with and fails closed. Model-facing blobs are UTF-8-sanitised before they
are serialised (invalid sequences become U+FFFD, the `args` cap cuts on a
codepoint boundary), because `std.json` writes invalid UTF-8 as an array
of byte integers, which no text redactor can see into.

**Secret redaction** runs on every payload before hashing, bodies or not.
It is structural: the payload is parsed, every decoded string (keys
included) is scanned, every string under a key whose name contains
`token`, `secret`, `key`, `credential`, `password`, `passwd`, `auth`,
`api_key`, `apikey` or `private_key` is replaced, and the result is
re-serialised, so the output always parses as JSON. The scan replaces
with `[REDACTED]`:

- PEM private-key blocks (`-----BEGIN ... PRIVATE KEY-----` to the END
  line, or to the end of the text when it is cut off);
- known token prefixes at the start of a word: `sk-`, `AIza`, `xoxb-`,
  `xoxp-`, `xoxa-`, `xoxr-`, `xoxs-`, `xapp-`, `ghp_`, `gho_`, `ghu_`,
  `ghs_`, `ghr_`, `github_pat_`, `glpat-`, `glu_`, `AKIA`, `ASIA`,
  `sk_live_`/`sk_test_`/`rk_*`/`pk_*`, `SG.`, `npm_`, `pypi-`, `hf_`,
  `dop_v1_`, `shpat_`, and JWTs (`eyJ...`);
- database and broker URLs (`postgres://`, `mysql://`, `mongodb://`,
  `redis://`, `amqp://` and their TLS forms) in full, and the userinfo of
  any other URL (`https://user:pass@host` becomes `https://[REDACTED]@host`);
- `Authorization:` header values, and `Bearer` / `Basic` credentials;
- the value of `name=value` / `name: value` assignments whose name is a
  credential (`password`, `secret`, `token`, `api_key`, `client_secret`,
  `aws_secret_access_key`, names ending `_token`, `_secret`, `_password`,
  `-token`, ..., and upper-case `*_KEY` environment variables);
- base64 runs of 40 or more characters with mixed case and digits that
  are not paths (AWS secret access keys, unarmoured key material);
- other runs of 20 or more `[A-Za-z0-9_.-]` characters with mixed case
  and digits.

The scan is linear in the payload size. It is pattern-based: a secret in
prose ("the password is hunter2"), a novel token format, or a low-entropy
secret without a telling name is not caught, so keep bodies redacted
wherever prompts can carry customer data.

## Verification

```sh
zcode audit verify                                      # every retained day in ~/.zcode/logs
zcode audit verify ~/.zcode/logs/audit-20566.jsonl      # one file
zcode audit verify /evidence/host1/logs                 # a collected directory
zcode audit verify /evidence/host1/logs --key /evidence/host1.key
```

With no path, every `audit-<day>.jsonl` in `~/.zcode/logs` is verified in
order, each day's link to the previous one is checked, and the newest
file is checked against the sealed head and its copy in `~/.zcode`. Given
a directory, the same is done for that directory and its own
`audit.head`. Given a file, that file's chain is checked, and the sealed
head next to it when it describes that file.

The key is `hmac.key` next to the log unless `--key` names another file,
so a log directory collected from an endpoint verifies anywhere,
including from an analyst's own account. Verification is **strictly
read-only**: it creates no file and no key, and runs before zcode loads
its configuration or starts its logger.

One line per finding is printed, then a summary line whose first word is
the verdict. Exit codes:

| Exit | Verdict | Meaning |
|---|---|---|
| 0 | `OK` | Every entry verifies, the days link up, and the files end where the sealed head says |
| 1 | `FAIL` | An entry, the chain, a link or the sealed head was altered |
| 2 | `UNVERIFIABLE` or `error:` | Could not verify: no log there, no key, wrong key, unreadable path; or part of the log was written under a key that has since been replaced |
| 3 | `LEGACY` | What is there verifies, but part of it predates anchoring (written by zcode 0.12.117 or earlier), or the sealed head is absent, so removal of the newest entries or files cannot be ruled out there |
| 4 | `MISSING` | Entries were cut from the end of a file, a day file or the sealed head was removed, the chain was reset after its key was lost, or the writer recorded a gap (`audit.anomaly`) |

When there are several findings the exit code is the worst of them, in
the order 1, 4, 2, 3. Notes (`note:` lines) do not change it: tool calls
that started with no recorded outcome, entries written after the sealed
head by a writer that stopped before moving it, an empty file.

Logs written by 0.12.117 and earlier carry no links and no head, and
those versions wrote without a lock: two sessions forked the chain, or
overwrote each other's lines so that a surviving line chains from one
that is gone. Such a break cannot be told apart from an edit, so inside
the part of a file written by those versions a chain break is reported
as `LEGACY`, not as tampering, and verification carries on after it. That
part of a log is therefore no evidence against editing. The first write
by a newer zcode into such a file records an `audit.chain` mark
(`anchored_from`), and from that line on the file is held to the full
standard: an edit there is `FAIL`. The first new day file links to the
last legacy one.

## Remote shipping

With `control_plane_url` + `control_plane_token` set and
`cloud_telemetry_opt_in = true`, every entry the logger writes -- session,
API, permission and chain records included -- is POSTed to
`<control_plane_url>/v1/audit/events` as it is written, as
`{event, payload, ts, hmac, actor, chain}`: the same `ts`, the same
redacted `payload` and the same `hmac` as the local line. `chain` is
`{day, line, seq, prev_hash, hash, anchor_mac}`: where the entry sits in
the endpoint's chain and the MAC of the sealed head written right after
it. A collector can therefore deduplicate by `(ts, event, hmac)`, spot a
dropped delivery (a `seq` gap), check continuity (`prev_hash` equals the
previous event's `hash`), and notice a later local truncation (the
endpoint's log ends before the last `seq` it holds). Re-verifying an
entry's HMAC needs the endpoint's key.

Delivery is one POST per event, inline, with no retry and no on-disk
spool: a collector outage drops records, and the drop is reported as a
warning (and in `/errors`); the `seq` gap is what the collector sees.
Treat the control-plane copy as best-effort until durable shipping lands.

## Write failures

A failed write (disk full, permissions) warns once on stderr and in
`/errors`. The next write that succeeds records the gap as an
`audit.anomaly` of kind `write_failed`, with the count and the error.

If the logger cannot start at all (the log directory cannot be created or
written, the disk is full, `hmac.key` is unreadable, malformed or open to
other users), zcode prints what is wrong and how to fix it, and keeps
going on a logger that records nothing. `zcode doctor` and
`zcode doctor enterprise` (text and `--json`) report it as a failed
`audit_log` check and exit 1; `audit verify` does not need the logger.
zcode never advises deleting `hmac.key`: entries written under a key
cannot be verified without it.

`audit_fail_closed = true` (managed-lockable) makes tools refuse to run
while the log cannot be written: a call whose `tool_start` cannot be
written is refused as `blocked`, with a message naming the log directory
and what to do, and model rounds fail rather than go unrecorded. With it
off (the default) tools keep running and the gap is recorded later.

## Threat model

| Attack | Without the key | With the key (the same user, or the agent through a shell tool) |
|---|---|---|
| Single-line edit | Caught: that line's HMAC fails | Not caught locally |
| Line deletion or insertion mid-file | Caught: the next line no longer chains | Not caught locally |
| Cutting the newest entries | Caught: the file ends before the sealed head; once another session appends, its `audit.anomaly` says so | Not caught locally (the head can be re-sealed) |
| Deleting a whole day | Caught: the next day's link, or the head, points at it | Not caught locally |
| Deleting the log directory, key included | Caught by the next session through the head's copy in `~/.zcode`, recorded as a reset | Caught the same way unless that copy is removed too |
| Deleting all of `~/.zcode` | Not caught locally | Not caught locally |
| Replacing the head with an older one | Caught when its copy in `~/.zcode` is newer | Not caught locally |
| Re-attributing an entry to another host/user/session | Caught: `actor` is inside the HMAC | Not caught locally |
| Dropped control-plane delivery | Seen by the collector as a `seq` gap | Seen by the collector |
| Any of the above after shipping | The collector's copy is unchanged | The collector's copy is unchanged |

The last column is the honest limit of a local log: the user it belongs
to can rewrite it. Ship it to a collector that user cannot write to if
the log has to stand as evidence against that user.

Protect the key file and preserve it when verifying archived logs:

```sh
chmod 600 ~/.zcode/logs/hmac.key
chown $(id -u):$(id -g) ~/.zcode/logs/hmac.key
```

## Reporting

Report audit-log anomalies via the channel in `SECURITY.md`.
