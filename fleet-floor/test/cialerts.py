#!/usr/bin/env python3
"""The CI gate's alerts in the sentinel (#981), offline: a box's `.ci-alerts`
(shared/lib/ready-ci.sh) lands in the store through a probe record, and the
sentinel lists it for a person.

Covered: a repository with no PR CI raised once however many boxes saw it,
with the operator's wording; a stuck hold raised per PR and head, with its
hours; both needing a human (Needs you lists exactly those); a box whose CI
state cannot be written raised off its latest run's log, and not off an
older run's; and every alert gone once the box's file no longer carries it.
"""

import os
import shutil
import sys
import tempfile
import time

TMP = tempfile.mkdtemp(prefix="crew-cialerts-test.")
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import sentinel, store  # noqa: E402

failures = []
passed = 0
NOW = 1_800_000_000


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   cialerts: " + name)
    else:
        failures.append(name)
        print("FAIL cialerts: %s  — expected [%r] got [%r]" % (name, want, got))


FLEET = os.path.join(TMP, "fleet")
os.makedirs(os.path.join(FLEET, "store"))
with open(os.path.join(FLEET, "fleet.roster"), "w") as f:
    f.write("alpha claude builder\nbeta codex reviewer\n")
DB = os.path.join(FLEET, "store", "fleet.sqlite")
store.init(DB)


def record(box, alerts, log=()):
    lines = ["::engine 9.9.9", "::now 2027-01-15T08:00:00Z", "::logstart", "::logend", "::statefiles .identity%s" % (" .ci-alerts" if alerts is not None else ""),
             "::filestart .identity", box + "-bot", "::fileend"]
    if alerts is not None:
        lines += ["::filestart .ci-alerts"] + list(alerts) + ["::fileend"]
    body = ["2027-01-15T07:59:00Z duty run start"] + ["2027-01-15T07:59:01Z " + x for x in log]
    lines += ["::logfrom 1", "::logtotal %d" % len(body), "::filestart duty.log"] + body + ["::fileend"]
    store.ingest_record(box, "\n".join(lines) + "\n", path=DB, now=NOW)


def found():
    return sentinel.detect({"main": FLEET}, os.path.join(TMP, "state"), {}, now=NOW)


SINCE = NOW - 5 * 3600 - 60
record("alpha", ["no-ci acme/docs %d" % (NOW - 60), "stuck acme/site#7 %s pending %d %d" % ("a" * 40, SINCE, NOW - 60)])
record("beta", ["no-ci acme/docs %d" % (NOW - 30)])
f = found()
t("no PR CI is one finding per repository", ["no-pr-ci:acme/docs"], sorted(k for k in f if k.startswith("no-pr-ci")))
t("its words are the operator's", "acme/docs has no PR CI (ceremony workflows missing?)", f.get("no-pr-ci:acme/docs", {}).get("what"))
t("it needs a person", True, f.get("no-pr-ci:acme/docs", {}).get("needs_human"))
stuck = f.get("ci-stuck:acme/site#7@" + "a" * 12, {})
t("a stuck hold is raised per PR and head", "CI for acme/site#7 at aaaaaaaaaaaa has been pending for 5h", stuck.get("what"))
t("it needs a person", True, stuck.get("needs_human"))
t("it names the box", "alpha", stuck.get("evidence", {}).get("box"))

# A line its box last refreshed two days ago is stale: a stopped box's file
# stays in the store, and its alert must not stand forever.
OLD = NOW - 2 * 86400
record("alpha", ["no-ci acme/old %d" % OLD, "stuck acme/site#8 %s pending %d %d" % ("b" * 40, OLD - 3600, OLD),
                 "no-ci acme/new %d" % (OLD + 60)])
record("beta", None)
f = found()
t("stale lines are not raised, a fresh one is", ["no-pr-ci:acme/new"],
  sorted(k for k in f if k.startswith(("no-pr-ci", "ci-stuck"))))

# The box's file no longer carries them: the findings clear.
record("alpha", [])
record("beta", None)
f = found()
t("alerts the boxes dropped clear", [], sorted(k for k in f if k.startswith(("no-pr-ci", "ci-stuck"))))

# A box that cannot record its CI state, in its latest run only.
record("alpha", [], log=["ready-ci: could not record CI state in /x/.ready-ci-seen — the grace and the hold cap restart every tick until it is writable (#981)"])
f = found()
t("an unwritable CI state is raised", True, f.get("ci-state-unwritable:alpha", {}).get("needs_human"))
record("alpha", [], log=["nothing to do"])
conn = store.connect(DB)
conn.execute("DELETE FROM duty_log WHERE box='alpha' AND line LIKE '%could not record%'")
conn.commit()
conn.close()
f = found()
t("and clears when the latest run no longer says it", False, "ci-state-unwritable:alpha" in f)

shutil.rmtree(TMP, ignore_errors=True)
print("cialerts: passed %d, failed %d" % (passed, len(failures)))
sys.exit(1 if failures else 0)
