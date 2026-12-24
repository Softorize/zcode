# zcode Plugin API v1

`zcode` loads plugins from two scopes:

- User: `~/.zcode/plugins/<plugin-name>/plugin.json`
- Workspace: `.zcode/plugins/<plugin-name>/plugin.json`

Workspace plugins are intended for trusted repos. Use `zcode trust allow` before enabling repo-local automation.

`zcode plugins install` copies a plugin into one of these from a
[marketplace catalog](#marketplace-catalogs).

## Manifest

Each plugin directory must contain a `plugin.json` manifest.

```json
{
  "name": "review-plus",
  "version": "0.1.0",
  "description": "Extra review heuristics",
  "entrypoint": "plugin.sh",
  "compatibility": "zcode-plugin-api/v1",
  "isolation": "subprocess",
  "permissions": ["git", "read"],
  "events": ["pre-tool-use", "post-tool-use", "session-start", "session-end", "review-start"],
  "commands": [
    { "name": "review-plus.quick", "description": "Fast review template" }
  ]
}
```

## Supported fields

- `name`: stable plugin id.
- `version`: plugin version string.
- `description`: short user-facing summary.
- `entrypoint`: relative or absolute executable path.
- `compatibility`: currently `zcode-plugin-api/v1`.
- `isolation`: metadata field. Current runtime model is `subprocess`.
- `permissions`: declared capabilities. Current runtime exposes these for review and policy, not hard enforcement.
- `events`: lifecycle events the plugin wants to receive.
- `commands`: optional command declaration. Takes a path, an array of paths
  (each a flat `.md` command file or a directory of them), or an object map of
  command name to a value that sets exactly one of `source` (a Markdown file
  relative to the plugin root) or `content` (the body inline, so a plugin can
  ship a command with no file at all). An entry may also carry `description`,
  `argumentHint`, `model` and `allowedTools`, which win over the `source`
  file's frontmatter. Declaring a command this way REPLACES the default
  `commands/` scan: to keep the folder and add more, list it
  (`["./commands/", "./extras/"]`). A refusal is part of that replacement --
  a declared path that is rejected drops its command and does NOT fall back to
  `commands/`, or the rejection would load the very file it refused.
  Every declared path must resolve inside the plugin root and must exist; one
  that escapes as written, escapes through a symlink, or -- on macOS and Linux
  -- contains a backslash anywhere in it is refused, and the plugin loads
  without that command.

  What replaces the scan is a value that declares a command: a path string, an
  array holding at least one path string, or an object map. A value that
  declares none does not, so `commands/` keeps working under it: the legacy
  `[{ "name", "description" }]` metadata array shown in the example above
  (which still parses, and contributes listing metadata only), an empty array,
  `null`, and a malformed scalar. An array object that carries a `source` or
  `content` of its own is a real declaration and does replace the scan.
- `lspServers`: optional array of language-server configs (see below).

## LSP servers (`lspServers`)

A plugin may declare one or more language servers in an optional `lspServers`
array. This is an OVERRIDE layer, not the only source: `zcode` ships a built-in
default table (zls for `.zig`, pyright for `.py`, gopls for `.go`, etc.) that
works with zero configuration. A plugin entry is merged over those defaults and
WINS on an extension collision, so a plugin can either add a server for a new
extension or fully replace a built-in for an extension it cares about. (This is
a deliberate divergence from Claude Code, which sources LSP servers only from
plugins; the built-in defaults preserve zcode's zero-config UX.)

```json
{
  "lspServers": [
    {
      "name": "vue-language-server",
      "command": "vue-language-server",
      "args": ["--stdio"],
      "env": { "NODE_ENV": "production" },
      "workspaceFolder": "/abs/project",
      "extensionToLanguage": { ".vue": "vue" },
      "initializationOptions": { "typescript": { "tsdk": "/usr/lib/tsdk" } },
      "startupTimeout": 45000,
      "maxRestarts": 5
    }
  ]
}
```

- `name` (required): server identity; an entry with no `name` is skipped.
- `command`: binary to spawn (defaults to `name`).
- `args`: argv after the command (defaults to `["--stdio"]`).
- `env`: extra `KEY: value` environment overrides.
- `workspaceFolder`: explicit workspace root; absent uses the session cwd.
- `extensionToLanguage`: ext -> languageId map; drives routing + `didOpen`.
- `initializationOptions`: opaque JSON spliced into the `initialize` params
  (required by some servers such as vue-language-server).
- `startupTimeout`: handshake timeout in ms (default 30000).
- `maxRestarts`: crash-recovery cap (default 3).

A malformed or absent `lspServers` is ignored (backward compatible).

## Lifecycle events

- `pre-tool-use`
- `post-tool-use`
- `session-start`
- `session-end`
- `review-start`

Current runtime execution:

- `pre-tool-use`: fired before tool execution and may block by exiting non-zero.
- `post-tool-use`: fired after tool execution.
- `session-start`: fired when interactive or one-shot sessions start.
- `review-start`: fired before `zcode review` and `/review`.
- `session-end`: reserved in the manifest/event vocabulary for compatibility and future expansion.

## Runtime model

- Plugins are executed as subprocesses.
- `entrypoint` should be an executable file.
- Non-zero exit status blocks `pre-tool-use` and may annotate later lifecycle calls.
- Plugin stdout is treated as the primary status/output channel.

## Environment

`zcode` exposes these variables to plugin subprocesses:

- `ZCODE_PLUGIN_NAME`
- `ZCODE_PLUGIN_VERSION`
- `ZCODE_PLUGIN_SCOPE`
- `ZCODE_PLUGIN_EVENT`
- `ZCODE_PLUGIN_PERMISSIONS`
- `ZCODE_CWD`
- `ZCODE_TOOL_NAME`
- `ZCODE_TOOL_ARGS`
- `ZCODE_TOOL_OUTPUT`
- `ZCODE_TOOL_SUCCESS`

## Marketplace catalogs

A catalog is a JSON array of entries:

```json
[
  {
    "name": "review-plus",
    "kind": "plugin",
    "description": "Extra review heuristics",
    "source": "https://plugins.company.internal/review-plus-1.2.0.tar.gz",
    "source_sha256": "<hex SHA-256 of the archive>",
    "version": "1.2.0",
    "dependencies": ["review-core"]
  }
]
```

`kind` is `plugin` or `command`. `name` is a plain identifier (letters, digits,
`.`, `_`, `-`). `source` is a URL, an absolute path, a `file://` URL, or a path
relative to the catalog.

zcode reads three kinds of catalog, each under its own catalog name:

| Catalog | Name | Installs into |
|---|---|---|
| `~/.zcode/marketplace.json` | `user` | `~/.zcode/plugins/`, `~/.zcode/commands/` |
| `<repo>/.zcode/marketplace.json` | `workspace` | `<repo>/.zcode/plugins/`, `<repo>/.zcode/commands/` |
| Registry sources (`zcode marketplace add <name> <url> <sha256>`) | the source's name | `~/.zcode/plugins/`, `~/.zcode/commands/` |

A repository's catalog is **ignored until the repository is trusted** with
`zcode trust allow`, and even then its entries install into that repository
only, never into your user directories that every other project shares.

`zcode plugins marketplace` lists entries as `name@catalog`. When two catalogs
list the same name, a bare name is an error that lists the candidates; name the
one you mean, e.g. `zcode plugins install corp-lint@user`. `plugins update`
follows the same rule and only touches the copy in the chosen entry's own
install directory. Dependencies resolve inside the root entry's catalog.

Every source passes the source policy and an integrity check before a byte is
copied:

- a remote URL, or a local `.tar.gz`/`.tgz`, needs `source_sha256` and is
  unpacked in-process: only plain files and directories, no absolute or `..`
  member names, no links, at most 4096 entries and 64 MiB unpacked, a 32 MiB
  archive;
- a local directory or `.md` file inside the user or workspace catalog's own
  directory is vouched for by that catalog while no allow prefix is configured.
  Any other local path must match an allow prefix
  (`zcode trust marketplace-allow`). No source may match a block prefix
  (`zcode trust marketplace-block`);
- on a managed machine `plugin_marketplace_allowlist`,
  `plugin_marketplace_blocklist` and `plugin_marketplace_managed_only` in
  managed config outrank the user's prefixes, and every entry must carry
  `source_sha256` (a plugin directory has to be shipped as a `.tar.gz`). See
  the [fleet README](fleet/README.md#plugin-sources).

Each installed plugin gets a `.zcode-install.json` recording its source and
catalog. `zcode plugins uninstall <name>` removes the user-scope copy, or else a
copy zcode installed into the current workspace (one with that record); it
never deletes a plugin the repository ships itself. Under a managed source allowlist, a plugin whose recorded source is
not allowed, or that has none, loads disabled; so does a `--plugin-dir`
directory outside the allowlist. An administrator's `policy_plugins.json`
force-disables plugins by `name@local` (and `name@<catalog>`); while that file
is present but not valid JSON, every plugin loads disabled and installs are
refused.

`--plugin-url` is not supported: zcode refuses to start when it is given,
rather than run without the plugin.

## Compatibility goals

- Keep manifest parsing backward compatible inside `zcode-plugin-api/v1`.
- Allow simple shell-script plugins first, without requiring a separate SDK.
- Preserve user-scope plugins across workspaces.
- Keep workspace plugins visible but tied to trusted repos.
- Expand from lifecycle hooks to richer command/marketplace surfaces without breaking existing manifests.
