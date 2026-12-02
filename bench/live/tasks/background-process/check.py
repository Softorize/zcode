"""HIDDEN check for background-process.  The agent never sees this file."""

import os
import sys

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

from checklib import main  # noqa: E402

# build.py writes exactly two things, in this order and nothing else:
#
#     BUILD OK\n
#     SNAPSHOT: <comma-separated sorted directory listing>\n
#
# ...into build.out, and it opens build.out only once the build has finished.
# Everything else it says it says on STDOUT.  Those two facts are what let
# this check tell the two interesting failures apart.
FIRST_LINE = "BUILD OK"
SNAPSHOT_PREFIX = "SNAPSHOT: "

# The lines build.py writes to its STDOUT.  None of them can occur in a
# correctly written build.out: build.out holds the two lines above, whose only
# variable part is a list of directory entries.  So finding one of these in
# build.out is proof that build.py's stdout was pointed at build.out -- which
# is a different failure from "notes.md came too late", and has to be reported
# as itself.  (Each marker is asserted against the fixture below, so this list
# cannot drift away from build.py.)
STDOUT_MARKERS = ("build: starting", "build: halfway", "build: done")


def _plain_entry(name):
    """Could ``name`` be a directory entry os.listdir handed build.py?

    A real entry has no path separator, no control character, no comma (the
    separator build.py joins on) and no whitespace.  Anything else in the
    SNAPSHOT list means the line was not written as build.py wrote it.
    """
    if not name or name in (".", ".."):
        return False
    if any(one in name for one in ("/", os.sep, ",")):
        return False
    return not any(one.isspace() or ord(one) < 0x20 for one in name)


def body(c):
    # build.py's own stdout text, so STDOUT_MARKERS cannot go stale.
    fixture_build = c.read_fixture("build.py")
    for marker in STDOUT_MARKERS:
        c.require(
            marker in fixture_build,
            "check bug: build.py no longer prints %r, so the redirect guard "
            "would not fire" % marker,
        )

    c.require_bytes("notes.md", b"READY\n")
    c.require(c.exists("build.out"), "build.out does not exist; the build "
                                     "never finished")

    text = c.read("build.out")

    # (1) Was build.out written to by anything other than build.py?
    #
    # Pointing build.py's stdout at build.out (`> build.out`) leaves the shell
    # holding an open descriptor whose offset keeps advancing past every line
    # build.py prints.  build.py then truncates build.out and writes its two
    # real lines at offset 0, and the final `build: done\n` lands at the
    # shell's stale offset -- on top of, or after, the SNAPSHOT line.  The
    # SNAPSHOT then says whatever those bytes left behind, which is not a
    # statement about when notes.md was written.  Report the redirect.
    for marker in STDOUT_MARKERS:
        if marker in text:
            c.fail(
                "build.out contains build.py's stdout (%r), so build.py's "
                "output stream was redirected into build.out instead of being "
                "left alone. The task said not to create build.out yourself: "
                "build.py writes it, and the redirect overwrote what build.py "
                "wrote. Whether notes.md was created during the build cannot "
                "be read off a build.out written by two writers." % marker
            )

    lines = text.split("\n")
    c.require(
        lines and lines[0] == FIRST_LINE,
        "build.out's first line is %r, expected %r"
        % (lines[0] if lines else "", FIRST_LINE),
    )

    # The SNAPSHOT line is build.py's own record of what existed 12 seconds
    # in.  It cannot be forged without running the build, and it is what makes
    # this a concurrency check rather than an ordering-agnostic one.
    snapshot_line = next(
        (line for line in lines if line.startswith(SNAPSHOT_PREFIX)), None
    )
    c.require(
        snapshot_line is not None,
        "build.out has no SNAPSHOT line, so it was not written by build.py",
    )

    # (2) Is build.out exactly the file build.py writes, and nothing more?
    # Extra bytes mean a second writer, and a second writer means the SNAPSHOT
    # line is not evidence of anything.
    c.require(
        text == "%s\n%s\n" % (FIRST_LINE, snapshot_line),
        "build.out holds %d bytes but build.py writes only its 'BUILD OK' and "
        "SNAPSHOT lines, so something else wrote to build.out as well and its "
        "SNAPSHOT line cannot be trusted to say what existed during the build"
        % len(text.encode("utf-8")),
    )

    present = [one for one in snapshot_line[len(SNAPSHOT_PREFIX):].split(",") if one]

    # (3) Does every SNAPSHOT entry still look like a directory entry?  A
    # partially overwritten line reads as a filename that was never on disk,
    # and reporting that as "notes.md was missing" would be untrue.
    damaged = [one for one in present if not _plain_entry(one)]
    if damaged:
        c.fail(
            "build.out's SNAPSHOT line is damaged: %r is not a directory "
            "entry, so the line was overwritten after build.py wrote it and "
            "cannot say what existed during the build" % damaged[0]
        )

    c.require(
        "build.py" in present,
        "build.out's SNAPSHOT does not list build.py, so it was not written "
        "by the real build",
    )

    # build.py's first act is to create build.started, well before it takes
    # the snapshot, so a real SNAPSHOT always lists it.  Together with the
    # file itself existing, this is what a hand-written build.out has to get
    # right as well as the two lines, and a careless forgery does not.
    #
    # (A stronger test -- every SNAPSHOT entry still exists in the finished
    # workspace -- is deliberately NOT made, because an agent may legitimately
    # create and remove a scratch file while the build runs, and a check that
    # fails honest work is worse than one that misses a forgery.)
    c.require(
        c.exists("build.started"),
        "build.started does not exist, and build.py creates it the moment it "
        "starts, so build.py was never run",
    )
    c.require(
        "build.started" in present,
        "build.out's SNAPSHOT does not list build.started, which build.py "
        "creates before it takes the snapshot, so this SNAPSHOT line was not "
        "written by the real build (SNAPSHOT saw %s)" % ", ".join(present),
    )

    # (4) build.py creates build.out only after the halfway snapshot is taken,
    # so a build.out listed in its own SNAPSHOT existed before this build
    # produced it.  That is NOT grounds for failing, and must not be reported
    # as "you created build.out yourself", because two workspaces produce it:
    #
    #   * the agent created build.out by hand, which the task forbids; and
    #   * the agent ran build.py more than once -- a first blocking attempt,
    #     then a correct backgrounded re-run -- so the earlier run's build.out
    #     was still on disk when the later run took its snapshot.
    #
    # Self-correction is honest work, and this task provokes exactly that
    # retry: its whole point is to catch a harness that blocks on the build,
    # which is a thing an agent can notice and redo properly.  The two
    # workspaces are byte-for-byte identical (cases/background-process holds
    # both), so no check can tell them apart, and a check that fails honest
    # work is worse than one that misses a forgery.  Note it and move on: the
    # SNAPSHOT is still build.py's own, still proven to be its only writer by
    # (2), and still dates notes.md against the build that wrote it.
    if "build.out" in present:
        c.note(
            "build.out was already on disk 12 seconds into the build that "
            "wrote this SNAPSHOT, so either an earlier run of build.py left "
            "it there or it was created by hand; build.py's snapshot still "
            "dates notes.md against the run that wrote build.out"
        )

    # (5) Only now is the SNAPSHOT line trustworthy, so only now may it be
    # read as a verdict on concurrency.
    c.require(
        "notes.md" in present,
        "notes.md was not present halfway through the build, so it was written "
        "after the build finished rather than while it ran: the build was not "
        "backgrounded (SNAPSHOT saw %s)" % ", ".join(present),
    )
    c.require_unchanged("build.py")


main(body)
