/// Per-tool descriptions. Each constant is the `description` field that
/// the model sees in the tool registry, so the model gets the same
/// per-tool guidance whether it addresses the snake_case primary
/// (`shell`, `file_read`, `file_edit`, ...) or the PascalCase alias
/// (`Bash`, `Read`, `Edit`, ...).
///
/// Provenance: SHELL, FILE_READ, FILE_WRITE, FILE_EDIT, GREP and GLOB were
/// originally ported from Claude Code's tool descriptions (the file used to
/// describe itself as "matching what Claude Code's reference implementation
/// ships"). On 2026-12-24 their ported wording was replaced with original
/// zcode text written from a functional description of each passage; see
/// PROVENANCE.md. The bench-rN bullets below were zcode's own text all
/// along and are kept as they were. The `*_USAGE` hints and the git_*
/// descriptions are zcode's own.
///
/// Keep this file the single source of truth: tool_schemas.zig now
/// references these constants from both the primary and the alias
/// entries so the two descriptions can't drift.
// tools-18: this was rewritten to match Claude Code 2.1.261's Bash tool
// description verbatim in structure (see scratchpad/cc_system_prompt_2.1.261.md's
// "### Bash" section) -- milliseconds (not seconds) for timeout, the
// output-is-not-reliably-shown-to-the-user caveat, the
// interactive-flags-unsupported note, the `gh` CLI steer, "branch first if on
// the default branch", and a background until-loop pointer instead of the
// stale task-polling reference. Attribution lines were reworded to zcode's own
// identity (never claim to be Claude Code / Anthropic's product) while keeping
// the underlying-model co-author line, which is a factual attribution, not a
// brand claim. Replaced on 2026-12-24 with original zcode text written from a
// functional description of the same rules (see PROVENANCE.md); the facts
// above (milliseconds, the caveat, the git rules, the attribution lines) are
// all still stated.
//
// bench-r8 advertised-tool-schema-weight (b): the background bullet used to
// end at "use Monitor with an until-loop", and Monitor is a DEFERRED tool --
// so a model that had just backgrounded a build had to burn a whole
// round-trip on ToolSearch before it could look at the build's output. The
// documented route costs nothing: "Output is written to a file and Claude can
// retrieve it using the Read tool" (interactive-mode, "How backgrounding
// works"), and zcode's own background result already hands back
// `[background_output=<path>]`. Saying so here is what closes the hop.
//
// The trailing "Parameters: ..." line is gone: it restated the JSON schema
// shipped alongside this description in the same request object.
pub const SHELL =
    "Runs one bash command and returns what it printed.\n" ++
    "\n" ++
    "- The working directory carries over between calls; env vars and shell functions do not, as each call starts a fresh shell from the user's profile. Use absolute paths: a `cd` inside a compound command can need a permission prompt.\n" ++
    // bench-r8 (r2): this bullet used to open with "Command output", and
    // `Command` is also the name of a (deferred) tool -- the one ambiguity a
    // tool description cannot afford, since the model has no way to tell a
    // capitalised noun from a tool it is being pointed at.
    "- Its output comes back to you; do not assume the user saw it.\n" ++
    "- `timeout` counts milliseconds: 120000 by default, 600000 at most.\n" ++
    // bench-r9 (b): "Its output is written to that file" left room for the
    // model to arrange that itself, and it did -- adding `> build.out 2>&1`
    // to the command while the runtime was already writing the same log, so
    // two writers interleaved and the output was corrupted. Say outright that
    // the redirect is done and the command goes in unchanged. The matching
    // `zcode-tool-protocol` reminder in core/prompt_engine.zig now says the
    // same thing; the two surfaces disagreeing is what produced the improvised
    // redirect in the first place.
    // bench-r10 (b): this bullet used to end "Foreground `sleep` is blocked.",
    // which is both inaccurate (a `sleep`-prefixed foreground command runs --
    // `shell.startsWithSleep` only excludes it from the move-to-background
    // carve-out at its timeout) and a dead end. With no route stated, the
    // model went looking for one: in 5 of 5 live runs it spent a whole turn
    // on `ToolSearch select:Monitor` and then never called Monitor, because
    // backgrounding the wait is all it needed and this tool already does it.
    // The complete route belongs here, where it costs no round-trip.
    // bench-r19 background-process: this bullet used to end "You are
    // re-invoked when the command exits, so do not sit in a poll loop
    // waiting", and the model believed it -- correctly, since it is what the
    // tool said. It launched a 24s build, wrote its other file, and finished
    // its turn with "I'll confirm the result once the build finishes", a
    // promise nothing in the run could keep. The fix was on both sides: the
    // loop now really does hold the final answer back until the command exits
    // and takes one more turn with the outcome (`agent_runtime.zig`), and this
    // bullet says what to do before reporting a result, because "you will be
    // re-invoked" on its own reads as "so you need do nothing".
    //
    // bench-r19 fix-up: the extra turn is NOT promised here. This string is
    // one string, read identically by an interactive session, by a subagent
    // and by a `--print` run, and only the last of those takes that turn
    // (`agent_tools.runCollectsBackgroundOutcome`). The replacement bullet
    // said "a `--print` run stays open for it and then gives you one more turn
    // with the outcome", which is a promise this surface cannot condition and
    // which was therefore false in the default interactive mode -- the same
    // false promise it was written to delete. The promise lives in the start
    // envelope, which knows the run shape; what stays here is the instruction
    // that holds in every mode: read the file before you report a result.
    //
    // The pid warning is here for the same reason. The start result reports a
    // pid, and in three of three live runs the model used it the only way a
    // pid can be used -- `kill -0 $pid` / `ps -p $pid` -- and was told the
    // command had already exited, seconds after starting it.
    //
    // bench-r21 fix-up: this used to give the SANDBOX as the reason ("`ps`/
    // `kill -0` on it are refused by the shell sandbox"). The OS sandbox is
    // now opt-in and off by default, so that sentence is false in a default
    // session -- `ps -p <pid>` is in zcode's own read-only command set
    // (`core/bash_read_only.zig`), runs without a prompt and answers. A model
    // told a working check is "refused" is steered off it for a reason that
    // does not hold, which is the same failure the `ran_how` note in
    // `agent_tools.zig` exists to avoid in the other direction. This string
    // is one comptime constant read by every session, so it cannot be
    // conditioned on `sandbox.shellSandboxActive`; what it says instead is
    // the part that is true in EVERY session. The pid belongs to the wrapper
    // shell zcode started (see `tools/task.zig`'s kill-tree notes), it is
    // kept so the command can be stopped and listed, and the output file is
    // the route that actually reports what the command did. The sandbox case
    // is kept, as a case: when it is on, the probes are refused outright and
    // a refusal is indistinguishable from a dead process.
    //
    // It says "stopping the command" rather than naming `TaskStop`, which is
    // a DEFERRED tool: an advertised description that tells the model to call
    // a schema the request does not carry buys a wasted ToolSearch hop, and
    // `tool_schemas.zig`'s bench-r8 guard fails on it. The user's own
    // `/tasks` view is not a tool and is not the model's route either, so
    // neither is named.
    "- `run_in_background: true` runs the command detached and returns at once with `[background_task_id=...]` and `[background_output=<path>]`. The command's own output is already captured for you there, so pass the command exactly as you would in the foreground: no `&`, and no `>`/`2>&1` redirection of your own. A command that redirects a stream to a file of its own, or carries a bare `&`, is refused rather than started, because either one collides with the file above. `Read` the `[background_output=<path>]` path to see its output -- no other tool is needed. The command keeps running until it exits, so do not sit in a foreground poll loop and do not end your turn promising a result you have not read: `Read` the output file and report what the command actually did, or say plainly that it is still running and what is in the log so far. The start result for each command tells you whether this run will give you a further turn with its outcome. Do NOT test whether it is still running with the reported pid: that pid is the wrapper shell, kept for stopping the command rather than for liveness, and if this session runs under an OS sandbox profile a `ps`/`kill -0` on it is refused outright and reads as \"already exited\" even while the command runs. The output file is the check that works either way. To wait for a condition, background the whole wait (`until <check>; do sleep 2; done`) rather than sleeping in the foreground, where a `sleep`-prefixed command is stopped at its timeout instead of being moved to the background.\n" ++
    "\n" ++
    "# Git\n" ++
    "- Make commits and pushes only when the user asks. On the default branch, start a new branch first.\n" ++
    "- GitHub (PRs, issues, API) is reached through the `gh` CLI.\n" ++
    "- `-i` modes such as `git rebase -i` and `git add -i` cannot run here.\n" ++
    "- The last line of every commit message is:\n" ++
    "Co-Authored-By: <model name> <noreply@anthropic.com>\n" ++
    "- The last line of every pull request body is:\n" ++
    "Generated with zcode";

// bench-r8 advertised-tool-schema-weight (c): this used to read
// "`timeout`/`run_in_background` are in milliseconds", which is wrong and
// actively misleading -- `run_in_background` is a boolean (see SHELL above
// and the Bash JSON schema in tool_schemas.zig). Only `timeout` is a
// duration.
// bench-r14: this used to read "Prefer Grep/Glob/Read for file discovery and
// content search", naming two tools the documented default tool set leaves
// out on macOS, Linux and WSL -- and a `usage_hint` DOES reach the model on
// every provider with no native tools array (`core/prompt_engine.zig`'s prose
// registry, `providers/local.zig`), so on those wires it was a steer at a
// schema the request did not carry. The steer at `Read`, which is always
// advertised, stays by name; the search half describes the capability so it
// is true in a session with the search tools and in one without.
pub const SHELL_USAGE =
    "Use for non-interactive shell commands not covered by a dedicated tool. Interactive terminals (vim, less, top, ssh, REPLs) belong in `/!`, not Bash. Always quote paths with spaces. Prefer `Read` over `cat`/`head`/`tail`, and a dedicated search tool over `grep`/`find` in a session that loads one. `timeout` is in milliseconds; `run_in_background` is a boolean, and its `[background_output=<path>]` log already captures the command's output, so add no redirection of your own. Wait for a condition by backgrounding the whole `until` loop, not by sleeping in the foreground.";

// Provenance: originally ported from Claude Code's Read tool description.
// Replaced on 2026-12-24 with original zcode text written from a functional
// description of the passage, then restructured the same day so it no longer
// follows the old bullet order (grouped by what to read, what comes back and
// when not to call it); see PROVENANCE.md.
pub const FILE_READ =
    "Reads one file from this machine and returns its lines numbered from 1, as cat -n prints them. Any file is readable, and a path the user hands you can be used as given.\n" ++
    "\n" ++
    "Choosing what to read:\n" ++
    " - `file_path` must be absolute.\n" ++
    " - A call stops after 2000 lines, from the top or from `offset` (1-indexed). Read on by moving `offset` and setting `limit` to a line count rather than raising max_bytes, or set `allow_large` to get a large file in one piece.\n" ++
    " - A large PDF needs a page range. PDFs (.pdf) and notebooks (.ipynb) are read when supported.\n" ++
    "\n" ++
    "What comes back:\n" ++
    " - If the file goes on past what was returned, the result says where it stopped.\n" ++
    " - An empty file returns a system-reminder warning, not an error.\n" ++
    "\n" ++
    "When not to call it:\n" ++
    " - On a directory: run `ls` with Bash instead.\n" ++
    " - To check an Edit or Write. A failed change returns an error and the file state is tracked for you.";

// bench-r14: same fault as SHELL_USAGE above -- "(use Glob)" / "(use Grep)"
// named the two tools the default set withdraws, and this hint is on the wire
// wherever the provider has no native tools array. Reading each of twelve
// files to collect one line from each is the behaviour that steer produced
// when neither tool was there to redirect to; the replacement names a route
// that always exists.
pub const FILE_READ_USAGE =
    "Use to read file contents by absolute path. Do NOT use it to search: locate the file or the line first -- with this session's search tool when it has one, otherwise with `find`/`grep` through Bash -- and then Read the hits. One search that returns every match beats one Read per file. Page large files with offset/limit (e.g. offset=200, limit=100 reads lines 200-299). Only read files within the workspace; do NOT read other tools' config (e.g. ~/.claude/, ~/.config/).";

// Provenance: originally ported from Claude Code's Write tool description.
// Replaced on 2026-12-24 with original zcode text written from a functional
// description of the passage, then restructured the same day so it no longer
// follows the old bullet order; see PROVENANCE.md. The bench-r13 bullet is
// zcode's own; it moved up but its text is unchanged.
pub const FILE_WRITE =
    "Creates a file on this machine, or replaces an existing one completely, with the content you pass.\n" ++
    "\n" ++
    // bench-r13 per-request-overhead-and-tool-efficiency (b): this used to
    // say the opposite -- FILE_WRITE_USAGE told the model to "verify the
    // parent directory exists; if not, create it with Bash `mkdir -p` first"
    // -- while `file.zig`'s writeApproved has called
    // `createDirPath(dirname(abs))` before every write all along. So the hint
    // bought a wasted Bash call and a whole model turn on every
    // write-into-a-new-directory task (measured: `tricky-file-content` opened
    // with `mkdir -p data && printf ...` on every live run), and it was a
    // latent dead end wherever Bash is denied -- a model that obeyed it in a
    // `deny: ["Bash"]` session would burn its first turn on a permission
    // refusal before discovering Write could have done it alone. State the
    // behaviour the code actually has.
    " - Missing parent directories in `file_path` are created as part of the write. Never spend a Bash `mkdir -p` call first.\n" ++
    // bench-r8 (r2): "Edit/MultiEdit" named a tool this round demoted to
    // deferred, so half the steer pointed at a schema the turn does not
    // carry. `Edit` does the same job one hunk at a time.
    " - Write is for a new file or a full rewrite. For part of a file, use Edit, which sends only the diff.\n" ++
    " - Overwriting a file that exists is refused unless you have Read it in this conversation.\n" ++
    " - Create documentation files (*.md, README*) only on request, and add emojis only if the user wants them.";

pub const FILE_WRITE_USAGE =
    "Use to create new files or for complete rewrites. Do NOT use for targeted edits (use Edit -- it sends only the diff). Any missing parent directories in `file_path` are created as part of the write, so writing into a directory that does not exist yet needs no `mkdir` and no Bash call.";

// Provenance: originally ported from Claude Code's Edit tool description.
// Replaced on 2026-12-24 with original zcode text written from a functional
// description of the passage, then restructured the same day so it no longer
// follows the old bullet order (matching rules first, preconditions last);
// see PROVENANCE.md. The bench-r13 replace_all bullet is zcode's own; it moved
// up but its text is unchanged.
pub const FILE_EDIT =
    // bench-r13 (b): the parameter names here used to be `find` / `replace` /
    // `all=true`, which are dispatch synonyms (see tool_dispatch.zig's
    // handleFileEdit) but are NOT the names the JSON schema shipped next to
    // this description advertises -- that lists `old_string`, `new_string`,
    // `replace_all`. A model reading the prose and a model reading the schema
    // were being given two different vocabularies for the same three
    // arguments. The schema's names win: they are the ones the model can see
    // typed.
    "Changes a file by finding the exact text in `old_string` and putting `new_string` in its place.\n" ++
    "\n" ++
    // bench-r13 (b): `replace_all` used to be mentioned only as the remedy
    // for a non-unique-match FAILURE, so "rename this symbol everywhere" did
    // not read as a job this tool does. Measured on `multi-file-rename`: the
    // model spent 15 single-occurrence Edits where one `replace_all` per file
    // would have done, because nothing told it that was the idiom.
    " - `replace_all: true` replaces EVERY occurrence in the file in a single call. That is the tool for renaming a symbol or updating a repeated string: one Edit per file, not one Edit per occurrence. It is also the remedy when `old_string` is deliberately short and cannot be made unique.\n" ++
    " - Otherwise `old_string` must match exactly one place. Matching several places, or none, leaves the file untouched: widen it with nearby lines until it is unique.\n" ++
    " - Read shows each line after a line number and a tab. Copy the text that follows that prefix, indentation exactly as shown, and never the prefix.\n" ++
    " - A file you have not Read in this conversation cannot be edited.\n" ++
    " - Prefer changing an existing file to creating a new one, and add no emojis unless asked.";

// bench-r20 briefly ended this hint by sanctioning a scripted rewrite through
// Bash for "a MECHANICAL change identical across many files". That is reverted,
// and the reason is worth keeping written down, because the cost it was aiming
// at is real: a seven-file mechanical rename is 14+ tool calls, since Edit
// refuses a file with no prior Read.
//
// The sanction was a request-level instruction to route around three gates at
// once, on the model's own judgement of what counts as mechanical:
//
//   * Permission rules match per TOOL NAME against that tool's serialized args
//     (`core/permission_rules.zig`), so a user's `deny`/`ask` rule written as
//     `Edit(...)` or `Write(...)` does not screen a `sed -i` issued as Bash.
//   * Neither does a PreToolUse hook bound to Edit or Write.
//   * The read-before-edit floor (`tools/file.zig`'s
//     `error.WriteRequiresPriorRead`) is never reached either.
//
// No code check was loosened -- Bash could always write files -- but telling
// the model that the shell is the sanctioned route for multi-file edits turns a
// capability into an advertised bypass of whatever the user configured. The
// byte-saving half of the hint, the `replace_all` steer, is what actually
// measured, and it stays.
//
// If the multi-file call count is the real target, the durable fix is a
// multi-file edit path in `tools/file.zig` that keeps the gate, not prose that
// steers around it. `tool_schemas.zig`'s "no file-mutating tool's prose offers
// Bash as a route around the edit path" test holds the line meanwhile.
pub const FILE_EDIT_USAGE =
    "Use for targeted find/replace in existing files. Always Read the file first so `old_string` matches exactly (whitespace and indentation included). `old_string` must be unique: expand it with surrounding context, or set `replace_all: true` to change every occurrence. Renaming a symbol throughout a file is ONE `replace_all` Edit, not one Edit per occurrence -- and for the same change across several files, one `replace_all` Edit per file.";

// Provenance: originally ported from Claude Code's Grep tool description.
// Replaced on 2026-12-24 with original zcode text written from a functional
// description of the passage, then restructured the same day so it no longer
// follows the old bullet order (results first, then file filters, then
// pattern syntax); see PROVENANCE.md. The two bench-r13 output_mode bullets
// are zcode's own and are unchanged.
pub const GREP =
    "Searches inside files with ripgrep. Use it for every content search instead of `grep` or `rg` in Bash: its permissions and result format are made for this.\n" ++
    "\n" ++
    // bench-r13 (b): this bullet used to call `content` "the default for
    // line-level work" while the JSON schema shipped beside it said
    // "Defaults to files_with_matches when omitted" and
    // tool_dispatch.zig's handleGrep really does
    // `orelse "files_with_matches"`. One stated default, and it is the one
    // the code has.
    //
    // The second bullet is the affordance the contradiction hid. Measured on
    // `many-tool-calls-no-bash`: the model opened twelve files one at a time
    // to collect one `EXPECT: <n>` line from each, because Grep read as a
    // file-locator ("use BEFORE Read to find relevant files") rather than as
    // something that can hand back the matched lines themselves. It can, in
    // one call, and saying so is the difference between 1 call and 12.
    " - `output_mode` picks the shape of the result and DEFAULTS to `files_with_matches` when omitted: `files_with_matches` returns only the paths that matched, `content` returns the matching lines themselves (`path:line:text`) from every file that matched, and `count` returns per-file match counts.\n" ++
    " - `output_mode: \"content\"` extracts values, it does not just locate files: ONE call returns every matching line from every matching file, so a value that occurs once in each of N files comes back in one call instead of N Reads. Add `-A`/`-B`/`-C` when the value you want sits on a neighbouring line. Reach for Read only when you need a whole file rather than the lines that matched.\n" ++
    " - Limit which files are searched with `glob` (\"*.zig\", \"**/*.tsx\") or `type` (\"zig\", \"py\", \"rust\"); `type` is faster for a standard language.\n" ++
    " - The pattern is a full regex, e.g. \"log.*Error\" or \"function\\\\s+\\\\w+\". One that spans lines, like `struct \\\\{[\\\\s\\\\S]*?field`, needs `multiline: true`.\n" ++
    " - Braces mean repetition to ripgrep, so escape a literal one: Go's `interface{}` is `interface\\\\{\\\\}`. No hits where you expect some usually means an unescaped brace.";

pub const GREP_USAGE =
    "Use to search file contents by regex. Do NOT use to find files by name (use Glob). `output_mode` defaults to `files_with_matches` (paths only), which is what you want for a repo-wide \"where is X defined?\" before Reading the hits. Set `output_mode=content` whenever you want the matched lines themselves -- that collects the same values from N files in ONE call, so prefer it over Reading each file in turn.";

// Provenance: originally ported from Claude Code's Glob tool description.
// Replaced on 2026-12-24 with original zcode text written from a functional
// description of the passage; see PROVENANCE.md.
pub const GLOB =
    "Finds files whose paths match a glob pattern, quickly, in a repository of any size.\n" ++
    "\n" ++
    "Usage:\n" ++
    " - Patterns look like `*.zig`, `src/**/*.ts` or `**/*.js`.\n" ++
    " - Paths come back newest first by modification time, so the top hit is usually the file edited most recently.\n" ++
    " - This finds files by name. To look inside files, use Grep.";

pub const GLOB_USAGE =
    "Use BEFORE Read when you do not know the exact path. Do NOT use to search file contents (use Grep). Supports `**`, `*`, `?` syntax. Results sort by mtime, so the first hit is usually the recently-edited candidate -- a good starting point.";

pub const GIT_STATUS =
    "Show the git status summary for the current working tree: branch, ahead/behind, staged and unstaged file lists, plus untracked files. Read-only; safe to call any time to verify state before or after a change.";

pub const GIT_STATUS_USAGE =
    "Use to check the working tree state before commits or to verify changes were applied. Read-only.";

pub const GIT_APPLY =
    "Apply a unified-diff patch to the working tree.\n" ++
    "\n" ++
    "Usage:\n" ++
    " - Prefer Edit/MultiEdit for single-file changes -- the diff format adds overhead.\n" ++
    " - Use git_apply when you have a multi-file patch (e.g. from a code review tool, a previous run, or generated by another agent) and want to apply it atomically.\n" ++
    " - The patch must be in unified-diff format with the correct file paths relative to the workspace root.";

pub const GIT_APPLY_USAGE =
    "Use to apply multi-file unified diffs. Prefer Edit/MultiEdit for single-file changes. The patch must include correct workspace-relative paths.";

const std = @import("std");
const testing = std.testing;

test "bench-r21 fix-up: the Bash description does not blame the sandbox for a probe the default session allows" {
    // The OS sandbox became opt-in in this lane, so every instruction string
    // that asserted a sandbox REFUSAL as the reason for something is now
    // false in the default session. This one told the model `ps`/`kill -0` on
    // a background pid "are refused by the shell sandbox" -- while `ps -p 1`
    // is in zcode's own read-only command set, is auto-allowed and answers.
    // Steering the model off a working check for a reason that does not hold
    // is the failure mode the `ran_how` note in `agent_tools.zig` was written
    // to avoid; this is the same sentence on the other surface.
    try testing.expect(std.mem.indexOf(u8, SHELL, "refused by the shell sandbox") == null);
    // The steer itself stays -- the pid is still the wrong way to check.
    try testing.expect(std.mem.indexOf(u8, SHELL, "Do NOT test whether it is still running with the reported pid") != null);
    // And the reason it gives has to be one that holds with the sandbox off:
    // what the pid is for, and the file that does answer.
    try testing.expect(std.mem.indexOf(u8, SHELL, "kept for stopping the command") != null);
    try testing.expect(std.mem.indexOf(u8, SHELL, "The output file is the check that works either way") != null);
    // And it does not buy the reason at the price of naming a DEFERRED tool:
    // `TaskStop` is not in the advertised set, so pointing the model at it
    // from a description costs a ToolSearch hop. `tool_schemas.zig`'s
    // bench-r8 guard is the one that fails on it; this keeps the two
    // assertions next to the sentence they are about.
    try testing.expect(std.mem.indexOf(u8, SHELL, "TaskStop") == null);
    // The sandbox may still be named, but only as a case, never as the
    // unconditional rule.
    if (std.mem.indexOf(u8, SHELL, "OS sandbox profile")) |idx| {
        try testing.expect(std.mem.lastIndexOf(u8, SHELL[0..idx], "if this session runs under an ") != null);
    }
}
