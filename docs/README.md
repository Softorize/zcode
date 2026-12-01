# zcode documentation

## Start here

- [Getting started](getting-started.md) - install, provision a provider key,
  first prompt, headless use.
- [Coming from Claude Code](guides/coming-from-claude-code.md) - zcode reads an
  existing `~/.claude` setup as-is. This page says exactly which files, and what
  wins when both exist.
- [Troubleshooting](troubleshooting.md) - the failures with the most confusing
  symptoms, by exact error string.

## Reference

Generated from the binary and the source tables, so they cannot drift:

- [CLI reference](reference/cli.md) - every subcommand and flag.
- [Slash commands](reference/slash-commands.md) - every interactive command.
- [Accepted configuration keys](reference/configuration-keys.md) - all 118
  `config.toml` keys with type and allowed values.

Hand-written:

- [Configuration](reference/configuration.md) - the config files, the
  precedence between them, `settings.json` interop, and the keys an operator
  actually has to set.
- [Providers](reference/providers.md) - every provider, its key and base-URL
  environment variables, and `openai-compatible` for an on-prem vLLM /
  llama.cpp / LM Studio server over plain HTTP on a private network.
- `man zcode` - [docs/man/zcode.1](man/zcode.1).

## Guides

- [Permissions and sandboxing](guides/permissions-and-sandbox.md)
- [Hooks](guides/hooks.md)
- [MCP servers](guides/mcp.md)
- [Plugin API](PLUGIN_API.md)
- [Editor / IDE JSON-lines protocol](IDE_PROTOCOL.md)

## Operations and compliance

- [Enterprise readiness](enterprise/READINESS.md)
- [Sandboxing internals](security/SANDBOXING.md)
- [Audit log format](security/AUDIT_LOG.md)
- [Release verification](security/VERIFY_RELEASE.md)
- [Threat model](THREAT_MODEL.md)
- [Fleet deployment](fleet/README.md)
- [Release packaging](RELEASES.md)
- [GitHub App setup](GITHUB_APP.md)
- Compliance: [data flow](compliance/DATA_FLOW.md),
  [SOC 2 controls](compliance/SOC2_CONTROLS.md),
  [GDPR DPA](compliance/GDPR_DPA.md)

> Release-distribution pages (`RELEASES.md`, `fleet/*`,
> `security/VERIFY_RELEASE.md`) describe the packaging and verification
> pipeline. **No GitHub release has been published yet**, so the download URLs
> in them do not resolve. Build from source until the first tag lands - see
> [Getting started](getting-started.md).

## Project

- [Architecture decision records](adr/)
- [Zig 0.17 migration notes](MIGRATION_0.17.md)
- [Zig 0.16 migration notes](MIGRATION_0.16.md)
- [Parity roadmap](PARITY_ROADMAP_V2.md)
