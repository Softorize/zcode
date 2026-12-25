# zcode IDE / API Protocol

`zcode api serve` exposes a lightweight JSON-lines protocol over stdio.

Each request is a single JSON object on one line:

```json
{"id":"1","method":"status","params":{}}
```

When API auth is enabled, include an auth object or an Authorization-style
field on each request:

```json
{"id":"1","method":"status","auth":{"bearer":"<token>"},"params":{}}
{"id":"2","method":"run","auth":{"id_token":"<hs256-or-rs256-jwt>"},"params":{"prompt":"summarize repo"}}
```

Each response is a single JSON object on one line:

```json
{"id":"1","ok":true,"result":{"cwd":"/repo","provider":"openai","model":"gpt-4.1"}}
```

A request that fails gets `"ok":false` and an `error` string under its own
`id`, and the server goes on to the next line. That includes a handler error
such as an unknown session id (`{"id":"3","ok":false,"error":"SessionNotFound"}`).
A line that is not JSON, or not a JSON object, has no usable `id`, so its reply
carries `"id":"0"`:

```json
{"id":"0","ok":false,"error":"invalid JSON request"}
```

A line longer than 1 MiB is skipped and answered with
`{"id":"0","ok":false,"error":"RequestTooLarge","limit_bytes":1048576}`. The
server stops only at end of input, when it cannot read or write, or after
10 MiB of input in total (it then writes a last `RequestTooLarge` line with
`"reason":"per-connection total exceeded"`).

## Transport

- command: `zcode api serve`
- encoding: UTF-8 JSON
- framing: one JSON request/response per line
- trust boundary: local child process owned by the editor or wrapper

## Capability Profiles

`ZCODE_API_PROFILE` constrains which methods the stdio server accepts:

- `read-only`: status, registry lists, and session list only. **This is the
  default** when neither `api_profile` nor `ZCODE_API_PROFILE` is set, and it is
  also what an unparseable value falls back to -- unset is never more permissive
  than malformed, so `run` and `diff.apply` always require an explicit opt-in.
- `editor`: default for the VS Code extension in a trusted workspace; enables prompt execution, review, patch apply, and session handoff/import but blocks raw session export.
- `full`: all protocol methods. Must be selected explicitly.

Integrations should choose the narrowest profile they need and avoid logging raw request or response bodies unless a user explicitly enables debug logging.

Authentication fails closed: configuring any credential mechanism
(`api_bearer_token`, or any part of an OIDC issuer/audience/JWKS triple)
makes a credential mandatory on every request, whether or not
`api_auth_required` is set. With no credential mechanism configured the
stdio server stays open to its local parent process and logs a warning to
stderr at startup naming the active profile.

`ZCODE_API_ROLE` or `api_role` can further restrict methods by RBAC role:

- `viewer`: status, list, and review-style reads.
- `auditor`: viewer plus raw session export.
- `editor`: prompt execution, patch apply, session import/share/handoff.
- `owner`: all known methods.

The value must be one of `none`, `viewer`, `auditor`, `editor` or `owner`.
Anything else (a typo such as `veiwer`) stops `zcode api serve` at startup
with a message; it is never read as "no role".

With OIDC, the token's `role` claim is the principal's role, but only up to
the configured `api_role`: the effective role is the lower of the two, so a
token can narrow the operator's role and never widen it. With no `api_role`
the token's role applies as is (the profile still caps it). A token without a
`role` claim gets `none`, which no method accepts, and a `role` claim that
names no role is refused. A static `api_bearer_token` has no role of its own:
`api_role`, if set, is its role.

Managed config can set `api_profile`, `api_role`, `api_auth_required`,
`api_bearer_token`, and the `api_oidc_*` settings. HS256 uses
`api_oidc_hs256_secret`; RS256 uses a pinned JWKS from
`api_oidc_jwks_json`, `api_oidc_jwks_file`, or `api_oidc_jwks_url`
with a local cache.

ID-token verification rules:

- The configuration decides the algorithm: an HS256 secret means HS256, a
  JWKS source means RS256, and a token whose header names another `alg` is
  refused. Configuring both an HS256 secret and a JWKS source is refused:
  every ID token is rejected until one is removed, and `api serve` says so on
  stderr at startup.
- The HS256 secret must be at least 32 bytes; a shorter one is named at
  startup and every HS256 token is refused.
- RSA keys under 2048 bits are never used.
- `iss` must match exactly, `aud` must contain the configured audience, and
  `exp` must not have passed. `nbf` and `iat`, when present, may be at most
  60 seconds in the future.
- With `api_oidc_jwks_url`, a token whose `kid` is not in the cached JWKS
  triggers one refetch of the JWKS, at most once a minute, so keys an IdP has
  just rotated in work without waiting for the cache TTL. Inline and file JWKS
  are pinned and never refetched.

Environment fallbacks
exist for wrappers: `ZCODE_API_AUTH_REQUIRED`,
`ZCODE_API_BEARER_TOKEN`, `ZCODE_API_OIDC_ISSUER`,
`ZCODE_API_OIDC_AUDIENCE`, `ZCODE_API_OIDC_HS256_SECRET`,
`ZCODE_API_OIDC_JWKS_JSON`, `ZCODE_API_OIDC_JWKS_FILE`, and
`ZCODE_API_OIDC_JWKS_URL`.

## Methods

- `status`
- `run`
- `review`
- `diff.apply`
- `agents.list`
- `plugins.list`
- `commands.list`
- `session.list`
- `session.export`
- `session.share`
- `session.import`
- `session.handoff`

Use `zcode api schema` to print the machine-readable method list.

## Example

```bash
printf '%s\n' \
  '{"id":"1","method":"status","params":{}}' \
  '{"id":"2","method":"run","params":{"prompt":"summarize repo"}}' |
zcode api serve
```

## Intended integrations

- editor extensions
- local desktop wrappers
- CI or daemon-side orchestration
- inline review tools that need `review` output without screen scraping

## VS Code extension

The first-party extension (`extensions/vscode`) spawns `zcode api serve` and
speaks this protocol.

- `zcode.binaryPath` and `zcode.apiProfile` are machine-scoped: they are read
  from user settings only, so a workspace's `.vscode/settings.json` cannot
  choose the program that is run or raise the profile.
- When API auth is on, run **zcode: Set API Token**. The token is kept in VS
  Code's secret storage, not in settings, and sent as `auth.bearer` on every
  request (never written to the protocol log, raw mode included). With no
  saved token the extension sends the `ZCODE_API_BEARER_TOKEN` it was started
  with, if any. **zcode: Clear API Token** removes it.
- In Restricted Mode (an untrusted workspace) the extension starts `api serve`
  with the `read-only` profile: **zcode: Status** works, and the commands that
  run prompts, reviews, apply patches or share, hand off or import sessions
  ask you to trust the workspace first. The manifest declares this as
  `untrustedWorkspaces: limited`. Virtual workspaces are not supported.

## Share daemon (`session.handoff`)

`session.handoff` (like `zcode daemon handoff <id>`) saves a share bundle
and, when the local share daemon is running (`zcode daemon start`), returns
`url=`, `web=` and `import=` lines for it. The `url=` and `web=` links carry
a handoff token (`?token=zh1....`) that opens that one bundle only and stops
working after 15 minutes; run the handoff again for new links. They never
carry the daemon's own token. The `import=` command carries no token at all:
run on the same machine, `zcode session import` mints a handoff token itself
from the 0600 state file and sends it as an `Authorization` header from a 0600
curl config file, so neither shell history nor `ps` sees a credential. Given a
link that does carry a token, it moves that token into the header the same
way.

The daemon's token lives in `~/.zcode/daemon/state.json` (mode 0600);
`daemon start` prints that path, not the token. Every route except `/status`
and the landing page needs it as `Authorization: Bearer <token>`. It is not
accepted in a query string. Handoff tokens are accepted on `/share/<bundle>`
and `/view/<bundle>`, in the query or as a bearer header. A request whose
`Host` is not `127.0.0.1`, `localhost` or `[::1]` with the daemon's port is
answered 421, and one with a foreign `Origin` 403, so a DNS-rebound web page
cannot use the daemon.

`ZCODE_DAEMON_ROLE` sets the bearer token's role (`owner` when unset): `/metrics`
and `/otel` need `auditor`, `POST /sessions` and the session stream need
`editor`, and a session with `dangerously_skip_permissions` needs `owner`. A
value that is not a role stops the daemon at startup. Unauthenticated requests
are rate limited separately from authenticated ones, at most 32 connections
are served at once (more get 503), and each request has 10 seconds to arrive.
The daemon's output goes to `~/.zcode/daemon/daemon.log`.

## Notes

- `session.list` returns both a rendered `output` string and a structured `sessions` array with `id` and `updated_ts`.
- `diff.apply` accepts a unified diff in `params.patch` and routes it through the same git apply path used by the CLI.
