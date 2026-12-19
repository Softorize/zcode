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
    list,
    code_fence,
    code_comment,
    code_keyword,
    code_string,
    code_number,
    status_bg,
    error_prefix,
    prompt,
    heading_rule,
    approve_hl,
    deny_hl,
    heading1,
    heading2,
    heading3,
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
    approval_rail,
    approval_accept_fill,
    approval_deny_fill,
    approval_outline,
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
};

const Palette = struct {
    brand_accent: []const u8,
    brand_accent_bold: []const u8,
    brand_accent_dim: []const u8,
    link: []const u8,
    path: []const u8,
    list: []const u8,
    code_fence: []const u8,
    code_comment: []const u8,
    code_keyword: []const u8,
    code_string: []const u8,
    code_number: []const u8,
    status_bg: []const u8,
    error_prefix: []const u8,
    prompt: []const u8,
    heading_rule: []const u8,
    approve_hl: []const u8,
    deny_hl: []const u8,
    heading1: []const u8,
    heading2: []const u8,
    heading3: []const u8,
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
    approval_rail: []const u8,
    approval_accept_fill: []const u8,
    approval_deny_fill: []const u8,
    approval_outline: []const u8,
    border: []const u8,
    raised_bg: []const u8,
    surface_bg: []const u8,
    muted: []const u8,
    decision: []const u8,
    added: []const u8,
    removed: []const u8,
    inline_code: []const u8,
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
    const mint_bg = "\x1b[48;2;95;212;160m";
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
    .list = brand.muted,
    .code_fence = brand.border,
    .code_comment = brand.muted,
    .code_keyword = brand.orchid,
    .code_string = default_fg,
    .code_number = default_fg,
    .status_bg = brand.raised_bg ++ brand.text,
    .error_prefix = brand.rose,
    // Brand: mint marks the prompt, the selected row and anything else
    // that means "your turn".
    .prompt = brand.mint ++ bold,
    .heading_rule = brand.border,
    .approve_hl = brand.mint ++ bold,
    .deny_hl = brand.rose ++ bold,
    // Headings are structure, not signal: bold text, no colour.
    .heading1 = default_fg ++ bold,
    .heading2 = default_fg ++ bold,
    .heading3 = default_fg ++ bold,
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
    .approval_rail = brand.mint,
    .approval_accept_fill = brand.mint_bg ++ brand.ink ++ bold,
    .approval_deny_fill = brand.rose_bg ++ brand.ink ++ bold,
    .approval_outline = brand.text ++ bold,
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
    .list = brand_light.muted,
    .code_fence = brand_light.border,
    .code_comment = brand_light.muted,
    .code_keyword = brand_light.orchid,
    .code_string = default_fg,
    .code_number = default_fg,
    .status_bg = brand_light.raised_bg ++ brand.ink,
    .error_prefix = brand_light.rose,
    .prompt = brand_light.mint ++ bold,
    .heading_rule = brand_light.border,
    .approve_hl = brand_light.mint ++ bold,
    .deny_hl = brand_light.rose ++ bold,
    .heading1 = default_fg ++ bold,
    .heading2 = default_fg ++ bold,
    .heading3 = default_fg ++ bold,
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
    .approval_rail = brand_light.mint,
    // Fills keep the bright brand colours with ink text, as on dark.
    .approval_accept_fill = brand.mint_bg ++ brand.ink ++ bold,
    .approval_deny_fill = brand.rose_bg ++ brand.ink ++ bold,
    .approval_outline = brand.ink ++ bold,
    .border = brand_light.border,
    .raised_bg = brand_light.raised_bg,
    .surface_bg = brand_light.surface_bg,
    .muted = brand_light.muted,
    .decision = brand_light.sand,
    .added = brand_light.leaf,
    .removed = brand_light.rose,
    .inline_code = brand_light.surface_bg ++ brand.ink,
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
};

const dark_daltonized_palette = Palette{
    .brand_accent = brand.mint,
    .brand_accent_bold = brand.mint_bold,
    .brand_accent_dim = brand.mint_dim,
    .link = brand.sky ++ underline,
    .path = brand.leaf,
    .list = brand.muted,
    .code_fence = brand.border,
    .code_comment = brand.muted,
    .code_keyword = brand.orchid,
    .code_string = default_fg,
    .code_number = default_fg,
    .status_bg = brand.raised_bg ++ brand.text,
    .error_prefix = dalton.orange,
    .prompt = brand.mint ++ bold,
    .heading_rule = brand.border,
    .approve_hl = brand.mint ++ bold,
    .deny_hl = dalton.orange ++ bold,
    .heading1 = default_fg ++ bold,
    .heading2 = default_fg ++ bold,
    .heading3 = default_fg ++ bold,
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
    .approval_rail = brand.mint,
    .approval_accept_fill = brand.mint_bg ++ brand.ink ++ bold,
    .approval_deny_fill = dalton.orange_bg ++ brand.ink ++ bold,
    .approval_outline = brand.text ++ bold,
    .border = brand.border,
    .raised_bg = brand.raised_bg,
    .surface_bg = brand.surface_bg,
    .muted = brand.muted,
    .decision = brand.sand,
    .added = dalton.blue,
    .removed = dalton.orange,
    .inline_code = brand.surface_bg ++ brand.text,
};

const light_daltonized_palette = Palette{
    .brand_accent = brand_light.mint,
    .brand_accent_bold = brand_light.mint_bold,
    .brand_accent_dim = brand_light.mint_dim,
    .link = brand_light.sky ++ underline,
    .path = brand_light.leaf,
    .list = brand_light.muted,
    .code_fence = brand_light.border,
    .code_comment = brand_light.muted,
    .code_keyword = brand_light.orchid,
    .code_string = default_fg,
    .code_number = default_fg,
    .status_bg = brand_light.raised_bg ++ brand.ink,
    .error_prefix = dalton.orange_light,
    .prompt = brand_light.mint ++ bold,
    .heading_rule = brand_light.border,
    .approve_hl = brand_light.mint ++ bold,
    .deny_hl = dalton.orange_light ++ bold,
    .heading1 = default_fg ++ bold,
    .heading2 = default_fg ++ bold,
    .heading3 = default_fg ++ bold,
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
    .approval_rail = brand_light.mint,
    .approval_accept_fill = brand.mint_bg ++ brand.ink ++ bold,
    .approval_deny_fill = dalton.orange_bg ++ brand.ink ++ bold,
    .approval_outline = brand.ink ++ bold,
    .border = brand_light.border,
    .raised_bg = brand_light.raised_bg,
    .surface_bg = brand_light.surface_bg,
    .muted = brand_light.muted,
    .decision = brand_light.sand,
    .added = dalton.blue_light,
    .removed = dalton.orange_light,
    .inline_code = brand_light.surface_bg ++ brand.ink,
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
    .list = "\x1b[90m",
    .code_fence = "\x1b[90m",
    .code_comment = "\x1b[90m",
    .code_keyword = "\x1b[95m",
    .code_string = default_fg,
    .code_number = default_fg,
    .status_bg = "\x1b[100m\x1b[97m",
    .error_prefix = "\x1b[91m",
    .prompt = "\x1b[92m" ++ bold,
    .heading_rule = "\x1b[90m",
    .approve_hl = "\x1b[92m" ++ bold,
    .deny_hl = "\x1b[91m" ++ bold,
    .heading1 = default_fg ++ bold,
    .heading2 = default_fg ++ bold,
    .heading3 = default_fg ++ bold,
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
    .approval_rail = "\x1b[92m",
    .approval_accept_fill = "\x1b[102m\x1b[30m" ++ bold,
    .approval_deny_fill = "\x1b[101m\x1b[30m" ++ bold,
    .approval_outline = "\x1b[97m" ++ bold,
    .border = "\x1b[90m",
    .raised_bg = "\x1b[100m",
    .surface_bg = "\x1b[40m",
    .muted = "\x1b[90m",
    .decision = "\x1b[33m",
    .added = "\x1b[32m",
    .removed = "\x1b[91m",
    .inline_code = "\x1b[40m\x1b[97m",
};

const light_ansi_palette = Palette{
    .brand_accent = "\x1b[32m",
    .brand_accent_bold = "\x1b[1;32m",
    .brand_accent_dim = "\x1b[92m",
    .link = "\x1b[34m" ++ underline,
    .path = "\x1b[32m",
    .list = "\x1b[90m",
    .code_fence = "\x1b[90m",
    .code_comment = "\x1b[90m",
    .code_keyword = "\x1b[35m",
    .code_string = default_fg,
    .code_number = default_fg,
    .status_bg = "\x1b[47m\x1b[30m",
    .error_prefix = "\x1b[31m",
    .prompt = "\x1b[32m" ++ bold,
    .heading_rule = "\x1b[90m",
    .approve_hl = "\x1b[32m" ++ bold,
    .deny_hl = "\x1b[31m" ++ bold,
    .heading1 = default_fg ++ bold,
    .heading2 = default_fg ++ bold,
    .heading3 = default_fg ++ bold,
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
    .approval_rail = "\x1b[32m",
    .approval_accept_fill = "\x1b[102m\x1b[30m" ++ bold,
    .approval_deny_fill = "\x1b[101m\x1b[30m" ++ bold,
    .approval_outline = "\x1b[30m" ++ bold,
    .border = "\x1b[90m",
    .raised_bg = "\x1b[47m",
    .surface_bg = "\x1b[107m",
    .muted = "\x1b[90m",
    .decision = "\x1b[33m",
    .added = "\x1b[32m",
    .removed = "\x1b[31m",
    .inline_code = "\x1b[107m\x1b[30m",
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
    return .dark;
}

/// Process-wide colour switch for the interactive session. Off when the user
/// asked for no colour (NO_COLOR, FORCE_COLOR=0, `ui_color_enabled = false`)
/// or the terminal cannot show it (TERM=dumb). While it is off every role --
/// the attribute roles included -- resolves to "", so a surface that takes its
/// styling from a role paints plain text with no escape sequence at all, even
/// when it has no options to consult. Defaults to on so tests and one-shot
/// paths that never set it keep their palettes.
var color_enabled: bool = true;

pub fn setColorEnabled(enabled: bool) void {
    color_enabled = enabled;
}

pub fn colorEnabled() bool {
    return color_enabled;
}

pub fn ansiForOptions(options: anytype, comptime role: Role) []const u8 {
    return ansi(themeFromOptions(options), role);
}

pub fn ansi(theme: ThemeName, comptime role: Role) []const u8 {
    // A comptime caller (a test's expected escape, a constant built from a
    // role) cannot read the runtime switch; it gets the palette, which is
    // what the switch's default of "on" gives at run time too.
    if (!@inComptime() and !color_enabled) return "";
    return switch (role) {
        .reset => "\x1b[0m",
        .bold => "\x1b[1m",
        .italic => "\x1b[3m",
        .bold_italic => "\x1b[1;3m",
        .dim => "\x1b[2m",
        .underline => "\x1b[4m",
        else => {
            const p = palette(theme);
            return switch (role) {
                .brand_accent => p.brand_accent,
                .brand_accent_bold => p.brand_accent_bold,
                .brand_accent_dim => p.brand_accent_dim,
                .link => p.link,
                .path => p.path,
                .list => p.list,
                .code_fence => p.code_fence,
                .code_comment => p.code_comment,
                .code_keyword => p.code_keyword,
                .code_string => p.code_string,
                .code_number => p.code_number,
                .status_bg => p.status_bg,
                .error_prefix => p.error_prefix,
                .prompt => p.prompt,
                .heading_rule => p.heading_rule,
                .approve_hl => p.approve_hl,
                .deny_hl => p.deny_hl,
                .heading1 => p.heading1,
                .heading2 => p.heading2,
                .heading3 => p.heading3,
                .warning => p.warning,
                .overlay_border => p.overlay_border,
                .overlay_header => p.overlay_header,
                .overlay_label => p.overlay_label,
                .overlay_value => p.overlay_value,
                .overlay_active => p.overlay_active,
                .overlay_context => p.overlay_context,
                .overlay_selection_bg => p.overlay_selection_bg,
                .overlay_selection_fg => p.overlay_selection_fg,
                .overlay_search => p.overlay_search,
                .overlay_hint => p.overlay_hint,
                .approval_rail => p.approval_rail,
                .approval_accept_fill => p.approval_accept_fill,
                .approval_deny_fill => p.approval_deny_fill,
                .approval_outline => p.approval_outline,
                .border => p.border,
                .raised_bg => p.raised_bg,
                .surface_bg => p.surface_bg,
                .muted => p.muted,
                .decision => p.decision,
                .added => p.added,
                .removed => p.removed,
                .inline_code => p.inline_code,
                else => unreachable,
            };
        },
    };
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
        .{ .role = .list, .want = muted },
        .{ .role = .code_fence, .want = border_fg },
        .{ .role = .code_comment, .want = muted },
        .{ .role = .code_keyword, .want = orchid },
        // Strings and numbers in code are plain text: orchid (keywords) is
        // the only signal colour code gets.
        .{ .role = .code_string, .want = "\x1b[39m" },
        .{ .role = .code_number, .want = "\x1b[39m" },
        .{ .role = .status_bg, .want = raised ++ text },
        .{ .role = .error_prefix, .want = rose },
        .{ .role = .prompt, .want = mint ++ b },
        .{ .role = .heading_rule, .want = border_fg },
        .{ .role = .approve_hl, .want = mint ++ b },
        .{ .role = .deny_hl, .want = rose ++ b },
        .{ .role = .heading1, .want = plain_bold },
        .{ .role = .heading2, .want = plain_bold },
        .{ .role = .heading3, .want = plain_bold },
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
        .{ .role = .approval_rail, .want = mint },
        .{ .role = .approval_accept_fill, .want = "\x1b[48;2;95;212;160m" ++ ink ++ b },
        .{ .role = .approval_deny_fill, .want = "\x1b[48;2;217;95;114m" ++ ink ++ b },
        .{ .role = .approval_outline, .want = text ++ b },
        .{ .role = .border, .want = border_fg },
        .{ .role = .raised_bg, .want = raised },
        .{ .role = .surface_bg, .want = surface },
        .{ .role = .muted, .want = muted },
        .{ .role = .decision, .want = sand },
        .{ .role = .added, .want = leaf },
        .{ .role = .removed, .want = rose },
        .{ .role = .inline_code, .want = surface ++ text },
    };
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
        "38;5;114",         "38;5;75",           "38;5;176",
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

test "light palettes: every text colour reads at 4.5:1 on white and on the raised bar" {
    const white = relativeLuminance(.{ 255, 255, 255 });
    const raised = relativeLuminance(.{ 236, 239, 241 });
    const text_roles = [_]Role{
        .brand_accent,    .brand_accent_bold,    .link,           .path,          .code_keyword,
        .error_prefix,    .prompt,               .approve_hl,     .deny_hl,       .warning,
        .overlay_active,  .overlay_selection_fg, .overlay_search, .approval_rail, .decision,
        .added,           .removed,              .list,           .code_comment,  .overlay_label,
        .overlay_context, .overlay_hint,         .muted,
    };
    for ([_]ThemeName{ .light, .light_daltonized }) |theme| {
        inline for (text_roles) |role| {
            const rgb = truecolorForeground(ansi(theme, role)).?;
            const l = relativeLuminance(rgb);
            try testing.expect((white + 0.05) / (l + 0.05) >= 4.5);
            try testing.expect((raised + 0.05) / (l + 0.05) >= 4.5);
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

test "colour switch off resolves every role to nothing" {
    setColorEnabled(false);
    defer setColorEnabled(true);
    inline for (@typeInfo(Role).@"enum".field_names) |name| {
        for (all_themes) |theme| {
            try testing.expectEqualStrings("", ansi(theme, @field(Role, name)));
        }
    }
}
