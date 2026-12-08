#!/usr/bin/env python3
"""Drive a child process through a pseudo-terminal.

This is the part of the interactive tier that makes a CLI believe it is
talking to a human at a terminal.  The child gets a real pty as its
controlling terminal, so `isatty()` is true, raw mode works, SIGWINCH is
deliverable, and the terminal's own state (echo, cursor visibility, the
alternate screen) is observable from this side after the child is gone.

Python standard library only: `pty`, `os`, `select`, `termios`, `struct`,
`fcntl`, `signal`.

What the class gives a scenario
-------------------------------
    send(text)              type bytes at the keyboard
    send_key(name)          type one named key (see KEYS)
    paste(text)             bracketed paste: one block, not N keystrokes
    resize(cols, rows)      TIOCSWINSZ on the pty + SIGWINCH to the group
    expect(substring, t)    pump output until the rendered screen shows it
    wait_quiet(seconds, t)  pump output until it goes silent
    wait_exit(t)            pump output until the child exits
    close()                 EOF the keyboard, then kill the whole group

Every read goes through the VT screen model, so `screen` is always the text a
user would be looking at and `raw` is the untouched byte stream (which the
no-raw-escape scenarios need).

The hard rule on teardown is that the *process group* dies, not just the
child.  A TUI spawns shells, hooks and MCP servers; killing the leader alone
leaves them holding the pty open and the harness blocks forever on read.
"""

import errno
import fcntl
import os
import pty
import select
import signal
import struct
import termios
import time

import vt

# Keystrokes a scenario may name.  The escape spellings are the ones an
# xterm-compatible terminal sends in its default (normal keypad) mode, which
# is what TERM=xterm-256color advertises.
KEYS = {
    "enter": b"\r",
    "return": b"\r",
    "newline": b"\n",
    "tab": b"\t",
    "shift-tab": b"\x1b[Z",
    "backspace": b"\x7f",
    "escape": b"\x1b",
    "esc": b"\x1b",
    "up": b"\x1b[A",
    "down": b"\x1b[B",
    "right": b"\x1b[C",
    "left": b"\x1b[D",
    "home": b"\x1b[H",
    "end": b"\x1b[F",
    "pageup": b"\x1b[5~",
    "pagedown": b"\x1b[6~",
    "delete": b"\x1b[3~",
    "ctrl-a": b"\x01",
    "ctrl-b": b"\x02",
    "ctrl-c": b"\x03",
    "ctrl-d": b"\x04",
    "ctrl-e": b"\x05",
    "ctrl-g": b"\x07",
    "ctrl-j": b"\n",
    "ctrl-k": b"\x0b",
    "ctrl-l": b"\x0c",
    "ctrl-n": b"\x0e",
    "ctrl-o": b"\x0f",
    "ctrl-p": b"\x10",
    "ctrl-r": b"\x12",
    "ctrl-s": b"\x13",
    "ctrl-t": b"\x14",
    "ctrl-u": b"\x15",
    "ctrl-v": b"\x16",
    "ctrl-w": b"\x17",
    "ctrl-x": b"\x18",
    "ctrl-y": b"\x19",
    "ctrl-z": b"\x1a",
    # The documented spelling of "undo last input edit".  A terminal sends
    # the same byte for `Ctrl+_` and `Ctrl+Shift+-`, which is why the docs
    # list the two together.
    "ctrl-underscore": b"\x1f",
    "alt-enter": b"\x1b\r",
    # A literal backslash followed by Enter: the documented way to continue a
    # prompt onto a second line.
    "backslash-enter": b"\\\r",
}

PASTE_START = b"\x1b[200~"
PASTE_END = b"\x1b[201~"

READ_CHUNK = 65536


class ExitInfo(object):
    def __init__(self, exit_code, signalled, timed_out):
        self.exit_code = exit_code
        self.signalled = signalled
        self.timed_out = timed_out


class PtySession(object):
    def __init__(self, argv, env, cwd, cols=100, rows=30, scrollback_limit=4000,
                 stdin_text=None):
        self.argv = argv
        self.env = env
        self.cwd = cwd
        # When set, the child's fd 0 is a pipe carrying this text while fd 1
        # and fd 2 stay on the pty: "piped stdin with a TTY stdout", which is
        # a documented case and NOT the same thing as a fully headless run.
        self.stdin_text = stdin_text
        self.cols = cols
        self.rows = rows
        self.screen = vt.Screen(cols=cols, rows=rows, scrollback_limit=scrollback_limit)
        self.raw = bytearray()
        self.pid = None
        self.master = None
        self.exit_code = None
        self.signalled = None
        self.eof = False
        self.closed_stdin = False
        self.start_error = None
        self.termios_after_exit = None
        self.last_output_at = 0.0
        # Every distinct non-blank line this terminal has ever rendered, in the
        # order it first appeared.  A TUI paints an overlay -- a help page, a
        # cost report, a permission dialog -- and then paints over it again, so
        # the final grid plus the scrollback is NOT "what the user saw"; it is
        # only what they were still looking at when the scenario ended.  This
        # is the surface `output_contains` asks about.
        self.seen_lines = {}
        self.seen_line_limit = 40000

    # --------------------------------------------------------------- spawn
    def start(self):
        read_fd = write_fd = None
        if self.stdin_text is not None:
            read_fd, write_fd = os.pipe()
        pid, master = pty.fork()
        if pid == 0:
            # Child: the pty is already the controlling terminal and stdio.
            try:
                os.chdir(self.cwd)
                _set_size(0, self.cols, self.rows)
                if read_fd is not None:
                    os.close(write_fd)
                    os.dup2(read_fd, 0)
                    os.close(read_fd)
                os.execve(self.argv[0], self.argv, self.env)
            except BaseException:
                os._exit(127)
        if read_fd is not None:
            os.close(read_fd)
            data = self.stdin_text
            os.write(write_fd, data.encode("utf-8") if isinstance(data, str) else data)
            os.close(write_fd)
        self.pid = pid
        self.master = master
        _set_size(master, self.cols, self.rows)
        flags = fcntl.fcntl(master, fcntl.F_GETFL)
        fcntl.fcntl(master, fcntl.F_SETFL, flags | os.O_NONBLOCK)
        self.last_output_at = time.time()
        return self

    # ----------------------------------------------------------- keyboard
    def send(self, text):
        data = text.encode("utf-8") if isinstance(text, str) else text
        self._write(data)

    def send_key(self, name):
        key = KEYS.get(name.lower())
        if key is None:
            raise KeyError("unknown key %r (known: %s)" % (name, ", ".join(sorted(KEYS))))
        self._write(key)

    def paste(self, text):
        """Send one bracketed-paste block, the way a terminal delivers a paste."""
        body = text.encode("utf-8") if isinstance(text, str) else text
        self._write(PASTE_START + body + PASTE_END)

    def _write(self, data):
        if self.master is None:
            return
        view = memoryview(data)
        while view:
            try:
                written = os.write(self.master, view)
            except OSError as err:
                if err.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    select.select([], [self.master], [], 0.5)
                    continue
                if err.errno in (errno.EIO, errno.EBADF, errno.EPIPE):
                    self.eof = True
                    return
                raise
            view = view[written:]

    def close_stdin(self):
        """Send EOF without closing the master, so output can still be read.

        Writing the VEOF character (^D) is the only way to deliver EOF through
        a pty line discipline; closing the master would also tear down the
        read side and lose whatever the child printed on its way out.
        """
        self.closed_stdin = True
        self._write(b"\x04")

    # ------------------------------------------------------------- resize
    def resize(self, cols, rows):
        self.cols = cols
        self.rows = rows
        _set_size(self.master, cols, rows)
        self.screen.resize(cols, rows)
        # pty(4) raises SIGWINCH on the foreground group itself, but a child
        # that put itself in its own group (or a platform that is lazy about
        # it) would miss it, so signal the group explicitly as well.
        self.signal_group(signal.SIGWINCH)

    def signal_group(self, signum):
        if self.pid is None:
            return
        try:
            os.killpg(os.getpgid(self.pid), signum)
        except OSError:
            try:
                os.kill(self.pid, signum)
            except OSError:
                pass

    # -------------------------------------------------------------- output
    def pump(self, timeout):
        """Read whatever is available for up to `timeout` seconds."""
        if self.master is None or self.eof:
            time.sleep(min(timeout, 0.02))
            return 0
        try:
            ready, _, _ = select.select([self.master], [], [], max(0.0, timeout))
        except (OSError, ValueError):
            self.eof = True
            return 0
        if not ready:
            return 0
        total = 0
        while True:
            try:
                data = os.read(self.master, READ_CHUNK)
            except OSError as err:
                if err.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    break
                self.eof = True
                break
            if not data:
                self.eof = True
                break
            self.raw.extend(data)
            self.screen.feed(data)
            self._remember_lines()
            total += len(data)
            self.last_output_at = time.time()
            if len(data) < READ_CHUNK:
                break
        return total

    def _remember_lines(self):
        """Record the lines currently on the grid as 'seen at some point'."""
        if len(self.seen_lines) >= self.seen_line_limit:
            return
        for row in range(self.screen.rows):
            line = self.screen.line(row)
            if line and line not in self.seen_lines:
                self.seen_lines[line] = True

    def screen_text(self):
        return self.screen.text()

    def all_text(self):
        """Everything this terminal has ever shown, overlays included."""
        return "\n".join(list(self.seen_lines) + [self.screen.line(r)
                                                  for r in range(self.screen.rows)])

    def raw_text(self):
        return bytes(self.raw).decode("utf-8", "replace")

    # ---------------------------------------------------------- expecting
    def expect(self, needle, timeout=15.0, where="any"):
        """Pump until `needle` shows up; return True, or False on timeout.

        `where` is "screen" (only what is on the grid now), "all" (scrollback
        too) or "any" (either).  A TUI that scrolls its transcript can push an
        answer off the top of the grid, so "any" is the sane default.
        """
        deadline = time.time() + timeout
        while True:
            if self._matches(needle, where):
                return True
            if time.time() >= deadline:
                return self._matches(needle, where)
            self.pump(min(0.1, max(0.01, deadline - time.time())))
            if self.eof and not self._pending():
                # Drain anything still buffered, then give up.
                self.pump(0.05)
                return self._matches(needle, where)

    def _pending(self):
        try:
            ready, _, _ = select.select([self.master], [], [], 0)
            return bool(ready)
        except (OSError, ValueError):
            return False

    def _matches(self, needle, where):
        if where in ("screen", "any") and needle in self.screen_text():
            return True
        if where in ("all", "any") and needle in self.all_text():
            return True
        return False

    def wait_quiet(self, quiet=0.6, timeout=15.0):
        """Pump until the child has produced nothing for `quiet` seconds."""
        deadline = time.time() + timeout
        self.pump(0.05)
        while time.time() < deadline:
            if time.time() - self.last_output_at >= quiet:
                return True
            self.pump(0.05)
            if self.eof:
                return True
        return False

    def wait_exit(self, timeout=15.0):
        """Pump until the child exits; return True if it did."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            self.pump(0.05)
            if self.reap(block=False):
                self.pump(0.2)
                self.pump(0.05)
                return True
        return self.reap(block=False)

    def is_running(self):
        if self.exit_code is not None or self.signalled is not None:
            return False
        return not self.reap(block=False)

    def reap(self, block=False):
        """Collect the child's status if it is gone.  True once it has exited."""
        if self.pid is None:
            return True
        if self.exit_code is not None or self.signalled is not None:
            return True
        try:
            pid, status = os.waitpid(self.pid, 0 if block else os.WNOHANG)
        except ChildProcessError:
            self.exit_code = self.exit_code if self.exit_code is not None else -1
            return True
        if pid == 0:
            return False
        if os.WIFSIGNALED(status):
            self.signalled = os.WTERMSIG(status)
            self.exit_code = 128 + self.signalled
        elif os.WIFEXITED(status):
            self.exit_code = os.WEXITSTATUS(status)
        else:
            self.exit_code = -1
        return True

    # -------------------------------------------------------------- state
    def capture_termios(self):
        """Snapshot the pty's line discipline, for the restore-on-exit check.

        A TUI puts the terminal in raw mode (echo off, canonical off) while it
        runs and must put it back on the way out.  The settings live on the
        pty itself, so they are readable from the master after the child is
        gone -- which is exactly the oracle for "the shell is still usable".
        """
        if self.master is None:
            return None
        try:
            attrs = termios.tcgetattr(self.master)
        except (termios.error, OSError):
            return None
        iflag, oflag, cflag, lflag, ispeed, ospeed, cc = attrs
        return {
            "echo": bool(lflag & termios.ECHO),
            "icanon": bool(lflag & termios.ICANON),
            "isig": bool(lflag & termios.ISIG),
            "opost": bool(oflag & termios.OPOST),
            "icrnl": bool(iflag & termios.ICRNL),
        }

    # ------------------------------------------------------------ teardown
    def close(self, grace=1.0):
        """Kill the whole process group, drain, and reap.

        Nothing the child spawned may outlive the scenario: a backgrounded
        shell command or an MCP server holding the pty open would block the
        next read forever and leak into the next scenario.
        """
        if self.pid is None:
            return
        if not self.reap(block=False):
            self.signal_group(signal.SIGTERM)
            deadline = time.time() + grace
            while time.time() < deadline:
                self.pump(0.05)
                if self.reap(block=False):
                    break
            if not self.reap(block=False):
                self.signal_group(signal.SIGKILL)
                deadline = time.time() + grace
                while time.time() < deadline:
                    self.pump(0.05)
                    if self.reap(block=False):
                        break
        # One last drain, then the terminal state the child left behind.
        self.pump(0.1)
        self.termios_after_exit = self.capture_termios()
        # Belt and braces: a second group kill catches anything re-parented.
        try:
            os.killpg(os.getpgid(self.pid), signal.SIGKILL)
        except OSError:
            pass
        if self.master is not None:
            try:
                os.close(self.master)
            except OSError:
                pass
            self.master = None

    def info(self):
        return ExitInfo(self.exit_code, self.signalled, False)


def _set_size(fd, cols, rows):
    try:
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    except (OSError, ValueError):
        pass


def get_size(fd):
    try:
        packed = fcntl.ioctl(fd, termios.TIOCGWINSZ, struct.pack("HHHH", 0, 0, 0, 0))
    except (OSError, ValueError):
        return None
    rows, cols, _, _ = struct.unpack("HHHH", packed)
    return cols, rows
