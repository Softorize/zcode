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
