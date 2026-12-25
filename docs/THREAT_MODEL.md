# Threat Model -- zcode

**Last updated:** 2026-12-24
**Version:** 0.12.118

---

## Overview

zcode is a terminal-first AI coding agent that executes tool calls (file I/O, shell commands, git operations, HTTP requests) on behalf of an AI model. The default deployment is a local single-user CLI and does not require application-level authentication; it relies on the operating system's user/session boundary. Bearer/OIDC authentication is an optional control for API, IDE bridge, and daemon-like surfaces that cross that local boundary. This document maps trust boundaries, attack surfaces, mitigations, and residual risks.

---

## Trust Boundaries

| Boundary | Description |
|----------|-------------|
| **User -> CLI** | User provides prompts, config, and approval decisions inside the OS-authenticated local session. Trusted. |
| **CLI -> AI Provider** | Network call to external API. Model responses are untrusted input. |
| **CLI -> MCP Server** | Network/stdio call to external tools. Responses are untrusted input. |
| **CLI -> Local Filesystem** | File reads/writes within workspace. Sandbox-enforced boundary. |
| **CLI -> Shell** | Subprocess execution. Highest-risk boundary. |
| **CLI -> Remote Daemon** | HTTP server for session handoff, on loopback only. Other local users and web pages can reach it. |
| **CLI -> Control Plane** | Policy sync and audit event upload. Network-exposed boundary. |
| **Plugin/Hook -> CLI** | Third-party code executes in the CLI lifecycle. Partially trusted. |

---

## Attack Surfaces

### 1. AI Model Response Injection

**Threat:** A malicious or compromised AI model returns responses containing:
- Prompt injection attempting to override system instructions
- Tool calls with malicious arguments (e.g., `rm -rf /`, exfiltration commands)
- Malformed JSON/XML designed to exploit parser vulnerabilities

**Mitigations:**
- Risk-tiered approval gates (LOW/MEDIUM/HIGH/BLOCKED) with user confirmation for high-risk actions. Together with the permission rules these are the primary boundary in front of every Bash call, and they do not depend on the OS sandbox
- Sandbox profiles (read-only, workspace-write, no-network) restrict tool capabilities in-process: workspace path containment, the `read-only` mutation refusals and the `no-network` refusals all hold whether or not the OS sandbox is running
- **The OS shell sandbox is opt-in.** It wraps Bash children in `sandbox-exec` (macOS) / `bwrap` (Linux), and it runs when either `sandbox.enabled` is `true` in a settings file or the operator named zcode's own profile (`sandbox = "..."` in a config file, or `--sandbox <profile>`). With nothing asking, Bash children run unwrapped. This matches the documented default ("The sandbox is off by default"), and it is also what makes the documented read-only command set runnable at all: `/bin/ps` is set-uid root on macOS and Seatbelt refuses to exec a set-uid binary categorically, so an always-on sandbox made `ps aux` -- a command the permission docs promise runs without a prompt -- fail with `Operation not permitted`
- The credential floor is NOT part of the sandbox and applies either way: zcode's own provider credentials, the loader overrides and the named third-party credential list are removed from every Bash child under a profile that asks for isolation, wrapped or not
- Policy-based tool blocking and shell pattern blocking still run before execution for fast rejection and better error messages
- Destructive shell command detection (`rm -rf`, `mkfs`, `dd if=`, etc.)
- Workspace path containment with symlink escape protection

**Residual risk:** With the OS sandbox off -- the default -- a Bash command that the permission layer approved is not additionally confined by the kernel, so its writes and network access are bounded by the approval decision rather than by a namespace or a Seatbelt profile. Turn the sandbox on for defence in depth. When it IS on, shell isolation fails closed if no supported backend is available, unless `ZCODE_ALLOW_UNISOLATED_SHELL=1` is explicitly set. The enforced shell sandbox primarily protects write and network boundaries; it is not a complete confidentiality boundary for arbitrary host reads outside the workspace.

### 2. Parser Exploitation

**Threat:** Malformed model responses or MCP messages exploit parser bugs to cause:
- Denial of service (infinite loops, memory exhaustion)
- Logic errors leading to unintended tool execution

**Mitigations:**
- All parsers use bounded input sizes (16KB headers, 4MB files, 16MB HTTP responses)
- Every JSON parse goes through one depth-limited entry point (`rt.json_safe`): a document nested deeper than 256 levels is refused before it is parsed, so the recursive code that walks parsed values (tool calls, tool arguments, MCP schemas, session records) cannot overflow the stack
- Fuzz harnesses (`zig build fuzz-core`, `fuzz-mcp`, `fuzz-tools`) cover the model-output parsers, JSON normalisation, the wire protocol and MCP websocket framing; the core and MCP sets include a nesting-depth case
- Zig's safety checks (bounds checking, integer overflow detection in debug/ReleaseSafe)

**Residual risk:** ReleaseFast builds disable safety checks for performance; published binaries are ReleaseSafe. CI unit, integration and fuzz tests run in Debug, `cli_smoke` runs on ReleaseSafe, and every release binary is executed on its own OS and architecture before signing.

### 3. Secret Leakage

**Threat:** API keys, tokens, or credentials leak through:
- Accidental inclusion in files written by the agent
- Exposure in audit logs
- Transmission to AI providers in prompts
- Inclusion in session exports or shared bundles

**Mitigations:**
- Secret scanning before file write, edit, and git commit operations
- Secret redaction in audit logs (known prefixes + high-entropy detection)
- Gitleaks configuration for repository-level scanning
- Transcripts, prompt history, titles and checkpoints are encrypted at rest by default (AES-256-GCM), each record bound to its session and position. The key is in the OS keychain, or in a file under `~/.zcode` where there is none
- Audit records leave out prompt, response, argument and output text by default
- Stored MCP credentials are tied to the server's scope and address, so a repository's server of the same name does not receive them

**Residual risk:** Secret detection is pattern-based. Novel token formats or low-entropy secrets may not be detected. Base64-encoded secrets without mixed case may bypass the high-entropy heuristic.

### 4. Remote Daemon Exposure

**Threat:** The remote session daemon is an HTTP server that could be:
- Reached by other users of the same machine, or by a web page through the browser (DNS rebinding)
- Subject to denial-of-service attacks
- Used for session hijacking if tokens are compromised

**Mitigations:**
- Binds to loopback only; there is no option to listen on another address
- Checks `Host` and `Origin`, so a web page cannot drive it
- Roles limit what a principal may do; creating a session that skips permission prompts needs the owner role
- Bearer token authentication required for all requests
- Rate limiting per IP and globally
- 128-bit cryptographically random tokens
- Security headers (CSP, X-Content-Type-Options, Referrer-Policy)

**Residual risk:** No TLS: traffic is plaintext on loopback. Reaching the daemon from another machine means running your own TLS-terminating proxy in front of it.

### 5. Plugin and Hook Supply Chain

**Threat:** Malicious plugins or hooks execute arbitrary code in the CLI lifecycle.

**Mitigations:**
- Hook fingerprinting with SHA-256 and interactive trust prompts
- Marketplace allow/block policy for plugin sources, which managed config can lock (`plugin_marketplace_allowlist`, `_blocklist`, `_managed_only`)
- A repository's own plugin catalog is used only once that repository is trusted
- SHA-256 integrity verification for marketplace downloads
- User-scope hooks are auto-trusted. Project hooks need `zcode trust allow` in an interactive session and, by default, on a managed machine. On an unmanaged machine a headless run (`--print`, `exec`, SDK) runs a never-trusted project's settings.json hooks and `.mcp.json` servers unless `ZCODE_WORKSPACE_TRUST=never`, `workspaceTrust`, `--bare`, `--setting-sources user` or `--restricted` says otherwise. `zcode hooks list` shows them and whether a headless run would execute them

**Residual risk:** Once a hook is trusted, it runs with full CLI privileges. A compromised marketplace source could serve malicious updates between trust checks.

### 6. MCP Server Compromise

**Threat:** A malicious MCP server returns crafted responses to:
- Inject tool calls or override agent behavior
- Exfiltrate workspace data through tool arguments
- Exploit MCP message parsers

**Mitigations:**
- MCP tool calls go through the same approval/sandbox gates as built-in tools
- OAuth authentication with PKCE flow for authenticated MCP servers
- Bounded message parsing with size limits

**Residual risk:** MCP servers with broad tool permissions could still perform authorized but unintended actions. zcode passes request headers to `curl` through a private (0600) temporary file that it deletes when the request ends; if zcode itself is killed with SIGKILL at that moment, the file stays in the temporary directory until the system clears it.

### 7. Control Plane Trust

**Threat:** A compromised control plane could push:
- Malicious policy bundles that weaken security settings
- False audit events that mask real activity

**Mitigations:**
- Policy and managed-settings bundles are ed25519-signed and checked against a public key pinned in managed config; a version number and an expiry stop replay
- With no pinned key, a bundle can only add restrictions. Its `sha256` field detects a damaged transfer, not a forged bundle
- If the control plane is unreachable, the last verified bundle stays in force; `control_plane_policy_sync_required` stops zcode instead
- Policy file permissions restricted to 0o600
- Policy validation rejects unknown keys and invalid values
- Audit sync failures are logged but do not block operations

**Residual risk:** Whoever holds the bundle signing key can push any policy. Keep it offline and separate from the control-plane server.

---

## Data Flow Summary

```
User Input --> CLI Parser --> Config/Policy Loading --> Provider Selection
                                                            |
                                                     AI Model API
                                                            |
                                                    Response Parsing
                                                            |
                                              Tool Call Extraction
                                                            |
                                    Risk Classification + Approval Gate
                                                            |
                                              Sandbox Enforcement
                                                            |
                                         Tool Execution (file/shell/git/MCP)
                                                            |
                                              Audit Logging
```

---

## Recommendations for Enterprise Deployment

1. **Turn the OS shell sandbox on and name a profile** for untrusted or experimental models -- it is opt-in, so set `sandbox.enabled` to `true` in settings.json (optionally with `allowUnsandboxedCommands: false`) or pass `--sandbox workspace-write` / `--sandbox no-network`. A profile on its own selects the in-process boundary; one of those two switches is what also wraps Bash children in the kernel sandbox
2. **Keep session encryption on and lock it** (`session_encryption_enabled = true`), and set `keychain_require_os_backend = true` so the key is never kept in a file next to the data
3. **Pin a bundle key when using control plane sync** (`control_plane_bundle_pubkey`), so only bundles you signed can loosen anything
4. **Deploy remote daemon behind a TLS-terminating reverse proxy** if exposing beyond localhost
5. **Require bearer/OIDC auth only for API, IDE bridge, or daemon deployments that cross the local user boundary**
6. **Review and trust hooks explicitly** before allowing workspace-level hooks
7. **Set `block_destructive_shell = true`** in policy (enabled by default)
8. **Monitor audit logs** and integrate with SIEM via the control plane sync endpoint
9. **Use `strict` approval mode** for high-security environments
