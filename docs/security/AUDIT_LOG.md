# zcode audit log

zcode writes a tamper-evident audit log to `~/.zcode/logs/` while any
session is running. The log is intended to survive:

- a malicious user on the same host who gains write access to the log
  file between process restarts,
- accidental truncation or partial flushes,
- replacement of single entries with forged content.

It is NOT a replacement for a centralized SIEM; for enterprise
deployments, ship the log to a remote collector via the control plane.

## Format

One JSON object per line (`JSONL`). Each line contains:

| Field | Type | Meaning |
|---|---|---|
| `ts` | integer | Unix seconds when the entry was written |
| `event` | string | Event type (`tool_invocation`, `model_prompt`, `api.auth.denied`, etc.) |
| `payload` | string | Event payload, already secret-redacted. JSON-encoded as a string, so a SIEM pipeline parses it in a second stage |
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
- `prev_hash` is the SHA-256 of the previous line (including trailing
  newline). Line 1's `prev_hash` is 32 zero bytes.
- the `actor` fields are folded into the HMAC in the order above,
  separated by `0x1f`, so an entry cannot be re-attributed to another
  host, user or session without breaking verification. An entry with no
  `actor` field contributes nothing to the HMAC, so logs written before
  the envelope existed still verify.
- The HMAC key lives at `~/.zcode/logs/hmac.key`, is exactly 32 raw
  bytes, and must be mode `0600`. zcode refuses to start if it cannot
  read/create that key or if group/world has any access to it.

## Rotation and retention

- File name: `audit-<day_bucket>.jsonl` where `day_bucket = unix_ts / 86400`.
- Default retention: **90 days**. Files older than the cutoff are
  deleted on startup.
- Tune via `audit_retention_days` in `config.toml`. Set it to `0`
  to disable audit-log cleanup.

## Integrity model

Because every line's HMAC covers the previous line's hash, you cannot:

- change a line without invalidating every subsequent HMAC, or
- delete a line without the next line failing to chain.

An attacker who forges the HMAC key itself can defeat the chain.
Protect the key file and preserve it when verifying archived logs:

```sh
chmod 600 ~/.zcode/logs/hmac.key
chown $(id -u):$(id -g) ~/.zcode/logs/hmac.key
```

## Redaction

Before hashing, every payload passes through `redactSecrets` which
drops known-shaped secrets (Anthropic, OpenAI, GitHub, AWS, Slack,
Stripe, JWT, PEM private keys, DB connection strings) and any JSON
value under a key named `password`, `token`, `secret`, `credential`,
`api_key`, `auth`, or `authorization`.

If `privacy_redact_prompt_bodies = true` is set in `config.toml`, a
second pass replaces values under prompt-carrying keys (`prompt`,
`text`, `content`, `input`, `output`, `response`, `message`, `body`,
`system`, `user_message`, `assistant_message`, `args`, `params`) with
`"[REDACTED-BODY]"`. Token counts, tool names, timings, and event
types are preserved so the log remains operationally useful.

That pass works by JSON key, so it **fails closed**: a payload that is
not a JSON object cannot be redacted by key and is replaced in its
entirety by `"[REDACTED-BODY]"`. Every event zcode writes uses a JSON
payload for this reason; a non-JSON payload loses its metadata rather
than leaking a body.

Inside a JSON object the pass is **structural**, not textual: the payload
is parsed and the value under a body-bearing key is replaced whatever its
JSON type -- string, array, object or number -- at any nesting depth. A
textual pass that only blanked string values would have left a body
behind whenever the serialiser chose another shape for it, and it does:
`std.json` writes a byte slice that is not valid UTF-8 as an **array of
byte integers** rather than a string, so one invalid byte anywhere in a
prompt used to turn `{"prompt":"..."}` into
`{"prompt":[83,69,67,...]}` and carry the whole body through.

For the same reason every model-facing blob (prompt, response, tool
arguments, tool output) is UTF-8-sanitised before it is serialised --
invalid sequences become U+FFFD, and the `args` cap cuts on a codepoint
boundary. `redactSecrets` scans *text*, so it cannot fail closed the way
the privacy pass does: a `ghp_...` token rendered as a list of numbers
matches no known prefix. Sanitising at the point of serialisation is what
keeps both redactors effective.

## Session lifecycle events

| Event | Written when |
|---|---|
| `session_start` | A new session is created |
| `session_resume` | An existing session is reopened (`--resume` / `--continue`) |

Both carry `{session, cwd, provider, model, interactive}`, and the
`session` value always matches the `actor.session` on every following
line, so a SIEM can join the opening event to the session it opens. A
resumed run emits `session_resume` only: `session_start` is never written
for a session that already existed.

## Tool arguments

`tool_invocation` records the tool arguments three ways:

| Field | Meaning |
|---|---|
| `args` | The argument string, truncated to 4096 bytes, secret-redacted, and blanked entirely under `privacy_redact_prompt_bodies` |
| `args_truncated` | Whether `args` was cut at the cap |
| `args_sha256` | SHA-256 over the full, untruncated arguments -- a commitment an auditor can check a candidate string against |
| `args_hash` | Legacy 64-bit Wyhash, kept for existing consumers. Not a cryptographic commitment; do not rely on it as evidence |

## Verification

```sh
zcode audit verify                            # today's log
zcode audit verify ~/.zcode/logs/audit-20566.jsonl   # a specific log
```

Output:

- `OK: N entries verified in <path>.` -- chain is intact from line 1
  to line N.
- `FAIL: chain break at line K: <reason>` -- line K is the first
  tampered or malformed entry; exit code 1.

## Remote shipping

With `control_plane_url` + `control_plane_token` set and
`cloud_telemetry_opt_in = true`, every audit entry is POSTed to
`<control_plane_url>/v1/audit/events` as it is written, as
`{event, payload, ts, hmac, actor}` -- the same `ts`, the same redacted
`payload` and the same `hmac` as the local line, so the remote ingest can
deduplicate by `(ts, event, hmac)` and auditors can re-verify the chain
after ingest.

Delivery is one POST per event, inline, with no retry and no on-disk
spool: a collector outage drops records, and the drop is reported as a
warning (and in `/errors`) but leaves no gap marker in the log. Treat
the control-plane copy as best-effort and the local file as the record of
truth until durable shipping lands.

## Threat model

| Attack | Caught by |
|---|---|
| Single-line edit | Subsequent HMAC mismatch |
| Line deletion | Next line's `prev_hash` is wrong |
| File truncation after restart | `reseedPrevHashFromFile` chain continues from the last complete line, so any gap produces a break |
| Rollback to older file | `SHA256SUMS` / external archive comparison (operator process) |
| Re-attributing an entry to another host/user/session | `actor` is inside the HMAC |
| HMAC key theft | Not caught -- protect the file-backed key with filesystem permissions |
| Dropped control-plane delivery | Not caught -- delivery is best-effort; see "Remote shipping" |

## Reporting

Report audit-log anomalies via the channel in `SECURITY.md`.
