const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("../core/std_io.zig");
const types = @import("../core/types.zig");
const mcp_client = @import("../mcp/client.zig");
const browser_bridge = @import("../mcp/browser_bridge.zig");
const desc = @import("tool_descriptions.zig");
const mcp_name = @import("../core/mcp_name.zig");
const env_mod = @import("../core/env.zig");
const tool_search_policy = @import("../core/tool_search_policy.zig");
const mcp_tool_admission = @import("../core/mcp_tool_admission.zig");
const comptime_str = @import("../core/comptime_str.zig");

pub const builtin_schemas = [_]types.ToolSchema{
    // tools-02: the snake_case primaries for shell/file_read/file_write/
    // file_edit used to be advertised as SEPARATE schema entries alongside
    // their PascalCase (Bash/Read/Write/Edit) counterparts below, so the
    // model saw the same capability twice every turn. The reference never
    // double-advertises a capability. Dispatch (tool_dispatch.zig) still
    // accepts the snake_case spellings as aliases -- only the ADVERTISED
    // schema entries were removed here.
    .{
        .name = "git_status",
        .description = desc.GIT_STATUS,
        .json_schema = "{\"type\":\"object\",\"properties\":{}}",
        .usage_hint = desc.GIT_STATUS_USAGE,
        .is_read_only = true,
    },
    .{
        .name = "git_apply",
        .description = desc.GIT_APPLY,
        .json_schema = "{\"type\":\"object\",\"properties\":{\"patch\":{\"type\":\"string\"}},\"required\":[\"patch\"]}",
        .usage_hint = desc.GIT_APPLY_USAGE,
    },
    .{
        .name = "mcp_servers_list",
        .description = "List all configured MCP servers with their names and transport types",
        .json_schema = "{\"type\":\"object\",\"properties\":{}}",
        .usage_hint = "Use this tool first to discover available MCP servers before calling other mcp_* tools. Returns server names and transports.",
        .is_read_only = true,
    },
    .{
        .name = "mcp_tools_list",
        .description = "List available tools on a configured MCP server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"}},\"required\":[\"server\"]}",
        .usage_hint = "Use after mcp_servers_list to discover what tools a specific server provides. Always show the complete tool list with descriptions to the user. Then use mcp_invoke to call them.",
        .is_read_only = true,
    },
    .{
        .name = "mcp_invoke",
        .description = "Invoke MCP tool via configured server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"},\"tool\":{\"type\":\"string\"},\"payload\":{\"type\":\"string\"}},\"required\":[\"server\",\"tool\"]}",
        .usage_hint = "Use to call a specific tool on an MCP server. Discover tools first with mcp_tools_list. Pass payload as JSON string matching the tool's input schema.",
    },
    .{
        // tools-missed-68: reference-exact name (tool_name_map.zig already
        // canonicalized "mcp_resources_list" -> "ListMcpResourcesTool"; the
        // schema itself was never advertised under that name, so a model
        // calling "ListMcpResourcesTool" per its reference training got an
        // unresolved-tool error). "mcp_resources_list" stays a dispatch-only
        // legacy synonym (tool_dispatch.zig).
        .name = "ListMcpResourcesTool",
        .description = "List MCP resources for a configured server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"}},\"required\":[\"server\"]}",
        .is_read_only = true,
    },
    .{
        .name = "mcp_resource_templates_list",
        .description = "List MCP resource templates for a configured server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"}},\"required\":[\"server\"]}",
        .is_read_only = true,
    },
    .{
        // tools-missed-68: reference-exact name, same rationale as
        // ListMcpResourcesTool above.
        .name = "ReadMcpResourceTool",
        .description = "Read MCP resource contents from a configured server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"},\"uri\":{\"type\":\"string\"}},\"required\":[\"server\",\"uri\"]}",
        .is_read_only = true,
    },
    .{
        // tools-13: list the direct children of a directory resource, as
        // distinct from ReadMcpResourceTool (single resource) and
        // mcp_resources_list (the server's ENTIRE resource list).
        // Implemented by prefix-filtering listResources() results to those
        // whose URI is an immediate child of `uri` -- see handleMcpResourceReadDir.
        .name = "ReadMcpResourceDirTool",
        // Provenance: the ReadMcpResourceDirTool description (its parameter lines) was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Lists the direct children of a directory resource on an MCP server, not the server's whole resource list.\n- server: which configured MCP server to ask\n- uri: the URI of the directory resource\nWorks only with a server that has declared resources.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"},\"uri\":{\"type\":\"string\"}},\"required\":[\"server\",\"uri\"]}",
        .is_read_only = true,
    },
    .{
        .name = "mcp_prompts_list",
        .description = "List MCP prompts for a configured server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"}},\"required\":[\"server\"]}",
        .is_read_only = true,
    },
    .{
        .name = "mcp_prompt_get",
        .description = "Get an MCP prompt from a configured server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"},\"prompt\":{\"type\":\"string\"},\"arguments_json\":{\"type\":\"string\"}},\"required\":[\"server\",\"prompt\"]}",
        .is_read_only = true,
    },
    .{
        .name = "mcp_complete",
        .description = "Request MCP argument completion suggestions from a configured server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"},\"ref_json\":{\"type\":\"string\"},\"argument\":{\"type\":\"string\"},\"value\":{\"type\":\"string\"}},\"required\":[\"server\",\"ref_json\",\"argument\"]}",
    },
    .{
        .name = "mcp_subscribe",
        .description = "Subscribe to MCP resource update notifications for a configured server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"},\"uri\":{\"type\":\"string\"}},\"required\":[\"server\",\"uri\"]}",
    },
    .{
        .name = "mcp_unsubscribe",
        .description = "Unsubscribe from MCP resource update notifications for a configured server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"},\"uri\":{\"type\":\"string\"}},\"required\":[\"server\",\"uri\"]}",
    },
    .{
        .name = "mcp_notifications",
        .description = "Read queued MCP notifications, optionally filtered by server",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"}}}",
        .is_read_only = true,
    },
    .{
        .name = "mcp_logging_set_level",
        .description = "Set MCP server log verbosity level",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\"},\"level\":{\"type\":\"string\"}},\"required\":[\"server\",\"level\"]}",
        .usage_hint = "Set the log verbosity for an MCP server. Common levels: debug, info, warning, error.",
    },
    .{
        .name = "Bash",
        .description = desc.SHELL,
        .json_schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"timeout\":{\"type\":\"integer\",\"description\":\"Timeout in milliseconds. Default 120000, max 600000.\"},\"description\":{\"type\":\"string\",\"description\":\"Brief human-readable description of what this command does\"},\"run_in_background\":{\"type\":\"boolean\",\"description\":\"Run command in background and return immediately\"},\"dangerouslyDisableSandbox\":{\"type\":\"boolean\",\"description\":\"Set true to run this command with the sandbox disabled (full host access). Use only when sandboxing genuinely blocks a needed operation. Ignored when enterprise policy locks the sandbox.\"}},\"required\":[\"command\"]}",
        .usage_hint = desc.SHELL_USAGE,
    },
    .{
        .name = "Glob",
        .description = desc.GLOB,
        // Provenance: the text of Glob's `pattern` and `path` parameter descriptions was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\",\"description\":\"Glob pattern the file paths must match.\"},\"path\":{\"type\":\"string\",\"description\":\"Directory to search. Leave the field out to search the current working directory, and never send \\\"undefined\\\" or \\\"null\\\" in its place. When given, it must be an existing directory.\"},\"max_results\":{\"type\":\"integer\",\"description\":\"Maximum number of matching paths to return. Results are capped at 100 regardless; a smaller value narrows further. Use smaller values for large codebases.\"}},\"required\":[\"pattern\"]}",
        .usage_hint = desc.GLOB_USAGE,
        .is_read_only = true,
    },
    .{
        .name = "Grep",
        .description = desc.GREP,
        // tools-20: the reference defaults `output_mode` to "files_with_matches"
        // when omitted (cc_strings.txt: 'Defaults to "files_with_matches"'),
        // the opposite of zcode's previous content default. `-A`/`-B` are now
        // exposed separately (asymmetric before/after context); `context`/`-C`
        // stays as a documented symmetric alias. `head_limit`/`offset` add
        // client-side pagination over the combined output.
        // bench-r8 advertised-tool-schema-weight: at 1.8 KB this was the
        // heaviest input_schema in the advertised set, and most of it was
        // prose that the GREP description already carries (multiline, the
        // output modes, glob-vs-type). Every field is still here with its
        // name, type and enum intact -- only the restatements are gone.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"max_results\":{\"type\":\"integer\"},\"ignore_case\":{\"type\":\"boolean\",\"description\":\"rg -i.\"},\"-i\":{\"type\":\"boolean\",\"description\":\"Alias for ignore_case.\"},\"multiline\":{\"type\":\"boolean\",\"description\":\". matches newlines; required for a cross-line pattern.\"},\"-A\":{\"type\":\"integer\",\"description\":\"Lines after each match (content mode only).\"},\"-B\":{\"type\":\"integer\",\"description\":\"Lines before each match (content mode only).\"},\"context\":{\"type\":\"integer\",\"description\":\"Symmetric -A/-B (rg -C); either of those overrides it.\"},\"-C\":{\"type\":\"integer\",\"description\":\"Alias for context.\"},\"glob\":{\"type\":\"string\",\"description\":\"File filter, e.g. '*.zig', '*.{ts,tsx}' (rg --glob).\"},\"type\":{\"type\":\"string\",\"description\":\"Language filter, e.g. 'zig', 'py' (rg --type).\"},\"output_mode\":{\"type\":\"string\",\"enum\":[\"content\",\"files_with_matches\",\"count\"],\"description\":\"Defaults to files_with_matches when omitted.\"},\"head_limit\":{\"type\":\"integer\",\"description\":\"Cap on returned lines/entries, applied after offset.\"},\"offset\":{\"type\":\"integer\",\"description\":\"Lines/entries to skip before head_limit.\"}},\"required\":[\"pattern\"]}",
        .usage_hint = desc.GREP_USAGE,
        .is_read_only = true,
        // tools-10: Grep caps tighter than the global default so a repo-wide
        // search never floods history. Mirrors GrepTool.ts:164 (20k).
        .max_result_size_chars = 20_000,
    },
    .{
        .name = "Read",
        .description = desc.FILE_READ,
        // tools-19: `file_path` is the reference-exact primary property name
        // (cc_system_prompt_2.1.261.md "### Read": "Parameters: file_path
        // (required), offset, limit, pages."). `path` stays listed as a
        // back-compat alias -- dispatch already accepts both. `pages` is new:
        // a PDF page range like "1-5", parsed in handleFileRead and forwarded
        // to the existing offset/limit-driven readPdfAsText path.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"file_path\":{\"type\":\"string\",\"description\":\"Absolute path to the file to read.\"},\"path\":{\"type\":\"string\",\"description\":\"Alias for file_path.\"},\"max_bytes\":{\"type\":\"integer\"},\"offset\":{\"type\":\"integer\",\"description\":\"1-indexed line number to start reading from. Use to page through large files.\"},\"limit\":{\"type\":\"integer\",\"description\":\"Max lines to return starting from offset. 0 reads to EOF.\"},\"allow_large\":{\"type\":\"boolean\",\"description\":\"Set true to read a whole file, or a long line range, that is over the usual byte and token limits -- the read is then sized against the room left in the session's context window instead. Use it when you genuinely need all of it, e.g. the user asked for the entire file; otherwise page with offset/limit. Images, PDFs and notebooks keep their own limits.\"},\"pages\":{\"type\":\"string\",\"description\":\"PDF page range, e.g. \\\"1-5\\\" (max 20 pages/request; required for PDFs over 10 pages).\"}},\"required\":[\"file_path\"]}",
        .usage_hint = desc.FILE_READ_USAGE,
        .is_read_only = true,
        // tools-10: same Read exemption as the file_read alias above.
        .max_result_size_chars = std.math.maxInt(usize),
    },
    .{
        .name = "Write",
        .description = desc.FILE_WRITE,
        .json_schema = "{\"type\":\"object\",\"properties\":{\"file_path\":{\"type\":\"string\",\"description\":\"Absolute path to the file to write.\"},\"path\":{\"type\":\"string\",\"description\":\"Alias for file_path.\"},\"content\":{\"type\":\"string\"},\"append\":{\"type\":\"boolean\"}},\"required\":[\"file_path\",\"content\"]}",
        .usage_hint = desc.FILE_WRITE_USAGE,
    },
    .{
        .name = "Edit",
        .description = desc.FILE_EDIT,
        .json_schema = "{\"type\":\"object\",\"properties\":{\"file_path\":{\"type\":\"string\",\"description\":\"Absolute path to the file to edit.\"},\"path\":{\"type\":\"string\",\"description\":\"Alias for file_path.\"},\"old_string\":{\"type\":\"string\"},\"new_string\":{\"type\":\"string\"},\"replace_all\":{\"type\":\"boolean\"}},\"required\":[\"file_path\",\"old_string\"]}",
        .usage_hint = desc.FILE_EDIT_USAGE,
    },
    .{
        .name = "MultiEdit",
        .description = "Apply a list of edits to a single file atomically. Each edit is an object with `old_string` (required) and `new_string` (required, may be empty), plus optional `replace_all` (default false). All edits are applied in sequence; if any edit fails (not found, or not unique without replace_all), the whole operation is rejected and the file is untouched. Use this instead of chaining multiple Edit calls when you have several related changes to one file.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to the file to edit\"},\"edits\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"old_string\":{\"type\":\"string\"},\"new_string\":{\"type\":\"string\"},\"replace_all\":{\"type\":\"boolean\"}},\"required\":[\"old_string\",\"new_string\"]}}},\"required\":[\"path\",\"edits\"]}",
        // The "or script it through Bash for many files" clause bench-r20 added
        // here is reverted; see the note above `desc.FILE_EDIT_USAGE` for why
        // (Edit/Write permission rules and PreToolUse hooks are matched per tool
        // name, so they do not screen a shell rewrite).
        .usage_hint = "Use to batch several find/replace edits into one atomic operation. Edits are applied in order: later edits see the state after earlier edits completed, so you can delete a duplicate with one edit and then rely on uniqueness for the next. The whole batch rolls back if any edit fails, so the file on disk never ends up half-applied. Always Read the file first before editing. This batches edits to ONE file; for the same change across several files, use one MultiEdit (or one `replace_all` Edit) per file.",
    },
    .{
        .name = "NotebookEdit",
        .description = "Edit cells in a Jupyter notebook. Four modes: `replace` (default, overwrite the source of the cell at cell_id and clear its outputs), `insert` (add a new cell AFTER cell_id, pushing the cells after it down), `delete` (remove cell at cell_id), `append` (add a new cell at the end; cell_id is ignored). cell_id accepts either the cell's own nbformat `id` string or a 0-indexed cell position; it is required for replace/insert/delete and has no default. `insert` additionally requires cell_type (`code` or `markdown`). An edit_mode that is not one of the four, or a cell_type that is neither `code` nor `markdown`, is refused and nothing is written.",
        // tools-missed-70: `notebook_path` / `cell_id` / `new_source` are the
        // reference-exact primary property names (cc_system_prompt_2.1.261.md
        // deferred-tool one-liner: "NotebookEdit: edit a Jupyter cell
        // (notebook_path, cell_id, new_source, cell_type, edit_mode)").
        // `path` / `source` / `cell_number` stay listed as back-compat
        // aliases -- dispatch already accepts both spellings.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"notebook_path\":{\"type\":\"string\",\"description\":\"Absolute path to the .ipynb file.\"},\"path\":{\"type\":\"string\",\"description\":\"Alias for notebook_path.\"},\"new_source\":{\"type\":\"string\",\"description\":\"New cell source. Ignored for delete.\"},\"source\":{\"type\":\"string\",\"description\":\"Alias for new_source.\"},\"cell_type\":{\"type\":\"string\",\"enum\":[\"code\",\"markdown\"],\"description\":\"`code` or `markdown`. REQUIRED for insert -- a new cell has no previous type to inherit, so a typeless insert is refused and nothing is written. Optional for replace (the overwritten cell keeps its own type), ignored for delete, and defaults to `code` for append.\"},\"cell_id\":{\"type\":[\"string\",\"integer\"],\"description\":\"The cell to target: either the cell's own nbformat `id` string or a 0-indexed cell position. Required for replace/insert/delete -- there is no default. Ignored for append.\"},\"cell_number\":{\"type\":\"integer\",\"description\":\"0-indexed cell position. Alias for cell_id when targeting by position.\"},\"edit_mode\":{\"type\":\"string\",\"enum\":[\"replace\",\"insert\",\"delete\",\"append\"],\"description\":\"Default `replace`, which overwrites the source of the cell at cell_id and clears its outputs. `insert` adds a new cell AFTER cell_id. `delete` removes cell_id. `append` adds a new cell at the end and ignores cell_id. Any other value is refused.\"}},\"required\":[\"notebook_path\"]}",
        .usage_hint = "Use to modify .ipynb files. Default mode `replace` overwrites the source of the cell at cell_id (e.g. fix a bug in a code cell) and clears its outputs, so cell_id is required. Use `insert` to add a new cell AFTER cell_id, `delete` to drop an unused cell, and `append` to add a cell at the end (cell_id ignored; creates the notebook if it doesn't exist). cell_id may be the cell's nbformat `id` string or a 0-indexed position, and is required for replace/insert/delete -- an unknown id or a missing target is refused and the notebook is left untouched. Set cell_type to 'markdown' for text cells or 'code' for executable ones: `insert` requires it, `replace` keeps the overwritten cell's own type when you omit it, and `append` defaults to 'code'.",
    },
    .{
        .name = "WebFetch",
        // bench-r8 advertised-tool-schema-weight: the operator-facing details
        // that used to be here (the html_to_text source path, the
        // ZCODE_WEBFETCH_RAW override, the literal blocked metadata IPs) are
        // not decisions the model makes per call, so they cost prefill on
        // every turn for nothing. The two that DO change its behaviour -- the
        // URL form and "use gh for GitHub" -- stay.
        .description = "Fetches a URL and returns its readable text (HTML tags, scripts, styles and inline CSS are stripped; JSON and plain text pass through unchanged). Read-only; modifies no files.\n\nUsage notes:\n - The URL must be fully formed (http:// or https://)\n - Results are capped by `max_bytes` (default 32 KiB); large pages are truncated\n - For GitHub URLs prefer the `gh` CLI via Bash (e.g. `gh pr view`, `gh api repos/.../pulls/NN/comments`): clean structured JSON, auth handled\n - SSRF defense: a URL resolving to a cloud metadata endpoint, a link-local address or a private IP range is blocked. Loopback stays allowed for local dev servers",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"url\":{\"type\":\"string\",\"description\":\"Fully-formed http:// or https:// URL to fetch\"},\"prompt\":{\"type\":\"string\",\"description\":\"What to extract/answer from the fetched page. The page is summarized to answer this prompt before returning. Omit to return the raw stripped page text.\"},\"max_bytes\":{\"type\":\"integer\",\"description\":\"Max bytes to return. Default 32768 (32 KiB). Oversized responses are truncated.\"}},\"required\":[\"url\"]}",
        .usage_hint = "Use to download and read web content. For GitHub resources, prefer `gh` via Bash instead -- it handles auth and returns clean JSON. Specify max_bytes only if you need to cap large pages below the default.",
        .search_hint = "fetch and extract content from a URL",
        // tools-12: declared structured-output shape. Mirrors the reference's
        // WebFetchTool outputSchema (WebFetchTool.ts:32-46): the fetched URL,
        // HTTP status code, returned byte count, and the extracted text result.
        .output_schema = "{\"type\":\"object\",\"properties\":{\"bytes\":{\"type\":\"integer\",\"description\":\"Number of bytes returned\"},\"code\":{\"type\":\"integer\",\"description\":\"HTTP status code\"},\"result\":{\"type\":\"string\",\"description\":\"Extracted page text or prompt answer\"},\"url\":{\"type\":\"string\",\"description\":\"The fetched URL\"}},\"required\":[\"result\",\"url\"]}",
        .is_read_only = true,
    },
    .{
        .name = "WebSearch",
        .description = "Searches the web via DuckDuckGo's API and returns a list of results (title, URL, snippet).\n\nUsage notes:\n - Use when you need to find documentation, recent information, blog posts, or pages whose URL you don't already know\n - Returns structured search results -- use a follow-up WebFetch to read the full page content of a specific result\n - Results may be capped by `max_bytes` (default 32 KiB)\n - For current events, library changelogs, or time-sensitive information the model's training cutoff would miss\n - This tool is read-only",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"Search query (natural language or keywords)\"},\"max_bytes\":{\"type\":\"integer\",\"description\":\"Max bytes to return. Default 32768 (32 KiB).\"},\"allowed_domains\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Only include results whose URL host matches one of these domains.\"},\"blocked_domains\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Never include results whose URL host matches one of these domains.\"}},\"required\":[\"query\"]}",
        .usage_hint = "Use to search the web for docs, examples, or current information. Returns titles/URLs/snippets; use WebFetch to read the full content of a specific result. Good for info past the model's training cutoff.",
        .search_hint = "search the web for current information",
        // tools-12: declared structured-output shape -- the echoed query plus
        // the list of result entries (title, url, snippet).
        .output_schema = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"The search query\"},\"results\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"title\":{\"type\":\"string\"},\"url\":{\"type\":\"string\"},\"snippet\":{\"type\":\"string\"}}},\"description\":\"Matched search results\"}},\"required\":[\"query\",\"results\"]}",
        .is_read_only = true,
    },
    .{
        // tools-01: this is zcode's own pre-existing generic task-tracking
        // tool, unrelated to the reference's "Task" name (which in the
        // reference is the DEPRECATED legacy alias for the Agent/subagent-
        // launcher tool, per LEGACY_TOOL_NAME_ALIASES: `Task: "Agent"`).
        // Per package notes we keep advertising this CRUD tool under the
        // name "Task" rather than rename it -- but a call carrying
        // Agent-shaped arguments (`prompt`/`subagent_type`/`description`,
        // none of which this schema declares) is transparently routed to
        // the real Agent tool instead of here, matching the reference's
        // legacy-alias behavior. See agent_tools.canonicalToolNameForArgs.
        .name = "Task",
        .description = "Generic task operation action=create|get|update|list|stop|output|run|poll|claim",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"id\":{\"type\":\"string\"},\"title\":{\"type\":\"string\"},\"summary\":{\"type\":\"string\"},\"activeForm\":{\"type\":\"string\"},\"status\":{\"type\":\"string\"},\"output\":{\"type\":\"string\"},\"owner\":{\"type\":\"string\"},\"check_busy\":{\"type\":\"boolean\"},\"command\":{\"type\":\"string\"},\"priority\":{\"type\":\"string\"},\"deps\":{\"type\":\"string\"},\"metadata\":{\"type\":\"object\"}},\"required\":[\"action\"]}",
        .search_hint = "create, update, and track session tasks",
    },
    .{
        .name = "TaskCreate",
        // bench-r8 advertised-tool-schema-weight: the eight-bullet "when to
        // use" list and the four-bullet "when not to" list were the same
        // threshold stated twelve ways, and the "task fields" list restated
        // the input_schema shipped next to it. One threshold, one exclusion,
        // one lifecycle rule.
        // Provenance: the TaskCreate description and usage hint was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Adds a task to this session's task list, so multi-step work stays organized and the user can follow progress.\n\nReach for it without being asked when the job has 3 or more distinct steps, needs planning (plan mode included), or when the user lists several things or asks for a todo list. Record new instructions as tasks the moment they arrive. Leave it out for one straightforward task, for trivial work where tracking adds nothing, and for plain conversation.\n\nWrite titles as specific commands (\"Fix auth bug in login flow\"). A new task starts `pending`. Check TaskList first so you do not create a duplicate. Set a task in_progress before you begin it and completed as soon as it is done, adding any follow-ups you found. Dependency edges go through TaskUpdate.",
        // tools-24: `subject`/`description` are the reference-exact field
        // names (cc_system_prompt_2.1.261.md: "TaskCreate (subject,
        // description, activeForm, metadata)"); `title`/`summary` stay
        // documented aliases -- dispatch already accepts both.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"subject\":{\"type\":\"string\"},\"title\":{\"type\":\"string\",\"description\":\"Alias for subject.\"},\"description\":{\"type\":\"string\"},\"summary\":{\"type\":\"string\",\"description\":\"Alias for description.\"},\"activeForm\":{\"type\":\"string\",\"description\":\"Present-continuous label shown while the task is active (e.g. 'Running tests'). Defaults to the subject when omitted.\"},\"owner\":{\"type\":\"string\"},\"priority\":{\"type\":\"string\"},\"deps\":{\"type\":\"string\"},\"command\":{\"type\":\"string\"},\"metadata\":{\"type\":\"object\",\"description\":\"Arbitrary key-value metadata stored with the task.\"}},\"required\":[\"subject\"]}",
        .usage_hint = "Use it unprompted for work of 3+ steps or when the user lists several items; skip it for one trivial task. Titles are specific commands. Set in_progress before starting and completed right after finishing, never in a batch.",
        .search_hint = "create a task to track multi-step work",
    },
    .{
        .name = "TaskGet",
        .description = "Get task details",
        // tools-24: `taskId` is the reference-exact field name; `id` stays a
        // documented alias -- dispatch already accepts both.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"taskId\":{\"type\":\"string\"},\"id\":{\"type\":\"string\",\"description\":\"Alias for taskId.\"}},\"required\":[\"taskId\"]}",
    },
    .{
        .name = "TaskUpdate",
        .description = "Update task fields. Set the assigned agent with `owner`. Set dependency edges with `addBlocks` (comma-separated ids that THIS task blocks) and `addBlockedBy` (comma-separated ids that must complete before this task can be claimed). Edges are recorded on both sides and are idempotent.",
        // tools-24: `taskId`/`addBlocks`/`addBlockedBy` are the reference-exact
        // field names; `id`/`add_blocks`/`add_blocked_by` stay documented
        // aliases -- dispatch already accepts both.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"taskId\":{\"type\":\"string\"},\"id\":{\"type\":\"string\",\"description\":\"Alias for taskId.\"},\"title\":{\"type\":\"string\"},\"summary\":{\"type\":\"string\"},\"status\":{\"type\":\"string\"},\"output\":{\"type\":\"string\"},\"owner\":{\"type\":\"string\",\"description\":\"Agent assigned to this task.\"},\"addBlocks\":{\"type\":\"string\",\"description\":\"Comma-separated task ids that this task blocks.\"},\"add_blocks\":{\"type\":\"string\",\"description\":\"Alias for addBlocks.\"},\"addBlockedBy\":{\"type\":\"string\",\"description\":\"Comma-separated task ids that must complete before this task can be claimed.\"},\"add_blocked_by\":{\"type\":\"string\",\"description\":\"Alias for addBlockedBy.\"},\"metadata\":{\"type\":\"object\"}},\"required\":[\"taskId\"]}",
    },
    .{
        .name = "TaskClaim",
        .description = "Atomically claim a task for an agent. Sets `owner` if the task is unclaimed (or already owned by the claimant), not yet resolved, and not blocked by unresolved blockers. Rejects with a reason otherwise. Set `check_busy=true` to also refuse the claim when the agent already owns another open task.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"},\"owner\":{\"type\":\"string\",\"description\":\"Claiming agent identity.\"},\"check_busy\":{\"type\":\"boolean\",\"description\":\"Refuse if the agent already owns another open task.\"}},\"required\":[\"id\",\"owner\"]}",
    },
    .{
        .name = "TaskList",
        .description = "List tasks",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"status\":{\"type\":\"string\"}}}",
    },
    .{
        .name = "TaskStop",
        .description = "Mark task as stopped",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}},\"required\":[\"id\"]}",
    },
    .{
        .name = "TaskOutput",
        .description = "Poll a task's (or background shell's) output, or record a final result. Polling is INCREMENTAL: each call returns only the bytes written since the previous call, so repeated polls do not re-send what you already have. Pass `filter` to keep only matching lines, or `full=true` to re-read the log from the start. Passing `output` instead records a result and marks the task done.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\",\"description\":\"Task (or background shell) id.\"},\"bash_id\":{\"type\":\"string\",\"description\":\"Alias for id, for polling a background shell.\"},\"filter\":{\"type\":\"string\",\"description\":\"Regular expression; only matching lines of the new output are returned.\"},\"full\":{\"type\":\"boolean\",\"description\":\"Re-read the log from the start instead of only what is new. Does not move the incremental poll position, so the next normal poll still returns everything written since your last normal poll. Default false.\"},\"output\":{\"type\":\"string\",\"description\":\"WRITE path: record this as the task's result and mark it done. Omit when polling.\"}},\"required\":[\"id\"]}",
        .usage_hint = "Use to watch a background Bash (run_in_background) or a running task. Each poll returns only new output, with a note when output had to be skipped because more arrived than one poll carries. Use `filter` to watch for a specific line (e.g. 'error|FAIL') in a chatty dev server. Do not pass `output` unless you mean to end the task.",
    },
    .{
        .name = "TodoWrite",
        // Provenance: the TodoWrite description and usage hint was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Overwrites this session's todo checklist with a short list of the items still open. Use it on multi-step work, and keep exactly one item in_progress at any time.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"todos\":{\"description\":\"JSON array of todo strings or objects with content/text/title/activeForm and optional status\",\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"content\":{\"type\":\"string\",\"description\":\"Imperative form (e.g. 'Run tests')\"},\"text\":{\"type\":\"string\"},\"title\":{\"type\":\"string\"},\"activeForm\":{\"type\":\"string\",\"description\":\"Present continuous form shown while in_progress (e.g. 'Running tests')\"},\"status\":{\"type\":\"string\"}},\"additionalProperties\":true}}},\"required\":[\"todos\"]}",
        .usage_hint = "Use it unprompted when the work has 3 or more distinct steps, when the user gave several tasks (numbered or comma-separated), or when non-trivial work needs a plan. Skip it for one trivial task, for plain conversation, and for anything done in fewer than 3 steps. Keep exactly ONE item in_progress: never zero, never two. Mark an item completed as soon as it is finished, not in a batch. If you are blocked, leave the item in_progress and add a new 'resolve X' item. Never mark an item completed while tests fail or the work is partial. Each call replaces the whole list, so send every current item, not a delta. Prefer the object form with both `content` (imperative: \"Run tests\") and `activeForm` (present continuous: \"Running tests\"): the REPL shows the active form while the item is in_progress.",
    },
    .{
        // tools-02: absorbs the richer description that used to live on the
        // now-removed snake_case "enter_plan_mode" duplicate entry.
        .name = "EnterPlanMode",
        .description = "Switch the session into planning mode for the upcoming turns.\n\nIn planning mode the agent has access only to read-only inspection tools (Read, Grep, Glob, GitDiff, GitLog, git_status, WebFetch, WebSearch). Mutation tools (Edit, Write, Bash, RunTests, git_apply, GitCommit, OpenPR, etc.) are refused at dispatch time. Call this when the user asks for analysis, a plan, an audit, or a roadmap before any changes are made.\n\nWhen the plan is ready, call ExitPlanMode(plan=<markdown>) to surface it for the user's review-and-approve overlay. Do NOT emit the final plan as plain assistant text - the REPL gates the approval overlay on ExitPlanMode being called explicitly.",
        .json_schema = "{\"type\":\"object\",\"properties\":{}}",
        .usage_hint = "Use only at the start of a planning task. If the session is already in planning mode the call is a no-op acknowledgment.",
        .is_read_only = true,
    },
    .{
        .name = "ExitPlanMode",
        // bench-r8 advertised-tool-schema-weight: this is one of only two
        // mode-control tools still advertised on every turn, so its
        // description is kept to the decision the model actually has to make.
        // The worked examples and the "do not ask whether the plan is okay"
        // aside that used to follow are the same guidance from the other
        // direction and cost ~1.1 KB per request to restate; the rule below
        // ("implementation planning only, never research") carries them.
        // Provenance: the ExitPlanMode description was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Hands your finished plan to the user for approval and ends plan mode.\n\n- It is for plans that lay out how to implement work that writes code. For research (gathering information, searching, reading files, understanding a codebase), skip this tool and just answer.\n- Calling it is how you ask for approval. Do not also ask whether the plan looks good or whether to go ahead.\n- Resolve open questions about requirements or approach before you call it, so the plan you pass is complete and unambiguous. Ask with AskUserQuestion when this request carries it. Otherwise write the assumption into the plan, because nobody in that session can answer mid-task.",
        .json_schema = "{\"type\":\"object\",\"properties\":{}}",
        .usage_hint = "Use only after drafting the final plan for a code-writing task. Do NOT use for research or investigation tasks. The runtime keeps the session in planning flow until the user approves execution.",
    },
    .{
        .name = "AskUserQuestion",
        // bench-r8 advertised-tool-schema-weight (r2): this was briefly
        // demoted to deferred for its ~2.5 KB, and that was wrong. The
        // clarification path is named BY NAME in prompt text zcode sends on
        // every turn (`core/system_prompt.zig`'s `doing_tasks_section`, the
        // empty-workspace protocol and the plan-mode contract in
        // `core/prompt_helpers.zig`, the empty-turn and tool-call nudges in
        // `core/prompt_engine.zig` / `tools/registry.zig`, and the
        // `ExitPlanMode` description right above), so deferring it bought a
        // wasted ToolSearch hop on the one path the model takes when it is
        // already stuck -- or no clarification at all. In plan mode it was
        // worse: `collectSchemas` drops deferred tools BEFORE
        // `filterReadOnlySchemas` picks the read-only set a planning turn
        // advertises, so the turn whose own prompt says "ask ONE concrete
        // question via AskUserQuestion" advertised no way to ask one.
        //
        // bench-r16: all of that still holds for an INTERACTIVE session, and
        // it is why the demotion is conditional rather than flat. A `-p` run
        // is the case r8 did not separate out: there the schema advertises a
        // channel nothing can answer, beside an autonomy paragraph in the
        // same request that says the user "cannot answer questions mid-task".
        // Every surface listed above is now rendered per shape -- each one
        // asks the request whether it carries this tool -- so the two halves
        // move together and `canFireInSession` can defer it in that shape
        // without reopening any of the holes above.
        //
        // It is paid for the other way instead, as the budget ratchet
        // intends: ~2.5 KB -> ~1.7 KB. What went is restatement -- a
        // four-item "use this tool when" list that the first sentence
        // already covers, two worked examples of plan-referencing questions
        // the rule next to them forbids, and per-field schema descriptions
        // that `usage_hint` (which never leaves the process) still carries.
        // Provenance: the AskUserQuestion description was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Puts multiple-choice questions to the user while you work: to learn a preference, to resolve an ambiguous instruction, or to choose between implementation options.\n\n- The user can always type an answer of their own under \"Other\"; the options just save typing.\n- Put the option you recommend first and end its label with \"(Recommended)\".\n- In plan mode, ask here to settle requirements or pick an approach before the plan is final. Do not mention \"the plan\" in a question: the user sees it only once you call ExitPlanMode, and that call is the approval request.\n- CRITICAL: never ask for confirmation or permission (\"Would you like to proceed?\", \"Shall I continue?\"). Do the work instead.",
        // tools-22: `kind` (choice|text|number) lets a question be open-ended
        // instead of forcing fabricated multiple-choice options. `options` is
        // only required for the default `choice` kind (enforced in
        // ask_question.zig's parser, not in this advisory json_schema).
        .json_schema = "{\"type\":\"object\",\"properties\":{\"questions\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":4,\"items\":{\"type\":\"object\",\"properties\":{\"question\":{\"type\":\"string\"},\"header\":{\"type\":\"string\",\"description\":\"<=12-char chip label\"},\"kind\":{\"type\":\"string\",\"enum\":[\"choice\",\"text\",\"number\"],\"description\":\"Omit for multiple choice. 'text' is open-ended (no options); 'number' is a quantity (min/max, optional step/defaultValue/unit).\"},\"multiSelect\":{\"type\":\"boolean\",\"description\":\"Allow more than one pick (choice only)\"},\"min\":{\"type\":\"number\"},\"max\":{\"type\":\"number\"},\"step\":{\"type\":\"number\"},\"defaultValue\":{\"type\":\"number\"},\"unit\":{\"type\":\"string\",\"description\":\"e.g. 'seconds'\"},\"options\":{\"type\":\"array\",\"minItems\":2,\"maxItems\":4,\"description\":\"Required for choice; omit for text/number.\",\"items\":{\"type\":\"object\",\"properties\":{\"label\":{\"type\":\"string\"},\"description\":{\"type\":\"string\"},\"preview\":{\"type\":\"string\"}},\"required\":[\"label\"]}}},\"required\":[\"question\"]}}},\"required\":[\"questions\"]}",
        .usage_hint = "Provide 1-4 questions, each with a <=12-char header and 2-4 rich options (label + optional description/preview); set multiSelect to allow multiple picks. Use kind=text for an open-ended answer or kind=number (min/max) for a quantity instead of fabricating options. Use ONLY when a required fact or user choice is truly missing. NEVER use to ask 'Would you like to proceed?', 'Shall I continue?', or any confirmation question. Just execute the work.",
        .search_hint = "prompt the user with a multiple-choice question",
    },
    .{
        .name = "Skill",
        // tools-21 / bundled-skills-01: reference-exact {skill, args} contract
        // (cc_system_prompt_2.1.261.md "### Skill", verbatim). The previous
        // action=list|read|run + name=<skill> shape is kept working as a
        // legacy, non-advertised dispatch path (handleSkill) so existing
        // zcode callers/tests are unaffected, but a model calling
        // Skill({skill:"foo"}) per its reference training now actually runs
        // the skill instead of silently falling through to a listing.
        // bench-r8 advertised-tool-schema-weight: 1.5 KB of description on
        // every turn. Trimmed to the invocation contract and the two
        // mistakes that actually happen (invented names, re-invoking an
        // already-expanded skill); the background-notification aside moved
        // to the usage hint, which is not sent in the request.
        // Provenance: the Skill description and usage hint was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Runs a skill.\n\nA skill is a bundle of instructions the user or project prepared for one kind of job, such as deploy steps, a review checklist or a repository's own workflow. The skills you can use are listed in a system-reminder, each with a one-line summary. If a listed skill fits the task in front of you, call this tool before anything else: its instructions are loaded into the turn and take the place of your usual approach. A user who names a skill (`/<name>`, or \"slash command\") is asking you to run it.\n\n- `skill`: the name exactly as listed, without a leading slash. Plugin skills are written `plugin:skill`. Skills scoped to a directory carry a path prefix (`apps/web:deploy`); if a name exists both scoped and unscoped, take the one whose directory holds the files you are working on.\n- `args`: optional arguments, passed through unchanged.\n\nOnly listed names, or names the user typed, are valid. Built-in CLI commands (`/help`, `/clear` and so on) are not skills. When a skill's instructions are already in this turn, follow them instead of calling the tool again.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"skill\":{\"type\":\"string\",\"description\":\"Exact skill name from the listing, no leading slash.\"},\"args\":{\"type\":\"string\",\"description\":\"Optional arguments to pass through.\"},\"action\":{\"type\":\"string\",\"description\":\"Legacy: list|read|run. Omit and use `skill` instead -- a bare `skill` implies run.\"},\"name\":{\"type\":\"string\",\"description\":\"Legacy alias for `skill`.\"}},\"required\":[\"skill\"]}",
        .usage_hint = "Pass {skill:\"<name>\"} to run a skill; no `action` is needed. Use action=list only to find out which skills are installed. When the user types /<name>, or a skill fits the request, call this before you reply, and do not talk about a skill you have not invoked. A skill may run in a subagent and return its finished result. One that runs in the background returns just the agent's name and its result comes later as a task notification: do not wait on it or invoke it a second time.",
        .search_hint = "run a skill or slash command",
    },
    .{
        .name = "Command",
        .description = "List, read, or render reusable prompt commands",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"name\":{\"type\":\"string\"},\"args\":{\"type\":\"string\"}},\"required\":[\"action\"]}",
        .usage_hint = "Use action=list to discover commands, read to inspect one, and run to expand a command into executable instructions.",
    },
    .{
        .name = "TeamCreate",
        .description = "Create team metadata. `agent_type` and `model` set the lead member's specialist type and model default; both are optional.",
        // tools-24: `team_name` is the reference-exact field name
        // (cc_system_prompt_2.1.261.md: "TeamCreate (team_name, description,
        // agent_type, model)"); `name` stays a documented alias. `agent_type`
        // and `model` are newly threaded through to the lead TeamMember
        // record (team.zig teamCreateWithOptions); `members` stays the
        // legacy alias for `agent_type`.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"team_name\":{\"type\":\"string\"},\"name\":{\"type\":\"string\",\"description\":\"Alias for team_name.\"},\"description\":{\"type\":\"string\"},\"agent_type\":{\"type\":\"string\",\"description\":\"Specialist type for the lead member.\"},\"members\":{\"type\":\"string\",\"description\":\"Alias for agent_type.\"},\"model\":{\"type\":\"string\",\"description\":\"Model default for the lead member.\"}},\"required\":[\"team_name\"]}",
    },
    .{
        .name = "TeamDelete",
        .description = "Delete team metadata",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}",
    },
    .{
        .name = "SendMessage",
        .description = "Send a message to a teammate's inbox or broadcast to the whole team",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"team\":{\"type\":\"string\"},\"from\":{\"type\":\"string\"},\"to\":{\"type\":\"string\",\"description\":\"Recipient teammate name, or \\\"*\\\" to broadcast to every team member except yourself. Omit to only append to the team log.\"},\"message\":{\"type\":\"string\"},\"summary\":{\"type\":\"string\",\"description\":\"Optional 5-10 word preview of the message\"}},\"required\":[\"team\",\"message\"]}",
    },
    .{
        .name = "GitCommit",
        .description = "Create git commit",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"message\":{\"type\":\"string\"},\"add_all\":{\"type\":\"boolean\"},\"allow_empty\":{\"type\":\"boolean\"}},\"required\":[\"message\"]}",
        .usage_hint = "Use to commit staged changes. Set add_all=true to stage all modified files first.",
    },
    .{
        .name = "GitDiff",
        .description = "Return raw unified git patch with exact +/- changed lines",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"staged\":{\"type\":\"boolean\"},\"context\":{\"type\":\"integer\"},\"max_bytes\":{\"type\":\"integer\"}}}",
        .usage_hint = "Use to see exact changes in the repository. Source of truth for what changed. Include relevant hunks in your response.",
        .is_read_only = true,
    },
    .{
        .name = "GitLog",
        .description = "Show git commit history",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\"}}}",
        .usage_hint = "Use to view recent commit history. Specify limit to control how many commits to show.",
        .is_read_only = true,
    },
    .{
        // tools-01: reference-exact name. The reference's model-facing
        // subagent-launcher tool is "Agent" ("AgentRun" was zcode-only);
        // "AgentRun"/"agent_run" stay dispatch-only legacy synonyms
        // (tool_dispatch.zig) so old transcripts/rules keep working.
        .name = "Agent",
        // bench-r8 advertised-tool-schema-weight: at 2.0 KB of description
        // plus 1.7 KB of schema this was the single heaviest entry in the
        // advertised set, re-sent on every turn. Trimmed to the four things
        // that change what the model does -- which specialist, when NOT to
        // delegate, how much context the prompt needs, and the
        // never-delegate-understanding rule -- dropping the restatements
        // around them.
        //
        // bench-r14: the don't-delegate example said "Grep a known symbol".
        // `Agent` is always advertised and `Grep` is not, so that phrase
        // steered the model at a schema its own request need not carry; the
        // point of the example is the KNOWN target, not the tool, so it names
        // the act instead.
        // Provenance: the Agent description, usage hint and `description` parameter text was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Starts a separate agent for complex work that takes several steps. Specialist types: explore (read-only investigation), plan (design and planning), verify (tests and validation), reviewer (code review) and general-purpose (used when subagent_type is left out). Every type except \"fork\" starts with a blank context.\n\nUse it to run independent queries in parallel, or to keep a large volume of output out of your own context. Not for a target you already know: open a known path or look up a known symbol yourself. Never redo work you just handed off.\n\n## Writing the prompt\n\nThe agent starts with none of this conversation, so the prompt has to carry it: the goal and why it matters, what you already ruled out, how long the answer should be. A lookup needs the exact command. An investigation needs the open question, not a list of steps, since steps go stale once the premise proves wrong. A terse, command-style prompt gets shallow work back.\n\n**Keep the understanding yourself.** \"Look into it and fix whatever you find\" pushes the synthesis onto the agent. Show that you understood: file paths, line numbers, exactly what to change.",
        // tools-23: `subagent_type` is the reference-exact field name; `agent`
        // stays a documented alias -- dispatch (agent.zig parseArgs) accepts
        // both.
        //
        // tools-23 r2: the `fork` sentence used to begin "background, your
        // full context", which is what the spawn path did when a fork was
        // pinned to a background thread regardless. A fork now honours
        // `run_in_background` like any other spawn, so that word told the
        // model the opposite of the behaviour: it would leave the flag unset
        // for a detached fork and then wait for a task notification where a
        // `tool_result` now comes back on the same `tool_use`. The two
        // refusals are named for the same reason -- a nested fork and a fork
        // under `CLAUDE_CODE_FORK_SUBAGENT=0` both come back as an error
        // result, and the model has no way to anticipate either from a
        // description that lists only what a fork inherits. See
        // `agent_runtime.spawnForkAgent` and the fork intercept above it.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"prompt\":{\"type\":\"string\",\"description\":\"Specific task prompt with relevant file paths and context\"},\"subagent_type\":{\"type\":\"string\",\"description\":\"explore, plan, verify, reviewer, general-purpose, statusline-setup, zcode-guide, or a custom name. \\\"fork\\\" forks yourself: your full context, always your model (a model override is ignored), and run_in_background honoured exactly as on any other spawn. A fork cannot spawn a further fork -- that call comes back as an error, as does any fork while fork mode is turned off. Anything else, or omitted, starts a fresh general-purpose agent.\"},\"agent\":{\"type\":\"string\",\"description\":\"Alias for subagent_type.\"},\"model\":{\"type\":\"string\",\"description\":\"Model override: model id or provider/model\"},\"max_rounds\":{\"type\":\"integer\",\"description\":\"Max tool rounds for sub-agent\"},\"run_in_background\":{\"type\":\"boolean\",\"description\":\"Run in a background thread; the result arrives as a task notification.\"},\"isolation\":{\"type\":\"string\",\"description\":\"Set to 'worktree' to run in an isolated git worktree. Excludes cwd.\"},\"cwd\":{\"type\":\"string\",\"description\":\"Absolute working directory. Excludes isolation.\"},\"name\":{\"type\":\"string\",\"description\":\"Team-addressable name, distinct from subagent_type; routes SendMessage(to=name).\"},\"team_name\":{\"type\":\"string\",\"description\":\"Team this agent belongs to.\"},\"mode\":{\"type\":\"string\",\"description\":\"Child session mode: execution, planning, brainstorm, or review.\"},\"description\":{\"type\":\"string\",\"description\":\"Three to five words naming the task.\"}},\"required\":[\"prompt\"]}",
        .usage_hint = "Hand an independent subtask to a sub-agent that has its own context: parallel exploration, a separate verification pass, a focused code review. Set run_in_background=true to keep working meanwhile. Not for trivially simple jobs. Do the synthesis of what agents find yourself.",
        .search_hint = "delegate a subtask to a sub-agent",
    },
    .{
        // tools-missed-69: the "(1-300)" bound below is zcode's own choice,
        // not a value ported from a cited reference source -- a targeted
        // search of cc_strings.txt for this session's Sleep tool schema
        // found no matching definition (the only "wait"/duration-bounded
        // tool string found there, "Wait for a specified duration... Duration
        // in seconds (0-100)", belongs to an unrelated computer-use tool, not
        // this Sleep tool). Flagged here rather than silently presented as a
        // verified reference constant; revisit if a real Sleep schema
        // definition turns up in a future extraction pass.
        .name = "Sleep",
        // Provenance: the Sleep description was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Pauses for the given number of seconds. The user can end the pause at any moment.\n\nUse it when the user asks you to wait, when nothing is left to do yet, or while something else finishes (a server starting, a build pipeline, a deployment).\n\nIt runs alongside other tools without blocking them.\n\nIt beats `Bash(sleep ...)`: no shell process is held open.\n\nEach wake-up costs an API call, and the prompt cache goes cold after 5 idle minutes. Weigh one against the other.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"seconds\":{\"type\":\"integer\",\"description\":\"Number of seconds to wait (1-300)\"}},\"required\":[\"seconds\"]}",
        .usage_hint = "Use to wait for async operations to complete (server startup, build pipeline, deployment). Prefer over Bash(sleep ...). Do NOT use for arbitrary delays. Balance wake-up cost against the 5-minute prompt cache TTL.",
    },
    .{
        .name = "EnterWorktree",
        .description = "Create a git worktree for isolated work on a branch and move this session into it. Every field is optional: `name` identifies the worktree and defaults to a generated one, `path` defaults to `<repo_root>/.claude/worktrees/<name>`, and `branch` defaults to `<name>`.",
        // tools-missed-71: the reference's deferred one-liner is
        // "EnterWorktree (name)" -- `name` is a first-class field that
        // derives `path`/`branch` when they are not given explicitly, while
        // the explicit `path`/`branch` fields stay for callers that want
        // full control.
        //
        // bench-r19: nothing is required. The documented call is `{}` -- the
        // worktree name is optional on this route exactly as it is on
        // `--worktree [name]` -- and marking `name` required advertised a
        // field the model is documented not to have to send, which the
        // handler then refused the call for omitting. Same correction, and
        // same reason, as `ExitWorktree`'s `path` below.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"Worktree identifier. Derives path=<repo_root>/.claude/worktrees/<name> and branch=<name> when those are omitted; generated when omitted itself.\"},\"path\":{\"type\":\"string\",\"description\":\"Optional: directory for the new worktree, instead of the default layout.\"},\"branch\":{\"type\":\"string\",\"description\":\"Optional: branch name (created if not exists). Defaults to <name>.\"}},\"required\":[]}",
        .usage_hint = "Use to create an isolated copy of the repo for parallel work. Call it with no arguments for a generated name, or pass `name`/`path`/`branch` for control.",
    },
    .{
        .name = "ExitWorktree",
        .description = "Exit the current git worktree and return to the original working directory. `action=remove` deletes the worktree and its branch; `action=keep` leaves both on disk. Set `discard_changes` to true to remove a worktree that has uncommitted files or unmerged commits.",
        // tools-missed-71: the reference's deferred one-liner is
        // "ExitWorktree (action keep|remove)".
        //
        // bench-r18: the documented input type is `{action: "keep" |
        // "remove", discard_changes?: boolean}` (agent-sdk/typescript,
        // ExitWorktree) -- `action` is the required field and there is no
        // `path` in it at all, because the tool exits the CURRENT worktree.
        // Marking `path` required advertised a field the model is documented
        // never to send and the handler then refused the call for omitting;
        // it stays as an optional zcode extension for exiting a worktree
        // other than the session's own.
        .json_schema = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\",\"enum\":[\"remove\",\"keep\"],\"description\":\"remove deletes the worktree and its branch; keep leaves the directory and branch as-is.\"},\"discard_changes\":{\"type\":\"boolean\",\"description\":\"Must be true to remove a worktree that has uncommitted files or unmerged commits; that work is deleted with it.\"},\"path\":{\"type\":\"string\",\"description\":\"Optional: exit this worktree instead of the session's current one.\"}},\"required\":[\"action\"]}",
        .usage_hint = "Use action=remove to clean up a worktree when done, or action=keep to stop actively using it while preserving its files and branch for later. No path is needed -- it exits the worktree the session is in. Removing a worktree with uncommitted work needs discard_changes=true.",
    },
    .{
        .name = "LSP",
        // Provenance: the LSP description was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Code intelligence from Language Server Protocol servers.\n\nOperations:\n - goToDefinition: where a symbol is defined\n - findReferences: every reference to a symbol\n - hover: docs and type information for a symbol\n - documentSymbol: the functions, classes and variables a file declares\n - goToImplementation: implementations of an interface or abstract method\n - workspaceSymbol: symbols anywhere in the workspace, by name (needs query)\n - prepareCallHierarchy: the call-hierarchy item at a position\n - incomingCalls: what calls the symbol at a position\n - outgoingCalls: what the symbol at a position calls\n - diagnostics: errors and warnings for a file. mode=baseline records the current set; mode=check (the default) then reports only what is new since that baseline.\n\nEvery operation needs filePath. Operations at a position also need line and character, both counted from 1. workspaceSymbol needs query.\n\nThe server is picked by file extension: zls (Zig), pyright (Python), typescript-language-server (TS/JS), gopls (Go), rust-analyzer (Rust), clangd (C/C++).",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"operation\":{\"type\":\"string\",\"description\":\"LSP operation: goToDefinition, findReferences, hover, documentSymbol, goToImplementation, workspaceSymbol, prepareCallHierarchy, incomingCalls, outgoingCalls, diagnostics\"},\"filePath\":{\"type\":\"string\",\"description\":\"Path to the file\"},\"line\":{\"type\":\"integer\",\"description\":\"Line number (1-based)\"},\"character\":{\"type\":\"integer\",\"description\":\"Character offset (1-based)\"},\"query\":{\"type\":\"string\",\"description\":\"Symbol-name query for workspaceSymbol\"},\"mode\":{\"type\":\"string\",\"description\":\"For diagnostics: 'baseline' records the current diagnostics; 'check' (default) reports only diagnostics new since the baseline\"}},\"required\":[\"operation\",\"filePath\"]}",
        .usage_hint = "Use for code navigation: finding definitions, references, type info. Requires a language server installed for the file type.",
        .search_hint = "code navigation: definitions, references, hover",
        .is_read_only = true,
    },
    .{
        .name = "CronCreate",
        // Provenance: the CronCreate description was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Queues a prompt to run later in this session, on a standard 5-field cron schedule in local time.\n\nrecurring: true (the default) fires at every match until the job is deleted or expires after 7 days. recurring: false fires once, at the next match, then removes itself.\n\nExamples:\n - \"*/5 * * * *\" every 5 minutes\n - \"*/30 * * * *\" every 30 minutes\n - \"0 * * * *\" on the hour\n - \"0 9 * * *\" 9am daily\n\nJobs end with this zcode session. Returns a job ID for CronDelete.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"cron\":{\"type\":\"string\",\"description\":\"5-field cron expression in local timezone\"},\"prompt\":{\"type\":\"string\",\"description\":\"The prompt to enqueue at each fire time\"},\"recurring\":{\"type\":\"boolean\",\"description\":\"true (default) = recurring, false = one-shot\"}},\"required\":[\"cron\",\"prompt\"]}",
        .usage_hint = "Use for recurring tasks (monitoring, polling) or one-shot reminders. Jobs are session-only and auto-expire after 7 days.",
        .search_hint = "schedule a recurring or one-shot prompt",
    },
    .{
        .name = "CronDelete",
        .description = "Cancel a scheduled cron job by ID.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\",\"description\":\"Job ID returned by CronCreate\"}},\"required\":[\"id\"]}",
        .usage_hint = "Cancel a scheduled job. Use CronList to find job IDs.",
    },
    .{
        .name = "CronList",
        .description = "List all scheduled cron jobs in this session.",
        .json_schema = "{\"type\":\"object\",\"properties\":{}}",
        .usage_hint = "Show all active cron jobs with their schedules and prompts.",
        .is_read_only = true,
    },
    .{
        .name = "ToolSearch",
        // bench-r14: the `select:` example used to read
        // `"select:Read,Edit,Grep"`. `Grep` is one of the two tools the
        // documented default set withdraws, so an always-advertised
        // description was steering at a schema the request need not carry.
        // Only that third name is dropped. A genuinely deferred name would
        // read better as an example and cannot go here: the bench-r8
        // invariant below forbids an advertised description from naming one,
        // and this description does not name `ToolSearch` itself, which is
        // the escape hatch the invariant allows.
        // Provenance: the ToolSearch description and its two parameter
        // descriptions were originally ported from Claude Code's tool
        // description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Loads parameter schemas for deferred tools. A system-reminder names these tools without their schemas, and none of them can be called until its schema is loaded. The response holds the complete schema of each tool the query matches.\n\nQuery syntax:\n - select:<name>,<name> loads tools by exact name, e.g. \"select:Read,Edit\"\n - plain words run a ranked search over the deferred tools and return at most max_results\n - a word with a leading + must match every result, and the other words set the order, e.g. \"+github comment\"",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"select:<name> picks tools by exact name; any other text is a keyword search over the deferred tools.\"},\"max_results\":{\"type\":\"integer\",\"description\":\"Most matches to return (default 5).\"}},\"required\":[\"query\"]}",
        .usage_hint = "Use to discover and load tool schemas by name or keyword when you need a tool that isn't in your current schema set.",
        .search_hint = "discover and load deferred tool schemas",
        // tools-12: declared structured-output shape -- the echoed query, the
        // matched tool names, and the total count of deferred tools searched.
        .output_schema = "{\"type\":\"object\",\"properties\":{\"matches\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Names of the matched tools\"},\"query\":{\"type\":\"string\",\"description\":\"The search query\"},\"total_deferred_tools\":{\"type\":\"integer\",\"description\":\"Total number of deferred tools searched\"}},\"required\":[\"matches\",\"query\"]}",
        .is_read_only = true,
    },
    .{
        // tools-04: renamed away from "Brief" -- the reference uses "Brief" as
        // the LEGACY ALIAS name for the unrelated SendUserMessage tool
        // (agent-to-user messaging), not for file attachment. "Brief"/"brief"
        // stay dispatch-only legacy synonyms (tool_dispatch.zig) for zcode's
        // own prior callers.
        .name = "AttachContext",
        .description = "Attach a context file as a structured prompt. Reads a file and wraps it in a <brief> tag so the content is clearly distinguished from tool output.\n\nUse this when you need to bring reference material (documentation, specs, examples) into the conversation context. Unlike Read which shows line numbers and is intended for editing, AttachContext produces a clean structured block optimized for comprehension.\n\nUsage notes:\n - Default max_bytes is 64 KiB (smaller than Read's 256 KiB since this content stays in context)\n - Use label to give the content a descriptive name\n - Prefer Read for files you intend to edit; prefer AttachContext for reference material",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to the file to attach\"},\"label\":{\"type\":\"string\",\"description\":\"Descriptive label for the content block\"},\"max_bytes\":{\"type\":\"integer\",\"description\":\"Max bytes to read (default 65536)\"}},\"required\":[\"path\"]}",
        .usage_hint = "Use to load reference files, documentation, or specs into context. Prefer Read for files you will edit; AttachContext for reference material.",
        .is_read_only = true,
    },
    .{
        // tools-04: the real reference tool at the "Brief" alias target --
        // agent-to-user messaging used in --brief/non-interactive flows.
        .name = "SendUserMessage",
        // Provenance (2026-12-24): this description had no port marker but was
        // written during the Claude Code tool-parity work and may have followed
        // the reference's wording. It was replaced on 2026-12-24 with original
        // zcode text written from a functional description; see PROVENANCE.md.
        .description = "Shows the user a message. When the session runs headless (print or SDK mode), this is the channel for anything the user should read, in place of plain assistant text. In an interactive session the message appears just like an ordinary reply.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"message\":{\"type\":\"string\",\"description\":\"The message to send to the user.\"}},\"required\":[\"message\"]}",
        .usage_hint = "Use to deliver a message to the user, especially when running non-interactively and a plain text reply would not otherwise be surfaced.",
        .search_hint = "send a message to the user",
    },
    .{
        .name = "Config",
        .description = "Read or change zcode settings (theme, model, approval mode, output style).\n\nOmit `value` to READ the current value of a setting (read-only, auto-allowed). Provide `value` to WRITE a new value (asks for approval).\n\nSupported settings:\n - theme: auto, dark, light, dark-daltonized, light-daltonized, dark-ansi, light-ansi\n - model: the default model name (any non-empty string)\n - approval_mode: default, tiered-auto, manual, strict\n - output_style: the output style name\n\nSecrets (api keys, tokens) are never readable or writable through this tool.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"setting\":{\"type\":\"string\",\"description\":\"Setting key: theme, model, approval_mode, or output_style\"},\"value\":{\"type\":\"string\",\"description\":\"New value. Omit to read the current value.\"}},\"required\":[\"setting\"]}",
        .usage_hint = "Use to read or change zcode settings. Omit value to read (auto-allowed); supply value to write (asks for approval). Only theme, model, approval_mode, output_style are settable.",
        .search_hint = "get or set zcode settings (theme, model)",
        .should_defer = true,
    },
    .{
        // Phase 9 Task 11 (tools-09): StructuredOutput. Returns the model's
        // final response as structured JSON validated against the active
        // response schema. Only added to the tool set in a non-interactive
        // (one-shot) session -- see structured_output.isEnabled and the gating
        // in collectSchemas' caller. Deferred so it never appears in interactive
        // sessions where it would confuse the model.
        .name = "StructuredOutput",
        // Provenance: the StructuredOutput description (SyntheticOutputTool prompt) was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        .description = "Delivers your final answer as JSON in the structured format this run asked for.\n\nCall it once, and only once, as the last thing in your response. The arguments are checked against the active response schema; if they do not fit, you will be asked to fix them.",
        .json_schema = "{\"type\":\"object\"}",
        .usage_hint = "Call exactly once at the end of your response to emit the final structured JSON. The arguments you pass ARE the structured result.",
        .search_hint = "return the final response as structured JSON",
        .is_read_only = true,
        .should_defer = true,
    },
    .{
        // tools-08: streams a shell command's output, waking the agent on
        // completion (line-by-line push wakeups are a documented deviation --
        // see handleMonitor in tool_dispatch.zig for what is/isn't wired).
        // Built on the same background-task runner as Bash's
        // `run_in_background`, so it shares its notification-on-exit path.
        .name = "Monitor",
        // Provenance (2026-12-24): this description had no port marker but was
        // written during the Claude Code tool-parity work and may have followed
        // the reference's wording. It was replaced on 2026-12-24 with original
        // zcode text written from a functional description; see PROVENANCE.md.
        .description = "Starts a shell command in the background and wakes you when it exits.\n\nTo wait for something, such as a server coming up or a build finishing, give it a loop that ends once the condition holds, for example `until curl -sf http://localhost:8080/health; do sleep 2; done`. That beats sleeping and polling in the foreground.\n\nYou are woken once, when the command exits, through the same background-task notice Bash's run_in_background uses. Lines it prints along the way do not wake you.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Shell command to run and monitor.\"},\"timeout_ms\":{\"type\":\"integer\",\"description\":\"Optional timeout in milliseconds before the monitored command is stopped.\"},\"description\":{\"type\":\"string\",\"description\":\"Brief human-readable description of what is being monitored.\"}},\"required\":[\"command\"]}",
        .usage_hint = "Use to wait on a condition (server up, build finished) via an until-loop command instead of a blocked foreground sleep. Returns immediately; the agent is notified when the command exits.",
        .search_hint = "run a background shell command and wake when it exits",
    },
    .{
        // tools-09: self-paced /loop dynamic-mode wake control.
        // DOCUMENTED DEVIATION: the clamp/validation logic here is real and
        // unit-tested, but wiring the acknowledgment into zcode's actual
        // /loop scheduler (outside this package's ownership) is not done --
        // see handleScheduleWakeup's doc comment in tool_dispatch.zig.
        .name = "ScheduleWakeup",
        // bench-r8 (r2): the "use Monitor" steer used to end here, and
        // `Monitor` is deferred -- a hidden ToolSearch hop.
        //
        // bench-r10 (b): naming `ToolSearch` alongside it made the hop
        // STATED, which is all the r8 invariant below asks, but it was still
        // a hop the model did not need: `Bash(run_in_background: true)` waits
        // on a condition with the same background-task runner Monitor is
        // built on, and its schema is in every request. Every route named
        // here now needs no second tool.
        // Provenance: the opening sentence of the ScheduleWakeup description was originally ported from Claude Code's
        // tool description. Replaced on 2026-12-24 with original zcode text
        // written from a functional description of the passage; see
        // PROVENANCE.md.
        // The rest of the description is zcode's own bench-r10 text.
        .description = "Sets when to resume in /loop dynamic mode: the user started /loop without an interval, so you pace the task's iterations. Do NOT schedule a short-interval wakeup to poll for background work: a background task notifies you when it exits, and `Read` on the `[background_output=<path>]` file shows its output meanwhile (to wait on a condition, run the `until` loop itself as a `run_in_background` Bash command).",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"delaySeconds\":{\"type\":\"integer\",\"description\":\"Seconds until the next wakeup, clamped to [60, 3600].\"},\"prompt\":{\"type\":\"string\",\"description\":\"The prompt to resume with at the next wakeup.\"},\"reason\":{\"type\":\"string\",\"description\":\"Why this delay/prompt was chosen.\"},\"noop\":{\"type\":\"boolean\",\"description\":\"When true, acknowledge without changing the schedule.\"},\"stop\":{\"type\":\"boolean\",\"description\":\"When true, end the loop instead of scheduling another wakeup.\"}},\"required\":[]}",
        .usage_hint = "Use only during an active /loop dynamic-mode session to set the next wakeup delay/prompt, or to stop the loop. Never schedule a short interval just to poll for background work.",
        .search_hint = "self-pace the next /loop dynamic-mode wakeup",
    },
    .{
        // tools-10: discovers SendMessage-addressable targets.
        .name = "ListAgents",
        // bench-r8 (r2): `SendMessage` is deferred, so the one tool this
        // listing exists to feed costs a ToolSearch hop. Saying so here is
        // what keeps that hop from being a surprise mid-conversation.
        // Provenance (2026-12-24): this description had no port marker but was
        // written during the Claude Code tool-parity work and may have followed
        // the reference's wording. It was replaced on 2026-12-24 with original
        // zcode text written from a functional description; see PROVENANCE.md.
        .description = "Returns the names of everyone you can message: subagents you started in this process and members of your team. Use a name as the address in SendMessage(to=\"<name>\"). SendMessage is deferred, so load it with ToolSearch(query=\"select:SendMessage\") before the first send.",
        .json_schema = "{\"type\":\"object\",\"properties\":{}}",
        .usage_hint = "Call before SendMessage when you don't already know the exact recipient name.",
        .search_hint = "discover agents and teammates you can message",
        .is_read_only = true,
    },
    .{
        // tools-11: structured code-review findings output.
        .name = "ReportFindings",
        // Provenance (2026-12-24): this description had no port marker but was
        // written during the Claude Code tool-parity work and may have followed
        // the reference's wording. It was replaced on 2026-12-24 with original
        // zcode text written from a functional description; see PROVENANCE.md.
        .description = "Hands the host the results of a code review as structured data it can display. Call it a single time, listing only findings that held up under verification, worst first. If none held up, pass an empty list.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"level\":{\"type\":\"string\",\"enum\":[\"low\",\"medium\",\"high\",\"xhigh\",\"max\"],\"description\":\"Effort level the review ran at\"},\"findings\":{\"type\":\"array\",\"description\":\"Verified findings, most-severe first; empty if none survived\",\"items\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\",\"description\":\"Repo-relative path of the file the finding is in\"},\"line\":{\"type\":\"integer\",\"description\":\"1-indexed line the finding anchors to\"},\"summary\":{\"type\":\"string\",\"description\":\"One-sentence statement of the defect\"},\"failure_scenario\":{\"type\":\"string\",\"description\":\"Concrete inputs/state -> wrong output/crash\"},\"category\":{\"type\":\"string\",\"description\":\"Short kebab-case slug of the finding type\"},\"short_summary\":{\"type\":\"string\",\"description\":\"Compressed label for compact UI, <= 60 chars\"},\"verdict\":{\"type\":\"string\",\"enum\":[\"CONFIRMED\",\"PLAUSIBLE\"]},\"outcome\":{\"type\":\"string\",\"enum\":[\"fixed\",\"skipped\",\"no_change_needed\"]}},\"required\":[\"file\",\"summary\",\"failure_scenario\"]}}},\"required\":[\"findings\"]}",
        .usage_hint = "Call once at the end of a code review with the verified findings list (empty array if none). Do not also render findings as ad hoc prose.",
        .search_hint = "report code-review findings as a structured list",
    },
    .{
        // tools-12: OS-level notification, built on the existing os_notify.zig
        // primitive (already exercised by its own tests).
        .name = "PushNotification",
        // Provenance (2026-12-24): this description had no port marker but was
        // written during the Claude Code tool-parity work and may have followed
        // the reference's wording. It was replaced on 2026-12-24 with original
        // zcode text written from a functional description; see PROVENANCE.md.
        .description = "Pops up a desktop notification on the user's machine. Save it for news the user would want even while away, such as a long job finishing or a question that needs an answer. Routine progress does not qualify.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"title\":{\"type\":\"string\"},\"message\":{\"type\":\"string\"}},\"required\":[\"title\",\"message\"]}",
        .usage_hint = "Use for a genuinely important event the user might miss while away from the terminal.",
        .search_hint = "send an OS-level push notification",
    },
    .{
        // tools-12: surfaces a file + message in a dedicated REPL output
        // channel (distinct from a plain assistant-text file mention).
        .name = "SendUserFile",
        // Provenance (2026-12-24): this description had no port marker but was
        // written during the Claude Code tool-parity work and may have followed
        // the reference's wording. It was replaced on 2026-12-24 with original
        // zcode text written from a functional description; see PROVENANCE.md.
        .description = "Delivers a file to the user with a short note saying what it is. Use it for something the user should open themselves, such as a report, a screenshot or a generated file, instead of only naming its path in your reply.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"file_path\":{\"type\":\"string\",\"description\":\"Absolute path to the file to hand the user.\"},\"message\":{\"type\":\"string\",\"description\":\"Short message giving context for the file.\"}},\"required\":[\"file_path\",\"message\"]}",
        .usage_hint = "Use to hand the user a finished deliverable file directly, with a one-line explanation of what it is.",
        .search_hint = "hand the user a file with a message",
    },
    .{
        // tools-14: minimal deferred termination signal. DOCUMENTED DEVIATION:
        // this returns a fixed closing message and a sentinel the REPL can
        // watch for; it does not itself reach into the (unowned) REPL loop to
        // force termination -- see handleEndConversation's doc comment.
        .name = "EndConversation",
        // Provenance (2026-12-24): this description had no port marker but was
        // written during the Claude Code tool-parity work and may have followed
        // the reference's wording. It was replaced on 2026-12-24 with original
        // zcode text written from a functional description; see PROVENANCE.md.
        .description = "Closes this conversation for good. Reserve it for a user who keeps up abuse aimed at you, or one who explicitly asks to see the tool in action.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"reason\":{\"type\":\"string\",\"description\":\"Brief reason for ending the conversation.\"}},\"required\":[]}",
        .usage_hint = "Almost never needed: only persistent abuse, or an explicit request to see it work.",
        .search_hint = "end the conversation",
        .should_defer = true,
    },
    .{
        // tools-17: the dispatch handler (handleRepl -> repl_tool.execute)
        // already existed but had no schema entry, so collectSchemas() never
        // emitted it and no model could discover or call it via ToolSearch.
        // Gated by ZCODE_REPL_MODE at the dispatch layer; the schema itself is
        // always advertisable (deferred) so ToolSearch can find it.
        .name = "REPL",
        .description = "Execute a batch of primitive tool calls (Read/Write/Edit/Glob/Grep/Bash) in one round-trip, returning their concatenated results.\n\nDOCUMENTED DEVIATION: the reference's REPLTool runs primitive calls inside a JS VM context with shared state across calls; this batches the same primitive calls without a shared VM (no cross-call variable sharing). Enabled only when ZCODE_REPL_MODE=1 is set.",
        .json_schema = "{\"type\":\"object\",\"properties\":{\"calls\":{\"type\":\"array\",\"description\":\"Ordered list of {tool, args} calls to dispatch and concatenate.\",\"items\":{\"type\":\"object\",\"properties\":{\"tool\":{\"type\":\"string\"},\"args\":{\"type\":\"string\"}},\"required\":[\"tool\"]}}},\"required\":[\"calls\"]}",
        .usage_hint = "Use to batch several primitive tool calls into one round-trip when ZCODE_REPL_MODE=1 is set.",
        .search_hint = "batch primitive tool calls in one round-trip",
        .should_defer = true,
    },
};

pub fn builtinSchemas() []const types.ToolSchema {
    return builtin_schemas[0..];
}

/// Tools that are loaded into every turn's tool registry. Everything
/// else in builtin_schemas is "deferred" -- its name is surfaced via
/// a system reminder so the model knows it exists, but the full
/// schema only ships after the model calls ToolSearch. Mirrors
/// Claude Code's `alwaysLoad` flag pattern. Keep this list tight: a
/// new tool added to builtin_schemas defaults to deferred unless its
/// name appears here.
///
/// bench-r8 advertised-tool-schema-weight: every name here costs its whole
/// `{name, description, input_schema}` object in the `tools` array of EVERY
/// request, on every turn, forever. Measured from a captured first request
/// body in a kept bench run, the set below used to weigh 31.0 KB across 27
/// tools -- roughly 7.8k prefill tokens re-sent per turn on an endpoint with
/// no prefix caching. Seven names were demoted to deferred here because a
/// turn almost never needs them and `ToolSearch` already backs every deferred
/// name (and dispatch accepts a known name whether or not its schema shipped
/// this turn, so a deferral is a hop at worst, never a capability loss):
///
///   MultiEdit 829 B   EnterPlanMode 760 B   git_apply 540 B
///   git_status 295 B  GitDiff       253 B   GitCommit 215 B
///   GitLog     132 B
///
/// 3.0 KB per turn. The replacements are all already here: `Edit` covers
/// MultiEdit's job one hunk at a time, and `Bash` covers the whole git family
/// (which is also what `SHELL`'s own "# Git" section steers to).
///
/// Two mode-control tools deliberately STAY in an interactive session, and
/// both for the same reason: prompt text zcode sends on every turn tells the
/// model to call them by name, so deferring them turns the advisory into a
/// contradiction and buys a ToolSearch hop on the path the model is already
/// stuck on. bench-r16: "in an interactive session" is the whole of it --
/// both are in `canFireInSession`'s reachability gate, and the prompt text
/// that names them is rendered per shape, so neither contradiction can arise
/// in a shape that defers them.
/// `ExitPlanMode` is also what planning mode gates its approval overlay on,
/// and `AskUserQuestion` is the only clarification channel there is -- see
/// its schema entry above for the plan-mode hole that demoting it opened, and
/// `prompt_helpers.zig`'s "a prompt zcode always sends may not tell the model
/// to call a deferred tool" test for the invariant that now holds the two
/// halves together. The budget is paid by trimming instead.
///
/// bench-r11 (fault B): this list is the set an INTERACTIVE session
/// advertises. Four of the names can only fire when something about the
/// session is true, and `SessionShape` below is what asks -- see
/// `isAlwaysLoadedToolNameFor`. A plain array cannot express that, which is
/// why a `--print` run used to pay for a plan-approval signal with no plan
/// overlay, a wake scheduler with no second invocation, and a peer list with
/// no peers.
pub const ALWAYS_LOADED_TOOL_NAMES = [_][]const u8{
    // File + shell primaries. Bash/Read/Write/Edit are the floor: a session
    // that advertises less than this cannot do work at all.
    "Bash",           "Read",
    "Write",          "Edit",
    // Search. CONDITIONAL, like the four below: documented as out of the
    // default tool set on macOS, Linux and WSL, and back only under one of
    // the arms `SearchToolSet` describes. `shape.search_tools` is what asks.
    "Glob",           "Grep",
    // Web (commonly needed, cheap)
    "WebFetch",       "WebSearch",
    // Mode control: the plan-approval signal and the clarification channel.
    // Both are named by name in prompt text that goes out every turn.
    "ExitPlanMode",   "AskUserQuestion",
    // tools-25: the reference's observed 2.1.261 always-loaded set includes
    // Agent, ListAgents, ReportFindings, ScheduleWakeup, and Skill alongside
    // Bash/Edit/Read/Write/ToolSearch (cc_system_prompt_2.1.261.md header) --
    // the previous list omitted Skill and Agent entirely (deferring both by
    // default), the reverse of the reference's split.
    "Agent",          "Skill",
    "ListAgents",     "ReportFindings",
    "ScheduleWakeup",
    // The deferral gate itself MUST always load
    "ToolSearch",
};

/// Env switch for the task-tracking arm: "Selects which task-tracking tools
/// Claude Code provides in sessions that have them. By default, Claude Code
/// provides the Task tools TaskCreate, TaskUpdate, TaskGet, and TaskList. Set
/// to 0 to get the legacy TodoWrite tool instead." (env-vars reference.)
pub const ENABLE_TASKS_ENV = "CLAUDE_CODE_ENABLE_TASKS";

/// The four structured task-tracking tools that are the DEFAULT arm. Kept out
/// of `ALWAYS_LOADED_TOOL_NAMES` because which arm is loaded is a runtime
/// decision (`taskToolsEnabled`), not a fixed list -- the two arms are
/// mutually exclusive, so a plain list cannot express either one.
pub const TASK_TRACKING_TOOL_NAMES = [_][]const u8{ "TaskCreate", "TaskUpdate", "TaskGet", "TaskList" };

/// The legacy arm, provided INSTEAD of the four above when
/// `CLAUDE_CODE_ENABLE_TASKS` is explicitly falsy. TodoWrite's own row in the
/// tools reference: "Disabled by default in favor of TaskCreate, TaskGet,
/// TaskList, and TaskUpdate."
pub const LEGACY_TASK_TRACKING_TOOL_NAME = "TodoWrite";

pub fn isTaskTrackingToolName(name: []const u8) bool {
    for (TASK_TRACKING_TOOL_NAMES) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

/// All FIVE task-tracking names -- the four Task tools and the legacy
/// `TodoWrite` -- as one predicate. The two arms above are mutually exclusive
/// *within* a session that has the tools; the documented model gate
/// (`SessionShape.task_tools`) is about the five together, because the docs
/// name them together: "The task-tracking tools, `TaskCreate`, `TaskGet`,
/// `TaskUpdate`, `TaskList`, and `TodoWrite`, are available by default only
/// on ...".
pub fn isAnyTaskTrackingToolName(name: []const u8) bool {
    return isTaskTrackingToolName(name) or
        std.mem.eql(u8, name, LEGACY_TASK_TRACKING_TOOL_NAME);
}

/// Which task-tracking arm this session gets. Default on; only an explicitly
/// falsy `CLAUDE_CODE_ENABLE_TASKS` (0/false/no/off) turns it off, so an
/// unset or unrecognised value keeps the documented default. Read per call
/// rather than cached: `core/env.zig`'s in-process override map is how the
/// SDK's `update_environment_variables` changes a variable mid-run, and a
/// cache would pin the tool set to whatever the first turn happened to see.
pub fn taskToolsEnabled() bool {
    return !env_mod.isDefinedFalsy(env_mod.getenv(ENABLE_TASKS_ENV));
}

/// Does this platform's DEFAULT tool set leave the two search tools out?
///
/// "On Windows, it's part of the default tool set. On macOS, Linux, and WSL,
/// Claude Code leaves Glob and Grep out of the default tool set, and Claude
/// searches with `find` and `grep` through the Bash tool instead."
/// (tools-reference, "Glob tool behavior".) WSL is a Linux build, so the
/// switch is Windows against everything else.
pub const search_tools_out_of_default_set: bool =
    @import("builtin").target.os.tag != .windows;

/// Is `name` one of the two tools the documented default set withdraws?
/// Exact-case, because the only caller compares against a builtin schema's
/// own `name` field.
pub fn isSearchToolName(name: []const u8) bool {
    return std.mem.eql(u8, name, "Glob") or std.mem.eql(u8, name, "Grep");
}

/// Which of `Glob`/`Grep` THIS session has back. On Windows both are in the
/// default set and every field is true; everywhere else the default is
/// neither, and `agent_tools.resolveSearchTools` turns one or both on from
/// the documented arms:
///
///   * `--tools` naming the tool -- you get exactly the ones you list;
///   * `--allowedTools` naming EITHER -- that restores BOTH;
///   * a `permissions.deny` rule, `--disallowedTools` or `--restricted`
///     removing `Bash` from the session -- with no shell there is no `find`
///     or `grep` either, so both come back;
///   * a subagent whose `tools:` field lists `Glob` or `Grep` and leaves out
///     `Bash` -- the listed ones come back, for that agent's own loop.
///
/// "An allow rule in a settings file doesn't have this effect" is the one
/// place the flag and the settings key diverge, which is why this is resolved
/// from `Config` and the rule store rather than from the permission engine's
/// allow side.
///
/// A withdrawn search tool is still a builtin: its schema exists, dispatch
/// still accepts the call, and `ToolSearch` still serves it by name. What it
/// is not is ADVERTISED, or named in the deferred-tool advisory -- the
/// documented route to a file search without these tools is the shell, so
/// steering the model at a `ToolSearch` hop instead would buy a round-trip
/// and contradict the prompt text that tells it to run `find`.
pub const SearchToolSet = struct {
    glob: bool = !search_tools_out_of_default_set,
    grep: bool = !search_tools_out_of_default_set,

    /// Both tools present, whatever the platform default is -- the answer
    /// every restore arm but `--tools` and a subagent's `tools:` list gives.
    pub const both: SearchToolSet = .{ .glob = true, .grep = true };

    /// Is `name` ("Glob"/"Grep") one this session has? False for any other
    /// name, so a caller may ask without pre-checking `isSearchToolName`.
    pub fn has(self: SearchToolSet, name: []const u8) bool {
        if (std.mem.eql(u8, name, "Glob")) return self.glob;
        if (std.mem.eql(u8, name, "Grep")) return self.grep;
        return false;
    }
};

/// The names `ToolSearch` has handed this session a full schema for.
///
/// bench-r15: `ToolSearch` was a dead end on every OpenAI-shaped provider.
/// The documented contract is that a deferred tool's schema loads on demand
/// and the tool is then "immediately callable exactly like any tool defined
/// at the top of the prompt" -- but zcode's `ToolSearch` returned the schema
/// text and recorded nothing, so the NEXT request's `tools` array was
/// byte-identical and still lacked the tool. Accepting the name at dispatch
/// is not enough: an OpenAI-shaped server can only emit a `tool_calls` entry
/// for a tool present in `tools[]`, so the model's call for a tool it had
/// just loaded came back as plain assistant text and the turn stalled.
/// Measured against a live endpoint: the same conversation returned
/// `finish_reason=stop` with an empty `tool_calls` when the tool was absent
/// from `tools[]`, and `finish_reason=tool_calls` when it was appended.
///
/// So a disclosure is a PROMOTION: `isDeferredToolFor` answers false for a
/// disclosed name, which moves it out of the deferred-name advisory and into
/// the request's `tools` array, for every surface that asks that one
/// predicate.
///
/// It is NOT a way around the tool set. `ToolSearch` filters by
/// `toolSearchDiscloses` before it discloses anything, so a name the operator
/// removed (`--disallowedTools`, `permissions.deny`, `--restricted`, a
/// subagent's `tools:` list) never reaches here and cannot be promoted.
///
/// Names are COPIED into fixed storage rather than borrowed: an MCP schema's
/// name is freed with the pool `ToolSearch` listed it from, and this set
/// outlives any one tool call.
///
/// Reads come from the request-building path and writes from a tool handler,
/// which can be a worker thread in the parallel read-only batch, so both go
/// through the mutex.
pub const DisclosedToolSet = struct {
    /// Enough for a session that works its way through the whole deferred
    /// half. Past it, further disclosures still WORK (dispatch accepts them);
    /// they just do not get promoted, which is the pre-bench-r15 behaviour
    /// and is bounded rather than unbounded memory on a runaway loop.
    pub const max_names: usize = 96;
    pub const max_name_len: usize = 128;

    storage: [max_names][max_name_len]u8 = undefined,
    lengths: [max_names]u8 = @splat(0),
    count: usize = 0,
    mutex: std.Io.Mutex = .init,

    /// Record `name` as disclosed. Silently ignores a name too long to store
    /// or one past `max_names`, and is idempotent.
    pub fn record(self: *DisclosedToolSet, name: []const u8) void {
        if (name.len == 0 or name.len > max_name_len) return;
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            if (std.mem.eql(u8, self.storage[i][0..self.lengths[i]], name)) return;
        }
        if (self.count >= max_names) return;
        @memcpy(self.storage[self.count][0..name.len], name);
        self.lengths[self.count] = @intCast(name.len);
        self.count += 1;
    }

    pub fn has(self: *DisclosedToolSet, name: []const u8) bool {
        if (name.len == 0) return false;
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            if (std.mem.eql(u8, self.storage[i][0..self.lengths[i]], name)) return true;
        }
        return false;
    }
};

/// bench-r11 (fault B): the facts about THIS session that decide whether a
/// conditionally-always-loaded tool can fire at all.
///
/// Every name in `ALWAYS_LOADED_TOOL_NAMES` costs its whole `{name,
/// description, input_schema}` object in the `tools` array of every request,
/// on every round, for the life of the session. Four of them are reachable
/// only under a condition the session either meets or does not:
///
///   ExitPlanMode    1.0 KB  needs a plan overlay to exit
///   ScheduleWakeup  1.0 KB  needs a later invocation to wake
///   ReportFindings  1.3 KB  needs code-review instructions to report under
///   ListAgents      0.3 KB  needs an addressable peer to list
///
/// In a `--print` run none of those hold -- there is no user to approve a
/// plan, the process exits with the turn, nothing asked for a review, and
/// there is no team -- so the four are deferred there and `ToolSearch` backs
/// their names as it backs every other deferred one. Measured on a kept bench
/// capture of a default `-p` turn: 3,279 B of the 23,896 B `tools` array,
/// re-sent on every round.
///
/// The defaults describe an interactive session, so a caller that does not
/// know the shape gets exactly the set this file advertised before.
///
/// bench-r16: `AskUserQuestion` is the fifth, and it was the one blocked on
/// the other half. The r11 note here read "the static system prefix zcode
/// sends on every turn names it three times ... Trimming that prompt text is
/// the other half, and it is not this seam." It is this seam now: the static
/// prefix renders per shape (`system_prompt.renderStaticPrefixForShape`) and
/// every prompt surface that named the tool asks the request whether it
/// carries it, so the invariant in `prompt_helpers.zig` holds with both halves
/// moved. Measured on a live capture: 1,877 B of the 19,378 B `tools` array
/// plus ~460 B of packet text, on every round of a `-p` turn.
pub const SessionShape = struct {
    /// A human is at the other end and the process outlives this turn (the
    /// REPL). False for `-p` / `--print` and the SDK's one-shot query, where
    /// no answer can come back and nothing resumes the loop.
    interactive: bool = true,
    /// What `ToolSearch` has already loaded for this session, promoted into
    /// the next request's tool set. Null for a caller with no session in
    /// reach (tests, the API server), which is the set this file advertised
    /// before the promotion existed. Borrowed -- the runtime owns it.
    disclosed: ?*DisclosedToolSet = null,
    /// Which of `Glob`/`Grep` this session has back (see `SearchToolSet`).
    /// Independent of `interactive`: the withdrawal is about the platform and
    /// the operator's flags, not about who is reading the answer.
    search_tools: SearchToolSet = .{},
    /// This round can present a plan for approval (`--permission-mode plan`,
    /// an agent whose mode is planning). Keeps `ExitPlanMode` loaded in a
    /// non-interactive plan run, where it really is reachable.
    plan_mode: bool = false,
    /// This round is a code review. Keeps `ReportFindings` loaded in a
    /// non-interactive review run, which is the one place its schema's own
    /// "only when the active code-review instructions tell you to" applies.
    review_mode: bool = false,
    /// bench-r17: does this session have the task-tracking tools AT ALL?
    ///
    /// "The task-tracking tools, `TaskCreate`, `TaskGet`, `TaskUpdate`,
    /// `TaskList`, and `TodoWrite`, are available by default only on Opus 4.7,
    /// Sonnet 4.6, Haiku 4.5, and earlier models. ... On every other model,
    /// Claude Code leaves the tools out unless you opt in. The same applies to
    /// a model ID Claude Code doesn't recognize, such as a custom model name
    /// served through an LLM gateway." (tools-reference, "Task tool
    /// availability".)
    ///
    /// This is the MODEL dimension, which the gate below had no way to
    /// express: `taskToolsEnabled` reads `CLAUDE_CODE_ENABLE_TASKS` and so can
    /// only pick WHICH arm a session that has the tools gets. Measured on a
    /// kept bench capture of a default `-p` turn, the five schemas are 2,949 B
    /// of the 17,123 B `tools` array, re-sent on every round, and on a gateway
    /// model they advertised a checklist the docs say that model should not be
    /// given.
    ///
    /// Resolved by `agent_tools.resolveTaskTrackingTools` from the active
    /// model and the three documented opt-ins
    /// (`CLAUDE_CODE_ENABLE_TODO_TOOLS`, `--allowedTools`, `--tools`); the
    /// model-id half is `core/task_tool_models.zig`. The default is true --
    /// the set this file advertised before the model dimension existed -- so a
    /// caller with no model in reach (tests, the API server) is unaffected.
    task_tools: bool = true,
    /// bench-r18: the `--tools` allowlist, when the flag NARROWS the session
    /// (passed, non-empty, not the literal `default`). Null whenever the
    /// flag leaves the base set alone, which is every run that does not pass
    /// it.
    ///
    /// `--tools` is documented as "you get the ones you list and nothing
    /// more", and `agent_tools.isToolBlockedByCliFlags` honoured only the
    /// "nothing more" half: it SUBTRACTS from the advertised set and has no
    /// way to add to it. So a run launched with
    /// `--tools Bash,Read,Write,EnterWorktree,ExitWorktree` advertised
    /// `Bash,Read,Write` and nothing else -- the two worktree tools are
    /// deferred builtins, the subtractive filter never put them back, and
    /// the model was handed a tool set that silently omitted two of the five
    /// names the operator asked for. A non-interactive run has exactly one
    /// turn to work with, so a tool parked behind a `ToolSearch` hop it was
    /// never steered at is a tool that cannot be called at all.
    ///
    /// Naming a tool here therefore PROMOTES it into the advertised set, the
    /// same move a `ToolSearch` disclosure makes (see `DisclosedToolSet`).
    /// It is additive only: every other flag keeps subtracting afterwards
    /// (`ToolVisibility`), so `--tools X --disallowedTools X` still ends up
    /// with no `X`, and a dynamic MCP/chrome schema that set `should_defer`
    /// keeps its `alwaysLoad` behaviour.
    ///
    /// Borrowed from `Config.tools_allowlist`; the config outlives the shape.
    named_tools: ?[]const u8 = null,

    /// Does this session's `--tools` allowlist name `tool_name`?
    pub fn namesTool(self: SessionShape, tool_name: []const u8) bool {
        const csv = self.named_tools orelse return false;
        return toolNameListNamesTool(csv, tool_name);
    }
};

/// Does `csv` -- a comma/space-separated tool-name list as carried by
/// `--tools`/`--allowedTools`/`--disallowedTools` -- name `tool_name`?
///
/// Case-insensitive on the bare name. An entry written in the `Bash(git *)`
/// pattern form is accepted but only the part before the first `(` is
/// compared: argument-scoped matching is a permission-engine concern, not a
/// schema-visibility one. Lives here because both the schema layer (the
/// `--tools` promotion above) and `agent_tools` (the subtractive filter) have
/// to answer it the same way, and two copies of the parse is how one of them
/// drifts.
pub fn toolNameListNamesTool(csv: []const u8, tool_name: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, csv, ", \t\r\n");
    while (it.next()) |raw| {
        var entry = raw;
        if (std.mem.indexOfScalar(u8, entry, '(')) |paren_idx| entry = entry[0..paren_idx];
        entry = std.mem.trim(u8, entry, " \t");
        if (entry.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(entry, tool_name)) return true;
    }
    return false;
}

pub fn isAlwaysLoadedToolName(name: []const u8) bool {
    return isAlwaysLoadedToolNameFor(name, .{});
}

pub fn isAlwaysLoadedToolNameFor(name: []const u8, shape: SessionShape) bool {
    // The task-tracking arms, decided at runtime and mutually exclusive: one
    // of the five names is always loaded and the other four are deferred --
    // but only in a session that has the tools at all. bench-r17: on a model
    // the docs exclude (and on a model id Claude Code cannot place, which is
    // every gateway deployment name), NEITHER arm is loaded. See
    // `SessionShape.task_tools`.
    if (isAnyTaskTrackingToolName(name)) {
        if (!shape.task_tools) return false;
        return if (isTaskTrackingToolName(name)) taskToolsEnabled() else !taskToolsEnabled();
    }
    for (ALWAYS_LOADED_TOOL_NAMES) |n| {
        if (!std.mem.eql(u8, n, name)) continue;
        return canFireInSession(name, shape);
    }
    return false;
}

/// False only for a name in `ALWAYS_LOADED_TOOL_NAMES` that this session
/// shape cannot reach. Everything else answers true, including every name
/// that is not in the list at all -- this decides whether an always-loaded
/// tool stays always-loaded, not whether a tool exists.
fn canFireInSession(name: []const u8, shape: SessionShape) bool {
    // The search tools are asked FIRST and are not gated on interactivity:
    // the documented default withdraws them from a REPL exactly as it does
    // from a `-p` run, and only one of `SearchToolSet`'s arms brings them
    // back. Everything below this line is the reachability gate.
    if (isSearchToolName(name)) return shape.search_tools.has(name);
    if (shape.interactive) return true;
    if (std.mem.eql(u8, name, "ExitPlanMode")) return shape.plan_mode;
    if (std.mem.eql(u8, name, "ReportFindings")) return shape.review_mode;
    if (std.mem.eql(u8, name, "ScheduleWakeup")) return false;
    if (std.mem.eql(u8, name, "ListAgents")) return false;
    // bench-r16: the fifth, and the one the r11 note above said was blocked
    // on "trimming that prompt text". In a `-p` run nobody can answer, and
    // the headless autonomy paragraph the same request carries says so in as
    // many words ("The user is not watching in real time and cannot answer
    // questions mid-task"). So the schema was 1.9 KB per round advertising a
    // channel that cannot carry anything, beside a paragraph telling the
    // model not to use it. The four prompt surfaces that named it are now
    // gated on the same `interactive` bit, which is what unblocks this.
    if (std.mem.eql(u8, name, "AskUserQuestion")) return false;
    return true;
}

/// The two tools Claude Code adds for a server that supports resources:
/// ListMcpResourcesTool "Lists resources exposed by connected MCP servers"
/// and ReadMcpResourceTool "Reads a specific MCP resource by URI". They are
/// deferred by default (no resources-capable server, nothing to list) and
/// promoted into the advertised set the moment one connects.
pub fn isMcpResourceToolName(name: []const u8) bool {
    return std.mem.eql(u8, name, "ListMcpResourcesTool") or
        std.mem.eql(u8, name, "ReadMcpResourceTool") or
        std.mem.eql(u8, name, "ReadMcpResourceDirTool");
}

/// True when a tool's full schema should NOT be emitted on every
/// turn. Builtins are gated by `isAlwaysLoadedToolName`; dynamic
/// tools (MCP, chrome bridge) can opt in by setting the
/// `should_defer` field on their ToolSchema.
pub fn isDeferredTool(schema: types.ToolSchema) bool {
    return isDeferredToolFor(schema, .{});
}

/// `isDeferredTool` for a known session shape. One predicate, one answer:
/// every surface that has to agree with the request's `tools` array -- the
/// `system:init` tool line, the deferred-tool advisory, `prompt inspect` --
/// asks this with the same shape the request was built with.
pub fn isDeferredToolFor(schema: types.ToolSchema, shape: SessionShape) bool {
    // A tool `ToolSearch` has already loaded for this session is no longer
    // deferred: its schema belongs in the next request's `tools` array, or
    // the load bought the model nothing on an OpenAI-shaped provider. See
    // `DisclosedToolSet`.
    if (shape.disclosed) |set| {
        if (set.has(schema.name)) return false;
    }
    if (schema.should_defer) return true;
    // bench-r18: a BUILTIN the operator named in `--tools` is promoted too.
    // The flag's own contract is "you get the ones you list and nothing
    // more"; the subtractive filter downstream enforces the second half, and
    // this is the first. Asked after `should_defer` so a dynamic MCP schema
    // keeps its `alwaysLoad` deferral -- the flag narrows the tool set, it is
    // not an MCP upfront-load switch. See `SessionShape.named_tools`.
    //
    // Two families are DELIBERATELY left out of the promotion, because
    // `--tools` already has a documented arm in each of their own resolvers
    // and a second, blunter one here would contradict it:
    //
    //   * the five task-tracking names, whose two arms are MUTUALLY
    //     EXCLUSIVE. Which arm a session gets is `CLAUDE_CODE_ENABLE_TASKS`'s
    //     decision; `--tools` only decides whether the family is available at
    //     all (`agent_tools.resolveTaskTrackingTools`, which reads the same
    //     list and moves `shape.task_tools`). Promoting every named one would
    //     advertise `TodoWrite` beside the four tools it is documented as
    //     provided INSTEAD of -- the exact contradiction
    //     `isAlwaysLoadedToolNameFor` exists to prevent.
    //   * `Glob`/`Grep`, whose `--tools` arm is arm (1) of
    //     `agent_tools.resolveSearchTools` and arrives here as
    //     `shape.search_tools`. That resolver also unions in the arms a bare
    //     name cannot express (an `--allowedTools` entry restores BOTH, a
    //     session with no `Bash` gets both back), so it has to stay the one
    //     answer.
    if (!isAnyTaskTrackingToolName(schema.name) and
        !isSearchToolName(schema.name) and
        shape.namesTool(schema.name)) return false;
    return !isAlwaysLoadedToolNameFor(schema.name, shape);
}

/// Does `text` point the model at the tool `name` -- i.e. name it as a whole
/// identifier rather than as the prefix of a longer one? The boundary check is
/// the whole point: without it, looking for `Task` hits every `TaskCreate` and
/// looking for `Read` hits `ReadMcpResourceTool`.
///
/// bench-r8 (r2): this exists so prompt text and tool descriptions can be
/// checked against the deferral gate above. A prompt or description that
/// names a tool whose schema is NOT in the same request costs the model a
/// ToolSearch round-trip it cannot see coming, so the two have to move
/// together -- see the tests in this file and in `core/prompt_helpers.zig`.
pub fn namesToolIdentifier(text: []const u8, name: []const u8) bool {
    const isWordByte = struct {
        fn f(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '_';
        }
    }.f;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |at| {
        from = at + 1;
        if (at > 0 and isWordByte(text[at - 1])) continue;
        const after = at + name.len;
        if (after < text.len and isWordByte(text[after])) continue;
        return true;
    }
    return false;
}

/// Phase 9 Task 11 (tools-09): whether a deferred tool should be advertised in
/// the deferred-tool advisory given the session's interactivity. Mirrors the
/// reference's `isSyntheticOutputToolEnabled` gating: StructuredOutput exists
/// only in a non-interactive (one-shot) session and would confuse the model in
/// an interactive one, so it is hidden from the advisory (and thus from
/// ToolSearch's loadable set) when `non_interactive` is false. Every other
/// deferred tool is unaffected. Pure -- directly unit-testable.
pub fn shouldAdvertiseDeferredTool(schema: types.ToolSchema, non_interactive: bool) bool {
    if (std.mem.eql(u8, schema.name, "StructuredOutput")) return non_interactive;
    return true;
}

/// Names of every deferred builtin tool advertised in the given session mode,
/// joined with ", ". The agent runtime appends this to the system prompt so the
/// model knows what it can fetch via ToolSearch. `non_interactive` gates
/// session-mode-specific tools (StructuredOutput). Allocated; caller owns.
/// cli-flags-missed-113/117: is `name` the `SendUserMessage` tool (or its
/// `send_user_message` dispatch synonym)? Duplicated here (rather than
/// importing `agent_tools.zig`'s equivalent) to avoid a cross-module
/// dependency from the tool-schema layer into the tool-execution layer for
/// one name check.
fn isSendUserMessageToolName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "SendUserMessage") or std.ascii.eqlIgnoreCase(name, "send_user_message");
}

/// Is `name` one of the tools whose full schema this turn already carries?
fn isAdvertisedToolName(advertised: []const types.ToolSchema, name: []const u8) bool {
    for (advertised) |schema| {
        if (std.mem.eql(u8, schema.name, name)) return true;
    }
    return false;
}

/// `advertised` is the tool set whose full schemas this turn's request
/// already carries. A tool present there must NOT also be named here: the
/// advisory tells the model a schema is "NOT loaded this turn" and has to be
/// fetched via ToolSearch first, which is a flat contradiction for a tool
/// whose schema is right there in the same request. Deriving the exclusion
/// from the advertised set rather than re-deciding it keeps the two sets
/// disjoint by construction -- `collectSchemas` promotes the MCP resource
/// tools out of the deferred set when a resources-capable server is
/// connected, and this list drops them in the same breath without knowing
/// why. Pass `&.{}` when no tool set has been built yet.
pub fn renderDeferredToolNamesListFor(
    allocator: std.mem.Allocator,
    non_interactive: bool,
    hide_brief_gated_tools: bool,
    advertised: []const types.ToolSchema,
) ![]u8 {
    return renderDeferredToolNamesListForShape(allocator, non_interactive, hide_brief_gated_tools, advertised, .{});
}

/// bench-r11: `renderDeferredToolNamesListFor` for a known session shape.
/// This is the discovery route for the four builtins a one-shot run defers,
/// so it has to ask with the SAME shape the request was built with -- asked
/// with the interactive default, those four are neither in the request's
/// `tools` array (the shape dropped them) nor in this advisory (the default
/// predicate says they are always loaded), and a tool in neither place is a
/// tool the model cannot reach at all.
pub fn renderDeferredToolNamesListForShape(
    allocator: std.mem.Allocator,
    non_interactive: bool,
    hide_brief_gated_tools: bool,
    advertised: []const types.ToolSchema,
    shape: SessionShape,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    var first = true;
    for (builtin_schemas) |schema| {
        if (!isDeferredToolFor(schema, shape)) continue;
        if (!shouldAdvertiseDeferredTool(schema, non_interactive)) continue;
        if (isAdvertisedToolName(advertised, schema.name)) continue;
        // A search tool this session does not have is WITHDRAWN, not
        // deferred. Both reach the model's request without a schema, but the
        // advisory means "ToolSearch this and then call it", and for `Glob`/
        // `Grep` that is the wrong route: the documented default hands file
        // search to `find`/`grep` through `Bash`, which the always-sent
        // prompt text says in the same request. Naming them here would cost
        // a round-trip and contradict that text. The schema still exists and
        // `ToolSearch` still serves it to a model that asks by name -- what
        // is removed is the steer.
        if (isSearchToolName(schema.name) and !shape.search_tools.has(schema.name)) continue;
        // bench-r17: same distinction for the five task-tracking names on a
        // model the docs exclude. "Claude Code leaves the tools out unless you
        // opt in" is a withdrawal, not a deferral -- the documented reason is
        // that the model does not need a written checklist and "the tools'
        // definitions and reminders take up context", which naming them in the
        // advisory would reintroduce as a ToolSearch steer. Unlike `Glob`/
        // `Grep` there is no replacement route to point at, so the advisory
        // says nothing at all. The documented opt-ins are how you get them
        // back, and they move `shape.task_tools`.
        if (!shape.task_tools and isAnyTaskTrackingToolName(schema.name)) continue;
        // cli-flags-missed-113/117: SendUserMessage is `--brief`-gated (off
        // by default) -- a model should not even be told it EXISTS (let
        // alone be able to ToolSearch its schema) unless the flag was
        // passed, matching Claude's own "Enable SendUserMessage tool..."
        // wording for a default-off tool.
        if (hide_brief_gated_tools and isSendUserMessageToolName(schema.name)) continue;
        if (!first) try out.appendSlice(", ");
        try out.appendSlice(schema.name);
        first = false;
    }
    return out.toOwnedSlice();
}

/// The BUILTIN tool names whose full schemas this session advertises, in
/// `builtin_schemas` order -- the same set `collectAdvertisedSchemas` emits,
/// decided by the same `isDeferredTool` predicate and the same MCP
/// resource-tool promotion.
///
/// bench-r10 (d): `system:init`'s `tools` array was built from the
/// `ALWAYS_LOADED_TOOL_NAMES` constant while the request was built from the
/// predicate, so the line advertised 16 names where the request carried 20 --
/// it was missing the whole `CLAUDE_CODE_ENABLE_TASKS` arm (TaskCreate /
/// TaskUpdate / TaskGet / TaskList, or TodoWrite in its place), and it could
/// not see the resource tools a resources-capable MCP server promotes. A
/// consumer reading the init line could not tell which tools the model was
/// actually offered. One predicate, one answer.
///
/// Names are borrowed from `builtin_schemas` (static), so the returned slice
/// is the only allocation and the caller frees it with `allocator.free`.
pub fn advertisedBuiltinToolNames(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
) ![][]const u8 {
    return advertisedBuiltinToolNamesFor(allocator, mcp, .{});
}

/// bench-r11: `advertisedBuiltinToolNames` for a known session shape. The
/// `system:init` line is emitted by a `-p` run, which is exactly the shape
/// that defers the four conditional builtins -- so it has to ask with the
/// same shape or it goes back to the bench-r10 (d) defect above, disagreeing
/// with the request it is describing.
pub fn advertisedBuiltinToolNamesFor(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
    shape: SessionShape,
) ![][]const u8 {
    const resource_tools_live = if (mcp) |client| client.anyConnectedServerSupportsResources() else false;
    var out = std.array_list.Managed([]const u8).init(allocator);
    errdefer out.deinit();
    for (builtin_schemas) |schema| {
        if (isDeferredToolFor(schema, shape) and !(resource_tools_live and isMcpResourceToolName(schema.name))) continue;
        try out.append(schema.name);
    }
    return out.toOwnedSlice();
}

/// Back-compat: the interactive (default) deferred-names advisory, with
/// SendUserMessage NOT hidden (existing callers/tests expect the full list).
/// StructuredOutput is excluded since it is non-interactive-only. Callers
/// that know the session is one-shot should use
/// `renderDeferredToolNamesListFor(allocator, true, ...)`.
pub fn renderDeferredToolNamesList(allocator: std.mem.Allocator) ![]u8 {
    return renderDeferredToolNamesListFor(allocator, false, false, &.{});
}

/// Sanitize MCP tool descriptions to mitigate prompt injection.
/// Strips control characters, cuts to `max_len` characters, and removes
/// patterns that could be confused with system instructions.
///
/// `max_len` is the DOCUMENTED description limit resolved by
/// `core/tool_search_policy.descriptionLimitFor` -- 4,096 characters for a
/// tool that loads upfront, 16,384 for one loaded through tool search, or
/// whatever `CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH` replaced both with. It
/// used to be a hardcoded `512` at each call site, which (plus the
/// `"MCP tool (<server>): "` prefix) is why an over-long description arrived
/// at exactly 530 characters however the session was configured.
fn sanitizeMcpDescription(allocator: std.mem.Allocator, raw: []const u8, max_len: usize) ![]u8 {
    const capped = tool_search_policy.cutToLimit(raw, max_len);
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    for (capped) |ch| {
        // Strip control characters except space/tab/newline
        if (ch < 0x20 and ch != ' ' and ch != '\t' and ch != '\n') continue;
        // Replace newlines with spaces to keep description single-line
        if (ch == '\n' or ch == '\r') {
            try out.append(' ');
            continue;
        }
        try out.append(ch);
    }

    return out.toOwnedSlice();
}

/// What a caller knows about the session that the MCP deferral policy needs
/// and `tool_schemas` cannot read for itself.
pub const McpAdvertiseOptions = struct {
    /// The session's tool-search mode. Null reads `ENABLE_TOOL_SEARCH` (and
    /// `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS`) from the environment, which
    /// is what every production caller wants; a test passes a mode to pin
    /// one arm without touching the process environment.
    mode: ?tool_search_policy.Mode = null,
    /// `cfg.model_context_window`, for the `ENABLE_TOOL_SEARCH=auto`
    /// threshold. 0 is "unknown", which keeps the documented default
    /// (deferred) rather than guessing the definitions fit.
    context_window_tokens: usize = 0,
    /// bench-r11: which of the conditionally-always-loaded builtins this
    /// session can actually reach (see `SessionShape`). The default describes
    /// an interactive session, which is the set this file advertised before
    /// the shape existed.
    session: SessionShape = .{},
};

/// One tool round's two halves: the schemas this request carries, and the
/// names of the MCP tools it keeps behind `ToolSearch`.
pub const ToolSet = struct {
    advertised: []types.ToolSchema,
    /// "Only tool names and server instructions load at session start."
    deferred_mcp_names: [][]const u8,

    pub fn deinit(self: *ToolSet, allocator: std.mem.Allocator) void {
        freeSchemas(allocator, self.advertised);
        freeToolNames(allocator, self.deferred_mcp_names);
        self.* = undefined;
    }
};

/// Back-compat entry point: the advertised tool set with the MCP deferral
/// policy read from the environment and no context-window hint. Callers that
/// have one (the agent runtime) should use `collectToolSet` so
/// `ENABLE_TOOL_SEARCH=auto` can measure its threshold and so the deferred
/// names come out of the same pass.
pub fn collectSchemas(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
    browser: ?*browser_bridge.BrowserBridge,
) ![]types.ToolSchema {
    return collectSchemasWithOptions(allocator, mcp, browser, .{});
}

pub fn collectSchemasWithOptions(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
    browser: ?*browser_bridge.BrowserBridge,
    options: McpAdvertiseOptions,
) ![]types.ToolSchema {
    const set = try collectToolSet(allocator, mcp, browser, options);
    freeToolNames(allocator, set.deferred_mcp_names);
    return set.advertised;
}

/// The names of the MCP tools this session keeps behind `ToolSearch`.
/// Caller frees with `freeToolNames`.
pub fn collectDeferredMcpToolNames(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
    options: McpAdvertiseOptions,
) ![][]const u8 {
    const set = try collectToolSet(allocator, mcp, null, options);
    freeSchemas(allocator, set.advertised);
    return set.deferred_mcp_names;
}

pub fn collectToolSet(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
    browser: ?*browser_bridge.BrowserBridge,
    options: McpAdvertiseOptions,
) !ToolSet {
    var names = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }
    const advertised = try collectAdvertisedSchemas(allocator, mcp, browser, options, &names);
    return .{ .advertised = advertised, .deferred_mcp_names = try names.toOwnedSlice() };
}

fn collectAdvertisedSchemas(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
    browser: ?*browser_bridge.BrowserBridge,
    options: McpAdvertiseOptions,
    deferred_names: ?*std.array_list.Managed([]const u8),
) ![]types.ToolSchema {
    var out = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        for (out.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
            if (schema.usage_hint.len > 0) allocator.free(schema.usage_hint);
            if (schema.search_hint.len > 0) allocator.free(schema.search_hint);
            if (schema.output_schema.len > 0) allocator.free(schema.output_schema);
        }
        out.deinit();
    }

    // "Claude Code automatically provides tools to list and read MCP
    // resources when servers support them." Resolved BEFORE the builtin loop
    // so the two resource tools can be promoted out of the deferred set in
    // the same pass. A server that declares `resources` is the only thing
    // that can turn them on: with no such server they stay deferred, exactly
    // as before. Reads only what a handshake already recorded -- the startup
    // connect (`Client.connectUpfrontServers`, called once per session) is
    // what puts a session there, never this function.
    const resource_tools_live = if (mcp) |client| client.anyConnectedServerSupportsResources() else false;

    for (builtin_schemas) |schema| {
        // Skip deferred tools: their name is surfaced separately via
        // the deferred-tool-names system reminder. The model fetches
        // the full schema via ToolSearch on demand.
        if (isDeferredToolFor(schema, options.session) and !(resource_tools_live and isMcpResourceToolName(schema.name))) continue;
        try out.ensureUnusedCapacity(1);
        const dup_name = try allocator.dupe(u8, schema.name);
        errdefer allocator.free(dup_name);
        const dup_description = try allocator.dupe(u8, schema.description);
        errdefer allocator.free(dup_description);
        const dup_schema = try allocator.dupe(u8, schema.json_schema);
        errdefer allocator.free(dup_schema);
        const dup_hint = try allocator.dupe(u8, schema.usage_hint);
        errdefer allocator.free(dup_hint);
        const dup_search_hint = try allocator.dupe(u8, schema.search_hint);
        errdefer allocator.free(dup_search_hint);
        const dup_output_schema = try allocator.dupe(u8, schema.output_schema);
        out.appendAssumeCapacity(.{
            .name = dup_name,
            .description = dup_description,
            .json_schema = dup_schema,
            .usage_hint = dup_hint,
            .search_hint = dup_search_hint,
            // tools-12: declarative structured-output shape, dup'd/freed with
            // the same len>0 symmetry as usage_hint / search_hint.
            .output_schema = dup_output_schema,
            // tools-10: value type, copied by value (no dup/free needed).
            .max_result_size_chars = schema.max_result_size_chars,
        });
    }

    // tools-03: advertise real per-(server,tool) `mcp__<server>__<tool>`
    // schemas for servers that are ALREADY connected in this process --
    // mirrors the same isConnected-then-listTools pattern used for the
    // chrome bridge below, so a slow/unreachable server never blocks this
    // call (we never initiate a NEW connection here, only read from an
    // existing session). Dispatch already handles these names generically
    // via handleMcpDynamic -> mcp.invoke(server, tool, payload), so no
    // dispatch changes were needed -- this is purely additive schema
    // discovery. mcp_servers_list/mcp_invoke remain available as the
    // fallback for servers that are not yet connected.
    if (mcp) |client| {
        const plan = mcpDeferralPlan(allocator, client, options);
        try appendMcpToolSchemas(allocator, &out, deferred_names, client, plan, .advertised);
    }

    // Discover tools from Chrome browser bridge
    if (browser) |bridge| {
        if (bridge.isConnected()) {
            const chrome_tools = bridge.listTools() catch try allocator.alloc(mcp_client.ToolInfo, 0);
            defer mcp_client.freeToolInfos(allocator, chrome_tools);

            // The chrome bridge is a locally-attached, operator-enabled
            // surface rather than a configured MCP server, so there is no
            // `alwaysLoad` entry for it and nothing to defer it behind: its
            // tools always load upfront, and they take the upfront
            // description limit with them.
            const chrome_desc_limit = tool_search_policy.descriptionLimitFor(false);
            for (chrome_tools) |tool| {
                try out.ensureUnusedCapacity(1);
                const schema_name = try mcp_name.buildMcpToolName(allocator, "chrome", tool.name);
                errdefer allocator.free(schema_name);
                const safe_chrome_desc = try sanitizeMcpDescription(allocator, tool.description, chrome_desc_limit);
                defer allocator.free(safe_chrome_desc);
                const schema_desc = if (safe_chrome_desc.len > 0)
                    try std.fmt.allocPrint(allocator, "Chrome browser tool: {s}", .{safe_chrome_desc})
                else
                    try std.fmt.allocPrint(allocator, "Chrome browser tool: {s}", .{tool.name});
                errdefer allocator.free(schema_desc);
                const dup_schema = try allocator.dupe(u8, tool.input_schema);
                out.appendAssumeCapacity(.{
                    .name = schema_name,
                    .description = schema_desc,
                    .json_schema = dup_schema,
                });
            }
        }
    }

    return out.toOwnedSlice();
}

/// Which side of the deferral line a caller wants.
pub const McpSchemaSide = enum {
    /// The tools whose full schemas go into this turn's request.
    advertised,
    /// The tools behind `ToolSearch`: named to the model, schema on demand.
    deferred,
    /// Both, for `ToolSearch` itself -- it must be able to load any MCP tool
    /// the model asks for by name, advertised or not.
    all,
};

/// Walk every MCP server with a live session (or a cached tool list) in this
/// process and append one `mcp__<server>__<tool>` schema per tool on the
/// requested side of `plan`.
///
/// A live session is listed fresh; a server whose session has gone away is
/// advertised from the last list this process saw of it. See
/// `Client.cachedToolList` for why a dropped session must not take the
/// server's tools out of the tool set: the terminal-error path of a
/// `tools/call` clears the stdio session, so the round after a per-server
/// `timeout` fired would otherwise offer no `mcp__*` tool at all. Neither
/// branch connects -- a slow or unreachable server never blocks this call,
/// and only `Client.connectUpfrontServers` (once per session) establishes a
/// session.
///
/// Dispatch already handles these names generically via `handleMcpDynamic` ->
/// `mcp.invoke(server, tool, payload)`, so a deferred tool stays callable the
/// moment the model has its schema.
///
/// `deferred_names`, when given, collects the NAME of every tool this pass
/// skipped because it is deferred, in the same walk -- so the advertised set
/// and the names the model is told about come out of one `tools/list` per
/// server rather than two.
fn appendMcpToolSchemas(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(types.ToolSchema),
    deferred_names: ?*std.array_list.Managed([]const u8),
    client: *mcp_client.Client,
    plan: tool_search_policy.Plan,
    side: McpSchemaSide,
) !void {
    const servers = client.list() catch return;
    defer mcp_client.freeServers(allocator, servers);
    for (servers) |server| {
        const server_policy = client.serverDeferralPolicy(server.name);
        const listed: ?[]mcp_client.ToolInfo = if (client.isConnected(server.name))
            client.listTools(server.name) catch null
        else
            null;
        defer if (listed) |l| mcp_client.freeToolInfos(allocator, l);
        const server_tools: []const mcp_client.ToolInfo = listed orelse
            (client.cachedToolList(server.name) orelse continue);
        for (server_tools) |tool| {
            const schema_name = try mcp_name.buildMcpToolName(allocator, server.name, tool.name);
            var name_is_owned = false;
            defer if (!name_is_owned) allocator.free(schema_name);

            // Admission control, before the deferral decision and before any
            // side of it: a tool the Claude API refuses takes the WHOLE
            // request down with it, so leaving it out is what "keeps the
            // server's other tools working". It is left out of the deferred
            // NAMES too -- a name the model can ask `ToolSearch` to load is a
            // name it can then call, and loading the schema would put the
            // refused tool back in the next request.
            //
            // The tool stays in `/mcp`, which is the only way an operator is
            // told to shorten a name or fix a schema: this drops it from the
            // request, not from the session. See `core/mcp_tool_admission`
            // for the two rules and for where the companion schema REWRITE
            // (a root-level combinator) happens instead.
            if (mcp_tool_admission.rejection(allocator, schema_name, tool.input_schema) != null) continue;

            const deferred = plan.shouldDefer(server_policy, tool.always_load);
            if (deferred) {
                if (deferred_names) |names| {
                    try names.ensureUnusedCapacity(1);
                    const dup = try allocator.dupe(u8, schema_name);
                    names.appendAssumeCapacity(dup);
                }
            }
            switch (side) {
                .advertised => if (deferred) continue,
                .deferred => if (!deferred) continue,
                .all => {},
            }
            // "The description of a tool that Claude loads through tool
            // search: 16,384 characters" vs. 4,096 for one that loads
            // upfront -- the same tool takes the shorter limit when it is
            // not deferred.
            const desc_limit = tool_search_policy.descriptionLimitFor(deferred);
            try out.ensureUnusedCapacity(1);
            const safe_desc = try sanitizeMcpDescription(allocator, tool.description, desc_limit);
            defer allocator.free(safe_desc);
            const schema_desc = if (safe_desc.len > 0)
                try std.fmt.allocPrint(allocator, "MCP tool ({s}): {s}", .{ server.name, safe_desc })
            else
                try std.fmt.allocPrint(allocator, "MCP tool ({s}): {s}", .{ server.name, tool.name });
            errdefer allocator.free(schema_desc);
            const dup_schema = try allocator.dupe(u8, tool.input_schema);
            out.appendAssumeCapacity(.{
                .name = schema_name,
                .description = schema_desc,
                .json_schema = dup_schema,
                .should_defer = deferred,
            });
            name_is_owned = true;
        }
    }
}

/// The `mcp__<server>__<tool>` schemas on one side of the deferral line.
/// Caller frees with `freeSchemas`.
pub fn collectMcpToolSchemas(
    allocator: std.mem.Allocator,
    client: *mcp_client.Client,
    options: McpAdvertiseOptions,
    side: McpSchemaSide,
) ![]types.ToolSchema {
    var out = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        for (out.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
        }
        out.deinit();
    }
    const plan = mcpDeferralPlan(allocator, client, options);
    try appendMcpToolSchemas(allocator, &out, null, client, plan, side);
    return out.toOwnedSlice();
}

/// Free a name list from `collectDeferredMcpToolNames` / `ToolSet`.
pub fn freeToolNames(allocator: std.mem.Allocator, names: [][]const u8) void {
    for (names) |n| allocator.free(n);
    allocator.free(names);
}

/// Resolve this session's MCP deferral policy. In `auto` mode the answer
/// depends on the total weight of every tool that WOULD be deferred, so one
/// extra read-only pass over the cached tool lists happens here; the other
/// two modes need no pass at all.
fn mcpDeferralPlan(
    allocator: std.mem.Allocator,
    client: *mcp_client.Client,
    options: McpAdvertiseOptions,
) tool_search_policy.Plan {
    const mode = options.mode orelse tool_search_policy.modeFromEnv();
    switch (mode) {
        .auto => {},
        else => return tool_search_policy.Plan.fromMode(mode, 0, options.context_window_tokens),
    }
    // A probe plan with tool search unconditionally on: its `advertised` set
    // would be exactly the tools the mode cannot defer anyway, so its
    // `deferred` set is the candidate set the threshold is measured over.
    const probe = tool_search_policy.Plan{ .mode = .deferred, .auto_crossed = true };
    var candidates = std.array_list.Managed(types.ToolSchema).init(allocator);
    defer {
        for (candidates.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
        }
        candidates.deinit();
    }
    // Out of memory here must not change which tools are advertised, so the
    // documented default (tool search on) stands.
    appendMcpToolSchemas(allocator, &candidates, null, client, probe, .deferred) catch
        return tool_search_policy.Plan.fromMode(mode, std.math.maxInt(usize), options.context_window_tokens);
    var total: usize = 0;
    for (candidates.items) |schema| {
        total += tool_search_policy.definitionTokens(schema.name, schema.description, schema.json_schema);
    }
    return tool_search_policy.Plan.fromMode(mode, total, options.context_window_tokens);
}

/// tools-10: resolve the artifact-persistence threshold for a tool by name.
/// Scans builtin_schemas for a matching entry (alias-aware, mirroring the
/// dispatch table's Read/file_read/read and Grep/grep groupings) and returns
/// its `max_result_size_chars` when set; otherwise falls back to the global
/// default. `maxInt(usize)` means "never artifact" (the Read exemption).
///
/// `global_default` is `cfg.tool_output_artifact_threshold_bytes`; passed in
/// rather than importing config so this stays a pure, directly-testable helper.
pub fn maxResultSizeForTool(tool_name: []const u8, global_default: usize) usize {
    // Exact-name pass first (covers canonical schema names and the lower/upper
    // alias entries that exist in builtin_schemas, e.g. both "file_read" and
    // "Read").
    for (builtin_schemas) |schema| {
        if (std.mem.eql(u8, schema.name, tool_name) and schema.max_result_size_chars != 0) {
            return schema.max_result_size_chars;
        }
    }
    // Alias normalization: the dispatch table maps several names to one handler
    // (file_read/Read/read, Grep/grep). builtin_schemas only carries the
    // override on some of those spellings, so map the remaining aliases onto a
    // canonical schema name and retry. Keep this map tiny and explicit -- only
    // the tools that actually set an override need an entry.
    // tools-02: "file_read" no longer carries its own schema entry (the
    // snake_case duplicate was removed), so it needs an explicit alias here
    // too -- same treatment "read" already got.
    const canonical: ?[]const u8 = if (std.mem.eql(u8, tool_name, "read") or std.mem.eql(u8, tool_name, "file_read"))
        "Read"
    else if (std.mem.eql(u8, tool_name, "grep"))
        "Grep"
    else
        null;
    if (canonical) |name| {
        for (builtin_schemas) |schema| {
            if (std.mem.eql(u8, schema.name, name) and schema.max_result_size_chars != 0) {
                return schema.max_result_size_chars;
            }
        }
    }
    return global_default;
}

/// Is `StructuredOutput` already in `schemas`?
pub fn hasStructuredOutput(schemas: []const types.ToolSchema) bool {
    for (schemas) |s| {
        if (std.mem.eql(u8, s.name, structured_output_tool_name)) return true;
    }
    return false;
}

pub const structured_output_tool_name = "StructuredOutput";

/// `schemas` plus the `StructuredOutput` tool, advertised EAGERLY with the
/// caller's `--json-schema` as its input schema.
///
/// Documented (headless, "Get structured output"): `--json-schema` is
/// delivered to the model as a tool it must call, and "the structured output
/// [lands] in the structured_output field". zcode defines the tool and
/// validates its payload, but left it in the DEFERRED set -- reachable only
/// through a ToolSearch advisory -- so a `--json-schema` run advertised no
/// `StructuredOutput` anywhere in its request. The model could not call the
/// one tool it was required to call exactly once, every round failed the
/// structured-output check, and the run burned its whole retry budget on
/// byte-identical requests before exiting
/// `error_max_structured_output_retries`. A tool the run REQUIRES cannot be
/// one the model has to go looking for.
///
/// The tool's input schema is the caller's schema verbatim, which is both what
/// the reference does and what makes the advertised contract match the one
/// `tools/structured_output.validate` enforces; an empty/absent caller schema
/// falls back to the builtin's permissive `{"type":"object"}`.
///
/// Returns a fresh list owned by the caller (free with `freeSchemas`);
/// `schemas` is left untouched, so the caller frees it as before.
pub fn withEagerStructuredOutput(
    allocator: std.mem.Allocator,
    schemas: []const types.ToolSchema,
    caller_schema_json: []const u8,
) ![]types.ToolSchema {
    const template = blk: {
        for (builtin_schemas) |s| {
            if (std.mem.eql(u8, s.name, structured_output_tool_name)) break :blk s;
        }
        return error.StructuredOutputSchemaMissing;
    };

    var out = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        freeSchemas(allocator, out.toOwnedSlice() catch &.{});
    }
    try out.ensureUnusedCapacity(schemas.len + 1);
    for (schemas) |s| try out.append(try dupeSchema(allocator, s));

    var eager = template;
    const trimmed = std.mem.trim(u8, caller_schema_json, " \t\r\n");
    if (trimmed.len > 0) eager.json_schema = trimmed;
    // Eager, not deferred: that is the whole point of this function.
    eager.should_defer = false;
    try out.append(try dupeSchema(allocator, eager));

    return out.toOwnedSlice();
}

/// Deep-copy one schema with the exact field ownership `freeSchemas` expects.
fn dupeSchema(allocator: std.mem.Allocator, s: types.ToolSchema) !types.ToolSchema {
    const name = try allocator.dupe(u8, s.name);
    errdefer allocator.free(name);
    const description = try allocator.dupe(u8, s.description);
    errdefer allocator.free(description);
    const json_schema = try allocator.dupe(u8, s.json_schema);
    errdefer allocator.free(json_schema);
    const usage_hint = try allocator.dupe(u8, s.usage_hint);
    errdefer allocator.free(usage_hint);
    const search_hint = try allocator.dupe(u8, s.search_hint);
    errdefer allocator.free(search_hint);
    const output_schema = try allocator.dupe(u8, s.output_schema);
    var copy = s;
    copy.name = name;
    copy.description = description;
    copy.json_schema = json_schema;
    copy.usage_hint = usage_hint;
    copy.search_hint = search_hint;
    copy.output_schema = output_schema;
    return copy;
}

pub fn freeSchemas(
    allocator: std.mem.Allocator,
    schemas: []types.ToolSchema,
) void {
    for (schemas) |schema| {
        allocator.free(schema.name);
        allocator.free(schema.description);
        allocator.free(schema.json_schema);
        if (schema.usage_hint.len > 0) allocator.free(schema.usage_hint);
        if (schema.search_hint.len > 0) allocator.free(schema.search_hint);
        if (schema.output_schema.len > 0) allocator.free(schema.output_schema);
    }
    allocator.free(schemas);
}

const testing = std.testing;

test "bench-r15: a ToolSearch disclosure promotes the tool out of the deferred half" {
    // `ToolSearch` returned a schema and recorded nothing, so the next
    // request's `tools` array was byte-identical. On an OpenAI-shaped
    // provider the server can only emit a `tool_calls` entry for a tool
    // listed there, so the model's call for the tool it had just loaded came
    // back as plain assistant text and the turn stalled.
    var disclosed: DisclosedToolSet = .{};
    const shape_before = SessionShape{ .interactive = false };
    const shape_after = SessionShape{ .interactive = false, .disclosed = &disclosed };

    // `Monitor` is deferred by its own schema flag in every session.
    const monitor = for (builtin_schemas) |s| {
        if (std.mem.eql(u8, s.name, "Monitor")) break s;
    } else return error.SkipZigTest;

    try testing.expect(isDeferredToolFor(monitor, shape_before));
    try testing.expect(isDeferredToolFor(monitor, shape_after));
    disclosed.record("Monitor");
    try testing.expect(!isDeferredToolFor(monitor, shape_after));
    // And a shape with no disclosure log is untouched.
    try testing.expect(isDeferredToolFor(monitor, shape_before));
}

test "bench-r15: a disclosed search tool joins the advertised set and leaves the advisory" {
    // The withdrawal and the disclosure are different statements: the
    // platform default withdraws `Grep` and points the model at bash `grep`,
    // but a model that asks for `Grep` by name gets the schema -- and then
    // has to be able to CALL it.
    if (!search_tools_out_of_default_set) return error.SkipZigTest;

    const grep = for (builtin_schemas) |s| {
        if (std.mem.eql(u8, s.name, "Grep")) break s;
    } else return error.SkipZigTest;

    var disclosed: DisclosedToolSet = .{};
    const shape = SessionShape{ .disclosed = &disclosed };
    try testing.expect(isDeferredToolFor(grep, shape));

    disclosed.record("Grep");
    try testing.expect(!isDeferredToolFor(grep, shape));

    // The advisory names deferred tools; a promoted one is no longer there.
    const advisory = try renderDeferredToolNamesListForShape(testing.allocator, true, false, &.{}, shape);
    defer testing.allocator.free(advisory);
    try testing.expect(std.mem.indexOf(u8, advisory, "Grep") == null);

    // And the advertised builtin names now carry it.
    const names = try advertisedBuiltinToolNamesFor(testing.allocator, null, shape);
    defer testing.allocator.free(names);
    var found = false;
    for (names) |n| {
        if (std.mem.eql(u8, n, "Grep")) found = true;
    }
    try testing.expect(found);
}

test "bench-r18: --tools promotes a deferred builtin into the advertised set" {
    // The failure this pins: a run launched with
    // `--tools Bash,Read,Write,EnterWorktree,ExitWorktree` advertised exactly
    // `Bash,Read,Write`. Both worktree tools have full schemas and neither is
    // in `ALWAYS_LOADED_TOOL_NAMES`, so `isDeferredToolFor` answered true and
    // the advertised-set builder skipped them -- while the only thing
    // `--tools` could do downstream was SUBTRACT. The model was handed a tool
    // set missing two of the five names the operator asked for, and a
    // non-interactive run has one turn in which to notice.
    const exit_wt = for (builtin_schemas) |s| {
        if (std.mem.eql(u8, s.name, "ExitWorktree")) break s;
    } else return error.SkipZigTest;
    const bare = SessionShape{ .interactive = false };
    try testing.expect(isDeferredToolFor(exit_wt, bare));

    const named = SessionShape{
        .interactive = false,
        .named_tools = "Bash,Read,Write,EnterWorktree,ExitWorktree",
    };
    try testing.expect(!isDeferredToolFor(exit_wt, named));

    // Case-insensitive, and a `Bash(git *)`-shaped entry names the bare tool.
    try testing.expect((SessionShape{ .named_tools = "exitworktree" }).namesTool("ExitWorktree"));
    try testing.expect((SessionShape{ .named_tools = "Bash(git *), ExitWorktree" }).namesTool("Bash"));

    // A tool the operator did NOT list stays deferred: the promotion is
    // exactly the named set, never "everything once the flag is used".
    const cron = for (builtin_schemas) |s| {
        if (std.mem.eql(u8, s.name, "CronCreate")) break s;
    } else return error.SkipZigTest;
    try testing.expect(isDeferredToolFor(cron, named));

    // The advertised builtin names carry the promoted tool, and the advisory
    // -- which would otherwise tell the model to ToolSearch a schema the same
    // request already holds -- does not.
    const names = try advertisedBuiltinToolNamesFor(testing.allocator, null, named);
    defer testing.allocator.free(names);
    var found_exit = false;
    for (names) |n| {
        if (std.mem.eql(u8, n, "ExitWorktree")) found_exit = true;
    }
    try testing.expect(found_exit);

    const advisory = try renderDeferredToolNamesListForShape(testing.allocator, true, false, &.{}, named);
    defer testing.allocator.free(advisory);
    try testing.expect(std.mem.indexOf(u8, advisory, "ExitWorktree") == null);
    // ... and still names one the operator left out.
    try testing.expect(std.mem.indexOf(u8, advisory, "CronCreate") != null);
}

test "bench-r18: the --tools promotion leaves the task and search families to their resolvers" {
    // Both families already have a documented `--tools` arm somewhere else,
    // and the promotion must not open a second one. The task arms are
    // MUTUALLY EXCLUSIVE: a run that names all five (which is what a
    // `--tools` list has to do to opt a session in at all) must still get one
    // arm, never `TodoWrite` beside the four tools it replaces.
    const all_five = SessionShape{
        .interactive = false,
        .named_tools = "Bash,Read,Write,TaskCreate,TaskUpdate,TaskGet,TaskList,TodoWrite",
    };
    const todo = for (builtin_schemas) |s| {
        if (std.mem.eql(u8, s.name, LEGACY_TASK_TRACKING_TOOL_NAME)) break s;
    } else return error.SkipZigTest;
    const task_create = for (builtin_schemas) |s| {
        if (std.mem.eql(u8, s.name, "TaskCreate")) break s;
    } else return error.SkipZigTest;
    // Exactly one arm, whichever `CLAUDE_CODE_ENABLE_TASKS` selects.
    try testing.expect(isDeferredToolFor(todo, all_five) != isDeferredToolFor(task_create, all_five));

    // And a withdrawn family stays withdrawn: naming the tools is how
    // `resolveTaskTrackingTools` opts the session in, which moves
    // `task_tools` -- it is not a second route around the gate.
    const withdrawn = SessionShape{
        .interactive = false,
        .task_tools = false,
        .named_tools = "Bash,TaskCreate,TodoWrite",
    };
    try testing.expect(isDeferredToolFor(todo, withdrawn));
    try testing.expect(isDeferredToolFor(task_create, withdrawn));

    // `Glob`/`Grep` answer from `search_tools`, the resolver that also knows
    // the arms a bare name cannot express.
    if (!search_tools_out_of_default_set) return;
    const grep = for (builtin_schemas) |s| {
        if (std.mem.eql(u8, s.name, "Grep")) break s;
    } else return error.SkipZigTest;
    try testing.expect(isDeferredToolFor(grep, .{ .interactive = false, .named_tools = "Bash,Grep" }));
    try testing.expect(!isDeferredToolFor(grep, .{
        .interactive = false,
        .named_tools = "Bash,Grep",
        .search_tools = .{ .glob = false, .grep = true },
    }));
}

test "bench-r18: --tools does not override a dynamic schema's own deferral" {
    // `should_defer` is how an MCP/chrome schema carries its `alwaysLoad`
    // decision. `--tools` narrows the tool SET; it is not an MCP
    // upfront-load switch, so a named dynamic tool keeps its deferral and the
    // promotion stays a builtin-only move.
    const dynamic = types.ToolSchema{
        .name = "mcp__bench__slow",
        .description = "d",
        .json_schema = "{}",
        .should_defer = true,
    };
    const named = SessionShape{ .interactive = false, .named_tools = "mcp__bench__slow" };
    try testing.expect(isDeferredToolFor(dynamic, named));
}

test "bench-r18: the --tools name list parser is shared and boundary-correct" {
    try testing.expect(toolNameListNamesTool("Bash, Read , Write", "Read"));
    try testing.expect(toolNameListNamesTool("Bash\tRead\nWrite", "Write"));
    try testing.expect(!toolNameListNamesTool("Bash,Read", "ReadMcpResourceTool"));
    try testing.expect(!toolNameListNamesTool("", "Read"));
    try testing.expect(!toolNameListNamesTool(",,, ,", "Read"));
    // A scoped entry still names its bare tool: argument matching belongs to
    // the permission engine, not to schema visibility.
    try testing.expect(toolNameListNamesTool("Bash(git commit:*)", "bash"));
}

test "bench-r15: the disclosure log is idempotent, bounded and copies its names" {
    var set: DisclosedToolSet = .{};
    try testing.expect(!set.has("Grep"));
    var name_buf = [_]u8{ 'G', 'r', 'e', 'p' };
    set.record(name_buf[0..]);
    // Scribbling over the caller's buffer must not change what was recorded.
    name_buf = [_]u8{ 'X', 'X', 'X', 'X' };
    try testing.expect(set.has("Grep"));
    try testing.expectEqual(@as(usize, 1), set.count);

    set.record("Grep");
    try testing.expectEqual(@as(usize, 1), set.count);

    // Over-long and empty names are ignored rather than truncated into a
    // name that is not the tool's.
    set.record("");
    set.record(@import("../core/comptime_str.zig").repeat("x", DisclosedToolSet.max_name_len + 1));
    try testing.expectEqual(@as(usize, 1), set.count);

    // Bounded: past the ceiling nothing more is recorded, and nothing is
    // corrupted.
    var i: usize = 0;
    var buf: [32]u8 = undefined;
    while (i < DisclosedToolSet.max_names + 10) : (i += 1) {
        set.record(std.fmt.bufPrint(&buf, "Tool{d}", .{i}) catch unreachable);
    }
    try testing.expectEqual(DisclosedToolSet.max_names, set.count);
    try testing.expect(set.has("Grep"));
}

test "builtin schemas include expanded tool set" {
    try testing.expect(builtin_schemas.len >= 40);
}

test "tools-23: the Agent schema does not tell the model a fork is always background" {
    // tools-23 r2. The schema is the only description of `subagent_type` the
    // model ever sees, so a sentence it contradicts is worse than a missing
    // one: "background" steered the model away from `run_in_background: true`
    // for a detached fork, and towards waiting for a task notification where
    // a foreground fork now answers with a `tool_result` on the same
    // `tool_use`. `agent_runtime.spawnForkAgent` branches on the flag like
    // every other spawn; this pins the prose to that behaviour.
    var agent_schema: ?types.ToolSchema = null;
    for (builtin_schemas) |schema| {
        if (std.mem.eql(u8, schema.name, "Agent")) agent_schema = schema;
    }
    const schema = agent_schema orelse return error.AgentSchemaMissing;

    // The claim, in the one sentence that describes a fork.
    const fork_idx = std.mem.indexOf(u8, schema.json_schema, "forks yourself:") orelse
        return error.ForkSentenceMissing;
    const sentence_end = std.mem.indexOfScalarPos(u8, schema.json_schema, fork_idx, '.') orelse schema.json_schema.len;
    const fork_sentence = schema.json_schema[fork_idx..sentence_end];

    // The sentence names the FIELD, `run_in_background`, which of course
    // contains the word -- so that mention is scrubbed before the word itself
    // is looked for. What may not come back is a fork described as background
    // in its own right.
    const scrubbed = try std.mem.replaceOwned(u8, testing.allocator, fork_sentence, "run_in_background", "that flag");
    defer testing.allocator.free(scrubbed);
    try testing.expect(!std.mem.eql(u8, scrubbed, fork_sentence)); // the field is named at all
    if (std.ascii.findIgnoreCase(scrubbed, "background") != null) {
        std.debug.print("Agent schema still calls a fork background: {s}\n", .{fork_sentence});
        return error.ForkDescribedAsBackground;
    }

    // And the two gates a fork call can come back refused by are named, so a
    // refusal is not the first the model hears of either rule.
    try testing.expect(std.mem.indexOf(u8, schema.json_schema, "cannot spawn a further fork") != null);
    try testing.expect(std.ascii.findIgnoreCase(schema.json_schema, "fork mode is turned off") != null);
}

test "no file-mutating tool's prose offers Bash as a route around the edit path" {
    // bench-r20 fix-up. A permission rule and a PreToolUse hook are matched
    // per TOOL NAME against that tool's serialized args (see
    // `core/permission_rules.zig`), so a `deny`/`ask` rule written as
    // `Edit(...)` or `Write(...)` -- and any hook bound to Edit or Write --
    // does not screen a `sed -i` issued as Bash. The read-before-edit floor
    // (`tools/file.zig`'s `error.WriteRequiresPriorRead`) is likewise never
    // reached. So the request must not tell the model that rewriting files
    // through the shell is the sanctioned shortcut whenever it judges a change
    // "mechanical": that judgement is the model's, and the gates the user
    // configured are not.
    //
    // This guards the prose, which is the only thing that changed -- no code
    // check was ever loosened, and Bash may of course still rewrite files.
    // Naming Bash is therefore fine on its own: Write's description says not to
    // spend a `mkdir -p` call, which steers work AWAY from the shell. What may
    // not appear is an offer of a shell rewrite IN PLACE OF the edit path.
    const sanctions = [_][]const u8{ "scripted rewrite", "rewrite through", "through Bash" };
    const mutating = [_][]const u8{ "Edit", "MultiEdit", "Write", "NotebookEdit" };
    for (builtin_schemas) |schema| {
        var is_mutating = false;
        for (mutating) |name| {
            if (std.mem.eql(u8, schema.name, name)) is_mutating = true;
        }
        if (!is_mutating) continue;
        for ([_][]const u8{ schema.description, schema.usage_hint }) |prose| {
            for (sanctions) |phrase| {
                if (std.ascii.findIgnoreCase(prose, phrase) == null) continue;
                std.debug.print(
                    "{s} prose offers a shell rewrite ({s}): {s}\n",
                    .{ schema.name, phrase, prose },
                );
                return error.EditProseSanctionsBashRewrite;
            }
        }
    }
    // And the shared registry entries Edit's description and hint are built
    // from, which ship in every request through `prompt_engine`'s prose
    // registry rather than the native `tools` array.
    for ([_][]const u8{ desc.FILE_EDIT, desc.FILE_EDIT_USAGE }) |prose| {
        for (sanctions) |phrase| {
            if (std.ascii.findIgnoreCase(prose, phrase) != null) {
                std.debug.print("FILE_EDIT prose offers a shell rewrite ({s})\n", .{phrase});
                return error.EditProseSanctionsBashRewrite;
            }
        }
    }
}

test "Bash schema exposes dangerouslyDisableSandbox and ms-based timeout" {
    // tools-13: the bash tool must surface dangerouslyDisableSandbox as a
    // model-facing parameter. tools-02: "shell" is no longer independently
    // advertised (it collapsed into this one "Bash" entry; dispatch still
    // accepts "shell" as an alias -- see tool_dispatch.zig). tools-18: the
    // advertised `timeout` field is milliseconds, matching the SHELL
    // description (default 120000, at most 600000), not the old
    // seconds-based `timeout_seconds`.
    var saw_bash = false;
    for (builtin_schemas) |schema| {
        if (std.mem.eql(u8, schema.name, "Bash")) {
            saw_bash = true;
            try testing.expect(std.mem.indexOf(u8, schema.json_schema, "dangerouslyDisableSandbox") != null);
            try testing.expect(std.mem.indexOf(u8, schema.json_schema, "\"timeout\"") != null);
            try testing.expect(std.mem.indexOf(u8, schema.description, "milliseconds") != null);
        }
        try testing.expect(!std.mem.eql(u8, schema.name, "shell"));
    }
    try testing.expect(saw_bash);
}

test "search_hint is populated on high-value tools" {
    // tools-06: WebFetch (and other curated tools) carry a tight
    // search_hint phrase so ToolSearch scoring can weight it above the
    // long description.
    var saw_webfetch = false;
    for (builtin_schemas) |schema| {
        if (std.mem.eql(u8, schema.name, "WebFetch")) {
            saw_webfetch = true;
            try testing.expect(schema.search_hint.len > 0);
            try testing.expectEqualStrings(
                "fetch and extract content from a URL",
                schema.search_hint,
            );
        }
    }
    try testing.expect(saw_webfetch);
}

test "collectSchemas round-trips search_hint without leak" {
    // tools-06: the new search_hint field must be dup'd in collectSchemas
    // and freed in freeSchemas with the same len>0 symmetry as usage_hint.
    // Running under the leak-checking test allocator proves no leak / no
    // double-free.
    const schemas = try collectSchemas(testing.allocator, null, null);
    defer freeSchemas(testing.allocator, schemas);

    var saw_nonempty_search_hint = false;
    for (schemas) |schema| {
        if (schema.search_hint.len > 0) saw_nonempty_search_hint = true;
    }
    // WebFetch is always-loaded (not deferred) and has a search_hint, so at
    // least one collected schema must carry a non-empty one.
    try testing.expect(saw_nonempty_search_hint);
}

test "bench-r3 tool-set-visibility: the four Task tools are the default task-tracking arm" {
    // Documented (tools-reference, task tool availability): "wherever the
    // tools are available, you get the four Task tools, or TodoWrite instead
    // when you set CLAUDE_CODE_ENABLE_TASKS=0", and TodoWrite's own row:
    // "disabled by default in favor of TaskCreate, TaskGet, TaskList, and
    // TaskUpdate". The two arms are mutually exclusive in BOTH directions,
    // which is what makes either assertion meaningful.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    try testing.expect(taskToolsEnabled());
    for (TASK_TRACKING_TOOL_NAMES) |name| {
        try testing.expect(isAlwaysLoadedToolName(name));
    }
    try testing.expect(!isAlwaysLoadedToolName(LEGACY_TASK_TRACKING_TOOL_NAME));

    // The legacy arm: only an explicitly falsy value flips it.
    try env_mod.setOverride(ENABLE_TASKS_ENV, "0");
    try testing.expect(!taskToolsEnabled());
    for (TASK_TRACKING_TOOL_NAMES) |name| {
        try testing.expect(!isAlwaysLoadedToolName(name));
    }
    try testing.expect(isAlwaysLoadedToolName(LEGACY_TASK_TRACKING_TOOL_NAME));

    // An explicitly truthy value, and an unrecognised one, both keep the
    // documented default rather than falling through to the legacy arm.
    try env_mod.setOverride(ENABLE_TASKS_ENV, "1");
    try testing.expect(taskToolsEnabled());
    try env_mod.setOverride(ENABLE_TASKS_ENV, "maybe");
    try testing.expect(taskToolsEnabled());
}

test "bench-r3 tool-set-visibility: collectSchemas advertises the arm the env var selects" {
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    {
        const schemas = try collectSchemas(testing.allocator, null, null);
        defer freeSchemas(testing.allocator, schemas);
        var task_tools: usize = 0;
        var saw_todo_write = false;
        for (schemas) |schema| {
            if (isTaskTrackingToolName(schema.name)) task_tools += 1;
            if (std.mem.eql(u8, schema.name, LEGACY_TASK_TRACKING_TOOL_NAME)) saw_todo_write = true;
        }
        try testing.expectEqual(TASK_TRACKING_TOOL_NAMES.len, task_tools);
        try testing.expect(!saw_todo_write);
    }

    try env_mod.setOverride(ENABLE_TASKS_ENV, "0");
    {
        const schemas = try collectSchemas(testing.allocator, null, null);
        defer freeSchemas(testing.allocator, schemas);
        var task_tools: usize = 0;
        var saw_todo_write = false;
        for (schemas) |schema| {
            if (isTaskTrackingToolName(schema.name)) task_tools += 1;
            if (std.mem.eql(u8, schema.name, LEGACY_TASK_TRACKING_TOOL_NAME)) saw_todo_write = true;
        }
        try testing.expectEqual(@as(usize, 0), task_tools);
        try testing.expect(saw_todo_write);
    }
}

test "bench-r10: the system:init tool projection is the advertised set, name for name" {
    // Live round 9: the `system/init` stream-json line advertised 16 tool
    // names while the request carried 20 -- it added TaskCreate, TaskGet,
    // TaskUpdate and TaskList. The init line was built from the
    // ALWAYS_LOADED_TOOL_NAMES constant and the request from
    // `isDeferredTool`, and a constant cannot express a runtime arm. A
    // consumer reading the init line could not know which tools the model was
    // offered.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    // Both arms, because the arm is exactly what the constant could not say.
    for ([_]?[]const u8{ null, "0" }) |enable_tasks| {
        env_mod.clearOverrides();
        if (enable_tasks) |v| try env_mod.setOverride(ENABLE_TASKS_ENV, v);

        const schemas = try collectSchemas(testing.allocator, null, null);
        defer freeSchemas(testing.allocator, schemas);
        const names = try advertisedBuiltinToolNames(testing.allocator, null);
        defer testing.allocator.free(names);

        // `collectSchemas` with no MCP client and no browser bridge advertises
        // exactly the builtins, so the two sets must be identical -- same
        // length, same order, same names.
        try testing.expectEqual(schemas.len, names.len);
        for (schemas, names) |schema, name| {
            try testing.expectEqualStrings(schema.name, name);
        }

        // Not vacuous: the arm really is in there, and it is the arm the env
        // var selected.
        var task_tools: usize = 0;
        var saw_todo_write = false;
        for (names) |name| {
            if (isTaskTrackingToolName(name)) task_tools += 1;
            if (std.mem.eql(u8, name, LEGACY_TASK_TRACKING_TOOL_NAME)) saw_todo_write = true;
        }
        if (enable_tasks == null) {
            try testing.expectEqual(TASK_TRACKING_TOOL_NAMES.len, task_tools);
            try testing.expect(!saw_todo_write);
        } else {
            try testing.expectEqual(@as(usize, 0), task_tools);
            try testing.expect(saw_todo_write);
        }
    }
}

test "bench-r3 tool-set-visibility: the arm that is not loaded stays reachable via ToolSearch" {
    // Whichever arm is deferred must still be NAMED in the deferred-tool
    // advisory, or a model trained on the other spelling has no way to find
    // it -- and the advisory must never name a tool whose schema the same
    // request already carries.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    const schemas = try collectSchemas(testing.allocator, null, null);
    defer freeSchemas(testing.allocator, schemas);

    const names = try renderDeferredToolNamesListFor(testing.allocator, true, false, schemas);
    defer testing.allocator.free(names);

    try testing.expect(std.mem.indexOf(u8, names, LEGACY_TASK_TRACKING_TOOL_NAME) != null);
    for (TASK_TRACKING_TOOL_NAMES) |name| {
        try testing.expect(std.mem.indexOf(u8, names, name) == null);
    }
}

test "bench-r17: a model the docs exclude gets neither task-tracking arm" {
    // "The task-tracking tools, TaskCreate, TaskGet, TaskUpdate, TaskList, and
    // TodoWrite, are available by default only on Opus 4.7, Sonnet 4.6, Haiku
    // 4.5, and earlier models. ... On every other model, Claude Code leaves
    // the tools out unless you opt in."
    //
    // The gate used to have no model dimension at all: `taskToolsEnabled`
    // reads `CLAUDE_CODE_ENABLE_TASKS`, which can only pick WHICH arm a
    // session gets. So BOTH arms are checked here -- the defect would hide in
    // the other one.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    const withdrawn = SessionShape{ .task_tools = false };
    for ([_]?[]const u8{ null, "0" }) |enable_tasks| {
        env_mod.clearOverrides();
        if (enable_tasks) |v| try env_mod.setOverride(ENABLE_TASKS_ENV, v);

        for (TASK_TRACKING_TOOL_NAMES) |name| {
            try testing.expect(!isAlwaysLoadedToolNameFor(name, withdrawn));
        }
        try testing.expect(!isAlwaysLoadedToolNameFor(LEGACY_TASK_TRACKING_TOOL_NAME, withdrawn));

        // Not advertised...
        const names = try advertisedBuiltinToolNamesFor(testing.allocator, null, withdrawn);
        defer testing.allocator.free(names);
        for (names) |name| {
            try testing.expect(!isAnyTaskTrackingToolName(name));
        }

        // ...and not steered at through the advisory either: "Claude Code
        // leaves the tools out" is a withdrawal, not a deferral, so unlike the
        // arm test above there is no `ToolSearch` route to point at.
        const deferred = try renderDeferredToolNamesListForShape(testing.allocator, true, false, &.{}, withdrawn);
        defer testing.allocator.free(deferred);
        for (TASK_TRACKING_TOOL_NAMES) |name| {
            try testing.expect(std.mem.indexOf(u8, deferred, name) == null);
        }
        try testing.expect(std.mem.indexOf(u8, deferred, LEGACY_TASK_TRACKING_TOOL_NAME) == null);
        // Live, not vacuous: the advisory is not empty, it just has none of
        // the five in it.
        try testing.expect(deferred.len > 0);
    }

    // And the default shape is untouched: one arm of the five is still
    // advertised, which is what makes the assertions above mean something.
    env_mod.clearOverrides();
    const default_names = try advertisedBuiltinToolNames(testing.allocator, null);
    defer testing.allocator.free(default_names);
    var saw: usize = 0;
    for (default_names) |name| {
        if (isAnyTaskTrackingToolName(name)) saw += 1;
    }
    try testing.expectEqual(TASK_TRACKING_TOOL_NAMES.len, saw);
}

test "WebFetch output_schema is non-empty and parses as valid JSON" {
    // tools-12: tools with a stable structured result advertise an
    // output_schema. WebFetch declares {bytes, code, result, url}. Verify it is
    // present and well-formed JSON.
    var saw_webfetch = false;
    for (builtin_schemas) |schema| {
        if (std.mem.eql(u8, schema.name, "WebFetch")) {
            saw_webfetch = true;
            try testing.expect(schema.output_schema.len > 0);
            var parsed = try rt.json_safe.parseFromSlice(
                std.json.Value,
                testing.allocator,
                schema.output_schema,
                .{},
            );
            defer parsed.deinit();
            // The top-level shape is an object with a "properties" map carrying
            // the documented fields.
            try testing.expect(parsed.value == .object);
            const props = parsed.value.object.get("properties").?;
            try testing.expect(props == .object);
            try testing.expect(props.object.get("result") != null);
            try testing.expect(props.object.get("url") != null);
        }
    }
    try testing.expect(saw_webfetch);
}

test "collectSchemas round-trips output_schema without leak" {
    // tools-12: the new output_schema field must be dup'd in collectSchemas and
    // freed in freeSchemas with the same len>0 symmetry as usage_hint /
    // search_hint. Running under the leak-checking test allocator proves no
    // leak / no double-free.
    const schemas = try collectSchemas(testing.allocator, null, null);
    defer freeSchemas(testing.allocator, schemas);

    var saw_nonempty_output_schema = false;
    for (schemas) |schema| {
        if (schema.output_schema.len > 0) saw_nonempty_output_schema = true;
    }
    // WebFetch is always-loaded (not deferred) and carries an output_schema, so
    // at least one collected schema must have a non-empty one.
    try testing.expect(saw_nonempty_output_schema);
}

test "bench-r1 headless-contract: --json-schema advertises StructuredOutput eagerly, with the caller's schema" {
    // "Use `--output-format json` with `--json-schema` ... the structured
    // output [goes] in the structured_output field", and the tool's own
    // description says to call it exactly once. A run that REQUIRES
    // a tool cannot leave it in the deferred set for the model to go looking
    // for: zcode advertised 19 tools and none of them was StructuredOutput,
    // so every round failed the structured-output check and the run burned
    // its whole retry budget on byte-identical requests.
    const alloc = testing.allocator;
    const base = [_]types.ToolSchema{
        .{ .name = "Read", .description = "d", .json_schema = "{}" },
        .{ .name = "Bash", .description = "d", .json_schema = "{}" },
    };
    try testing.expect(!hasStructuredOutput(&base));

    const caller_schema = "{\"type\":\"object\",\"required\":[\"functions\"]}";
    const widened = try withEagerStructuredOutput(alloc, &base, caller_schema);
    defer freeSchemas(alloc, widened);

    try testing.expect(hasStructuredOutput(widened));
    try testing.expectEqual(@as(usize, base.len + 1), widened.len);
    // The pre-existing tools survive untouched, in order.
    try testing.expectEqualStrings("Read", widened[0].name);
    try testing.expectEqualStrings("Bash", widened[1].name);

    const so = widened[widened.len - 1];
    try testing.expectEqualStrings(structured_output_tool_name, so.name);
    // The tool's INPUT schema is the caller's schema, so the advertised
    // contract is the one the validator actually enforces.
    try testing.expectEqualStrings(caller_schema, so.json_schema);
    // Eager, not deferred -- that is the whole point.
    //
    // `isDeferredTool` is NOT asserted here, and still reports true for this
    // copy: for a builtin it is keyed on the NAME
    // (`!isAlwaysLoadedToolName`), not on the `should_defer` flag. Nothing on
    // this path consults it -- `collectSchemas` applies that filter while
    // building its list and the eager copy is appended afterwards, by
    // `agent_runtime`'s per-round schema assembly -- so widening
    // `isAlwaysLoadedToolName` would advertise StructuredOutput in every
    // session instead of only the ones that asked for a schema.
    try testing.expect(!so.should_defer);

    // No caller schema: fall back to the builtin's permissive object shape
    // rather than advertising an empty contract.
    const permissive = try withEagerStructuredOutput(alloc, &base, "  ");
    defer freeSchemas(alloc, permissive);
    try testing.expectEqualStrings("{\"type\":\"object\"}", permissive[permissive.len - 1].json_schema);
}

test "StructuredOutput is present in the non-interactive tool set and absent in interactive" {
    // tools-09: the StructuredOutput tool is advertised only in a
    // non-interactive (one-shot) session. The deferred-names advisory must
    // list it when non_interactive=true and omit it when false.
    const non_interactive_list = try renderDeferredToolNamesListFor(testing.allocator, true, false, &.{});
    defer testing.allocator.free(non_interactive_list);
    try testing.expect(std.mem.indexOf(u8, non_interactive_list, "StructuredOutput") != null);

    const interactive_list = try renderDeferredToolNamesListFor(testing.allocator, false, false, &.{});
    defer testing.allocator.free(interactive_list);
    try testing.expect(std.mem.indexOf(u8, interactive_list, "StructuredOutput") == null);

    // The legacy zero-arg helper defaults to the interactive (safe) gating.
    const default_list = try renderDeferredToolNamesList(testing.allocator);
    defer testing.allocator.free(default_list);
    try testing.expect(std.mem.indexOf(u8, default_list, "StructuredOutput") == null);
}

test "cli-flags-missed-113/117: renderDeferredToolNamesListFor hides SendUserMessage when hide_brief_gated_tools is set" {
    const shown = try renderDeferredToolNamesListFor(testing.allocator, false, false, &.{});
    defer testing.allocator.free(shown);
    try testing.expect(std.mem.indexOf(u8, shown, "SendUserMessage") != null);

    const hidden = try renderDeferredToolNamesListFor(testing.allocator, false, true, &.{});
    defer testing.allocator.free(hidden);
    try testing.expect(std.mem.indexOf(u8, hidden, "SendUserMessage") == null);
    // Nothing else was dropped -- just the one gated name.
    try testing.expect(std.mem.indexOf(u8, hidden, "AttachContext") != null);

    // Pure gating helper contract.
    const so = blk: {
        for (builtin_schemas) |s| {
            if (std.mem.eql(u8, s.name, "StructuredOutput")) break :blk s;
        }
        unreachable;
    };
    try testing.expect(shouldAdvertiseDeferredTool(so, true));
    try testing.expect(!shouldAdvertiseDeferredTool(so, false));
    // A normal deferred tool is advertised in both modes.
    const cfg_tool = blk: {
        for (builtin_schemas) |s| {
            if (std.mem.eql(u8, s.name, "Config")) break :blk s;
        }
        unreachable;
    };
    try testing.expect(shouldAdvertiseDeferredTool(cfg_tool, true));
    try testing.expect(shouldAdvertiseDeferredTool(cfg_tool, false));
}

test "maxResultSizeForTool resolves per-tool overrides and global fallback" {
    // tools-10: Read is never artifacted (maxInt); Grep caps tighter (20k);
    // a tool without an override falls back to the supplied global default.
    const global_default: usize = 50_000;

    // Read exemption -- both the canonical "Read" and the lowercase "read"
    // alias and the legacy "file_read" name resolve to maxInt.
    try testing.expectEqual(std.math.maxInt(usize), maxResultSizeForTool("Read", global_default));
    try testing.expectEqual(std.math.maxInt(usize), maxResultSizeForTool("read", global_default));
    try testing.expectEqual(std.math.maxInt(usize), maxResultSizeForTool("file_read", global_default));

    // Grep tighter cap -- canonical and lowercase alias both resolve to 20k.
    try testing.expectEqual(@as(usize, 20_000), maxResultSizeForTool("Grep", global_default));
    try testing.expectEqual(@as(usize, 20_000), maxResultSizeForTool("grep", global_default));

    // WebFetch has no override -> falls back to the global default.
    try testing.expectEqual(global_default, maxResultSizeForTool("WebFetch", global_default));
    // An unknown tool name also falls back to the global default.
    try testing.expectEqual(global_default, maxResultSizeForTool("DefinitelyNotATool", global_default));
}

test "per-tool threshold drives the artifact decision: Read exempt, generic artifacted" {
    // tools-10: historyOutputForToolResult artifacts a result only when
    // `threshold != 0 and output.len > threshold`. This test exercises that
    // exact guard against the per-tool thresholds maxResultSizeForTool
    // resolves, proving Read is never artifacted while a generic tool over the
    // global default is.
    const global_default: usize = 10_000;
    const big_len: usize = 50_000; // larger than the global default

    // Read: resolved threshold is maxInt, so big_len <= threshold -> NO artifact.
    const read_threshold = maxResultSizeForTool("Read", global_default);
    const read_artifacts = read_threshold != 0 and big_len > read_threshold;
    try testing.expect(!read_artifacts);

    // Generic tool (no override): resolved threshold is the global default, and
    // big_len exceeds it -> artifact.
    const generic_threshold = maxResultSizeForTool("WebFetch", global_default);
    const generic_artifacts = generic_threshold != 0 and big_len > generic_threshold;
    try testing.expect(generic_artifacts);

    // Grep: 20k override, so a 50k result is over the tighter cap -> artifact,
    // even though it would be under a larger global default.
    const grep_threshold = maxResultSizeForTool("Grep", 100_000);
    const grep_artifacts = grep_threshold != 0 and big_len > grep_threshold;
    try testing.expect(grep_artifacts);
}

fn findSchema(name: []const u8) ?types.ToolSchema {
    for (builtin_schemas) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

test "tools-01: the subagent spawner is advertised as Agent, not AgentRun" {
    try testing.expect(findSchema("Agent") != null);
    try testing.expect(findSchema("AgentRun") == null);
    const agent = findSchema("Agent").?;
    // The description names the specialists and the default type (the
    // wording itself was replaced on 2026-12-24; see PROVENANCE.md).
    for ([_][]const u8{ "explore", "plan", "verify", "reviewer", "general-purpose", "subagent_type" }) |word| {
        try testing.expect(std.mem.indexOf(u8, agent.description, word) != null);
    }
    try testing.expect(std.mem.indexOf(u8, agent.json_schema, "subagent_type") != null);
}

test "tools-02: shell/file_read/file_write/file_edit/enter_plan_mode/exit_plan_mode are no longer double-advertised" {
    const removed = [_][]const u8{ "shell", "file_read", "file_write", "file_edit", "enter_plan_mode", "exit_plan_mode" };
    for (removed) |name| {
        try testing.expect(findSchema(name) == null);
    }
    // Their PascalCase counterparts remain.
    try testing.expect(findSchema("Bash") != null);
    try testing.expect(findSchema("Read") != null);
    try testing.expect(findSchema("Write") != null);
    try testing.expect(findSchema("Edit") != null);
    try testing.expect(findSchema("EnterPlanMode") != null);
    try testing.expect(findSchema("ExitPlanMode") != null);
}

test "tools-04: AttachContext replaces Brief; SendUserMessage is a real distinct tool" {
    try testing.expect(findSchema("Brief") == null);
    const attach = findSchema("AttachContext").?;
    try testing.expect(std.mem.indexOf(u8, attach.description, "Attach a context file") != null);
    const send = findSchema("SendUserMessage").?;
    try testing.expect(std.mem.indexOf(u8, send.json_schema, "message") != null);
    try testing.expect(std.mem.indexOf(u8, send.description, "user") != null);
}

test "tools-missed-68: ListMcpResourcesTool / ReadMcpResourceTool are advertised under reference-exact names" {
    try testing.expect(findSchema("mcp_resources_list") == null);
    try testing.expect(findSchema("mcp_resource_read") == null);
    try testing.expect(findSchema("ListMcpResourcesTool") != null);
    try testing.expect(findSchema("ReadMcpResourceTool") != null);
}

test "tools-13: ReadMcpResourceDirTool is a distinct schema from ListMcpResourcesTool" {
    const dir_tool = findSchema("ReadMcpResourceDirTool").?;
    try testing.expect(std.mem.indexOf(u8, dir_tool.json_schema, "uri") != null);
    try testing.expect(std.mem.indexOf(u8, dir_tool.description, "direct children") != null);
}

test "tools-08/09/10/11/12/14/17: new deferred/always-loaded tools exist" {
    const names = [_][]const u8{ "Monitor", "ScheduleWakeup", "ListAgents", "ReportFindings", "PushNotification", "SendUserFile", "EndConversation", "REPL" };
    for (names) |n| {
        try testing.expect(findSchema(n) != null);
    }
}

test "tools-25: Agent and Skill are always-loaded, matching the reference's observed split" {
    try testing.expect(isAlwaysLoadedToolName("Agent"));
    try testing.expect(isAlwaysLoadedToolName("Skill"));
    try testing.expect(isAlwaysLoadedToolName("ListAgents"));
    try testing.expect(isAlwaysLoadedToolName("ReportFindings"));
    try testing.expect(isAlwaysLoadedToolName("ScheduleWakeup"));
}

test "tools-21/bundled-skills-01: Skill's advertised contract is {skill, args}" {
    const skill = findSchema("Skill").?;
    try testing.expect(std.mem.indexOf(u8, skill.json_schema, "\"required\":[\"skill\"]") != null);
    try testing.expect(std.mem.indexOf(u8, skill.json_schema, "\"skill\"") != null);
}

test "tools-19: Read/Write/Edit require file_path, not path" {
    try testing.expect(std.mem.indexOf(u8, findSchema("Read").?.json_schema, "\"required\":[\"file_path\"]") != null);
    try testing.expect(std.mem.indexOf(u8, findSchema("Read").?.json_schema, "\"pages\"") != null);
    try testing.expect(std.mem.indexOf(u8, findSchema("Write").?.json_schema, "\"required\":[\"file_path\",\"content\"]") != null);
    try testing.expect(std.mem.indexOf(u8, findSchema("Edit").?.json_schema, "\"required\":[\"file_path\",\"old_string\"]") != null);
}

test "tools-missed-70: NotebookEdit requires notebook_path, not path" {
    try testing.expect(std.mem.indexOf(u8, findSchema("NotebookEdit").?.json_schema, "\"required\":[\"notebook_path\"]") != null);
}

test "tools-20: Grep schema documents files_with_matches as the default and exposes head_limit/offset/-A/-B" {
    const grep_schema = findSchema("Grep").?;
    try testing.expect(std.mem.indexOf(u8, grep_schema.description, "files_with_matches") != null or std.mem.indexOf(u8, grep_schema.json_schema, "Defaults to files_with_matches") != null);
    try testing.expect(std.mem.indexOf(u8, grep_schema.json_schema, "head_limit") != null);
    try testing.expect(std.mem.indexOf(u8, grep_schema.json_schema, "\"-A\"") != null);
    try testing.expect(std.mem.indexOf(u8, grep_schema.json_schema, "\"-B\"") != null);
}

test "tools-22: AskUserQuestion schema exposes kind text/number" {
    const q = findSchema("AskUserQuestion").?;
    try testing.expect(std.mem.indexOf(u8, q.json_schema, "\"kind\"") != null);
    try testing.expect(std.mem.indexOf(u8, q.json_schema, "\"number\"") != null);
}

test "tools-24: TeamCreate/TaskCreate/TaskGet/TaskUpdate use reference field names" {
    try testing.expect(std.mem.indexOf(u8, findSchema("TeamCreate").?.json_schema, "team_name") != null);
    try testing.expect(std.mem.indexOf(u8, findSchema("TeamCreate").?.json_schema, "agent_type") != null);
    try testing.expect(std.mem.indexOf(u8, findSchema("TaskCreate").?.json_schema, "\"required\":[\"subject\"]") != null);
    try testing.expect(std.mem.indexOf(u8, findSchema("TaskGet").?.json_schema, "taskId") != null);
    try testing.expect(std.mem.indexOf(u8, findSchema("TaskUpdate").?.json_schema, "addBlocks") != null);
}

test "tools-missed-71: EnterWorktree takes name; ExitWorktree takes action keep|remove" {
    const enter_schema = findSchema("EnterWorktree").?.json_schema;
    try testing.expect(std.mem.indexOf(u8, enter_schema, "\"name\"") != null);
    // bench-r19: ...and requires none of it. The documented call is `{}`, so
    // advertising `name` as required made the handler refuse the shape the
    // model is documented to send.
    try testing.expect(std.mem.indexOf(u8, enter_schema, "\"required\":[]") != null);
    const exit_schema = findSchema("ExitWorktree").?.json_schema;
    try testing.expect(std.mem.indexOf(u8, exit_schema, "\"keep\"") != null);
    try testing.expect(std.mem.indexOf(u8, exit_schema, "\"remove\"") != null);
}

test "mcp: the resource tools are deferred until a server declares resources" {
    // With no MCP client at all, ListMcpResourcesTool / ReadMcpResourceTool
    // stay out of the advertised set -- they are deferred, and nothing can
    // list or read resources that no server offers.
    const schemas = try collectSchemas(testing.allocator, null, null);
    defer freeSchemas(testing.allocator, schemas);
    for (schemas) |s| {
        try testing.expect(!isMcpResourceToolName(s.name));
    }
    // They still EXIST as builtins, so promoting them is a matter of the
    // deferral gate and not of adding a schema.
    try testing.expect(findSchema("ListMcpResourcesTool") != null);
    try testing.expect(findSchema("ReadMcpResourceTool") != null);
    try testing.expect(isMcpResourceToolName("ListMcpResourcesTool"));
    try testing.expect(isMcpResourceToolName("ReadMcpResourceTool"));
    try testing.expect(!isMcpResourceToolName("Read"));

    // Still deferred means still NAMED in the advisory, so the model can
    // ToolSearch them if it ever needs to.
    const deferred = try renderDeferredToolNamesListFor(testing.allocator, false, false, schemas);
    defer testing.allocator.free(deferred);
    try testing.expect(std.mem.indexOf(u8, deferred, "ListMcpResourcesTool") != null);
    try testing.expect(std.mem.indexOf(u8, deferred, "ReadMcpResourceTool") != null);
}

/// bench-r8 advertised-tool-schema-weight: the floor. A session that does not
/// advertise these cannot do the work the whole suite assumes -- and three of
/// them are pinned by scenario assertions that read request 0's tool names
/// (`write-creates-file`, `skill-tool-loads-body`,
/// `task-tracking-tools-advertised-by-default`).
///
/// bench-r14: `Glob` and `Grep` are NOT on the floor. They are out of the
/// documented default tool set on macOS, Linux and WSL, so what they are is
/// conditional, and `SearchToolSet` is where the condition lives; the
/// scenario that used to hold them here (`denying-bash-restores-the-search-`
/// `tools`) is the Bash-removed arm of that condition, not a floor.
///
/// `AskUserQuestion` is on the floor for a different reason: prompt text
/// zcode sends on every turn names it as the way to clarify, and plan mode
/// cannot promote a deferred tool back (`collectSchemas` drops them before
/// `filterReadOnlySchemas` runs), so deferring it left the turn that asks for
/// a question with nothing to ask it with. bench-r16: the floor is the
/// INTERACTIVE floor -- `isAlwaysLoadedToolName` answers for the default
/// shape -- and a `-p` run defers it, with the prompt text that names it
/// gone from the same request.
const BENCH_R8_FLOOR = [_][]const u8{
    "Bash",       "Read",       "Write",        "Edit",
    "Skill",      "Agent",      "ToolSearch",   "TaskCreate",
    "TaskUpdate", "TaskGet",    "TaskList",     "WebFetch",
    "WebSearch",  "ListAgents", "ExitPlanMode", "AskUserQuestion",
};

/// The names round 8 moved OUT of the advertised set. Each one is still a
/// builtin, so ToolSearch can hand its schema over on demand and dispatch
/// accepts it either way -- the cost of a demotion is at most one hop, never
/// a capability.
const BENCH_R8_DEMOTED = [_][]const u8{
    "EnterPlanMode", "MultiEdit", "git_apply", "git_status",
    "GitDiff",       "GitLog",    "GitCommit",
};

test "bench-r8: the occasional tools are deferred but still reachable" {
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    const list = try renderDeferredToolNamesListFor(testing.allocator, false, false, &.{});
    defer testing.allocator.free(list);
    for (BENCH_R8_DEMOTED) |name| {
        // Not advertised...
        try testing.expect(!isAlwaysLoadedToolName(name));
        const schema = findSchema(name) orelse return error.TestUnexpectedResult;
        try testing.expect(isDeferredTool(schema));
        // ...but it still exists as a builtin and the advisory names it, so
        // ToolSearch can load it. A demotion that removed the schema (or hid
        // the name) would be a capability loss, not a budget saving.
        try testing.expect(std.mem.indexOf(u8, list, name) != null);
    }
}

test "bench-r8: the advertised floor stays advertised" {
    // The four Task tools are the default arm, which `taskToolsEnabled`
    // reads from the env override map -- clear it so this test sees the
    // default no matter which test ran before it.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    for (BENCH_R8_FLOOR) |name| {
        try testing.expect(isAlwaysLoadedToolName(name));
        const schema = findSchema(name) orelse return error.TestUnexpectedResult;
        try testing.expect(!isDeferredTool(schema));
    }
}

test "bench-r14: the search tools are out of the default set and come back by arm" {
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    // The documented default on macOS, Linux and WSL: neither tool is
    // advertised, and the shape that says so is the one with no arms on.
    const withdrawn = SessionShape{};
    try testing.expectEqual(!search_tools_out_of_default_set, isAlwaysLoadedToolNameFor("Glob", withdrawn));
    try testing.expectEqual(!search_tools_out_of_default_set, isAlwaysLoadedToolNameFor("Grep", withdrawn));

    // Not an interactivity gate: a REPL withdraws them exactly as a `-p` run
    // does, which is the arm `canFireInSession`'s early `interactive` return
    // would otherwise have swallowed.
    try testing.expectEqual(
        isAlwaysLoadedToolNameFor("Glob", withdrawn),
        isAlwaysLoadedToolNameFor("Glob", .{ .interactive = false }),
    );

    // Each restore arm, as the shape the resolver hands over.
    try testing.expect(isAlwaysLoadedToolNameFor("Glob", .{ .search_tools = .both }));
    try testing.expect(isAlwaysLoadedToolNameFor("Grep", .{ .search_tools = .both }));
    // `--tools Glob` restores exactly Glob.
    const glob_only = SessionShape{ .search_tools = .{ .glob = true, .grep = false } };
    try testing.expect(isAlwaysLoadedToolNameFor("Glob", glob_only));
    try testing.expect(!isAlwaysLoadedToolNameFor("Grep", glob_only));

    // A withdrawn search tool keeps its schema -- the withdrawal costs the
    // advertisement, never the capability.
    try testing.expect(findSchema("Glob") != null);
    try testing.expect(findSchema("Grep") != null);
}

test "bench-r14: nothing in a withdrawn session's request steers at a search tool" {
    // The generalisation of the two prompt fixes, over the OTHER surface that
    // ships in every request: an advertised tool's own prose. `Read`'s hint
    // said "Do NOT use to search for files (use Glob). Do NOT use to search
    // file contents (use Grep)" and Bash's said "Prefer Grep/Glob/Read",
    // which on a withdrawn session named two schemas the request did not
    // carry -- and left `Read` as the only route the model could see, which
    // is exactly the twelve-Reads-for-twelve-lines behaviour measured on
    // `many-tool-calls-no-bash`.
    //
    // `usage_hint` is included because it is not always internal: a provider
    // with no native tools array gets the prose registry in
    // `core/prompt_engine.zig`, and `providers/local.zig` renders it too.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    var offenders: usize = 0;
    for (builtin_schemas) |schema| {
        if (isDeferredTool(schema)) continue; // not in a withdrawn request
        for ([_][]const u8{ "Glob", "Grep" }) |search| {
            if (!namesToolIdentifier(schema.description, search) and
                !namesToolIdentifier(schema.usage_hint, search)) continue;
            std.debug.print(
                "advertised `{s}` steers at `{s}`, which this session withdrew\n",
                .{ schema.name, search },
            );
            offenders += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), offenders);

    // Not vacuous: the search tools' own prose still cross-references the
    // sibling, which is correct because they are restored together by every
    // arm but `--tools` and a subagent's `tools:` list.
    const glob = findSchema("Glob") orelse return error.TestUnexpectedResult;
    try testing.expect(namesToolIdentifier(glob.description, "Grep"));
}

test "bench-r14: a withdrawn search tool is not named in the deferred-tool advisory" {
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    // The advisory says "ToolSearch this, then call it". For a withdrawn
    // search tool that is the wrong route -- the documented one is `find`/
    // `grep` through `Bash`, which the always-sent prompt text names in the
    // same request -- so neither name appears.
    const withdrawn = try renderDeferredToolNamesListForShape(testing.allocator, false, false, &.{}, .{});
    defer testing.allocator.free(withdrawn);
    try testing.expect(!namesToolIdentifier(withdrawn, "Glob"));
    try testing.expect(!namesToolIdentifier(withdrawn, "Grep"));
    // Not vacuous: a genuinely deferred tool IS named in the same list.
    try testing.expect(namesToolIdentifier(withdrawn, "MultiEdit"));

    // And with the tools restored they are advertised, so they are absent
    // from the advisory for the ordinary reason instead.
    const restored_shape = SessionShape{ .search_tools = .both };
    const restored = try renderDeferredToolNamesListForShape(testing.allocator, false, false, &.{}, restored_shape);
    defer testing.allocator.free(restored);
    try testing.expect(!namesToolIdentifier(restored, "Glob"));
    try testing.expect(!namesToolIdentifier(restored, "Grep"));
    const names = try advertisedBuiltinToolNamesFor(testing.allocator, null, restored_shape);
    defer testing.allocator.free(names);
    var saw_glob = false;
    var saw_grep = false;
    for (names) |name| {
        if (std.mem.eql(u8, name, "Glob")) saw_glob = true;
        if (std.mem.eql(u8, name, "Grep")) saw_grep = true;
    }
    try testing.expect(saw_glob);
    try testing.expect(saw_grep);
}

test "bench-r8: the advertised tool set stays inside its prefill budget" {
    // The real fault this guards: on a shared endpoint with no prefix
    // caching, every byte here is re-sent on every turn of every session.
    // A captured first request body from a kept bench run measured the set
    // at 31.0 KB over 27 tools before this round and 21.7 KB over 19 after,
    // which is ~2.3k prefill tokens per turn recovered. The ceiling is a
    // ratchet: a new always-loaded tool, or a description that grows back,
    // has to be paid for by trimming something else rather than silently
    // re-inflating the first request. `usage_hint`/`search_hint` are NOT
    // counted -- no native tools array has a field for them.
    //
    // bench-r14 takes another ~2.7 KB off the default macOS/Linux/WSL
    // request (Glob ~1.3 KB + Grep ~1.4 KB of description and schema) by
    // withdrawing the two search tools the documented default set leaves
    // out. The ceiling is unchanged: it is a ratchet against growth, and a
    // platform-conditional set cannot be the floor of one.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    const BUDGET_BYTES: usize = 24 * 1024;
    var total: usize = 0;
    var advertised: usize = 0;
    for (builtin_schemas) |schema| {
        if (isDeferredTool(schema)) continue;
        advertised += 1;
        total += schema.name.len + schema.description.len + schema.json_schema.len;
    }
    // The MCP resource tools are promoted only by a live resources-capable
    // server, so a bare session advertises the builtin set alone.
    try testing.expect(advertised >= BENCH_R8_FLOOR.len);
    if (total > BUDGET_BYTES) {
        std.debug.print(
            "advertised tool schemas: {d} bytes over {d} tools, budget {d}\n",
            .{ total, advertised, BUDGET_BYTES },
        );
        return error.TestUnexpectedResult;
    }
}

test "bench-r11: a one-shot run does not advertise a tool it cannot reach" {
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    // An interactive session keeps the whole observed set -- the gate only
    // ever subtracts, and only from a shape that cannot use the tool.
    for ([_][]const u8{
        "ExitPlanMode",
        "ReportFindings",
        "ScheduleWakeup",
        "ListAgents",
        // bench-r16: the fifth gated name. It belongs in THIS loop and not in
        // the floor loop below, which is where it used to sit.
        "AskUserQuestion",
    }) |name| {
        try testing.expect(isAlwaysLoadedToolNameFor(name, .{}));
        try testing.expect(isAlwaysLoadedToolNameFor(name, .{ .interactive = true }));
    }

    const one_shot = SessionShape{ .interactive = false };
    // No user to approve a plan, nothing to report a review under, no second
    // invocation to wake, no peer to list -- and nobody to answer a question.
    try testing.expect(!isAlwaysLoadedToolNameFor("ExitPlanMode", one_shot));
    try testing.expect(!isAlwaysLoadedToolNameFor("ReportFindings", one_shot));
    try testing.expect(!isAlwaysLoadedToolNameFor("ScheduleWakeup", one_shot));
    try testing.expect(!isAlwaysLoadedToolNameFor("ListAgents", one_shot));
    try testing.expect(!isAlwaysLoadedToolNameFor("AskUserQuestion", one_shot));
    // bench-r16: and unlike the plan/review pair, no arm brings it back --
    // a headless PLAN run still cannot be asked anything, so `plan_mode`
    // must not smuggle it in alongside `ExitPlanMode`.
    try testing.expect(!isAlwaysLoadedToolNameFor("AskUserQuestion", .{ .interactive = false, .plan_mode = true }));
    try testing.expect(!isAlwaysLoadedToolNameFor("AskUserQuestion", .{ .interactive = false, .review_mode = true }));

    // ...but the two with a reachable arm come straight back when it is on.
    try testing.expect(isAlwaysLoadedToolNameFor("ExitPlanMode", .{ .interactive = false, .plan_mode = true }));
    try testing.expect(isAlwaysLoadedToolNameFor("ReportFindings", .{ .interactive = false, .review_mode = true }));
    // And a plan run does NOT get the review tool back by accident.
    try testing.expect(!isAlwaysLoadedToolNameFor("ReportFindings", .{ .interactive = false, .plan_mode = true }));

    // The floor is untouched: nothing a session needs to do work is gated.
    for ([_][]const u8{ "Bash", "Read", "Write", "Edit", "ToolSearch", "Agent", "Skill" }) |name| {
        try testing.expect(isAlwaysLoadedToolNameFor(name, one_shot));
    }
    // ...and a one-shot run with the search tools restored keeps them, so
    // the shape's two gates are independent rather than one.
    for ([_][]const u8{ "Glob", "Grep" }) |name| {
        try testing.expect(isAlwaysLoadedToolNameFor(name, .{ .interactive = false, .search_tools = .both }));
    }
}

test "bench-r11: the init line and the request agree on the one-shot set" {
    // bench-r10 (d)'s defect, which the session shape could reintroduce: the
    // `system:init` tool list and the request's `tools` array are two readers
    // of one predicate, so they have to ask with the same shape.
    const allocator = testing.allocator;
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    const one_shot = SessionShape{ .interactive = false };

    const names = try advertisedBuiltinToolNamesFor(allocator, null, one_shot);
    defer allocator.free(names);

    const schemas = try collectSchemasWithOptions(allocator, null, null, .{
        .mode = .upfront,
        .session = one_shot,
    });
    defer freeSchemas(allocator, schemas);

    try testing.expectEqual(names.len, schemas.len);
    for (names, schemas) |name, schema| {
        try testing.expectEqualStrings(name, schema.name);
    }
    for ([_][]const u8{ "ExitPlanMode", "ReportFindings", "ScheduleWakeup", "ListAgents" }) |gated| {
        for (names) |name| {
            try testing.expect(!std.mem.eql(u8, name, gated));
        }
    }
    // Not vacuous: the floor is still advertised.
    var saw_bash = false;
    for (names) |name| {
        if (std.mem.eql(u8, name, "Bash")) saw_bash = true;
    }
    try testing.expect(saw_bash);
}

test "bench-r8: Bash points at the background output FILE, not at a deferred tool" {
    // The real fault: a live run solved `background-process` in 9 turns where
    // the reference took 2, and the extra round-trip was a ToolSearch for a
    // schema it needed only to look at the build it had just backgrounded.
    // The documented route needs no second tool -- "Output is written to a
    // file and Claude can retrieve it using the Read tool" -- and zcode's own
    // background result already hands the path back as
    // `[background_output=<path>]`, so Bash's own description has to say so.
    //
    // bench-r19 narrowed the wording: the instruction used to read "`Read` the
    // path", and "the path" was the nearest of three bracket keys the same
    // sentence had just listed. It now names the key, which is the same
    // invariant said exactly -- so this case checks for the named form, and a
    // description that goes back to an unqualified "the path" fails it.
    const bash = findSchema("Bash") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, bash.description, "background_output") != null);
    try testing.expect(std.mem.indexOf(u8, bash.description, "`Read` the `[background_output=<path>]` path") != null);
    // And the start message really does carry that key, so the description is
    // not pointing the model at a field that does not exist.
    try testing.expect(std.mem.indexOf(u8, desc.SHELL_USAGE, "background_output") != null);
}

test "bench-r10: nothing the model always sees sends it after `Monitor`" {
    // Live round 9, `background-process`: in 5 of 5 runs the model spent a
    // whole turn on `ToolSearch {query: "select:Monitor"}` and then never
    // called Monitor -- the entire turn-count gap on that task (6-8 turns vs
    // the reference's 2). The r8 invariant below permits a steer at a
    // deferred tool as long as the hop is STATED, and `ScheduleWakeup` stated
    // it; what the invariant cannot see is that the hop bought nothing.
    // `Monitor` runs on the same background-task runner as
    // `Bash(run_in_background: true)`, whose schema is in every request, so
    // every always-visible surface must route the wait-on-a-condition case
    // through Bash and name no second tool for it.
    //
    // `Monitor` itself stays dispatchable and stays in the deferred-tool
    // advisory -- a model that asks for it by name still gets it (see the
    // discoverable-implies-callable test in tools/tool_dispatch.zig). What is
    // forbidden is zcode SENDING it there unprompted.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    const schemas = try collectSchemas(testing.allocator, null, null);
    defer freeSchemas(testing.allocator, schemas);
    for (schemas) |schema| {
        if (std.mem.eql(u8, schema.name, "Monitor")) continue; // its own schema
        if (namesToolIdentifier(schema.description, "Monitor") or
            namesToolIdentifier(schema.usage_hint, "Monitor"))
        {
            std.debug.print("advertised `{s}` points the model at `Monitor`\n", .{schema.name});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(!namesToolIdentifier(desc.SHELL, "Monitor"));
    try testing.expect(!namesToolIdentifier(desc.SHELL_USAGE, "Monitor"));

    // And the route that replaced it is actually there, so this is a
    // redirection rather than a deletion: Bash's own bullet says how to wait.
    try testing.expect(std.mem.indexOf(u8, desc.SHELL, "To wait for a condition") != null);
    try testing.expect(std.mem.indexOf(u8, desc.SHELL, "until <check>") != null);
    // The old sentence claimed a foreground `sleep` was "blocked", which is
    // not what `shell.startsWithSleep` does -- it only excludes the command
    // from the move-to-background carve-out at its timeout.
    try testing.expect(std.mem.indexOf(u8, desc.SHELL, "Foreground `sleep` is blocked") == null);
}

test "bench-r13: Grep states ONE output_mode default and it is the one handleGrep uses" {
    // The defect: GREP's prose called `content` "the default for line-level
    // work" while the JSON schema shipped in the same request object said
    // "Defaults to files_with_matches when omitted" and
    // tool_dispatch.zig's handleGrep really does
    // `getArg("output_mode") orelse "files_with_matches"`. Two defaults in
    // one tool definition is not a wording nit: a model that believed the
    // prose asked for line-level work and got bare paths back, then fell
    // back to opening each file.
    const grep = findSchema("Grep") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, grep.json_schema, "Defaults to files_with_matches when omitted") != null);
    try testing.expect(std.mem.indexOf(u8, grep.description, "DEFAULTS to `files_with_matches` when omitted") != null);
    // The contradicting claim is gone, in both the description and the hint.
    try testing.expect(std.mem.indexOf(u8, grep.description, "default for line-level work") == null);
    try testing.expect(std.mem.indexOf(u8, desc.GREP, "default for line-level work") == null);

    // And `content` is now advertised as returning the matched LINES, which
    // is the affordance the contradiction hid -- the one-call path to
    // collecting a value out of each of N files.
    try testing.expect(std.mem.indexOf(u8, grep.description, "returns the matching lines themselves") != null);
    try testing.expect(std.mem.indexOf(u8, grep.description, "in one call instead of N Reads") != null);
    try testing.expect(std.mem.indexOf(u8, grep.usage_hint, "output_mode=content") != null);
}

test "bench-r13: Write promises to create parent directories and never asks for a mkdir" {
    // The prose half of the Write fix; `tools/file.zig`'s
    // "Write creates missing parent directories" test is the behaviour half.
    // The old hint ("create it with Bash `mkdir -p` first") described a tool
    // zcode does not have: writeApproved has always called createDirPath on
    // the dirname before writing.
    const write = findSchema("Write") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, write.description, "Missing parent directories") != null);
    try testing.expect(std.mem.indexOf(u8, write.usage_hint, "are created as part of the write") != null);

    // No advertised Write surface may send the model to Bash for a mkdir
    // again -- in a `deny: ["Bash"]` session that is a guaranteed refusal.
    try testing.expect(std.mem.indexOf(u8, write.description, "mkdir -p` first") == null);
    try testing.expect(std.mem.indexOf(u8, write.usage_hint, "mkdir -p` first") == null);
    try testing.expect(std.mem.indexOf(u8, desc.FILE_WRITE_USAGE, "Verify the parent directory exists") == null);
}

test "bench-r13: Edit's prose uses the argument names its own JSON schema advertises" {
    // `find` / `replace` / `all` are dispatch synonyms (handleFileEdit
    // accepts them), but they are NOT in the schema the model is shown --
    // that lists `old_string`, `new_string`, `replace_all`. Prose and schema
    // handing the model two vocabularies for the same three arguments is a
    // defect on its own, and it is why `replace_all` was invisible: the
    // sentence that introduced it called it `all=true`.
    const edit = findSchema("Edit") orelse return error.TestUnexpectedResult;
    for ([_][]const u8{ "old_string", "new_string", "replace_all" }) |name| {
        const quoted = try std.fmt.allocPrint(testing.allocator, "\"{s}\":", .{name});
        defer testing.allocator.free(quoted);
        if (std.mem.indexOf(u8, edit.json_schema, quoted) == null) {
            std.debug.print("Edit's schema lost the `{s}` property\n", .{name});
            return error.TestUnexpectedResult;
        }
        // Each advertised name is also the one the prose uses.
        if (!namesToolIdentifier(edit.description, name)) {
            std.debug.print("Edit's description does not use its own `{s}` argument name\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    // The stale second vocabulary is gone from both surfaces.
    try testing.expect(std.mem.indexOf(u8, edit.description, "`all=true`") == null);
    try testing.expect(std.mem.indexOf(u8, edit.usage_hint, "`all=true`") == null);
    try testing.expect(std.mem.indexOf(u8, edit.description, "`find`") == null);
    try testing.expect(std.mem.indexOf(u8, edit.usage_hint, "`find`") == null);

    // And `replace_all` is stated as the RENAME idiom, not only as the
    // remedy for a non-unique-match failure. `multi-file-rename` spent 15
    // single-occurrence Edits because the latter was all the prose offered.
    try testing.expect(std.mem.indexOf(u8, edit.description, "renaming a symbol") != null);
    try testing.expect(std.mem.indexOf(u8, edit.description, "not one Edit per occurrence") != null);
    try testing.expect(std.mem.indexOf(u8, edit.usage_hint, "not one Edit per occurrence") != null);
}

test "bench-r8: an advertised description may not steer the model at a deferred tool" {
    // Same defect class as the Bash/`Monitor` hop above, generalised: an
    // advertised tool's description is in every request, so naming a tool
    // whose schema is NOT in that request costs a ToolSearch round-trip the
    // model cannot see coming. `ExitPlanMode` is the live example -- it tells
    // the model to settle open questions with `AskUserQuestion` before
    // calling it, which only reads as one step because `AskUserQuestion` is
    // advertised alongside it.
    //
    // Three fixes satisfy this, and all three are legitimate: advertise the
    // tool, stop naming it, or name `ToolSearch` in the same description so
    // the hop is stated rather than sprung. Only silence is a defect.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    var offenders: usize = 0;
    for (builtin_schemas) |advertised| {
        if (isDeferredTool(advertised)) continue;
        if (namesToolIdentifier(advertised.description, "ToolSearch")) continue;
        for (builtin_schemas) |other| {
            if (!isDeferredTool(other)) continue;
            if (!namesToolIdentifier(advertised.description, other.name)) continue;
            std.debug.print(
                "advertised `{s}` description names the deferred tool `{s}`\n",
                .{ advertised.name, other.name },
            );
            offenders += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), offenders);

    // Not vacuous: ExitPlanMode really does name AskUserQuestion, so the loop
    // above is only silent because AskUserQuestion ships in the same request.
    const exit_plan = findSchema("ExitPlanMode") orelse return error.TestUnexpectedResult;
    try testing.expect(namesToolIdentifier(exit_plan.description, "AskUserQuestion"));
    try testing.expect(isAlwaysLoadedToolName("AskUserQuestion"));
}

test "bench-r8: Bash's usage hint does not call run_in_background a duration" {
    // tool_descriptions.zig:41 used to read "`timeout`/`run_in_background`
    // are in milliseconds". `run_in_background` is a boolean -- the Bash JSON
    // schema and SHELL's own bullet both say so -- which made the hint both
    // wasted prefill and actively wrong.
    const bash = findSchema("Bash") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, bash.json_schema, "\"run_in_background\":{\"type\":\"boolean\"") != null);
    try testing.expect(std.mem.indexOf(u8, desc.SHELL_USAGE, "`run_in_background` is a boolean") != null);
    try testing.expect(std.mem.indexOf(u8, desc.SHELL_USAGE, "`timeout`/`run_in_background` are in milliseconds") == null);
}

test "bench-r12: a tool the API would refuse is left out of every side of the deferral line" {
    // "Claude Code leaves an MCP tool out of the tools it sends to Claude
    // when its full name is over 128 characters ... so leaving the tool out
    // keeps the server's other tools working", and the same for a tool whose
    // "Top-level property names must be 1 to 64 characters long" rule is
    // broken. The server's OTHER tools are what prove this drops one entry
    // rather than the server.
    //
    // No connection is needed: the advertise walk reads a cached tool list
    // for a server whose session is not up, so `cacheToolList` installs the
    // listing directly.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "servers.json", .data = "[]" });
    const registry = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "servers.json");
    defer testing.allocator.free(registry);

    var client = try mcp_client.Client.init(testing.allocator, registry);
    defer client.deinit();
    try client.add("bench", "python3 -c pass");

    // `mcp__bench__` + 130 characters = 142, over the 128 ceiling.
    const long_tool = comptime_str.repeat("e", 130);
    const long_prop = comptime_str.repeat("p", 70);
    var tools = [_]mcp_client.ToolInfo{
        .{
            .name = @constCast(@as([]const u8, "echo")),
            .description = @constCast(@as([]const u8, "echoes")),
            .input_schema = @constCast(@as([]const u8, "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}}}")),
        },
        .{
            .name = @constCast(@as([]const u8, long_tool)),
            .description = @constCast(@as([]const u8, "echoes under a very long name")),
            .input_schema = @constCast(@as([]const u8, "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}}}")),
        },
        .{
            .name = @constCast(@as([]const u8, "badprop")),
            .description = @constCast(@as([]const u8, "echoes under a very long property name")),
            .input_schema = @constCast(@as([]const u8, "{\"type\":\"object\",\"properties\":{\"" ++ long_prop ++ "\":{\"type\":\"string\"}}}")),
        },
    };
    client.cacheToolList("bench", &tools);

    const long_name = "mcp__bench__" ++ long_tool;
    for ([_]McpSchemaSide{ .advertised, .deferred, .all }) |side| {
        for ([_]tool_search_policy.Mode{ .upfront, .deferred }) |mode| {
            const schemas = try collectMcpToolSchemas(testing.allocator, &client, .{ .mode = mode }, side);
            defer freeSchemas(testing.allocator, schemas);
            var saw_echo = false;
            for (schemas) |s| {
                try testing.expect(!std.mem.eql(u8, s.name, long_name));
                try testing.expect(!std.mem.eql(u8, s.name, "mcp__bench__badprop"));
                if (std.mem.eql(u8, s.name, "mcp__bench__echo")) saw_echo = true;
            }
            // The sibling survives on whichever side this mode puts it.
            const echo_expected = switch (side) {
                .all => true,
                .advertised => mode == .upfront,
                .deferred => mode == .deferred,
            };
            try testing.expectEqual(echo_expected, saw_echo);
        }
    }

    // And the refused tools are not offered to `ToolSearch` by name either:
    // a name the model can load is a name it can then call, which would put
    // the refused schema straight back into the next request.
    var names = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (names.items) |n| testing.allocator.free(n);
        names.deinit();
    }
    var out = std.array_list.Managed(types.ToolSchema).init(testing.allocator);
    defer {
        for (out.items) |s| {
            testing.allocator.free(s.name);
            testing.allocator.free(s.description);
            testing.allocator.free(s.json_schema);
        }
        out.deinit();
    }
    try appendMcpToolSchemas(testing.allocator, &out, &names, &client, .{ .mode = .deferred }, .advertised);
    try testing.expectEqual(@as(usize, 1), names.items.len);
    try testing.expectEqualStrings("mcp__bench__echo", names.items[0]);
}

test "mcp: an advertised tool is never also named as deferred" {
    // The advisory says a deferred tool's schema is NOT loaded this turn and
    // must be fetched via ToolSearch first. Saying that about a tool whose
    // full schema is in the same request contradicts itself, which is exactly
    // what happened when the resource tools were promoted into the advertised
    // set: they were handed over in full AND listed as deferred.
    var advertised = [_]types.ToolSchema{
        .{ .name = "ListMcpResourcesTool", .description = "", .json_schema = "{}" },
        .{ .name = "ReadMcpResourceTool", .description = "", .json_schema = "{}" },
        .{ .name = "ReadMcpResourceDirTool", .description = "", .json_schema = "{}" },
    };
    const list = try renderDeferredToolNamesListFor(testing.allocator, false, false, &advertised);
    defer testing.allocator.free(list);
    try testing.expect(std.mem.indexOf(u8, list, "ListMcpResourcesTool") == null);
    try testing.expect(std.mem.indexOf(u8, list, "ReadMcpResourceTool") == null);
    try testing.expect(std.mem.indexOf(u8, list, "ReadMcpResourceDirTool") == null);
    // Every other deferred name is untouched.
    try testing.expect(std.mem.indexOf(u8, list, "AttachContext") != null);

    // And with nothing advertised they are all still listed.
    const unfiltered = try renderDeferredToolNamesListFor(testing.allocator, false, false, &.{});
    defer testing.allocator.free(unfiltered);
    try testing.expect(std.mem.indexOf(u8, unfiltered, "ListMcpResourcesTool") != null);
    try testing.expect(std.mem.indexOf(u8, unfiltered, "ReadMcpResourceDirTool") != null);
}

test "mcp: a resources-capable server adds the list and read resource tools" {
    if (@import("../core/env.zig").getenv("CI") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "servers.json", .data = "[]" });

    // A newline-delimited-JSON server (the MCP stdio transport) that declares
    // ONLY `resources`, so the two tools can come from nothing else. It
    // answers tools/list with "method not found", exactly as a server that
    // never declared the tools capability must.
    const script_body =
        \\import sys, json
        \\for line in sys.stdin:
        \\    line = line.strip()
        \\    if not line:
        \\        continue
        \\    msg = json.loads(line)
        \\    method = msg.get("method")
        \\    rid = msg.get("id")
        \\    if method == "initialize":
        \\        out = {"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":"2025-06-18","capabilities":{"resources":{}},"serverInfo":{"name":"res","version":"1.0"}}}
        \\    elif method == "resources/list":
        \\        out = {"jsonrpc":"2.0","id":rid,"result":{"resources":[{"uri":"bench://doc","name":"doc"}]}}
        \\    elif rid is None:
        \\        continue
        \\    else:
        \\        out = {"jsonrpc":"2.0","id":rid,"error":{"code":-32601,"message":"not supported"}}
        \\    sys.stdout.write(json.dumps(out) + "\n")
        \\    sys.stdout.flush()
    ;
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "res_server.py", .data = script_body });
    const script = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "res_server.py");
    defer testing.allocator.free(script);
    const registry = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "servers.json");
    defer testing.allocator.free(registry);

    var client = try mcp_client.Client.init(testing.allocator, registry);
    defer client.deinit();
    const transport = try std.fmt.allocPrint(testing.allocator, "python3 -I -u '{s}'", .{script});
    defer testing.allocator.free(transport);
    try client.add("res", transport);

    // Connect via a capability the server DOES have, so the handshake (and
    // with it the capability record) happens without needing tools/list.
    {
        const resources = client.listResources("res") catch |err| {
            std.debug.print("skipping resources-capability schema test: {}\n", .{err});
            return;
        };
        mcp_client.freeResourceInfos(testing.allocator, resources);
    }
    try testing.expect(client.isConnected("res"));
    try testing.expect(client.serverCapabilities("res").?.resources);
    try testing.expect(!client.serverCapabilities("res").?.tools);
    try testing.expect(client.anyConnectedServerSupportsResources());

    const schemas = try collectSchemas(testing.allocator, &client, null);
    defer freeSchemas(testing.allocator, schemas);
    var saw_list = false;
    var saw_read = false;
    for (schemas) |s| {
        if (std.mem.eql(u8, s.name, "ListMcpResourcesTool")) saw_list = true;
        if (std.mem.eql(u8, s.name, "ReadMcpResourceTool")) saw_read = true;
    }
    try testing.expect(saw_list);
    try testing.expect(saw_read);
}

test "tools-03: a stub MCP server's tools are advertised as mcp__<server>__<tool> once connected" {
    if (@import("../core/env.zig").getenv("CI") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Seed servers.json before resolving its realpath -- tmpDirPath uses
    // realPathFile, which needs the target to already exist (mirrors the
    // existing mcp/client.zig "stdio MCP fixture" test's setup order).
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "servers.json", .data = "[]" });

    const script_body =
        \\import sys, json
        \\def read_frame():
        \\    header = b""
        \\    while not header.endswith(b"\r\n\r\n"):
        \\        b = sys.stdin.buffer.read(1)
        \\        if not b:
        \\            return None
        \\        header += b
        \\    length = 0
        \\    for line in header.decode("utf-8").split("\r\n"):
        \\        if line.lower().startswith("content-length:"):
        \\            length = int(line.split(":", 1)[1].strip())
        \\    body = sys.stdin.buffer.read(length)
        \\    return json.loads(body.decode("utf-8"))
        \\def write_frame(obj):
        \\    body = json.dumps(obj).encode("utf-8")
        \\    sys.stdout.buffer.write(f"Content-Length: {len(body)}\r\n\r\n".encode("utf-8"))
        \\    sys.stdout.buffer.write(body)
        \\    sys.stdout.buffer.flush()
        \\while True:
        \\    msg = read_frame()
        \\    if msg is None:
        \\        break
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"stub","version":"0.1"}}})
        \\    elif method == "notifications/initialized":
        \\        pass
        \\    elif method == "tools/list":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"tools":[{"name":"foo","description":"the foo tool","inputSchema":{"type":"object","properties":{"x":{"type":"string"}}}}]}})
    ;

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "mock_server.py", .data = script_body });
    const script = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "mock_server.py");
    defer testing.allocator.free(script);
    const registry = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "servers.json");
    defer testing.allocator.free(registry);

    var client = try mcp_client.Client.init(testing.allocator, registry);
    defer client.deinit();

    const transport = try std.fmt.allocPrint(testing.allocator, "python3 '{s}'", .{script});
    defer testing.allocator.free(transport);
    try client.add("stub", transport);

    // Force a connection so isConnected("stub") is true before collectSchemas
    // runs -- mirrors the chrome-bridge pattern of only discovering tools for
    // servers already connected, never blocking to connect a new one.
    {
        const tools = client.listTools("stub") catch |err| {
            // rg/python3 unavailable in this environment: skip rather than fail.
            std.debug.print("skipping tools-03 MCP schema test: {}\n", .{err});
            return;
        };
        mcp_client.freeToolInfos(testing.allocator, tools);
    }
    try testing.expect(client.isConnected("stub"));

    // bench-r9: with tool search ON (the documented default) the server's
    // tool is NOT advertised upfront -- it is named to the model and loaded
    // through ToolSearch instead. `ENABLE_TOOL_SEARCH=false` is what puts it
    // back in the request, so this test pins that arm explicitly rather than
    // depending on the ambient environment.
    const schemas = try collectSchemasWithOptions(
        testing.allocator,
        &client,
        null,
        .{ .mode = .upfront },
    );
    defer freeSchemas(testing.allocator, schemas);

    var saw_it = false;
    for (schemas) |s| {
        if (std.mem.eql(u8, s.name, "mcp__stub__foo")) {
            saw_it = true;
            try testing.expect(std.mem.indexOf(u8, s.json_schema, "\"x\"") != null);
            try testing.expect(!s.should_defer);
        }
    }
    try testing.expect(saw_it);
}

/// bench-r9 shared fixture: a newline-delimited-JSON stdio MCP server that
/// declares `tools` and answers `tools/list` with the entries `tools_json`
/// spells out. Returns a connected Client, or null when python3 is not
/// usable here (the caller then skips).
fn connectBenchR9StubServer(
    tmp: *std.testing.TmpDir,
    client_storage: *mcp_client.Client,
    server_name: []const u8,
    tools_json: []const u8,
) !bool {
    const helpers = @import("../core/test_helpers.zig");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "servers.json", .data = "[]" });
    const script_body = try std.fmt.allocPrint(testing.allocator,
        \\import sys, json
        \\TOOLS = json.loads({f})
        \\for line in sys.stdin:
        \\    line = line.strip()
        \\    if not line:
        \\        continue
        \\    msg = json.loads(line)
        \\    rid = msg.get("id")
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        out = {{"jsonrpc":"2.0","id":rid,"result":{{"protocolVersion":"2025-06-18","capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"stub","version":"1.0"}}}}}}
        \\    elif method == "tools/list":
        \\        out = {{"jsonrpc":"2.0","id":rid,"result":{{"tools":TOOLS}}}}
        \\    elif rid is None:
        \\        continue
        \\    else:
        \\        out = {{"jsonrpc":"2.0","id":rid,"error":{{"code":-32601,"message":"not supported"}}}}
        \\    sys.stdout.write(json.dumps(out) + "\n")
        \\    sys.stdout.flush()
    , .{std.json.fmt(tools_json, .{})});
    defer testing.allocator.free(script_body);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "stub_server.py", .data = script_body });
    const script = try helpers.tmpDirPath(testing.allocator, tmp, "stub_server.py");
    defer testing.allocator.free(script);
    const registry = try helpers.tmpDirPath(testing.allocator, tmp, "servers.json");
    defer testing.allocator.free(registry);

    client_storage.* = try mcp_client.Client.init(testing.allocator, registry);
    errdefer client_storage.deinit();
    const transport = try std.fmt.allocPrint(testing.allocator, "python3 -I -u '{s}'", .{script});
    defer testing.allocator.free(transport);
    try client_storage.add(server_name, transport);

    // Every false return deinits the client it just built, so a caller's
    // `if (!up) return;` cannot leak it (python3 missing is the one path
    // that reaches this on a machine where the suite still has to pass).
    const tools = client_storage.listTools(server_name) catch |err| {
        std.debug.print("skipping bench-r9 MCP schema test: {}\n", .{err});
        client_storage.deinit();
        return false;
    };
    mcp_client.freeToolInfos(testing.allocator, tools);
    if (!client_storage.isConnected(server_name)) {
        client_storage.deinit();
        return false;
    }
    return true;
}

test "bench-r9 mcp-tool-search-defers: the default defers a connected server's tools and names them instead" {
    if (@import("../core/env.zig").getenv("CI") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var client: mcp_client.Client = undefined;
    const up = try connectBenchR9StubServer(&tmp, &client, "bench",
        \\[{"name":"echo","description":"echoes","inputSchema":{"type":"object"}},
        \\ {"name":"eager","description":"marked upfront","inputSchema":{"type":"object"},
        \\  "_meta":{"anthropic/alwaysLoad":true}}]
    );
    if (!up) return;
    defer client.deinit();

    // ── Tool search on (the documented default) ───────────────────────────
    {
        const schemas = try collectSchemasWithOptions(testing.allocator, &client, null, .{ .mode = .deferred });
        defer freeSchemas(testing.allocator, schemas);
        var saw_echo = false;
        var saw_eager = false;
        for (schemas) |s| {
            if (std.mem.eql(u8, s.name, "mcp__bench__echo")) saw_echo = true;
            if (std.mem.eql(u8, s.name, "mcp__bench__eager")) saw_eager = true;
        }
        // "All MCP tools deferred and loaded on demand."
        try testing.expect(!saw_echo);
        // ...except one the author marked `anthropic/alwaysLoad: true`:
        // "if you leave alwaysLoad out, those marked tools load upfront".
        try testing.expect(saw_eager);

        const names = try collectDeferredMcpToolNames(testing.allocator, &client, .{ .mode = .deferred });
        defer freeToolNames(testing.allocator, names);
        var named_echo = false;
        var named_eager = false;
        for (names) |n| {
            if (std.mem.eql(u8, n, "mcp__bench__echo")) named_echo = true;
            if (std.mem.eql(u8, n, "mcp__bench__eager")) named_eager = true;
        }
        // "Only tool names ... load at session start": the deferred tool is
        // named, and the advertised one is not double-listed.
        try testing.expect(named_echo);
        try testing.expect(!named_eager);
    }

    // ── ENABLE_TOOL_SEARCH=false ─────────────────────────────────────────
    {
        const schemas = try collectSchemasWithOptions(testing.allocator, &client, null, .{ .mode = .upfront });
        defer freeSchemas(testing.allocator, schemas);
        var saw_echo = false;
        for (schemas) |s| {
            if (std.mem.eql(u8, s.name, "mcp__bench__echo")) saw_echo = true;
        }
        try testing.expect(saw_echo);

        const names = try collectDeferredMcpToolNames(testing.allocator, &client, .{ .mode = .upfront });
        defer freeToolNames(testing.allocator, names);
        try testing.expectEqual(@as(usize, 0), names.len);
    }
}

test "bench-r9 max-mcp-description-length: the env override cuts the advertised description" {
    if (@import("../core/env.zig").getenv("CI") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var client: mcp_client.Client = undefined;
    // 600 "d"s bracketed by two markers, so where the cut landed is visible.
    const long_desc = "HEAD" ++ comptime_str.repeat("d", 600) ++ "TAIL";
    const tools_json = try std.fmt.allocPrint(
        testing.allocator,
        "[{{\"name\":\"longdesc\",\"description\":{f},\"inputSchema\":{{\"type\":\"object\"}}}}]",
        .{std.json.fmt(long_desc, .{})},
    );
    defer testing.allocator.free(tools_json);
    const up = try connectBenchR9StubServer(&tmp, &client, "bench", tools_json);
    if (!up) return;
    defer client.deinit();

    const env_mod_local = @import("../core/env.zig");
    env_mod_local.clearOverrides();
    defer env_mod_local.clearOverrides();

    const findDesc = struct {
        fn f(schemas: []const types.ToolSchema) ?[]const u8 {
            for (schemas) |s| {
                if (std.mem.eql(u8, s.name, "mcp__bench__longdesc")) return s.description;
            }
            return null;
        }
    }.f;

    // No override: the whole 608-character description fits inside the
    // documented 4,096-character upfront limit, so nothing is cut. The old
    // hardcoded 512 would have cut it here.
    {
        const schemas = try collectSchemasWithOptions(testing.allocator, &client, null, .{ .mode = .upfront });
        defer freeSchemas(testing.allocator, schemas);
        const d = findDesc(schemas).?;
        try testing.expect(std.mem.indexOf(u8, d, "HEAD") != null);
        try testing.expect(std.mem.indexOf(u8, d, "TAIL") != null);
    }

    // CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH=200: "Claude sees only the text
    // before the cut."
    {
        try env_mod_local.setOverride(tool_search_policy.MAX_MCP_DESCRIPTION_LENGTH_ENV, "200");
        const schemas = try collectSchemasWithOptions(testing.allocator, &client, null, .{ .mode = .upfront });
        defer freeSchemas(testing.allocator, schemas);
        const d = findDesc(schemas).?;
        try testing.expect(std.mem.indexOf(u8, d, "HEAD") != null);
        try testing.expect(std.mem.indexOf(u8, d, "TAIL") == null);
        // 200 characters of description plus the "MCP tool (bench): " prefix.
        try testing.expect(d.len <= 200 + "MCP tool (bench): ".len);
    }

    // The same tool, deferred, takes the longer tool-search limit by default
    // -- and the SAME number once the override replaces both limits.
    {
        env_mod_local.clearOverrides();
        const deferred = try collectMcpToolSchemas(testing.allocator, &client, .{ .mode = .deferred }, .deferred);
        defer freeSchemas(testing.allocator, deferred);
        const d = findDesc(deferred).?;
        try testing.expect(std.mem.indexOf(u8, d, "TAIL") != null);

        try env_mod_local.setOverride(tool_search_policy.MAX_MCP_DESCRIPTION_LENGTH_ENV, "200");
        const cut = try collectMcpToolSchemas(testing.allocator, &client, .{ .mode = .deferred }, .deferred);
        defer freeSchemas(testing.allocator, cut);
        const cut_desc = findDesc(cut).?;
        try testing.expect(std.mem.indexOf(u8, cut_desc, "TAIL") == null);
    }
}

test "bench-r9: a server configured alwaysLoad:false keeps even an author-marked tool deferred" {
    if (@import("../core/env.zig").getenv("CI") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var client: mcp_client.Client = undefined;
    const up = try connectBenchR9StubServer(&tmp, &client, "bench",
        \\[{"name":"eager","description":"marked upfront","inputSchema":{"type":"object"},
        \\  "_meta":{"anthropic/alwaysLoad":true}}]
    );
    if (!up) return;
    defer client.deinit();

    // Registered on disk with no `alwaysLoad` entry: the author's marking
    // wins and the tool loads upfront.
    {
        const schemas = try collectSchemasWithOptions(testing.allocator, &client, null, .{ .mode = .deferred });
        defer freeSchemas(testing.allocator, schemas);
        var saw = false;
        for (schemas) |s| {
            if (std.mem.eql(u8, s.name, "mcp__bench__eager")) saw = true;
        }
        try testing.expect(saw);
    }

    // The same decision, via the pure policy, once the configuration says
    // `alwaysLoad: false` -- "That includes tools that the server's author
    // has marked to load upfront."
    const plan = tool_search_policy.Plan.fromMode(.deferred, 0, 200_000);
    try testing.expect(plan.shouldDefer(.{ .always_load = false }, true));
    try testing.expect(tool_search_policy.Plan.upfront_only.shouldDefer(.{ .always_load = false }, true));
}

test "mcp: collectSchemas never initiates a connection, even with the startup-connect policy on" {
    if (@import("../core/env.zig").getenv("CI") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "servers.json", .data = "[]" });

    const script_body =
        \\import sys, json
        \\for line in sys.stdin:
        \\    line = line.strip()
        \\    if not line:
        \\        continue
        \\    msg = json.loads(line)
        \\    rid = msg.get("id")
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        out = {"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"lazy","version":"1.0"}}}
        \\    elif method == "tools/list":
        \\        out = {"jsonrpc":"2.0","id":rid,"result":{"tools":[{"name":"ping","description":"ping","inputSchema":{"type":"object","properties":{}}}]}}
        \\    elif rid is None:
        \\        continue
        \\    else:
        \\        out = {"jsonrpc":"2.0","id":rid,"error":{"code":-32601,"message":"not supported"}}
        \\    sys.stdout.write(json.dumps(out) + "\n")
        \\    sys.stdout.flush()
    ;
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "lazy_server.py", .data = script_body });
    const script = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "lazy_server.py");
    defer testing.allocator.free(script);
    const registry = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "servers.json");
    defer testing.allocator.free(registry);

    var client = try mcp_client.Client.init(testing.allocator, registry);
    defer client.deinit();
    const transport = try std.fmt.allocPrint(testing.allocator, "python3 -I -u '{s}'", .{script});
    defer testing.allocator.free(transport);
    try client.add("lazy", transport);

    // The non-interactive run policy. Even so, building the tool set must
    // not spawn anything: the schema builder runs once per tool ROUND, and
    // connecting from it turned every round into a scan of every configured
    // server (and made the first API call of a `-p` run wait on servers the
    // user never asked this invocation to start).
    client.setConnectUpfront(true);

    const schemas = try collectSchemas(testing.allocator, &client, null);
    defer freeSchemas(testing.allocator, schemas);
    try testing.expect(!client.isConnected("lazy"));
    for (schemas) |s| {
        try testing.expect(std.mem.indexOf(u8, s.name, "mcp__lazy__") == null);
    }

    // A server registered on disk (no `alwaysLoad`) is not one this
    // invocation supplied with `--mcp-config`, so the startup connect leaves
    // it for the first tool call that needs it.
    try testing.expect(!client.loadsToolsUpfront("lazy"));
    client.connectUpfrontServers();
    try testing.expect(!client.isConnected("lazy"));
}
