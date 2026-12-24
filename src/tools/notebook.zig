const std = @import("std");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const rng = @import("../core/rng.zig");
const helpers = @import("helpers.zig");
const file_tool = @import("file.zig");

/// Jupyter notebook edit modes. Ports the `edit_mode` field from
/// claude-code-main/src/tools/NotebookEditTool/NotebookEditTool.ts.
///
///   append   -- add a new cell at the end of the notebook.
///               cell_number is ignored. Back compat with the
///               old single-mode signature.
///   replace  -- the default: replace the cell at cell_number
///               with the new source, clearing its outputs.
///   insert   -- insert a new cell AFTER the cell cell_number
///               names, pushing the cells after it down.
///   delete   -- delete the cell at cell_number.
pub const EditMode = enum {
    append,
    replace,
    insert,
    delete,

    /// The documented default is `replace` -- overwrite the named cell's
    /// source -- not `append`.
    ///
    /// zcode defaulted to `append`, which is the one mode that ignores the
    /// cell target entirely, so `NotebookEdit(cell_id, new_source)` with no
    /// `edit_mode` quietly added a cell at the end and left the cell the
    /// caller meant to rewrite untouched, outputs and execution count and
    /// all. The call reported success, so nothing pointed at the mistake.
    pub const default: EditMode = .replace;

    /// Resolve an `edit_mode` argument.
    ///
    /// A missing or blank value takes `default`. An unrecognised value is
    /// `null`, NOT the default: with a destructive default, silently
    /// accepting `edit_mode="apend"` would overwrite the named cell --
    /// dropping its outputs and execution count -- for what is plainly a
    /// typo. The caller turns `null` into a diagnostic and writes nothing.
    pub fn parse(raw: ?[]const u8) ?EditMode {
        const name = raw orelse return default;
        const trimmed = std.mem.trim(u8, name, " \t\r\n");
        if (trimmed.len == 0) return default;
        if (std.ascii.eqlIgnoreCase(trimmed, "replace")) return .replace;
        if (std.ascii.eqlIgnoreCase(trimmed, "insert")) return .insert;
        if (std.ascii.eqlIgnoreCase(trimmed, "delete")) return .delete;
        if (std.ascii.eqlIgnoreCase(trimmed, "remove")) return .delete;
        if (std.ascii.eqlIgnoreCase(trimmed, "append")) return .append;
        if (std.ascii.eqlIgnoreCase(trimmed, "add")) return .append;
        return null;
    }

    /// The accepted spellings, for the refusal message.
    pub const accepted_spellings = "replace, insert, delete (or remove), append (or add)";

    /// Does this mode REQUIRE an explicit `cell_type`?
    ///
    /// Documented (NotebookEdit tool behavior): "`insert`: add a new cell
    /// after the target. With no `cell_id`, the new cell goes at the start of
    /// the notebook. Requires `cell_type` set to `code` or `markdown`." Only
    /// `insert` carries that sentence, and for a reason: an inserted cell has
    /// no previous type to inherit, so a tool that guesses writes a cell the
    /// caller did not ask for. `replace` has one to inherit (the overwritten
    /// cell's own type, which `applyIndexedEdit` carries over), `delete`
    /// builds no cell at all, and `append` is zcode's own fifth wheel with no
    /// documented contract -- so none of the three require it.
    pub fn requiresCellType(self: EditMode) bool {
        return self == .insert;
    }
};

/// The two cell types nbformat defines for a cell this tool creates, and the
/// two the docs name: "Requires `cell_type` set to `code` or `markdown`".
///
/// `raw` empty means the caller passed none. A value that is neither is
/// REFUSED rather than coerced: `buildNotebookCellJson` treats anything that
/// is not `markdown` as code, so a typo like `cell_type: "mardown"` used to
/// write a code cell holding prose -- a cell no Jupyter front end renders as
/// the caller intended, and one nothing in the result pointed at.
pub fn isKnownCellType(raw: []const u8) bool {
    return std.mem.eql(u8, raw, "code") or std.mem.eql(u8, raw, "markdown");
}

/// Which cell an edit targets.
///
/// zcode's own `cell_number` has always been a 0-based position, while
/// `cell_id` in the reference schema is the notebook's OWN cell
/// identifier -- the nbformat 4.5 `id` string. Both spellings arrive in
/// the same argument slot, so the target is kept as a tagged value and
/// resolved against the notebook instead of being forced through
/// `parseUsize(..., 0)`, which turned `cell_id:"bbb222"` into "cell 0"
/// and destroyed an unrelated cell while reporting success.
pub const CellTarget = union(enum) {
    /// No cell_number / cell_id was supplied at all. A destructive mode
    /// refuses rather than guessing a position.
    unspecified,
    /// A 0-based cell position.
    index: usize,
    /// An nbformat cell identifier, looked up against each cell's `id`.
    id: []const u8,

    /// Classify a raw argument value. Anything that parses as a
    /// non-negative integer is a position; any other non-empty text is
    /// treated as a cell identifier.
    pub fn parse(raw: ?[]const u8) CellTarget {
        const text = std.mem.trim(u8, raw orelse return .unspecified, " \t\r\n");
        if (text.len == 0) return .unspecified;
        if (std.fmt.parseInt(usize, text, 10)) |n| {
            return .{ .index = n };
        } else |_| {}
        return .{ .id = text };
    }
};

/// Back-compat entry point: append-only signature for callers that
/// haven't been updated to pass cell_number / edit_mode. Equivalent
/// to `notebookEditAt(..., target=.{ .index = 0 }, edit_mode=.append)`.
pub fn notebookEdit(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    notebook_path: []const u8,
    source: []const u8,
    cell_type: []const u8,
) ![]u8 {
    return notebookEditAt(allocator, cwd, notebook_path, source, cell_type, .{ .index = 0 }, .append);
}

/// Outcome of one cell-level edit attempt.
///
/// Both edit helpers used to return a plain `![]u8` that was *either* the
/// new notebook bytes or a human-readable diagnostic, and `notebookEditAt`
/// renamed that payload over the user's file in both cases. So an
/// unparseable notebook (one truncated byte from a crashed kernel) became a
/// one-cell stub, and the very common `cell_number N is out of range`
/// message was written verbatim over a 300-cell notebook -- both reported
/// as `notebook updated: X`. Splitting the two cases into distinct tags
/// makes that unrepresentable: only `.ok` is ever written to disk.
const EditOutcome = union(enum) {
    /// Complete replacement contents for the notebook file. Produced only
    /// by a successful edit of successfully-parsed input.
    ok: []u8,
    /// Human-readable diagnostic. Nothing is written when this is set; the
    /// file on disk stays byte-identical.
    failure: []u8,
};

/// Build a `.failure` outcome. Keeps the message style of the other
/// notebook error paths ("notebook edit failed: ...").
fn editFailure(
    allocator: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) !EditOutcome {
    return .{ .failure = try std.fmt.allocPrint(allocator, fmt, args) };
}

/// Full-featured notebook editor. Dispatches to the byte-splicing
/// append path for .append (preserves existing formatting from
/// nbformat/jupyter) and to a reserialize path for replace/insert/
/// delete (which need cell-level surgery that's awkward to do with
/// raw-byte splicing).
fn writeNotebookAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    var nonce: [8]u8 = undefined;
    rng.bytes(&nonce);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{x}{x}{x}{x}{x}{x}{x}{x}", .{
        target, nonce[0], nonce[1], nonce[2], nonce[3], nonce[4], nonce[5], nonce[6], nonce[7],
    });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
        file.sync(rt.io) catch {};
    }
    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

pub fn notebookEditAt(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    notebook_path: []const u8,
    source: []const u8,
    cell_type: []const u8,
    target: CellTarget,
    edit_mode: EditMode,
) ![]u8 {
    // `cell_type` validation runs FIRST, before the path is even resolved:
    // every arm of it refuses, and a refusal must leave the notebook byte for
    // byte as it was.
    //
    // An empty `cell_type` means the argument was absent. `insert` requires
    // it (see `EditMode.requiresCellType`); a value that is present but is
    // neither `code` nor `markdown` is refused for every mode, because the
    // cell builder reads anything-but-markdown as code and would otherwise
    // write a code cell for `cell_type: "mardown"` and report success.
    if (!isKnownCellType(cell_type)) {
        if (cell_type.len > 0) {
            return std.fmt.allocPrint(
                allocator,
                "notebook edit failed: cell_type '{s}' is not a cell type -- pass `code` or `markdown`. Nothing was written to '{s}'.",
                .{ cell_type, notebook_path },
            );
        }
        if (edit_mode.requiresCellType()) {
            return std.fmt.allocPrint(
                allocator,
                "notebook edit failed: edit_mode '{s}' requires cell_type set to `code` or `markdown` -- a new cell has no previous type to inherit, so this tool will not guess one. Nothing was written to '{s}'.",
                .{ @tagName(edit_mode), notebook_path },
            );
        }
    }

    const abs = try helpers.normalizePath(allocator, cwd, notebook_path);
    defer allocator.free(abs);

    // Same device guard the Write / Edit / MultiEdit tools use
    // (passes 86-87). A model that called NotebookEdit('/dev/zero')
    // would otherwise read until our 2 MiB cap, then write a regular
    // .ipynb-shaped file in place of the device entry.
    if (file_tool.isBlockedDevicePath(notebook_path) or
        file_tool.isBlockedDevicePath(abs))
    {
        return std.fmt.allocPrint(
            allocator,
            "error: cannot edit '{s}': this device file would block, produce infinite output, or be replaced by the rename.",
            .{notebook_path},
        );
    }
    {
        // Kernel-authoritative stat check; allows /dev/null which is
        // pointless to edit but legal by convention.
        const st = std.Io.Dir.cwd().statFile(rt.io, abs, .{}) catch null;
        if (st) |s| {
            if ((s.kind == .character_device or s.kind == .block_device) and
                !std.mem.eql(u8, abs, "/dev/null"))
            {
                return std.fmt.allocPrint(
                    allocator,
                    "error: cannot edit '{s}': writing to a device file is refused.",
                    .{notebook_path},
                );
            }
        }
    }

    // The same two file-state guards Write / Edit / MultiEdit apply, and for
    // the same documented reason -- "To keep Edit, Write, and NotebookEdit
    // from overwriting read-only files in a Perforce workspace ..." and
    // "NotebookEdit refuses to change some non-UTF-8 files, such as a
    // Windows-1252 notebook." Both refuse before anything is created, so the
    // notebook (and its directory) is left exactly as it was.
    if (try file_tool.perforceReadOnlyRefusal(allocator, notebook_path, abs)) |msg| return msg;
    if (try file_tool.encodingRefusal(allocator, notebook_path, abs)) |msg| return msg;

    const dir_path = std.fs.path.dirname(abs) orelse cwd;
    std.Io.Dir.cwd().createDirPath(rt.io, dir_path) catch |err| {
        std.log.warn("notebook: failed to create dir: {s}", .{@errorName(err)});
    };

    const maybe_existing = std.Io.Dir.cwd().readFileAlloc(rt.io, abs, allocator, .limited(2 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (maybe_existing) |existing| allocator.free(existing);

    const cell_json = try buildNotebookCellJson(allocator, source, cell_type);
    defer allocator.free(cell_json);

    // An existing file with nothing in it (0 bytes, or only whitespace)
    // has no content to lose, so it is treated exactly like a missing file
    // and gets a fresh notebook. Anything holding real bytes is a file we
    // must never replace with a stub -- see `EditOutcome`.
    const existing_notebook: ?[]const u8 = blk: {
        const bytes = maybe_existing orelse break :blk null;
        if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) break :blk null;
        break :blk bytes;
    };

    // Resolve the caller's cell target to a concrete 0-based position
    // BEFORE anything is written. A destructive mode with no usable
    // target is refused outright: the old code ran the target through
    // `parseUsize(..., 0)`, so an nbformat `cell_id` string -- which is
    // what a model following the reference schema sends -- silently
    // became "cell 0" and overwrote an unrelated cell.
    const cell_number: usize = switch (edit_mode) {
        // append ignores the target entirely.
        .append => 0,
        .replace, .insert, .delete => switch (target) {
            .index => |n| n,
            .unspecified => return std.fmt.allocPrint(
                allocator,
                "notebook edit failed: {s} needs an explicit target -- pass cell_number (0-indexed) or cell_id (the cell's nbformat `id`). Refusing to guess cell 0.",
                .{@tagName(edit_mode)},
            ),
            .id => |wanted| id_blk: {
                const existing = existing_notebook orelse break :id_blk 0; // handled below
                if (try resolveCellId(allocator, existing, wanted)) |idx| break :id_blk idx;
                const available = try listCellIds(allocator, existing);
                defer allocator.free(available);
                return std.fmt.allocPrint(
                    allocator,
                    "notebook edit failed: no cell with id '{s}' in '{s}'. Available cell ids: {s}",
                    .{ wanted, notebook_path, available },
                );
            },
        },
    };

    // For append mode, stick with the existing byte-splicing path
    // so we preserve nbformat's formatting. For the other modes we
    // need cell-level surgery that's easier with a full parse.
    const outcome: EditOutcome = blk: {
        switch (edit_mode) {
            .append => {
                if (existing_notebook) |existing| {
                    break :blk try appendNotebookCell(allocator, existing, cell_json);
                }
                break :blk .{ .ok = try createNotebookJson(allocator, cell_json) };
            },
            .replace, .insert, .delete => {
                if (existing_notebook) |existing| {
                    break :blk try applyIndexedEdit(allocator, existing, source, cell_type, cell_number, edit_mode);
                }
                // A cell id can never resolve against a file that does not
                // exist, so this is a hard failure for every mode -- not
                // even `insert` may invent a fresh notebook from it.
                if (target == .id) {
                    break :blk try editFailure(
                        allocator,
                        "notebook edit failed: cannot {s} cell id '{s}' in '{s}' -- file does not exist",
                        .{ @tagName(edit_mode), target.id, notebook_path },
                    );
                }
                // No existing notebook. replace on a missing file is
                // nonsense (no cell at that index); insert at 0 and
                // delete at 0 are both satisfied by "the file now
                // has one cell" or "the file now has zero cells".
                if (edit_mode == .replace or edit_mode == .delete) {
                    break :blk try editFailure(
                        allocator,
                        "notebook edit failed: cannot {s} cell {d} in '{s}' -- file does not exist",
                        .{ @tagName(edit_mode), cell_number, notebook_path },
                    );
                }
                // insert at any index into an empty notebook = single-cell notebook
                break :blk .{ .ok = try createNotebookJson(allocator, cell_json) };
            },
        }
    };

    const final_json = switch (outcome) {
        // The edit failed. Return the diagnostic and touch nothing: the
        // notebook on disk is still exactly the bytes we read.
        .failure => |message| return message,
        .ok => |bytes| bytes,
    };
    defer allocator.free(final_json);

    // Atomic write: a SIGINT in the truncate->writeAll window would
    // leave the .ipynb file at 0 bytes (or a partial JSON), and
    // every notebook reader rejects that as a parse error. Stage
    // into a sibling .tmp.<hex-nonce>, fsync, rename. Same pattern
    // as the atomic-write sweep (passes 64-70).
    try writeNotebookAtomic(allocator, abs, final_json);

    return switch (edit_mode) {
        .append => std.fmt.allocPrint(allocator, "notebook updated: {s} (appended cell)", .{notebook_path}),
        .replace => std.fmt.allocPrint(allocator, "notebook updated: {s} (replaced cell {d})", .{ notebook_path, cell_number }),
        .insert => std.fmt.allocPrint(allocator, "notebook updated: {s} (inserted cell after cell {d})", .{ notebook_path, cell_number }),
        .delete => std.fmt.allocPrint(allocator, "notebook updated: {s} (deleted cell {d})", .{ notebook_path, cell_number }),
    };
}

/// Find the 0-based position of the cell whose nbformat `id` equals
/// `wanted`, or null when no cell carries that id (including when the
/// notebook does not parse -- the caller then refuses, and the
/// re-serialize path reports the parse failure in its own words).
fn resolveCellId(allocator: std.mem.Allocator, notebook: []const u8, wanted: []const u8) !?usize {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, notebook, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const cells = parsed.value.object.get("cells") orelse return null;
    if (cells != .array) return null;
    for (cells.array.items, 0..) |cell, idx| {
        if (cell != .object) continue;
        const id_value = cell.object.get("id") orelse continue;
        if (id_value != .string) continue;
        if (std.mem.eql(u8, id_value.string, wanted)) return idx;
    }
    return null;
}

/// Comma-separated list of the notebook's cell ids, for the
/// "no such cell id" diagnostic. A cell without an id is listed as
/// `<index N: no id>` so the model can fall back to cell_number.
fn listCellIds(allocator: std.mem.Allocator, notebook: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, notebook, .{}) catch {
        try out.writer().writeAll("(the notebook does not parse as JSON)");
        return out.toOwnedSlice();
    };
    defer parsed.deinit();

    const cells: ?std.json.Value = if (parsed.value == .object) parsed.value.object.get("cells") else null;
    if (cells == null or cells.? != .array or cells.?.array.items.len == 0) {
        try out.writer().writeAll("(none)");
        return out.toOwnedSlice();
    }

    for (cells.?.array.items, 0..) |cell, idx| {
        if (idx > 0) try out.writer().writeAll(", ");
        const id_value: ?std.json.Value = if (cell == .object) cell.object.get("id") else null;
        if (id_value != null and id_value.? == .string) {
            try out.writer().print("{s}", .{id_value.?.string});
        } else {
            try out.writer().print("<index {d}: no id>", .{idx});
        }
    }
    return out.toOwnedSlice();
}

/// Re-serialize path for replace/insert/delete. Parses the full
/// notebook, manipulates the cells array by index, and emits a
/// fresh JSON document. Some original formatting is lost but the
/// nbformat structure is preserved -- Jupyter reads the fields,
/// not the whitespace.
fn applyIndexedEdit(
    allocator: std.mem.Allocator,
    notebook: []const u8,
    source: []const u8,
    cell_type: []const u8,
    cell_number: usize,
    edit_mode: EditMode,
) !EditOutcome {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, notebook, .{}) catch {
        return editFailure(
            allocator,
            "notebook edit failed: existing file is not valid JSON. Read the file and fix it manually before editing.",
            .{},
        );
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return editFailure(
            allocator,
            "notebook edit failed: root value is not an object -- does not look like a Jupyter notebook.",
            .{},
        );
    }
    var root = &parsed.value.object;

    const cells_value = root.get("cells") orelse {
        return editFailure(
            allocator,
            "notebook edit failed: existing file has no `cells` array.",
            .{},
        );
    };
    if (cells_value != .array) {
        return editFailure(
            allocator,
            "notebook edit failed: `cells` is not an array.",
            .{},
        );
    }
    const existing_cells = cells_value.array.items;

    // Bounds checking mirrors the reference behavior: replace/delete
    // require the index to exist; insert accepts one past the end
    // (so `insert at len` appends).
    switch (edit_mode) {
        .replace, .delete => {
            if (cell_number >= existing_cells.len) {
                return editFailure(
                    allocator,
                    "notebook edit failed: cell_number {d} is out of range (notebook has {d} cells, valid indices are 0..{d})",
                    .{ cell_number, existing_cells.len, if (existing_cells.len == 0) @as(usize, 0) else existing_cells.len - 1 },
                );
            }
        },
        .insert => {
            if (cell_number > existing_cells.len) {
                return editFailure(
                    allocator,
                    "notebook edit failed: cell_number {d} is out of range for insert (valid inserts are 0..{d}, where {d} appends)",
                    .{ cell_number, existing_cells.len, existing_cells.len },
                );
            }
        },
        .append => unreachable,
    }

    // A `replace` that named no `cell_type` keeps the overwritten cell's own
    // type. Falling through to the code-cell default instead silently
    // converted a markdown cell into a code cell holding prose, on an edit
    // whose whole job was to change the SOURCE -- and the `cell_type` the
    // docs require is required of `insert`, not of `replace`, precisely
    // because a replace has a type to inherit. Resolved before the cell is
    // built, so the cell gets the right SHAPE too (a markdown cell carries no
    // `execution_count` or `outputs`), not just the right `cell_type` string.
    const effective_cell_type: []const u8 = blk: {
        if (cell_type.len > 0) break :blk cell_type;
        if (edit_mode == .replace and cell_number < existing_cells.len) {
            const target = existing_cells[cell_number];
            if (target == .object) {
                if (target.object.get("cell_type")) |value| {
                    if (value == .string and std.mem.eql(u8, value.string, "markdown")) {
                        break :blk "markdown";
                    }
                }
            }
        }
        break :blk "code";
    };

    // Build the new cell if we need one.
    var new_cell_parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (new_cell_parsed) |*p| p.deinit();
    const new_cell: ?std.json.Value = blk: {
        if (edit_mode == .delete) break :blk null;
        const cell_bytes = try buildNotebookCellJson(allocator, source, effective_cell_type);
        defer allocator.free(cell_bytes);
        // Drop leading whitespace so parseFromSlice accepts our
        // prettified payload.
        const trimmed = std.mem.trimStart(u8, cell_bytes, " \t\r\n");
        new_cell_parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{});
        break :blk new_cell_parsed.?.value;
    };

    // Compose the new cells array.
    var next_cells = std.array_list.Managed(std.json.Value).init(allocator);
    defer next_cells.deinit();
    try next_cells.ensureTotalCapacity(existing_cells.len + 1);

    switch (edit_mode) {
        .replace => {
            for (existing_cells, 0..) |cell, idx| {
                if (idx == cell_number) {
                    // nbformat_minor >= 5 REQUIRES an `id` on every cell, and
                    // the cell's metadata (tags, collapsed state, slide
                    // settings) describes the cell, not the source text we
                    // are swapping in. Emitting a fresh cell dropped both and
                    // left the notebook invalid for nbformat 4.5 readers, so
                    // carry them over from the cell being overwritten.
                    //
                    // The put() goes through new_cell_parsed's OWN arena --
                    // that is the allocator that allocated this map's
                    // storage -- and the pointer form avoids the stale
                    // entries pointer a value copy would keep after a
                    // reallocation.
                    if (cell == .object) {
                        const cell_arena = new_cell_parsed.?.arena.allocator();
                        const replacement = &new_cell_parsed.?.value.object;
                        if (cell.object.get("id")) |id_value| {
                            try replacement.put(cell_arena, "id", id_value);
                        }
                        if (cell.object.get("metadata")) |metadata_value| {
                            try replacement.put(cell_arena, "metadata", metadata_value);
                        }
                    }
                    try next_cells.append(new_cell_parsed.?.value);
                } else {
                    try next_cells.append(cell);
                }
            }
        },
        .insert => {
            // Documented behaviour: insert adds a new cell AFTER the
            // target. The old loop put it before, so
            // `insert(cell_id="cell-two")` landed the new cell between
            // cell-one and cell-two -- the wrong side of the cell the model
            // named, and silently so, because the result line only said
            // "inserted cell at N".
            //
            // `cell_number == existing_cells.len` still means "append",
            // which is what the bounds check above admits one past the end
            // for; a target inside the notebook inserts at `cell_number + 1`.
            for (existing_cells, 0..) |cell, idx| {
                try next_cells.append(cell);
                if (idx == cell_number) try next_cells.append(new_cell.?);
            }
            if (cell_number >= existing_cells.len) {
                try next_cells.append(new_cell.?);
            }
        },
        .delete => {
            for (existing_cells, 0..) |cell, idx| {
                if (idx == cell_number) continue;
                try next_cells.append(cell);
            }
        },
        .append => unreachable,
    }

    // Replace the root object's `cells` entry with our rebuilt
    // array and re-serialize.
    const next_array_value = std.json.Value{ .array = std.json.Array.fromOwnedSlice(allocator, try next_cells.toOwnedSlice()) };
    var next_array_mut = next_array_value;
    defer next_array_mut.array.deinit();

    // Use the parsed arena allocator so we don't try to free arena-managed
    // entry bytes with the test allocator (caused 'Invalid free' in 0.16).
    try root.put(parsed.arena.allocator(), "cells", next_array_value);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try out.writer().print("{f}", .{std.json.fmt(parsed.value, .{ .whitespace = .indent_2 })});
    try out.append('\n');
    return .{ .ok = try out.toOwnedSlice() };
}

fn appendNotebookCell(allocator: std.mem.Allocator, notebook: []const u8, cell_json: []const u8) !EditOutcome {
    // Parse the existing notebook via std.json rather than scanning for a
    // literal "cells" substring. The previous implementation could match
    // an earlier unescaped "cells" value embedded in notebook metadata
    // (e.g. `{"kernelspec":{"name":"cells"}}` appearing before the real
    // cells key) and corrupt the file by splicing into the wrong array.
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, notebook, .{}) catch {
        // A notebook that does not parse -- one truncated byte from a
        // crashed kernel is enough -- is NOT an invitation to replace it
        // with a fresh one-cell notebook. That silently destroyed every
        // cell in the file and still reported success. Refuse instead and
        // leave the bytes alone so the user can repair them.
        return editFailure(
            allocator,
            "notebook edit failed: existing file is not valid JSON. Read the file and fix it manually before editing.",
            .{},
        );
    };
    defer parsed.deinit();

    // Same reasoning as the parse failure above: a file that is not shaped
    // like a notebook is some other file the user cares about, and
    // overwriting it with a one-cell stub is data loss, not a fallback.
    if (parsed.value != .object) {
        return editFailure(
            allocator,
            "notebook edit failed: root value is not an object -- does not look like a Jupyter notebook.",
            .{},
        );
    }
    const root = parsed.value.object;
    const cells_value = root.get("cells") orelse return editFailure(
        allocator,
        "notebook edit failed: existing file has no `cells` array -- does not look like a Jupyter notebook.",
        .{},
    );
    if (cells_value != .array) return editFailure(
        allocator,
        "notebook edit failed: `cells` is not an array.",
        .{},
    );
    const cells = cells_value.array;

    // Locate the real `cells` key in the raw bytes so we can splice the new
    // cell in without fully re-serializing the notebook (which would drop
    // formatting that tools like nbformat produce). We use the parser only
    // to tell us whether the array exists and whether it is empty.
    const key_idx = findTopLevelKey(notebook, "cells") orelse return editFailure(
        allocator,
        "notebook edit failed: could not locate the `cells` array in the raw file bytes.",
        .{},
    );
    const array_start = std.mem.indexOfScalarPos(u8, notebook, key_idx, '[') orelse return editFailure(
        allocator,
        "notebook edit failed: could not locate the start of the `cells` array in the raw file bytes.",
        .{},
    );
    const array_end = helpers.findMatchingBracket(notebook, array_start, '[', ']') orelse return editFailure(
        allocator,
        "notebook edit failed: the `cells` array is unterminated in the raw file bytes.",
        .{},
    );

    const has_cells = cells.items.len > 0;

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try out.appendSlice(notebook[0..array_end]);
    if (has_cells) try w.writeAll(",\n") else try w.writeAll("\n");
    try out.appendSlice(cell_json);
    try w.writeAll("\n");
    try out.appendSlice(notebook[array_end..]);
    const spliced = try out.toOwnedSlice();
    errdefer allocator.free(spliced);

    // Post-splice guard: the scanner above works on raw text, so a
    // top-level decoy (`{"note":"cells","x":[1],"cells":[]}`) could in
    // principle point it at the wrong `[`. Re-parse and require exactly one
    // more cell than we started with -- the caller renames this payload over
    // the user's notebook, so it must be a notebook we actually appended to.
    if (!hasCellCount(allocator, spliced, cells.items.len + 1)) {
        // Build the failure first: freeing `spliced` and then failing to
        // allocate the message let the errdefer above free it again.
        const failure = try editFailure(
            allocator,
            "notebook edit failed: internal consistency check failed (the new cell did not land in the `cells` array). Nothing was written.",
            .{},
        );
        allocator.free(spliced);
        return failure;
    }
    return .{ .ok = spliced };
}

/// Re-parse `notebook` and report whether its top-level `cells` array holds
/// exactly `expected` entries. Any parse or shape problem answers `false`,
/// which the caller treats as "do not write this".
fn hasCellCount(allocator: std.mem.Allocator, notebook: []const u8, expected: usize) bool {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, notebook, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const cells = parsed.value.object.get("cells") orelse return false;
    if (cells != .array) return false;
    return cells.array.items.len == expected;
}

/// Return the byte offset of the top-level JSON object key `name` within
/// `notebook`, walking past string values and nested objects/arrays so we
/// do not match a `"name"` that appears as a value or inside metadata.
fn findTopLevelKey(notebook: []const u8, name: []const u8) ?usize {
    var i: usize = 0;
    // Skip leading whitespace and find the opening brace of the root object.
    while (i < notebook.len and std.ascii.isWhitespace(notebook[i])) : (i += 1) {}
    if (i >= notebook.len or notebook[i] != '{') return null;
    i += 1;

    var depth: usize = 0;
    var in_string = false;
    while (i < notebook.len) : (i += 1) {
        const ch = notebook[i];
        if (in_string) {
            if (ch == '\\' and i + 1 < notebook.len) {
                i += 1;
                continue;
            }
            if (ch == '"') in_string = false;
            continue;
        }
        switch (ch) {
            '"' => {
                if (depth == 0) {
                    // Potential top-level key start. Find the closing quote.
                    const key_start = i + 1;
                    var j = key_start;
                    while (j < notebook.len) : (j += 1) {
                        if (notebook[j] == '\\' and j + 1 < notebook.len) {
                            j += 1;
                            continue;
                        }
                        if (notebook[j] == '"') break;
                    }
                    if (j >= notebook.len) return null;
                    if (std.mem.eql(u8, notebook[key_start..j], name)) {
                        return i;
                    }
                    i = j; // advance past the key string
                    continue;
                }
                in_string = true;
            },
            '{', '[' => depth += 1,
            '}', ']' => {
                if (depth == 0) return null; // end of root object
                depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

fn createNotebookJson(allocator: std.mem.Allocator, cell_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\n  \"cells\": [\n{s}\n  ],\n  \"metadata\": {{}},\n  \"nbformat\": 4,\n  \"nbformat_minor\": 5\n}}\n",
        .{cell_json},
    );
}

/// A fresh nbformat 4.5 cell id: 8 hex characters, well inside the spec's
/// 1-64 characters of `[a-zA-Z0-9-_]`.
///
/// nbformat_minor >= 5 REQUIRES an `id` on every cell, and a cell built here
/// had none at all -- so an appended or inserted cell left the notebook
/// invalid for a 4.5 reader, and the docs' "the new cell gets a generated
/// id" was simply not true of zcode. The replace path carries the
/// overwritten cell's id across instead, so it never sees this one.
fn generateCellId(buf: *[8]u8) []const u8 {
    var raw: [4]u8 = undefined;
    rng.bytes(&raw);
    const hex = "0123456789abcdef";
    for (raw, 0..) |byte, i| {
        buf[i * 2] = hex[byte >> 4];
        buf[i * 2 + 1] = hex[byte & 0x0f];
    }
    return buf[0..];
}

/// Render one nbformat cell. `cell_type` is `markdown` for a markdown cell
/// and anything else -- including the empty string a caller that passed no
/// `cell_type` arrives with -- for a code cell. `notebookEditAt` has already
/// refused a `cell_type` that is neither spelling, and refused an absent one
/// for the mode that requires it, so "anything else" reaching here is only
/// ever `code` or the absent-and-allowed case.
fn buildNotebookCellJson(allocator: std.mem.Allocator, source: []const u8, cell_type: []const u8) ![]u8 {
    const src_json = try buildNotebookSourceArray(allocator, source);
    defer allocator.free(src_json);

    var id_buf: [8]u8 = undefined;
    const cell_id = generateCellId(&id_buf);

    if (std.mem.eql(u8, cell_type, "markdown")) {
        return std.fmt.allocPrint(
            allocator,
            "    {{\"cell_type\":\"markdown\",\"id\":\"{s}\",\"metadata\":{{}},\"source\":{s}}}",
            .{ cell_id, src_json },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "    {{\"cell_type\":\"code\",\"id\":\"{s}\",\"execution_count\":null,\"metadata\":{{}},\"outputs\":[],\"source\":{s}}}",
        .{ cell_id, src_json },
    );
}

fn buildNotebookSourceArray(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.writeByte('[');

    if (source.len == 0) {
        try w.writeAll("\"\"");
        try w.writeByte(']');
        return out.toOwnedSlice();
    }

    var start: usize = 0;
    var idx: usize = 0;
    while (start <= source.len) {
        const nl = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
        const line = source[start..nl];
        const has_more = nl < source.len;

        if (idx > 0) try w.writeByte(',');
        const escaped = try helpers.jsonEscapeAlloc(allocator, line);
        defer allocator.free(escaped);
        if (has_more) {
            try w.print("\"{s}\\n\"", .{escaped});
        } else {
            try w.print("\"{s}\"", .{escaped});
        }

        idx += 1;
        if (!has_more) break;
        start = nl + 1;
    }

    try w.writeByte(']');
    return out.toOwnedSlice();
}

const testing = std.testing;

/// Assert an edit refused to produce a payload and hand back its message.
/// A regression that starts returning `.ok` again fails the test instead of
/// panicking on the union access -- which matters because a `.ok` here is
/// exactly the bug that overwrites the user's notebook.
fn expectEditFailure(allocator: std.mem.Allocator, outcome: EditOutcome) ![]u8 {
    switch (outcome) {
        .failure => |message| return message,
        .ok => |bytes| {
            allocator.free(bytes);
            return error.ExpectedEditFailure;
        },
    }
}

test "createNotebookJson structure" {
    const alloc = testing.allocator;
    const r = try createNotebookJson(alloc, "{}");
    defer alloc.free(r);
    try testing.expect(std.mem.indexOf(u8, r, "\"cells\"") != null);
}
test "buildNotebookSourceArray empty" {
    const alloc = testing.allocator;
    const r = try buildNotebookSourceArray(alloc, "");
    defer alloc.free(r);
    try testing.expectEqualStrings("[\"\"]", r);
}

test "findTopLevelKey skips metadata values that contain the key name" {
    // Metadata appears BEFORE cells AND contains a string value that looks
    // like the cells key. The old indexOf-based search would latch onto the
    // metadata occurrence and splice into the wrong array.
    const notebook =
        \\{
        \\  "metadata": {"kernelspec": {"name": "cells"}},
        \\  "cells": [],
        \\  "nbformat": 4
        \\}
    ;
    const idx = findTopLevelKey(notebook, "cells") orelse return error.NotFound;
    // The index should point at the `"` of the top-level `"cells"` key,
    // which comes AFTER the metadata block.
    try testing.expect(idx > std.mem.indexOf(u8, notebook, "metadata").?);
    try testing.expectEqualStrings("\"cells\"", notebook[idx .. idx + 7]);
}

test "appendNotebookCell survives metadata containing cells string" {
    const alloc = testing.allocator;
    const notebook =
        \\{
        \\  "metadata": {"note": "this contains cells text"},
        \\  "cells": [],
        \\  "nbformat": 4
        \\}
    ;
    const cell = "{\"cell_type\":\"code\",\"metadata\":{},\"source\":[\"print(1)\"]}";
    const result = (try appendNotebookCell(alloc, notebook, cell)).ok;
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "print(1)") != null);
    try testing.expect(std.mem.indexOf(u8, result, "this contains cells text") != null);
}

test "EditMode.parse takes the documented default but refuses a typo" {
    // Documented behaviour: `replace` -- overwrite the named cell's source --
    // is the default. An omitted or empty edit_mode must NOT fall through to
    // `append`, the one mode that ignores the cell target, which turned
    // `NotebookEdit(cell_id, new_source)` into "add a cell at the end and
    // leave the target alone".
    try testing.expectEqual(EditMode.replace, EditMode.parse(null));
    try testing.expectEqual(EditMode.replace, EditMode.parse(""));
    try testing.expectEqual(EditMode.replace, EditMode.default);
    try testing.expectEqual(EditMode.append, EditMode.parse("append"));
    try testing.expectEqual(EditMode.append, EditMode.parse("add"));
    try testing.expectEqual(EditMode.replace, EditMode.parse("replace"));
    try testing.expectEqual(EditMode.replace, EditMode.parse("REPLACE"));
    try testing.expectEqual(EditMode.insert, EditMode.parse("insert"));
    try testing.expectEqual(EditMode.delete, EditMode.parse("delete"));
    try testing.expectEqual(EditMode.delete, EditMode.parse("remove"));
    // A typo must NOT resolve to the destructive default: `apend` with a
    // cell_id would otherwise overwrite that cell and drop its outputs.
    try testing.expectEqual(@as(?EditMode, null), EditMode.parse("bogus-mode"));
    try testing.expectEqual(@as(?EditMode, null), EditMode.parse("apend"));
    try testing.expectEqual(@as(?EditMode, null), EditMode.parse("overwrite"));
}

test "applyIndexedEdit replace overwrites the target cell" {
    const alloc = testing.allocator;
    const notebook =
        \\{
        \\  "cells": [
        \\    {"cell_type":"code","execution_count":null,"metadata":{},"outputs":[],"source":["print(1)"]},
        \\    {"cell_type":"code","execution_count":null,"metadata":{},"outputs":[],"source":["print(2)"]}
        \\  ],
        \\  "metadata": {},
        \\  "nbformat": 4,
        \\  "nbformat_minor": 5
        \\}
    ;
    const result = (try applyIndexedEdit(alloc, notebook, "print('replaced')", "code", 0, .replace)).ok;
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "replaced") != null);
    try testing.expect(std.mem.indexOf(u8, result, "print(2)") != null);
    try testing.expect(std.mem.indexOf(u8, result, "print(1)") == null);
}

test "applyIndexedEdit insert puts the new cell AFTER the target" {
    // Documented behaviour: insert adds a new cell after the target.
    // Inserting at index 0 of [A, B] must give [A, NEW, B] -- not
    // [NEW, A, B], which is the wrong side of the cell the caller named.
    const alloc = testing.allocator;
    const notebook =
        \\{
        \\  "cells": [
        \\    {"cell_type":"code","metadata":{},"outputs":[],"source":["A"]},
        \\    {"cell_type":"code","metadata":{},"outputs":[],"source":["B"]}
        \\  ],
        \\  "metadata": {},
        \\  "nbformat": 4,
        \\  "nbformat_minor": 5
        \\}
    ;
    const result = (try applyIndexedEdit(alloc, notebook, "MIDDLE", "code", 0, .insert)).ok;
    defer alloc.free(result);
    const a_idx = std.mem.indexOf(u8, result, "\"A\"") orelse return error.MissingA;
    const mid_idx = std.mem.indexOf(u8, result, "MIDDLE") orelse return error.MissingMiddle;
    const b_idx = std.mem.indexOf(u8, result, "\"B\"") orelse return error.MissingB;
    try testing.expect(a_idx < mid_idx);
    try testing.expect(mid_idx < b_idx);
}

test "applyIndexedEdit insert after the last cell appends, exactly once" {
    // Inserting after the final cell, and the one-past-the-end spelling the
    // bounds check admits, both mean "append" -- and must not emit the new
    // cell twice, which the two append branches could.
    const alloc = testing.allocator;
    const notebook =
        \\{
        \\  "cells": [
        \\    {"cell_type":"code","metadata":{},"outputs":[],"source":["A"]},
        \\    {"cell_type":"code","metadata":{},"outputs":[],"source":["B"]}
        \\  ],
        \\  "metadata": {},
        \\  "nbformat": 4,
        \\  "nbformat_minor": 5
        \\}
    ;
    for ([_]usize{ 1, 2 }) |at| {
        const result = (try applyIndexedEdit(alloc, notebook, "TAIL", "code", at, .insert)).ok;
        defer alloc.free(result);
        const b_idx = std.mem.indexOf(u8, result, "\"B\"") orelse return error.MissingB;
        const tail_idx = std.mem.indexOf(u8, result, "TAIL") orelse return error.MissingTail;
        try testing.expect(b_idx < tail_idx);
        try testing.expect(std.mem.indexOf(u8, result[tail_idx + 4 ..], "TAIL") == null);
    }
}

test "a cell built for insert or append carries a generated nbformat id" {
    // nbformat_minor >= 5 requires an `id` on every cell, and the docs say
    // the inserted cell "gets a generated id". A cell with none left the
    // notebook invalid for a 4.5 reader.
    const alloc = testing.allocator;
    const cell = try buildNotebookCellJson(alloc, "print(1)\n", "code");
    defer alloc.free(cell);
    try testing.expect(std.mem.indexOf(u8, cell, "\"id\":\"") != null);

    const markdown = try buildNotebookCellJson(alloc, "# hi\n", "markdown");
    defer alloc.free(markdown);
    try testing.expect(std.mem.indexOf(u8, markdown, "\"id\":\"") != null);
}

test "applyIndexedEdit insert at the end appends" {
    const alloc = testing.allocator;
    const notebook =
        \\{
        \\  "cells": [
        \\    {"cell_type":"code","metadata":{},"outputs":[],"source":["A"]}
        \\  ],
        \\  "metadata": {},
        \\  "nbformat": 4
        \\}
    ;
    const result = (try applyIndexedEdit(alloc, notebook, "NEW", "code", 1, .insert)).ok;
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "\"A\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "NEW") != null);
}

test "applyIndexedEdit delete drops the target cell" {
    const alloc = testing.allocator;
    const notebook =
        \\{
        \\  "cells": [
        \\    {"cell_type":"code","metadata":{},"outputs":[],"source":["keep_1"]},
        \\    {"cell_type":"code","metadata":{},"outputs":[],"source":["drop_me"]},
        \\    {"cell_type":"code","metadata":{},"outputs":[],"source":["keep_2"]}
        \\  ],
        \\  "metadata": {},
        \\  "nbformat": 4
        \\}
    ;
    const result = (try applyIndexedEdit(alloc, notebook, "", "code", 1, .delete)).ok;
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "keep_1") != null);
    try testing.expect(std.mem.indexOf(u8, result, "keep_2") != null);
    try testing.expect(std.mem.indexOf(u8, result, "drop_me") == null);
}

test "applyIndexedEdit rejects out-of-range replace" {
    const alloc = testing.allocator;
    const notebook =
        \\{"cells":[{"cell_type":"code","metadata":{},"outputs":[],"source":["x"]}],"metadata":{},"nbformat":4}
    ;
    const result = (try applyIndexedEdit(alloc, notebook, "new", "code", 5, .replace)).failure;
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "out of range") != null);
}

test "applyIndexedEdit rejects out-of-range delete on empty notebook" {
    const alloc = testing.allocator;
    const notebook =
        \\{"cells":[],"metadata":{},"nbformat":4}
    ;
    const result = (try applyIndexedEdit(alloc, notebook, "", "code", 0, .delete)).failure;
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "out of range") != null);
}

test "applyIndexedEdit insert accepts index 0 on an empty notebook" {
    const alloc = testing.allocator;
    const notebook =
        \\{"cells":[],"metadata":{},"nbformat":4}
    ;
    const result = (try applyIndexedEdit(alloc, notebook, "first", "code", 0, .insert)).ok;
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "first") != null);
}

test "applyIndexedEdit handles markdown cell type" {
    const alloc = testing.allocator;
    const notebook =
        \\{"cells":[],"metadata":{},"nbformat":4}
    ;
    const result = (try applyIndexedEdit(alloc, notebook, "# Title", "markdown", 0, .insert)).ok;
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "markdown") != null);
    try testing.expect(std.mem.indexOf(u8, result, "# Title") != null);
}

test "appendNotebookCell refuses an unparseable notebook instead of stubbing it" {
    const alloc = testing.allocator;
    // A real notebook with one trailing byte lopped off -- exactly what a
    // crashed kernel or an interrupted save leaves behind. The old code
    // answered `createNotebookJson`, and notebookEditAt renamed that
    // one-cell stub over the whole file.
    const truncated =
        \\{"cells":[{"cell_type":"code","metadata":{},"outputs":[],"source":["print(1)"]}],"metadata":{},"nbformat":4
    ;
    const cell = "{\"cell_type\":\"code\",\"metadata\":{},\"source\":[\"new\"]}";
    const message = try expectEditFailure(alloc, try appendNotebookCell(alloc, truncated, cell));
    defer alloc.free(message);
    try testing.expect(std.mem.indexOf(u8, message, "not valid JSON") != null);
}

test "appendNotebookCell refuses a JSON file that is not a notebook" {
    const alloc = testing.allocator;
    const not_a_notebook =
        \\{"name":"my-package","version":"1.0.0","dependencies":{"left-pad":"1.3.0"}}
    ;
    const cell = "{\"cell_type\":\"code\",\"metadata\":{},\"source\":[\"new\"]}";
    const message = try expectEditFailure(alloc, try appendNotebookCell(alloc, not_a_notebook, cell));
    defer alloc.free(message);
    try testing.expect(std.mem.indexOf(u8, message, "no `cells` array") != null);
}

test "appendNotebookCell rejects a splice that lands in the wrong array" {
    const alloc = testing.allocator;
    // The raw-byte scanner treats a top-level string VALUE of "cells" as a
    // key candidate, so it points at the `[1,2]` array here rather than at
    // the real (empty) cells array. The post-splice cell-count check is what
    // stops that mis-spliced payload from reaching the file.
    const decoy =
        \\{"note":"cells","x":[1,2],"cells":[],"nbformat":4}
    ;
    const cell = "{\"cell_type\":\"code\",\"metadata\":{},\"source\":[\"new\"]}";
    const message = try expectEditFailure(alloc, try appendNotebookCell(alloc, decoy, cell));
    defer alloc.free(message);
    try testing.expect(std.mem.indexOf(u8, message, "consistency check failed") != null);
}

/// Fixture for the notebookEditAt file-level tests below: three cells with
/// content we can assert survived, plus metadata nbformat would emit.
const three_cell_notebook =
    \\{
    \\  "cells": [
    \\    {"cell_type":"code","execution_count":null,"metadata":{},"outputs":[],"source":["keep_1"]},
    \\    {"cell_type":"code","execution_count":null,"metadata":{},"outputs":[],"source":["keep_2"]},
    \\    {"cell_type":"markdown","metadata":{},"source":["keep_3"]}
    \\  ],
    \\  "metadata": {"kernelspec": {"name": "python3"}},
    \\  "nbformat": 4,
    \\  "nbformat_minor": 5
    \\}
;

test "notebookEditAt append on an unparseable notebook writes nothing" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // Drop the final `}` -- one truncated byte is all it takes.
    const damaged = three_cell_notebook[0 .. three_cell_notebook.len - 1];
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "analysis.ipynb", .data = damaged });

    const result = try notebookEditAt(alloc, cwd, "analysis.ipynb", "print('new')", "code", .{ .index = 0 }, .append);
    defer alloc.free(result);

    // Hard error, not "notebook updated".
    try testing.expect(std.mem.indexOf(u8, result, "notebook edit failed") != null);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") == null);

    // And the file is byte-identical: every cell survived.
    const after = try tmp.dir.readFileAlloc(rt.io, "analysis.ipynb", alloc, .limited(64 * 1024));
    defer alloc.free(after);
    try testing.expectEqualStrings(damaged, after);
}

test "notebookEditAt out-of-range cell_number writes nothing" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "analysis.ipynb", .data = three_cell_notebook });

    // Cell 42 does not exist. The old code wrote the "out of range"
    // diagnostic string over the notebook and reported success.
    const result = try notebookEditAt(alloc, cwd, "analysis.ipynb", "print('new')", "code", .{ .index = 42 }, .replace);
    defer alloc.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "out of range") != null);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") == null);

    const after = try tmp.dir.readFileAlloc(rt.io, "analysis.ipynb", alloc, .limited(64 * 1024));
    defer alloc.free(after);
    try testing.expectEqualStrings(three_cell_notebook, after);
}

test "notebookEditAt delete out of range writes nothing" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "analysis.ipynb", .data = three_cell_notebook });

    const result = try notebookEditAt(alloc, cwd, "analysis.ipynb", "", "code", .{ .index = 3 }, .delete);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "out of range") != null);

    const after = try tmp.dir.readFileAlloc(rt.io, "analysis.ipynb", alloc, .limited(64 * 1024));
    defer alloc.free(after);
    try testing.expectEqualStrings(three_cell_notebook, after);
}

test "notebookEditAt append adds one cell and keeps the prior ones" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "analysis.ipynb", .data = three_cell_notebook });

    const result = try notebookEditAt(alloc, cwd, "analysis.ipynb", "print('new')", "code", .{ .index = 0 }, .append);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") != null);

    const after = try tmp.dir.readFileAlloc(rt.io, "analysis.ipynb", alloc, .limited(64 * 1024));
    defer alloc.free(after);

    // Exactly four cells now, in order, with the metadata intact.
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, after, .{});
    defer parsed.deinit();
    const cells = parsed.value.object.get("cells").?.array;
    try testing.expectEqual(@as(usize, 4), cells.items.len);
    try testing.expectEqualStrings("keep_1", cells.items[0].object.get("source").?.array.items[0].string);
    try testing.expectEqualStrings("keep_2", cells.items[1].object.get("source").?.array.items[0].string);
    try testing.expectEqualStrings("keep_3", cells.items[2].object.get("source").?.array.items[0].string);
    try testing.expectEqualStrings("print('new')", cells.items[3].object.get("source").?.array.items[0].string);
    try testing.expect(parsed.value.object.get("metadata") != null);
}

test "notebookEditAt creates a fresh notebook for an empty existing file" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // A 0-byte file has no cells to lose, so it is initialized rather than
    // refused -- the refusal above is specifically about destroying content.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "blank.ipynb", .data = "" });

    const result = try notebookEditAt(alloc, cwd, "blank.ipynb", "print('first')", "code", .{ .index = 0 }, .append);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") != null);

    const after = try tmp.dir.readFileAlloc(rt.io, "blank.ipynb", alloc, .limited(64 * 1024));
    defer alloc.free(after);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, after, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.value.object.get("cells").?.array.items.len);
}

/// Fixture for the cell_id tests: two code cells carrying real nbformat 4.5
/// identifiers, so an id lookup has something to resolve against.
const identified_notebook =
    \\{
    \\  "cells": [
    \\    {"cell_type":"code","execution_count":null,"id":"aaa111","metadata":{"tags":["keep-me"]},"outputs":[],"source":["print(1)"]},
    \\    {"cell_type":"code","execution_count":null,"id":"bbb222","metadata":{},"outputs":[],"source":["print(2)"]}
    \\  ],
    \\  "metadata": {"kernelspec": {"name": "python3"}},
    \\  "nbformat": 4,
    \\  "nbformat_minor": 5
    \\}
;

test "CellTarget.parse separates positions from nbformat ids" {
    try testing.expect(CellTarget.parse(null) == .unspecified);
    try testing.expect(CellTarget.parse("") == .unspecified);
    try testing.expect(CellTarget.parse("  ") == .unspecified);
    try testing.expectEqual(@as(usize, 0), CellTarget.parse("0").index);
    try testing.expectEqual(@as(usize, 7), CellTarget.parse(" 7 ").index);
    try testing.expectEqualStrings("bbb222", CellTarget.parse("bbb222").id);
    // A negative number is not a position; treating it as an id means it
    // fails the lookup rather than wrapping to a huge index.
    try testing.expectEqualStrings("-1", CellTarget.parse("-1").id);
}

test "notebookEditAt replace by cell_id targets that cell and keeps its id" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "nb.ipynb", .data = identified_notebook });

    // Regression: `cell_id` used to go through `parseUsize(..., 0)`, so this
    // reported "replaced cell 0", destroyed cell aaa111's source AND dropped
    // its `id` (leaving the notebook invalid for nbformat_minor 5), while
    // bbb222 -- the actual target -- kept `print(2)`.
    const result = try notebookEditAt(alloc, cwd, "nb.ipynb", "print(99)", "code", .{ .id = "bbb222" }, .replace);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") != null);
    try testing.expect(std.mem.indexOf(u8, result, "replaced cell 1") != null);

    const after = try tmp.dir.readFileAlloc(rt.io, "nb.ipynb", alloc, .limited(64 * 1024));
    defer alloc.free(after);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, after, .{});
    defer parsed.deinit();
    const cells = parsed.value.object.get("cells").?.array;
    try testing.expectEqual(@as(usize, 2), cells.items.len);

    // Cell 0 untouched, id and metadata intact.
    try testing.expectEqualStrings("aaa111", cells.items[0].object.get("id").?.string);
    try testing.expectEqualStrings("print(1)", cells.items[0].object.get("source").?.array.items[0].string);
    try testing.expectEqualStrings(
        "keep-me",
        cells.items[0].object.get("metadata").?.object.get("tags").?.array.items[0].string,
    );

    // Cell 1 got the new source and KEPT its nbformat id.
    try testing.expectEqualStrings("bbb222", cells.items[1].object.get("id").?.string);
    try testing.expectEqualStrings("print(99)", cells.items[1].object.get("source").?.array.items[0].string);
}

test "notebookEditAt replace by index preserves the target cell's id and metadata" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "nb.ipynb", .data = identified_notebook });

    const result = try notebookEditAt(alloc, cwd, "nb.ipynb", "print(0)", "code", .{ .index = 0 }, .replace);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") != null);

    const after = try tmp.dir.readFileAlloc(rt.io, "nb.ipynb", alloc, .limited(64 * 1024));
    defer alloc.free(after);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, after, .{});
    defer parsed.deinit();
    const cells = parsed.value.object.get("cells").?.array;
    try testing.expectEqualStrings("aaa111", cells.items[0].object.get("id").?.string);
    try testing.expectEqualStrings("print(0)", cells.items[0].object.get("source").?.array.items[0].string);
    try testing.expectEqualStrings(
        "keep-me",
        cells.items[0].object.get("metadata").?.object.get("tags").?.array.items[0].string,
    );
}

test "notebookEditAt refuses an unknown cell_id and lists the real ones" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "nb.ipynb", .data = identified_notebook });

    const result = try notebookEditAt(alloc, cwd, "nb.ipynb", "x", "code", .{ .id = "nope" }, .delete);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "no cell with id 'nope'") != null);
    try testing.expect(std.mem.indexOf(u8, result, "aaa111") != null);
    try testing.expect(std.mem.indexOf(u8, result, "bbb222") != null);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") == null);

    // Nothing was written.
    const after = try tmp.dir.readFileAlloc(rt.io, "nb.ipynb", alloc, .limited(64 * 1024));
    defer alloc.free(after);
    try testing.expectEqualStrings(identified_notebook, after);
}

test "notebookEditAt refuses a destructive mode with no target instead of guessing cell 0" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "nb.ipynb", .data = identified_notebook });

    for ([_]EditMode{ .replace, .insert, .delete }) |mode| {
        const result = try notebookEditAt(alloc, cwd, "nb.ipynb", "x", "code", .unspecified, mode);
        defer alloc.free(result);
        try testing.expect(std.mem.indexOf(u8, result, "needs an explicit target") != null);
        try testing.expect(std.mem.indexOf(u8, result, "notebook updated") == null);
    }

    const after = try tmp.dir.readFileAlloc(rt.io, "nb.ipynb", alloc, .limited(64 * 1024));
    defer alloc.free(after);
    try testing.expectEqualStrings(identified_notebook, after);

    // append has no target to need, so it still works.
    const appended = try notebookEditAt(alloc, cwd, "nb.ipynb", "print(3)", "code", .unspecified, .append);
    defer alloc.free(appended);
    try testing.expect(std.mem.indexOf(u8, appended, "notebook updated") != null);
}

test "notebookEditAt refuses a cell_id against a missing file" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // insert on a missing file is allowed by index (it creates a one-cell
    // notebook), but a cell id can never resolve against a file that is not
    // there -- inventing a notebook would silently ignore the target.
    const result = try notebookEditAt(alloc, cwd, "absent.ipynb", "x", "code", .{ .id = "aaa111" }, .insert);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "file does not exist") != null);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") == null);

    const abs = try std.fs.path.join(alloc, &.{ cwd, "absent.ipynb" });
    defer alloc.free(abs);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io, abs, .{}));
}

/// A one-cell nbformat 4.5 notebook, written to `name` in `dir`.
fn writeOneCellNotebook(dir: std.Io.Dir, name: []const u8, cell_type: []const u8) !void {
    var buf: [512]u8 = undefined;
    const json = try std.fmt.bufPrint(
        &buf,
        "{{\"cells\":[{{\"cell_type\":\"{s}\",\"id\":\"cell-one\",\"metadata\":{{}},\"execution_count\":null,\"outputs\":[],\"source\":[\"NB-KEEP\\n\"]}}],\"metadata\":{{}},\"nbformat\":4,\"nbformat_minor\":5}}\n",
        .{cell_type},
    );
    try dir.writeFile(rt.io, .{ .sub_path = name, .data = json });
}

test "insert without a cell_type is refused and the notebook is byte-identical" {
    // Documented: "`insert`: add a new cell after the target. ... Requires
    // `cell_type` set to `code` or `markdown`." A typeless insert used to
    // write a code cell and report success, which is a cell the caller never
    // asked for in a file it cannot undo.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeOneCellNotebook(tmp.dir, "nb.ipynb", "code");
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const before = try tmp.dir.readFileAlloc(rt.io, "nb.ipynb", alloc, .limited(4096));
    defer alloc.free(before);

    const result = try notebookEditAt(alloc, cwd, "nb.ipynb", "print('new')", "", .{ .id = "cell-one" }, .insert);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "notebook edit failed") != null);
    try testing.expect(std.mem.indexOf(u8, result, "requires cell_type") != null);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") == null);

    const after = try tmp.dir.readFileAlloc(rt.io, "nb.ipynb", alloc, .limited(4096));
    defer alloc.free(after);
    try testing.expectEqualStrings(before, after);
}

test "an insert that names a cell_type still works, in both spellings" {
    const alloc = testing.allocator;
    for ([_][]const u8{ "code", "markdown" }) |cell_type| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeOneCellNotebook(tmp.dir, "nb.ipynb", "code");
        const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
        defer alloc.free(cwd);

        const result = try notebookEditAt(alloc, cwd, "nb.ipynb", "new source", cell_type, .{ .id = "cell-one" }, .insert);
        defer alloc.free(result);
        try testing.expect(std.mem.indexOf(u8, result, "notebook updated") != null);

        const after = try tmp.dir.readFileAlloc(rt.io, "nb.ipynb", alloc, .limited(4096));
        defer alloc.free(after);
        try testing.expect(std.mem.indexOf(u8, after, cell_type) != null);
        try testing.expect(std.mem.indexOf(u8, after, "new source") != null);
    }
}

test "replace, delete and append do not require a cell_type" {
    // Only `insert` carries the requirement. `replace` has the overwritten
    // cell's own type to inherit, `delete` builds no cell, and `append`
    // defaults to code -- so requiring it of them would refuse edits the
    // docs permit.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeOneCellNotebook(tmp.dir, "nb.ipynb", "code");
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const replaced = try notebookEditAt(alloc, cwd, "nb.ipynb", "print(1)", "", .{ .id = "cell-one" }, .replace);
    defer alloc.free(replaced);
    try testing.expect(std.mem.indexOf(u8, replaced, "notebook updated") != null);

    const appended = try notebookEditAt(alloc, cwd, "nb.ipynb", "print(2)", "", .unspecified, .append);
    defer alloc.free(appended);
    try testing.expect(std.mem.indexOf(u8, appended, "notebook updated") != null);

    const deleted = try notebookEditAt(alloc, cwd, "nb.ipynb", "", "", .{ .index = 1 }, .delete);
    defer alloc.free(deleted);
    try testing.expect(std.mem.indexOf(u8, deleted, "notebook updated") != null);
}

test "a cell_type that is neither code nor markdown is refused, not coerced" {
    // The cell builder reads anything-but-markdown as code, so a typo used to
    // write a code cell holding prose and call it a success.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeOneCellNotebook(tmp.dir, "nb.ipynb", "code");
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    for ([_][]const u8{ "mardown", "raw", "Code", "text" }) |bogus| {
        const result = try notebookEditAt(alloc, cwd, "nb.ipynb", "x", bogus, .{ .id = "cell-one" }, .replace);
        defer alloc.free(result);
        try testing.expect(std.mem.indexOf(u8, result, "is not a cell type") != null);
        try testing.expect(std.mem.indexOf(u8, result, "notebook updated") == null);
    }
}

test "replacing a markdown cell's source keeps it a markdown cell" {
    // The cell_type the docs require is required of `insert`, not of
    // `replace`, because a replace has a type to inherit. Falling through to
    // the code-cell default instead turned a markdown cell into a code cell
    // holding prose, on an edit whose whole job was to change the source.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeOneCellNotebook(tmp.dir, "nb.ipynb", "markdown");
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const result = try notebookEditAt(alloc, cwd, "nb.ipynb", "# New heading", "", .{ .id = "cell-one" }, .replace);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "notebook updated") != null);

    const after = try tmp.dir.readFileAlloc(rt.io, "nb.ipynb", alloc, .limited(4096));
    defer alloc.free(after);
    try testing.expect(std.mem.indexOf(u8, after, "\"markdown\"") != null);
    try testing.expect(std.mem.indexOf(u8, after, "\"code\"") == null);
    try testing.expect(std.mem.indexOf(u8, after, "# New heading") != null);
    // A markdown cell carries no execution state.
    try testing.expect(std.mem.indexOf(u8, after, "execution_count") == null);
}

test "NotebookEdit refuses a notebook that is not valid UTF-8" {
    // Documented: "NotebookEdit refuses to change some non-UTF-8 files, such
    // as a Windows-1252 notebook."
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const legacy = "{\"cells\":[],\"metadata\":{\"title\":\"caf\xe9\"},\"nbformat\":4,\"nbformat_minor\":5}\n";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "legacy.ipynb", .data = legacy });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const result = try notebookEditAt(alloc, cwd, "legacy.ipynb", "x", "code", .unspecified, .append);
    defer alloc.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "not valid UTF-8") != null);

    const after = try tmp.dir.readFileAlloc(rt.io, "legacy.ipynb", alloc, .limited(4096));
    defer alloc.free(after);
    try testing.expectEqualStrings(legacy, after);
}
