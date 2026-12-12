#!/usr/bin/env bash
# shared/test/cli-backup.sh — `crew backup` and the restore drill (#984), offline.
#
# The drill: a fixture host (two fleets' stores, the scheduler's history, a
# credential pool and an engine key that must stay out) is backed up to a
# LOCAL restic repository, restored to a scratch dir, and verified — SQLite's
# integrity_check on every restored database and its row counts against the
# live fixture. One store is mid-write when the backup runs (rows only in its
# -wal), which is what a live file copy would lose.
#
# restic: the real binary when one is on PATH (CREW_TEST_RESTIC=stub forces
# the stub); otherwise a stub below that keeps snapshots as directory copies
# under the repository and speaks the slice of restic's CLI crew uses. Either
# way every restic call goes through a wrapper that records its argv, so the
# retention flags and "no secret in argv" are asserted on both. The suite
# says which one it ran. CREW_TEST_RESTIC=real says the real binary is
# expected (CI installs one, #991): then no restic on PATH fails the suite at
# once, so CI can never fall back to the stub unnoticed.
set -uo pipefail
# Before anything else, so it needs nothing on PATH but restic itself.
if [ "${CREW_TEST_RESTIC:-}" = real ] && ! command -v restic >/dev/null 2>&1; then
  echo "cli-backup: FAIL — CREW_TEST_RESTIC=real but no restic on PATH; the stub is no substitute (#991)" >&2
  exit 1
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
CLI="$ROOT/cli/crew"
TMP="$(mktemp -d)"
BG_PID=""
trap '[ -z "$BG_PID" ] || kill "$BG_PID" 2>/dev/null; rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
unset CREW_FLOOR_STORE CREW_FLEET CREW_BACKUP_ENV
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"

FLEETS="$TMP/data/fleets"; STATE="$TMP/data/state"; ETC="$TMP/etc"; BIN="$TMP/bin"
export CREW_FLEETS_DIR="$FLEETS" CREW_HOST_STATE_DIR="$STATE" CREW_ETC_DIR="$ETC" CREW_DATA_DIR="$TMP/data"
export CREW_HOST_CONF="$TMP/data/host.conf"
mkdir -p "$FLEETS" "$STATE/sched" "$STATE/engine" "$ETC" "$BIN"
SECRET="sekrit-AbC123xyz"
KEYID="keyid-QQ77"

# --- restic: real or stub, behind an argv-recording wrapper --------------------
REAL_RESTIC="$(command -v restic 2>/dev/null || true)"
[ "${CREW_TEST_RESTIC:-}" != stub ] || REAL_RESTIC=""
cat >"$BIN/restic-stub" <<'EOF'
#!/usr/bin/env bash
# A stub restic: snapshots are directory copies under $RESTIC_REPOSITORY.
set -u
repo="$RESTIC_REPOSITORY"
[ -r "${RESTIC_PASSWORD_FILE:-/nonexistent}" ] || { echo "Fatal: no password" >&2; exit 1; }
sub="$1"; shift
case " ${STUB_FAIL:-} " in *" $sub "*) echo "Fatal: $sub refused for access key ${AWS_SECRET_ACCESS_KEY:-}" >&2; exit 1 ;; esac
case "$sub" in
  cat) [ -f "$repo/config" ] || { echo "Fatal: repository does not exist" >&2; exit 10; } ;;
  init) mkdir -p "$repo/snapshots" && echo stub >"$repo/config" && echo "created restic repository" ;;
  backup)
    [ -f "$repo/config" ] || exit 10
    host="" tag=""
    while [ "$#" -gt 0 ]; do case "$1" in --host) host="$2"; shift 2 ;; --tag) tag="$2"; shift 2 ;; *) shift ;; esac; done
    id="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    n="$(find "$repo/snapshots" -mindepth 1 -maxdepth 1 -type d | wc -l)"
    d="$repo/snapshots/$(printf '%04d' "$n")-$id"
    mkdir -p "$d" && cp -a . "$d/" && printf '%s\n' "$host" >"$d.host" && printf '%s\n' "$tag" >"$d.tag"
    printf '{"message_type":"summary","snapshot_id":"%s"}\n' "$id" ;;
  snapshots)
    want=""
    while [ "$#" -gt 0 ]; do case "$1" in --tag) want="$2"; shift 2 ;; *) shift ;; esac; done
    printf '['; sep=""
    for d in $(find "$repo/snapshots" -mindepth 1 -maxdepth 1 -type d | sort); do
      [ -z "$want" ] || [ "$(cat "$d.tag" 2>/dev/null)" = "$want" ] || continue
      id="${d##*-}"
      printf '%s{"id":"%s","short_id":"%s","time":"2026-12-08T03:32:00.0Z","hostname":"%s","tags":["crew"]}' \
        "$sep" "$id" "${id:0:8}" "$(cat "$d.host")"; sep=,
    done
    printf ']\n' ;;
  restore)
    snap="$1"; shift; target=""; host=""; want=""
    while [ "$#" -gt 0 ]; do case "$1" in --target) target="$2"; shift 2 ;; --host) host="$2"; shift 2 ;; --tag) want="$2"; shift 2 ;; *) shift ;; esac; done
    d=""
    if [ "$snap" = latest ]; then
      for c in $(find "$repo/snapshots" -mindepth 1 -maxdepth 1 -type d | sort); do
        { [ -z "$host" ] || [ "$(cat "$c.host")" = "$host" ]; } &&
          { [ -z "$want" ] || [ "$(cat "$c.tag" 2>/dev/null)" = "$want" ]; } && d="$c"
      done
    else d="$(find "$repo/snapshots" -mindepth 1 -maxdepth 1 -type d -name "*-$snap*" | head -1)"; fi
    [ -n "$d" ] || { echo "Fatal: no snapshot" >&2; exit 1; }
    mkdir -p "$target" && cp -a "$d/." "$target/" ;;
  forget|prune|check) echo "$sub ok" ;;
  *) echo "stub restic: unknown $sub" >&2; exit 1 ;;
esac
EOF
chmod +x "$BIN/restic-stub"
cat >"$BIN/restic" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/restic-argv"
# STUB_NOISE: a plain-text stderr line beside the JSON, as restic's own
# "retrying" warning is, in front of the real binary or the stub alike.
case "\${STUB_NOISE:-}:\${1:-}" in 1:backup|1:snapshots) echo "Save(<data/1a2b3c>) returned error, retrying after 1.2s: 503 SlowDown" >&2 ;; esac
if [ -n "\${STUB_FAIL:-}" ] || [ -z "$REAL_RESTIC" ]; then exec "$BIN/restic-stub" "\$@"; fi
exec "$REAL_RESTIC" "\$@"
EOF
chmod +x "$BIN/restic"
# hostname, so a run can be taken on one machine and restored on "another".
REAL_HOSTNAME="$(command -v hostname)"
cat >"$BIN/hostname" <<EOF
#!/usr/bin/env bash
if [ -n "\${FAKE_HOST:-}" ]; then echo "\$FAKE_HOST"; else exec "$REAL_HOSTNAME" "\$@"; fi
EOF
chmod +x "$BIN/hostname"
if [ -n "$REAL_RESTIC" ]; then echo "cli-backup: restic is $("$REAL_RESTIC" version | head -1) — a real local repository"
else echo "cli-backup: restic is not installed — the stub restic (CREW_TEST_RESTIC=stub, or no restic on PATH)"; fi
# CREW_TEST_RESTIC=real with no restic on PATH fails at once and says why.
mkdir -p "$TMP/no-restic"
OUT="$(CREW_TEST_RESTIC=real PATH="$TMP/no-restic" "$BASH" "$HERE/cli-backup.sh" 2>&1)"; RC=$?
t restic-real-expected-but-missing-fails 1 "$RC"
t restic-real-expected-but-missing-says-so 1 "$(grep -c '^cli-backup: FAIL — CREW_TEST_RESTIC=real but no restic on PATH' <<<"$OUT")"

# --- the fixture host -------------------------------------------------------------
py() { PYTHONPATH="$ROOT/fleet-floor/server" python3 -c "$@"; }
mkfleet() { # ID ROWS
  local d="$FLEETS/$1"
  mkdir -p "$d/store/wake" "$d/credentials/gh"
  cp "$ROOT/examples/fleet.conf" "$ROOT/examples/repos.txt" "$d/"
  printf '%s-build claude builder\n' "$1" >"$d/fleet.roster"
  printf 'ghp_never_backed_up\n' >"$d/credentials/gh/token"
  printf 'digest\n' >"$d/store/wake/o_r.digest"
  CREW_FLOOR_STORE="$d/store/fleet.sqlite" python3 "$ROOT/fleet-floor/server/floor/store.py" init >/dev/null
  py '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.executemany("INSERT INTO duty_log (box, ts, line, n) VALUES (?, ?, ?, ?)",
              [("b", "2026-12-0%dT00:00:%02dZ" % (1 + i % 9, i % 60), "line %d" % i, i) for i in range(int(sys.argv[2]))])
c.commit()' "$d/store/fleet.sqlite" "$2"
}
mkfleet alpha 120
mkfleet beta 7
py '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("CREATE TABLE passes (n INTEGER)")
c.executemany("INSERT INTO passes VALUES (?)", [(i,) for i in range(33)]); c.commit()' "$STATE/sched/history.sqlite"
printf -- '-----BEGIN PRIVATE KEY-----\nnever\n' >"$STATE/engine/app.pem"
printf 'HOST_MAX_RUNNING=3\n' >"$CREW_HOST_CONF"

# The configuration: root-only in production, the caller's own here.
PWFILE="$ETC/backup.password"
printf 'correct horse\n' >"$PWFILE"; chmod 600 "$PWFILE"
write_env() {
  printf '# crew backup (#984)\nRESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s\nAWS_ACCESS_KEY_ID="%s"\nAWS_SECRET_ACCESS_KEY=%s\n%s' \
    "$TMP/repo" "$PWFILE" "$KEYID" "$SECRET" "${1:-}" >"$ETC/backup.env"
  chmod 600 "$ETC/backup.env"
}

run_crew() { env PATH="$BIN:$PATH" bash "$CLI" "$@"; }
ALL_OUT=""
capture() { OUT="$(run_crew "$@" 2>&1)"; RC=$?; ALL_OUT="$ALL_OUT
$OUT"; }
status_field() { jq -r "$1" "$STATE/backup/status.json" 2>/dev/null; }
count() { py 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute(sys.argv[2]).fetchone()[0])' "$1" "$2"; }
sentinel() { python3 "$ROOT/fleet-floor/server/floor/sentinel.py" run --state "$STATE" --store "alpha=$FLEETS/alpha" --store "beta=$FLEETS/beta"; }

# --- the verb is in the table, and asks right ------------------------------------
capture help
t backup-help-lists-the-verb 1 "$(grep -c '^  backup ' <<<"$OUT")"
capture help backup
t backup-help-names-the-retention 1 "$(grep -c '7 daily, 4 weekly and 6 monthly' <<<"$OUT")"
capture backup
t backup-no-subcommand-is-2 2 "$RC"
capture backup run extra
t backup-run-extra-argument-is-2 2 "$RC"
capture backup restore
t backup-restore-without-to-is-2 2 "$RC"
capture backup restore --to
t backup-restore-to-without-value-is-2 2 "$RC"
capture backup status --bogus
t backup-status-unknown-flag-is-2 2 "$RC"
capture backup restore --to "$TMP/x" --snapshot abc --host other
t backup-restore-snapshot-and-host-is-2 2 "$RC"
capture backup restore --to "$TMP/x" --host
t backup-restore-host-without-value-is-2 2 "$RC"

# --- before any backup: never run, and no sentinel finding ------------------------
capture backup status
t backup-status-never-run-is-1 1 "$RC"
t backup-status-says-never-run 1 "$(grep -c '^backup: never run on this host' <<<"$OUT")"
t backup-no-status-no-finding 0 "$(sentinel | grep -c 'backup:' || true)"

# --- configuration: missing, open to others, an unknown key -----------------------
capture backup run
t backup-unconfigured-run-is-1 1 "$RC"
t backup-unconfigured-names-the-file 1 "$(grep -c "not configured: $ETC/backup.env is missing" <<<"$OUT")"
t backup-unconfigured-is-recorded-as-failed false "$(status_field .run.ok)"
OPENED="$(sentinel)"
t backup-unconfigured-opens-a-critical-finding 1 "$(grep -c '^opened	critical	backup:run	' <<<"$OPENED")"
t backup-finding-needs-a-human true "$(jq -r '."backup:run".needs_human' "$STATE/sentinel/findings.json")"
write_env; chmod 644 "$ETC/backup.env"
capture backup run
t backup-world-readable-env-is-refused 1 "$RC"
t backup-world-readable-env-says-chmod 1 "$(grep -c 'is mode 644: group and others must have no access (chmod 600)' <<<"$OUT")"
write_env 'RESTIC_PASSWORD=inline\n'
capture backup run
t backup-unknown-key-is-refused 1 "$(grep -c 'sets RESTIC_PASSWORD, which is not one crew passes to restic' <<<"$OUT")"
write_env; chmod 644 "$PWFILE"
capture backup run
t backup-open-password-file-is-refused 1 "$(grep -c "$PWFILE is mode 644" <<<"$OUT")"
chmod 600 "$PWFILE"

# A run that finds nothing worth a snapshot fails (#990 review): no fleets
# tree (a state dir resolved for the wrong account), or no database in it.
OUT="$(CREW_FLEETS_DIR="$TMP/nowhere" run_crew backup run 2>&1)"; RC=$?
t backup-run-without-a-fleets-tree-is-1 1 "$RC"
t backup-run-without-a-fleets-tree-says-so 1 "$(grep -c "no fleets tree at $TMP/nowhere" <<<"$OUT")"
mkdir -p "$TMP/bare-fleets/x"; printf 'x claude builder\n' >"$TMP/bare-fleets/x/fleet.roster"
cp "$ROOT/examples/fleet.conf" "$ROOT/examples/repos.txt" "$TMP/bare-fleets/x/"
OUT="$(CREW_FLEETS_DIR="$TMP/bare-fleets" CREW_HOST_STATE_DIR="$TMP/bare-state" run_crew backup run 2>&1)"; RC=$?
t backup-run-with-no-database-is-1 1 "$RC"
t backup-run-with-no-database-says-so 1 "$(grep -c 'staged no database' <<<"$OUT")"
t backup-run-with-no-database-is-recorded false "$(jq -r .run.ok "$TMP/bare-state/backup/status.json")"
t backup-run-with-no-database-makes-no-repository no "$([ -e "$TMP/repo/config" ] && echo yes || echo no)"

# --- a backup while a store is mid-write ------------------------------------------
# A writer holds alpha's store open in WAL mode with checkpoints off: 40 rows
# live only in the -wal while `crew backup run` copies the store.
python3 -c '
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1]); c.execute("PRAGMA journal_mode=WAL"); c.execute("PRAGMA wal_autocheckpoint=0")
c.executemany("INSERT INTO duty_log (box, ts, line, n) VALUES (?, ?, ?, ?)",
              [("w", "2026-12-08T00:00:%02dZ" % i, "wal %d" % i, i) for i in range(40)])
c.commit(); open(sys.argv[2], "w").write("ready"); time.sleep(120)' "$FLEETS/alpha/store/fleet.sqlite" "$TMP/writer-ready" >/dev/null 2>&1 &
BG_PID=$!
for _ in $(seq 1 100); do [ -f "$TMP/writer-ready" ] && break; sleep 0.1; done
t backup-fixture-has-rows-only-in-the-wal yes "$([ -s "$FLEETS/alpha/store/fleet.sqlite-wal" ] && echo yes || echo no)"
LIVE_ALPHA="$(count "$FLEETS/alpha/store/fleet.sqlite" 'SELECT COUNT(*) FROM duty_log')"
mkdir -p "$STATE/sched/run.4242"; printf 'scratch\n' >"$STATE/sched/run.4242/decision"
: >"$TMP/restic-argv"
t backup-fixture-alpha-rows 160 "$LIVE_ALPHA"

capture backup run
t backup-run-is-0 0 "$RC"
t backup-run-initialises-the-repository 1 "$(grep -c '^backup: initialised the repository' <<<"$OUT")"
t backup-run-names-the-snapshot 1 "$(grep -cE '^backup: snapshot [0-9a-f]{8} — staged [0-9]+ files and 3 databases$' <<<"$OUT")"
t backup-run-records-success true "$(status_field .run.ok)"
t backup-run-tags-this-host 1 "$(grep -c "^backup --tag crew --host $(hostname) --json \.$" "$TMP/restic-argv")"
t backup-run-records-the-snapshot 64 "$(status_field .last_snapshot | tr -d '\n' | wc -c)"
t backup-run-leaves-no-stage no "$([ -e "$STATE/backup/stage" ] && echo yes || echo no)"
t backup-status-file-is-world-readable 644 "$(stat -c %a "$STATE/backup/status.json")"
CLEARED="$(sentinel)"
t backup-success-clears-the-finding 1 "$(grep -c '^cleared	critical	backup:run	' <<<"$CLEARED")"
kill "$BG_PID" 2>/dev/null; wait "$BG_PID" 2>/dev/null; BG_PID=""

capture backup status
t backup-status-after-success-is-0 0 "$RC"
t backup-status-says-the-last-success 1 "$(grep -cE '^backup: last success [0-9T:-]+Z \(0h [0-9]+m ago\), snapshot [0-9a-f]{8}$' <<<"$OUT")"
capture backup status --json
t backup-status-json-has-no-findings 0 "$(jq '.findings | length' <<<"$OUT")"

# --- the restore drill ------------------------------------------------------------
DRILL="$TMP/drill"
: >"$TMP/restic-argv"
(umask 022; capture backup restore --to "$DRILL"; printf '%s\n' "$RC" >"$TMP/rc"; printf '%s\n' "$OUT" >"$TMP/out")
RC="$(cat "$TMP/rc")"; OUT="$(cat "$TMP/out")"
t backup-restore-is-0 0 "$RC"
t backup-restore-picks-this-hosts-latest 1 "$(grep -c "^restore latest --host $(hostname) --tag crew --target $DRILL$" "$TMP/restic-argv")"
t backup-restore-dir-is-0700 700 "$(stat -c %a "$DRILL")"
t backup-restore-databases-are-0600 600 "$(stat -c %a "$DRILL/fleets/alpha/store/fleet.sqlite")"
t backup-restore-verifies-alpha 1 "$(grep -c '^ok    fleets/alpha/store/fleet.sqlite: integrity ok, [0-9]* tables, [0-9]* rows as backed up; live has ' <<<"$OUT")"
t backup-restore-verifies-the-history 1 "$(grep -c '^ok    state/sched/history.sqlite: integrity ok, 1 tables, 33 rows as backed up; live has 33$' <<<"$OUT")"
t backup-restore-says-verified 1 "$(grep -c '^backup: verified' <<<"$OUT")"
t backup-restore-is-recorded true "$(status_field .restore.ok)"
# The drill's own checks, independent of crew's: integrity and row counts.
integrity=""
while IFS= read -r db; do
  integrity="$integrity$(count "$db" 'PRAGMA integrity_check')"
done < <(find "$DRILL" -name '*.sqlite' | sort)
t drill-every-restored-database-is-intact okokok "$integrity"
t drill-alpha-rows-match-live "$LIVE_ALPHA" "$(count "$DRILL/fleets/alpha/store/fleet.sqlite" 'SELECT COUNT(*) FROM duty_log')"
t drill-alpha-keeps-the-wal-rows 40 "$(count "$DRILL/fleets/alpha/store/fleet.sqlite" "SELECT COUNT(*) FROM duty_log WHERE box='w'")"
t drill-beta-rows-match-live "$(count "$FLEETS/beta/store/fleet.sqlite" 'SELECT COUNT(*) FROM duty_log')" "$(count "$DRILL/fleets/beta/store/fleet.sqlite" 'SELECT COUNT(*) FROM duty_log')"
t drill-history-rows-match-live 33 "$(count "$DRILL/state/sched/history.sqlite" 'SELECT COUNT(*) FROM passes')"
t drill-restores-the-definitions yes "$(cmp -s "$FLEETS/alpha/fleet.roster" "$DRILL/fleets/alpha/fleet.roster" && cmp -s "$FLEETS/beta/fleet.conf" "$DRILL/fleets/beta/fleet.conf" && echo yes)"
t drill-restores-plain-store-files yes "$([ -f "$DRILL/fleets/alpha/store/wake/o_r.digest" ] && echo yes)"
t drill-restores-host-conf "HOST_MAX_RUNNING=3" "$(cat "$DRILL/host/host.conf" 2>/dev/null)"
t drill-leaves-out-the-credential-pools 0 "$(find "$DRILL" -path '*credentials*' | grep -c . || true)"
t drill-leaves-out-the-engine-key 0 "$(find "$DRILL" \( -path '*/state/engine*' -o -name '*.pem' \) | grep -c . || true)"
t drill-has-no-wal-or-shm 0 "$(find "$DRILL" -name '*-wal' -o -name '*-shm' -o -name '*-journal' | grep -c . || true)"
t drill-has-no-backup-workdir no "$([ -e "$DRILL/state/backup" ] && echo yes || echo no)"
t drill-leaves-out-the-ticks-run-dirs no "$([ -e "$DRILL/state/sched/run.4242" ] && echo yes || echo no)"

# Verification catches a damaged restore: rows gone, then bytes broken.
py 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("DELETE FROM duty_log WHERE n < 5"); c.commit()' "$DRILL/fleets/beta/store/fleet.sqlite"
OUT="$(python3 "$ROOT/fleet-floor/server/floor/backup.py" verify --root "$DRILL")"; RC=$?
t verify-missing-rows-is-1 1 "$RC"
t verify-names-the-table 1 "$(grep -c '^FAIL  fleets/beta/store/fleet.sqlite: row counts differ from the backup in duty_log (7, restored 2)$' <<<"$OUT")"
python3 - "$DRILL/state/sched/history.sqlite" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
for i in range(len(b) // 2, len(b)):
    b[i] = 0xA5
open(p, "wb").write(bytes(b))
PY
OUT="$(python3 "$ROOT/fleet-floor/server/floor/backup.py" verify --root "$DRILL")"; RC=$?
t verify-broken-bytes-is-1 1 "$RC"
t verify-names-the-broken-database 1 "$(grep -c '^FAIL  state/sched/history.sqlite: ' <<<"$OUT")"
OUT="$(python3 "$ROOT/fleet-floor/server/floor/backup.py" verify --root "$TMP")"; RC=$?
t verify-not-a-backup-is-1 1 "$RC"

capture backup restore --to "$DRILL"
t backup-restore-into-a-non-empty-dir-is-1 1 "$RC"
# A dir another user owns (e.g. one pre-made at a guessable /var/tmp path) is
# refused even when empty. Any empty dir this account does not own will do.
FOREIGN=""
for d in /mnt /srv /media /opt /home/lost+found; do
  if [ -d "$d" ] && [ "$(stat -c %u "$d")" != "$(id -u)" ] && [ -z "$(ls -A "$d" 2>/dev/null)" ]; then FOREIGN="$d"; break; fi
done
if [ -n "$FOREIGN" ]; then
  capture backup restore --to "$FOREIGN"
  t backup-restore-into-a-foreign-dir-is-1 1 "$RC"
  t backup-restore-into-a-foreign-dir-says-whose 1 "$(grep -c "backup restore --to $FOREIGN: owned by uid" <<<"$OUT")"
else
  echo "cli-backup: no empty dir owned by another user here — the foreign-owner refusal is not exercised"
fi
# A symlink at --to is refused, with or without a trailing slash, whatever it
# points at; a dangling one never creates the dir it names (#990 review).
mkdir -p "$TMP/victim"; chmod 755 "$TMP/victim"; ln -s "$TMP/victim" "$TMP/link"
capture backup restore --to "$TMP/link"
t backup-restore-into-a-symlink-is-1 1 "$RC"
t backup-restore-into-a-symlink-says-so 1 "$(grep -c "backup restore --to $TMP/link: a symlink" <<<"$OUT")"
capture backup restore --to "$TMP/link/"
t backup-restore-into-a-symlink-slash-is-1 1 "$RC"
t backup-restore-symlink-target-untouched "755 0" "$(stat -c %a "$TMP/victim") $(find "$TMP/victim" -mindepth 1 | grep -c . || true)"
ln -s "$TMP/chosen-by-someone" "$TMP/dangling"
capture backup restore --to "$TMP/dangling"
t backup-restore-into-a-dangling-symlink-is-1 1 "$RC"
t backup-restore-dangling-symlink-creates-nothing no "$([ -e "$TMP/chosen-by-someone" ] && echo yes || echo no)"
capture backup restore --to "$TMP/no/such/parent"
t backup-restore-needs-the-parent-to-exist 1 "$(grep -c "$TMP/no/such does not exist" <<<"$OUT")"

# A '#' (or '?', '%') in the path does not cut verify's read-only URI short:
# no stray database is created beside it.
capture backup restore --to "$TMP/drill #2"
t backup-restore-into-a-hash-path-is-0 0 "$RC"
t backup-restore-hash-path-verifies 1 "$(grep -c '^ok    fleets/alpha/store/fleet.sqlite: integrity ok' <<<"$OUT")"
t backup-restore-hash-path-leaves-no-stray-file 0 "$(find "$TMP" -maxdepth 1 -name 'drill *' ! -name 'drill #2' | grep -c . || true)"

capture backup restore --to "$FLEETS/alpha/restored"
t backup-restore-into-the-live-data-is-2 2 "$RC"
t backup-restore-into-the-live-data-makes-nothing no "$([ -e "$FLEETS/alpha/restored" ] && echo yes || echo no)"

# A file or database that vanishes mid-walk is skipped, never a failed
# stage; a vanished database is never re-created empty in the live tree.
OUT="$(PYTHONPATH="$ROOT/fleet-floor/server" python3 - "$FLEETS" "$TMP/stage-vanish" <<'PY'
import os, shutil, sys
from floor import backup
real_copy2, real_copy_db = shutil.copy2, backup.copy_db
def copy2(p, q, **kw):
    if p.endswith("fleet.roster") and "/beta/" in p:
        raise FileNotFoundError(p)
    return real_copy2(p, q, **kw)
def copy_db(p, q):
    if "/beta/" in p:
        raise FileNotFoundError(p)
    return real_copy_db(p, q)
backup.shutil.copy2, backup.copy_db = copy2, copy_db
m = backup.stage(sys.argv[2], [("fleets", sys.argv[1])], [])
print(" ".join(sorted(m["skipped"])), len(m["databases"]))
gone = os.path.join(sys.argv[2], "never.sqlite")
try:
    real_copy_db(gone + ".src", gone)
except FileNotFoundError:
    print("missing-raised", os.path.exists(gone + ".src"))
PY
)"
t stage-skips-what-vanished "fleets/beta/fleet.roster fleets/beta/store/fleet.sqlite 1" "$(head -1 <<<"$OUT")"
t stage-never-creates-a-vanished-database "missing-raised False" "$(sed -n 2p <<<"$OUT")"
# ...and when it vanishes between the isfile check and the connect.
OUT="$(PYTHONPATH="$ROOT/fleet-floor/server" python3 - "$TMP/race" <<'PY'
import os, sys
from floor import backup
os.makedirs(sys.argv[1], exist_ok=True)
src, dst = os.path.join(sys.argv[1], "gone.sqlite"), os.path.join(sys.argv[1], "copy.sqlite")
backup.os.path.isfile = lambda p: True
try:
    backup.copy_db(src, dst)
    print("copied")
except FileNotFoundError:
    print("missing-raised", os.path.exists(src))
PY
)"
t stage-never-creates-a-database-that-vanished-after-the-check "missing-raised False" "$OUT"

# --- prune and check --------------------------------------------------------------
: >"$TMP/restic-argv"
capture backup prune
t backup-prune-is-0 0 "$RC"
t backup-prune-forgets-with-the-policy "forget --tag crew --group-by host,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 6|prune" "$(paste -sd'|' "$TMP/restic-argv")"
t backup-prune-is-recorded true "$(status_field .prune.ok)"
capture backup check
t backup-check-is-0 0 "$RC"
t backup-check-is-recorded true "$(status_field .check.ok)"
# A second run, then the real repository's snapshot list grows to two.
capture backup run
t backup-second-run-is-0 0 "$RC"
t backup-second-run-does-not-reinitialise 0 "$(grep -c 'initialised' <<<"$OUT" || true)"

# A replacement machine has another hostname. Its default restore finds no
# snapshot of its own and lists what the repository holds; --host names the
# old machine (#990 review).
FAKE_HOST=oldhost capture backup run
t backup-run-as-another-host-is-0 0 "$RC"
capture backup snapshots
t backup-snapshots-is-0 0 "$RC"
t backup-snapshots-lists-the-old-host 1 "$(grep -cE '^  [0-9a-f]{8}  [0-9-]+ [0-9:]+  oldhost$' <<<"$OUT")"
t backup-snapshots-lists-this-host 1 "$(grep -cE "^  [0-9a-f]{8}  [0-9-]+ [0-9:]+  $(hostname)$" <<<"$OUT" | sed 's/^[2-9]$/1/')"
FAKE_HOST=newhost capture backup restore --to "$TMP/new-1"
t backup-restore-on-a-new-host-is-1 1 "$RC"
t backup-restore-on-a-new-host-names-it 1 "$(grep -c "^backup: no snapshot of host 'newhost' restored" <<<"$OUT")"
t backup-restore-on-a-new-host-lists-the-old 1 "$(grep -cE '^  [0-9a-f]{8}  .*  oldhost$' <<<"$OUT")"
t backup-restore-on-a-new-host-says-host-flag 1 "$(grep -c 'with --host <name>' <<<"$OUT")"
: >"$TMP/restic-argv"
FAKE_HOST=newhost capture backup restore --to "$TMP/new-2" --host oldhost
t backup-restore-host-flag-is-0 0 "$RC"
t backup-restore-host-flag-picks-that-host 1 "$(grep -c "^restore latest --host oldhost --tag crew --target $TMP/new-2$" "$TMP/restic-argv")"
t backup-restore-host-flag-verifies 1 "$(grep -c '^backup: verified' <<<"$OUT")"

# --- the release drill's snapshots never mix with the host's (#991) -----------------
# CREW_BACKUP_DRILL=1 tags them crew-drill under the host crew-drill-<hostname>:
# the real verbs select --tag crew, so a real forget, restore or listing never
# picks one, and the drill's forget touches only its own. Its own state dir,
# as the drill leg's scratch host has.
DSTATE="$TMP/drill-state"
# Drill mode on its own is refused: backup.drill, beside backup.env, must name
# its repository, so a stale CREW_BACKUP_DRILL in a root shell cannot turn the
# host's real backup into a drill one (#991 review).
: >"$TMP/restic-argv"
CREW_BACKUP_DRILL=1 capture backup run
t backup-drill-without-a-marker-is-1 1 "$RC"
t backup-drill-without-a-marker-says-so 1 "$(grep -c "refused: drill mode (CREW_BACKUP_DRILL=1) needs $ETC/backup.drill naming the drill repository; unset CREW_BACKUP_DRILL for a real backup" <<<"$OUT")"
t backup-drill-without-a-marker-calls-no-restic 0 "$(grep -c . "$TMP/restic-argv" || true)"
t backup-drill-without-a-marker-records-the-failure false "$(status_field .run.ok)"
# ...as the host's own (tag crew), never as a drill record, so it alerts.
t backup-drill-refusal-keeps-the-crew-tag crew "$(status_field .run.tag)"
t backup-drill-refusal-is-no-drill-record null "$(status_field .drill)"
t backup-drill-refusal-opens-the-run-finding 1 "$(python3 "$ROOT/fleet-floor/server/floor/backup.py" status --state "$STATE" --json | jq '[.findings[] | select(.subject == "run")] | length')"
printf 'local:/elsewhere-drill\n' >"$ETC/backup.drill"; chmod 644 "$ETC/backup.drill"
CREW_BACKUP_DRILL=1 CREW_HOST_STATE_DIR="$TMP/refused-state" capture backup run
t backup-drill-marker-for-another-repository-is-refused 1 "$(grep -c "refused: drill mode: $ETC/backup.drill does not name the repository $ETC/backup.env sets" <<<"$OUT")"
printf '  %s  \n' "$TMP/repo" >"$ETC/backup.drill"; chmod 664 "$ETC/backup.drill"
CREW_BACKUP_DRILL=1 CREW_HOST_STATE_DIR="$TMP/refused-state" capture backup run
t backup-drill-marker-others-can-write-is-refused 1 "$(grep -c "refused: drill mode: $ETC/backup.drill is mode 664: only its owner may write it" <<<"$OUT")"
t backup-drill-refusals-call-no-restic 0 "$(grep -c . "$TMP/restic-argv" || true)"
t backup-drill-refusals-are-the-hosts-own-records crew "$(jq -r .run.tag "$TMP/refused-state/backup/status.json")"
chmod 644 "$ETC/backup.drill"
# The real run after the refusals, so the host's status reads as it did.
capture backup run
t backup-run-records-its-tag crew "$(status_field .run.tag)"
: >"$TMP/restic-argv"
CREW_BACKUP_DRILL=1 CREW_HOST_STATE_DIR="$DSTATE" capture backup run
t backup-drill-run-is-0 0 "$RC"
t backup-drill-run-says-drill-mode 1 "$(grep -c "^backup: DRILL MODE — snapshots tagged crew-drill under the host crew-drill-$(hostname) ($ETC/backup.drill)$" <<<"$OUT")"
t backup-drill-run-records-its-tag crew-drill "$(jq -r .drill.run.tag "$DSTATE/backup/status.json")"
t backup-drill-run-is-kept-apart null "$(jq -r .run "$DSTATE/backup/status.json")"
t backup-drill-run-sets-no-last-success null "$(jq -r .last_success "$DSTATE/backup/status.json")"
# A host with drill records alone has no finding (it ran no backup of its own).
t backup-drill-only-state-has-no-finding 0 "$(python3 "$ROOT/fleet-floor/server/floor/backup.py" status --state "$DSTATE" --json | jq '.findings | length')"
t backup-drill-run-tags-crew-drill-under-its-own-host 1 \
  "$(grep -c "^backup --tag crew-drill --host crew-drill-$(hostname) --json \.$" "$TMP/restic-argv")"
DRILL_SNAP="$(sed -nE 's/^backup: snapshot ([0-9a-f]{8}) — .*/\1/p' <<<"$OUT")"
capture backup snapshots
t backup-drill-snapshot-is-not-in-the-real-listing 0 "$(grep -c "crew-drill-" <<<"$OUT" || true)"
t backup-drill-snapshot-is-not-in-the-real-listing-by-id 0 "$(grep -c "^  $DRILL_SNAP " <<<"$OUT" || true)"
CREW_BACKUP_DRILL=1 CREW_HOST_STATE_DIR="$DSTATE" capture backup snapshots
t backup-drill-listing-is-the-drills-own 1 "$(grep -cE "^  $DRILL_SNAP  [0-9-]+ [0-9:]+  crew-drill-$(hostname)$" <<<"$OUT")"
t backup-drill-listing-holds-no-real-snapshot 0 "$(grep -cE "  $(hostname)$" <<<"$OUT" || true)"
# The host's own default restore, right after a drill run, takes the host's
# latest real snapshot: never the drill's.
: >"$TMP/restic-argv"
capture backup restore --to "$TMP/after-drill"
t backup-real-restore-after-a-drill-is-0 0 "$RC"
t backup-real-restore-after-a-drill-selects-crew 1 "$(grep -c "^restore latest --host $(hostname) --tag crew --target $TMP/after-drill$" "$TMP/restic-argv")"
t backup-real-restore-after-a-drill-is-not-the-drills 0 "$(grep -c "restored snapshot $DRILL_SNAP" <<<"$OUT" || true)"
: >"$TMP/restic-argv"
CREW_BACKUP_DRILL=1 CREW_HOST_STATE_DIR="$DSTATE" capture backup restore --to "$TMP/drill-restore" --snapshot "$DRILL_SNAP"
t backup-drill-restore-of-its-snapshot-is-0 0 "$RC"
t backup-drill-restore-names-crew-drill 1 "$(grep -c "^restore $DRILL_SNAP --tag crew-drill --target $TMP/drill-restore$" "$TMP/restic-argv")"
: >"$TMP/restic-argv"
CREW_BACKUP_DRILL=1 CREW_HOST_STATE_DIR="$DSTATE" capture backup prune
t backup-drill-prune-forgets-only-drill-snapshots "forget --tag crew-drill --group-by host,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 6|prune" "$(paste -sd'|' "$TMP/restic-argv")"
t backup-drill-leaves-the-hosts-status-alone 0 "$(grep -c "$DRILL_SNAP" "$STATE/backup/status.json" || true)"
# A drill record can never silence a real host's stale alert (#991 review):
# a host whose last real success is two days old stays stale after drill
# records land in its own status, and its last success does not move.
SSTATE="$TMP/stale-state"; mkdir -p "$SSTATE/backup"
printf '{"first_success":"2026-12-01T03:32:00Z","last_success":"2026-12-01T03:32:00Z","run":{"at":"2026-12-01T03:32:00Z","ok":true,"error":"","tag":"crew"}}\n' >"$SSTATE/backup/status.json"
for op in run restore prune check; do
  python3 "$ROOT/fleet-floor/server/floor/backup.py" record --state "$SSTATE" --op "$op" --ok 1 --snapshot abcdef12 --tag crew-drill
done
t backup-drill-records-do-not-silence-stale 1 "$(python3 "$ROOT/fleet-floor/server/floor/backup.py" status --state "$SSTATE" --json | jq '[.findings[] | select(.subject == "stale")] | length')"
t backup-drill-records-leave-last-success 2026-12-01T03:32:00Z "$(jq -r .last_success "$SSTATE/backup/status.json")"
t backup-drill-records-leave-the-run-record crew "$(jq -r .run.tag "$SSTATE/backup/status.json")"
t backup-drill-records-are-kept-under-drill "true true true true" "$(jq -r '.drill | [.run.ok, .restore.ok, .prune.ok, .check.ok] | map(tostring) | join(" ")' "$SSTATE/backup/status.json")"
OUT="$(python3 "$ROOT/fleet-floor/server/floor/backup.py" status --state "$SSTATE")"
t backup-drill-records-are-listed-apart 1 "$(grep -c '^  drill run      ok      .* (crew-drill; not this host.s backups)$' <<<"$OUT")"
# restic's plain-text warnings on stderr ride in the same output as its JSON:
# a run still records its snapshot, and snapshots still lists (#990 review).
STUB_NOISE=1 capture backup run
t backup-run-with-a-stderr-warning-is-0 0 "$RC"
t backup-run-with-a-stderr-warning-names-the-snapshot 1 "$(grep -cE '^backup: snapshot [0-9a-f]{8} — ' <<<"$OUT")"
t backup-run-with-a-stderr-warning-records-it "$(sed -nE 's/^backup: snapshot ([0-9a-f]{8}) — .*/\1/p' <<<"$OUT")" "$(status_field .last_snapshot | cut -c1-8)"
STUB_NOISE=1 capture backup snapshots
t backup-snapshots-with-a-stderr-warning-lists 1 "$(grep -cE '^  [0-9a-f]{8}  .*  oldhost$' <<<"$OUT")"
# A repository that can neither restore nor list (down, a bad password) is a
# RECORDED failed restore, not an exit before the record (#990 review).
t backup-restore-before-unreachable-was-ok true "$(status_field .restore.ok)"
LOGGED="$(grep -c 'restore FAILED: restic restore failed' "$STATE/backup/backup.log")"
STUB_FAIL="restore snapshots" capture backup restore --to "$TMP/unreachable"
t backup-restore-unreachable-is-1 1 "$RC"
t backup-restore-unreachable-says-snapshots-failed 1 "$(grep -c '^  (restic snapshots failed: ' <<<"$OUT")"
t backup-restore-unreachable-is-recorded false "$(status_field .restore.ok)"
t backup-restore-unreachable-is-logged $((LOGGED + 1)) "$(grep -c 'restore FAILED: restic restore failed' "$STATE/backup/backup.log")"

# --- failures alert, and secrets never show ----------------------------------------
STUB_FAIL=check capture backup check
t backup-failed-check-is-1 1 "$RC"
t backup-failed-check-masks-the-secret 1 "$(grep -c 'refused for access key \*\*\*' <<<"$OUT")"
OPENED="$(sentinel)"
t backup-failed-check-opens-a-finding 1 "$(grep -c '^opened	critical	backup:check		restic check of the backup repository failed' <<<"$OPENED")"
capture backup status
t backup-status-with-a-failed-check-is-1 1 "$RC"
t backup-status-shows-the-alert 1 "$(grep -c '^ALERT critical backup:check — ' <<<"$OUT")"
STUB_FAIL=prune capture backup prune
t backup-failed-prune-is-1 1 "$RC"
t backup-failed-prune-is-a-warn-for-a-human 1 "$(sentinel | grep -c '^opened	warn	backup:prune	')"
t backup-prune-finding-needs-a-human true "$(jq -r '."backup:prune".needs_human' "$STATE/sentinel/findings.json")"
STUB_FAIL=backup capture backup run
t backup-failed-run-is-1 1 "$RC"
t backup-failed-run-keeps-the-last-success true "$([ -n "$(status_field .last_success)" ] && echo true)"
t backup-failed-run-opens-a-finding 1 "$(sentinel | grep -c '^opened	critical	backup:run		the host backup failed at ')"
capture backup check; capture backup prune; capture backup run
sentinel >/dev/null
t backup-recovery-clears-every-finding 0 "$(jq '[keys[] | select(startswith("backup:"))] | length' "$STATE/sentinel/findings.json")"

# Stale: the last success 30 h ago, the last run not failed.
jq --arg t "$(date -u -d '-30 hours' +%Y-%m-%dT%H:%M:%SZ)" '.last_success = $t | .run.at = $t' \
  "$STATE/backup/status.json" >"$TMP/st.json" && mv "$TMP/st.json" "$STATE/backup/status.json"
t backup-stale-opens-a-finding 1 "$(sentinel | grep -c '^opened	critical	backup:stale		no host backup in 26 h: the last success was ')"
capture backup status
t backup-status-when-stale-is-1 1 "$RC"

# A weekly job that never runs — a lock-skipped one records nothing — is
# flagged after 8 days, once backups have existed that long (#990 review).
jq --arg old "$(date -u -d '-10 days' +%Y-%m-%dT%H:%M:%SZ)" --arg c "$(date -u -d '-9 days' +%Y-%m-%dT%H:%M:%SZ)" \
   --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
   '.first_success = $old | .last_success = $now | .run.at = $now | .check.at = $c | .prune.at = $now' \
  "$STATE/backup/status.json" >"$TMP/st.json" && mv "$TMP/st.json" "$STATE/backup/status.json"
OPENED="$(sentinel)"
t backup-weekly-check-not-run-opens-a-warning 1 "$(grep -c '^opened	warn	backup:check-stale		the weekly backup check has not run in 8 days' <<<"$OPENED")"
t backup-weekly-prune-recent-opens-nothing 0 "$(grep -c 'backup:prune-stale' <<<"$OPENED" || true)"
t backup-stale-clears-on-a-success 1 "$(grep -c '^cleared	critical	backup:stale' <<<"$OPENED")"
jq --arg old "$(date -u -d '-2 days' +%Y-%m-%dT%H:%M:%SZ)" 'del(.check) | .first_success = $old' \
  "$STATE/backup/status.json" >"$TMP/st.json" && mv "$TMP/st.json" "$STATE/backup/status.json"
t backup-weekly-young-backups-are-not-flagged 0 "$(sentinel | grep -c '^opened.*-stale' || true)"

SECRET_SEEN=0
for f in "$TMP/restic-argv" "$STATE/backup/status.json" "$STATE/backup/backup.log" "$STATE/sentinel/findings.json" "$STATE/sentinel/log.jsonl"; do
  grep -qF -e "$SECRET" -e "$KEYID" "$f" 2>/dev/null && SECRET_SEEN=$((SECRET_SEEN + 1))
done
grep -qF -e "$SECRET" -e "$KEYID" <<<"$ALL_OUT" && SECRET_SEEN=$((SECRET_SEEN + 1))
t backup-no-secret-in-argv-output-log-or-status 0 "$SECRET_SEEN"

# --- one at a time; root's on a service host ----------------------------------------
exec {LOCKFD}>>"$STATE/backup/.lock"; flock -n "$LOCKFD"
BEFORE="$(cat "$STATE/backup/status.json")"
capture backup run
t backup-busy-is-4 4 "$RC"
t backup-busy-says-skipped 1 "$(grep -c '^backup: SKIPPED — another crew backup is running' <<<"$OUT")"
t backup-busy-records-nothing yes "$([ "$BEFORE" = "$(cat "$STATE/backup/status.json")" ] && echo yes)"
exec {LOCKFD}>&-
mkdir -p "$TMP/etc-svc"; printf 'CREW_DATA_DIR=%s\n' "$TMP/data" >"$TMP/etc-svc/service.conf"
if [ "$(id -u)" -ne 0 ]; then
  OUT="$(CREW_ETC_DIR="$TMP/etc-svc" PATH="$BIN:$PATH" bash "$CLI" backup run 2>&1)"; RC=$?
  t backup-service-host-run-needs-root 1 "$(grep -c 'crew backup run runs as root (sudo crew backup run)' <<<"$OUT")"
  OUT="$(CREW_ETC_DIR="$TMP/etc-svc" PATH="$BIN:$PATH" bash "$CLI" backup status 2>&1)"; RC=$?
  t backup-service-host-status-needs-no-root 1 "$(grep -c '^backup: last success' <<<"$OUT")"
fi

suite_finish
