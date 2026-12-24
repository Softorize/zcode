//! The one entry point for parsing JSON: `std.json.parseFromSlice` with a
//! nesting-depth limit in front of it.
//!
//! `std.json` parses with an explicit stack, so any depth PARSES. The code
//! that then walks the value -- tool-call extraction from an assistant
//! answer, argument stringification, MCP schema and `structuredContent`
//! copies, session flattening -- recurses once per level, and 60,000 `[` in a
//! model answer, 100,000 in an MCP `inputSchema`, or a crafted session record
//! overflowed the stack (SIGSEGV, no message) in every build mode.
//!
//! `max_depth` (256) is far above anything a real document nests -- JSON
//! Schemas, tool arguments and transcript records stay in the tens -- and far
//! below what the walkers can recurse through. A deeper document is refused
//! with `error.JsonTooDeep` before `std.json` allocates anything for it.
//!
//! Exposed through the `zcode_runtime` module (`rt.json_safe`) so every file,
//! whatever its directory, reaches it the same way, which is what lets the
//! call sites switch to it with a one-line change. It depends on `std` only:
//! a file in the `zcode_runtime` module must not import the main module.

const std = @import("std");

/// Deepest `[`/`{` nesting accepted.
pub const max_depth: usize = 256;

pub const DepthError = error{JsonTooDeep};

pub const ParseError = std.json.ParseError(std.json.Scanner) || DepthError;

/// True when `bytes` nests arrays/objects deeper than `limit`. Counts `[` and
/// `{` outside string literals (honouring `\` escapes); allocation-free and
/// linear. Malformed JSON is not judged here -- `std.json` does that -- so an
/// unbalanced close only saturates at zero.
pub fn exceedsDepth(bytes: []const u8, limit: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > limit) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// `std.json.parseFromSlice`, refusing input nested deeper than `max_depth`.
pub fn parseFromSlice(
    comptime T: type,
    allocator: std.mem.Allocator,
    s: []const u8,
    options: std.json.ParseOptions,
) ParseError!std.json.Parsed(T) {
    if (exceedsDepth(s, max_depth)) return error.JsonTooDeep;
    return std.json.parseFromSlice(T, allocator, s, options);
}

/// `std.json.parseFromSliceLeaky`, refusing input nested deeper than
/// `max_depth`.
pub fn parseFromSliceLeaky(
    comptime T: type,
    allocator: std.mem.Allocator,
    s: []const u8,
    options: std.json.ParseOptions,
) ParseError!T {
    if (exceedsDepth(s, max_depth)) return error.JsonTooDeep;
    return std.json.parseFromSliceLeaky(T, allocator, s, options);
}

// Tests live in `parse_helpers.zig`: this file belongs to the `zcode_runtime`
// module, whose own tests the main test binary does not collect.
