"""Fleet World's collector (#932): the host as one world.

Host-level, answered by the front alone (a fleet's child answers its one
fleet, as for the policy and the queue). Everything here is a view over crew
or a thin orchestrator over crew's verbs; the floor adds no flow of its own:

  GET  /api/world/state       every fleet as a building with its members, the
                              chairs, the host's room, pressure, spend, policy
                              and the scheduler's queue, Needs you, activity
  GET  /api/world             the layout document and its etag
  PUT  /api/world             the layout, validated whole (doc 06's rules),
                              etag-checked, written atomically, journalled
  GET  /api/world/activity    one merged feed, newest first, ?since=<cursor>
  GET  /api/world/train       the training queue, each item's phase
  POST /api/world/train       enqueue a member's training (the confirmation)
  DELETE /api/world/train/<id>          refund a queued item
  POST /api/world/train/<id>/retry      restart a stopped queue at its head
  POST /api/world/rooms       a new fleet for one repository, placed
  POST /api/world/discharge   `crew box rm` one member, its seat freed
  POST /api/world/demolish    discharge every member, `crew fleet rm`, the
                              building removed
  POST /api/world/command     start-all / stop-all / wake-silent on every
                              fleet, the chairs included
  GET  /, /assets/…, /vendor/three/…, /phone/   the floor's pages (serve_static;
                               server.py's page_route redirects the old ones)

The layout is the host's (doc 09 §6): `<data dir>/world/world.json`, mode
0640, one per host's service, shared by every operator login. A fleet, a chair
or a member never depends on it: deleting the file loses placement, colours
and seats, nothing else.
"""

import hashlib
import http.client
import json
import math
import os
import random
import re
import socket
import tempfile
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

from floor import CREW_ROOT
from floor.fleets import data_dir, fleets_dir, roster_names, service_conf_value, valid_id
from floor.ping import PING_INTERVAL_S, log
from floor.roster import FLOOR_VERSION, RE_BOX, RE_SIZE, profile_models, profile_names

# --------------------------------------------------------------------------
# The rules of the place (doc 03, doc 06)
# --------------------------------------------------------------------------

VERSION = 1
TER = 150.0          # |x|, |z| of the terrain
WGAP = 1.0           # metres between two footprints, at least
SEATS = 10           # every room: the triage desk and nine cubicles (Q4, fixed)
CHAIRS = ("planner", "sentinel", "mechanic")
TYPES = ("planner", "sentinel", "mechanic", "crew")
BORDER = {"planner": 0, "sentinel": 1, "mechanic": 2, "crew": 3}
CREW_ROLES = ("triage", "builder", "reviewer")
BIOMES = ("dust",)
PALETTE = ["#ff2457", "#00a8c6", "#ffc400", "#e0349b", "#2f6bff", "#ff7a00", "#a23cff", "#00c46a"]
PALETTE_SPARE = "#5fd6ff"
CHAIR_COLOR = {"planner": "#ffb050", "sentinel": "#ff3030", "mechanic": "#3cff64"}
RESERVED_IDS = ("planner", "sentinel", "mechanic", "default")
RE_REPO = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$")
RE_COLOR = re.compile(r"^#[0-9a-fA-F]{6}$")
RE_ENTRIES = re.compile(r"^(gh|agent|tg):[A-Za-z0-9][A-Za-z0-9._-]{0,63}(,(gh|agent|tg):[A-Za-z0-9][A-Za-z0-9._-]{0,63})*$")
RE_TS = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)\s+(.*)$")

# Footprints, building frame, [x, z] — doc 03 §2.1, authoritative.
FOOTPRINTS = {
    "planner": [(-10.35, -7.35), (10.35, -7.35), (10.35, 0.35), (5.85, 0.35), (5.85, 7.35),
                (-5.85, 7.35), (-5.85, 0.35), (-10.35, 0.35)],
    "sentinel": [(-3.377, -5.85), (3.377, -5.85), (6.755, 0), (3.377, 5.85), (-3.377, 5.85), (-6.755, 0)],
    "mechanic": [(-7.35, -6.35), (7.35, -6.35), (7.35, 6.35), (0.15, 6.35), (0.15, 2.35), (-7.35, 2.35)],
    "crew": [(-19.2, -15.25), (-10.5, -15.25), (-10.5, -13.65), (19.2, -13.65), (19.2, 9.65),
             (11.4, 9.65), (11.4, 15.25), (-3.3, 15.25), (-3.3, 9.65), (-14.4, 9.65),
             (-14.4, 4.75), (-19.2, 4.75)],
}

# What the page reads each section for, and how old a reading may be served
# before it is read again in the background (doc 09 §5.1).
SECTION_TTL = {"needs": 30, "pressure": 60, "spend": 60, "policy": 30, "host": 20}
STATE_CACHE_S = 2.0
CHILD_TIMEOUT_S = 5.0


def _now_iso(t=None):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t if t is not None else time.time()))


# --------------------------------------------------------------------------
# Geometry: the prototype's polygon test, exactly (doc 06 V6)
# --------------------------------------------------------------------------

def _rot(r, p):
    a = r * math.pi / 2
    c, s = math.cos(a), math.sin(a)
    return (p[0] * c + p[1] * s, -p[0] * s + p[1] * c)


def world_poly(b):
    r = int(round(b["rot"] / 90.0)) % 4
    return [(b["x"] + q[0], b["z"] + q[1]) for q in (_rot(r, p) for p in FOOTPRINTS[b["type"]])]


def _orient(p, q, r):
    return (q[0] - p[0]) * (r[1] - p[1]) - (q[1] - p[1]) * (r[0] - p[0])


def _seg_cross(a, b, c, d):
    d1, d2, d3, d4 = _orient(a, b, c), _orient(a, b, d), _orient(c, d, a), _orient(c, d, b)
    return (d1 > 0) != (d2 > 0) and (d3 > 0) != (d4 > 0)


def _inside(x, z, poly):
    hit, n = False, len(poly)
    for i in range(n):
        (xi, zi), (xj, zj) = poly[i], poly[(i - 1) % n]
        if (zi > z) != (zj > z) and x < (xj - xi) * (z - zi) / ((zj - zi) or 1e-12) + xi:
            hit = not hit
    return hit


def _seg_dist(px, pz, a, b):
    dx, dz = b[0] - a[0], b[1] - a[1]
    ll = dx * dx + dz * dz
    t = 0.0 if ll == 0 else max(0.0, min(1.0, ((px - a[0]) * dx + (pz - a[1]) * dz) / ll))
    return math.hypot(px - (a[0] + t * dx), pz - (a[1] + t * dz))


def poly_dist(A, B):
    na, nb = len(A), len(B)
    for i in range(na):
        for j in range(nb):
            if _seg_cross(A[i], A[(i + 1) % na], B[j], B[(j + 1) % nb]):
                return 0.0
    if _inside(A[0][0], A[0][1], B) or _inside(B[0][0], B[0][1], A):
        return 0.0
    m = 1e9
    for i in range(na):
        for j in range(nb):
            m = min(m, _seg_dist(A[i][0], A[i][1], B[j], B[(j + 1) % nb]),
                    _seg_dist(B[j][0], B[j][1], A[i], A[(i + 1) % na]))
    return m


# --------------------------------------------------------------------------
# The fleets, through one door: the home fleet in-process, every other one
# through its child floor with the front's own credentials (#814).
# --------------------------------------------------------------------------

class Ctx:
    """Set by server.serve() in the front: what the world reaches fleets by."""
    children = None
    fleet = None
    jobs = None
    home_fid = None
    host_jobs = None


def fleet_list():
    """[{id, dir, chair}] — every fleet the host carries, the home first."""
    if Ctx.children is None:
        return []
    out = []
    for fid, d in Ctx.children.fleets():
        if not os.path.isfile(os.path.join(d, "fleet.roster")):
            continue
        out.append({"id": fid, "dir": d, "chair": fid if fid in CHAIRS else ""})
    return out


def _is_home(fid):
    return Ctx.fleet is not None and fid == Ctx.home_fid


def _kid_call(fid, method, path, body=None, actor="", timeout=CHILD_TIMEOUT_S):
    kid = Ctx.children.get(fid) if Ctx.children is not None else None
    if not kid:
        return 404, {"ok": False, "error": "no fleet %r on this host" % fid}
    conn = http.client.HTTPConnection("127.0.0.1", kid["port"], timeout=timeout)
    headers = {"Authorization": "Basic " + kid["auth"], "X-Crew-Floor-Actor": actor or ""}
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = str(len(data))
    try:
        conn.request(method, path, body=data, headers=headers)
        r = conn.getresponse()
        payload = r.read()
    except (OSError, http.client.HTTPException) as e:
        return 502, {"ok": False, "error": "fleet %s's floor did not answer: %s" % (fid, e)}
    finally:
        conn.close()
    try:
        return r.status, json.loads(payload.decode("utf-8") or "null")
    except ValueError:
        return r.status, {"ok": False, "error": payload.decode("utf-8", "replace")[:300]}


def fleet_snapshot(fid):
    if _is_home(fid):
        return 200, Ctx.fleet.get()
    return _kid_call(fid, "GET", "/api/fleet")


def fleet_command(fid, body, actor, timeout=960):
    if _is_home(fid):
        from floor.actions import do_command
        return do_command(Ctx.fleet, body, actor=actor)
    return _kid_call(fid, "POST", "/api/command", body, actor, timeout=timeout)


def fleet_roster(fid):
    if _is_home(fid):
        from floor.roster import roster_snapshot
        return 200, roster_snapshot()
    return _kid_call(fid, "GET", "/api/roster")


def fleet_job_start(fid, body, actor):
    if _is_home(fid):
        return Ctx.jobs.start(body, actor=actor)
    return _kid_call(fid, "POST", "/api/jobs", body, actor)


def fleet_job_get(fid, job_id):
    if _is_home(fid):
        j = Ctx.jobs.get(job_id)
        return (200, j) if j else (404, None)
    return _kid_call(fid, "GET", "/api/jobs?id=" + job_id)


def fleet_inflight(fid):
    if _is_home(fid):
        from floor.inflight import INFLIGHT
        return 200, INFLIGHT.snapshot()
    return _kid_call(fid, "GET", "/api/actions")


def fleet_repos(d):
    """A fleet's work entries (repos.txt), comments off — server._registry_repos's parse."""
    out = []
    try:
        with open(os.path.join(d, "repos.txt"), encoding="utf-8") as f:
            for line in f:
                tok = line.split("#", 1)[0].strip().split()
                if tok and RE_REPO.match(tok[0]):
                    out.append(tok[0])
    except OSError:
        pass
    return out


def _schedule(d):
    sched = "on"
    try:
        with open(os.path.join(d, "fleet.conf"), encoding="utf-8") as f:
            for line in f:
                s = line.strip().replace('"', "").replace("'", "")
                if s.startswith("HOST_SCHEDULE="):
                    sched = "off" if s.split("=", 1)[1].strip() == "off" else "on"
    except OSError:
        pass
    return sched


def _roster_roles(d):
    """[(box, role column)] of a fleet's roster, in order."""
    out = []
    try:
        with open(os.path.join(d, "fleet.roster"), encoding="utf-8") as f:
            for line in f:
                s = line.split("#", 1)[0].split()
                if len(s) >= 3:
                    out.append((s[0], s[2]))
    except OSError:
        pass
    return out


# --------------------------------------------------------------------------
# The layout document (doc 06, doc 09 §4.2, §6)
# --------------------------------------------------------------------------

_store_lock = threading.RLock()


def world_dir():
    return os.path.join(data_dir(), "world")


def _world_path():
    return os.path.join(world_dir(), "world.json")


def _journal_path():
    return os.path.join(world_dir(), ".world-journal.log")


def bootstrap_biome():
    b = service_conf_value("WORLD_BIOME") or "dust"
    if b not in BIOMES:
        log("world: WORLD_BIOME=%s is not a biome this version knows (%s) — using dust" % (b, ", ".join(BIOMES)))
        return "dust"
    return b


def _etag(raw):
    return hashlib.sha256(raw).hexdigest()


def _write_atomic(path, raw, mode=0o640):
    d = os.path.dirname(path)
    os.makedirs(d, mode=0o750, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".world.", dir=d)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(raw)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _encode(doc):
    return (json.dumps(doc, indent=1, sort_keys=True) + "\n").encode("utf-8")


def load_world():
    """(doc, etag, note). A missing file is created: a new planet, empty."""
    with _store_lock:
        path = _world_path()
        try:
            with open(path, "rb") as f:
                raw = f.read()
        except FileNotFoundError:
            doc = {"version": VERSION, "seed": random.SystemRandom().randrange(1, 2 ** 31),
                   "biome": bootstrap_biome(), "buildings": [], "seats": {}}
            raw = _encode(doc)
            _write_atomic(path, raw)
            journal("floor", "world created: seed %d, biome %s" % (doc["seed"], doc["biome"]), "", _etag(raw))
            return doc, _etag(raw), ""
        try:
            doc = json.loads(raw.decode("utf-8"))
        except ValueError as e:
            raise WorldError(500, "the stored world %s is not JSON (%s) — fix or remove it" % (path, e))
        note = ""
        if isinstance(doc, dict) and isinstance(doc.get("version"), int) and doc["version"] > VERSION:
            raise WorldError(500, "the stored world is version %d; this version reads version %d — "
                                  "upgrade crew, the file is left as it is" % (doc["version"], VERSION))
        if isinstance(doc, dict) and doc.get("biome") not in BIOMES:
            note = "the stored biome %r is unknown to this crew — drawn as dust" % doc.get("biome")
        return doc, _etag(raw), note


class WorldError(Exception):
    def __init__(self, status, msg):
        Exception.__init__(self, msg)
        self.status = status


def journal(actor, what, before, after):
    line = "%s actor=%s %s before=%s after=%s\n" % (
        _now_iso(), actor or "-", " ".join(str(what).split())[:600], (before or "-")[:16], (after or "-")[:16])
    try:
        os.makedirs(world_dir(), mode=0o750, exist_ok=True)
        with open(_journal_path(), "a", encoding="utf-8") as f:
            f.write(line)
        return True
    except OSError as e:
        log("world: journal not written (%s)" % e)
        return False


def _norm_slot(v):
    if v == "desk" or v == 0:
        return "desk"
    if isinstance(v, int) and not isinstance(v, bool) and 1 <= v <= SEATS - 1:
        return v
    raise ValueError("a seat is \"desk\" or a cubicle 1 to %d, not %r" % (SEATS - 1, v))


def validate(doc, known_fleets, stored=None):
    """(clean, "") or (None, why) — doc 06 §2.2's V1–V7, plus the version, the
    biome, the colours and the seats. A building carried unchanged from the
    stored document is not asked V4 again: an orphan lot (its fleet deleted)
    stays until the operator clears it (doc 09 §3.1)."""
    if not isinstance(doc, dict):
        return None, "the world is an object"
    known_keys = {"version", "seed", "biome", "buildings", "seats", "id"}
    extra = sorted(set(doc) - known_keys)
    if extra:
        return None, ("unknown field%s %s — staffing is crew's, read live, and is never stored in the layout"
                      % ("s" if len(extra) > 1 else "", ", ".join(extra)))
    ver = doc.get("version", 1)
    if not isinstance(ver, int) or isinstance(ver, bool) or ver < 1:
        return None, "version is a whole number"
    if ver > VERSION:
        return None, "version %d is newer than this crew's (%d) — nothing written" % (ver, VERSION)
    seed = doc.get("seed")
    if not isinstance(seed, int) or isinstance(seed, bool) or not 0 <= seed <= 0xFFFFFFFF:
        return None, "seed is an unsigned 32-bit integer"
    biome = doc.get("biome")
    if stored is not None and biome != stored.get("biome"):
        return None, ("the biome is the host's, chosen at bootstrap (WORLD_BIOME) — %r cannot be changed to %r here"
                      % (stored.get("biome"), biome))
    blds = doc.get("buildings")
    if not isinstance(blds, list):                                              # V1
        return None, "no buildings list"
    before = {}
    for b in (stored or {}).get("buildings") or []:
        if isinstance(b, dict):
            before[_key(b)] = b
    clean, keys, used_colors = [], {}, set()
    for n, b in enumerate(blds, 1):
        if not isinstance(b, dict):
            return None, "building %d is not an object" % n
        t = b.get("type")
        if t not in TYPES:                                                      # V2
            return None, "building %d: unknown type %s" % (n, t)
        x, z = b.get("x"), b.get("z")
        if not all(isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v) for v in (x, z)):
            return None, "building %d: position out of the terrain" % n
        rot = b.get("rot", 0)
        if not isinstance(rot, (int, float)) or isinstance(rot, bool) or not math.isfinite(rot):
            return None, "building %d: rot is a number of degrees" % n
        fid = b.get("fleet", b.get("zone")) if t == "crew" else t
        if t == "crew" and (not isinstance(fid, str) or not valid_id(fid)):
            return None, "building %d: a room names its fleet" % n
        c = {"type": t, "fleet": fid, "x": float(x), "z": float(z), "rot": (int(round(rot / 90.0)) % 4) * 90}
        for p in world_poly(c):                                                 # V3, the whole footprint
            if abs(p[0]) > TER or abs(p[1]) > TER:
                return None, "building %d: position out of the terrain" % n
        key = _key(c)
        if t == "crew" and fid not in known_fleets:                             # V4
            old = before.get(key)
            if not old or (old.get("x"), old.get("z")) != (c["x"], c["z"]) or old.get("rot", 0) != c["rot"]:
                return None, "building %d: no fleet called %s" % (n, fid)
        if t == "crew" and fid in CHAIRS:
            return None, "building %d: %s is a host chair, not a crew" % (n, fid)
        if key in keys:                                                         # V5
            return None, "two buildings for %s" % key
        color = b.get("color")
        if color is None:
            color = CHAIR_COLOR[t] if t != "crew" else ""
        elif isinstance(color, int) and not isinstance(color, bool) and 0 <= color <= 0xFFFFFF:
            color = "#%06x" % color
        elif not isinstance(color, str) or not RE_COLOR.match(color):
            return None, "building %d: color is #rrggbb" % n
        c["color"] = color.lower()
        if t == "crew" and c["color"]:
            used_colors.add(c["color"])
        built = b.get("built_at")
        if built is not None and (not isinstance(built, str) or len(built) > 40):
            return None, "building %d: built_at is a timestamp" % n
        c["built_at"] = built or _now_iso()
        if "build" in b:
            bp = b["build"]
            if not isinstance(bp, (int, float)) or isinstance(bp, bool) or not 0 <= bp < 1:
                return None, "building %d: build is construction progress in [0, 1)" % n
            c["build"] = round(float(bp), 3)
        keys[key] = c
        clean.append(c)
    # Colours: a room with none takes the first free of the palette.
    for c in clean:
        if c["type"] == "crew" and not c["color"]:
            free = [p for p in PALETTE if p not in used_colors]
            c["color"] = free[0] if free else PALETTE_SPARE
            used_colors.add(c["color"])
    polys = [(c, world_poly(c)) for c in clean]                                 # V6
    for i in range(len(polys)):
        for j in range(i + 1, len(polys)):
            if poly_dist(polys[i][1], polys[j][1]) < WGAP - 0.01:
                return None, "%s and %s overlap (%g m apart at least)" % (
                    _key(polys[i][0]), _key(polys[j][0]), WGAP)
    have = {c["type"] for c in clean}                                          # V7
    if ("sentinel" in have and "planner" not in have) or ("mechanic" in have and "sentinel" not in have) \
            or ("crew" in have and "mechanic" not in have):
        return None, "the build order is planner, sentinel, mechanic, then crews"
    clean.sort(key=lambda c: BORDER[c["type"]])
    seats = doc.get("seats", {})
    if not isinstance(seats, dict):
        return None, "seats is {fleet: {box: seat}}"
    cs = {}
    for fid, m in seats.items():
        if not valid_id(fid) or not isinstance(m, dict):
            return None, "seats: %r is not a fleet's seat map" % (fid,)
        taken = {}
        for box, slot in m.items():
            if not isinstance(box, str) or not RE_BOX.match(box):
                return None, "seats: %r is not a box name" % (box,)
            try:
                slot = _norm_slot(slot)
            except ValueError as e:
                return None, "seats: %s: %s" % (box, e)
            if slot in taken:
                return None, "seats: %s and %s share seat %s in %s" % (taken[slot], box, slot, fid)
            taken[slot] = box
        if taken:
            cs[fid] = {b: s for s, b in taken.items()}
    out = {"version": VERSION, "seed": seed, "biome": biome, "buildings": clean, "seats": cs}
    return out, ""


def _key(b):
    return "crew:%s" % (b.get("fleet") or b.get("zone")) if b.get("type") == "crew" else str(b.get("type"))


def _describe_change(a, b):
    """What changed between two layouts, for the journal."""
    out = []
    ka = {_key(x): x for x in a.get("buildings") or []}
    kb = {_key(x): x for x in b.get("buildings") or []}
    for k in sorted(set(kb) - set(ka)):
        out.append("placed %s at (%g, %g) rot %d" % (k, kb[k]["x"], kb[k]["z"], kb[k]["rot"]))
    for k in sorted(set(ka) - set(kb)):
        out.append("removed %s" % k)
    for k in sorted(set(ka) & set(kb)):
        x, y = ka[k], kb[k]
        if (x.get("x"), x.get("z")) != (y.get("x"), y.get("z")):
            out.append("moved %s to (%g, %g)" % (k, y["x"], y["z"]))
        if x.get("rot") != y.get("rot"):
            out.append("rotated %s to %d" % (k, y["rot"]))
        if x.get("color") != y.get("color"):
            out.append("coloured %s %s" % (k, y.get("color")))
        if ("build" in x) and ("build" not in y):
            out.append("finished %s" % k)
    sa, sb = a.get("seats") or {}, b.get("seats") or {}
    for fid in sorted(set(sa) | set(sb)):
        ma, mb = sa.get(fid) or {}, sb.get(fid) or {}
        for box in sorted(set(ma) | set(mb)):
            if box not in mb:
                out.append("freed %s/%s" % (fid, box))
            elif ma.get(box) != mb[box]:
                out.append("seated %s/%s at %s" % (fid, box, mb[box]))
    return "; ".join(out) or "no change"


def put_world(body, actor):
    """PUT /api/world {world, etag}: (status, result)."""
    if not isinstance(body, dict) or not isinstance(body.get("world"), dict):
        return 400, {"ok": False, "error": "the body is {\"world\": {...}, \"etag\": \"<the one read>\"}"}
    known = {f["id"] for f in fleet_list()}
    with _store_lock:
        try:
            stored, etag, _note = load_world()
        except WorldError as e:
            return e.status, {"ok": False, "error": str(e)}
        if str(body.get("etag", "")) != etag:
            return 409, {"ok": False, "busy": True, "etag": etag,
                         "error": "the world changed since it was read (another tab or operator) — "
                                  "reload it; nothing was written"}
        clean, err = validate(body["world"], known, stored)
        if err:
            return 400, {"ok": False, "error": err}
        return _store(stored, clean, etag, actor)


def _store(stored, clean, etag, actor, what=None):
    raw = _encode(clean)
    after = _etag(raw)
    if after == etag:
        return 200, {"ok": True, "world": clean, "etag": etag, "changed": "no change"}
    try:
        _write_atomic(_world_path(), raw)
    except OSError as e:
        return 500, {"ok": False, "error": "the world could not be written: %s" % e}
    change = what or _describe_change(stored, clean)
    recorded = journal(actor, change, etag, after)
    res = {"ok": True, "world": clean, "etag": after, "changed": change, "recorded": recorded}
    if not recorded:
        return 500, dict(res, error="the layout LANDED and its journal line could not be written")
    return 200, res


def mutate(fn, actor, what):
    """Apply fn(doc) -> doc|None to the stored layout under the lock, valid
    or refused: the world's own edits (a seat reserved, a building removed)."""
    with _store_lock:
        stored, etag, _note = load_world()
        doc = json.loads(json.dumps(stored))
        doc.setdefault("seats", {})
        nd = fn(doc)
        if nd is None:
            return 200, {"ok": True, "etag": etag, "changed": "no change"}
        clean, err = validate(nd, {f["id"] for f in fleet_list()}, stored)
        if err:
            return 400, {"ok": False, "error": err}
        return _store(stored, clean, etag, actor, what)


# --------------------------------------------------------------------------
# Seats (doc 09 §6.3): assigned on training, or at first sight — the first
# triage at the desk, everyone else the lowest free cubicle; a member keeps
# its seat (and so its colour) for life; a member gone from its roster loses
# it. Decided here, once, and persisted, so every tab draws the same room.
# --------------------------------------------------------------------------

def _assign_seats(doc, rosters, reserved):
    """rosters: {fid: [(box, roles csv)]} for the project fleets that were
    read. reserved: {fid: {box}} queued for training. Returns True if the
    seat map changed."""
    seats = doc.setdefault("seats", {})
    changed = False
    for fid, members in rosters.items():
        m = dict(seats.get(fid) or {})
        names = {b for b, _r in members} | set(reserved.get(fid, ()))
        for box in list(m):
            if box not in names:
                del m[box]
                changed = True
        taken = set(m.values())
        for box, roles in members:
            if box in m:
                continue
            if roles == "triage" and "desk" not in taken:
                m[box] = "desk"
            else:
                free = [i for i in range(1, SEATS) if i not in taken]
                if not free:
                    continue          # overflow: drawn without a droid (§3.2)
                m[box] = free[0]
            taken.add(m[box])
            changed = True
        if m:
            seats[fid] = m
        elif fid in seats:
            del seats[fid]
            changed = True
    return changed


def free_seat(doc, fid, box, triage=False):
    taken = set((doc.get("seats") or {}).get(fid, {}).values())
    if triage and "desk" not in taken:
        return "desk"
    for i in range(1, SEATS):
        if i not in taken:
            return i
    return None


# --------------------------------------------------------------------------
# Sections the state carries, each read in the background and served as last
# read: a slow `crew usage` or GitHub never holds the state poll (§5.1).
# --------------------------------------------------------------------------

class Section:
    def __init__(self, name, fn, ttl):
        self.name, self.fn, self.ttl = name, fn, ttl
        self.lock = threading.Lock()
        self.value, self.at, self.busy, self.error = None, 0.0, False, ""

    def _refresh(self):
        try:
            v = self.fn()
            with self.lock:
                self.value, self.at, self.error = v, time.time(), ""
        except Exception as e:                              # noqa: BLE001
            with self.lock:
                self.error, self.at = str(e), time.time()
        finally:
            with self.lock:
                self.busy = False

    def get(self, wait=False):
        with self.lock:
            due = time.time() - self.at > self.ttl and not self.busy
            if due:
                self.busy = True
        if due:
            if wait:
                self._refresh()
            else:
                threading.Thread(target=self._refresh, daemon=True).start()
        with self.lock:
            return self.value


def _needs():
    from floor import queue as q
    return q.snapshot()


def _pressure():
    from floor import queue as q
    return q.pressure()


def _spend():
    from floor import queue as q
    return q.spend()


def _policy():
    from floor import policy
    return policy.snapshot()


def _host():
    from floor.hostroom import host_snapshot
    return host_snapshot()


SECTIONS = {"needs": Section("needs", _needs, SECTION_TTL["needs"]),
            "pressure": Section("pressure", _pressure, SECTION_TTL["pressure"]),
            "spend": Section("spend", _spend, SECTION_TTL["spend"]),
            "policy": Section("policy", _policy, SECTION_TTL["policy"]),
            "host": Section("host", _host, SECTION_TTL["host"])}


# --------------------------------------------------------------------------
# GET /api/world/state (doc 09 §4.1)
# --------------------------------------------------------------------------

_state_lock = threading.Lock()
_state_cache = {"at": 0.0, "body": None}
_last_good = {}      # fid -> (snapshot, at)


def _fetch(fid):
    try:
        st, snap = fleet_snapshot(fid)
    except Exception as e:                                  # noqa: BLE001
        return None, str(e)
    if st != 200 or not isinstance(snap, dict):
        return None, (snap or {}).get("error") if isinstance(snap, dict) else "status %s" % st
    return snap, ""


def state(fresh=False):
    with _state_lock:
        if not fresh and _state_cache["body"] is not None and time.time() - _state_cache["at"] < STATE_CACHE_S:
            return _state_cache["body"]
    body = _build_state(fresh)
    with _state_lock:
        _state_cache["at"], _state_cache["body"] = time.time(), body
    return body


def _build_state(fresh):
    fl = fleet_list()
    with ThreadPoolExecutor(max_workers=max(1, min(12, len(fl)))) as ex:
        got = dict(zip([f["id"] for f in fl], ex.map(lambda f: _fetch(f["id"]), fl)))
    tq = train_snapshot()
    training = {(i["fleet"], i["box"]): i for i in tq["queue"]}
    host_job = Ctx.host_jobs.snapshot()["current"] if Ctx.host_jobs else None
    job_box = (host_job or {}).get("box") if (host_job or {}).get("verb") in ("create", "hire") else None
    fleets, rosters = [], {}
    for f in fl:
        fid, d = f["id"], f["dir"]
        snap, err = got.get(fid, (None, "not read"))
        stale = False
        if snap is None:
            prev = _last_good.get(fid)
            stale = True
            snap = prev[0] if prev else {"units": []}
        else:
            _last_good[fid] = (snap, time.time())
        units = [dict(u) for u in snap.get("units") or []]
        for u in units:
            u.setdefault("fleet", fid)
            if u.get("hired") == "no" and ((fid, u.get("box")) in training or u.get("box") == job_box):
                u["behaviour"] = "training"
                it = training.get((fid, u.get("box")))
                u["plate"] = ("TRAINING · %s" % it["phase"]) if it else "TRAINING"
                u["hp"] = None
        repos = fleet_repos(d)
        repo_error = ""
        if not f["chair"]:
            if not repos:
                repo_error = "needs one repository"
            elif len(repos) > 1:
                repo_error = "needs one repository (it names %d)" % len(repos)
        # The members the fleet's own collector served, which is the roster it
        # actually reads (CREW_FLOOR_ROSTER included), not a re-read of the
        # fleet dir's file: a home fleet with a roster override seated nobody.
        role_cols = [(u.get("box"), ",".join(u.get("roles") or ([u["role"]] if u.get("role") else [])))
                     for u in units if u.get("box")] if units else _roster_roles(d)
        if not f["chair"] and not stale:
            rosters[fid] = role_cols
        fleets.append({"id": fid, "chair": f["chair"], "repos": repos, "repo_error": repo_error,
                       "schedule": _schedule(d), "url": "/f/%s/" % fid, "home": _is_home(fid),
                       "stale": stale, "error": err if stale else "",
                       "generated": snap.get("generated", ""), "members": len(role_cols),
                       "units": units})
    # The layout, its seats brought up to date with the rosters just read.
    world, etag, note = None, "", ""
    try:
        reserved = {}
        for i in tq["queue"]:
            reserved.setdefault(i["fleet"], set()).add(i["box"])

        def seat_fn(doc):
            return doc if _assign_seats(doc, rosters, reserved) else None
        if rosters:
            mutate(seat_fn, "floor", "seats at first sight")
        world, etag, note = load_world()
    except (WorldError, OSError) as e:
        note = str(e)
    seats = (world or {}).get("seats") or {}
    placed = {_key(b): b for b in (world or {}).get("buildings") or []}
    for f in fleets:
        m = seats.get(f["id"]) or {}
        f["seats_used"] = 0
        f["overflow"] = []
        for u in f["units"]:
            u["seat"] = m.get(u["box"]) if not f["chair"] else None
            if not f["chair"]:
                if u["seat"] is None:
                    f["overflow"].append(u["box"])
                else:
                    f["seats_used"] += 1
        key = f["chair"] or "crew:%s" % f["id"]
        b = placed.get(key)
        f["placed"] = b is not None
        f["building"] = b
    known = {f["id"] for f in fleets}
    orphans = [b for b in (world or {}).get("buildings") or []
               if b["type"] == "crew" and b["fleet"] not in known]
    chairs = {}
    for c in CHAIRS:
        f = next((x for x in fleets if x["id"] == c), None)
        u = (f["units"][0] if f and f["units"] else None)
        chairs[c] = {"fleet": c if f else "", "present": bool(f), "member": u["box"] if u else "",
                     "staffed": bool(u and u.get("hired") != "no" and u.get("role") == c),
                     "behaviour": (u or {}).get("behaviour", ""), "placed": c in placed}
    wait = bool(fresh)
    host = SECTIONS["host"].get(wait)
    policy = SECTIONS["policy"].get(wait)
    pressure = SECTIONS["pressure"].get(wait)
    spend = SECTIONS["spend"].get(wait)
    needs = SECTIONS["needs"].get(wait)
    return {
        "live": True, "generated": _now_iso(), "version": FLOOR_VERSION,
        "host": {"name": socket.gethostname(), "room": (host or {}).get("host") if isinstance(host, dict) else None},
        "fleets": fleets,
        "chairs": chairs,
        "orphans": orphans,
        "job": {"current": host_job},
        "interval": int(getattr(Ctx.fleet, "interval", 0) or os.environ.get("CREW_FLOOR_INTERVAL", "60")),
        "ping_interval": PING_INTERVAL_S,
        "world": {"version": (world or {}).get("version", VERSION), "seed": (world or {}).get("seed"),
                  "biome": (world or {}).get("biome") if (world or {}).get("biome") in BIOMES else "dust",
                  "etag": etag, "note": note},
        "biome": (world or {}).get("biome") if (world or {}).get("biome") in BIOMES else "dust",
        "seed": (world or {}).get("seed"),
        "seats": seats,
        "capacity": host,
        "pressure": pressure,
        "spend": spend,
        "policy": policy,
        "sched": (policy or {}).get("sched") if isinstance(policy, dict) else None,
        "needs": needs,
        "train": tq,
        "activity": activity(limit=50, fleets=fleets)["items"],
        "sections": {k: {"at": _now_iso(s.at) if s.at else "", "error": s.error} for k, s in SECTIONS.items()},
    }


# --------------------------------------------------------------------------
# GET /api/world/activity (doc 09 §4.4): one merged feed, plain text
# --------------------------------------------------------------------------

def _tail(path, nbytes=65536):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - nbytes))
            data = f.read().decode("utf-8", "replace")
    except OSError:
        return []
    lines = data.splitlines()
    return lines[1:] if size > nbytes else lines


def _kv(text, key):
    m = re.search(r"(?:^|\s)%s=(\S+)" % re.escape(key), text)
    return m.group(1) if m else ""


def activity(since="", limit=200, fleets=None):
    items = []
    from floor.jobs import host_state_dir
    sources = [(os.path.join(host_state_dir(), ".host-jobs-journal.log"), "", "job"),
               (_journal_path(), "", "world")]
    for f in fleet_list():
        for name, src in ((".jobs-journal.log", "job"), (".roster-journal.log", "roster"),
                          (".registry-journal.log", "registry"), (".credentials-journal.log", "credentials"),
                          (".config-journal.log", "config")):
            sources.append((os.path.join(f["dir"], name), f["id"], src))
    for path, fid, src in sources:
        for line in _tail(path):
            m = RE_TS.match(line)
            if not m:
                continue
            at, rest = m.group(1), m.group(2)
            fleet = fid or _kv(rest, "fleet")
            if fleet == "host":
                fleet = ""
            level = "bad" if re.search(r"\b(rc=[1-9]\d*|ok=no)\b", rest) else "info"
            items.append({"at": at, "fleet": fleet, "box": _kv(rest, "box"), "source": src,
                          "text": rest[:300], "level": level})
    try:
        state_dir = os.path.dirname(((SECTIONS["policy"].value or {}).get("sched_dir") or ""))
        if state_dir:
            for line in _tail(os.path.join(state_dir, "sentinel", "log.jsonl")):
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                if isinstance(ev, dict) and ev.get("at"):
                    items.append({"at": str(ev["at"]), "fleet": str(ev.get("fleet", "") or ""), "box": "",
                                  "source": "sentinel",
                                  "text": ("finding %s %s%s" % (ev.get("id", "?"), ev.get("event", "?"),
                                                                (" by %s" % ev["by"]) if ev.get("by") else ""))[:300],
                                  "level": "warn" if ev.get("event") == "opened" else "info"})
    except Exception:                                       # noqa: BLE001
        pass
    now = time.time()
    for f in fleets or []:
        for u in f.get("units") or []:
            cur = u.get("cur")
            if isinstance(cur, dict) and cur.get("start"):
                items.append({"at": _now_iso(cur["start"]), "fleet": f["id"], "box": u.get("box", ""),
                              "source": "session",
                              "text": "%s started %s %s" % (u.get("box"), cur.get("kind", ""), cur.get("key", "")),
                              "level": "info"})
            for s in (u.get("sessions") or [])[:3]:
                if not isinstance(s.get("ago"), (int, float)):
                    continue
                rc = s.get("rc")
                items.append({"at": _now_iso(now - s["ago"] * 60), "fleet": f["id"], "box": u.get("box", ""),
                              "source": "session",
                              "text": "%s finished %s %s (%s)" % (u.get("box"), s.get("kind", ""), s.get("key", ""),
                                                                  s.get("out") or ("rc %s" % rc)),
                              "level": "bad" if (isinstance(rc, int) and rc != 0) else "info"})
    if since:
        items = [i for i in items if i["at"] > since]
    items.sort(key=lambda i: i["at"], reverse=True)
    items = items[:max(1, min(200, int(limit)))]
    return {"items": items, "cursor": items[0]["at"] if items else since}


# --------------------------------------------------------------------------
# The training queue (doc 09 §3.6): one host-wide FIFO, run by the front.
# The enqueue is the operator's confirmation (Q15); the runner holds no lock
# while it waits: a busy slot is a wait, not a refusal.
# --------------------------------------------------------------------------

_train_lock = threading.RLock()
PHASES = ("queued", "roster saved", "planned", "creating", "setting up and hiring", "trained")


def _train_path():
    return os.path.join(world_dir(), "train-queue.json")


def _train_load():
    try:
        with open(_train_path(), encoding="utf-8") as f:
            q = json.load(f)
        if isinstance(q, dict) and isinstance(q.get("queue"), list):
            q.setdefault("stopped", None)
            q.setdefault("done", [])
            return q
    except (OSError, ValueError):
        pass
    return {"queue": [], "stopped": None, "done": []}


def _train_save(q):
    _write_atomic(_train_path(), _encode(q))


def _public_item(i, place):
    return {"id": i["id"], "fleet": i["fleet"], "role": i["role"], "agent": i["agent"], "model": i.get("model", ""),
            "size": i.get("size", ""), "box": i["box"], "seat": i.get("seat"), "actor": i.get("actor", ""),
            "at": i.get("at", ""), "phase": i["phase"], "place": place, "job": i.get("job", ""),
            "last": i.get("last", ""), "elapsed": int(time.time() - i["started"]) if i.get("started") else 0,
            "pool": bool(i.get("pool")), "error": i.get("error", "")}


def train_snapshot():
    with _train_lock:
        q = _train_load()
    return {"queue": [_public_item(i, n) for n, i in enumerate(q["queue"])],
            "stopped": q["stopped"], "done": q["done"][-10:][::-1]}


def needs_items():
    """Needs you's `world` source: a stopped training queue (§4.5)."""
    with _train_lock:
        q = _train_load()
    st = q.get("stopped")
    if not st:
        return []
    return [{"source": "world", "kind": "training", "ref": st.get("id", ""),
             "title": "training stopped: %s" % st.get("reason", ""), "url": "", "at": st.get("at", ""),
             "fleet": st.get("fleet", ""), "box": st.get("box", ""), "actions": ["retry", "remove"]}]


def _known_box(box):
    for f in fleet_list():
        if box in roster_names(f["dir"]):
            return f["id"]
    return None


def train_enqueue(body, actor):
    if not isinstance(body, dict):
        return 400, {"ok": False, "error": "the body is an object"}
    fid = str(body.get("fleet", "") or "")
    role = str(body.get("role", "") or "")
    agent = str(body.get("agent", "") or "")
    model = str(body.get("model", "") or "")
    size = str(body.get("size", "") or "")
    box = str(body.get("box", "") or "")
    pool = str(body.get("pool", "") or "")
    fleets = {f["id"]: f for f in fleet_list()}
    chair = fid in CHAIRS
    if not valid_id(fid) or (fid not in fleets and not chair):
        return 400, {"ok": False, "error": "no fleet %r on this host" % fid}
    if chair:
        if role != fid:
            return 400, {"ok": False, "error": "the %s's building trains its %s, not a %s" % (fid, fid, role or "nobody")}
    elif role not in CREW_ROLES:
        return 400, {"ok": False, "error": "a room trains a triage, a builder or a reviewer, not %r" % role}
    if agent not in profile_names("agents"):
        return 400, {"ok": False, "error": "unknown agent %r (profiles: %s)" % (agent, ", ".join(profile_names("agents")))}
    if model:
        offered = profile_models(agent)["models"]
        if model not in offered:
            return 400, {"ok": False, "error": "agent %s offers %s, not %r" % (
                agent, ", ".join(offered) if offered else "no model choice", model)}
    if size and not (RE_SIZE.match(size) and (not chair or size in ("s", "m", "l", "xl"))):
        return 400, {"ok": False, "error": "size %r is not a size (s, m, l, xl%s)" % (
            size, "" if chair else ", or <cpu>/<memory>/<disk>")}
    if pool and not RE_ENTRIES.match(pool):
        return 400, {"ok": False, "error": "pool names entries: gh:<name>, agent:<name>, comma-separated"}
    try:
        world, _etag_, _n = load_world()
    except WorldError as e:
        return e.status, {"ok": False, "error": str(e)}
    b = next((x for x in world.get("buildings") or [] if _key(x) == (fid if chair else "crew:%s" % fid)), None)
    if b is None:
        return 400, {"ok": False, "error": "place %s's building first: a member trains in its building" % fid}
    if "build" in b:
        return 400, {"ok": False, "error": "%s's building is under construction" % fid}
    with _train_lock:
        q = _train_load()
        mine = [i for i in q["queue"] if i["fleet"] == fid]
        members = _roster_roles(fleets[fid]["dir"]) if fid in fleets else []
        if chair:
            if members or mine:
                return 400, {"ok": False, "error": "the %s already has its member — one per building" % fid}
        else:
            if len(members) + len(mine) >= SEATS:
                return 400, {"ok": False, "error": "all %d seats of %s are taken" % (SEATS, fid)}
            if role == "triage" and (any(r == "triage" for _b, r in members) or any(i["role"] == "triage" for i in mine)):
                return 400, {"ok": False, "error": "a room holds one triage, at its desk — %s has one" % fid}
        if not box:
            box = fid if chair else _free_name("%s-%s" % (fid, role), q)
        if not RE_BOX.match(box):
            return 400, {"ok": False, "error": "box name %r is refused: lowercase letters, digits and hyphens, a letter first" % box}
        if _known_box(box) or any(i["box"] == box for i in q["queue"]) or _box_exists(box):
            return 400, {"ok": False, "error": "%s is taken: a box name is unique on the host" % box}
        seat = None
        if not chair:
            def reserve(doc):
                nonlocal seat
                taken = (doc.get("seats") or {}).get(fid, {})
                seat = free_seat(doc, fid, box, triage=(role == "triage"))
                if seat is None:
                    return None
                doc["seats"].setdefault(fid, dict(taken))[box] = seat
                return doc
            st, res = mutate(reserve, actor, "seat %s/%s reserved for training" % (fid, box))
            if st != 200 or seat is None:
                return 400 if st == 200 else st, {"ok": False, "error": res.get("error") or "no free seat in %s" % fid}
        item = {"id": "t-" + uuid.uuid4().hex[:8], "fleet": fid, "role": role, "agent": agent, "model": model,
                "size": size, "box": box, "seat": seat, "pool": pool, "actor": actor, "at": _now_iso(),
                "phase": "queued", "job": "", "last": "", "started": None, "step": ""}
        q["queue"].append(item)
        _train_save(q)
        place = len(q["queue"]) - 1
    journal(actor, "training queued: %s %s (%s, %s) in %s" % (item["id"], box, role, agent, fid), "", "")
    TRAINER.kick()
    return 202, {"ok": True, "item": _public_item(item, place)}


def _box_exists(box):
    from floor.roster import box_states
    return box in box_states()


def _free_name(base, q):
    name, n = base, 2
    while _known_box(name) or any(i["box"] == name for i in q["queue"]) or _box_exists(name):
        name = "%s-%d" % (base, n)
        n += 1
    return name


def train_cancel(item_id, actor):
    """DELETE /api/world/train/<id>: the refund — a queued item, or the item
    a stopped queue stopped on (Remove). A started create runs to its end."""
    with _train_lock:
        q = _train_load()
        it = next((i for i in q["queue"] if i["id"] == item_id), None)
        if not it:
            return 404, {"ok": False, "error": "no training %r in the queue" % item_id}
        stopped_here = (q.get("stopped") or {}).get("id") == item_id
        if it["phase"] != "queued" and not stopped_here:
            return 409, {"ok": False, "error": "%s is being created; discharge it when it is done" % it["box"]}
        results = []
        if it["phase"] != "queued":
            # The roster line went in and no box came of it: take it back out.
            results.append(_unroster(it, actor))
        q["queue"].remove(it)
        if stopped_here:
            q["stopped"] = None
        _train_save(q)
    if it.get("seat") is not None:
        mutate(lambda doc: _drop_seat(doc, it["fleet"], it["box"]), actor,
               "seat %s/%s refunded" % (it["fleet"], it["box"]))
    journal(actor, "training removed: %s %s in %s (refund)" % (it["id"], it["box"], it["fleet"]), "", "")
    TRAINER.kick()
    return 200, {"ok": True, "refunded": it["box"], "results": results}


def _drop_seat(doc, fid, box):
    m = (doc.get("seats") or {}).get(fid)
    if not m or box not in m:
        return None
    del m[box]
    if not m:
        del doc["seats"][fid]
    return doc


def _unroster(it, actor):
    fid, box = it["fleet"], it["box"]
    if _box_exists(box):
        return {"step": "roster", "ok": False,
                "error": "%s exists — discharge it (crew box rm) rather than removing its line" % box}
    st, ro = fleet_roster(fid)
    if st != 200:
        return {"step": "roster", "ok": False, "error": "the roster could not be read (%s)" % st}
    members = [m for m in ro.get("members") or [] if m.get("box") != box]
    if len(members) == len(ro.get("members") or []):
        return {"step": "roster", "ok": True, "skipped": "not on the roster"}
    if not members:
        return {"step": "roster", "ok": False, "error": "%s is the fleet's last line; a roster names one member at least" % box}
    st, res = fleet_command(fid, {"action": "roster-set", "members": members, "etag": ro.get("etag")}, actor)
    return {"step": "roster", "ok": st == 200, "error": "" if st == 200 else (res or {}).get("error", "")}


def train_retry(item_id, actor):
    with _train_lock:
        q = _train_load()
        st = q.get("stopped")
        if not st or st.get("id") != item_id:
            return 409, {"ok": False, "error": "the queue is not stopped on %r" % item_id}
        it = next((i for i in q["queue"] if i["id"] == item_id), None)
        if it:
            it["phase"] = "roster saved" if it["box"] in roster_names(_dir_of(it["fleet"]) or "/nonexistent") else "queued"
            it["job"], it["step"], it["error"], it["last"] = "", "", "", ""
        q["stopped"] = None
        _train_save(q)
    journal(actor, "training retried: %s" % item_id, "", "")
    TRAINER.kick()
    return 200, {"ok": True}


def _dir_of(fid):
    for f in fleet_list():
        if f["id"] == fid:
            return f["dir"]
    if fid in CHAIRS:
        return os.path.join(fleets_dir(), fid)
    return None


class Trainer:
    """The front's one runner of the training queue."""

    def __init__(self):
        self.ev = threading.Event()
        self.thread = None

    def kick(self):
        self.ev.set()

    def start(self):
        if self.thread is None:
            self.thread = threading.Thread(target=self._loop, daemon=True)
            self.thread.start()

    def _loop(self):
        while True:
            self.ev.wait(1.0)
            self.ev.clear()
            try:
                self.step()
            except Exception as e:                          # noqa: BLE001
                log("world: training queue: %s" % e)

    def step(self):
        """Advance the head item by one phase, if it can move."""
        if Ctx.children is None:
            return
        with _train_lock:
            q = _train_load()
            if q.get("stopped") or not q["queue"]:
                return
            it = dict(q["queue"][0])
        new = self._advance(it)
        if new is None:
            return
        with _train_lock:
            q = _train_load()
            if not q["queue"] or q["queue"][0]["id"] != it["id"]:
                return
            if new.get("phase") == "trained":
                q["queue"].pop(0)
                q["done"] = (q["done"] + [{"id": new["id"], "fleet": new["fleet"], "box": new["box"],
                                           "role": new["role"], "at": _now_iso()}])[-20:]
                journal(new.get("actor"), "trained: %s %s in %s" % (new["id"], new["box"], new["fleet"]), "", "")
            elif new.get("phase") == "failed":
                q["queue"][0] = new
                q["stopped"] = {"id": new["id"], "fleet": new["fleet"], "box": new["box"],
                                "reason": new.get("error", ""), "at": _now_iso()}
                journal(new.get("actor"), "training stopped at %s %s: %s" % (new["id"], new["box"], new.get("error", "")),
                        "", "")
            else:
                q["queue"][0] = new
            _train_save(q)
        self.kick()

    def _fail(self, it, why):
        it = dict(it, error=why[:400], last=why[:200])
        it["phase_was"] = it["phase"]
        it["phase"] = "failed"
        return it

    def _advance(self, it):
        fid, box, actor = it["fleet"], it["box"], it.get("actor", "")
        chair = fid in CHAIRS
        ph, step = it["phase"], it.get("step", "")
        if ph == "failed":
            return None
        if ph == "queued":
            if not it.get("started"):
                it["started"] = time.time()
            if chair:
                if step == "chair-init" and it.get("job"):
                    j = Ctx.host_jobs.get(it["job"])
                    if not j or j["state"] == "running":
                        return dict(it, last=(j or {}).get("step", it.get("last", "")))
                    if j["rc"] != 0:
                        return self._fail(it, "crew %s init failed (exit %s): %s" % (fid, j["rc"], j["step"]))
                    return dict(it, phase="roster saved", job="", step="", last="roster saved")
                body = {"verb": "chair-init", "chair": fid, "agent": it["agent"], "size": it.get("size") or "s",
                        "name": box}
                st, res = Ctx.host_jobs.start(body, actor=actor)
                if st == 202:
                    return dict(it, step="chair-init", job=res["job"]["id"], last="crew %s init" % fid)
                if res.get("busy"):
                    return dict(it, last="waiting for the job slot: %s" % res.get("error", ""))
                return self._fail(it, res.get("error", "chair-init refused (%s)" % st))
            st, ro = fleet_roster(fid)
            if st != 200 or not isinstance(ro, dict):
                return dict(it, last="waiting for %s's floor (%s)" % (fid, st))
            members = list(ro.get("members") or [])
            if not any(m.get("box") == box for m in members):
                line = {"box": box, "agent": it["agent"], "room": it["role"], "from": "", "creds": "",
                        "model": it.get("model", ""), "size": it.get("size", "")}
                st, res = fleet_command(fid, {"action": "roster-set", "members": members + [line],
                                              "etag": ro.get("etag")}, actor)
                if st == 409 and "changed" in str((res or {}).get("error", "")).lower():
                    return dict(it, last="the roster moved under the save; reading it again")
                if st != 200:
                    return self._fail(it, "roster: %s" % (res or {}).get("error", "status %s" % st))
            return dict(it, phase="roster saved", job="", step="", last="roster saved")
        if ph in ("roster saved", "planned"):
            plan = ph == "roster saved"
            if it.get("job"):
                st, j = fleet_job_get(fid, it["job"])
                if st != 200 or not isinstance(j, dict):
                    return dict(it, last="waiting for %s's floor" % fid)
                if j["state"] == "running":
                    return dict(it, last=j.get("step", ""))
                if j["rc"] != 0:
                    return self._fail(it, "the %s of crew up %s failed (exit %s): %s"
                                      % ("plan" if plan else "run", box, j["rc"], j.get("step", "")))
                if plan:
                    return dict(it, phase="planned", plan=it["job"], job="", last="planned")
                return None
            body = {"verb": "create", "box": box, "plan": True} if plan else \
                   {"verb": "create", "box": box, "confirm": it.get("plan", "")}
            st, res = fleet_job_start(fid, body, actor)
            if st == 202:
                if plan:
                    return dict(it, job=res["job"]["id"], last="planning crew up %s" % box)
                return dict(it, phase="creating", job=res["job"]["id"], last="creating %s" % box)
            if (res or {}).get("busy"):
                return dict(it, last="waiting for the job slot: %s" % (res or {}).get("error", ""))
            return self._fail(it, "%s: %s" % ("plan" if plan else "the plan is stale",
                                              (res or {}).get("error", "status %s" % st)))
        if ph in ("creating", "setting up and hiring"):
            st, j = fleet_job_get(fid, it["job"])
            if st != 200 or not isinstance(j, dict):
                return dict(it, last="waiting for %s's floor" % fid)
            last = j.get("step", "")
            if j["state"] == "running":
                hiring = ph == "setting up and hiring" or re.search(r"\b(hir(e|ing)|setting up|staged|armed)\b", last, re.I)
                return dict(it, phase="setting up and hiring" if hiring else "creating", last=last)
            if j["rc"] != 0:
                return self._fail(it, "crew up %s failed (exit %s): %s" % (box, j["rc"], last))
            if it.get("pool"):
                st, res = fleet_command(fid, {"action": "pool-assign", "box": box, "entries": it["pool"]}, actor)
                if st != 200:
                    return self._fail(it, "hired, but the pool did not assign %s: %s"
                                      % (it["pool"], (res or {}).get("error", "status %s" % st)))
            return dict(it, phase="trained", last="trained — LOGIN NEEDED until a human logs it in")
        return None


TRAINER = Trainer()


# --------------------------------------------------------------------------
# Composite actions (doc 09 §4.3)
# --------------------------------------------------------------------------

def rooms_create(body, actor):
    """POST /api/world/rooms {repo, id?, at:{x,z,rot}}: a fleet for one
    repository — create_fleet, registry-set work, the building placed."""
    from floor import front
    if not isinstance(body, dict):
        return 400, {"ok": False, "error": "the body is an object"}
    repo = str(body.get("repo", "") or "").strip()
    if not RE_REPO.match(repo):
        return 400, {"ok": False, "error": "repo is owner/name, not %r" % repo}
    fid = str(body.get("id", "") or "") or _id_from_repo(repo)
    if not valid_id(fid) or fid in RESERVED_IDS:
        return 400, {"ok": False, "error": "%r is not a room id: lower case letters, digits and '-', a letter first, "
                                           "at most 30, and not planner, sentinel, mechanic or default" % fid}
    fl = fleet_list()
    if any(f["id"] == fid for f in fl) or os.path.exists(os.path.join(fleets_dir(), fid)):
        return 409, {"ok": False, "error": "fleet %s exists already" % fid}
    for f in fl:
        if repo.lower() in (r.lower() for r in fleet_repos(f["dir"])):
            return 409, {"ok": False, "error": "%s is already fleet %s's repository — one fleet per repository" % (repo, f["id"])}
    at = body.get("at") or {}
    if not isinstance(at, dict):
        return 400, {"ok": False, "error": "at is {x, z, rot}"}
    bld = {"type": "crew", "fleet": fid, "x": at.get("x"), "z": at.get("z"), "rot": at.get("rot", 0),
           "build": 0}
    # The placement is checked BEFORE anything is made: a lot the layout
    # refuses founds no fleet.
    try:
        stored, _e, _n = load_world()
    except WorldError as e:
        return e.status, {"ok": False, "error": str(e)}
    trial = json.loads(json.dumps(stored))
    trial["buildings"] = list(trial.get("buildings") or []) + [bld]
    _c, err = validate(trial, {f["id"] for f in fl} | {fid}, stored)
    if err:
        return 400, {"ok": False, "error": "the lot: %s" % err}
    results = []
    st, res = front.create_fleet(fid)
    results.append({"step": "crew init --fleet %s" % fid, "ok": st == 200, "error": "" if st == 200 else res.get("error", "")})
    if st != 200:
        return st, {"ok": False, "error": res.get("error", ""), "results": results}
    st, res = fleet_command(fid, {"action": "registry-set", "kind": "work", "entries": [repo]}, actor, timeout=120)
    ok = st == 200 and (res or {}).get("ok", True)
    results.append({"step": "registry-set work %s" % repo, "ok": ok, "error": "" if ok else (res or {}).get("error", "")})
    if not ok:
        return 400 if st < 500 else st, {"ok": False, "id": fid, "results": results,
                                         "error": "fleet %s was made, but its repository was refused: %s — set it in the "
                                                  "room's Scope, or demolish the lot" % (fid, (res or {}).get("error", ""))}

    def place(doc):
        doc["buildings"] = list(doc.get("buildings") or []) + [bld]
        return doc
    st, res = mutate(place, actor, "room %s founded for %s" % (fid, repo))
    results.append({"step": "layout", "ok": st == 200, "error": "" if st == 200 else res.get("error", "")})
    if st != 200:
        return st, {"ok": False, "id": fid, "results": results, "error": res.get("error", "")}
    return 200, {"ok": True, "id": fid, "url": "/f/%s/" % fid, "etag": res.get("etag"), "results": results}


def _id_from_repo(repo):
    name = repo.split("/", 1)[1].lower()
    name = re.sub(r"[^a-z0-9-]+", "-", name).strip("-")
    name = re.sub(r"^[^a-z]+", "", name)
    return name[:30].rstrip("-")


def _confirm_ok(body, want):
    return isinstance(body, dict) and str(body.get("confirm", "")) == want


def _inflight_holder(fid, box=None):
    st, snap = fleet_inflight(fid)
    if st != 200 or not isinstance(snap, dict):
        return "the fleet's floor did not say what it is doing (%s)" % st
    f = snap.get("fleet")
    if f:
        return "the fleet is busy with %s" % (f.get("action") if isinstance(f, dict) else f)
    boxes = snap.get("boxes") or {}
    for b, h in boxes.items():
        if box is None or b == box:
            return "%s is busy with %s" % (b, (h or {}).get("action", "an action") if isinstance(h, dict) else h)
    return ""


def discharge(body, actor):
    """POST /api/world/discharge {fleet, box, confirm: <box typed>}."""
    fid = str((body or {}).get("fleet", "") or "")
    box = str((body or {}).get("box", "") or "")
    d = _dir_of(fid)
    if not d or not os.path.isfile(os.path.join(d, "fleet.roster")):
        return 404, {"ok": False, "error": "no fleet %r on this host" % fid}
    if box not in roster_names(d):
        return 400, {"ok": False, "error": "%r is not on fleet %s's roster" % (box, fid)}
    if not _confirm_ok(body, box):
        return 400, {"ok": False, "error": "type the box's name to confirm: %s and its data are deleted" % box}
    busy = _inflight_holder(fid, box)
    if busy:
        return 409, {"ok": False, "busy": True, "error": busy}
    with _train_lock:
        if any(i["box"] == box for i in _train_load()["queue"]):
            return 409, {"ok": False, "error": "%s is in the training queue — remove it there" % box}
    st, job = Ctx.host_jobs.run_now("box-rm", [["--fleet", fid, "box", "rm", box, "--yes"]], actor, box=box, fleet=fid)
    results = [{"step": "crew box rm %s" % box, "ok": st == 200 and job.get("rc") == 0, "job": (job or {}).get("id", ""),
                "output": (job or {}).get("output", [])[-30:] if st == 200 else [], "error": "" if st == 200 else job.get("error", "")}]
    if st != 200:
        return st, dict(job, results=results)
    if job["rc"] != 0:
        return 500, {"ok": False, "results": results, "error": "crew box rm %s failed (exit %s): %s" % (box, job["rc"], job["step"])}
    mutate(lambda doc: _drop_seat(doc, fid, box), actor, "seat %s/%s freed (discharged)" % (fid, box))
    results.append({"step": "seat freed", "ok": True})
    return 200, {"ok": True, "results": results}


def demolish(body, actor):
    """POST /api/world/demolish {fleet, confirm: <fleet typed>}."""
    fid = str((body or {}).get("fleet", "") or "")
    chair = fid in CHAIRS
    d = _dir_of(fid)
    exists = bool(d and os.path.isfile(os.path.join(d, "fleet.roster")))
    try:
        world, _e, _n = load_world()
    except WorldError as e:
        return e.status, {"ok": False, "error": str(e)}
    key = fid if chair else "crew:%s" % fid
    placed = any(_key(b) == key for b in world.get("buildings") or [])
    if not exists and not placed:
        return 404, {"ok": False, "error": "no fleet or building %r" % fid}
    if not _confirm_ok(body, fid):
        return 400, {"ok": False, "error": "type %s to confirm: its members' boxes and their data, and the fleet, are deleted" % fid}
    if chair:
        later = CHAIRS[CHAIRS.index(fid) + 1:]
        standing = [c for c in later if any(_key(b) == c for b in world.get("buildings") or [])
                    or os.path.isfile(os.path.join(fleets_dir(), c, "fleet.roster"))]
        if standing:
            return 409, {"ok": False, "error": "demolish the %s first: host buildings come down in reverse build order"
                                               % {"mechanic": "Mechanic shop", "sentinel": "Sentinel watch"}[standing[-1]]}
    results = []
    if exists:
        busy = _inflight_holder(fid)
        if busy:
            return 409, {"ok": False, "busy": True, "error": busy}
        with _train_lock:
            if any(i["fleet"] == fid for i in _train_load()["queue"]):
                return 409, {"ok": False, "error": "%s has training queued — remove it first" % fid}
        steps = [["--fleet", fid, "box", "rm", b, "--yes"] for b in roster_names(d)]
        steps.append(["fleet", "rm", fid, "--yes"] + (["--chair"] if chair else []))
        st, job = Ctx.host_jobs.run_now("demolish", steps, actor, fleet=fid)
        if st != 200:
            return st, dict(job, results=results)
        results.append({"step": "crew box rm × %d, crew fleet rm %s" % (len(steps) - 1, fid), "ok": job["rc"] == 0,
                        "job": job["id"], "output": job["output"][-40:]})
        if job["rc"] != 0:
            return 500, {"ok": False, "results": results,
                         "error": "demolish stopped (exit %s): %s" % (job["rc"], job["step"])}
        if Ctx.children is not None:
            Ctx.children.forget(fid)

    def raze(doc):
        doc["buildings"] = [b for b in doc.get("buildings") or [] if _key(b) != key]
        (doc.get("seats") or {}).pop(fid, None)
        return doc
    st, res = mutate(raze, actor, "demolished %s" % key)
    results.append({"step": "layout", "ok": st == 200, "error": "" if st == 200 else res.get("error", "")})
    if st != 200:
        return st, {"ok": False, "results": results, "error": res.get("error", "")}
    return 200, {"ok": True, "results": results, "etag": res.get("etag")}


COMMANDS = ("start-all", "stop-all", "wake-silent")


def command(body, actor):
    """POST /api/world/command {action, include_chairs: true, force?}."""
    action = str((body or {}).get("action", "") or "")
    if action not in COMMANDS:
        return 400, {"ok": False, "error": "action is one of %s, not %r" % (", ".join(COMMANDS), action)}
    include = (body or {}).get("include_chairs", True) is not False
    from floor.jobs import host_fleets
    ids = [fid for fid, _d in host_fleets(include)]
    known = {f["id"] for f in fleet_list()}
    results, ok = [], True
    for fid in ids:
        if fid not in known:
            continue
        b = {"action": action}
        if action == "stop-all" and body.get("force"):
            b["force"] = True
        try:
            st, res = fleet_command(fid, b, actor)
        except Exception as e:                              # noqa: BLE001
            st, res = 500, {"ok": False, "error": str(e)}
        good = st == 200 and (res or {}).get("ok", True) is not False
        ok = ok and good
        results.append({"fleet": fid, "chair": fid in CHAIRS, "status": st, "ok": good, "result": res})
    if not results:
        return 400, {"ok": False, "error": "no fleet on this host yet", "results": []}
    return 200 if ok else 207, {"ok": ok, "action": action, "results": results}


# --------------------------------------------------------------------------
# The page and its assets (doc 09 §7.3, §7.4, §8)
# --------------------------------------------------------------------------

# The page's tree: fleet-floor/ itself since the world became the floor (doc 09
# §7.4, M10). It also holds the collector, the tests and the sources, so what
# is served from it is an allowlist, never a directory: index.html, the
# manifest's assets, vendor/three/ and phone/index.html (resolve_static).
WORLD_ROOT = os.environ.get("CREW_FLOOR_WORLD_DIR") or os.path.join(CREW_ROOT, "fleet-floor")
CSP = ("default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; "
       "img-src 'self' blob: data:; connect-src 'self'; worker-src blob:")
CTYPES = {".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
          ".json": "application/json", ".webp": "image/webp", ".glb": "model/gltf-binary",
          ".png": "image/png", ".jpg": "image/jpeg", ".ktx2": "image/ktx2", ".bin": "application/octet-stream",
          ".css": "text/css; charset=utf-8", ".txt": "text/plain; charset=utf-8", ".wasm": "application/wasm"}
RE_ASSET = re.compile(r"^(assets/[A-Za-z0-9._-]+|vendor/three/[A-Za-z0-9._-]+)$")
PAGES = ("", "index.html", "phone/index.html")


def _manifest():
    """The allowlist: assets/manifest.json's names when the build wrote it."""
    try:
        with open(os.path.join(WORLD_ROOT, "assets", "manifest.json"), encoding="utf-8") as f:
            m = json.load(f)
    except (OSError, ValueError):
        return None
    names = set()
    items = m.get("assets") if isinstance(m, dict) and "assets" in m else m
    if isinstance(items, dict):
        names.update(str(k) for k in items)
    elif isinstance(items, list):
        for e in items:
            if isinstance(e, dict) and e.get("name"):
                names.add(str(e["name"]))
            elif isinstance(e, str):
                names.add(e)
    return {n.split("/", 1)[1] if n.startswith("assets/") else n for n in names}


def resolve_static(rel):
    """(absolute path, content type) for a page path, or None. Only
    index.html (the world), phone/index.html (the phone app), assets/ (the
    manifest's names when it lists them) and vendor/three/: no listing, no
    dotfile, no subdirectory, nothing outside WORLD_ROOT."""
    if rel in ("", "index.html"):
        return os.path.join(WORLD_ROOT, "index.html"), CTYPES[".html"]
    if rel == "phone/index.html":
        return os.path.join(WORLD_ROOT, "phone", "index.html"), CTYPES[".html"]
    if not RE_ASSET.match(rel) or "/." in "/" + rel or ".." in rel.split("/"):
        return None
    ext = os.path.splitext(rel)[1].lower()
    if ext not in CTYPES:
        return None
    if rel.startswith("assets/") and rel != "assets/manifest.json":
        allowed = _manifest()
        if allowed is not None and rel[len("assets/"):] not in allowed:
            return None
    root = os.path.realpath(WORLD_ROOT)
    path = os.path.realpath(os.path.join(root, rel))
    if not path.startswith(root + os.sep) or not os.path.isfile(path):
        return None
    return path, CTYPES[ext]


def serve_static(handler, rel, head=False):
    hit = resolve_static(rel)
    if hit is None:
        return handler.send_bytes(404, "text/plain; charset=utf-8", b"not found\n")
    path, ctype = hit
    try:
        with open(path, "rb") as f:
            payload = f.read()
    except OSError:
        if rel in PAGES:
            return handler.send_bytes(503, "text/plain; charset=utf-8",
                                      ("the %s page is not built yet: fleet-floor/build.sh\n"
                                       % ("phone" if rel.startswith("phone/") else "world")).encode())
        return handler.send_bytes(404, "text/plain; charset=utf-8", b"not found\n")
    page = rel in PAGES
    handler.send_response(200)
    handler.send_header("Content-Type", ctype)
    handler.send_header("Content-Length", str(len(payload)))
    # The page is read fresh (it names the assets by their sha); an asset is
    # named by its content, so it never changes under its URL.
    handler.send_header("Cache-Control", "no-store" if page or rel == "assets/manifest.json"
                        else "private, max-age=31536000, immutable")
    handler.send_header("X-Content-Type-Options", "nosniff")
    handler.send_header("X-Frame-Options", "DENY")
    handler.send_header("Referrer-Policy", "no-referrer")
    if page:
        handler.send_header("Content-Security-Policy", CSP)
    handler.end_headers()
    if not head:
        handler.wfile.write(payload)


# --------------------------------------------------------------------------
# The door (server.py calls this from do_GET/do_POST/do_PUT/do_DELETE)
# --------------------------------------------------------------------------

def csrf_refusal(handler):
    """The new mutating routes' guard (doc 09 §8.2): JSON only, the floor's
    own header (which forces a CORS preflight the floor never grants), and no
    cross-site fetch. "" when the request passes."""
    ctype = (handler.headers.get("Content-Type") or "").split(";", 1)[0].strip().lower()
    if ctype != "application/json":
        return "Content-Type must be application/json"
    if handler.headers.get("X-Crew-Floor") != "1":
        return "the X-Crew-Floor: 1 header is required"
    if (handler.headers.get("Sec-Fetch-Site") or "").lower() == "cross-site":
        return "a cross-site request is refused"
    return ""


def route(handler, method, path, query):
    """Answer a /api/world… request; False when the path is not the world's."""
    if not (path == "/api/world" or path.startswith("/api/world/")):
        return False
    if Ctx.children is None:
        handler.send_json(404, {"ok": False, "error": "the world is the host's: ask the floor's front, not a fleet's child"})
        return True
    actor = handler.actor()
    mutating = method in ("PUT", "POST", "DELETE")
    if mutating:
        why = csrf_refusal(handler)
        if why:
            handler.send_json(403, {"ok": False, "error": why})
            return True
    fresh = "fresh=1" in query.split("&")
    try:
        if path == "/api/world/state" and method == "GET":
            return handler.send_json(200, state(fresh=fresh)) or True
        if path == "/api/world":
            if method == "GET":
                doc, etag, note = load_world()
                return handler.send_json(200, {"world": doc, "etag": etag, "note": note}) or True
            if method == "PUT":
                body = handler.read_json_body()
                if body is None:
                    return True
                st, res = put_world(body, actor)
                return handler.send_json(st, res) or True
        if path == "/api/world/activity" and method == "GET":
            since = ""
            for kv in query.split("&"):
                if kv.startswith("since="):
                    from urllib.parse import unquote
                    since = unquote(kv[6:])
            return handler.send_json(200, activity(since=since, fleets=state()["fleets"])) or True
        if path == "/api/world/train":
            if method == "GET":
                return handler.send_json(200, train_snapshot()) or True
            if method == "POST":
                body = handler.read_json_body()
                if body is None:
                    return True
                st, res = train_enqueue(body, actor)
                return handler.send_json(st, res) or True
        m = re.match(r"^/api/world/train/(t-[0-9a-f]{1,32})(/retry|/cancel)?$", path)
        if m:
            if method == "DELETE" and not m.group(2) or method == "POST" and m.group(2) == "/cancel":
                if method == "POST" and handler.read_json_body() is None:
                    return True
                st, res = train_cancel(m.group(1), actor)
                return handler.send_json(st, res) or True
            if method == "POST" and m.group(2) == "/retry":
                if handler.read_json_body() is None:
                    return True
                st, res = train_retry(m.group(1), actor)
                return handler.send_json(st, res) or True
        posts = {"/api/world/rooms": rooms_create, "/api/world/discharge": discharge,
                 "/api/world/demolish": demolish, "/api/world/command": command}
        if path in posts and method == "POST":
            body = handler.read_json_body()
            if body is None:
                return True
            st, res = posts[path](body, actor)
            if st == 200:
                with _state_lock:
                    _state_cache["at"] = 0.0
            return handler.send_json(st, res) or True
    except WorldError as e:
        return handler.send_json(e.status, {"ok": False, "error": str(e)}) or True
    except Exception as e:                                  # noqa: BLE001
        # A fault here answers as one, never as a dropped connection.
        log("world: %s %s failed: %r" % (method, path, e))
        return handler.send_json(500, {"ok": False, "error": "the world could not answer: %s" % e}) or True
    known = path in ("/api/world", "/api/world/state", "/api/world/activity", "/api/world/train",
                     "/api/world/rooms", "/api/world/discharge", "/api/world/demolish", "/api/world/command") \
        or re.match(r"^/api/world/train/t-[0-9a-f]{1,32}(/retry|/cancel)?$", path)
    if known:
        handler.send_bytes(405, "text/plain; charset=utf-8", b"method not allowed\n")
    else:
        handler.send_bytes(404, "text/plain; charset=utf-8", b"not found\n")
    return True
