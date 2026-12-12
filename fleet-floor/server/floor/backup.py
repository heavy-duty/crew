"""Off-host backups of the host's stores and config (#984): the parts restic
cannot do for itself.

`crew backup` (shared/lib/host/backup.sh) drives restic; this module holds what
it needs around restic, stdlib only:

    backup.py stage   --stage <dir> --tree fleets=<dir> --tree state=<dir> [--file host/<name>=<path> ...]
    backup.py verify  --root <dir> [--live fleets=<dir> --live state=<dir>]
    backup.py record  --state <dir> --op run|prune|check|restore --ok 0|1 [--error <text>] [--snapshot <id>] [--tag <tag>]
    backup.py status  --state <dir> [--json]

STAGE builds the tree restic snapshots. Every SQLite database (found by its
header, whatever its name) is copied through SQLite's online backup API, the
same as the sqlite3 shell's `.backup`, so the copy is one consistent state
even while the tick or the floor writes to it. A live file copy of a database
in WAL mode can pair a main file and a -wal from two different moments; that
is never done here, and the -wal, -shm and -journal sidecars are not staged.
Every other file is copied as it is. Secrets are left out: each fleet's
credential pool (`credentials/`), the engine's App key (`state/engine/`), any
`*.pem`, this module's own working dir (`state/backup/`) and the tick's
per-run scratch dirs (`state/sched/run.*`). A file that vanishes mid-walk
(the five-minute tick makes and removes files under state/) is skipped, never
a failed backup. Sources are opened read-only, so a database that vanished is
never re-created empty in the live tree. Staged databases are mode 0600. A
MANIFEST.json at the root records each database's row count per table at the
moment of the copy; a stage with no fleets tree or no database fails.

VERIFY reads a restored tree: every database the manifest names must pass
`PRAGMA integrity_check` and hold exactly the rows the manifest recorded.
The live store's counts are printed beside them for the operator (an
append-only table only grows after a backup), never compared as a pass/fail.

RECORD and STATUS keep `<state>/backup/status.json`, the last outcome of each
operation, which the sentinel reads (`findings`): a failed run or check, a
failed prune, or no successful run in STALE_HOURS opens a finding, which
alerts through the fleet's alert channel and lands in Needs you.
"""

import json
import os
import shutil
import socket
import sqlite3
import stat
import sys
import time
import urllib.parse
from datetime import datetime, timezone

STALE_HOURS = 26          # a daily job, plus two hours of slack
WEEKLY_STALE_DAYS = 8     # the weekly prune and check, plus a day of slack
SQLITE_MAGIC = b"SQLite format 3\x00"
SIDECARS = ("-wal", "-shm", "-journal")
OPS = ("run", "prune", "check", "restore")


def _iso(e):
    return datetime.fromtimestamp(int(e), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _epoch(s):
    try:
        return int(datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp())
    except (TypeError, ValueError):
        return 0


def is_sqlite(path):
    try:
        with open(path, "rb") as f:
            return f.read(16) == SQLITE_MAGIC
    except OSError:
        return False


def _excluded(tree, rel_parts, name):
    """True for what a backup never carries: secrets and its own working dir."""
    if name.endswith(".pem"):
        return True
    if tree == "fleets" and "credentials" in rel_parts:
        return True
    if tree == "state" and rel_parts[:1] and rel_parts[0] in ("backup", "engine"):
        return True
    if tree == "state" and rel_parts[:1] == ["sched"] and len(rel_parts) >= 2 and rel_parts[1].startswith("run."):
        return True
    return False


def table_counts(conn):
    names = [r[0] for r in conn.execute(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")]
    return {n: conn.execute('SELECT COUNT(*) FROM "%s"' % n.replace('"', '""')).fetchone()[0] for n in names}


class StageError(Exception):
    pass


def copy_db(src, dst):
    """A consistent copy through the online backup API; returns its table counts.
    The source is opened read-only (a URI), so one that vanished raises
    FileNotFoundError and is never re-created empty."""
    if not os.path.isfile(src):
        raise FileNotFoundError(src)
    try:
        s = sqlite3.connect("file:%s?mode=ro" % urllib.parse.quote(src), uri=True, timeout=60)
    except sqlite3.OperationalError:
        if not os.path.exists(src):
            raise FileNotFoundError(src)
        raise
    try:
        d = sqlite3.connect(dst)
        try:
            s.backup(d)
            # The copy stands alone: no WAL left beside it to restore.
            d.execute("PRAGMA journal_mode=DELETE")
            ok = d.execute("PRAGMA quick_check").fetchone()[0]
            if ok != "ok":
                raise StageError("the staged copy of %s fails quick_check: %s" % (src, ok))
            counts = table_counts(d)
        finally:
            d.close()
        os.chmod(dst, 0o600)
        return counts
    finally:
        s.close()


def stage(stage_dir, trees, files):
    os.makedirs(stage_dir, mode=0o700, exist_ok=True)
    manifest = {"created": _iso(time.time()), "host": socket.gethostname(), "databases": {}, "files": 0,
                "skipped": []}
    for tree, src in trees:
        if not os.path.isdir(src):
            if tree == "fleets":
                raise StageError("no fleets tree at %s: is this the host's data dir?" % src)
            continue
        for root, dirs, names in os.walk(src):
            rel = os.path.relpath(root, src)
            parts = [] if rel == "." else rel.split(os.sep)
            dirs[:] = sorted(d for d in dirs if not _excluded(tree, parts + [d], d))
            out_dir = os.path.join(stage_dir, tree, *parts)
            os.makedirs(out_dir, exist_ok=True)
            dbs = {n for n in names if is_sqlite(os.path.join(root, n))}
            for n in sorted(names):
                if _excluded(tree, parts, n):
                    continue
                if any(n.endswith(sfx) and n[:-len(sfx)] in dbs for sfx in SIDECARS):
                    continue
                p = os.path.join(root, n)
                q = os.path.join(out_dir, n)
                rel = "/".join([tree] + parts + [n])
                try:
                    st = os.lstat(p)
                    if stat.S_ISLNK(st.st_mode):
                        os.symlink(os.readlink(p), q)
                    elif not stat.S_ISREG(st.st_mode):
                        continue
                    elif n in dbs:
                        manifest["databases"][rel] = copy_db(p, q)
                    else:
                        shutil.copy2(p, q)
                        manifest["files"] += 1
                except FileNotFoundError:
                    # Gone between the walk and the copy: the tick's own churn.
                    for leftover in (q, q + "-journal"):
                        if os.path.lexists(leftover):
                            os.unlink(leftover)
                    manifest["skipped"].append(rel)
    for dest, src in files:
        if os.path.isfile(src):
            q = os.path.join(stage_dir, dest)
            os.makedirs(os.path.dirname(q), exist_ok=True)
            shutil.copy2(src, q)
            manifest["files"] += 1
    if not manifest["databases"]:
        raise StageError("staged no database: nothing worth a snapshot under %s"
                         % ", ".join(src for _, src in trees))
    with open(os.path.join(stage_dir, "MANIFEST.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, sort_keys=True, indent=1)
    return manifest


def verify(root, live):
    """Lines to print, and whether the restored tree is sound."""
    try:
        with open(os.path.join(root, "MANIFEST.json"), encoding="utf-8") as f:
            manifest = json.load(f)
    except (OSError, ValueError):
        return ["FAIL  %s holds no MANIFEST.json: not a crew backup" % root], False
    lines, good = [], True
    dbs = manifest.get("databases") or {}
    if not dbs:
        return ["FAIL  the backup names no database"], False
    for rel, want in sorted(dbs.items()):
        path = os.path.join(root, *rel.split("/"))
        if not os.path.isfile(path):
            lines.append("FAIL  %s: missing from the restore" % rel)
            good = False
            continue
        try:
            conn = sqlite3.connect("file:%s?mode=ro" % urllib.parse.quote(path), uri=True)
            integrity = conn.execute("PRAGMA integrity_check").fetchone()[0]
            got = table_counts(conn)
            conn.close()
        except sqlite3.Error as e:
            lines.append("FAIL  %s: %s" % (rel, e))
            good = False
            continue
        if integrity != "ok":
            lines.append("FAIL  %s: integrity_check says %s" % (rel, integrity))
            good = False
            continue
        diff = sorted(t for t in set(want) | set(got) if want.get(t) != got.get(t))
        if diff:
            lines.append("FAIL  %s: row counts differ from the backup in %s" % (
                rel, ", ".join("%s (%s, restored %s)" % (t, want.get(t, "absent"), got.get(t, "absent")) for t in diff)))
            good = False
            continue
        rows = sum(got.values())
        note = ""
        tree, _, rest = rel.partition("/")
        if tree in live:
            lp = os.path.join(live[tree], *rest.split("/"))
            if os.path.isfile(lp):
                try:
                    lc = sqlite3.connect("file:%s?mode=ro" % urllib.parse.quote(lp), uri=True, timeout=10)
                    lrows = sum(table_counts(lc).values())
                    lc.close()
                    note = "; live has %d" % lrows
                except sqlite3.Error:
                    note = "; live unreadable"
            else:
                note = "; no live copy"
        lines.append("ok    %s: integrity ok, %d tables, %d rows as backed up%s" % (rel, len(got), rows, note))
    return lines, good


# --- status ------------------------------------------------------------------

def status_path(state_dir):
    return os.path.join(state_dir, "backup", "status.json")


def load_status(state_dir):
    try:
        with open(status_path(state_dir), encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


DRILL_TAG = "crew-drill"


def _real(st):
    """Whether the status holds any record of the host's own backups."""
    return any(st.get(k) for k in OPS) or bool(st.get("last_success"))


def record(state_dir, op, ok, error="", snapshot="", now=None, tag=""):
    now = now or time.time()
    st = load_status(state_dir) or {}
    entry = {"at": _iso(now), "ok": bool(ok), "error": "" if ok else (error or "failed")[:300]}
    if snapshot:
        entry["snapshot"] = snapshot
    # The snapshot tag the op ran under: crew, or crew-drill for the release
    # drill's (#991), so a record says which kind of backup it was.
    if tag:
        entry["tag"] = tag
    # A drill op is kept apart, under "drill": it never stands in for the
    # host's own record, its last success or its findings, so a drill run can
    # never silence a real host's alert (#991 review). A drill-mode REFUSAL is
    # tagged "crew" by backup.sh, so it does alert.
    if tag == DRILL_TAG:
        drill = st.setdefault("drill", {})
        drill[op] = entry
        if op == "run" and ok:
            drill["last_success"] = entry["at"]
            if snapshot:
                drill["last_snapshot"] = snapshot
    else:
        st[op] = entry
        if op == "run" and ok:
            st.setdefault("first_success", entry["at"])
            st["last_success"] = entry["at"]
            if snapshot:
                st["last_snapshot"] = snapshot
    d = os.path.dirname(status_path(state_dir))
    os.makedirs(d, exist_ok=True)
    tmp = status_path(state_dir) + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(st, f, sort_keys=True, indent=1)
    os.chmod(tmp, 0o644)
    os.replace(tmp, status_path(state_dir))
    return st


def _age(seconds):
    h = int(seconds // 3600)
    return "%dd %dh" % (h // 24, h % 24) if h >= 48 else "%dh %dm" % (h, int(seconds % 3600) // 60)


def findings(state_dir, now=None):
    """The sentinel's backup findings. A host that never ran `crew backup` (no
    status.json) has none: the timer is enabled only once backups are set up."""
    now = now or time.time()
    st = load_status(state_dir)
    # Drill records alone (a drill's scratch host) are no host backup at all.
    if st is None or not _real(st):
        return []
    out = []
    last = st.get("last_success")
    since = ("the last success was %s, %s ago" % (last, _age(now - _epoch(last)))) if last else "none has ever succeeded"
    run = st.get("run") or {}
    if run and not run.get("ok"):
        out.append({"kind": "backup", "subject": "run", "severity": "critical",
                    "what": "the host backup failed at %s (%s); %s" % (run.get("at"), run.get("error"), since),
                    "evidence": {"run": run, "last_success": last}})
    elif not last or now - _epoch(last) > STALE_HOURS * 3600:
        out.append({"kind": "backup", "subject": "stale", "severity": "critical",
                    "what": "no host backup in %d h: %s" % (STALE_HOURS, since),
                    "evidence": {"last_success": last, "stale_hours": STALE_HOURS}})
    chk = st.get("check") or {}
    if chk and not chk.get("ok"):
        out.append({"kind": "backup", "subject": "check", "severity": "critical",
                    "what": "restic check of the backup repository failed at %s (%s)" % (chk.get("at"), chk.get("error")),
                    "evidence": {"check": chk}})
    # The weekly jobs: one that has not run in WEEKLY_STALE_DAYS, once backups
    # have existed that long, is as silent a failure as a failed one (a
    # skipped run records nothing).
    first = _epoch(st.get("first_success"))
    if first and now - first > WEEKLY_STALE_DAYS * 86400:
        for op in ("prune", "check"):
            e = st.get(op) or {}
            if e and not e.get("ok"):
                continue
            if not e or now - _epoch(e.get("at")) > WEEKLY_STALE_DAYS * 86400:
                out.append({"kind": "backup", "subject": op + "-stale", "severity": "warn", "human": True,
                            "what": "the weekly backup %s has not run in %d days (last: %s)"
                            % (op, WEEKLY_STALE_DAYS, e.get("at") or "never"),
                            "evidence": {op: e, "first_success": st.get("first_success")}})
    pr = st.get("prune") or {}
    if pr and not pr.get("ok"):
        out.append({"kind": "backup", "subject": "prune", "severity": "warn", "human": True,
                    "what": "thinning the backups failed at %s (%s): old snapshots are piling up" % (pr.get("at"), pr.get("error")),
                    "evidence": {"prune": pr}})
    return out


def status_lines(state_dir, now=None):
    now = now or time.time()
    st = load_status(state_dir)
    if st is None:
        return ["backup: never run on this host (crew backup run; shared/docs/host-maintenance.md, Backups)"], False
    last = st.get("last_success")
    if last:
        head = "backup: last success %s (%s ago), snapshot %s" % (last, _age(now - _epoch(last)), (st.get("last_snapshot") or "?")[:8])
    else:
        head = "backup: no backup has ever succeeded on this host"
    lines = [head]
    for op in OPS:
        e = st.get(op)
        if not e:
            lines.append("  %-8s never" % op)
            continue
        lines.append("  %-8s %-7s %s%s" % (op, "ok" if e.get("ok") else "FAILED", e.get("at"),
                                          "" if e.get("ok") else " — " + (e.get("error") or "")))
    for op in OPS:
        e = (st.get("drill") or {}).get(op)
        if e:
            lines.append("  drill %-8s %-7s %s (crew-drill; not this host's backups)" % (op, "ok" if e.get("ok") else "FAILED", e.get("at")))
    found = findings(state_dir, now)
    for f in found:
        lines.append("ALERT %s backup:%s — %s" % (f["severity"], f["subject"], f["what"]))
    return lines, not found


def _pairs(argv, flag):
    out, i = [], 0
    while i < len(argv):
        if argv[i] == flag and i + 1 < len(argv):
            k, _, v = argv[i + 1].partition("=")
            out.append((k, v))
            i += 2
        else:
            i += 1
    return out


def _opt(argv, flag, default=""):
    for i, a in enumerate(argv):
        if a == flag and i + 1 < len(argv):
            return argv[i + 1]
    return default


def main(argv):
    verb, rest = (argv[0] if argv else ""), argv[1:]
    if verb == "stage":
        d = _opt(rest, "--stage")
        if not d:
            raise SystemExit("backup.py stage: --stage is required")
        try:
            m = stage(d, _pairs(rest, "--tree"), _pairs(rest, "--file"))
        except (StageError, sqlite3.Error, OSError) as e:
            print("staging failed: %s" % e)
            return 1
        print("staged %d files and %d databases%s" % (
            m["files"], len(m["databases"]),
            (", skipped %d that vanished mid-walk" % len(m["skipped"])) if m["skipped"] else ""))
        return 0
    if verb == "verify":
        root = _opt(rest, "--root")
        if not root:
            raise SystemExit("backup.py verify: --root is required")
        lines, good = verify(root, dict(_pairs(rest, "--live")))
        print("\n".join(lines))
        return 0 if good else 1
    if verb == "record":
        state, op = _opt(rest, "--state"), _opt(rest, "--op")
        if not state or op not in OPS:
            raise SystemExit("backup.py record: --state and --op run|prune|check|restore are required")
        record(state, op, _opt(rest, "--ok") == "1", _opt(rest, "--error"), _opt(rest, "--snapshot"),
               tag=_opt(rest, "--tag"))
        return 0
    if verb == "status":
        state = _opt(rest, "--state")
        if not state:
            raise SystemExit("backup.py status: --state is required")
        if "--json" in rest:
            st = load_status(state)
            print(json.dumps({"status": st, "findings": findings(state)}, sort_keys=True))
            return 0 if st is not None and not findings(state) else 1
        lines, good = status_lines(state)
        print("\n".join(lines))
        return 0 if good else 1
    raise SystemExit("usage: backup.py stage|verify|record|status ...")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
