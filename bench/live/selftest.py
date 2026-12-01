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

    bench/live/selftest.py [--task ID]

Exits 0 when every task is calibrated, 1 otherwise.
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TASKS_DIR = os.path.join(HERE, "tasks")
SOLUTIONS_DIR = os.path.join(HERE, "solutions")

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


def stage(task_id, fixture, solve):
    """Build a sandbox, optionally apply the solution, and run the check."""
    sandbox = tempfile.mkdtemp(prefix="live-selftest-%s-" % task_id)
    try:
        workspace = os.path.join(sandbox, "workspace")
        outside = os.path.join(sandbox, "outside")
        os.makedirs(outside)
        shutil.copytree(fixture, workspace)
        if solve:
            solution = os.path.join(SOLUTIONS_DIR, "%s.py" % task_id)
            if not os.path.isfile(solution):
                return None, "no solutions/%s.py" % task_id
            env = dict(CHECK_ENV)
            env["HOME"] = sandbox
            env["TMPDIR"] = sandbox
            done = subprocess.run(
                [sys.executable, "-I", solution, workspace],
                cwd=workspace, env=env, capture_output=True, text=True,
                timeout=180, stdin=subprocess.DEVNULL,
            )
            if done.returncode != 0:
                return None, "solution itself failed: %s" % " ".join(
                    ((done.stderr or "") + (done.stdout or "")).split()
                )[:240]
        # The real runner checks a clean copy, so do the same here.
        copy = os.path.join(sandbox, "check")
        shutil.copytree(workspace, copy, symlinks=True)
        return run_check(task_id, copy, fixture, sandbox, outside)
    finally:
        shutil.rmtree(sandbox, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(prog="bench/live/selftest.py")
    parser.add_argument("--task", action="append", default=[])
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

    bad = 0
    for task_id in ids:
        fixture = os.path.join(TASKS_DIR, task_id, "fixture")
        problems = []

        code, detail = stage(task_id, fixture, solve=False)
        if code is None:
            problems.append("unsolved: %s" % detail)
        elif code == 0:
            problems.append(
                "unsolved fixture PASSES the check -- the check measures "
                "nothing (%s)" % detail
            )

        code, detail = stage(task_id, fixture, solve=True)
        if code is None:
            problems.append("solved: %s" % detail)
        elif code != 0:
            problems.append(
                "known-good solution FAILS the check: %s" % detail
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
