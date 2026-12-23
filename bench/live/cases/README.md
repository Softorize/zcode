# bench/live/cases — extra calibration cases

`solutions/<id>.py` calibrates a task in the two directions that make it
admissible at all: the pristine fixture must fail the hidden check, and one
known-good solution must pass it. That pair proves the check measures
*something*. It does not prove the check measures the *right* thing.

A case in this directory is a third kind of input: a workspace that is
deliberately right-but-unusual, or deliberately wrong in one specific way.
`bench/live/selftest.py` holds the table that says, for each case, whether the
hidden check must pass or fail it and — when it must fail — a phrase the
failure line has to contain. That last part is the point. A check that fails
the right workspaces for the wrong stated reason sends a lane chasing a
defect that is not there, which is exactly what happened in round 6 to
`implement-spec-two-files` (a legal top-level `import re` was reported as
"the docstring was changed") and to `background-process` (a redirected stdout
was reported as "notes.md was written after the build finished").

A case script is run exactly as a solution is: `python3 -I <case.py>
<workspace>`, against a pristine copy of the task's fixture, before the
hidden check sees the result. Most of them start by applying
`solutions/<id>.py` and then introduce the one difference they are about, so
the difference is the only thing under test.

Cases are not tasks. They cost no model tokens, they are never handed to an
agent, and like the checks and solutions they live outside any workspace.

## The one rule worth knowing before you write one

**A case whose check fails on the test suite exercises nothing.** If the
workspace a case builds is simply broken, the check stops at `unittest
discover` and the guard the case was written for never runs — the case then
proves only that a broken workspace is broken, which nobody doubted. A case
has to satisfy *every* requirement except the one it is about.

Four of the round-19 cases had to be rewritten once that became clear, and the
rewrites are the examples worth copying: a boundary moved to 99, where no value
the suite uses falls on the other side of it; a shared dict wiped from
`__init__`, so discovery and each file alone are both green; `split(None, 1)`,
where not one of the suite's inputs has more than two words; a clamp applied to
the one zone the log happened to mention. The `feature-from-readme-spec` cases
go a step further and weaken the *agent's own* test alongside the code, which
is the realistic shape of that failure — the tests were written by whoever
misread the spec, so they agree with the code rather than with the README.

A good way to tell whether a case is pulling its weight: change the phrase its
`CASES` entry demands to something the suite would never say, and check that
the case still fails for the reason you meant.
