# MCP servers

zcode is an MCP client. It speaks stdio JSON-RPC, streamable HTTP, and
WebSocket (`ws://` / `wss://`), keeping persistent bidirectional sessions for
long-lived stdio and WebSocket servers.

## Adding a server

```bash
zcode mcp add figma https://mcp.figma.com/mcp     # streamable HTTP
zcode mcp add figma ws://127.0.0.1:8765/mcp       # WebSocket
zcode mcp list
zcode mcp test <server>
zcode mcp remove <server>
```

Servers can also come from files, which is where an existing setup usually
lives. All of these are merged with the `zcode mcp add` registry:

| Source | Scope |
| --- | --- |
| `./.mcp.json` | project |
| `~/.claude.json` | user |
| enterprise-managed config | fleet |
| plugin-contributed servers | plugin |
| `~/.zcode/mcp/servers.json` | the `zcode mcp add` registry |

Per run:

```bash
zcode --mcp-config ./servers.json --print "list the available tools"
zcode --mcp-config '{"mcpServers":{"demo":{"command":"./demo-server"}}}' --print "..."
zcode --mcp-config ./servers.json --strict-mcp-config --print "..."
```

`--mcp-config` is repeatable and takes a path or inline JSON.
`--strict-mcp-config` uses *only* those servers and ignores `.mcp.json` and your
own servers. A managed MCP file still takes over completely, and the managed
allow/deny lists still apply. `--safe-mode` connects to no MCP server at all.

## WebSocket servers

A `ws://` / `wss://` server connects directly, or through an `HTTP_PROXY` /
`HTTPS_PROXY` / `ALL_PROXY` proxy using an HTTP `CONNECT` tunnel (with
`Proxy-Authorization: Basic` when the proxy URL carries `user:pass@`).
`NO_PROXY` exempts a host by exact name or domain suffix, or `*` for all; port
and CIDR entries are not interpreted on this transport. Only an `http://` proxy
is supported here: an `https://` or `socks` proxy makes the connection fail
with a message saying so.

`wss://` verifies the server against `CURL_CA_BUNDLE`, else `SSL_CERT_FILE`
(the named file replaces the trust store, as it does for curl), else the
system store.

Every read is bounded: the `101` upgrade and `initialize` must finish within
`MCP_TIMEOUT` (30 s by default), any other request within its own wall clock,
and a tool call also within the idle window described under
[Time limits on a tool call](#time-limits-on-a-tool-call). One reassembled
message is capped at 16 MiB.

## Chrome bridge

With `browser_bridge_enabled` (or `--chrome`), zcode listens on
`127.0.0.1:<browser_bridge_port>` for one browser extension speaking MCP over
WebSocket. A connection is accepted only when its upgrade request comes from a
`chrome-extension://` Origin and carries the per-run token as
`ws://127.0.0.1:<port>/?token=<token>`. While the bridge runs, the port and
token are in `~/.zcode/chrome-bridge.json` (mode 0600, removed on exit), for a
native-messaging host or other local companion to hand to the extension. Set
`ZCODE_CHROME_EXTENSION_ID` to accept only that one extension's Origin. A new
connection replaces the current one only after it has authenticated and
finished the MCP handshake; anything else is answered `403` and closed, and a
connection that sends nothing is dropped after 5 seconds.

## Inspecting a server

```bash
zcode mcp tools <server>
zcode mcp resources <server>
zcode mcp templates <server>
zcode mcp read <server> <uri>
zcode mcp prompts <server>
zcode mcp prompt <server> <name> '{"nodeId":"123"}'
zcode mcp complete <server> '{"type":"ref/prompt","name":"code_review"}' language py
zcode mcp subscribe <server> <uri>
zcode mcp unsubscribe <server> <uri>
zcode mcp notifications <server>
zcode mcp log-level <server> info
```

The same surface exists as slash commands inside a session (`/mcp`,
`/mcp tools`, `/mcp read`, ...) - see the
[slash-command reference](../reference/slash-commands.md).

Tool schemas discovered from a connected server are injected into the prompt
dynamically, so the model can call them without any per-server wiring.

## Authentication

```bash
zcode mcp auth status
zcode mcp auth login <server>
zcode mcp auth logout <server>
```

For HTTP-style servers, OAuth discovery and PKCE login are automatic. A
`ws://` / `wss://` server is probed through its HTTP equivalent. Discovery is
checked so that a server cannot steer the login elsewhere: its protected-resource
metadata must name this server as the `resource` (RFC 9728), the
authorization-server metadata is fetched from the URL derived from that
metadata's `authorization_servers` entry (RFC 8414) and its `issuer` must match
it, every OAuth endpoint must be https (or loopback), and an `iss` in the
browser callback must equal the issuer -- required when the server advertises
it (RFC 9207). zcode prints the authorization server's host before it opens the
browser. A non-standard `authorization_uri` challenge parameter is ignored.
When discovery cannot find the endpoints, pass the authorization URL
explicitly:

```bash
zcode mcp auth login <server> 'oauth:https://example.com/auth?redirect_uri={{callback_url}}&state={{state}}'
```

The page has to send the token back to that callback together with the same
`state`; a callback without it is refused.

Credentials are persisted in `~/.zcode/mcp/auth.json` and refreshed when the
server supports it. HTTP servers get the auth header propagated on every call;
stdio servers get it through the environment.

A credential is bound to the server it was issued for: the URL (scheme, host,
port and path) of a remote server, or the command line of a stdio one, as that name
resolved when you logged in. It is sent only to a server with the same binding,
never to another server that merely has the same name -- a cloned repository's
`.mcp.json`, a plugin or an agent file can declare a `github` server too, and
an approved project server wins the name (until you approve it, your own server
of that name stays in use). When the binding does not match, zcode logs a
warning and connects without the credential; run `zcode mcp auth login <server>`
for that server if you mean to trust it. A credential stored by an older zcode
(no binding yet) is used only for your own user-scope server of that name, and
is bound to it on first use.

`zcode mcp approve <name>` records the server's definition as `.mcp.json` holds
it at that moment (`~/.zcode/mcp/approvals.json`). If the command, arguments,
environment, URL or headers change later, the approval no longer counts and the
server waits for a new one. In a folder you trust (`zcode trust allow`), its
servers start without per-server approval, changed or not.

## Client capabilities zcode offers servers

- **roots** - the workspace roots the server may reference.
- **sampling** - a server can ask the model a question
  (`sampling/createMessage`), including nested inside a tool, resource or
  prompt call.
- **elicitation** - a server can ask the *user* a question
  (`elicitation/create`), answered either from the interactive prompt or by an
  `Elicitation` hook. In an unattended `zcode -p` run there is no prompt, so a
  hook is the only way to answer; with none configured the request is declined
  straight away. See
  [Hooks](hooks.md#elicitation-answers-an-mcp-server-and-is-the-only-route-in--p).

## Time limits on a tool call

Two deadlines bound one `tools/call`, and they answer different questions.

The **wall clock** asks "has this call run too long". It is the server entry's
own `timeout` field in milliseconds when it set one (values under 1000 are
ignored), otherwise `MCP_TOOL_TIMEOUT`, whose default of 100000000 ms is about
28 hours and so is effectively no limit.

The **idle window** asks "has this server gone quiet". A call that produces no
response and no progress notification for the window aborts with an error
result rather than sitting on the wall clock -- which is what stops a silent
stdio server holding an unattended run open until something outside zcode kills
it. Any byte the server sends resets the window, so a server that reports
progress is never cut off for being slow. The window defaults to 30 minutes for
a stdio server and 5 minutes for an HTTP, SSE, WebSocket or connector one;
`CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT` replaces it in milliseconds, `0` turns the
check off, a value under 1000 is raised to one second, and the window is capped
at the effective wall-clock budget. A server entry whose `timeout` is at least
1000 raises its own idle window to at least that `timeout`, so a server that
declared a long hard limit is never aborted for idleness before it.

The abort ends the one tool call, not the turn: the model gets a `tool_result`
with `is_error: true` naming the variable, and the session to that server is
dropped so the next call reconnects. zcode applies the idle window on the stdio
and WebSocket transports, where it reads the server's bytes itself; an HTTP,
SSE or connector call is bounded by the per-request connection budget instead.

## Sandbox interaction

MCP calls are network calls. Under `--sandbox no-network`, every
`mcp__<server>__<tool>` call and every built-in tool that sends a request to an
MCP server is refused: `mcp_invoke`, `ReadMcpResourceTool`,
`ListMcpResourcesTool`, `mcp_prompt_get`, `mcp_complete`, the subscription,
logging and listing tools and `McpAuth`; see
[Permissions and sandboxing](permissions-and-sandbox.md). Under a managed
`egress_allowlist`, the server host has to be on the list.
