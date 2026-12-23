const std = @import("std");

pub const SystemTheme = enum {
    dark,
    light,
};

pub const ThemeName = enum {
    dark,
    light,
    dark_daltonized,
    light_daltonized,
    dark_ansi,
    light_ansi,
};

pub const ThemeSetting = enum {
    auto,
    dark,
    light,
    dark_daltonized,
    light_daltonized,
    dark_ansi,
    light_ansi,
};

pub const Role = enum {
    reset,
    bold,
    italic,
    bold_italic,
    dim,
    underline,
    brand_accent,
    brand_accent_bold,
    brand_accent_dim,
    link,
    path,
    code_comment,
    code_keyword,
    code_string,
    status_bg,
    error_prefix,
    prompt,
    warning,
    overlay_border,
    overlay_header,
    overlay_label,
    overlay_value,
    overlay_active,
    overlay_context,
    overlay_selection_bg,
    overlay_selection_fg,
    overlay_search,
    overlay_hint,
    /// Rules and borders that are not the composer (brand `border`).
    border,
    /// Background of the user-message bar and of a selected row (brand `raised`).
    raised_bg,
    /// Background of a panel (brand `surface`).
    surface_bg,
    /// Secondary text: hints, arguments, line numbers (brand `muted`).
    muted,
    /// A decision is needed: approval pending, a dialog that asks (brand `sand`).
    decision,
    /// Added lines in a diff.
    added,
    /// Removed lines in a diff.
    removed,
    /// Inline `code` spans in a reply.
    inline_code,
    /// The words that changed inside an added diff line.
    added_word,
    /// The words that changed inside a removed diff line.
    removed_word,
};

const Palette = struct {
    brand_accent: []const u8,
    brand_accent_bold: []const u8,
    brand_accent_dim: []const u8,
    link: []const u8,
    path: []const u8,
    code_comment: []const u8,
    code_keyword: []const u8,
    code_string: []const u8,
    status_bg: []const u8,
    error_prefix: []const u8,
    prompt: []const u8,
    warning: []const u8,
    overlay_border: []const u8,
    overlay_header: []const u8,
    overlay_label: []const u8,
    overlay_value: []const u8,
    overlay_active: []const u8,
    overlay_context: []const u8,
    overlay_selection_bg: []const u8,
    overlay_selection_fg: []const u8,
    overlay_search: []const u8,
    overlay_hint: []const u8,
    border: []const u8,
    raised_bg: []const u8,
    surface_bg: []const u8,
    muted: []const u8,
    decision: []const u8,
    added: []const u8,
    removed: []const u8,
    inline_code: []const u8,
    added_word: []const u8,
    removed_word: []const u8,
};

/// The brand's colour tokens (zcode Brand Book, page 06 "Terminal UI").
/// The dark palette is built from these and nothing else; the other
/// palettes are the same roles re-expressed for their background or their
/// colour depth. Mint is the only brand colour; rose, sand, leaf, sky and
/// orchid are signal colours and carry meaning only.
const brand = struct {
    /// #5FD4A0 -- prompt, cursor, selected row, tool bullet, approvals, success.
    const mint = "\x1b[38;2;95;212;160m";
    const mint_bold = "\x1b[1;38;2;95;212;160m";
    /// #3A8062 -- lower composer rule, secondary accents.
    const mint_dim = "\x1b[38;2;58;128;98m";
    /// #0B1216 -- the background; as a foreground, text on a mint or rose fill.
    const ink = "\x1b[38;2;11;18;22m";
    /// #121B21 -- panels.
    const surface_bg = "\x1b[48;2;18;27;33m";
    /// #1A262E -- user-message bar, selected-row background.
    const raised_bg = "\x1b[48;2;26;38;46m";
    /// #2A3942 -- rules and borders that are not the composer.
    const border = "\x1b[38;2;42;57;66m";
    /// #E6EDF1 -- primary text.
    const text = "\x1b[38;2;230;237;241m";
    /// #8A9AA5 -- secondary text: hints, labels, list markers, comments.
    /// Hard-coded paint code draws muted text with SGR dim; a role sets the
    /// colour itself, because a role must replace the colour before it and
    /// an attribute such as dim would linger into the next role instead.
    const muted = "\x1b[38;2;138;154;165m";
    /// #D95F72 -- failure, denial, removed lines.
    const rose = "\x1b[38;2;217;95;114m";
    const rose_bg = "\x1b[48;2;217;95;114m";
    /// #D7AF87 -- a decision is needed, warnings.
    const sand = "\x1b[38;5;180m";
    /// #87D787 -- added lines, paths.
    const leaf = "\x1b[38;5;114m";
    const leaf_bg = "\x1b[48;5;114m";
    /// #5FAFFF -- links only.
    const sky = "\x1b[38;5;75m";
    /// #D787D7 -- code keywords only.
    const orchid = "\x1b[38;5;176m";
};

const bold = "\x1b[1m";
const underline = "\x1b[4m";
/// The terminal's own foreground: plain text that must read on any background.
const default_fg = "\x1b[39m";

const dark_palette = Palette{
    .brand_accent = brand.mint,
    .brand_accent_bold = brand.mint_bold,
    .brand_accent_dim = brand.mint_dim,
    .link = brand.sky ++ underline,
    .path = brand.leaf,
    .code_comment = brand.muted,
    .code_keyword = brand.orchid,
    .code_string = default_fg,
    .status_bg = brand.raised_bg ++ brand.text,
    .error_prefix = brand.rose,
    // Brand: mint marks the prompt, the selected row and anything else
    // that means "your turn".
    .prompt = brand.mint ++ bold,
    .warning = brand.sand,
    .overlay_border = brand.border,
    .overlay_header = default_fg ++ bold,
    .overlay_label = brand.muted,
    .overlay_value = default_fg,
    .overlay_active = brand.mint,
    .overlay_context = brand.muted,
    .overlay_selection_bg = brand.raised_bg,
    .overlay_selection_fg = brand.mint ++ bold,
    .overlay_search = brand.mint,
    .overlay_hint = brand.muted,
    .border = brand.border,
    .raised_bg = brand.raised_bg,
    .surface_bg = brand.surface_bg,
    .muted = brand.muted,
    .decision = brand.sand,
    .added = brand.leaf,
    .removed = brand.rose,
    // Raised is the user-message bar and the selected row; a code span sits
    // on the panel background instead, so it never reads as either.
    .inline_code = brand.surface_bg ++ brand.text,
    // The changed words of a changed line: the line's own signal colour
    // filled in, with ink text on it.
    .added_word = brand.leaf_bg ++ brand.ink,
    .removed_word = brand.rose_bg ++ brand.ink,
};

/// The brand on a light background. Bright mint (#5FD4A0) is 1.8:1 on
/// white, so it is kept for filled shapes only; text and rules use a darker
/// mint. Every text colour here is at least 4.5:1 on white (#FFFFFF) and on
/// the raised grey (#ECEFF1).
const brand_light = struct {
    /// #187A53 -- 5.3:1 on white, 4.6:1 on raised.
    const mint = "\x1b[38;2;24;122;83m";
    const mint_bold = "\x1b[1;38;2;24;122;83m";
    /// #4E9E7B -- the lower composer rule: lighter than mint, so quieter.
    const mint_dim = "\x1b[38;2;78;158;123m";
    /// #F5F7F8
    const surface_bg = "\x1b[48;2;245;247;248m";
    /// #ECEFF1
    const raised_bg = "\x1b[48;2;236;239;241m";
    /// #C2CCD3
    const border = "\x1b[38;2;194;204;211m";
    /// #5E6B74 -- 5.5:1 on white, 4.8:1 on raised.
    const muted = "\x1b[38;2;94;107;116m";
    /// #B53A4E -- 5.7:1
    const rose = "\x1b[38;2;181;58;78m";
    /// #8A5A1E -- 5.9:1
    const sand = "\x1b[38;2;138;90;30m";
    /// #2B7530 -- 5.7:1
    const leaf = "\x1b[38;2;43;117;48m";
    const leaf_bg = "\x1b[48;2;43;117;48m";
    const rose_bg = "\x1b[48;2;181;58;78m";
    /// #FFFFFF -- text on a filled shape (the changed words of a diff line).
    const on_fill = "\x1b[38;2;255;255;255m";
    /// #1565C0 -- 5.8:1
    const sky = "\x1b[38;2;21;101;192m";
    /// #8E3A8E -- 6.7:1
    const orchid = "\x1b[38;2;142;58;142m";
};

const light_palette = Palette{
    .brand_accent = brand_light.mint,
    .brand_accent_bold = brand_light.mint_bold,
    .brand_accent_dim = brand_light.mint_dim,
    .link = brand_light.sky ++ underline,
    .path = brand_light.leaf,
    .code_comment = brand_light.muted,
    .code_keyword = brand_light.orchid,
    .code_string = default_fg,
    .status_bg = brand_light.raised_bg ++ brand.ink,
    .error_prefix = brand_light.rose,
    .prompt = brand_light.mint ++ bold,
    .warning = brand_light.sand,
    .overlay_border = brand_light.border,
    .overlay_header = default_fg ++ bold,
    .overlay_label = brand_light.muted,
    .overlay_value = default_fg,
    .overlay_active = brand_light.mint,
    .overlay_context = brand_light.muted,
    .overlay_selection_bg = brand_light.raised_bg,
    .overlay_selection_fg = brand_light.mint ++ bold,
    .overlay_search = brand_light.mint,
    .overlay_hint = brand_light.muted,
    .border = brand_light.border,
    .raised_bg = brand_light.raised_bg,
    .surface_bg = brand_light.surface_bg,
    .muted = brand_light.muted,
    .decision = brand_light.sand,
    .added = brand_light.leaf,
    .removed = brand_light.rose,
    .inline_code = brand_light.surface_bg ++ brand.ink,
    .added_word = brand_light.leaf_bg ++ brand_light.on_fill,
    .removed_word = brand_light.rose_bg ++ brand_light.on_fill,
};

/// Daltonized: the brand, except that every good/bad pair -- added and
/// removed lines, approve and deny, success and failure -- is blue against
/// orange (Okabe-Ito), which stays apart under protanopia and deuteranopia.
/// Mint against rose does not: for a deuteranope they differ in lightness
/// only.
const dalton = struct {
    /// #56B4E9 -- added, on dark.
    const blue = "\x1b[38;2;86;180;233m";
    /// #E69F00 -- removed, failure, denial, on dark.
    const orange = "\x1b[38;2;230;159;0m";
    const orange_bg = "\x1b[48;2;230;159;0m";
    /// #006AA6 -- added, on light (5.8:1 on white).
    const blue_light = "\x1b[38;2;0;106;166m";
    /// #A35200 -- removed, failure, denial, on light (5.6:1 on white).
    const orange_light = "\x1b[38;2;163;82;0m";
    const blue_bg = "\x1b[48;2;86;180;233m";
    const blue_light_bg = "\x1b[48;2;0;106;166m";
    const orange_light_bg = "\x1b[48;2;163;82;0m";
};

const dark_daltonized_palette = Palette{
    .brand_accent = brand.mint,
    .brand_accent_bold = brand.mint_bold,
    .brand_accent_dim = brand.mint_dim,
    .link = brand.sky ++ underline,
    .path = brand.leaf,
    .code_comment = brand.muted,
    .code_keyword = brand.orchid,
    .code_string = default_fg,
    .status_bg = brand.raised_bg ++ brand.text,
    .error_prefix = dalton.orange,
    .prompt = brand.mint ++ bold,
    .warning = brand.sand,
    .overlay_border = brand.border,
    .overlay_header = default_fg ++ bold,
    .overlay_label = brand.muted,
    .overlay_value = default_fg,
    .overlay_active = brand.mint,
    .overlay_context = brand.muted,
    .overlay_selection_bg = brand.raised_bg,
    .overlay_selection_fg = brand.mint ++ bold,
    .overlay_search = brand.mint,
    .overlay_hint = brand.muted,
    .border = brand.border,
    .raised_bg = brand.raised_bg,
    .surface_bg = brand.surface_bg,
    .muted = brand.muted,
    .decision = brand.sand,
    .added = dalton.blue,
    .removed = dalton.orange,
    .inline_code = brand.surface_bg ++ brand.text,
    .added_word = dalton.blue_bg ++ brand.ink,
    .removed_word = dalton.orange_bg ++ brand.ink,
};

const light_daltonized_palette = Palette{
    .brand_accent = brand_light.mint,
    .brand_accent_bold = brand_light.mint_bold,
    .brand_accent_dim = brand_light.mint_dim,
    .link = brand_light.sky ++ underline,
    .path = brand_light.leaf,
    .code_comment = brand_light.muted,
    .code_keyword = brand_light.orchid,
    .code_string = default_fg,
    .status_bg = brand_light.raised_bg ++ brand.ink,
    .error_prefix = dalton.orange_light,
    .prompt = brand_light.mint ++ bold,
    .warning = brand_light.sand,
    .overlay_border = brand_light.border,
    .overlay_header = default_fg ++ bold,
    .overlay_label = brand_light.muted,
    .overlay_value = default_fg,
    .overlay_active = brand_light.mint,
    .overlay_context = brand_light.muted,
    .overlay_selection_bg = brand_light.raised_bg,
    .overlay_selection_fg = brand_light.mint ++ bold,
    .overlay_search = brand_light.mint,
    .overlay_hint = brand_light.muted,
    .border = brand_light.border,
    .raised_bg = brand_light.raised_bg,
    .surface_bg = brand_light.surface_bg,
    .muted = brand_light.muted,
    .decision = brand_light.sand,
    .added = dalton.blue_light,
    .removed = dalton.orange_light,
    .inline_code = brand_light.surface_bg ++ brand.ink,
    .added_word = dalton.blue_light_bg ++ brand_light.on_fill,
    .removed_word = dalton.orange_light_bg ++ brand_light.on_fill,
};

/// The brand in the 16-colour set, for terminals (and tmux) that cannot show
/// truecolor: mint is green, rose red, sand yellow, leaf green, sky blue,
/// orchid magenta; the raised bar is the bright-black background. Every
/// escape here is a 16-colour SGR so these palettes are safe at any depth.
const dark_ansi_palette = Palette{
    .brand_accent = "\x1b[92m",
    .brand_accent_bold = "\x1b[1;92m",
    .brand_accent_dim = "\x1b[32m",
    .link = "\x1b[94m" ++ underline,
    .path = "\x1b[32m",
    .code_comment = "\x1b[90m",
    .code_keyword = "\x1b[95m",
    .code_string = default_fg,
    .status_bg = "\x1b[100m\x1b[97m",
    .error_prefix = "\x1b[91m",
    .prompt = "\x1b[92m" ++ bold,
    .warning = "\x1b[33m",
    .overlay_border = "\x1b[90m",
    .overlay_header = default_fg ++ bold,
    .overlay_label = "\x1b[90m",
    .overlay_value = default_fg,
    .overlay_active = "\x1b[92m",
    .overlay_context = "\x1b[90m",
    .overlay_selection_bg = "\x1b[100m",
    .overlay_selection_fg = "\x1b[92m" ++ bold,
    .overlay_search = "\x1b[92m",
    .overlay_hint = "\x1b[90m",
    .border = "\x1b[90m",
    .raised_bg = "\x1b[100m",
    .surface_bg = "\x1b[40m",
    .muted = "\x1b[90m",
    .decision = "\x1b[33m",
    .added = "\x1b[32m",
    .removed = "\x1b[91m",
    .inline_code = "\x1b[40m\x1b[97m",
    .added_word = "\x1b[42m\x1b[30m",
    .removed_word = "\x1b[41m\x1b[97m",
};

const light_ansi_palette = Palette{
    .brand_accent = "\x1b[32m",
    .brand_accent_bold = "\x1b[1;32m",
    .brand_accent_dim = "\x1b[92m",
    .link = "\x1b[34m" ++ underline,
    .path = "\x1b[32m",
    .code_comment = "\x1b[90m",
    .code_keyword = "\x1b[35m",
    .code_string = default_fg,
    .status_bg = "\x1b[47m\x1b[30m",
    .error_prefix = "\x1b[31m",
    .prompt = "\x1b[32m" ++ bold,
    .warning = "\x1b[33m",
    .overlay_border = "\x1b[90m",
    .overlay_header = default_fg ++ bold,
    .overlay_label = "\x1b[90m",
    .overlay_value = default_fg,
    .overlay_active = "\x1b[32m",
    .overlay_context = "\x1b[90m",
    .overlay_selection_bg = "\x1b[47m",
    .overlay_selection_fg = "\x1b[32m" ++ bold,
    .overlay_search = "\x1b[32m",
    .overlay_hint = "\x1b[90m",
    .border = "\x1b[90m",
    .raised_bg = "\x1b[47m",
    .surface_bg = "\x1b[107m",
    .muted = "\x1b[90m",
    .decision = "\x1b[33m",
    .added = "\x1b[32m",
    .removed = "\x1b[31m",
    .inline_code = "\x1b[107m\x1b[30m",
    .added_word = "\x1b[42m\x1b[97m",
    .removed_word = "\x1b[41m\x1b[97m",
};

pub fn detectSystemTheme() SystemTheme {
    const raw = @import("env.zig").getenv("COLORFGBG") orelse return .dark;
    var it = std.mem.splitScalar(u8, raw, ';');
    var last: ?[]const u8 = null;
    while (it.next()) |part| last = part;
    const bg = last orelse return .dark;
    const bg_num = std.fmt.parseInt(u8, bg, 10) catch return .dark;
    if (bg_num <= 6 or bg_num == 8) return .dark;
    if (bg_num <= 15) return .light;
    return .dark;
}

pub fn resolveSetting(setting: ThemeSetting) ThemeName {
    return switch (setting) {
        .auto => switch (detectSystemTheme()) {
            .dark => .dark,
            .light => .light,
        },
        .dark => .dark,
        .light => .light,
        .dark_daltonized => .dark_daltonized,
        .light_daltonized => .light_daltonized,
        .dark_ansi => .dark_ansi,
        .light_ansi => .light_ansi,
    };
}

pub fn parseThemeName(raw: []const u8) ?ThemeName {
    return switch (normalize(raw) orelse return null) {
        .dark => .dark,
        .light => .light,
        .dark_daltonized => .dark_daltonized,
        .light_daltonized => .light_daltonized,
        .dark_ansi => .dark_ansi,
        .light_ansi => .light_ansi,
        .auto => null,
    };
}

pub fn parseThemeSetting(raw: []const u8) ?ThemeSetting {
    return normalize(raw);
}

fn normalize(raw: []const u8) ?ThemeSetting {
    if (raw.len == 0 or raw.len > 32) return null;
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    for (raw) |ch| {
        if (len >= buf.len) return null;
        buf[len] = switch (ch) {
            'A'...'Z' => std.ascii.toLower(ch),
            '-' => '_',
            else => ch,
        };
        len += 1;
    }
    const normalized = buf[0..len];
    if (std.mem.eql(u8, normalized, "auto")) return .auto;
    if (std.mem.eql(u8, normalized, "dark")) return .dark;
    if (std.mem.eql(u8, normalized, "light")) return .light;
    if (std.mem.eql(u8, normalized, "dark_daltonized")) return .dark_daltonized;
    if (std.mem.eql(u8, normalized, "light_daltonized")) return .light_daltonized;
    if (std.mem.eql(u8, normalized, "dark_ansi")) return .dark_ansi;
    if (std.mem.eql(u8, normalized, "light_ansi")) return .light_ansi;
    return null;
}

pub fn formatThemeName(theme: ThemeName) []const u8 {
    return switch (theme) {
        .dark => "dark",
        .light => "light",
        .dark_daltonized => "dark-daltonized",
        .light_daltonized => "light-daltonized",
        .dark_ansi => "dark-ansi",
        .light_ansi => "light-ansi",
    };
}

pub fn formatThemeSetting(setting: ThemeSetting) []const u8 {
    return switch (setting) {
        .auto => "auto",
        .dark => "dark",
        .light => "light",
        .dark_daltonized => "dark-daltonized",
        .light_daltonized => "light-daltonized",
        .dark_ansi => "dark-ansi",
        .light_ansi => "light-ansi",
    };
}

pub fn themeFromOptions(options: anytype) ThemeName {
    const info = @typeInfo(@TypeOf(options));
    switch (info) {
        .pointer => |ptr| {
            if (@hasField(ptr.child, "theme")) return options.*.theme;
            if (@hasField(ptr.child, "theme_setting")) return resolveSetting(options.*.theme_setting);
        },
        else => {
            if (@hasField(@TypeOf(options), "theme")) return options.theme;
            if (@hasField(@TypeOf(options), "theme_setting")) return resolveSetting(options.theme_setting);
        },
    }
    // Options that do not name a theme (a formatter's fixed render options)
    // paint in the session's; a comptime caller gets the default.
    if (@inComptime()) return .dark;
    return active_style.theme;
}

/// What a painter may put on the wire, and in which theme -- the one place
/// that knows the NO_COLOR split (https://no-color.org):
///
///   * `color` and `attributes`: the theme's palette.
///   * `attributes` only -- NO_COLOR, FORCE_COLOR=0, `ui_color_enabled =
///     false`: no colour at all, but text attributes (bold, dim, italic,
///     underline, inverse) still carry the structure. Every role resolves to
///     its attribute-only form (`monoAnsi`): mint and the signal colours
///     drop out, a muted role is dim, a decision or a failure bold, a link
///     underlined, a selected row inverse.
///   * neither -- TERM=dumb, output that is not a terminal: no escape
///     sequence at all, so every role and every attribute is "".
///
/// Painters ask a `Style` for every escape they write (`sgr`), so none of
/// them needs to know which of the three it is painting in.
pub const Style = struct {
    theme: ThemeName = .dark,
    /// Colour (foreground and background SGR) may be emitted.
    color: bool = true,
    /// Text attributes may be emitted. Off means no escape at all, colour
    /// included, whatever `color` says.
    attributes: bool = true,

    /// No styling at all: TERM=dumb, or output that is not a terminal.
    pub const plain: Style = .{ .color = false, .attributes = false };

    /// The escape sequence for `role` in this style: the theme's, its
    /// attribute-only form with colour off, "" with styling off.
    pub fn sgr(self: Style, comptime role: Role) []const u8 {
        if (!self.attributes) return "";
        if (!self.color) return monoAnsi(role);
        return paletteAnsi(self.theme, role);
    }

    /// Whether this style writes any escape sequence at all.
    pub fn styled(self: Style) bool {
        return self.attributes;
    }

    /// Whether this style writes colour.
    pub fn colored(self: Style) bool {
        return self.attributes and self.color;
    }

    /// The style a REPL `Options`-like value asks for -- `theme` or
    /// `theme_setting`, and `color_enabled` -- within what the session
    /// allows (`activeStyle`), the environment (NO_COLOR: no colour;
    /// TERM=dumb: nothing) and the terminal (stdout not a tty: nothing).
    pub fn fromOptions(options: anytype) Style {
        var style = active_style;
        style.theme = themeFromOptions(options);
        if (!optionsColorEnabled(options)) style.color = false;
        const env = @import("env.zig");
        // Honour the NO_COLOR informal standard: any non-empty value
        // disables colour, whatever the --color flag or config say.
        if (env.getenv("NO_COLOR")) |v| {
            if (v.len > 0) style.color = false;
        }
        // A dumb terminal cannot show SGR at all, and output that is not a
        // terminal is not painted.
        if (env.getenv("TERM")) |term| {
            if (std.mem.eql(u8, term, "dumb")) style.attributes = false;
        }
        if (std.c.isatty(std.Io.File.stdout().handle) == 0) style.attributes = false;
        if (!style.attributes) style.color = false;
        return style;
    }
};

pub fn optionsColorEnabled(options: anytype) bool {
    const T = @TypeOf(options);
    switch (@typeInfo(T)) {
        .pointer => |ptr| {
            if (@hasField(ptr.child, "color_enabled")) return options.*.color_enabled;
        },
        .@"struct" => {
            if (@hasField(T, "color_enabled")) return options.color_enabled;
        },
        else => {},
    }
    return true;
}

/// The style the interactive session paints with. Set at session start
/// (`setActiveStyle`, from the config and the environment) and again when
/// the theme changes; read by every surface that has no options value at
/// hand, and the ceiling `Style.fromOptions` works within. Defaults to full
/// styling in the dark theme, so tests and one-shot paths that never set it
/// keep their palettes.
var active_style: Style = .{};

pub fn setActiveStyle(style: Style) void {
    active_style = style;
}

pub fn activeStyle() Style {
    return active_style;
}

/// `role` in the active session's style.
pub fn activeAnsi(comptime role: Role) []const u8 {
    return active_style.sgr(role);
}

pub fn ansiForOptions(options: anytype, comptime role: Role) []const u8 {
    return ansi(themeFromOptions(options), role);
}

/// `role` in `theme`, within what the active session allows: its
/// attribute-only form when the session paints without colour, "" when it
/// paints nothing.
pub fn ansi(theme: ThemeName, comptime role: Role) []const u8 {
    // A comptime caller (a test's expected escape, a constant built from a
    // role) cannot read the runtime switch; it gets the palette, which is
    // what the switch's default of "on" gives at run time too.
    if (@inComptime()) return paletteAnsi(theme, role);
    var style = active_style;
    style.theme = theme;
    return style.sgr(role);
}

fn attributeAnsi(comptime role: Role) ?[]const u8 {
    return switch (role) {
        .reset => "\x1b[0m",
        .bold => "\x1b[1m",
        .italic => "\x1b[3m",
        .bold_italic => "\x1b[1;3m",
        .dim => "\x1b[2m",
        .underline => "\x1b[4m",
        else => null,
    };
}

const inverse = "\x1b[7m";

/// `role` without colour: the text attributes that carry its meaning when
/// colour is off, or "" when plain text does (an added line already says
/// `+`, the prompt already says `❯`). Never a colour parameter.
fn monoAnsi(comptime role: Role) []const u8 {
    if (comptime attributeAnsi(role)) |seq| return seq else return switch (role) {
        .brand_accent => "",
        .brand_accent_bold => bold,
        .brand_accent_dim => "\x1b[2m",
        .link => underline,
        .path => "",
        .code_comment => "\x1b[2m",
        .code_keyword => bold,
        .code_string => "",
        .status_bg => "",
        .error_prefix => bold,
        .prompt => bold,
        .warning => bold,
        .overlay_border => "\x1b[2m",
        .overlay_header => bold,
        .overlay_label => "\x1b[2m",
        .overlay_value => "",
        .overlay_active => bold,
        .overlay_context => "\x1b[2m",
        .overlay_selection_bg => inverse,
        .overlay_selection_fg => bold,
        .overlay_search => bold,
        .overlay_hint => "\x1b[2m",
        .border => "\x1b[2m",
        .raised_bg => "",
        .surface_bg => "",
        .muted => "\x1b[2m",
        .decision => bold,
        .added => "",
        .removed => "",
        .inline_code => "",
        .added_word => inverse,
        .removed_word => inverse,
        else => unreachable,
    };
}

fn paletteAnsi(theme: ThemeName, comptime role: Role) []const u8 {
    if (comptime attributeAnsi(role)) |seq| return seq else return @field(palette(theme).*, @tagName(role));
}

fn palette(theme: ThemeName) *const Palette {
    return switch (theme) {
        .dark => &dark_palette,
        .light => &light_palette,
        .dark_daltonized => &dark_daltonized_palette,
        .light_daltonized => &light_daltonized_palette,
        .dark_ansi => &dark_ansi_palette,
        .light_ansi => &light_ansi_palette,
    };
}

const testing = std.testing;

test "parse theme setting accepts hyphenated names" {
    try testing.expectEqual(ThemeSetting.dark_ansi, parseThemeSetting("dark-ansi").?);
    try testing.expectEqual(ThemeSetting.light_daltonized, parseThemeSetting("LIGHT-daltonized").?);
    try testing.expect(parseThemeSetting("missing") == null);
}

test "format theme name uses reference-style hyphenated names" {
    try testing.expectEqualStrings("dark-daltonized", formatThemeName(.dark_daltonized));
    try testing.expectEqualStrings("light-ansi", formatThemeSetting(.light_ansi));
}

const all_themes = [_]ThemeName{ .dark, .light, .dark_daltonized, .light_daltonized, .dark_ansi, .light_ansi };

/// The roles that are fixed SGR attributes rather than palette entries.
fn isAttributeRole(comptime name: []const u8) bool {
    const fixed = [_][]const u8{ "reset", "bold", "italic", "bold_italic", "dim", "underline" };
    inline for (fixed) |f| {
        if (comptime std.mem.eql(u8, f, name)) return true;
    }
    return false;
}

test "every palette sets every role" {
    // Every non-attribute role has a palette field (so `ansi` can resolve it),
    // and every theme gives every role a non-empty escape. Instantiating
    // `ansi` for each role also fails the build when a role was added to the
    // enum without an arm in `ansi`'s switch.
    inline for (@typeInfo(Role).@"enum".field_names) |name| {
        if (comptime !isAttributeRole(name)) {
            try testing.expect(@hasField(Palette, name));
        }
        const role = @field(Role, name);
        for (all_themes) |theme| {
            const seq = ansi(theme, role);
            if (seq.len == 0) {
                std.debug.print("theme {s} leaves role {s} empty\n", .{ formatThemeName(theme), name });
            }
            try testing.expect(seq.len > 0);
            try testing.expect(seq[0] == 0x1b);
        }
    }
    inline for (@typeInfo(Palette).@"struct".field_names) |name| {
        try testing.expect(@hasField(Role, name));
        for (all_themes) |theme| {
            try testing.expect(@field(palette(theme).*, name).len > 0);
        }
    }
}

test "dark palette pins the brand tokens" {
    const mint = "\x1b[38;2;95;212;160m";
    const mint_dim = "\x1b[38;2;58;128;98m";
    const ink = "\x1b[38;2;11;18;22m";
    const raised = "\x1b[48;2;26;38;46m";
    const surface = "\x1b[48;2;18;27;33m";
    const border_fg = "\x1b[38;2;42;57;66m";
    const text = "\x1b[38;2;230;237;241m";
    const muted = "\x1b[38;2;138;154;165m";
    const rose = "\x1b[38;2;217;95;114m";
    const sand = "\x1b[38;5;180m";
    const leaf = "\x1b[38;5;114m";
    const sky = "\x1b[38;5;75m";
    const orchid = "\x1b[38;5;176m";
    const b = "\x1b[1m";
    const plain_bold = "\x1b[39m" ++ b;

    const Pin = struct { role: Role, want: []const u8 };
    const pins = [_]Pin{
        .{ .role = .brand_accent, .want = mint },
        .{ .role = .brand_accent_bold, .want = "\x1b[1;38;2;95;212;160m" },
        .{ .role = .brand_accent_dim, .want = mint_dim },
        .{ .role = .link, .want = sky ++ "\x1b[4m" },
        .{ .role = .path, .want = leaf },
        .{ .role = .code_comment, .want = muted },
        .{ .role = .code_keyword, .want = orchid },
        // Strings in code are plain text: orchid (keywords) is the only
        // signal colour code gets.
        .{ .role = .code_string, .want = "\x1b[39m" },
        .{ .role = .status_bg, .want = raised ++ text },
        .{ .role = .error_prefix, .want = rose },
        .{ .role = .prompt, .want = mint ++ b },
        .{ .role = .warning, .want = sand },
        .{ .role = .overlay_border, .want = border_fg },
        .{ .role = .overlay_header, .want = plain_bold },
        .{ .role = .overlay_label, .want = muted },
        .{ .role = .overlay_value, .want = "\x1b[39m" },
        .{ .role = .overlay_active, .want = mint },
        .{ .role = .overlay_context, .want = muted },
        .{ .role = .overlay_selection_bg, .want = raised },
        .{ .role = .overlay_selection_fg, .want = mint ++ b },
        .{ .role = .overlay_search, .want = mint },
        .{ .role = .overlay_hint, .want = muted },
        .{ .role = .border, .want = border_fg },
        .{ .role = .raised_bg, .want = raised },
        .{ .role = .surface_bg, .want = surface },
        .{ .role = .muted, .want = muted },
        .{ .role = .decision, .want = sand },
        .{ .role = .added, .want = leaf },
        .{ .role = .removed, .want = rose },
        .{ .role = .inline_code, .want = surface ++ text },
        .{ .role = .added_word, .want = "\x1b[48;5;114m" ++ ink },
        .{ .role = .removed_word, .want = "\x1b[48;2;217;95;114m" ++ ink },
    };
    // Rose is the brand's #D95F72 wherever the dark theme says "failed".
    try testing.expectEqualStrings(rose, ansi(.dark, .error_prefix));
    inline for (pins) |pin| {
        try testing.expectEqualStrings(pin.want, ansi(.dark, pin.role));
    }

    // Every SGR the dark palette emits is a brand token (or a plain
    // attribute); sky appears only on links.
    const allowed = [_][]const u8{
        "1",                "38;2;138;154;165",  "4",               "39",
        "38;2;95;212;160",  "1;38;2;95;212;160", "48;2;95;212;160", "38;2;58;128;98",
        "38;2;11;18;22",    "48;2;18;27;33",     "48;2;26;38;46",   "38;2;42;57;66",
        "38;2;230;237;241", "38;2;217;95;114",   "48;2;217;95;114", "38;5;180",
        "38;5;114",         "38;5;75",           "38;5;176",        "48;5;114",
    };
    inline for (@typeInfo(Palette).@"struct".field_names) |name| {
        const seq = @field(dark_palette, name);
        var it = std.mem.splitSequence(u8, seq, "\x1b[");
        _ = it.first();
        while (it.next()) |part| {
            try testing.expect(part.len > 1 and part[part.len - 1] == 'm');
            const params = part[0 .. part.len - 1];
            var ok = false;
            for (allowed) |a| {
                if (std.mem.eql(u8, a, params)) ok = true;
            }
            if (!ok) std.debug.print("dark.{s} uses off-brand SGR {s}\n", .{ name, params });
            try testing.expect(ok);
            if (std.mem.eql(u8, params, "38;5;75")) try testing.expectEqualStrings("link", name);
        }
    }
}

test "ansi palettes stay inside the 16-colour set" {
    inline for (@typeInfo(Palette).@"struct".field_names) |name| {
        for ([_]ThemeName{ .dark_ansi, .light_ansi }) |theme| {
            const seq = @field(palette(theme).*, name);
            try testing.expect(std.mem.indexOf(u8, seq, "38;2") == null);
            try testing.expect(std.mem.indexOf(u8, seq, "48;2") == null);
            try testing.expect(std.mem.indexOf(u8, seq, "38;5") == null);
            try testing.expect(std.mem.indexOf(u8, seq, "48;5") == null);
        }
    }
    // Mint is green in 16 colours.
    try testing.expectEqualStrings("\x1b[92m", ansi(.dark_ansi, .brand_accent));
    try testing.expectEqualStrings("\x1b[32m", ansi(.light_ansi, .brand_accent));
}

fn srgbChannelToLinear(c: u8) f64 {
    const v = @as(f64, @floatFromInt(c)) / 255.0;
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
}

fn relativeLuminance(rgb: [3]u8) f64 {
    return 0.2126 * srgbChannelToLinear(rgb[0]) + 0.7152 * srgbChannelToLinear(rgb[1]) + 0.0722 * srgbChannelToLinear(rgb[2]);
}

/// The first truecolor foreground ("38;2;r;g;b") in an escape string.
fn truecolorForeground(seq: []const u8) ?[3]u8 {
    const at = std.mem.indexOf(u8, seq, "38;2;") orelse return null;
    var it = std.mem.splitScalar(u8, seq[at + 5 ..], ';');
    var rgb: [3]u8 = undefined;
    for (&rgb) |*channel| {
        const raw = it.next() orelse return null;
        const end = std.mem.indexOfScalar(u8, raw, 'm') orelse raw.len;
        channel.* = std.fmt.parseInt(u8, raw[0..end], 10) catch return null;
    }
    return rgb;
}

/// The first truecolor background ("48;2;r;g;b") in an escape string.
fn truecolorBackground(seq: []const u8) ?[3]u8 {
    const at = std.mem.indexOf(u8, seq, "48;2;") orelse return null;
    var buf: [64]u8 = undefined;
    const tail = seq[at..@min(seq.len, at + buf.len)];
    @memcpy(buf[0..tail.len], tail);
    buf[0] = '3';
    return truecolorForeground(buf[0..tail.len]);
}

test "light palettes: every text colour reads at 4.5:1 on white and on the raised bar" {
    const white = relativeLuminance(.{ 255, 255, 255 });
    const raised = relativeLuminance(.{ 236, 239, 241 });
    const text_roles = [_]Role{
        .brand_accent,   .brand_accent_bold, .link,         .path,           .code_keyword,
        .error_prefix,   .prompt,            .warning,      .overlay_active, .overlay_selection_fg,
        .overlay_search, .decision,          .added,        .removed,        .code_comment,
        .overlay_label,  .overlay_context,   .overlay_hint, .muted,
    };
    for ([_]ThemeName{ .light, .light_daltonized }) |theme| {
        inline for (text_roles) |role| {
            const rgb = truecolorForeground(ansi(theme, role)).?;
            const l = relativeLuminance(rgb);
            try testing.expect((white + 0.05) / (l + 0.05) >= 4.5);
            try testing.expect((raised + 0.05) / (l + 0.05) >= 4.5);
        }
        // The changed words of a diff line: white text on the filled colour.
        inline for (.{ Role.added_word, Role.removed_word }) |role| {
            const seq = ansi(theme, role);
            try testing.expect(std.mem.indexOf(u8, seq, "38;2;255;255;255") != null);
            const fill = truecolorBackground(seq).?;
            const l = relativeLuminance(fill);
            try testing.expect((white + 0.05) / (l + 0.05) >= 4.5);
        }
    }
}

test "daltonized palettes keep added and removed apart from red-green" {
    // Blue against orange, not leaf against rose.
    try testing.expectEqualStrings("\x1b[38;2;86;180;233m", ansi(.dark_daltonized, .added));
    try testing.expectEqualStrings("\x1b[38;2;230;159;0m", ansi(.dark_daltonized, .removed));
    try testing.expectEqualStrings("\x1b[38;2;0;106;166m", ansi(.light_daltonized, .added));
    try testing.expectEqualStrings("\x1b[38;2;163;82;0m", ansi(.light_daltonized, .removed));
    // Everything else is the brand: mint stays the accent.
    try testing.expectEqualStrings(ansi(.dark, .brand_accent), ansi(.dark_daltonized, .brand_accent));
    try testing.expectEqualStrings(ansi(.light, .brand_accent), ansi(.light_daltonized, .brand_accent));
}

/// Whether an SGR sequence selects a colour: the parameters NO_COLOR is
/// about (30-49, 90-97, 100-107), as `bench/tui/checks.py` counts them.
fn setsAColour(seq: []const u8) bool {
    var it = std.mem.splitSequence(u8, seq, "\x1b[");
    _ = it.first();
    while (it.next()) |part| {
        const params = std.mem.trimEnd(u8, part, "m");
        var p = std.mem.splitScalar(u8, params, ';');
        while (p.next()) |piece| {
            const v = std.fmt.parseInt(u16, piece, 10) catch continue;
            if ((v >= 30 and v <= 49) or (v >= 90 and v <= 97) or (v >= 100 and v <= 107)) return true;
        }
    }
    return false;
}

test "without colour every role keeps its attributes and loses its colour" {
    inline for (@typeInfo(Role).@"enum".field_names) |name| {
        const role = @field(Role, name);
        for (all_themes) |theme| {
            const style = Style{ .theme = theme, .color = false };
            const seq = style.sgr(role);
            if (setsAColour(seq)) std.debug.print("role {s} sets a colour without colour\n", .{name});
            try testing.expect(!setsAColour(seq));
            // The same in every theme: there is nothing left to tell them apart.
            try testing.expectEqualStrings(seq, (Style{ .color = false }).sgr(role));
        }
    }
    // The structure survives: muted text is dim, a decision and a failure
    // bold, a link underlined, a selected row inverse, the attributes
    // themselves untouched.
    const mono = Style{ .color = false };
    try testing.expectEqualStrings("\x1b[2m", mono.sgr(.muted));
    try testing.expectEqualStrings("\x1b[1m", mono.sgr(.decision));
    try testing.expectEqualStrings("\x1b[1m", mono.sgr(.error_prefix));
    try testing.expectEqualStrings("\x1b[4m", mono.sgr(.link));
    try testing.expectEqualStrings("\x1b[7m", mono.sgr(.overlay_selection_bg));
    try testing.expectEqualStrings("\x1b[1m", mono.sgr(.bold));
    try testing.expectEqualStrings("\x1b[0m", mono.sgr(.reset));
    // Mint and the signal colours that a glyph already carries drop out.
    try testing.expectEqualStrings("", mono.sgr(.brand_accent));
    try testing.expectEqualStrings("", mono.sgr(.added));
    try testing.expectEqualStrings("", mono.sgr(.removed));
}

test "with styling off every role and every attribute is empty" {
    inline for (@typeInfo(Role).@"enum".field_names) |name| {
        for (all_themes) |theme| {
            const style = Style{ .theme = theme, .color = true, .attributes = false };
            try testing.expectEqualStrings("", style.sgr(@field(Role, name)));
            try testing.expectEqualStrings("", (Style.plain).sgr(@field(Role, name)));
        }
    }
}

test "ansi follows the active session's style" {
    const saved = activeStyle();
    defer setActiveStyle(saved);
    setActiveStyle(.{ .color = false });
    try testing.expectEqualStrings("\x1b[2m", ansi(.light, .muted));
    try testing.expectEqualStrings("", ansi(.dark, .brand_accent));
    try testing.expectEqualStrings("\x1b[2m", activeAnsi(.muted));
    setActiveStyle(Style.plain);
    try testing.expectEqualStrings("", ansi(.dark, .bold));
    try testing.expectEqualStrings("", activeAnsi(.reset));
    setActiveStyle(.{ .theme = .light });
    try testing.expectEqualStrings(comptime paletteAnsi(.light, .muted), activeAnsi(.muted));
    try testing.expectEqualStrings(comptime paletteAnsi(.dark, .muted), ansi(.dark, .muted));
}

// ── colour discipline ──
//
// Colour reaches the terminal only through the roles above, so every theme,
// NO_COLOR and a dumb terminal apply to it. The test below holds that line
// for the painters: it fails when a colour-selecting escape literal (SGR
// 30-49, 90-97, 100-107, which includes the 256-colour and truecolour
// selectors) appears in the UI sources outside their test blocks. Text
// attributes (bold, dim, italic, underline, inverse, reset) are not colour.
// A new file under src/cli/ must be added to `painter_sources`: the test
// fails until it is.

const PainterSource = struct { path: []const u8, source: []const u8 };

const painter_sources = [_]PainterSource{
    .{ .path = "src/cli/args.zig", .source = @embedFile("../cli/args.zig") },
    .{ .path = "src/cli/completion.zig", .source = @embedFile("../cli/completion.zig") },
    .{ .path = "src/cli/keybindings.zig", .source = @embedFile("../cli/keybindings.zig") },
    .{ .path = "src/cli/project_purge.zig", .source = @embedFile("../cli/project_purge.zig") },
    .{ .path = "src/cli/repl.zig", .source = @embedFile("../cli/repl.zig") },
    .{ .path = "src/cli/repl_agent.zig", .source = @embedFile("../cli/repl_agent.zig") },
    .{ .path = "src/cli/repl_answer.zig", .source = @embedFile("../cli/repl_answer.zig") },
    .{ .path = "src/cli/repl_attachments.zig", .source = @embedFile("../cli/repl_attachments.zig") },
    .{ .path = "src/cli/repl_diff_nav.zig", .source = @embedFile("../cli/repl_diff_nav.zig") },
    .{ .path = "src/cli/repl_edit.zig", .source = @embedFile("../cli/repl_edit.zig") },
    .{ .path = "src/cli/repl_external_editor.zig", .source = @embedFile("../cli/repl_external_editor.zig") },
    .{ .path = "src/cli/repl_footer.zig", .source = @embedFile("../cli/repl_footer.zig") },
    .{ .path = "src/cli/repl_global_search.zig", .source = @embedFile("../cli/repl_global_search.zig") },
    .{ .path = "src/cli/repl_help.zig", .source = @embedFile("../cli/repl_help.zig") },
    .{ .path = "src/cli/repl_history.zig", .source = @embedFile("../cli/repl_history.zig") },
    .{ .path = "src/cli/repl_image_paste.zig", .source = @embedFile("../cli/repl_image_paste.zig") },
    .{ .path = "src/cli/repl_inline.zig", .source = @embedFile("../cli/repl_inline.zig") },
    .{ .path = "src/cli/repl_input.zig", .source = @embedFile("../cli/repl_input.zig") },
    .{ .path = "src/cli/repl_interactive_shell.zig", .source = @embedFile("../cli/repl_interactive_shell.zig") },
    .{ .path = "src/cli/repl_markdown.zig", .source = @embedFile("../cli/repl_markdown.zig") },
    .{ .path = "src/cli/repl_overlay.zig", .source = @embedFile("../cli/repl_overlay.zig") },
    .{ .path = "src/cli/repl_panel.zig", .source = @embedFile("../cli/repl_panel.zig") },
    .{ .path = "src/cli/repl_prompt_editor.zig", .source = @embedFile("../cli/repl_prompt_editor.zig") },
    .{ .path = "src/cli/repl_quick_open.zig", .source = @embedFile("../cli/repl_quick_open.zig") },
    .{ .path = "src/cli/repl_render.zig", .source = @embedFile("../cli/repl_render.zig") },
    .{ .path = "src/cli/repl_report.zig", .source = @embedFile("../cli/repl_report.zig") },
    .{ .path = "src/cli/repl_session.zig", .source = @embedFile("../cli/repl_session.zig") },
    .{ .path = "src/cli/repl_spinner.zig", .source = @embedFile("../cli/repl_spinner.zig") },
    .{ .path = "src/cli/repl_selection.zig", .source = @embedFile("../cli/repl_selection.zig") },
    .{ .path = "src/cli/repl_status_job.zig", .source = @embedFile("../cli/repl_status_job.zig") },
    .{ .path = "src/cli/repl_suspend.zig", .source = @embedFile("../cli/repl_suspend.zig") },
    .{ .path = "src/cli/repl_text_paste.zig", .source = @embedFile("../cli/repl_text_paste.zig") },
    .{ .path = "src/cli/repl_tool_detail.zig", .source = @embedFile("../cli/repl_tool_detail.zig") },
    .{ .path = "src/cli/repl_vim.zig", .source = @embedFile("../cli/repl_vim.zig") },
    .{ .path = "src/cli/worktree_launch.zig", .source = @embedFile("../cli/worktree_launch.zig") },
    .{ .path = "src/cli/ink_components/alternate_screen.zig", .source = @embedFile("../cli/ink_components/alternate_screen.zig") },
    .{ .path = "src/cli/ink_components/assistant_messages.zig", .source = @embedFile("../cli/ink_components/assistant_messages.zig") },
    .{ .path = "src/cli/ink_components/batch11.zig", .source = @embedFile("../cli/ink_components/batch11.zig") },
    .{ .path = "src/cli/ink_components/batch12.zig", .source = @embedFile("../cli/ink_components/batch12.zig") },
    .{ .path = "src/cli/ink_components/batch13.zig", .source = @embedFile("../cli/ink_components/batch13.zig") },
    .{ .path = "src/cli/ink_components/batch14.zig", .source = @embedFile("../cli/ink_components/batch14.zig") },
    .{ .path = "src/cli/ink_components/batch15.zig", .source = @embedFile("../cli/ink_components/batch15.zig") },
    .{ .path = "src/cli/ink_components/batch16.zig", .source = @embedFile("../cli/ink_components/batch16.zig") },
    .{ .path = "src/cli/ink_components/batch6.zig", .source = @embedFile("../cli/ink_components/batch6.zig") },
    .{ .path = "src/cli/ink_components/box.zig", .source = @embedFile("../cli/ink_components/box.zig") },
    .{ .path = "src/cli/ink_components/button.zig", .source = @embedFile("../cli/ink_components/button.zig") },
    .{ .path = "src/cli/ink_components/contexts.zig", .source = @embedFile("../cli/ink_components/contexts.zig") },
    .{ .path = "src/cli/ink_components/dialogs.zig", .source = @embedFile("../cli/ink_components/dialogs.zig") },
    .{ .path = "src/cli/ink_components/error_overview.zig", .source = @embedFile("../cli/ink_components/error_overview.zig") },
    .{ .path = "src/cli/ink_components/link.zig", .source = @embedFile("../cli/ink_components/link.zig") },
    .{ .path = "src/cli/ink_components/newline.zig", .source = @embedFile("../cli/ink_components/newline.zig") },
    .{ .path = "src/cli/ink_components/no_select.zig", .source = @embedFile("../cli/ink_components/no_select.zig") },
    .{ .path = "src/cli/ink_components/raw_ansi.zig", .source = @embedFile("../cli/ink_components/raw_ansi.zig") },
    .{ .path = "src/cli/ink_components/scrollbox.zig", .source = @embedFile("../cli/ink_components/scrollbox.zig") },
    .{ .path = "src/cli/ink_components/spacer.zig", .source = @embedFile("../cli/ink_components/spacer.zig") },
    .{ .path = "src/cli/ink_components/spinner.zig", .source = @embedFile("../cli/ink_components/spinner.zig") },
    .{ .path = "src/cli/ink_components/status_indicators.zig", .source = @embedFile("../cli/ink_components/status_indicators.zig") },
    .{ .path = "src/cli/ink_components/text.zig", .source = @embedFile("../cli/ink_components/text.zig") },
    .{ .path = "src/cli/ink_components/tool_messages.zig", .source = @embedFile("../cli/ink_components/tool_messages.zig") },
    .{ .path = "src/cli/ink_components/user_messages.zig", .source = @embedFile("../cli/ink_components/user_messages.zig") },
    .{ .path = "src/repl_commands.zig", .source = @embedFile("../repl_commands.zig") },
    .{ .path = "src/repl_commands_parity.zig", .source = @embedFile("../repl_commands_parity.zig") },
    .{ .path = "src/core/assistant_render.zig", .source = @embedFile("assistant_render.zig") },
};

/// The escape introducers a Zig string literal can spell ESC with.
const escape_introducers = [_][]const u8{ "\\x1b[", "\\x1B[", "\\u{1b}[", "\\u{1B}[", "\\033[" };

/// Whether the SGR parameter list `params` ("1;38;5;75") selects a colour.
fn paramsSelectColour(params: []const u8) bool {
    var it = std.mem.splitScalar(u8, params, ';');
    while (it.next()) |piece| {
        const v = std.fmt.parseInt(u16, piece, 10) catch continue;
        if ((v >= 30 and v <= 49) or (v >= 90 and v <= 97) or (v >= 100 and v <= 107)) return true;
    }
    return false;
}

/// Whether one line of Zig source spells a colour-selecting SGR literal.
fn lineHasColourLiteral(line: []const u8) bool {
    for (escape_introducers) |intro| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, intro)) |at| {
            from = at + intro.len;
            var end = from;
            while (end < line.len and (std.ascii.isDigit(line[end]) or line[end] == ';')) end += 1;
            if (end < line.len and line[end] == 'm' and paramsSelectColour(line[from..end])) return true;
        }
    }
    return false;
}

/// The 1-based number of the first line of `source`, outside its top-level
/// test blocks and its comment lines, that spells a colour literal; 0 when
/// there is none.
fn firstColourLiteralLine(source: []const u8) usize {
    var it = std.mem.splitScalar(u8, source, '\n');
    var line_no: usize = 0;
    var in_test = false;
    while (it.next()) |line| {
        line_no += 1;
        if (in_test) {
            // zig fmt closes a top-level block with a lone brace in column 0.
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), "}")) in_test = false;
            continue;
        }
        if (std.mem.startsWith(u8, line, "test ") or std.mem.startsWith(u8, line, "test{")) {
            in_test = !std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " \r"), "}");
            continue;
        }
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "//")) continue;
        if (lineHasColourLiteral(line)) return line_no;
    }
    return 0;
}

test "the colour-literal scan finds colour and nothing else" {
    try testing.expect(lineHasColourLiteral("    const red = \"\\x1b[31m\";"));
    try testing.expect(lineHasColourLiteral("    w.writeAll(\"\\x1b[1;38;5;75m\");"));
    try testing.expect(lineHasColourLiteral("    w.writeAll(\"\\x1b[48;2;1;2;3m\");"));
    try testing.expect(lineHasColourLiteral("    w.writeAll(\"\\u{1b}[92m\");"));
    try testing.expect(lineHasColourLiteral("    w.writeAll(\"\\x1b[39m\");"));
    // Attributes, resets and cursor movement are not colour.
    try testing.expect(!lineHasColourLiteral("    w.writeAll(\"\\x1b[1m\\x1b[2m\\x1b[22m\\x1b[0m\\x1b[7m\");"));
    try testing.expect(!lineHasColourLiteral("    w.print(\"\\x1b[{d};1H\\x1b[2K\", .{row});"));
    try testing.expect(!lineHasColourLiteral("    w.writeAll(\"\\x1b[38;5\");"));
    // Test blocks and comment lines are left alone.
    const src =
        \\// "\x1b[31m" in a comment
        \\test "a test may spell colour" {
        \\    const red = "\x1b[31m";
        \\}
        \\const plain = "\x1b[1m";
        \\const red = "\x1b[91m";
    ;
    try testing.expectEqual(@as(usize, 6), firstColourLiteralLine(src));
    try testing.expectEqual(@as(usize, 0), firstColourLiteralLine(src[0..std.mem.indexOf(u8, src, "const red = \"\\x1b[91m").?]));
}

test "the UI sources spell no colour: every colour is a theme role" {
    var failed = false;
    for (painter_sources) |file| {
        const line = firstColourLiteralLine(file.source);
        if (line != 0) {
            std.debug.print("{s}:{d}: a colour escape literal; use a ui_theme role (src/core/ui_theme.zig) instead\n", .{ file.path, line });
            failed = true;
        }
    }
    try testing.expect(!failed);
}

test "every file under src/cli is scanned for colour literals" {
    // Run from the repository root (as `zig build test` is), the directory
    // listing -- subdirectories included -- must match `painter_sources`;
    // from anywhere else there is nothing to compare against.
    const io = testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, "src/cli", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var missing = false;
    var seen: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        seen += 1;
        var path_buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "src/cli/{s}", .{entry.path});
        // The listing spells nested paths with the host's separator.
        std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        var listed = false;
        for (painter_sources) |file| {
            if (std.mem.eql(u8, file.path, path)) listed = true;
        }
        if (!listed) {
            std.debug.print("{s} is not in ui_theme.painter_sources: add it so its colours are checked\n", .{path});
            missing = true;
        }
    }
    try testing.expect(!missing);
    // The walk saw the tree: every listed src/cli file is on disk.
    var listed_cli: usize = 0;
    for (painter_sources) |file| {
        if (std.mem.startsWith(u8, file.path, "src/cli/")) listed_cli += 1;
    }
    try testing.expectEqual(listed_cli, seen);
}
