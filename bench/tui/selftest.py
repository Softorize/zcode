#!/usr/bin/env python3
"""Calibrate the interactive tier's assertion vocabulary -- no CLI, no pty.

A scenario proves a CLI behaves.  Nothing in the tier proved the *checks*
behave, and a negative oracle that quietly looks at less than it says is the
one defect a scenario run can never surface: every scenario still passes, and
passes for the wrong reason.

This script therefore drives ``checks.py`` directly over synthetic captures
and asserts what each check owes them.  It is the interactive sibling of
``bench/live/selftest.py``, which calibrates that tier's hidden checks the
same way -- against known inputs rather than against a real run.

    bench/tui/selftest.py [--verbose]

Exits 0 when every case holds, 1 otherwise.  No model, no network, no
subprocess: it is cheap enough to run on every edit to ``checks.py``.

What is in here
---------------
Cases are grouped by the invariant they defend, and each one names the
regression it exists for.  The oldest and sharpest group is REQUEST SELECTOR:
``kind: "any"`` has to mean *every* request the mock received, because three
of the tier's negative assertions rest on it and all three fail open if it
silently drops a class of record.
"""

import argparse
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
BENCH_DIR = os.path.dirname(HERE)
for path in (HERE, BENCH_DIR):
    if path not in sys.path:
        sys.path.append(path)

import asserts as scripted_checks  # noqa: E402  the scripted tier's vocabulary
import checks  # noqa: E402
import spec  # noqa: E402  the scenario schema these checks are reached through


def outcome(capture, screen="", output=""):
    """A minimal interactive Outcome carrying nothing but a capture."""
    return checks.Outcome(
        screen_text=screen, output_text=output, raw_bytes=b"", exit_code=0,
        exited=False, workdir=HERE, capture=list(capture), placeholders={},
        setup_digests={}, screen=None, termios_after_exit=None, step_log=[],
        timed_out=False,
    )


def scripted_outcome(capture):
    """The same capture seen through the scripted tier's Outcome."""
    return scripted_checks.Outcome(
        exit_code=0, stdout="", stderr="", wall_sec=0.0, workdir=HERE,
        capture=list(capture),
    )


def record(kind, path, text=None, method="POST"):
    body = {}
    if text is not None:
        body = {"messages": [{"role": "user", "content": text}]}
    return {"kind": kind, "method": method, "path": path, "query": {}, "body": body}


# A capture with one record of every kind the mock can write, so a selector
# that drops a class is visible as a missing record rather than as a count
# that happens to match.
MIXED = [
    record("main", "/v1/messages", "a main-loop turn"),
    record("side", "/v1/messages", "a title-generation call"),
    record("count_tokens", "/v1/messages/count_tokens", "counted"),
    record("models", "/v1/models", method="GET"),
    # What a CLI that POSTs a prompt somewhere off-spec leaves behind.  The
    # mock records the full body on an unknown path precisely so an assertion
    # can look inside it.
    record("unknown_path", "/v2/messages", "LEAKED-MARKER-11"),
    record("unknown_path", "/v1/messages?beta=true", "LEAKED-MARKER-11", method="GET"),
]

FAILURES = []


def check(name, condition, detail=""):
    if condition:
        return True
    FAILURES.append("%s%s" % (name, (": " + detail) if detail else ""))
    return False


def expect_pass(name, fn, out, spec):
    failure = fn(out, spec)
    return check(name, failure is None, "expected no failure, got %s" % (failure,))


def expect_fail(name, fn, out, spec):
    failure = fn(out, spec)
    return check(name, failure is not None, "expected a failure, got none")


# ------------------------------------------------- request selector cases

def case_any_means_every_record():
    """``kind: "any"`` returns the whole capture, unknown paths included.

    Regression: round 13 shipped ``requests("any")`` filtering out
    ``unknown_path`` records.  That is the fail-open hole in the tier's
    strongest negative oracle -- "nothing reached the model" -- because a
    prompt POSTed to any path the mock does not route becomes invisible to
    ``request_count``, ``request_marker`` and ``request_no_marker`` alike.
    """
    out = outcome(MIXED)
    check("requests('any') returns every record",
          len(out.requests("any")) == len(MIXED),
          "%d of %d" % (len(out.requests("any")), len(MIXED)))
    check("requests('any') keeps unknown_path records",
          any(r["kind"] == "unknown_path" for r in out.requests("any")),
          "the unknown_path class was dropped")


def case_any_agrees_with_the_scripted_tier():
    """The two tiers select the same records for the same kind.

    The interactive tier advertises the scripted tier's vocabulary, so a
    scenario author who moves between them must not get a weaker check from
    the same spelling.
    """
    out = outcome(MIXED)
    other = scripted_outcome(MIXED)
    for kind in ("any", "main", "side", "count_tokens", "models", "unknown_path"):
        mine = [r["path"] for r in out.requests(kind)]
        theirs = [r["path"] for r in other.requests(kind)]
        check("requests(%r) matches bench/asserts.py" % kind, mine == theirs,
              "%r vs %r" % (mine, theirs))


def case_named_kinds_stay_exact():
    out = outcome(MIXED)
    for kind, expected in (("main", 1), ("side", 1), ("count_tokens", 1),
                           ("models", 1), ("unknown_path", 2)):
        got = len(out.requests(kind))
        check("requests(%r) selects only that kind" % kind, got == expected,
              "%d, expected %d" % (got, expected))


def case_count_zero_catches_an_off_spec_post():
    """"nothing reached the model" must fail when something did."""
    leak = [record("unknown_path", "/v2/messages", "a slash command line")]
    expect_fail("request_count any==0 catches an unknown-path POST",
                checks.request_count, outcome(leak),
                {"type": "request_count", "kind": "any", "equals": 0})
    expect_pass("request_count any==0 holds on an empty capture",
                checks.request_count, outcome([]),
                {"type": "request_count", "kind": "any", "equals": 0})


def case_no_marker_reads_an_unknown_path_body():
    """A marker in an off-spec request body is still a leak."""
    expect_fail("request_no_marker any sees an unknown-path body",
                checks.request_no_marker, outcome(MIXED),
                {"type": "request_no_marker", "value": "LEAKED-MARKER-11",
                 "kind": "any"})
    expect_pass("request_no_marker any passes when nothing carries it",
                checks.request_no_marker, outcome(MIXED),
                {"type": "request_no_marker", "value": "NEVER-SENT-00",
                 "kind": "any"})


def case_marker_finds_an_unknown_path_body():
    expect_pass("request_marker any finds an unknown-path body",
                checks.request_marker, outcome(MIXED),
                {"type": "request_marker", "value": "LEAKED-MARKER-11",
                 "kind": "any"})


# ------------------------------------------------------ vocabulary parity

def case_every_check_is_registered():
    """A check function that is not in CHECKS is dead code a scenario cannot
    reach, and a CHECKS entry pointing at nothing is a crash at run time."""
    for name, fn in sorted(checks.CHECKS.items()):
        check("CHECKS[%r] is callable" % name, callable(fn), "not callable")
    documented = os.path.join(HERE, "README.md")
    with open(documented, "r") as handle:
        readme = handle.read()
    for name in sorted(checks.CHECKS):
        check("README.md documents %r" % name, "`%s`" % name in readme,
              "the assertion is implemented but undocumented")


def case_every_step_op_is_driven_and_documented():
    """A step op in ``spec.STEP_OPS`` that ``drive`` does not handle is a
    scenario the validator accepts and the runner rejects at run time, and one
    the README does not list is a check the next author will not know exists.

    Read out of the source text rather than by importing the runner, which
    would pull in the adapters and the mock: this file is meant to run with no
    CLI, no pty and no network.
    """
    with open(os.path.join(HERE, "runner.py")) as handle:
        runner_src = handle.read()
    with open(os.path.join(HERE, "README.md")) as handle:
        readme = handle.read()
    for op in sorted(spec.STEP_OPS):
        check("drive() handles step op %r" % op,
              'op == "%s"' % op in runner_src or op in ("ready", "type", "submit"),
              "spec.STEP_OPS accepts it but the runner has no branch for it")
        check("README.md documents step op %r" % op, "`%s`" % op in readme,
              "the step op is implemented but undocumented")
    for name in sorted(spec.ASSERT_TYPES):
        check("checks.CHECKS implements assertion %r" % name,
              name in checks.CHECKS,
              "spec.ASSERT_TYPES accepts it but there is no check for it")
    for name in sorted(checks.CHECKS):
        check("spec.ASSERT_TYPES accepts assertion %r" % name,
              name in spec.ASSERT_TYPES,
              "the check exists but no scenario may name it")


def case_unscored_needs_a_reason():
    """``scored: false`` keeps a scenario out of the parity denominator, so it
    may never be set silently: a scenario whose assertions discriminate
    nothing has to say what they cannot tell apart.

    Regression: six slash-command scenarios were admitted to the score while
    asserting only what an *unrecognised* command already produces.
    """
    base = {"id": "x", "title": "t", "doc_url": "https://example.invalid/d",
            "steps": [{"op": "ready"}], "assertions": [{"type": "process_running"}]}
    for raw, ok, label in (
        (dict(base), True, "a plain scenario"),
        (dict(base, scored=False, unscored_reason="nothing to discriminate on"),
         True, "scored:false with a reason"),
        (dict(base, scored=False), False, "scored:false with no reason"),
        (dict(base, unscored_reason="stray"), False, "a reason without scored:false"),
    ):
        try:
            spec.validate(raw, "/tmp/x.json")
            raised = False
        except spec.SpecError:
            raised = True
        check("spec.validate accepts %s" % label if ok
              else "spec.validate rejects %s" % label,
              raised is not ok, "validate %s" % ("raised" if raised else "passed"))


CASES = (
    case_any_means_every_record,
    case_any_agrees_with_the_scripted_tier,
    case_named_kinds_stay_exact,
    case_count_zero_catches_an_off_spec_post,
    case_no_marker_reads_an_unknown_path_body,
    case_marker_finds_an_unknown_path_body,
    case_every_check_is_registered,
    case_every_step_op_is_driven_and_documented,
    case_unscored_needs_a_reason,
)


def main(argv=None):
    parser = argparse.ArgumentParser(description="calibrate bench/tui/checks.py")
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args(argv)

    for case in CASES:
        before = len(FAILURES)
        case()
        if args.verbose:
            mark = "ok  " if len(FAILURES) == before else "FAIL"
            sys.stdout.write("%s %s\n" % (mark, case.__name__))

    if FAILURES:
        sys.stderr.write("bench/tui/selftest.py: %d failure(s)\n" % len(FAILURES))
        for line in FAILURES:
            sys.stderr.write("  - %s\n" % line)
        return 1
    sys.stdout.write("bench/tui/selftest.py: %d case(s) ok\n" % len(CASES))
    return 0


if __name__ == "__main__":
    sys.exit(main())
