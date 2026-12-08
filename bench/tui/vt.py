#!/usr/bin/env python3
"""A small VT100/xterm screen model, written for the interactive bench tier.

Why a screen model at all: a TUI does not *print* its state, it *paints* it.
The same final screen can be produced by a thousand different byte streams --
absolute cursor moves, erases, redraws of one line, a full repaint after a
resize.  Asserting on the raw bytes a CLI wrote would be asserting on its
layout and its repaint strategy, which is exactly what this tier must not do.
So the bytes are fed through a terminal emulator and the assertions run
against the *text the user would see*.

What is modelled
----------------
A grid of `rows` x `cols` cells holding plain characters, a cursor, a scroll
region, a primary and an alternate screen, and a scrollback of the lines that
have rolled off the top of the primary screen.  SGR (colour/bold) is parsed
and discarded: this tier never asserts on styling, so colour is noise.

    CSI A B C D E F G H f      cursor movement
    CSI J K X                  erase in display / line / character
    CSI L M                    insert / delete line
    CSI @ P                    insert / delete character
    CSI S T                    scroll up / down
    CSI d                      line position absolute
    CSI r                      set scrolling region (DECSTBM)
    CSI m                      SGR, parsed and dropped
    CSI ? h / ? l              DEC private modes: 1049/47/1047 alt screen,
                               25 cursor visibility, 2004 bracketed paste
    ESC 7 8 D M E c            save/restore cursor, index, reverse index, RIS
    OSC / DCS / APC / PM / SOS swallowed up to their terminator
    charset designators        swallowed

Everything else is dropped rather than rendered, so an unrecognised escape
cannot leak into the text an assertion reads.  `unknown` counts them, which is
how a scenario can notice the emulator is missing something.

The three bits of terminal *state* this tier asserts on -- is the cursor
visible, are we on the alternate screen, is bracketed paste still armed -- are
tracked as plain fields, because "the terminal is left usable on exit" is an
outcome and not a layout.
"""

ESC = 0x1B


class Screen(object):
    def __init__(self, cols=100, rows=30, scrollback_limit=4000):
        self.cols = cols
        self.rows = rows
        self.scrollback_limit = scrollback_limit
        self.scrollback = []
        self.unknown = 0
        self.title = None
        self.bell_count = 0
        self.reset()

    # ------------------------------------------------------------- state
    def reset(self):
        self.grid = self._blank_grid()
        self.alt_grid = None
        self.x = 0
        self.y = 0
        self.saved = (0, 0)
        self.top = 0
        self.bottom = self.rows - 1
        self.cursor_visible = True
        self.alt_screen = False
        self.bracketed_paste = False
        self.wrap_pending = False
        self._buf = bytearray()

    def _blank_grid(self):
        return [[" "] * self.cols for _ in range(self.rows)]

    def resize(self, cols, rows):
        """Resize the grid, keeping the top-left corner of the content.

        A real terminal's reflow is implementation-defined; what matters here
        is that the model does not crash and that the CLI's own repaint after
        SIGWINCH lands on a grid of the new size.
        """
        def fit(grid):
            out = [[" "] * cols for _ in range(rows)]
            for row in range(min(rows, len(grid))):
                for col in range(min(cols, len(grid[row]))):
                    out[row][col] = grid[row][col]
            return out

        self.grid = fit(self.grid)
        if self.alt_grid is not None:
            self.alt_grid = fit(self.alt_grid)
        self.cols = cols
        self.rows = rows
        self.top = 0
        self.bottom = rows - 1
        self.x = min(self.x, cols - 1)
        self.y = min(self.y, rows - 1)
        self.wrap_pending = False

    # -------------------------------------------------------------- text
    def line(self, row):
        return "".join(self.grid[row]).rstrip()

    def text(self):
        """The visible screen as text, trailing blank lines removed."""
        lines = [self.line(row) for row in range(self.rows)]
        while lines and not lines[-1]:
            lines.pop()
        return "\n".join(lines)

    def full_text(self):
        """Scrollback plus the visible screen: everything the user ever saw."""
        return "\n".join(self.scrollback + [self.line(r) for r in range(self.rows)])

    # ------------------------------------------------------------- feeding
    def feed(self, data):
        """Feed bytes.  Safe to call with a partial escape sequence at the end."""
        self._buf.extend(data)
        consumed = 0
        buf = self._buf
        size = len(buf)
        while consumed < size:
            byte = buf[consumed]
            if byte == ESC:
                used = self._escape(buf, consumed)
                if used is None:
                    break  # incomplete; wait for more bytes
                consumed += used
                continue
            if byte < 0x20 or byte == 0x7F:
                self._control(byte)
                consumed += 1
                continue
            # UTF-8: find the whole code point before printing it.
            length = _utf8_len(byte)
            if consumed + length > size:
                break
            chunk = bytes(buf[consumed:consumed + length])
            try:
                self._print(chunk.decode("utf-8"))
            except UnicodeDecodeError:
                self._print("?")
            consumed += length
        del self._buf[:consumed]

    # ------------------------------------------------------------ printing
    def _print(self, text):
        for char in text:
            if self.wrap_pending:
                self.x = 0
                self._line_feed()
                self.wrap_pending = False
            self.grid[self.y][self.x] = char
            if self.x + 1 >= self.cols:
                self.wrap_pending = True
            else:
                self.x += 1

    def _control(self, byte):
        self.wrap_pending = False
        if byte == 0x0A or byte == 0x0B or byte == 0x0C:
            self._line_feed()
        elif byte == 0x0D:
            self.x = 0
        elif byte == 0x08:
            self.x = max(0, self.x - 1)
        elif byte == 0x09:
            self.x = min(self.cols - 1, ((self.x // 8) + 1) * 8)
        elif byte == 0x07:
            self.bell_count += 1
        # NUL, SO/SI, and the rest are dropped.

    def _line_feed(self):
        if self.y == self.bottom:
            self._scroll_up(1)
        elif self.y + 1 < self.rows:
            self.y += 1

    def _scroll_up(self, count):
        for _ in range(count):
            row = self.grid.pop(self.top)
            if not self.alt_screen and self.top == 0:
                self.scrollback.append("".join(row).rstrip())
                if len(self.scrollback) > self.scrollback_limit:
                    del self.scrollback[0:len(self.scrollback) - self.scrollback_limit]
            self.grid.insert(self.bottom, [" "] * self.cols)

    def _scroll_down(self, count):
        for _ in range(count):
            self.grid.pop(self.bottom)
            self.grid.insert(self.top, [" "] * self.cols)

    # ------------------------------------------------------------- escapes
    def _escape(self, buf, start):
        """Handle one escape sequence at `start`; return bytes used, or None."""
        if start + 1 >= len(buf):
            return None
        kind = buf[start + 1]
        if kind == 0x5B:  # CSI
            return self._csi(buf, start)
        if kind == 0x5D or kind == 0x50 or kind == 0x5F or kind == 0x5E or kind == 0x58:
            return self._string_escape(buf, start, osc=(kind == 0x5D))
        if kind in (0x28, 0x29, 0x2A, 0x2B, 0x2D, 0x2E, 0x2F, 0x25):
            # Charset designator: ESC ( B and friends -- two bytes of payload.
            if start + 2 >= len(buf):
                return None
            return 3
        if kind == 0x37:  # ESC 7, save cursor
            self.saved = (self.x, self.y)
            return 2
        if kind == 0x38:  # ESC 8, restore cursor
            self.x, self.y = self.saved
            self.x = min(self.x, self.cols - 1)
            self.y = min(self.y, self.rows - 1)
            return 2
        if kind == 0x44:  # ESC D, index
            self._line_feed()
            return 2
        if kind == 0x45:  # ESC E, next line
            self.x = 0
            self._line_feed()
            return 2
        if kind == 0x4D:  # ESC M, reverse index
            if self.y == self.top:
                self._scroll_down(1)
            else:
                self.y = max(0, self.y - 1)
            return 2
        if kind == 0x63:  # ESC c, hard reset
            self.reset_keep_scrollback()
            return 2
        if kind in (0x3D, 0x3E, 0x37, 0x38):  # DECKPAM/DECKPNM
            return 2
        self.unknown += 1
        return 2

    def reset_keep_scrollback(self):
        saved = self.scrollback
        unknown = self.unknown
        pending = bytes(self._buf)
        self.reset()
        self.scrollback = saved
        self.unknown = unknown
        self._buf = bytearray(pending)

    def _string_escape(self, buf, start, osc):
        """Swallow OSC/DCS/APC/PM/SOS up to BEL or ST, reading the OSC title."""
        index = start + 2
        size = len(buf)
        while index < size:
            if buf[index] == 0x07:
                if osc:
                    self._osc(bytes(buf[start + 2:index]))
                return index - start + 1
            if buf[index] == ESC and index + 1 < size and buf[index + 1] == 0x5C:
                if osc:
                    self._osc(bytes(buf[start + 2:index]))
                return index - start + 2
            if buf[index] == ESC and index + 1 >= size:
                return None
            index += 1
        return None

    def _osc(self, payload):
        try:
            text = payload.decode("utf-8", "replace")
        except Exception:
            return
        parts = text.split(";", 1)
        if parts[0] in ("0", "1", "2") and len(parts) == 2:
            self.title = parts[1]

    def _csi(self, buf, start):
        index = start + 2
        size = len(buf)
        private = b""
        if index < size and buf[index] in (0x3F, 0x3C, 0x3D, 0x3E):
            private = bytes(buf[index:index + 1])
            index += 1
        params_start = index
        while index < size and (0x30 <= buf[index] <= 0x3B):
            index += 1
        intermediate_start = index
        while index < size and (0x20 <= buf[index] <= 0x2F):
            index += 1
        if index >= size:
            return None
        final = buf[index]
        raw = bytes(buf[params_start:intermediate_start]).decode("ascii", "replace")
        params = []
        for piece in raw.split(";"):
            params.append(int(piece) if piece.isdigit() else None)
        self._apply_csi(private, params, chr(final))
        return index - start + 1

    def _param(self, params, position, default):
        if position < len(params) and params[position] is not None:
            return params[position]
        return default

    def _apply_csi(self, private, params, final):
        self.wrap_pending = False
        if private == b"?":
            if final in ("h", "l"):
                self._dec_mode(params, final == "h")
            return
        if private:
            return

        if final == "A":
            self.y = max(0, self.y - self._param(params, 0, 1))
        elif final == "B" or final == "e":
            self.y = min(self.rows - 1, self.y + self._param(params, 0, 1))
        elif final == "C" or final == "a":
            self.x = min(self.cols - 1, self.x + self._param(params, 0, 1))
        elif final == "D":
            self.x = max(0, self.x - self._param(params, 0, 1))
        elif final == "E":
            self.x = 0
            self.y = min(self.rows - 1, self.y + self._param(params, 0, 1))
        elif final == "F":
            self.x = 0
            self.y = max(0, self.y - self._param(params, 0, 1))
        elif final == "G" or final == "`":
            self.x = _clamp(self._param(params, 0, 1) - 1, 0, self.cols - 1)
        elif final == "d":
            self.y = _clamp(self._param(params, 0, 1) - 1, 0, self.rows - 1)
        elif final in ("H", "f"):
            self.y = _clamp(self._param(params, 0, 1) - 1, 0, self.rows - 1)
            self.x = _clamp(self._param(params, 1, 1) - 1, 0, self.cols - 1)
        elif final == "J":
            self._erase_display(self._param(params, 0, 0))
        elif final == "K":
            self._erase_line(self._param(params, 0, 0))
        elif final == "X":
            count = self._param(params, 0, 1)
            for col in range(self.x, min(self.cols, self.x + count)):
                self.grid[self.y][col] = " "
        elif final == "L":
            self._insert_lines(self._param(params, 0, 1))
        elif final == "M":
            self._delete_lines(self._param(params, 0, 1))
        elif final == "@":
            count = self._param(params, 0, 1)
            row = self.grid[self.y]
            for _ in range(count):
                row.insert(self.x, " ")
            del row[self.cols:]
        elif final == "P":
            count = self._param(params, 0, 1)
            row = self.grid[self.y]
            for _ in range(min(count, self.cols - self.x)):
                del row[self.x]
                row.append(" ")
        elif final == "S":
            self._scroll_up(self._param(params, 0, 1))
        elif final == "T":
            self._scroll_down(self._param(params, 0, 1))
        elif final == "r":
            top = _clamp(self._param(params, 0, 1) - 1, 0, self.rows - 1)
            bottom = _clamp(self._param(params, 1, self.rows) - 1, 0, self.rows - 1)
            if top < bottom:
                self.top, self.bottom = top, bottom
            else:
                self.top, self.bottom = 0, self.rows - 1
            self.x = 0
            self.y = self.top
        elif final == "s":
            self.saved = (self.x, self.y)
        elif final == "u":
            self.x, self.y = self.saved
            self.x = min(self.x, self.cols - 1)
            self.y = min(self.y, self.rows - 1)
        elif final in ("m", "n", "c", "t", "h", "l", "q", "p", "x", "I", "Z", "b"):
            pass  # SGR, reports, mode sets we do not model, tab stops
        else:
            self.unknown += 1

    def _dec_mode(self, params, on):
        for value in params:
            if value in (1049, 1047, 47):
                self._switch_screen(on)
            elif value == 25:
                self.cursor_visible = on
            elif value == 2004:
                self.bracketed_paste = on

    def _switch_screen(self, to_alt):
        if to_alt and not self.alt_screen:
            self.alt_grid = self.grid
            self.grid = self._blank_grid()
            self.alt_screen = True
            self.x = 0
            self.y = 0
        elif not to_alt and self.alt_screen:
            self.grid = self.alt_grid or self._blank_grid()
            self.alt_grid = None
            self.alt_screen = False
            self.x = min(self.x, self.cols - 1)
            self.y = min(self.y, self.rows - 1)

    def _erase_display(self, mode):
        if mode == 0:
            self._erase_line(0)
            for row in range(self.y + 1, self.rows):
                self.grid[row] = [" "] * self.cols
        elif mode == 1:
            self._erase_line(1)
            for row in range(0, self.y):
                self.grid[row] = [" "] * self.cols
        elif mode in (2, 3):
            if mode == 3:
                self.scrollback = []
            for row in range(self.rows):
                self.grid[row] = [" "] * self.cols

    def _erase_line(self, mode):
        row = self.grid[self.y]
        if mode == 0:
            for col in range(self.x, self.cols):
                row[col] = " "
        elif mode == 1:
            for col in range(0, min(self.x + 1, self.cols)):
                row[col] = " "
        elif mode == 2:
            self.grid[self.y] = [" "] * self.cols

    def _insert_lines(self, count):
        if not (self.top <= self.y <= self.bottom):
            return
        for _ in range(count):
            self.grid.pop(self.bottom)
            self.grid.insert(self.y, [" "] * self.cols)

    def _delete_lines(self, count):
        if not (self.top <= self.y <= self.bottom):
            return
        for _ in range(count):
            self.grid.pop(self.y)
            self.grid.insert(self.bottom, [" "] * self.cols)


def _clamp(value, low, high):
    return max(low, min(high, value))


def _utf8_len(byte):
    if byte < 0x80:
        return 1
    if byte >= 0xF0:
        return 4
    if byte >= 0xE0:
        return 3
    if byte >= 0xC0:
        return 2
    return 1  # stray continuation byte; treat as one


def strip_escapes(data):
    """Reduce a raw byte stream to its printable text, escapes removed.

    Used by the no-colour scenarios: `TERM=dumb` / `NO_COLOR` must not put raw
    escape sequences on the wire, and the honest way to check that is to look
    at the bytes rather than at the rendered grid.
    """
    if isinstance(data, str):
        data = data.encode("utf-8", "replace")
    screen = Screen(cols=200, rows=50)
    screen.feed(data)
    return screen.full_text()
