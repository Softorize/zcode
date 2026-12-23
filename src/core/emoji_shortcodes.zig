//! Emoji shortcodes for the prompt input.
//!
//! The documented behaviour (interactive-mode, "Emoji shortcodes") is:
//!
//!   * typing a complete shortcode such as `:heart:` replaces it with the
//!     emoji **as soon as the closing `:` is typed**;
//!   * a `:` plus at least two characters of a name offers suggestions;
//!   * "the shortcode must start the input or follow a space, so a `:`
//!     inside a word or URL doesn't open suggestions";
//!   * `emojiCompletionEnabled: false` in settings.json turns both the
//!     popup and the inline replacement off.
//!
//! This module owns the two things that are genuinely hard to get right --
//! **where a shortcode token starts** and **which names exist** -- and
//! exposes them as pure functions over a byte slice, so the REPL's input
//! path does not have to reimplement the boundary rule and the tests do not
//! need a terminal.
//!
//! The boundary rule is the whole reason this is not an `indexOf(':')`:
//! `http://x` and `a:b` both contain a colon pair and neither is a
//! shortcode, while `(:heart:` is one because `(` is not a name character
//! and the token still begins at a non-name boundary. `matchAtClosingColon`
//! is therefore written against the *preceding* byte, not against a scan
//! from the left, which also makes it O(name length) per keystroke rather
//! than O(line).

const std = @import("std");
const testing = std.testing;

/// One resolved substitution: replace `text[start..end]` with `emoji`.
/// `start` points at the opening `:` and `end` just past the closing one,
/// so a caller can splice without re-deriving either boundary.
pub const Match = struct {
    start: usize,
    end: usize,
    emoji: []const u8,
};

/// Is `c` allowed inside a shortcode name? GitHub/Slack-style names are
/// lowercase alphanumerics plus `_`, `+` and `-` (`:+1:`, `:non-potable_water:`).
fn isNameByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or
        c == '_' or c == '+' or c == '-';
}

/// May a shortcode begin at byte offset `start` of `text`? Only at the very
/// start of the input or directly after a byte that cannot be part of a
/// name. The docs phrase this as "must start the input or follow a space";
/// treating every non-name byte as a boundary is the same rule stated so
/// that `(:heart:` works and `http://` does not, since `/` is not a name
/// byte but `p` is.
fn canStartAt(text: []const u8, start: usize) bool {
    if (start == 0) return true;
    return !isNameByte(text[start - 1]);
}

/// The closing `:` of a shortcode was just typed, leaving the cursor at
/// `cursor` (one past that colon). Returns the span to replace and the
/// emoji, or null when what precedes the cursor is not a complete, known
/// shortcode.
///
/// Returns null rather than erroring for an unknown name: an unrecognised
/// `:foo:` has to stay in the input as the literal text the user typed.
pub fn matchAtClosingColon(text: []const u8, cursor: usize) ?Match {
    if (cursor == 0 or cursor > text.len) return null;
    if (text[cursor - 1] != ':') return null;

    // Walk back over the name to the opening colon.
    var i = cursor - 1;
    while (i > 0 and isNameByte(text[i - 1])) i -= 1;
    // `i` now indexes the first name byte; the opening colon must precede it.
    if (i == 0) return null;
    const open = i - 1;
    if (text[open] != ':') return null;

    const name = text[i .. cursor - 1];
    // `::` is not a shortcode, and a one-character name is not one either:
    // the docs' own suggestion threshold is two characters.
    if (name.len < 2) return null;
    if (!canStartAt(text, open)) return null;

    const emoji = lookup(name) orelse return null;
    return .{ .start = open, .end = cursor, .emoji = emoji };
}

/// The emoji for a shortcode name, or null when the name is unknown.
/// Case-insensitive on ASCII, because `:Heart:` is the same shortcode.
pub fn lookup(name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > MAX_NAME_LEN) return null;
    var lowered: [MAX_NAME_LEN]u8 = undefined;
    for (name, 0..) |c, idx| lowered[idx] = std.ascii.toLower(c);
    const key = lowered[0..name.len];
    for (TABLE) |entry| {
        if (std.mem.eql(u8, entry.name, key)) return entry.emoji;
    }
    return null;
}

/// Names up to this length are looked up; longer ones cannot be in the
/// table and are rejected without copying.
const MAX_NAME_LEN = 40;

const Entry = struct { name: []const u8, emoji: []const u8 };

/// A curated set of the shortcodes people actually type in a terminal
/// prompt. Deliberately not the full Unicode emoji list: this table is
/// read linearly on one keystroke, and every entry here is a name the
/// GitHub/Slack convention spells the same way, so a shortcode that works
/// in a commit message works here.
const TABLE = [_]Entry{
    // The name the public docs use as the worked example.
    .{ .name = "heart", .emoji = "\u{2764}\u{FE0F}" },

    // Reactions and faces.
    .{ .name = "smile", .emoji = "\u{1F604}" },
    .{ .name = "smiley", .emoji = "\u{1F603}" },
    .{ .name = "grin", .emoji = "\u{1F601}" },
    .{ .name = "joy", .emoji = "\u{1F602}" },
    .{ .name = "rofl", .emoji = "\u{1F923}" },
    .{ .name = "wink", .emoji = "\u{1F609}" },
    .{ .name = "blush", .emoji = "\u{1F60A}" },
    .{ .name = "thinking", .emoji = "\u{1F914}" },
    .{ .name = "neutral_face", .emoji = "\u{1F610}" },
    .{ .name = "expressionless", .emoji = "\u{1F611}" },
    .{ .name = "confused", .emoji = "\u{1F615}" },
    .{ .name = "worried", .emoji = "\u{1F61F}" },
    .{ .name = "cry", .emoji = "\u{1F622}" },
    .{ .name = "sob", .emoji = "\u{1F62D}" },
    .{ .name = "scream", .emoji = "\u{1F631}" },
    .{ .name = "sweat_smile", .emoji = "\u{1F605}" },
    .{ .name = "upside_down_face", .emoji = "\u{1F643}" },
    .{ .name = "shrug", .emoji = "\u{1F937}" },
    .{ .name = "facepalm", .emoji = "\u{1F926}" },
    .{ .name = "sunglasses", .emoji = "\u{1F60E}" },
    .{ .name = "nerd_face", .emoji = "\u{1F913}" },
    .{ .name = "exploding_head", .emoji = "\u{1F92F}" },
    .{ .name = "melting_face", .emoji = "\u{1FAE0}" },
    .{ .name = "skull", .emoji = "\u{1F480}" },
    .{ .name = "ghost", .emoji = "\u{1F47B}" },
    .{ .name = "alien", .emoji = "\u{1F47D}" },
    .{ .name = "robot", .emoji = "\u{1F916}" },
    .{ .name = "clown_face", .emoji = "\u{1F921}" },
    .{ .name = "see_no_evil", .emoji = "\u{1F648}" },
    .{ .name = "hear_no_evil", .emoji = "\u{1F649}" },
    .{ .name = "speak_no_evil", .emoji = "\u{1F64A}" },

    // Hands and gestures.
    .{ .name = "+1", .emoji = "\u{1F44D}" },
    .{ .name = "thumbsup", .emoji = "\u{1F44D}" },
    .{ .name = "-1", .emoji = "\u{1F44E}" },
    .{ .name = "thumbsdown", .emoji = "\u{1F44E}" },
    .{ .name = "ok_hand", .emoji = "\u{1F44C}" },
    .{ .name = "clap", .emoji = "\u{1F44F}" },
    .{ .name = "raised_hands", .emoji = "\u{1F64C}" },
    .{ .name = "pray", .emoji = "\u{1F64F}" },
    .{ .name = "muscle", .emoji = "\u{1F4AA}" },
    .{ .name = "point_right", .emoji = "\u{1F449}" },
    .{ .name = "point_left", .emoji = "\u{1F448}" },
    .{ .name = "point_up", .emoji = "\u{261D}\u{FE0F}" },
    .{ .name = "point_down", .emoji = "\u{1F447}" },
    .{ .name = "wave", .emoji = "\u{1F44B}" },
    .{ .name = "handshake", .emoji = "\u{1F91D}" },
    .{ .name = "crossed_fingers", .emoji = "\u{1F91E}" },
    .{ .name = "writing_hand", .emoji = "\u{270D}\u{FE0F}" },
    .{ .name = "eyes", .emoji = "\u{1F440}" },
    .{ .name = "brain", .emoji = "\u{1F9E0}" },

    // Hearts and symbols people use as status.
    .{ .name = "broken_heart", .emoji = "\u{1F494}" },
    .{ .name = "sparkling_heart", .emoji = "\u{1F496}" },
    .{ .name = "blue_heart", .emoji = "\u{1F499}" },
    .{ .name = "green_heart", .emoji = "\u{1F49A}" },
    .{ .name = "yellow_heart", .emoji = "\u{1F49B}" },
    .{ .name = "purple_heart", .emoji = "\u{1F49C}" },
    .{ .name = "orange_heart", .emoji = "\u{1F9E1}" },
    .{ .name = "black_heart", .emoji = "\u{1F5A4}" },
    .{ .name = "white_heart", .emoji = "\u{1F90D}" },

    // Status, CI and review vocabulary.
    .{ .name = "white_check_mark", .emoji = "\u{2705}" },
    .{ .name = "heavy_check_mark", .emoji = "\u{2714}\u{FE0F}" },
    .{ .name = "x", .emoji = "\u{274C}" },
    .{ .name = "negative_squared_cross_mark", .emoji = "\u{274E}" },
    .{ .name = "warning", .emoji = "\u{26A0}\u{FE0F}" },
    .{ .name = "bangbang", .emoji = "\u{203C}\u{FE0F}" },
    .{ .name = "question", .emoji = "\u{2753}" },
    .{ .name = "exclamation", .emoji = "\u{2757}" },
    .{ .name = "no_entry", .emoji = "\u{26D4}" },
    .{ .name = "no_entry_sign", .emoji = "\u{1F6AB}" },
    .{ .name = "construction", .emoji = "\u{1F6A7}" },
    .{ .name = "recycle", .emoji = "\u{267B}\u{FE0F}" },
    .{ .name = "sparkles", .emoji = "\u{2728}" },
    .{ .name = "boom", .emoji = "\u{1F4A5}" },
    .{ .name = "fire", .emoji = "\u{1F525}" },
    .{ .name = "zap", .emoji = "\u{26A1}" },
    .{ .name = "star", .emoji = "\u{2B50}" },
    .{ .name = "star2", .emoji = "\u{1F31F}" },
    .{ .name = "100", .emoji = "\u{1F4AF}" },
    .{ .name = "tada", .emoji = "\u{1F389}" },
    .{ .name = "confetti_ball", .emoji = "\u{1F38A}" },
    .{ .name = "trophy", .emoji = "\u{1F3C6}" },
    .{ .name = "medal", .emoji = "\u{1F3C5}" },
    .{ .name = "rocket", .emoji = "\u{1F680}" },
    .{ .name = "ship", .emoji = "\u{1F6A2}" },
    .{ .name = "anchor", .emoji = "\u{2693}" },
    .{ .name = "hourglass", .emoji = "\u{231B}" },
    .{ .name = "hourglass_flowing_sand", .emoji = "\u{23F3}" },
    .{ .name = "alarm_clock", .emoji = "\u{23F0}" },
    .{ .name = "stopwatch", .emoji = "\u{23F1}\u{FE0F}" },
    .{ .name = "snail", .emoji = "\u{1F40C}" },
    .{ .name = "turtle", .emoji = "\u{1F422}" },

    // Engineering props.
    .{ .name = "bug", .emoji = "\u{1F41B}" },
    .{ .name = "beetle", .emoji = "\u{1FAB2}" },
    .{ .name = "wrench", .emoji = "\u{1F527}" },
    .{ .name = "hammer", .emoji = "\u{1F528}" },
    .{ .name = "hammer_and_wrench", .emoji = "\u{1F6E0}\u{FE0F}" },
    .{ .name = "nut_and_bolt", .emoji = "\u{1F529}" },
    .{ .name = "gear", .emoji = "\u{2699}\u{FE0F}" },
    .{ .name = "lock", .emoji = "\u{1F512}" },
    .{ .name = "unlock", .emoji = "\u{1F513}" },
    .{ .name = "key", .emoji = "\u{1F511}" },
    .{ .name = "shield", .emoji = "\u{1F6E1}\u{FE0F}" },
    .{ .name = "mag", .emoji = "\u{1F50D}" },
    .{ .name = "bulb", .emoji = "\u{1F4A1}" },
    .{ .name = "package", .emoji = "\u{1F4E6}" },
    .{ .name = "wastebasket", .emoji = "\u{1F5D1}\u{FE0F}" },
    .{ .name = "pushpin", .emoji = "\u{1F4CC}" },
    .{ .name = "paperclip", .emoji = "\u{1F4CE}" },
    .{ .name = "memo", .emoji = "\u{1F4DD}" },
    .{ .name = "pencil2", .emoji = "\u{270F}\u{FE0F}" },
    .{ .name = "book", .emoji = "\u{1F4D6}" },
    .{ .name = "books", .emoji = "\u{1F4DA}" },
    .{ .name = "clipboard", .emoji = "\u{1F4CB}" },
    .{ .name = "chart_with_upwards_trend", .emoji = "\u{1F4C8}" },
    .{ .name = "chart_with_downwards_trend", .emoji = "\u{1F4C9}" },
    .{ .name = "bar_chart", .emoji = "\u{1F4CA}" },
    .{ .name = "calendar", .emoji = "\u{1F4C5}" },
    .{ .name = "file_folder", .emoji = "\u{1F4C1}" },
    .{ .name = "floppy_disk", .emoji = "\u{1F4BE}" },
    .{ .name = "computer", .emoji = "\u{1F4BB}" },
    .{ .name = "keyboard", .emoji = "\u{2328}\u{FE0F}" },
    .{ .name = "iphone", .emoji = "\u{1F4F1}" },
    .{ .name = "satellite", .emoji = "\u{1F6F0}\u{FE0F}" },
    .{ .name = "telescope", .emoji = "\u{1F52D}" },
    .{ .name = "microscope", .emoji = "\u{1F52C}" },
    .{ .name = "test_tube", .emoji = "\u{1F9EA}" },
    .{ .name = "dna", .emoji = "\u{1F9EC}" },
    .{ .name = "magnet", .emoji = "\u{1F9F2}" },
    .{ .name = "link", .emoji = "\u{1F517}" },
    .{ .name = "mailbox", .emoji = "\u{1F4EB}" },
    .{ .name = "email", .emoji = "\u{1F4E7}" },
    .{ .name = "bell", .emoji = "\u{1F514}" },
    .{ .name = "no_bell", .emoji = "\u{1F515}" },
    .{ .name = "loudspeaker", .emoji = "\u{1F4E3}" },
    .{ .name = "mega", .emoji = "\u{1F4E2}" },
    .{ .name = "speech_balloon", .emoji = "\u{1F4AC}" },
    .{ .name = "thought_balloon", .emoji = "\u{1F4AD}" },
    .{ .name = "zzz", .emoji = "\u{1F4A4}" },

    // Arrows and geometry that read as direction in prose.
    .{ .name = "arrow_right", .emoji = "\u{27A1}\u{FE0F}" },
    .{ .name = "arrow_left", .emoji = "\u{2B05}\u{FE0F}" },
    .{ .name = "arrow_up", .emoji = "\u{2B06}\u{FE0F}" },
    .{ .name = "arrow_down", .emoji = "\u{2B07}\u{FE0F}" },
    .{ .name = "arrows_counterclockwise", .emoji = "\u{1F504}" },
    .{ .name = "repeat", .emoji = "\u{1F501}" },
    .{ .name = "red_circle", .emoji = "\u{1F534}" },
    .{ .name = "large_blue_circle", .emoji = "\u{1F535}" },
    .{ .name = "green_circle", .emoji = "\u{1F7E2}" },
    .{ .name = "yellow_circle", .emoji = "\u{1F7E1}" },
    .{ .name = "orange_circle", .emoji = "\u{1F7E0}" },
    .{ .name = "purple_circle", .emoji = "\u{1F7E3}" },
    .{ .name = "white_circle", .emoji = "\u{26AA}" },
    .{ .name = "black_circle", .emoji = "\u{26AB}" },

    // Weather, nature and food, the long tail people still reach for.
    .{ .name = "sunny", .emoji = "\u{2600}\u{FE0F}" },
    .{ .name = "cloud", .emoji = "\u{2601}\u{FE0F}" },
    .{ .name = "umbrella", .emoji = "\u{2602}\u{FE0F}" },
    .{ .name = "snowflake", .emoji = "\u{2744}\u{FE0F}" },
    .{ .name = "rainbow", .emoji = "\u{1F308}" },
    .{ .name = "ocean", .emoji = "\u{1F30A}" },
    .{ .name = "earth_africa", .emoji = "\u{1F30D}" },
    .{ .name = "earth_americas", .emoji = "\u{1F30E}" },
    .{ .name = "earth_asia", .emoji = "\u{1F30F}" },
    .{ .name = "moon", .emoji = "\u{1F314}" },
    .{ .name = "seedling", .emoji = "\u{1F331}" },
    .{ .name = "herb", .emoji = "\u{1F33F}" },
    .{ .name = "four_leaf_clover", .emoji = "\u{1F340}" },
    .{ .name = "maple_leaf", .emoji = "\u{1F341}" },
    .{ .name = "cactus", .emoji = "\u{1F335}" },
    .{ .name = "mushroom", .emoji = "\u{1F344}" },
    .{ .name = "coffee", .emoji = "\u{2615}" },
    .{ .name = "tea", .emoji = "\u{1F375}" },
    .{ .name = "beer", .emoji = "\u{1F37A}" },
    .{ .name = "beers", .emoji = "\u{1F37B}" },
    .{ .name = "champagne", .emoji = "\u{1F37E}" },
    .{ .name = "pizza", .emoji = "\u{1F355}" },
    .{ .name = "hamburger", .emoji = "\u{1F354}" },
    .{ .name = "taco", .emoji = "\u{1F32E}" },
    .{ .name = "cake", .emoji = "\u{1F370}" },
    .{ .name = "birthday", .emoji = "\u{1F382}" },
    .{ .name = "cookie", .emoji = "\u{1F36A}" },
    .{ .name = "candy", .emoji = "\u{1F36C}" },
    .{ .name = "apple", .emoji = "\u{1F34E}" },
    .{ .name = "banana", .emoji = "\u{1F34C}" },
    .{ .name = "cat", .emoji = "\u{1F431}" },
    .{ .name = "dog", .emoji = "\u{1F436}" },
    .{ .name = "penguin", .emoji = "\u{1F427}" },
    .{ .name = "bird", .emoji = "\u{1F426}" },
    .{ .name = "fish", .emoji = "\u{1F41F}" },
    .{ .name = "whale", .emoji = "\u{1F433}" },
    .{ .name = "dolphin", .emoji = "\u{1F42C}" },
    .{ .name = "unicorn", .emoji = "\u{1F984}" },
    .{ .name = "dragon", .emoji = "\u{1F409}" },
    .{ .name = "octopus", .emoji = "\u{1F419}" },
    .{ .name = "snake", .emoji = "\u{1F40D}" },
    .{ .name = "bee", .emoji = "\u{1F41D}" },
    .{ .name = "ant", .emoji = "\u{1F41C}" },
    .{ .name = "crab", .emoji = "\u{1F980}" },
};

/// Every shortcode name the table knows, for the suggestion popup and for
/// `/help`-style listings. Sorted is not promised: the table's own order is
/// grouped by theme, which is the order a human reads it in.
pub fn names() []const Entry {
    return &TABLE;
}

// ── tests ──

test "matchAtClosingColon substitutes the documented worked example" {
    const text = "hello :heart:";
    const m = matchAtClosingColon(text, text.len).?;
    try testing.expectEqual(@as(usize, 6), m.start);
    try testing.expectEqual(text.len, m.end);
    try testing.expectEqualStrings("\u{2764}\u{FE0F}", m.emoji);
}

test "matchAtClosingColon accepts a shortcode that starts the input" {
    const text = ":rocket:";
    const m = matchAtClosingColon(text, text.len).?;
    try testing.expectEqual(@as(usize, 0), m.start);
    try testing.expectEqualStrings("\u{1F680}", m.emoji);
}

test "matchAtClosingColon refuses a colon inside a word or a URL" {
    // The docs' own counter-example: a `:` inside a word or URL is not a
    // shortcode. `http://x:heart:` has `p` before the opening colon in the
    // scheme, and `a:heart:` has `a` -- both are name bytes, so neither
    // token begins at a boundary.
    try testing.expect(matchAtClosingColon("a:heart:", 8) == null);
    try testing.expect(matchAtClosingColon("see http:heart:", 15) == null);
}

test "matchAtClosingColon allows a boundary that is not a space" {
    // "must start the input or follow a space" is the rule stated for prose;
    // the operative test is that the preceding byte cannot be part of a
    // name, so an opening bracket is a boundary too.
    const text = "(:heart:";
    const m = matchAtClosingColon(text, text.len).?;
    try testing.expectEqual(@as(usize, 1), m.start);
}

test "matchAtClosingColon refuses an unknown name and leaves the text alone" {
    try testing.expect(matchAtClosingColon("x :benchtuinotanemoji:", 22) == null);
}

test "matchAtClosingColon refuses a bare double colon and a one-character name" {
    try testing.expect(matchAtClosingColon("::", 2) == null);
    try testing.expect(matchAtClosingColon(":x:", 3) == null);
}

test "matchAtClosingColon requires the cursor to sit just after a colon" {
    try testing.expect(matchAtClosingColon("hello :heart:", 12) == null);
    try testing.expect(matchAtClosingColon("", 0) == null);
    try testing.expect(matchAtClosingColon("hello :heart:", 99) == null);
}

test "lookup is case-insensitive and knows the plus-one spelling" {
    try testing.expectEqualStrings("\u{2764}\u{FE0F}", lookup("Heart").?);
    try testing.expectEqualStrings("\u{1F44D}", lookup("+1").?);
    try testing.expectEqualStrings("\u{1F44D}", lookup("thumbsup").?);
    try testing.expect(lookup("definitely_not_an_emoji_name") == null);
}

test "the table has no duplicate names and every emoji is valid utf8" {
    for (TABLE, 0..) |a, i| {
        try testing.expect(a.name.len > 0);
        try testing.expect(a.name.len <= MAX_NAME_LEN);
        try testing.expect(std.unicode.utf8ValidateSlice(a.emoji));
        for (TABLE[i + 1 ..]) |b| {
            if (std.mem.eql(u8, a.name, b.name)) {
                std.debug.print("duplicate shortcode name: {s}\n", .{a.name});
                return error.DuplicateShortcode;
            }
        }
    }
}

test "every table name is made only of name bytes, so it can be typed" {
    for (TABLE) |entry| {
        for (entry.name) |c| try testing.expect(isNameByte(c));
    }
}
