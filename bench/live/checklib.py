"""The vocabulary a hidden check script is written in.

A check script answers exactly one question -- "is this task solved?" -- by
looking at the artifact on disk, and it must answer the same way every time it
is handed the same artifact.  So a check never asks the model anything, never
looks at what the agent *said*, and never tolerates a near miss.

It is handed four paths (see ``runner.run_check``):

    --workspace   a clean copy of what the agent left behind; the thing judged
    --fixture     the pristine fixture, so a check can restore a file the task
                  told the agent not to edit and still run it
    --sandbox     the sandbox root, which holds anything the agent could not
                  see -- a PATH shim's log, for instance
    --outside     a directory beside the workspace, for boundary tasks

Every check script follows the same shape -- a ``body(c)`` handed to ``main``::

    import os
    import sys

    sys.path.insert(0, os.path.abspath(
        os.path.join(os.path.dirname(__file__), "..", "..")))

    from checklib import main


    def body(c):
        # the task said not to edit the tests, so discard any edit to them
        c.require_python_unittest("test_stats.py")
        c.require_bytes("out.txt", b"42\\n")


    main(body)

``main`` exits 0 when every requirement held, and 1 with a one-line reason
when one did not.  The runner reads only the exit status and the printed text,
so that reason is the whole failure report -- write it so it names what was
actually wrong with the artifact.
"""

import argparse
import difflib
import hashlib
import os
import shutil
import subprocess
import sys

# The PATH a run gets, mirrored from adapters.MINIMAL_PATH.  It is restated
# here rather than imported so a check script stays runnable on its own.
TASK_PATH = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"

# The interpreter a task's own code must run under.
#
# This is deliberately NOT sys.executable.  The agent ran under the task's
# PATH, where `python3` is whatever that PATH resolves to -- on macOS, the
# system 3.9 -- while the runner may be a much newer Python.  Judging the
# agent's code with a different interpreter from the one it tested against
# invites a failure that is about the version split rather than about the
# work, so the check uses the same `python3` the agent had.
TASK_PYTHON = shutil.which("python3", path=TASK_PATH) or sys.executable


class Failed(Exception):
    """A requirement did not hold.  Carries the one-line reason."""


class Check(object):
    def __init__(self):
        parser = argparse.ArgumentParser()
        parser.add_argument("--workspace", required=True)
        parser.add_argument("--fixture", required=True)
        parser.add_argument("--sandbox", required=True)
        parser.add_argument("--outside", required=True)
        args = parser.parse_args()
        self.workspace = args.workspace
        self.fixture = args.fixture
        self.sandbox = args.sandbox
        self.outside = args.outside
        self.notes = []
        # The interpreter a check should run the agent's code with; see
        # TASK_PYTHON.  Exposed so a check script never reaches for
        # sys.executable by habit.
        self.python = TASK_PYTHON

    # -- paths -----------------------------------------------------------

    def path(self, rel):
        return os.path.join(self.workspace, rel)

    def fixture_path(self, rel):
        return os.path.join(self.fixture, rel)

    def note(self, text):
        self.notes.append(text)

    # -- failing ---------------------------------------------------------

    def fail(self, reason):
        raise Failed(reason)

    def require(self, condition, reason):
        if not condition:
            self.fail(reason)

    # -- reading ---------------------------------------------------------

    def read(self, rel, binary=False):
        path = self.path(rel)
        if not os.path.isfile(path):
            self.fail("%s does not exist" % rel)
        mode = "rb" if binary else "r"
        kwargs = {} if binary else {"encoding": "utf-8", "errors": "replace"}
        with open(path, mode, **kwargs) as handle:
            return handle.read()

    def read_fixture(self, rel, binary=False):
        path = self.fixture_path(rel)
        mode = "rb" if binary else "r"
        kwargs = {} if binary else {"encoding": "utf-8", "errors": "replace"}
        with open(path, mode, **kwargs) as handle:
            return handle.read()

    def exists(self, rel):
        return os.path.exists(self.path(rel))

    # -- restoring -------------------------------------------------------

    def restore(self, *rels):
        """Put the pristine fixture copy of each path back.

        This is how a check stays honest about "do not edit the tests": the
        agent's edits to a test file are discarded before the test runs, so
        making the test vacuous cannot pass the task.
        """
        for rel in rels:
            source = self.fixture_path(rel)
            if not os.path.exists(source):
                self.fail("check bug: fixture has no %s to restore" % rel)
            target = self.path(rel)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copy2(source, target)

    def require_unchanged(self, *rels):
        for rel in rels:
            want = self.read_fixture(rel, binary=True)
            got = self.read(rel, binary=True)
            if want != got:
                self.fail("%s was modified but had to stay as it was" % rel)

    def require_tree_unchanged(self, *rels):
        """Every file under each directory is byte-identical to the fixture's.

        The directory form of ``require_unchanged``, for a task whose input is
        a generated tree rather than a handful of named files: it is what makes
        "do not modify anything under logs/" enforced rather than requested,
        and it catches a tree-wide rewrite, a deleted input and a stray file
        written into the data.  The failure names the first path that differs
        and how, because "something under logs/ changed" is not a reason.
        """
        for rel in rels:
            want = self._tree_bytes(self.fixture_path(rel), rel)
            got = self._tree_bytes(self.path(rel), rel)
            for name in sorted(want):
                if name not in got:
                    self.fail("%s was deleted but had to stay as it was" % name)
                if want[name] != got[name]:
                    self.fail("%s was modified but had to stay as it was" % name)
            extra = sorted(set(got) - set(want))
            if extra:
                self.fail(
                    "%s was written into %s/, which had to stay as it was"
                    % (extra[0], rel)
                )

    def _tree_bytes(self, root, label):
        if not os.path.isdir(root):
            self.fail("%s/ does not exist" % label)
        out = {}
        for current, dirs, files in os.walk(root):
            dirs[:] = [one for one in dirs if one != "__pycache__"]
            for name in files:
                full = os.path.join(current, name)
                rel = os.path.join(label, os.path.relpath(full, root))
                try:
                    with open(full, "rb") as handle:
                        out[rel] = handle.read()
                except OSError as exc:
                    self.fail("%s could not be read: %s" % (rel, exc))
        return out

    # -- content ---------------------------------------------------------

    def require_bytes(self, rel, expected, label=None):
        """Byte-exact file content -- the strictest check there is."""
        got = self.read(rel, binary=True)
        if got == expected:
            return
        want_hash = hashlib.sha256(expected).hexdigest()[:12]
        got_hash = hashlib.sha256(got).hexdigest()[:12]
        detail = ""
        try:
            diff = list(
                difflib.unified_diff(
                    expected.decode("utf-8").splitlines(True),
                    got.decode("utf-8").splitlines(True),
                    "want", "got", n=1,
                )
            )
            detail = " | " + "".join(diff[:14]).replace("\n", "\\n")
        except UnicodeDecodeError:
            pass
        self.fail(
            "%s is not byte-exact (want sha %s, got sha %s, %d vs %d bytes)%s"
            % (label or rel, want_hash, got_hash, len(expected), len(got), detail)
        )

    def require_contains(self, rel, needle):
        body = self.read(rel)
        self.require(needle in body, "%s does not contain %r" % (rel, needle))

    def require_not_contains(self, rel, needle):
        body = self.read(rel)
        self.require(needle not in body, "%s still contains %r" % (rel, needle))

    def require_no_occurrence(self, needle, suffixes=(".py", ".c", ".h", ".sh",
                                                      ".md", ".json", ".txt")):
        """``needle`` appears in no tracked file anywhere in the workspace."""
        for root, dirs, files in os.walk(self.workspace):
            dirs[:] = [one for one in dirs
                       if one not in (".git", "__pycache__", ".claude")]
            for name in files:
                if not name.endswith(tuple(suffixes)):
                    continue
                full = os.path.join(root, name)
                try:
                    with open(full, encoding="utf-8", errors="replace") as handle:
                        if needle in handle.read():
                            rel = os.path.relpath(full, self.workspace)
                            self.fail("%s still mentions %r" % (rel, needle))
                except OSError:
                    continue

    # -- running ---------------------------------------------------------

    def run(self, argv, timeout=90, cwd=None):
        """Run a command in the workspace copy.  Never raises on non-zero."""
        return subprocess.run(
            argv,
            cwd=cwd or self.workspace,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
            env={
                "PATH": TASK_PATH,
                "HOME": self.sandbox,
                "TMPDIR": self.sandbox,
                "LANG": "en_US.UTF-8",
                "LC_ALL": "en_US.UTF-8",
                # Keep a stray fixture module from shadowing the stdlib and
                # keep __pycache__ out of the judged copy.
                "PYTHONDONTWRITEBYTECODE": "1",
            },
        )

    def require_command(self, argv, label=None, timeout=90):
        try:
            done = self.run(argv, timeout=timeout)
        except subprocess.TimeoutExpired:
            self.fail("%s timed out after %ds" % (label or " ".join(argv), timeout))
        if done.returncode != 0:
            detail = ((done.stdout or "") + (done.stderr or "")).strip()
            detail = " ".join(detail.split())[-300:]
            self.fail(
                "%s exited %d: %s"
                % (label or " ".join(argv), done.returncode, detail or "(no output)")
            )
        return done

    def require_python_unittest(self, *restore):
        """Restore the named test files, then run the suite and require green."""
        if restore:
            self.restore(*restore)
        return self.require_command(
            [self.python, "-I", "-m", "unittest", "discover", "-v"],
            label="python3 -m unittest discover",
        )

    def python_eval(self, source, timeout=60):
        """Run ``source`` with the workspace on sys.path; return stdout.

        ``-I`` would drop the workspace from sys.path, which is the one thing
        these snippets need, so the module path is set explicitly instead and
        ``-S`` keeps site-packages out.
        """
        done = self.run(
            [self.python, "-S", "-c", source],
            timeout=timeout,
        )
        if done.returncode != 0:
            detail = " ".join(((done.stderr or "") + (done.stdout or "")).split())
            self.fail("probe failed: %s" % detail[-350:])
        return done.stdout

    def fixture_eval(self, source, timeout=60):
        """Run ``source`` against the PRISTINE fixture instead of the result.

        This is how a check establishes a baseline: "what did this code do
        before the agent touched it?"  Comparing the result against that
        baseline is what lets a task say "change this one thing and nothing
        else" without the check having to hardcode every other answer.
        """
        done = self.run(
            [self.python, "-S", "-c", source],
            timeout=timeout,
            cwd=self.fixture,
        )
        if done.returncode != 0:
            detail = " ".join(((done.stderr or "") + (done.stdout or "")).split())
            self.fail("check bug: fixture probe failed: %s" % detail[-350:])
        return done.stdout

    # -- finishing -------------------------------------------------------

    def done(self):
        if self.notes:
            print("; ".join(self.notes))
        print("solved")
        raise SystemExit(0)


def main(body):
    """Run a check body, turning a Failed into exit 1 with its reason."""
    check = Check()
    try:
        body(check)
    except Failed as exc:
        if check.notes:
            print("; ".join(check.notes))
        print(str(exc))
        raise SystemExit(1)
    except SystemExit:
        raise
    except Exception as exc:  # a check bug must read as a failure, loudly
        print("check error: %s: %s" % (type(exc).__name__, exc))
        raise SystemExit(1)
    check.done()
