#!/usr/bin/env python3
"""Visual capture: what each CLI's screen LOOKS like, side by side.

The interactive tier (`runner.py`) deliberately never asserts on wording or
layout.  This tool is the other half: it drives both CLIs through the same
steps, against the same mock and the same sandbox, and records the painted
screen -- characters AND styling -- at every `snapshot` step, so the two can
be compared cell by cell.  It scores nothing and gates nothing; it produces
evidence for a human (or an agent) working on visual parity.

    bench/tui/visual.py                      # every scene, both CLIs
    bench/tui/visual.py --id startup         # one scene (repeatable)
    bench/tui/visual.py --cli zcode          # one CLI
    bench/tui/visual.py --out /tmp/shots     # where the captures go

Scenes live in `bench/tui/visual/<id>.json` and use the scenario format of the
interactive tier, minus `assertions`.  A `snapshot` step takes a `label`.

Per scene and snapshot the tool writes, under `--out`:

    <id>/<nn>-<label>.<cli>.txt   the visible grid as plain text
    <id>/<nn>-<label>.<cli>.sty   the same grid with style runs spelled out
    <id>/<nn>-<label>.diff        a unified diff of the two .sty files
    index.html                    every snapshot, both CLIs, in colour
"""

import argparse
import difflib
import html
import json
import os
import shutil
import signal
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import clis  # noqa: E402
import ptysession  # noqa: E402
import runner  # noqa: E402
import spec as spec_mod  # noqa: E402
import vt  # noqa: E402

sys.path.append(os.path.dirname(HERE))
import mockapi  # noqa: E402

SCENES_DIR = os.path.join(HERE, "visual")

DEFAULT_STYLE = (None, None, frozenset())

_BASIC = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"]


class Cell(str):
    """One painted character that remembers how it was painted."""

    __slots__ = ("style",)

    def __new__(cls, char, style):
        obj = str.__new__(cls, char)
        obj.style = style
        return obj


class StyledScreen(vt.Screen):
    """`vt.Screen` plus SGR tracking: every printed cell carries its style."""

    def reset(self):
        vt.Screen.reset(self)
        self.fg = None
        self.bg = None
        self.attrs = frozenset()

    def _print(self, text):
        style = (self.fg, self.bg, self.attrs)
        if style == DEFAULT_STYLE:
            vt.Screen._print(self, text)
            return
        for char in text:
            if self.wrap_pending:
                self.x = 0
                self._line_feed()
                self.wrap_pending = False
            self.grid[self.y][self.x] = Cell(char, style)
            if self.x + 1 >= self.cols:
                self.wrap_pending = True
            else:
                self.x += 1

    def _apply_csi(self, private, params, final):
        if final == "m" and not private:
            self._sgr([0 if p is None else p for p in params] or [0])
            return
        vt.Screen._apply_csi(self, private, params, final)

    def _sgr(self, params):
        attrs = set(self.attrs)
        index = 0
        names = {1: "bold", 2: "dim", 3: "italic", 4: "underline",
                 7: "inverse", 9: "strike"}
        offs = {22: ("bold", "dim"), 23: ("italic",), 24: ("underline",),
                27: ("inverse",), 29: ("strike",)}
        while index < len(params):
            code = params[index]
            if code == 0:
                attrs.clear()
                self.fg = None
                self.bg = None
            elif code in names:
                attrs.add(names[code])
            elif code in offs:
                for name in offs[code]:
                    attrs.discard(name)
            elif 30 <= code <= 37:
                self.fg = _BASIC[code - 30]
            elif 90 <= code <= 97:
                self.fg = "bright-" + _BASIC[code - 90]
            elif 40 <= code <= 47:
                self.bg = _BASIC[code - 40]
            elif 100 <= code <= 107:
                self.bg = "bright-" + _BASIC[code - 100]
            elif code == 39:
                self.fg = None
            elif code == 49:
                self.bg = None
            elif code in (38, 48):
                colour = None
                if index + 2 < len(params) and params[index + 1] == 5:
                    colour = "c%d" % params[index + 2]
                    index += 2
                elif index + 4 < len(params) and params[index + 1] == 2:
                    colour = "#%02x%02x%02x" % tuple(params[index + 2:index + 5])
                    index += 4
                if code == 38:
                    self.fg = colour
                else:
                    self.bg = colour
            index += 1
        self.attrs = frozenset(attrs)


def cell_style(cell):
    return getattr(cell, "style", DEFAULT_STYLE)


def style_tag(style):
    fg, bg, attrs = style
    parts = []
    if fg:
        parts.append(fg)
    if bg:
        parts.append("on:" + bg)
    parts.extend(sorted(attrs))
    return ",".join(parts)


def grid_rows(screen):
    rows = [list(row) for row in screen.grid]
    while rows and not "".join(rows[-1]).strip():
        rows.pop()
    return rows


def render_plain(rows):
    return "\n".join("".join(row).rstrip() for row in rows) + "\n"


def render_styled(rows):
    """Each line as text with `{style}` markers where the style changes."""
    out = []
    for row in rows:
        end = len(row)
        while end and row[end - 1] == " " and cell_style(row[end - 1]) == DEFAULT_STYLE:
            end -= 1
        line = []
        current = DEFAULT_STYLE
        for cell in row[:end]:
            style = cell_style(cell)
            if style != current:
                line.append("{%s}" % style_tag(style))
                current = style
            line.append(str(cell))
        out.append("".join(line))
    return "\n".join(out) + "\n"


_ANSI16 = {
    "black": "#000000", "red": "#cd3131", "green": "#0dbc79", "yellow": "#e5e510",
    "blue": "#2472c8", "magenta": "#bc3fbc", "cyan": "#11a8cd", "white": "#e5e5e5",
    "bright-black": "#666666", "bright-red": "#f14c4c", "bright-green": "#23d18b",
    "bright-yellow": "#f5f543", "bright-blue": "#3b8eea", "bright-magenta": "#d670d6",
    "bright-cyan": "#29b8db", "bright-white": "#ffffff",
}


def _css_colour(name):
    if name is None:
        return None
    if name.startswith("#"):
        return name
    if name in _ANSI16:
        return _ANSI16[name]
    if name.startswith("c"):
        index = int(name[1:])
        if index < 16:
            return list(_ANSI16.values())[index]
        if index < 232:
            index -= 16
            levels = [0, 95, 135, 175, 215, 255]
            return "#%02x%02x%02x" % (levels[index // 36], levels[(index // 6) % 6],
                                      levels[index % 6])
        grey = 8 + (index - 232) * 10
        return "#%02x%02x%02x" % (grey, grey, grey)
    return None


def render_html(rows):
    out = []
    for row in rows:
        line = []
        current = None
        for cell in row:
            style = cell_style(cell)
            if style != current:
                if current is not None:
                    line.append("</span>")
                fg, bg, attrs = style
                if "inverse" in attrs:
                    fg, bg = (bg or "#1e1e1e"), (fg or "#d4d4d4")
                css = []
                if _css_colour(fg):
                    css.append("color:%s" % _css_colour(fg))
                if _css_colour(bg):
                    css.append("background:%s" % _css_colour(bg))
                if "bold" in attrs:
                    css.append("font-weight:bold")
                if "dim" in attrs:
                    css.append("opacity:.55")
                if "italic" in attrs:
                    css.append("font-style:italic")
                if "underline" in attrs:
                    css.append("text-decoration:underline")
                if "strike" in attrs:
                    css.append("text-decoration:line-through")
                line.append('<span style="%s">' % ";".join(css))
                current = style
            line.append(html.escape(str(cell)))
        if current is not None:
            line.append("</span>")
        out.append("".join(line).rstrip())
    return "\n".join(out)


class OneStep(object):
    """A scenario view that exposes a single step to `runner.drive`."""

    def __init__(self, scenario, step):
        self.steps = [step]
        self.timeout_sec = scenario.timeout_sec


def capture(scenario, cli_name):
    """Drive one scene on one CLI; return [(label, rows)] and an error or None."""
    root = os.path.realpath(tempfile.mkdtemp(prefix="zvis-%s-" % cli_name))
    shots = []
    error = None
    server = None
    serving = False
    session = None
    watchdog = None
    try:
        ctx = runner.RunContext(root)
        ctx.make_dirs()
        server = runner.bind_mock(ctx, scenario)
        cli_spec = clis.build(cli_name, ctx, scenario, scenario.cols, scenario.rows,
                              scenario.term_type)
        mapping = {
            "WORKDIR": ctx.workdir, "TMPDIR": ctx.tmpdir, "HOME": ctx.home,
            "PORT": str(ctx.port), "BASE_URL": ctx.base_url,
            "MODEL": scenario.model, "ID": scenario.id,
        }
        mapping.update(cli_spec.layout.placeholders())
        bound = scenario.bind(mapping)
        cli_spec = clis.build(cli_name, ctx, bound, scenario.cols, scenario.rows,
                              scenario.term_type)
        server.script = mockapi.Script(bound.mock_script())
        threading.Thread(target=server.serve_forever, daemon=True).start()
        serving = True
        runner.apply_setup(ctx, bound, cli_spec.layout, cli_spec.env)
        clis.pregate(cli_name, ctx, bound, cli_spec)

        session = ptysession.PtySession(
            cli_spec.argv, cli_spec.env, ctx.workdir,
            cols=scenario.cols, rows=scenario.rows,
            stdin_text=bound.setup.get("stdin"),
        )
        session.screen = StyledScreen(scenario.cols, scenario.rows)
        session.start()
        deadline = time.time() + scenario.timeout_sec
        watchdog = threading.Timer(
            scenario.timeout_sec + 5,
            lambda: session.signal_group(signal.SIGKILL))
        watchdog.daemon = True
        watchdog.start()

        for step in bound.steps:
            if step["op"] == "snapshot":
                session.wait_quiet(float(step.get("quiet", 0.8)), 15.0)
                shots.append((step.get("label", "shot"), grid_rows(session.screen)))
                continue
            try:
                runner.drive(session, OneStep(bound, step), cli_spec, deadline, [],
                             ctx.workdir)
            except runner.StepError as err:
                error = "%s: expected %s, got %s" % (
                    step["op"], err.failure.expected, err.failure.actual)
                session.wait_quiet(0.5, 5.0)
                shots.append(("FAILED-%s" % step["op"], grid_rows(session.screen)))
                break
    except Exception as err:  # the tool reports, it does not judge
        error = "%s: %s" % (type(err).__name__, err)
    finally:
        if watchdog is not None:
            watchdog.cancel()
        if session is not None:
            try:
                session.close()
            except Exception:
                pass
        if server is not None:
            if serving:
                server.shutdown()
            server.server_close()
        shutil.rmtree(root, ignore_errors=True)
    return shots, error


def scrub(text, cli_name):
    """Blank out what differs for reasons that are not the UI's doing."""
    import re
    text = re.sub(r"/(?:private/)?(?:var|tmp)/[^\s│]*zvis-[a-z]+-[A-Za-z0-9_]+", "<ROOT>", text)
    return text


def load_scenes(ids):
    scenes = []
    for name in sorted(os.listdir(SCENES_DIR)):
        if not name.endswith(".json"):
            continue
        with open(os.path.join(SCENES_DIR, name)) as handle:
            raw = json.load(handle)
        if ids and raw["id"] not in ids:
            continue
        raw.setdefault("title", raw["id"])
        raw.setdefault("doc_url", "https://code.claude.com/docs/en/interactive-mode")
        raw.setdefault("assertions", [])
        raw.setdefault("scored", False)
        raw.setdefault("unscored_reason", "visual capture; nothing is asserted")
        scenes.append(spec_mod.Scenario(raw, os.path.join(SCENES_DIR, name)))
    return scenes


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--id", action="append", default=[])
    parser.add_argument("--cli", choices=("zcode", "reference", "both"), default="both")
    parser.add_argument("--out", default=os.path.join(HERE, "visual-out"))
    parser.add_argument("--jobs", type=int, default=3)
    args = parser.parse_args(argv)

    names = list(clis.ALL) if args.cli == "both" else [args.cli]
    scenes = load_scenes(set(args.id))
    if not scenes:
        sys.stderr.write("no scenes matched\n")
        return 2
    os.makedirs(args.out, exist_ok=True)

    from concurrent.futures import ThreadPoolExecutor
    jobs = [(scene, name) for scene in scenes for name in names]
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        results = list(pool.map(lambda job: capture(job[0], job[1]), jobs))
    by_job = {(scene.id, name): result for (scene, name), result in zip(jobs, results)}

    page = ["<!doctype html><meta charset=utf-8><title>zcode vs reference</title>",
            "<style>body{background:#111;color:#ddd;font:13px sans-serif}"
            "pre{background:#1e1e1e;color:#d4d4d4;padding:8px;margin:0;"
            "font:12px/1.25 Menlo,monospace;overflow:auto}"
            "table{border-collapse:collapse;margin-bottom:24px}"
            "td{vertical-align:top;padding:4px}h2{margin:24px 0 4px}"
            "h3{margin:8px 0 2px;font-weight:normal;color:#9cf}</style>"]
    for scene in scenes:
        scene_dir = os.path.join(args.out, scene.id)
        os.makedirs(scene_dir, exist_ok=True)
        page.append("<h2>%s</h2>" % html.escape(scene.id))
        per_cli = {}
        for name in names:
            shots, error = by_job[(scene.id, name)]
            per_cli[name] = shots
            status = "%d shots" % len(shots) + (" ERROR %s" % error if error else "")
            sys.stdout.write("%-34s %-10s %s\n" % (scene.id, name, status))
            if error:
                page.append("<p>%s: %s</p>" % (name, html.escape(error)))
        count = max(len(shots) for shots in per_cli.values())
        for index in range(count):
            styled = {}
            cells = []
            label = None
            for name in names:
                shots = per_cli[name]
                if index >= len(shots):
                    cells.append("<td><pre>(no shot)</pre></td>")
                    continue
                shot_label, rows = shots[index]
                label = label or shot_label
                stem = os.path.join(scene_dir, "%02d-%s.%s" % (index + 1, shot_label, name))
                with open(stem + ".txt", "w") as handle:
                    handle.write(scrub(render_plain(rows), name))
                styled[name] = scrub(render_styled(rows), name)
                with open(stem + ".sty", "w") as handle:
                    handle.write(styled[name])
                cells.append("<td><b>%s</b><pre>%s</pre></td>"
                             % (name, scrub(render_html(rows), name)))
            for other in clis.ALL:
                # A one-CLI run still diffs against the other CLI's last capture.
                path = os.path.join(scene_dir, "%02d-%s.%s.sty" % (index + 1, label, other))
                if other not in styled and os.path.exists(path):
                    with open(path) as handle:
                        styled[other] = handle.read()
            if len(styled) == 2:
                diff = difflib.unified_diff(
                    styled["reference"].splitlines(), styled["zcode"].splitlines(),
                    "reference", "zcode", lineterm="", n=1)
                with open(os.path.join(scene_dir, "%02d-%s.diff" % (index + 1, label)),
                          "w") as handle:
                    handle.write("\n".join(diff) + "\n")
            page.append("<h3>%s</h3><table><tr>%s</tr></table>"
                        % (html.escape(str(label)), "".join(cells)))
    with open(os.path.join(args.out, "index.html"), "w") as handle:
        handle.write("\n".join(page))
    sys.stdout.write("wrote %s\n" % os.path.join(args.out, "index.html"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
