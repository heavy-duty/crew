"""The sentinel (#941): flags, never acts.

A pass of deterministic detectors over facts the host already holds — every
fleet's store, the scheduler's state, the tick's own records — run by the host
tick after its host pass. It buys no model session and changes nothing on a
box. What it finds is a FINDING: an id (`kind:subject`), a severity (warn or
critical), when it opened, when it was last seen, its evidence, and whether it
needs a human. Findings persist in `<state>/sentinel/findings.json`; a finding
that stops firing is CLEARED and moves to the log. The caller is told what
opened and what cleared — and alerts on those transitions only, never per tick.

Run as a script by cli/crew (`sentinel_pass`, `crew sentinel`):

    sentinel.py run  --state <dir> --store <fleet>=<fleet-dir> … [--policy K=V …]
    sentinel.py list --state <dir> [--json]

Detectors, each from an incident the operator had to dig out by hand:

    limited             a login LIMITED, with its lane and reset
    budget-spent        a lane whose last run skipped for budget
    dying-at-launch     >= 5 sessions in 24 h ended in < 10 s, TERMINAL/FAILED
    silent              an awake box whose last tick is > 15 min old
    held-long           a candidate held >= 24 host passes (~2 h)
    unreachable         a box whose pulls failed for 30 min
    board-unreadable    a repository unreadable for TICK_BLIND_TICKS ticks
    over-budget         the host's awake memory over its budget
    spend-spike         a member's 24 h tokens > 3x its 7-day daily median, > 1M
    account-near-limit  an account's 7-day tokens >= 90% of what it had used
                        when it last hit its limit
    backup              the host backup failed, went stale (no success in
                        26 h), or its check or prune failed (#984; floor/backup.py)
    disk-warn           the storage pool past its warn mark (#993; floor/disk.py)
    disk-critical       the storage pool past its critical mark: nothing is
                        admitted and no snapshot cut
    disk-blind          the pool reading is stale or unreadable while a disk
                        finding is open; that finding stays open
    engine-down         a repository on `driver=crew`, in a scheduled fleet, whose
                        board no maintain pass has walked for 20 min: its last
                        3 attempts failed, or no step ran (#985; floor/maintain.py)
    engine-blind        the engine's maintain notes unreadable (or fresh after
                        being moved aside); the engine-down findings stay open
    no-pr-ci            a repository with no PR CI workflow at all, as a box's
                        CI gate found it (#981; .ci-alerts): one per repository
    ci-stuck            CI at one PR's head held a box past
                        READY_CI_HOLD_HOURS (#981; .ci-alerts)
    ci-state-unwritable a box whose CI gate could not record its state, so its
                        grace and hold cap restart every tick (#981)
"""

import json
import os
import sys
import time
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.path.dirname(HERE)
if SERVER not in sys.path:
    sys.path.insert(0, SERVER)

from floor import backup, disk, maintain, store  # noqa: E402

DYING_MIN = 5
SILENT_S = 15 * 60
HELD_PASSES = 24
UNREACHABLE_S = 30 * 60
SPIKE_FACTOR = 3.0
SPIKE_FLOOR = 1_000_000
NEAR_LIMIT = 0.9


def _iso(e):
    return datetime.fromtimestamp(int(e), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _epoch(s):
    try:
        return int(datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp())
    except (TypeError, ValueError):
        return 0


def _roster(fleet_dir):
    out = []
    try:
        with open(os.path.join(fleet_dir, "fleet.roster"), encoding="utf-8") as f:
            for line in f:
                tok = line.split("#", 1)[0].split()
                if len(tok) >= 3:
                    out.append(tok[0])
    except OSError:
        pass
    return out


def detect(fleets, state_dir, policy, now=None, was=None):
    """Every finding firing now: {id: finding}."""
    now = now or time.time()
    found = {}

    def flag(kind, subject, severity, what, evidence, fleet="", human=False):
        fid = "%s:%s" % (kind, subject)
        found[fid] = {"id": fid, "kind": kind, "subject": subject, "fleet": fleet,
                      "severity": severity, "what": what, "evidence": evidence,
                      "needs_human": bool(human or severity == "critical")}

    stores = {f: os.path.join(d, "store", "fleet.sqlite") for f, d in fleets.items()}
    stores = {f: p for f, p in stores.items() if os.path.exists(p)}
    awake = set()
    try:
        with open(os.path.join(state_dir, "sched", "last.json"), encoding="utf-8") as f:
            last = json.load(f)
        awake = {a.get("box") for a in last.get("awake") or []}
        mem = last.get("memory") or {}
        if (mem.get("awake_bytes") or 0) > (mem.get("budget_bytes") or 0) > 0:
            flag("over-budget", "host", "warn",
                 "the host's awake boxes hold %.1f GiB of a %.1f GiB budget"
                 % (mem["awake_bytes"] / 2 ** 30, mem["budget_bytes"] / 2 ** 30),
                 {"awake_bytes": mem["awake_bytes"], "budget_bytes": mem["budget_bytes"]})
    except (OSError, ValueError):
        last = {}

    for fleet, fdir in sorted(fleets.items()):
        path = stores.get(fleet)
        members = set(_roster(fdir))
        if path:
            for box in sorted(members):
                rec = store.limited_record(box, path)
                if rec:
                    reset = store._reset_epoch(rec.get("reset", ""))
                    flag("limited", box, "warn",
                         "its login is LIMITED on the %s lane%s" % (
                             rec.get("lane", "engine"), (" until " + _iso(reset)) if reset else ", no reset named"),
                         {"lane": rec.get("lane"), "reason": rec.get("reason"), "reset": reset or None},
                         fleet)
            try:
                conn = store.connect(path=path, readonly=True)
                for box in sorted(members):
                    lines = [r[0] for r in conn.execute(
                        "SELECT line FROM duty_log WHERE box=? ORDER BY n DESC LIMIT 60", (box,)).fetchall()]
                    run = []
                    for line in lines:
                        run.append(line)
                        if "duty run start" in line:
                            break
                    skips = sorted({l.split("kind=", 1)[1].split()[0] for l in run
                                    if "SESSION SKIP" in l and "reason=budget" in l and "kind=" in l})
                    for lane in skips:
                        flag("budget-spent", "%s/%s" % (box, lane), "warn",
                             "%s's %s lane has spent its session budget: every run skips it" % (box, lane),
                             {"lines": [l for l in reversed(run) if "SESSION SKIP" in l][-3:]}, fleet)
                    if box in awake:
                        t = conn.execute("SELECT MAX(ts) FROM ticks WHERE box=?", (box,)).fetchone()[0]
                        if t and now - _epoch(t) > SILENT_S:
                            flag("silent", box, "critical",
                                 "%s is awake but its last tick was %d min ago" % (box, (now - _epoch(t)) // 60),
                                 {"last_tick": t}, fleet)
                    p = conn.execute("SELECT MAX(at) FROM pulls WHERE box=? AND ok=1", (box,)).fetchone()[0]
                    bad = conn.execute("SELECT COUNT(*), MIN(at) FROM pulls WHERE box=? AND ok=0 AND at > COALESCE(?, '')",
                                       (box, p)).fetchone()
                    if bad and bad[0] and bad[1] and now - _epoch(bad[1]) > UNREACHABLE_S:
                        flag("unreachable", box, "critical",
                             "%s has not answered a pull for %d min" % (box, (now - _epoch(bad[1])) // 60),
                             {"failed_pulls": bad[0], "since": bad[1], "last_ok": p}, fleet)
                for box, f in ci_alerts(conn, now, os.path.join(fdir, "store", "wake")):
                    flag(f["kind"], f["subject"], "warn", f["what"], dict(f["evidence"], box=box), fleet, human=True)
                for box in sorted(members):
                    lines = [r[0] for r in conn.execute(
                        "SELECT line FROM duty_log WHERE box=? ORDER BY n DESC LIMIT 200", (box,)).fetchall()]
                    for line in lines:
                        if "ready-ci: could not record" in line:
                            flag("ci-state-unwritable", box, "warn",
                                 "%s cannot record its CI gate's state: its grace and hold cap restart every tick" % box,
                                 {"line": line}, fleet, human=True)
                        if "duty run start" in line:
                            break
                conn.close()
            except Exception:                               # noqa: BLE001
                pass
        # Boards the host could not read (tick_unreadable_count's files).
        wake = os.path.join(fdir, "store", "wake")
        try:
            for name in os.listdir(wake):
                if not name.endswith(".unreadable"):
                    continue
                try:
                    n = int(open(os.path.join(wake, name), encoding="utf-8").read().strip() or 0)
                except (OSError, ValueError):
                    n = 0
                if n >= int(policy.get("TICK_BLIND_TICKS", 3)):
                    repo = name[:-len(".unreadable")].replace("_", "/", 1)
                    flag("board-unreadable", repo, "critical",
                         "%s's board has been unreadable for %d ticks" % (repo, n), {"ticks": n}, fleet)
        except OSError:
            pass

    held = os.path.join(state_dir, "sched", "held")
    queue = {q.get("box"): q for q in (last.get("queue") or [])}
    try:
        for box in os.listdir(held):
            try:
                n = int(open(os.path.join(held, box), encoding="utf-8").read().strip() or 0)
            except (OSError, ValueError):
                continue
            if n >= HELD_PASSES:
                q = queue.get(box) or {}
                flag("held-long", box, "warn",
                     "%s has waited %d host passes: %s" % (box, n, q.get("reason") or "held"),
                     {"passes": n, "why": q.get("why"), "reason": q.get("reason")}, q.get("fleet", ""), human=True)
    except OSError:
        pass

    if stores:
        sp = store.spend(stores, now)
        for d in sp.get("dying_at_launch") or []:
            if d["n"] >= DYING_MIN:
                flag("dying-at-launch", "%s/%s" % (d["box"], d["kind"]), "critical",
                     "%d %s sessions on %s ended at launch in the last 24 h" % (d["n"], d["kind"], d["box"]),
                     {"n": d["n"], "last": d["last"], "reply": d["reply"]}, d["fleet"])
        for m in sp.get("by_member") or []:
            t24, t7 = m["24h"]["tokens"], m["7d"]["tokens"]
            median = max(0.0, (t7 - t24) / 6.0)
            if t24 > SPIKE_FLOOR and median > 0 and t24 > SPIKE_FACTOR * median:
                fleet, _, box = m["member"].partition("/")
                flag("spend-spike", box, "warn",
                     "%s used %.1fM tokens in 24 h, %.1fx its daily median of the week before"
                     % (box, t24 / 1e6, t24 / median), {"tokens_24h": t24, "daily_median": int(median)}, fleet)
        limited_now = {f["subject"] for f in found.values() if f["kind"] == "limited"}
        for a in sp.get("by_account") or []:
            ll = a.get("last_limit")
            if not ll or not ll.get("tokens_7d_before"):
                continue
            used = a["7d"]["tokens"]
            if used >= NEAR_LIMIT * ll["tokens_7d_before"] and a["account"] not in limited_now:
                flag("account-near-limit", a["account"], "warn",
                     "account %s has used %.1fM tokens this week; it hit its limit at %.1fM (%s)"
                     % (a["account"], used / 1e6, ll["tokens_7d_before"] / 1e6, ll["at"]),
                     {"tokens_7d": used, "at_last_limit": ll["tokens_7d_before"], "last_limit": ll["at"]})
    for b in backup.findings(state_dir, now):
        flag(b["kind"], b["subject"], b["severity"], b["what"], b["evidence"], human=b.get("human", False))
    for d in disk.findings(state_dir, now, was):
        flag(d["kind"], d["subject"], d["severity"], d["what"], d["evidence"], human=d.get("human", False))
    for d in disk.sleep_findings(state_dir, now):
        flag(d["kind"], d["subject"], d["severity"], d["what"], d["evidence"], human=d.get("human", False))
    for m in maintain.findings(state_dir, fleets, now, was):
        flag(m["kind"], m["subject"], m["severity"], m["what"], m["evidence"], m["fleet"], human=m["human"])
    return found


# A box refreshes its .ci-alerts lines every tick it still sees them; a no-ci
# line (and a stuck one whose board the host has no reading of) ages out
# after this long unrefreshed.
CI_ALERT_STALE_S = 2 * 86400


def _open_prs(wake_dir, repo):
    """The PR numbers the host's last board read saw open in REPO: its
    tick_merge_settle cache (`<owner>_<name>.merge`, one `<num> <state>` line
    per open PR, rewritten on every board read). None when the host has no
    such reading (it never read the board, or there is no wake directory)."""
    if not wake_dir:
        return None
    try:
        with open(os.path.join(wake_dir, repo.replace("/", "_") + ".merge"), encoding="utf-8") as f:
            return {ln.split()[0] for ln in f if ln.split()}
    except OSError:
        return None


def ci_alerts(conn, now, wake_dir=None):
    """The CI gate's alerts (#981): (box, finding) for each line of every
    box's `.ci-alerts` (shared/lib/ready-ci.sh). The id is per repository for
    no-pr-ci and per PR and head for ci-stuck, so boxes that saw the same
    thing raise it once.

    A ci-stuck line stays raised while its PR is open, however long the box
    has been stopped: it is resolved when the box drops it (a new head or a
    new word moves the board row, which wakes the box), when the operator
    dismisses it, or when the PR is gone — closed or merged, read off the
    host's last board reading in WAKE_DIR. Only where the host has no reading
    of that board does a line age out, two days after its box last saw it.
    A no-ci line ages out so, always."""
    out = []

    def fresh(seen):
        return seen.isdigit() and now - int(seen) < CI_ALERT_STALE_S

    def live(key, seen):
        repo, _, num = key.rpartition("#")
        open_prs = _open_prs(wake_dir, repo) if repo else None
        return fresh(seen) if open_prs is None else num in open_prs

    for box, content in conn.execute(
            "SELECT box, content FROM state_files WHERE name='.ci-alerts' ORDER BY box").fetchall():
        for raw in (content or "").splitlines():
            p = raw.split()
            if len(p) >= 3 and p[0] == "no-ci" and fresh(p[2]):
                out.append((box, {"kind": "no-pr-ci", "subject": p[1],
                                  "what": "%s has no PR CI (ceremony workflows missing?)" % p[1],
                                  "evidence": {"seen": _iso(int(p[2]))}}))
            elif len(p) >= 6 and p[0] == "stuck" and p[4].isdigit() and live(p[1], p[5]):
                hours = max(0, int(now - int(p[4])) // 3600)
                out.append((box, {"kind": "ci-stuck", "subject": "%s@%s" % (p[1], p[2][:12]),
                                  "what": "CI for %s at %s has been %s for %dh" % (p[1], p[2][:12], p[3], hours),
                                  "evidence": {"pr": p[1], "head": p[2], "since": _iso(int(p[4]))}}))
    return out


def run(fleets, state_dir, policy, now=None):
    """Detect, merge with what was open, persist. Returns (open, opened, cleared)."""
    now = now or time.time()
    d = os.path.join(state_dir, "sentinel")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "findings.json")
    try:
        with open(path, encoding="utf-8") as f:
            was = json.load(f)
    except (OSError, ValueError):
        was = {}
    found = detect(fleets, state_dir, policy, now, was)
    opened, cleared, out = [], [], {}
    for fid, f in found.items():
        prev = was.get(fid)
        f["since"] = prev["since"] if prev else _iso(now)
        f["last"] = _iso(now)
        if not prev:
            opened.append(f)
        out[fid] = f
    for fid, f in was.items():
        if fid not in found:
            f["cleared"] = _iso(now)
            cleared.append(f)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(out, fh, sort_keys=True, indent=1)
    os.replace(tmp, path)
    if opened or cleared:
        with open(os.path.join(d, "log.jsonl"), "a", encoding="utf-8") as fh:
            for f in opened:
                fh.write(json.dumps({"at": _iso(now), "event": "opened", "id": f["id"], "what": f["what"]}) + "\n")
            for f in cleared:
                fh.write(json.dumps({"at": _iso(now), "event": "cleared", "id": f["id"], "what": f["what"]}) + "\n")
    return out, opened, cleared


def evidence(fleets, state_dir, now=None):
    """What the sentinel's session is given (#941): every open finding with the
    evidence behind it — the subject box's last duty-log lines and sessions
    from its fleet's store, the account's spend and limit history, the
    scheduler's last decision about it. Built on the host, staged to the box."""
    now = now or time.time()
    try:
        with open(os.path.join(state_dir, "sentinel", "findings.json"), encoding="utf-8") as f:
            found = json.load(f)
    except (OSError, ValueError):
        found = {}
    stores = {f: os.path.join(d, "store", "fleet.sqlite") for f, d in fleets.items()}
    stores = {f: p for f, p in stores.items() if os.path.exists(p)}
    sp = store.spend(stores, now) if stores else {}
    try:
        with open(os.path.join(state_dir, "sched", "last.json"), encoding="utf-8") as f:
            last = json.load(f)
    except (OSError, ValueError):
        last = {}
    out = []
    for fid, f in sorted(found.items()):
        box = f["subject"].split("/", 1)[0]
        e = dict(f)
        path = stores.get(f.get("fleet") or "")
        if path:
            try:
                conn = store.connect(path=path, readonly=True)
                e["duty_log"] = [r[0] for r in reversed(conn.execute(
                    "SELECT line FROM duty_log WHERE box=? ORDER BY n DESC LIMIT 80", (box,)).fetchall())]
                e["sessions"] = [{"end": r[0], "kind": r[1], "rc": r[2], "dur_s": r[3], "outcome": r[4],
                                  "reply": store._decode_tail(r[5])[-200:], "model": r[6], "pool": r[7]}
                                 for r in conn.execute(
                    "SELECT ts_end, kind, rc, dur_s, outcome, reply_tail, model, pool FROM sessions "
                    "WHERE box=? ORDER BY ts_end DESC LIMIT 12", (box,)).fetchall()]
                conn.close()
            except Exception:                               # noqa: BLE001
                pass
        e["queue"] = [q for q in (last.get("queue") or []) if q.get("box") == box]
        e["spend"] = {"member": [m for m in sp.get("by_member") or [] if m["member"].endswith("/" + box)],
                      "accounts": sp.get("by_account") or []}
        out.append(e)
    return {"at": _iso(now), "findings": out}


def _args(argv):
    fleets, policy, state, as_json = {}, {}, "", False
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--store" and i + 1 < len(argv):
            k, _, v = argv[i + 1].partition("=")
            fleets[k] = v
            i += 2
        elif a == "--policy" and i + 1 < len(argv):
            k, _, v = argv[i + 1].partition("=")
            policy[k] = v
            i += 2
        elif a == "--state" and i + 1 < len(argv):
            state = argv[i + 1]
            i += 2
        elif a == "--json":
            as_json = True
            i += 1
        else:
            i += 1
    return fleets, policy, state, as_json


def main(argv):
    verb = argv[0] if argv else ""
    fleets, policy, state, as_json = _args(argv[1:])
    if not state:
        raise SystemExit("sentinel.py: --state is required")
    if verb == "run":
        out, opened, cleared = run(fleets, state, policy)
        for f in opened:
            print("opened\t%s\t%s\t%s\t%s" % (f["severity"], f["id"], f.get("fleet", ""), f["what"]))
        for f in cleared:
            print("cleared\t%s\t%s\t%s\t%s" % (f["severity"], f["id"], f.get("fleet", ""), f["what"]))
        print("open\t%d" % len(out))
        return 0
    if verb == "evidence":
        print(json.dumps(evidence(fleets, state), sort_keys=True))
        return 0
    if verb == "list":
        try:
            with open(os.path.join(state, "sentinel", "findings.json"), encoding="utf-8") as f:
                out = json.load(f)
        except (OSError, ValueError):
            out = {}
        if as_json:
            print(json.dumps(sorted(out.values(), key=lambda f: (f["severity"] != "critical", f["since"])), sort_keys=True))
        else:
            if not out:
                print("sentinel: nothing open")
            for f in sorted(out.values(), key=lambda f: (f["severity"] != "critical", f["since"])):
                print("%-8s %-40s since %s  %s" % (f["severity"], f["id"], f["since"], f["what"]))
        return 0
    raise SystemExit("usage: sentinel.py run|list --state <dir> [--store fleet=dir …] [--json]")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
