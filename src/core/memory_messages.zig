//! Confirmation messages for the `#`-prefix memory-capture input mode.
//!
//! One of three short acknowledgements is shown after a `#` line is appended
//! to the project instruction file. zcode picks the index from `core/rng.zig`
//! (one byte) per the runtime conventions -- never `std.crypto.random.*`.
//!
//! Provenance: the mechanism mirrors the reference's `getSavingMessage()` in
//! `claude-code-main/src/components/messages/UserMemoryInputMessage.tsx:8-10`,
//! and the three strings were originally copied from it. They were replaced
//! on 2026-12-24 with a different, original set; see PROVENANCE.md.

const std = @import("std");

pub const SAVING_MESSAGES = [_][]const u8{ "Saved.", "Remembered.", "Added to memory." };

/// Return one of the three confirmation strings. `pick` is taken modulo the
/// list length so any caller-supplied byte (e.g. a single random byte) maps to
/// a valid entry without bounds-checking at the call site.
pub fn savingMessage(pick: usize) []const u8 {
    return SAVING_MESSAGES[pick % SAVING_MESSAGES.len];
}

const testing = std.testing;

test "savingMessage returns each of the three confirmations" {
    try testing.expectEqualStrings("Saved.", savingMessage(0));
    try testing.expectEqualStrings("Remembered.", savingMessage(1));
    try testing.expectEqualStrings("Added to memory.", savingMessage(2));
}

test "savingMessage wraps out-of-range picks" {
    // 3 % 3 == 0, 4 % 3 == 1, 255 % 3 == 0
    try testing.expectEqualStrings("Saved.", savingMessage(3));
    try testing.expectEqualStrings("Remembered.", savingMessage(4));
    try testing.expectEqualStrings("Saved.", savingMessage(255));
}
