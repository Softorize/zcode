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
`--strict-mcp-config` uses *only* those servers, ignoring `.mcp.json` and
managed config. `--safe-mode` disables scoped MCP config entirely for the run.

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
`ws://` / `wss://` server is probed through its HTTP equivalent. When discovery
cannot find the endpoints, pass the authorization URL explicitly:

```bash
zcode mcp auth login <server> 'oauth:https://example.com/auth?redirect_uri={{callback_url}}'
```

Credentials are persisted in `~/.zcode/mcp/auth.json` and refreshed when the
server supports it. HTTP servers get the auth header propagated on every call;
stdio servers get it through the environment.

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

## Sandbox interaction

MCP calls are network calls. Under `--sandbox no-network`, `mcp_invoke` and
every `mcp::*` tool is refused; see
[Permissions and sandboxing](permissions-and-sandbox.md). Under a managed
`egress_allowlist`, the server host has to be on the list.
