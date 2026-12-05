//! The characters Claude Code refuses in a skill or custom-command name.
//!
//! Public docs, skills.md "Characters a skill name can't hold": Claude Code
//! "refuses a command name or a frontmatter `name` that contains characters
//! such as these":
//!
//!   * A zero-width space or a control character
//!   * A private-use or unassigned character, such as a glyph from an icon font
//!   * A character that changes the direction of the text around it
//!   * A blank other than one plain space between words, such as a no-break
//!     space, two spaces in a row, or a space at the start or end
//!   * `<` or `>`
//!
//! and, two paragraphs down, "A custom command or skill doesn't load when
//! Claude Code refuses its directory or file name."
//!
//! That last sentence is what makes this a STARTUP filter rather than an
//! invocation-time one: a refused directory name has to leave the skill absent
//! from every listing, not merely unselectable. `skills.appendFromDir` drops
//! the directory outright on `isRefused`, which is also why the check lives
//! here, next to the rule, rather than inline at one call site -- the same
//! sentence covers custom commands, so there is one answer for both surfaces
//! to reach for.
//!
//! The one documented exemption is a plugin's own `skills/` folder: "A skill
//! still loads when these characters are only in a plugin skill folder's name
//! or in its frontmatter `name` [...] these characters become hyphens in the
//! skill's command name". `hyphenate` is that mapping, so a plugin skill is
//! renamed instead of dropped.
//!
//! **Scope of the "unassigned" rule.** Deciding "unassigned" in general needs
//! the Unicode character database, which zcode does not carry. What is
//! implemented is the part a codepoint answers on its own -- the C0/C1
//! controls, the separator and format blanks, the bidi controls, the three
//! private-use areas, the noncharacters, and the encodings (surrogates,
//! over-long, out-of-range) that no assigned character has. An
//! assigned-but-exotic codepoint outside those ranges is ACCEPTED rather than
//! guessed at: a false accept leaves a working skill with an odd name, while a
//! false refusal silently hides a skill the user wrote and gives them no way
//! to load it.

const std = @import("std");

/// Whether `name` holds a character Claude Code refuses.
///
/// `name` is the raw directory basename, file stem, or frontmatter `name`
/// value -- NOT a `:`-namespaced full name, whose `:` separators this function
/// has no opinion about and whose prefix segments were each checked when they
/// were discovered.
///
/// An empty name is refused: it is the degenerate case of the leading/trailing
/// blank rule and there is no `/` token that could invoke it.
pub fn isRefused(name: []const u8) bool {
    if (name.len == 0) return true;

    // "a space at the start or end". Checked on the bytes, because a plain
    // space is the single byte 0x20 and every other blank is refused outright
    // by `isRefusedCodepoint` wherever it appears.
    if (name[0] == ' ' or name[name.len - 1] == ' ') return true;

    var i: usize = 0;
    var prev_was_space = false;
    while (i < name.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(name[i]) catch return true;
        if (i + seq_len > name.len) return true;
        const cp = std.unicode.utf8Decode(name[i .. i + seq_len]) catch return true;
        i += seq_len;

        // "two spaces in a row".
        if (cp == ' ') {
            if (prev_was_space) return true;
            prev_was_space = true;
            continue;
        }
        prev_was_space = false;

        if (isRefusedCodepoint(cp)) return true;
    }
    return false;
}

/// `name` with every refused character replaced by `-`, for the plugin-folder
/// exemption ("these characters become hyphens in the skill's command name").
///
/// The blank rules collapse the same way: a run of blanks, or a leading or
/// trailing one, becomes a run of hyphens, so the name stays a single token
/// the user can type. Caller owns the result.
pub fn hyphenate(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();

    var i: usize = 0;
    var prev_was_space = false;
    while (i < name.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(name[i]) catch {
            // Not a legal lead byte: one hyphen for the byte, then carry on so
            // a single bad byte cannot swallow the rest of the name.
            try out.append('-');
            i += 1;
            prev_was_space = false;
            continue;
        };
        if (i + seq_len > name.len) {
            try out.append('-');
            i += 1;
            prev_was_space = false;
            continue;
        }
        const seq = name[i .. i + seq_len];
        const cp = std.unicode.utf8Decode(seq) catch {
            try out.append('-');
            i += seq_len;
            prev_was_space = false;
            continue;
        };
        i += seq_len;

        const leading_or_trailing_space = cp == ' ' and (out.items.len == 0 or i == name.len);
        if (cp == ' ' and !prev_was_space and !leading_or_trailing_space) {
            try out.append(' ');
            prev_was_space = true;
            continue;
        }
        prev_was_space = false;
        if (cp == ' ' or isRefusedCodepoint(cp)) {
            try out.append('-');
            continue;
        }
        try out.appendSlice(seq);
    }

    if (out.items.len == 0) try out.append('-');
    return out.toOwnedSlice();
}

/// The per-codepoint half of the rule. Blanks that are a plain space are the
/// caller's business (the "one plain space between words" rule is positional),
/// so `' '` is NOT refused here.
fn isRefusedCodepoint(cp: u21) bool {
    return switch (cp) {
        // "A control character": C0, DEL, and the C1 block.
        0x00...0x1F, 0x7F, 0x80...0x9F => true,

        // "`<` or `>`".
        '<', '>' => true,

        // "A blank other than one plain space between words": every
        // Unicode space separator except U+0020, plus the line/paragraph
        // separators and the Mongolian vowel separator.
        0x00A0, 0x1680, 0x180E, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,

        // "A zero-width space": the zero-width joiners/non-joiners, the word
        // joiner and invisible-operator block, and the byte-order mark.
        0x200B, 0x200C, 0x200D, 0x2060...0x2064, 0xFEFF => true,

        // "A character that changes the direction of the text around it":
        // the bidi marks, the embedding/override controls, and the isolates.
        0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069 => true,

        // "A private-use [...] character, such as a glyph from an icon font":
        // the BMP private-use area and both supplementary planes.
        0xE000...0xF8FF, 0xF0000...0xFFFFD, 0x100000...0x10FFFD => true,

        // Permanently unassigned by definition: the noncharacters. The
        // `U+xFFFE`/`U+xFFFF` pair of every plane is covered by the mask
        // below; this arm is the U+FDD0..U+FDEF block.
        0xFDD0...0xFDEF => true,

        // Surrogate halves: never a character, and never legal UTF-8.
        0xD800...0xDFFF => true,

        else => (cp & 0xFFFE) == 0xFFFE,
    };
}

const testing = std.testing;

test "isRefused accepts the ordinary skill-name shapes" {
    try testing.expect(!isRefused("deploy"));
    try testing.expect(!isRefused("bench-good"));
    try testing.expect(!isRefused("code_review.v2"));
    try testing.expect(!isRefused("Deploy To Staging"));
    try testing.expect(!isRefused("d\u{e9}ploy"));
}

test "isRefused rejects an angle bracket in either direction" {
    try testing.expect(isRefused("bench<bad>name"));
    try testing.expect(isRefused("<deploy"));
    try testing.expect(isRefused("deploy>"));
}

test "isRefused rejects controls, zero-width, bidi and private-use characters" {
    try testing.expect(isRefused("dep\x1bloy"));
    try testing.expect(isRefused("dep\tloy"));
    try testing.expect(isRefused("dep\u{200b}loy")); // zero-width space
    try testing.expect(isRefused("dep\u{feff}loy")); // byte-order mark
    try testing.expect(isRefused("dep\u{202e}loy")); // right-to-left override
    try testing.expect(isRefused("dep\u{200f}loy")); // right-to-left mark
    try testing.expect(isRefused("dep\u{e000}loy")); // private use
    try testing.expect(isRefused("dep\u{f0000}loy")); // private use, plane 15
    try testing.expect(isRefused("dep\u{fdd0}loy")); // noncharacter
    try testing.expect(isRefused("dep\u{ffff}loy")); // noncharacter
}

test "isRefused rejects every blank but one plain space between words" {
    try testing.expect(isRefused("dep\u{a0}loy")); // no-break space
    try testing.expect(isRefused("dep\u{2003}loy")); // em space
    try testing.expect(isRefused("dep  loy")); // two spaces in a row
    try testing.expect(isRefused(" deploy")); // leading
    try testing.expect(isRefused("deploy ")); // trailing
    try testing.expect(isRefused(""));
}

test "isRefused rejects malformed UTF-8 rather than reading past it" {
    try testing.expect(isRefused("dep\xffloy"));
    try testing.expect(isRefused("dep\xc3")); // truncated two-byte sequence
    try testing.expect(isRefused("dep\xed\xa0\x80loy")); // encoded surrogate
}

test "hyphenate maps a plugin folder's refused characters to hyphens" {
    const a = testing.allocator;
    {
        const out = try hyphenate(a, "bench<bad>name");
        defer a.free(out);
        try testing.expectEqualStrings("bench-bad-name", out);
    }
    {
        const out = try hyphenate(a, "ok-name");
        defer a.free(out);
        try testing.expectEqualStrings("ok-name", out);
    }
    {
        const out = try hyphenate(a, "bad\u{a0}name");
        defer a.free(out);
        try testing.expectEqualStrings("bad-name", out);
    }
    {
        // The positional blank rules: whatever the input, the result is a name
        // `isRefused` accepts, which is the invariant the plugin exemption
        // needs (the skill loads, under a typeable name).
        for ([_][]const u8{ " two  spaces ", "  ", "a\u{200b} b ", "\xff\xfe" }) |raw| {
            const out = try hyphenate(a, raw);
            defer a.free(out);
            try testing.expect(!isRefused(out));
        }
    }
    {
        // A name made of nothing but refused characters still yields a token.
        const out = try hyphenate(a, "\u{200b}");
        defer a.free(out);
        try testing.expectEqualStrings("-", out);
    }
}

test "hyphenate keeps a name that isRefused accepts byte-identical" {
    const a = testing.allocator;
    const out = try hyphenate(a, "d\u{e9}ploy to staging");
    defer a.free(out);
    try testing.expectEqualStrings("d\u{e9}ploy to staging", out);
    try testing.expect(!isRefused(out));
}
