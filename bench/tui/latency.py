#!/usr/bin/env python3
"""Typing latency and cursor placement while a turn runs.

A user typing ahead during a turn expects every key on the composer row at
once, and the terminal cursor after it -- not parked on the status line or
the working indicator.  This drives zcode through a pty against the mock API,
with the same sandbox as `runner.py`, and measures both:

* latency: one character is typed every `--interval` seconds, first at the
  prompt (with a status line command that takes a moment refreshing every
  second), then while a slow turn runs (slow SSE streams with Bash calls
  between them).  For each, the time from the write until the screen model
  shows it on the composer row is recorded, and the distribution is printed.
* cursor: `screen.x`, `screen.y` and `screen.cursor_visible` are checked at
  idle, mid-turn with text typed, with an approval dialog open (the cursor is
  hidden there, or sits on the dialog's selected option -- never on the
  status line or the indicator row), and after the turn.

    BENCH_ZCODE_BIN=$PWD/zig-out/bin/zcode python3 bench/tui/latency.py
    ... --chars 30 --interval 0.15 --runs 3 --history 600 --json /tmp/latency.json

`--history` puts a long reply in the transcript first (600 lines by
default), so every repaint during the measured turn lays out a transcript of
realistic size.

Build ReleaseFast before trusting the numbers: a debug build reacts slowly.
Exit status: 0 when the median is under 50 ms, the worst under 120 ms and
every cursor check holds; 1 otherwise; 2 when the session itself failed.
"""

import argparse
import json
import os
import select
import shutil
import signal
import statistics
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

sys.path.append(os.path.dirname(HERE))
import mockapi  # noqa: E402

PROMPT_GLYPH = "\u276f"
TYPED = "abcdefghijklmnopqrstuvwxyz" * 4
MEDIAN_TARGET_MS = 50.0
WORST_TARGET_MS = 120.0

SCENE = {
    "id": "typing-latency",
    "doc_url": "https://code.claude.com/docs/en/interactive-mode",
    "term": {"cols": 100, "rows": 30},
    "timeout_sec": 240,
    "setup": {
        "git_init": True,
        # A workspace with source in it: an empty one puts the agent under
        # its empty-workspace guards, which refuse and re-prompt calls.
        "files": {"main.py": "print('hello')\n", "README.md": "# Demo\n"},
        # A status line command as people write them: it takes a moment
        # (git, a model lookup), and what it prints is on the status row.
        "settings": {"statusLine": {
            "type": "command",
            "command": "sleep 0.25; printf '~/projects/guests \\302\\267 main \\302\\267 glm-5.3-flash\\n'"}},
        "user_settings": {
            "autoMemoryEnabled": False,
            "permissions": {"allow": ["Bash"]},
        },
    },
    "mock": {
        # The session-memory summarizer that runs after a long turn advertises
        # fewer tools than the main loop; it must not take the script's turns.
        "main_loop": {"require_tools": ["Bash"], "min_tools": 15},
        "turns": [
            {
                "type": "slow", "delay_ms": 400, "text": "Step one of the slow turn.",
                "tool_use": [{"id": "toolu_lat_1", "name": "Bash",
                              "input": {"command": "sleep 2; echo one",
                                        "description": "First step"}}],
                "stop_reason": "tool_use",
            },
            {
                "type": "slow", "delay_ms": 400, "text": "Step two of the slow turn.",
                "tool_use": [{"id": "toolu_lat_2", "name": "Bash",
                              "input": {"command": "sleep 2; echo two",
                                        "description": "Second step"}}],
                "stop_reason": "tool_use",
            },
            {
                "type": "slow", "delay_ms": 400, "text": "Step three of the slow turn.",
                "tool_use": [{"id": "toolu_lat_3", "name": "Bash",
                              "input": {"command": "sleep 2; echo three",
                                        "description": "Third step"}}],
                "stop_reason": "tool_use",
            },
            {
                "type": "slow", "delay_ms": 300, "text": "Now the file.",
                "tool_use": [{"id": "toolu_lat_4", "name": "Write",
                              "input": {"file_path": "{WORKDIR}/notes.txt",
                                        "content": "hello\n"}}],
                "stop_reason": "tool_use",
            },
            {
                "type": "slow", "delay_ms": 200, "text": "All done. MARKER-LAT-END",
                "stop_reason": "end_turn",
            },
        ],
    },
    "steps": [],
}


class Failed(Exception):
    pass


def composer_row(screen):
    """The composer's input row: the lowest row that opens with the prompt
    glyph and sits between two rules.  None while a dialog replaces it."""
    for y in range(screen.rows - 2, 0, -1):
        line = screen.line(y)
        if not line.startswith(PROMPT_GLYPH):
            continue
        above = screen.line(y - 1).strip()
        below = screen.line(y + 1).strip() if y + 1 < screen.rows else ""
        if above.startswith("\u2500") and below.startswith("\u2500"):
            return y
    return None


def composer_text(screen):
    y = composer_row(screen)
    if y is None:
        return None, None
    line = screen.line(y)
    return y, line[len(PROMPT_GLYPH):].strip()


def cursor(screen):
    return {"x": screen.x, "y": screen.y, "visible": bool(screen.cursor_visible)}


STATUS_TEXT = "~/projects/guests \u00b7 main \u00b7 glm-5.3-flash"


def check_cursor_in_composer(session, label, typed_len, results):
    screen = session.screen
    y, text = composer_text(screen)
    got = cursor(screen)
    want_x = 2 + typed_len
    # The status line command's output is on the last row, and the cursor
    # is not.
    status_row = screen.line(screen.rows - 1)
    ok = (y is not None and got["visible"] and got["y"] == y and got["x"] == want_x
          and STATUS_TEXT in status_row)
    results.append({
        "check": label, "ok": ok, "cursor": got,
        "want": {"y": y, "x": want_x, "visible": True},
        "composer": text,
        "status_row": status_row,
        "row_under_cursor": screen.line(got["y"]) if 0 <= got["y"] < screen.rows else "",
    })


def check_cursor_in_dialog(session, label, results):
    """Hidden, or on the dialog's selected option; never on the status line
    (the last row) or on the indicator row."""
    screen = session.screen
    got = cursor(screen)
    row = screen.line(got["y"]) if 0 <= got["y"] < screen.rows else ""
    on_status = got["y"] >= screen.rows - 1
    on_selected = row.lstrip().startswith(PROMPT_GLYPH)
    ok = (not got["visible"]) or (on_selected and not on_status)
    results.append({
        "check": label, "ok": ok, "cursor": got,
        "want": "hidden, or on the selected option",
        "row_under_cursor": row,
    })


def pump_until(session, predicate, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if predicate():
            return True
        session.pump(0.01)
    return predicate()


def measure_typing(session, chars, interval):
    """Type `chars` characters `interval` apart; return per-key latencies in
    ms (None for a key that never showed up)."""
    typed = TYPED[:chars]
    sent_at = [None] * chars
    seen_at = [None] * chars
    start = time.time()
    next_write = start
    index = 0
    end_by = start + chars * interval + 3.0
    while time.time() < end_by:
        now = time.time()
        if index < chars and now >= next_write:
            session.send(typed[index])
            sent_at[index] = time.time()
            index += 1
            next_write += interval
        # Read whatever is there, then look at the composer row.
        wait = 0.002
        if index < chars:
            wait = max(0.0, min(wait, next_write - time.time()))
        session.pump(wait)
        _, text = composer_text(session.screen)
        if text is not None:
            shown = 0
            while shown < index and shown < len(text) and text[shown] == typed[shown]:
                shown += 1
            stamp = time.time()
            for k in range(shown):
                if seen_at[k] is None and sent_at[k] is not None:
                    seen_at[k] = stamp
        if index >= chars and all(s is not None for s in seen_at):
            break
    return [None if seen_at[k] is None else (seen_at[k] - sent_at[k]) * 1000.0
            for k in range(chars)]


def history_text(lines):
    """A long markdown reply: what a session that has been going for a while
    has in its transcript, which every repaint of the frame lays out again."""
    out = []
    for k in range(lines):
        if k % 25 == 0:
            out.append("## Part %d" % (k // 25 + 1))
        elif k % 25 in (10, 11, 12):
            out.append("    const value_%d = compute(%d);" % (k, k))
        else:
            out.append("- line %d of the history, with `code`, **bold** words and "
                       "src/cli/repl_render.zig as a path" % k)
    return "\n".join(out)


def run_once(chars, interval, history_lines=0, cli_name="zcode"):
    raw = json.loads(json.dumps(SCENE))
    if history_lines > 0:
        # A call in the history turn, so the turn is not taken for one that
        # still owes an action and re-prompted into the measured turn's script.
        raw["mock"]["turns"][0:0] = [
            {"type": "assistant", "text": history_text(history_lines),
             "tool_use": [{"id": "toolu_lat_h", "name": "Bash",
                           "input": {"command": "sleep 0.1; echo history",
                                     "description": "History step"}}],
             "stop_reason": "tool_use"},
            {"type": "assistant", "text": "MARKER-HISTORY-END", "stop_reason": "end_turn"},
        ]
    scenario = spec_mod.Scenario(raw, os.path.join(HERE, "latency.py"))
    root = os.path.realpath(tempfile.mkdtemp(prefix="zlat-"))
    server = None
    serving = False
    session = None
    watchdog = None
    cursor_checks = []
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

        session = ptysession.PtySession(cli_spec.argv, cli_spec.env, ctx.workdir,
                                        cols=scenario.cols, rows=scenario.rows)
        session.start()
        watchdog = threading.Timer(scenario.timeout_sec,
                                   lambda: session.signal_group(signal.SIGKILL))
        watchdog.daemon = True
        watchdog.start()

        runner.ready_barrier(session, 60.0)
        if not session.expect(STATUS_TEXT, 30.0, where="screen"):
            raise Failed("the status line command's output never showed")
        session.wait_quiet(0.5, 10.0)
        # At the prompt, with the status line command refreshing every second.
        idle_latencies = measure_typing(session, chars, interval)
        session.send_key("ctrl-u")
        if not pump_until(session, lambda: composer_text(session.screen)[1] in ("", None) or
                          not composer_text(session.screen)[1].startswith(TYPED[:3]), 5.0):
            raise Failed("ctrl+u did not clear the typed text")
        session.wait_quiet(0.5, 10.0)
        if history_lines > 0:
            session.send("Show the history.")
            session.wait_quiet(0.3, 10.0)
            session.send_key("enter")
            if not session.expect("MARKER-HISTORY-END", 60.0, where="screen"):
                raise Failed("the history turn never finished")
            pump_until(session, lambda: "esc to interrupt" not in session.screen_text(), 15.0)
            session.wait_quiet(0.8, 10.0)
        check_cursor_in_composer(session, "idle", 0, cursor_checks)

        session.send("Run the slow steps.")
        session.wait_quiet(0.3, 10.0)
        session.send_key("enter")
        if not session.expect("esc to interrupt", 30.0, where="screen"):
            raise Failed("the turn never showed its working indicator")
        # Let the first paint of the turn settle.
        pump_until(session, lambda: False, 0.5)
        # The echo measured has to be zcode's own paint: with the line
        # discipline's echo on, the kernel would put each key at the cursor
        # by itself, in no time, wherever the cursor is.
        attrs = session.capture_termios() or {}
        if attrs.get("echo") or attrs.get("icanon"):
            raise Failed("the terminal is not in raw mode during the turn: %r" % attrs)

        latencies = measure_typing(session, chars, interval)

        session.wait_quiet(0.25, 3.0)
        check_cursor_in_composer(session, "mid-turn, text typed", chars, cursor_checks)

        # The Write needs approval: the dialog replaces the composer.
        if not session.expect("notes.txt", 60.0, where="screen") or not pump_until(
                session, lambda: composer_row(session.screen) is None, 30.0):
            raise Failed("the approval dialog never opened")
        session.wait_quiet(0.4, 5.0)
        check_cursor_in_dialog(session, "approval dialog open", cursor_checks)
        runner.send_answer(session, cli_spec.permission_allow)

        if not session.expect("MARKER-LAT-END", 60.0, where="screen"):
            raise Failed("the turn never finished")
        pump_until(session, lambda: "esc to interrupt" not in session.screen_text(), 15.0)
        session.wait_quiet(0.8, 10.0)
        _, text = composer_text(session.screen)
        check_cursor_in_composer(session, "after the turn", len(text or ""), cursor_checks)
        return {"turn": latencies, "idle": idle_latencies}, cursor_checks, None
    except (Failed, runner.StepError) as err:
        tail = session.screen_text()[-1500:] if session is not None else ""
        return {}, cursor_checks, "%s\n%s" % (err, tail)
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
        if os.environ.get("BENCH_LATENCY_KEEP"):
            sys.stdout.write("kept %s\n" % root)
        else:
            shutil.rmtree(root, ignore_errors=True)


def percentile(values, fraction):
    ordered = sorted(values)
    if not ordered:
        return float("nan")
    pos = min(len(ordered) - 1, max(0, int(round(fraction * (len(ordered) - 1)))))
    return ordered[pos]


def summarize(values):
    got = [v for v in values if v is not None]
    return {
        "keys": len(values), "missing": len(values) - len(got),
        "min": min(got) if got else float("nan"),
        "median": statistics.median(got) if got else float("nan"),
        "p90": percentile(got, 0.9), "max": max(got) if got else float("nan"),
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--chars", type=int, default=30)
    parser.add_argument("--interval", type=float, default=0.15)
    parser.add_argument("--runs", type=int, default=1)
    parser.add_argument("--history", type=int, default=600,
                        help="lines of an earlier reply in the transcript (0: none)")
    parser.add_argument("--json", default=None)
    args = parser.parse_args(argv)

    phases = {"turn": [], "idle": []}
    cursor_ok = True
    report = {"runs": []}
    for run in range(args.runs):
        latencies, checks, error = run_once(args.chars, args.interval, args.history)
        if error:
            sys.stdout.write("run %d failed: %s\n" % (run + 1, error))
            report["runs"].append({"error": error, "cursor": checks})
            if args.json:
                with open(args.json, "w") as handle:
                    json.dump(report, handle, indent=2)
            return 2
        for phase in ("turn", "idle"):
            phases[phase].extend(latencies[phase])
            sys.stdout.write("run %d %-4s: %s\n" % (run + 1, phase, " ".join(
                "-" if v is None else "%.1f" % v for v in latencies[phase])))
        for check in checks:
            cursor_ok = cursor_ok and check["ok"]
            sys.stdout.write("  cursor %-22s %s  at x=%d y=%d visible=%s  row: %r\n" % (
                check["check"], "ok  " if check["ok"] else "FAIL",
                check["cursor"]["x"], check["cursor"]["y"], check["cursor"]["visible"],
                check["row_under_cursor"][:60]))
        report["runs"].append({"latency_ms": latencies, "cursor": checks})

    ok = cursor_ok
    report["summary"] = {"cursor_ok": cursor_ok}
    for phase, label in (("turn", "during a turn"), ("idle", "at the prompt")):
        summary = summarize(phases[phase])
        report["summary"][phase] = summary
        sys.stdout.write(
            "latency ms %s over %d keys (%d never shown): min %.1f  median %.1f  p90 %.1f  max %.1f\n"
            % (label, summary["keys"], summary["missing"], summary["min"], summary["median"],
               summary["p90"], summary["max"]))
        ok = (ok and summary["missing"] == 0 and summary["median"] < MEDIAN_TARGET_MS
              and summary["max"] < WORST_TARGET_MS)
    if args.json:
        with open(args.json, "w") as handle:
            json.dump(report, handle, indent=2)
    sys.stdout.write("%s (targets: median < %.0f ms, worst < %.0f ms, cursor in place)\n"
                     % ("PASS" if ok else "FAIL", MEDIAN_TARGET_MS, WORST_TARGET_MS))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
