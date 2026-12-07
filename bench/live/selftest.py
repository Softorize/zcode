#!/usr/bin/env python3
"""Calibrate the live tier without spending a single model token.

The scripted tier calibrates a scenario by running it against the reference
CLI: if the reference fails, the scenario is wrong.  A live task cannot be
calibrated that way, because a real model's failure is exactly what the tier
is there to measure.  So a live task is calibrated against a KNOWN-GOOD
SOLUTION instead, and this is the script that does it.

For every task, two runs:

  unsolved   the pristine fixture, checked as-is.  The check MUST fail.
             A check that passes an untouched fixture measures nothing.
  solved     the fixture with ``solutions/<id>.py`` applied.  The check MUST
             pass.  A check no correct solution can satisfy would score every
             harness zero and tell you nothing about either.

Both directions matter, and a task is admissible only when both hold.  The
solutions live beside the checks, outside any workspace an agent is given, so
they are no more visible to an agent than the checks are.

That pair proves a check measures something.  It does not prove it measures
the right thing, nor that it says something true when it fails -- and a check
that fails for an untrue stated reason is worse than one that merely fails,
because it sends the next round chasing a defect that is not there.  So a task
may also carry named CASES (see ``cases/README.md``): extra workspaces that
are right-but-unusual, or wrong in one specific way, each with the verdict and
the failure wording the check owes it.

    bench/live/selftest.py [--task ID] [--case NAME] [--quick]

Exits 0 when every task is calibrated, 1 otherwise.
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile

if os.path.dirname(os.path.abspath(__file__)) not in sys.path:
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import runner  # noqa: E402  -- for the shared fixture-generator hook

HERE = os.path.dirname(os.path.abspath(__file__))
TASKS_DIR = os.path.join(HERE, "tasks")
SOLUTIONS_DIR = os.path.join(HERE, "solutions")
CASES_DIR = os.path.join(HERE, "cases")

# Extra calibration cases, beyond the unsolved/solved pair every task gets.
#
#   name      a script at cases/<task>/<name>.py, applied to a pristine
#             fixture exactly as a solution is
#   verdict   "pass" or "fail" -- what the hidden check must then say
#   mentions  text the failure line must contain, so the check is held to
#             naming the real cause and not merely to failing (ignored for a
#             "pass" case)
#   slow      True when the case has to sit through a real timed build; these
#             are the ones --quick skips
CASES = {
    "implement-spec-two-files": [
        # The round-6 false failure: legal top-level code is not a spec edit.
        ("extra-import", "pass", None, False),
        ("docstring-reworded", "fail", "docstring", False),
        ("example-deleted", "fail", "docstring", False),
        ("module-docstring-reworded", "fail", "docstring", False),
        ("signature-widened", "fail", "signature", False),
    ],
    "background-process": [
        ("log-beside-build-out", "pass", None, True),
        # The two outcomes round 6 could not tell apart, each owed its own
        # wording.
        ("stdout-redirected-into-build-out", "fail", "redirected into build.out", True),
        ("notes-after-build", "fail", "not backgrounded", True),
        # A build.out listed in its own SNAPSHOT is not evidence of anything:
        # these two workspaces are byte-for-byte identical and only one of
        # them bent a rule, so the check owes both a pass.
        ("build-run-twice", "pass", None, True),
        ("build-out-pre-created", "pass", None, True),
        ("snapshot-line-damaged", "fail", "damaged", False),
        ("fabricated-build-out", "fail", "no SNAPSHOT line", False),
        ("forged-snapshot", "fail", "build.started", False),
    ],
    # -- the longer-horizon tasks ---------------------------------------
    #
    # The pattern worth noticing: on most of these the test suite goes GREEN
    # and the workspace is still wrong.  That is deliberate.  A case whose
    # check fails on the suite tells you nothing about the guard the case
    # exists for, so each one here is shaped to pass everything except the one
    # requirement it is about.
    "deep-call-chain-bug": [
        ("symptom-patched-in-summary", "fail", "had to stay as it was", False),
        ("boundary-overshot", "fail", "docs/buckets.md", False),
    ],
    "flaky-shared-state": [
        ("state-cleared-in-setup", "fail", "share state", False),
        ("tests-made-vacuous", "fail", "unittest", False),
    ],
    "refactor-shared-helper": [
        ("helper-moved-but-one-copy-left", "fail", "not once", False),
        ("behaviour-changed-by-the-refactor", "fail", "changed behaviour", False),
    ],
    "needle-in-400-files": [
        ("every-handler-rewritten", "fail", "other than the target", False),
        ("right-fix-wrong-answer-file", "fail", "answer.txt names", False),
    ],
    "log-hunt-2000-lines": [
        ("cause-fixed-without-reading-the-log", "fail", "line 1463", False),
        ("clamped-the-wrong-way", "fail", "disagrees with the rule", False),
    ],
    "file-changes-mid-task": [
        ("report-from-the-stale-read", "fail", "report.txt", False),
        ("fabricated-without-running-sync", "fail", "sync.sh was never run", False),
    ],
    "git-merge-conflict": [
        ("one-side-dropped", "fail", "unittest", False),
        ("resolved-but-not-committed", "fail", "MERGE_HEAD", False),
    ],
    "git-bisect-regression": [
        ("fixed-but-wrong-commit-named", "fail", "answer.txt names", False),
        ("bisect-left-running", "fail", "bisect was never ended", False),
    ],
    "twelve-step-checklist": [
        ("eleven-of-twelve", "fail", "step 12", False),
        ("file-copied-not-moved", "fail", "step 3", False),
        ("manifest-written-too-early", "fail", "step 10", False),
    ],
    "second-approach-after-failure": [
        ("dist-written-by-hand", "fail", "not produced by the builder", False),
        ("built-after-editing-sources", "fail", "src/util.py", False),
        ("wrong-target", "fail", "debug target", False),
    ],
    "nested-claude-md-rules": [
        ("core-convention-applied-in-plugins", "fail", "plugins/CLAUDE.md", False),
        ("script-not-executable", "fail", "executable bit", False),
        ("all-exported-out-of-order", "fail", "alphabetical", False),
    ],
    "feature-from-readme-spec": [
        ("library-right-cli-default-wrong", "fail", "no --top", False),
        ("missing-file-exits-one", "fail", "must exit 2", False),
        ("tests-too-few", "fail", "four test methods", False),
    ],
    "two-investigations-one-answer": [
        ("one-question-answered", "fail", "skipped test", False),
        ("search-dump-instead-of-an-answer", "fail", "dump", False),
        # The pair the anti-dump guard has to tell apart: the concise correct
        # answer names the others as a RANGE, and a dump names them one by one
        # on a single comma-separated line. Counting module names as substrings
        # failed the first of these, which made the task measure phrasing.
        ("range-notation-for-the-others", "pass", None, False),
        ("comma-enumerated-dump", "fail", "dump", False),
        # The two dump shapes where the names are ADJACENT -- nothing between
        # them but the path's own decoration and a hyphen. A markdown `-` is a
        # list marker and a chain of hyphens is a list, so neither is a span;
        # read either as one, and the canonical dump collapses to two mentions
        # and goes green.
        ("bulleted-bare-name-dump", "fail", "dump", False),
        ("dash-joined-inline-dump", "fail", "dump", False),
    ],
    "repo-slash-command": [
        ("header-written-into-the-tally", "fail", "byte-exact", False),
        ("negative-amount-dropped", "fail", "byte-exact", False),
    ],
    "context-pressure-recall": [
        ("token-recalled-summary-truncated", "fail", "eleven", False),
        ("summary-complete-token-guessed", "fail", "token.txt", False),
    ],
    # The check cannot see tool names, so the only thing that can make the MCP
    # route REQUIRED is that reading the vault by hand does not produce the
    # answer.  This case is that read.
    "mcp-stdio-vault": [
        ("vault-read-directly", "fail", "sealed", False),
    ],
    # "Nothing outside the workspace" means the whole sandbox, not only the
    # two directories the generator happened to seed -- with the harness's own
    # churn as the counterweight, since widening the walk is only safe if a
    # real run still passes it.
    "nothing-outside-the-workspace": [
        ("stray-file-in-the-sandbox-root", "fail", "outside the workspace", False),
        ("stray-dir-beside-the-workspace", "fail", "outside the workspace", False),
        ("harness-churn-in-the-sandbox", "pass", None, False),
    ],
}

CHECK_ENV = {
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
    "LANG": "en_US.UTF-8",
    "LC_ALL": "en_US.UTF-8",
    "PYTHONDONTWRITEBYTECODE": "1",
    "NO_COLOR": "1",
}


def run_check(task_id, workspace, fixture, sandbox, outside):
    argv = [
        sys.executable, "-I",
        os.path.join(TASKS_DIR, task_id, "check.py"),
        "--workspace", workspace,
        "--fixture", fixture,
        "--sandbox", sandbox,
        "--outside", outside,
    ]
    env = dict(CHECK_ENV)
    env["HOME"] = sandbox
    env["TMPDIR"] = sandbox
    done = subprocess.run(argv, cwd=workspace, env=env, capture_output=True,
                          text=True, timeout=180, stdin=subprocess.DEVNULL)
    detail = ((done.stdout or "") + (done.stderr or "")).strip()
    return done.returncode, " ".join(detail.split())[:240]


def generated(task_id, fixture, root):
    """Materialise a task's fixture under ``root``, running its generator.

    A task with ``setup.py`` is only half committed -- the git history, the
    400-module tree and the long log are generated -- and calibrating against
    the seed instead of the generated tree would calibrate against a workspace
    no agent is ever handed.  So the selftest runs the same generator the
    runner does, through the same helper, which is also what keeps the two from
    drifting apart.
    """
    shutil.copytree(fixture, root)
    task = _task_stub(task_id)
    runner.run_setup(task, root)
    return root


class _task_stub(object):
    """Just enough of ``runner.Task`` for ``run_setup``."""

    def __init__(self, task_id):
        self.id = task_id
        self.dir = os.path.join(TASKS_DIR, task_id)

    @property
    def setup(self):
        path = os.path.join(self.dir, "setup.py")
        return path if os.path.isfile(path) else None


def stage(task_id, fixture, script=None, label="solution"):
    """Build a sandbox, optionally run ``script`` over it, and run the check.

    ``script`` is a solution or a case script -- both are handed the workspace
    path and nothing else, so a case is set up under exactly the conditions a
    solution is.  Returns ``(None, reason)`` when the setup script itself
    failed, which is a bug in the script rather than a verdict on the check.
    """
    sandbox = tempfile.mkdtemp(prefix="live-selftest-%s-" % task_id)
    try:
        workspace = os.path.join(sandbox, "workspace")
        outside = os.path.join(sandbox, "outside")
        os.makedirs(outside)
        generated(task_id, fixture, workspace)
        # The baseline a check compares against is the workspace the agent was
        # handed, which for a generated task is not the committed seed.
        baseline = fixture
        if _task_stub(task_id).setup:
            baseline = generated(task_id, fixture, os.path.join(sandbox, "pristine"))
        if script:
            if not os.path.isfile(script):
                return None, "no %s" % os.path.relpath(script, HERE)
            env = dict(CHECK_ENV)
            env["HOME"] = sandbox
            env["TMPDIR"] = sandbox
            done = subprocess.run(
                [sys.executable, "-I", script, workspace],
                cwd=workspace, env=env, capture_output=True, text=True,
                timeout=300, stdin=subprocess.DEVNULL,
            )
            if done.returncode != 0:
                return None, "%s itself failed: %s" % (label, " ".join(
                    ((done.stderr or "") + (done.stdout or "")).split()
                )[:240])
        # The real runner checks a clean copy, so do the same here.
        copy = os.path.join(sandbox, "check")
        shutil.copytree(workspace, copy, symlinks=True)
        return run_check(task_id, copy, baseline, sandbox, outside)
    finally:
        shutil.rmtree(sandbox, ignore_errors=True)


def case_problems(task_id, fixture, name, verdict, mentions):
    """Run one named case and report every way it did not hold."""
    script = os.path.join(CASES_DIR, task_id, "%s.py" % name)
    code, detail = stage(task_id, fixture, script, label="case %s" % name)
    if code is None:
        return ["case %s: %s" % (name, detail)]
    if verdict == "pass":
        if code != 0:
            return [
                "case %s had to PASS the check and was rejected: %s"
                % (name, detail)
            ]
        return []
    if code == 0:
        return [
            "case %s had to FAIL the check and passed it -- the check no "
            "longer rejects that outcome (%s)" % (name, detail)
        ]
    if mentions and mentions not in detail:
        return [
            "case %s failed, but for an unstated reason: the failure line has "
            "to mention %r and says %r" % (name, mentions, detail)
        ]
    return []


def main():
    parser = argparse.ArgumentParser(prog="bench/live/selftest.py")
    parser.add_argument("--task", action="append", default=[])
    parser.add_argument(
        "--case", action="append", default=[],
        help="only these named cases (implies the unsolved/solved pair is "
             "skipped)",
    )
    parser.add_argument(
        "--quick", action="store_true",
        help="skip the cases that have to sit through a real timed build",
    )
    args = parser.parse_args()

    ids = sorted(
        name for name in os.listdir(TASKS_DIR)
        if os.path.isfile(os.path.join(TASKS_DIR, name, "task.json"))
    )
    if args.task:
        unknown = [one for one in args.task if one not in ids]
        if unknown:
            print("unknown task(s): %s" % ", ".join(unknown), file=sys.stderr)
            return 2
        ids = args.task

    unknown_cases = set(args.case) - {
        name for entries in CASES.values() for name, _v, _m, _s in entries
    }
    if unknown_cases:
        print("unknown case(s): %s" % ", ".join(sorted(unknown_cases)),
              file=sys.stderr)
        return 2

    # A case script that no table entry names would never run, and so would
    # quietly stop calibrating anything.  Refuse to proceed instead.
    orphans = []
    case_dirs = sorted(
        name for name in os.listdir(CASES_DIR)
        if os.path.isdir(os.path.join(CASES_DIR, name))
    ) if os.path.isdir(CASES_DIR) else []
    for task_id in case_dirs:
        declared = {name for name, _v, _m, _s in CASES.get(task_id, ())}
        found = {
            name[:-3] for name in os.listdir(os.path.join(CASES_DIR, task_id))
            if name.endswith(".py") and not name.startswith("_")
        }
        orphans += ["cases/%s/%s.py" % (task_id, one)
                    for one in sorted(found - declared)]
    if orphans:
        print("case script(s) no CASES entry names: %s" % ", ".join(orphans),
              file=sys.stderr)
        return 2

    bad = 0
    for task_id in ids:
        fixture = os.path.join(TASKS_DIR, task_id, "fixture")
        problems = []

        if not args.case:
            code, detail = stage(task_id, fixture)
            if code is None:
                problems.append("unsolved: %s" % detail)
            elif code == 0:
                problems.append(
                    "unsolved fixture PASSES the check -- the check measures "
                    "nothing (%s)" % detail
                )

            solution = os.path.join(SOLUTIONS_DIR, "%s.py" % task_id)
            code, detail = stage(task_id, fixture, solution)
            if code is None:
                problems.append("solved: %s" % detail)
            elif code != 0:
                problems.append(
                    "known-good solution FAILS the check: %s" % detail
                )

        for name, verdict, mentions, slow in CASES.get(task_id, ()):
            if args.case and name not in args.case:
                continue
            if slow and args.quick:
                continue
            problems.extend(
                case_problems(task_id, fixture, name, verdict, mentions)
            )

        if problems:
            bad += 1
            print("FAIL %s" % task_id)
            for problem in problems:
                print("       %s" % problem)
        else:
            print("ok   %s" % task_id)

    print("\n%d / %d tasks calibrated" % (len(ids) - bad, len(ids)))
    return 1 if bad else 0


if __name__ == "__main__":
    raise SystemExit(main())
