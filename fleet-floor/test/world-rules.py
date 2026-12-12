#!/usr/bin/env python3
"""The world's rules, in-process (#932): the role that picks a droid, the
behaviour and health a unit reads as (doc 09 §3.2, §3.3, §3.7), the layout's
validation (doc 06 V1–V7, the version, the biome, the seats), seats at first
sight, and the static page's allowlist. floor/world.sh drives the same code
through a running front; this file pins each rule on its own."""

import os
import shutil
import sys
import tempfile

TMP = tempfile.mkdtemp(prefix="crew-world-")
CONF = os.path.join(TMP, "config")
os.makedirs(CONF)
os.environ["CREW_CONFIG_DIR"] = CONF
for _k in ("FLOOR_FIXTURE", "FLOOR_TEST_FIXTURE", "CREW_FLOOR_ROSTER"):
    os.environ.pop(_k, None)
os.environ["CREW_FLEETS_DIR"] = os.path.join(TMP, "no-fleets")
os.environ["CREW_DATA_DIR"] = os.path.join(TMP, "data")
with open(os.path.join(CONF, "fleet.roster"), "w") as f:
    f.write("w-triage claude triage\n")
with open(os.path.join(CONF, "fleet.conf"), "w") as f:
    f.write("FLEET_HUMAN=fixture\nFLEET_REPO=acme/site\n")
PAGE = os.path.join(TMP, "page")
os.makedirs(os.path.join(PAGE, "assets"))
os.environ["CREW_FLOOR_WORLD_DIR"] = PAGE

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import units, world  # noqa: E402

passed, failures = 0, []


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   %s" % name)
    else:
        failures.append(name)
        print("FAIL %s  — expected [%r] got [%r]" % (name, want, got))


# --- the role (doc 09 §3.2): decided from the line and the fleet kind -----------
t("role: a crew role in a project fleet", ("builder", "", ["builder"]), units.droid_role("builder", "site"))
t("role: two roles are multi-role, never one of them", (None, "multi-role", ["builder", "reviewer"]),
  units.droid_role("builder,reviewer", "site"))
t("role: a chair's role in a project fleet is unknown", (None, "unknown-role", ["planner"]),
  units.droid_role("planner", "site"))
t("role: a chair fleet's member is its chair", ("sentinel", "", ["sentinel"]), units.droid_role("sentinel", "sentinel"))
t("role: a crew role in a chair fleet is unknown", (None, "unknown-role", ["builder"]),
  units.droid_role("builder", "mechanic"))
t("role: no role at all is unknown", (None, "unknown-role", []), units.droid_role("", "site"))
u = {"box": "x", "agent": "codex", "room": "reviewer", "status": "idle", "hired": "yes"}
units.apply_role(u, "site")
t("role: the vendor never decides it", ("reviewer", "site"), (u["role"], u["fleet"]))


# --- behaviour (doc 09 §3.3, first match wins) -------------------------------------
def beh(**kw):
    base = {"status": "idle", "intent": "on-duty", "hired": "yes", "ping": None, "source": "live", "note": ""}
    base.update(kw)
    return units.droid_behaviour(base)


t("behaviour: not hired is no droid", ("", "NOT CREATED"), beh(hired="no"))
t("behaviour: not hired while training trains", ("training", "TRAINING"),
  units.droid_behaviour({"hired": "no"}, training=True))
t("behaviour: wedged outranks working", ("silent", "UNREACHABLE"), beh(status="working", ping={"wedged": True}))
t("behaviour: silent", ("silent", "SILENT"), beh(status="silent"))
t("behaviour: offline and stopped is held", ("held", "STOPPED"), beh(status="offline", intent="stopped"))
t("behaviour: offline and off duty is held", ("held", "OFF DUTY"), beh(status="offline", intent="off-duty"))
t("behaviour: offline otherwise is silent, with its note", ("silent", "stopped — crew up starts it"),
  beh(status="offline", note="stopped — crew up starts it"))
t("behaviour: paused is held", ("held", "PAUSED"), beh(status="held", intent="paused"))
t("behaviour: offline and disarmed is held, never an alarm (#203)", ("held", "DISARMED"),
  beh(status="offline", disarmed=True))
t("behaviour: offline and paused is held", ("held", "PAUSED"), beh(status="offline", paused=True, disarmed=True))
t("behaviour: stuck works, flagged", ("working", "STUCK"), beh(status="stuck"))
t("behaviour: working", ("working", ""), beh(status="working"))
t("behaviour: a stored reading never works", ("idle", "LAST SEEN"), beh(status="working", source="stored"))
t("behaviour: limited sleeps", ("asleep", "LIMITED"), beh(status="limited"))
t("behaviour: a login needed holds", ("held", "LOGIN NEEDED"), beh(status="auth"))
t("behaviour: asleep", ("asleep", ""), beh(status="asleep"))
t("behaviour: waiting is idle, flagged", ("idle", "WAITING ON A HUMAN"), beh(status="waiting"))
t("behaviour: suppressed is idle, flagged", ("idle", "SUPPRESSED"), beh(status="suppressed"))
t("behaviour: idle", ("idle", ""), beh(status="idle"))


# --- health (doc 09 §3.7) --------------------------------------------------------
def hp(**kw):
    base = {"status": "idle", "intent": "on-duty", "hired": "yes", "ping": {"ok": True}, "sessions": []}
    base.update(kw)
    return units.droid_hp(base)


t("hp: by behaviour", [5, 60, 85, 95, 100, 50],
  [hp(status="silent"), hp(status="held"), hp(status="asleep"), hp(status="idle"), hp(status="working"),
   hp(status="stuck")])
t("hp: less 5 per aborted session in 24 h", 85,
  hp(status="idle", sessions=[{"ago": 30, "rc": 1}, {"ago": 60, "out": "TERMINAL", "rc": 0},
                              {"ago": 2000, "rc": 1}, {"ago": 10, "rc": 0, "out": "ok"}]))
t("hp: less 10 for a failing ping not yet wedged", 85, hp(status="idle", ping={"ok": False, "wedged": False}))
t("hp: floored at 5", 5, hp(status="silent", sessions=[{"ago": 1, "rc": 1}] * 5))
t("hp: no droid, no bar", None, hp(hired="no"))

# --- geometry and validation (doc 06 V1–V7) ---------------------------------------
P = {"type": "planner", "x": 0, "z": 32, "rot": 0}
S = {"type": "sentinel", "x": -33, "z": 32, "rot": 0}
M = {"type": "mechanic", "x": 34, "z": 32, "rot": 0}
C = {"type": "crew", "fleet": "site", "x": -26, "z": -8, "rot": 0}


def doc(*b, **kw):
    d = {"version": 1, "seed": 7, "biome": "dust", "buildings": list(b), "seats": {}}
    d.update(kw)
    return d


clean, err = world.validate(doc(C, M, S, P), {"site"})
t("validate: the demo layout passes", "", err)
t("validate: sorted in build order", ["planner", "sentinel", "mechanic", "crew"], [b["type"] for b in clean["buildings"]])
t("validate: zone is read as fleet", "site",
  world.validate(doc(P, S, M, {"type": "crew", "zone": "site", "x": -26, "z": -8}), {"site"})[0]["buildings"][3]["fleet"])
t("validate: rot snaps to quarter turns", 90, world.validate(doc(dict(P, rot=100)), set())[0]["buildings"][0]["rot"])
t("validate: a colour int becomes #rrggbb", "#2f6bff", world.validate(doc(P, S, M, dict(C, color=0x2f6bff)), {"site"})[0]["buildings"][3]["color"])
t("validate: 1 m apart passes, closer does not", ("", True),
  (world.validate(doc(P, dict(S, x=-10.35 - 1 - 6.755, z=32)), set())[1],
   "overlap" in world.validate(doc(P, dict(S, x=-10.35 - 0.9 - 6.755, z=32)), set())[1]))
t("validate: the footprint is checked as it is turned", (True, ""),
  ("out of the terrain" in world.validate(doc(dict(P, x=140, z=0, rot=0)), set())[1],
   world.validate(doc(dict(P, x=140, z=0, rot=90)), set())[1]))
t("validate: an orphan building carried unchanged stays", "",
  world.validate(doc(P, S, M, dict(C, fleet="gone")), {"site"}, stored=doc(P, S, M, dict(C, fleet="gone")))[1])
t("validate: ...but may not move", True,
  "no fleet called gone" in world.validate(doc(P, S, M, dict(C, fleet="gone", x=-20)), {"site"},
                                          stored=doc(P, S, M, dict(C, fleet="gone")))[1])
t("validate: a chair is not a crew", True, "host chair" in world.validate(doc(P, S, M, dict(C, fleet="planner")), {"planner"})[1])
t("validate: the seed is a uint32", True, "seed" in world.validate(doc(P, seed=-1), set())[1])
t("validate: build is progress in [0, 1)", True, "build" in world.validate(doc(dict(P, build=1)), set())[1])
t("validate: seats: desk or a cubicle", "", world.validate(doc(P, seats={"site": {"a": "desk", "b": 9}}), set())[1])
t("validate: ...0 is the desk, and the desk is one", True,
  "share seat desk" in world.validate(doc(P, seats={"site": {"a": "desk", "c": 0}}), set())[1])
t("validate: ...there is no cubicle 10", True, "seat" in world.validate(doc(P, seats={"site": {"a": 10}}), set())[1])

# --- seats at first sight (doc 09 §6.3) -------------------------------------------
d = {"seats": {"site": {"old": 3}}}
world._assign_seats(d, {"site": [("t1", "triage"), ("b1", "builder"), ("t2", "triage")]}, {})
t("seats: the first triage at the desk, then the lowest free cubicle; a member gone loses its seat",
  {"t1": "desk", "b1": 1, "t2": 2}, d["seats"]["site"])
d = {"seats": {}}
world._assign_seats(d, {"site": [("m%d" % i, "builder") for i in range(12)]}, {})
t("seats: nine cubicles, and the rest overflow unseated", 9, len(d["seats"]["site"]))
d = {"seats": {"site": {"q": 4}}}
world._assign_seats(d, {"site": [("a", "builder")]}, {"site": {"q"}})
t("seats: a seat reserved for training is kept", {"q": 4, "a": 1}, d["seats"]["site"])
t("seats: the room's id comes from the repository", ["site", "my-repo", "x2"],
  [world._id_from_repo("acme/site"), world._id_from_repo("acme/My_Repo"), world._id_from_repo("acme/2x2")])

# --- the page's allowlist (doc 09 §7.3) --------------------------------------------
with open(os.path.join(PAGE, "assets", "a.glb"), "w") as f:
    f.write("x")
t("static: no manifest, a file under assets is served as its type", "model/gltf-binary",
  (world.resolve_static("assets/a.glb") or (None, None))[1])
with open(os.path.join(PAGE, "assets", "manifest.json"), "w") as f:
    f.write('{"assets":[{"name":"b.glb"}]}')
t("static: with a manifest, only its names", None, world.resolve_static("assets/a.glb"))
t("static: an unknown extension is refused", None, world.resolve_static("assets/x.sh"))
t("static: traversal is refused", [None, None, None],
  [world.resolve_static(p) for p in ("assets/../../etc/passwd", "../x.json", "vendor/./x.js")])
os.symlink("/etc/hostname", os.path.join(PAGE, "assets", "link.json"))
t("static: a link out of the tree is refused", None, world.resolve_static("assets/link.json"))

# The page's tree is fleet-floor/ itself (M10): it holds the collector, the
# tests and the sources, so only the pages, the assets and three.js are served.
for rel in ("server/floor.py", "src/app.js", "dev/world/demesh.cjs", "vendor/other.js", "vendor/three/x.js"):
    os.makedirs(os.path.dirname(os.path.join(PAGE, rel)), exist_ok=True)
    with open(os.path.join(PAGE, rel), "w") as f:
        f.write("x")
t("static: the root serves the pages, the assets and three.js, nothing else",
  [None, None, None, None, None, "text/javascript; charset=utf-8", "text/html; charset=utf-8", "text/html; charset=utf-8"],
  [(world.resolve_static(p) or (None, None))[1] for p in
   ("server/floor.py", "src/app.js", "dev/world/demesh.cjs", "vendor/other.js", "build.sh",
    "vendor/three/x.js", "index.html", "phone/index.html")])
t("static: no subdirectory of assets or vendor/three", [None, None],
  [world.resolve_static(p) for p in ("assets/sub/b.glb", "vendor/three/sub/x.js")])

shutil.rmtree(TMP, ignore_errors=True)
print("-- world-rules: %d ok, %d failed" % (passed, len(failures)))
sys.exit(1 if failures else 0)
