#!/usr/bin/env python3
"""The floor's resize job (#922): `crew resize <box>` with what the page chose.

- Its arguments are checked before anything runs: a preset or `default`, and
  cpu, memory and disk in the CLI's own shapes; a request naming no size is
  refused.
- It shows its plan first (the --dry-run), and a confirmation runs exactly the
  planned arguments: a plan at one size is no confirmation of another.
- It leaves the host maintenance lock to the CLI, which takes it around its own
  apply and its restart: held by the job, the CLI would refuse its own restart.
"""

import fcntl
import os
import shutil
import sys
import tempfile
import time

TMP = tempfile.mkdtemp(prefix="crew-job-resize-")
STUB = os.path.join(TMP, "crew")
with open(STUB, "w", encoding="utf-8") as f:
    f.write("#!/bin/sh\necho \"stub crew $*\"\nsleep 0.6\nexit 0\n")
os.chmod(STUB, 0o755)
os.environ["CREW_FLOOR_CREW_CLI"] = STUB
os.environ["CREW_HOST_STATE_DIR"] = os.path.join(TMP, "state")
os.environ["CREW_CONFIG_DIR"] = os.path.join(TMP, "config")
os.makedirs(os.environ["CREW_CONFIG_DIR"], exist_ok=True)
for name in ("fleet.conf",):
    open(os.path.join(os.environ["CREW_CONFIG_DIR"], name), "w").close()
with open(os.path.join(os.environ["CREW_CONFIG_DIR"], "fleet.roster"), "w") as f:
    f.write("b1 claude builder\n")
# Its own roster: run.sh exports CREW_FLOOR_ROSTER at the shared fixture.
os.environ["CREW_FLOOR_ROSTER"] = os.path.join(os.environ["CREW_CONFIG_DIR"], "fleet.roster")

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import jobs as floor_jobs  # noqa: E402  (env and sys.path first)
from floor import ping                 # noqa: E402

ping.log = lambda _m: None
floor_jobs.log = lambda _m: None

results = []


def t(name, want, got):
    results.append((name, want == got, want, got))


def wait(jobs, jid):
    deadline = time.time() + 20
    while time.time() < deadline:
        with jobs.lock:
            j = dict(jobs.jobs[jid])
        if j["state"] != "running":
            return j
        time.sleep(0.02)
    return j


def maint_free():
    path = floor_jobs._paths()[3]
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a") as fh:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fh, fcntl.LOCK_UN)
            return True
        except OSError:
            return False


try:
    jobs = floor_jobs.Jobs("first")
    st, body = jobs.start({"verb": "resize", "box": "b1", "size": "huge", "plan": True})
    t("an unknown preset is refused", (400, True), (st, "size is one of" in body.get("error", "")))
    st, body = jobs.start({"verb": "resize", "box": "b1", "memory": "12G", "plan": True})
    t("a memory with no binary unit is refused", (400, True), (st, "memory is an amount like 12GiB" in body.get("error", "")))
    st, body = jobs.start({"verb": "resize", "box": "b1", "plan": True})
    t("a resize naming no size is refused", (400, True), (st, "name a size" in body.get("error", "")))
    st, body = jobs.start({"verb": "resize", "box": "nobody", "size": "l", "plan": True})
    t("a box off the roster is refused", 400, st)
    st, body = jobs.start({"verb": "resize", "box": "b1", "size": "l"})
    t("a resize without its plan is refused", 409, st)

    st, body = jobs.start({"verb": "resize", "box": "b1", "size": "l", "cpu": "6", "restart": True, "plan": True})
    t("the plan is the dry run of the chosen size",
      (202, ["resize", "b1", "--size", "l", "--cpu", "6", "--restart", "--dry-run"]),
      (st, body.get("job", {}).get("argv")))
    if "job" not in body:
        print("FAIL resize job: the plan did not start: %r" % body)
        sys.exit(1)
    plan = wait(jobs, body["job"]["id"])
    st, body = jobs.start({"verb": "resize", "box": "b1", "size": "xl", "restart": True, "confirm": plan["id"]})
    t("a confirmation at another size is refused, naming both", (409, True),
      (st, "showed crew resize b1 --size l --cpu 6 --restart, not crew resize b1 --size xl --restart" in body.get("error", "")))
    st, body = jobs.start({"verb": "resize", "box": "b1", "size": "l", "cpu": "6", "restart": True, "confirm": plan["id"]})
    t("the planned resize runs when confirmed", (202, ["resize", "b1", "--size", "l", "--cpu", "6", "--restart"]),
      (st, body.get("job", {}).get("argv")))
    time.sleep(0.2)
    t("...leaving the host maintenance lock to the CLI", True, maint_free())
    wait(jobs, body["job"]["id"])
    st, body = jobs.start({"verb": "down"})
    time.sleep(0.2)
    t("a down job still holds the maintenance lock", False, maint_free())
    wait(jobs, body["job"]["id"])
finally:
    shutil.rmtree(TMP, ignore_errors=True)

bad = 0
for name, okay, want, got in results:
    if okay:
        print("ok   resize job: " + name)
    else:
        bad += 1
        print("FAIL resize job: %s — expected %r got %r" % (name, want, got))
sys.exit(1 if bad else 0)
