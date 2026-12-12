#!/usr/bin/env bash
# drill/rehearsal-backup.sh — the `backup` leg (#991), on a real drill host,
# against a real bucket.
#
# shared/test/cli-backup.sh drills backup and restore against a local restic
# repository. This leg drills the same verbs against the DRILL BUCKET the
# operator configured in /etc/crew/backup.env on the drill host, as root, in
# the order an operator runs them:
#
#   sudo crew backup run        a snapshot of a scratch host to the bucket;
#   sudo crew backup restore --to "$(sudo mktemp -d /var/tmp/crew-restore.XXXXXX)" --snapshot <that one>
#                               restored and verified: every database `ok`,
#                               integrity ok, and the row counts it was backed
#                               up with (the counts this leg seeded);
#   sudo crew backup prune      the retention policy, on the drill's snapshots;
#   sudo crew backup check      restic check of the bucket;
#
# then reads the scratch host's own record of the four (`crew backup status
# --json`). The host it backs up is SCRATCH — a fleet store and a scheduler
# history the leg seeds with known rows under a root-owned mktemp dir, with an
# empty etc dir, so no real crew service on the host is read or written. Only
# the credentials are the host's: CREW_BACKUP_ENV points crew at backup.env.
#
# Every crew call runs with CREW_BACKUP_DRILL=1: the snapshot is tagged
# crew-drill under the host crew-drill-<hostname>, so the host's real forget,
# restore and listing (all --tag crew) never select it, and this leg's prune
# forgets only drill snapshots (shared/lib/host/backup.sh).
#
# Needs: passwordless sudo (`sudo -n`), restic on root's PATH, and two files:
#   /etc/crew/backup.env    the drill bucket's configuration, read by crew's
#                           own parser (backup_load_env), so the repository
#                           this leg checks is the one crew will use;
#   /etc/crew/backup.drill  root's, writable by root alone, whose one line is
#                           exactly that RESTIC_REPOSITORY: the operator's
#                           positive statement that it is a drill repository.
#                           crew itself checks it (backup_drill_check): drill
#                           mode is refused without it.
# and the repository's bucket (s3) or directory (local) must have `drill` as
# a word of its name (crew-drill-backups, drill.crew; not nodrill-prod, not
# an endpoint host or a path below the bucket). The host must run no crew
# service (no service.conf beside backup.env): its timers would back up to
# the same bucket while the drill prunes it. Without one of them the leg's
# reading is a `skip` naming it, and the round reads INCOMPLETE. The
# repository URL is never printed: every line the leg prints or records has
# it, its host-and-path, its bucket and its endpoint host masked as
# <repository>. Verdicts go to REHEARSAL_BACKUP_STATUS.
#
# REHEARSAL_BACKUP_ENV, REHEARSAL_BACKUP_TMPDIR and REHEARSAL_BACKUP_CLI
# (default /etc/crew/backup.env, /var/tmp and the tree's cli/crew) are the
# offline suite's knobs (shared/test/drill-backup.sh).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="${REHEARSAL_BACKUP_CLI:-$ROOT/cli/crew}"
ENV_FILE="${REHEARSAL_BACKUP_ENV:-/etc/crew/backup.env}"
TMPBASE="${REHEARSAL_BACKUP_TMPDIR:-/var/tmp}"
VERDICTS=""
# The strings no printed or recorded line may carry (filled once the
# repository is read): the URL, its host-and-path, its bucket.
declare -a MASKS=()
mask() {
  local line m
  while IFS= read -r line || [ -n "$line" ]; do
    for m in ${MASKS[@]+"${MASKS[@]}"}; do line="${line//"$m"/<repository>}"; done
    printf '%s\n' "$line"
  done
}
say() { printf '%s\n' "$1" | mask; }
ok()   { echo "ok   $1"; VERDICTS="$VERDICTS"$'\n'"ok $1"; }
fail() { local d; d="$(say "${2:-}")"; echo "FAIL $1${d:+  — $d}"; VERDICTS="$VERDICTS"$'\n'"FAIL $1${d:+ — $d}"; }
skip() { local d; d="$(say "${2:-}")"; echo "skip $1${d:+  — $d}"; VERDICTS="$VERDICTS"$'\n'"skip $1${d:+ — $d}"; }
t() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected [$2] got [$3]"; fi; }
TMP="$(mktemp -d)"
WORK="" RESTORE=""
# shellcheck disable=SC2317  # invoked by the EXIT trap
cleanup() {
  local rc=$?
  [ -z "$WORK" ] || sudo -n rm -rf -- "$WORK" 2>/dev/null || true
  [ -z "$RESTORE" ] || sudo -n rm -rf -- "$RESTORE" 2>/dev/null || true
  [ -z "$WORK$RESTORE" ] || echo "teardown: the scratch host and the restore removed (the drill's snapshot stays in the bucket until the drill's own prune forgets it)"
  rm -rf -- "$TMP"
  [ -z "${REHEARSAL_BACKUP_STATUS:-}" ] || printf '%s\n' "$VERDICTS" >>"$REHEARSAL_BACKUP_STATUS"
  trap - EXIT
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# acrew VERB… — crew as root, on the scratch host, with the host's
# credentials, in drill mode.
acrew() {
  sudo -n env CREW_ETC_DIR="$WORK/etc" CREW_DATA_DIR="$WORK/data" CREW_FLEETS_DIR="$WORK/data/fleets" \
    CREW_HOST_STATE_DIR="$WORK/data/state" CREW_HOST_CONF="$WORK/data/host.conf" \
    CREW_BACKUP_ENV="$ENV_FILE" CREW_BACKUP_DRILL=1 "$CLI" backup "$@" </dev/null
}
# repo_bucket REPOSITORY — the bucket of an s3 repository, the directory of a
# local one; nothing for any other backend.
repo_bucket() {
  local r="$1"
  case "$r" in
    s3:*)
      r="${r#s3:}"; r="${r#https://}"; r="${r#http://}"
      case "$r" in */*) ;; *) return 0 ;; esac
      r="${r#*/}"; printf '%s\n' "${r%%/*}" ;;
    local:*|/*)
      r="${r#local:}"; while [ "${r%/}" != "$r" ]; do r="${r%/}"; done
      printf '%s\n' "${r##*/}" ;;
  esac
}

echo "== backup — run, restore and verify, prune and check against the drill bucket (#991)"
# --- what the leg needs ------------------------------------------------------------
if ! sudo -n true 2>/dev/null; then skip "backup: the leg ran" "needs passwordless sudo on the drill host (sudo -n)"; exit 0; fi
if ! sudo -n test -f "$ENV_FILE"; then
  skip "backup: the leg ran" "needs the drill bucket's credentials in $ENV_FILE (the PR's operator steps)"; exit 0
fi
if ! sudo -n sh -c 'command -v restic' >/dev/null 2>&1; then
  skip "backup: the leg ran" "needs restic on the drill host (apt-get install restic)"; exit 0
fi
# A crew service here would back up to this bucket on its own timers while the
# drill prunes it: the drill host runs none.
if sudo -n test -e "$(dirname -- "$ENV_FILE")/service.conf"; then
  skip "backup: the leg ran" "this host runs a crew service ($(dirname -- "$ENV_FILE")/service.conf): its backups use this backup.env; drill on a host without one"; exit 0
fi
# The repository exactly as crew reads it, in drill mode: crew's own parser
# and crew's own check of the backup.drill marker, as root.
if ! REPO="$(sudo -n env CREW_BACKUP_ENV="$ENV_FILE" CREW_BACKUP_DRILL=1 bash -c \
    '. "$1" || exit 1; why="$(backup_load_env)" || { printf "%s\n" "$why"; exit 1; }; backup_load_env >/dev/null; printf "%s\n" "${BACKUP_ENV[RESTIC_REPOSITORY]}"' \
    _ "$ROOT/shared/lib/host/backup.sh" 2>&1)"; then
  skip "backup: the leg ran" "crew refuses the drill configuration: $(tail -n 1 <<<"$REPO")"; exit 0
fi
BUCKET="$(repo_bucket "$REPO")"
MASKS=("$REPO" "${REPO#*:}")
case "$REPO" in s3:http*://*) MASKS+=("${REPO#*://}") ;; esac
[ -z "$BUCKET" ] || MASKS+=("$BUCKET")
case "$REPO" in
  s3:*) endpoint="${REPO#s3:}"; endpoint="${endpoint#https://}"; endpoint="${endpoint#http://}"; endpoint="${endpoint%%/*}"
        # The endpoint as written (host:port) and its bare host, which a DNS
        # or TLS error prints alone.
        for e in "$endpoint" "${endpoint%%:*}"; do [ "${#e}" -lt 4 ] || MASKS+=("$e"); done ;;
esac
# Longest first, so a string is masked whole before any part of it is (a
# bucket that is a prefix of the endpoint host would otherwise leave the
# rest of the host showing). Duplicates dropped.
mapfile -t MASKS < <(printf '%s\n' "${MASKS[@]}" | awk 'length($0) { print length($0) "\t" $0 }' | sort -t "$(printf '\t')" -k1,1nr | cut -f2- | awk '!seen[$0]++')
if ! [[ "$BUCKET" =~ (^|[-_.])drill([-_.]|$) ]]; then
  skip "backup: the leg ran" "the repository's bucket has no 'drill' in its name (an s3 bucket or a local directory, e.g. crew-drill-backups): a real repository is never drilled"; exit 0
fi

# --- the scratch host: one fleet store and the scheduler history, known rows -----------
WORK="$(sudo -n mktemp -d "$TMPBASE/crew-drill-backup.XXXXXX")" \
  || { fail "backup: the scratch host is made" "sudo mktemp -d in $TMPBASE failed"; exit 0; }
# The redirect is this shell's on purpose: the seed's log is the leg's own scratch file.
# shellcheck disable=SC2024
if ! sudo -n python3 - "$WORK" "$ROOT/examples" >"$TMP/seed.out" 2>&1 <<'PY'
import os, shutil, sqlite3, sys
work, examples = sys.argv[1], sys.argv[2]
fleet = os.path.join(work, "data", "fleets", "drill")
os.makedirs(os.path.join(fleet, "store"))
os.makedirs(os.path.join(work, "data", "state", "sched"))
os.makedirs(os.path.join(work, "etc"))
for f in ("fleet.conf", "repos.txt"):
    shutil.copy(os.path.join(examples, f), fleet)
db = sqlite3.connect(os.path.join(fleet, "store", "fleet.sqlite"))
db.execute("PRAGMA journal_mode=WAL")
db.execute("CREATE TABLE events (id INTEGER PRIMARY KEY, body TEXT)")
db.execute("CREATE TABLE messages (id INTEGER PRIMARY KEY, body TEXT)")
db.executemany("INSERT INTO events (body) VALUES (?)", [("event %d" % i,) for i in range(120)])
db.executemany("INSERT INTO messages (body) VALUES (?)", [("message %d" % i,) for i in range(7)])
db.commit(); db.close()
db = sqlite3.connect(os.path.join(work, "data", "state", "sched", "history.sqlite"))
db.execute("CREATE TABLE runs (id INTEGER PRIMARY KEY, verb TEXT)")
db.executemany("INSERT INTO runs (verb) VALUES (?)", [("tick",)] * 30)
db.commit(); db.close()
PY
then
  fail "backup: the scratch host is made" "$(tail -n 1 "$TMP/seed.out")"; exit 0
fi
# What the restore must hand back, database by database: tables and rows.
EXPECT=$'fleets/drill/store/fleet.sqlite 2 127\nstate/sched/history.sqlite 1 30'

# --- run ---------------------------------------------------------------------------------------
acrew run >"$TMP/run.out" 2>&1
RC=$?
t "backup: run exits 0" 0 "$RC"
if [ "$RC" -ne 0 ] || ! grep -qE '^backup: snapshot [0-9a-f]{8} — ' "$TMP/run.out"; then
  fail "backup: run snapshots the scratch host to the drill bucket" "$(tail -n 1 "$TMP/run.out")"
  # Every reading below stands on the snapshot: print what run said, and stop.
  sed 's/^/  run: /' "$TMP/run.out" | mask
  exit 0
fi
SNAP="$(sed -nE 's/^backup: snapshot ([0-9a-f]{8}) — .*/\1/p' "$TMP/run.out" | tail -n 1)"
ok "backup: run snapshots the scratch host to the drill bucket ($SNAP)"

# --- restore, and its verification lines graded ---------------------------------------------------
# The dir is root's: restore refuses one another user owns. The snapshot is
# the one this run made, by id: never whichever is latest in the bucket.
RESTORE="$(sudo -n mktemp -d "$TMPBASE/crew-restore.XXXXXX")" \
  || { fail "backup: the restore dir is made" "sudo mktemp -d in $TMPBASE failed"; exit 0; }
acrew restore --to "$RESTORE" --snapshot "$SNAP" >"$TMP/restore.out" 2>&1
RC=$?
t "backup: restore exits 0" 0 "$RC"
t "backup: restore restored the snapshot run made" 1 "$(grep -c "^backup: restored snapshot $SNAP into " "$TMP/restore.out")"
[ "$RC" -eq 0 ] || sed 's/^/  restore: /' "$TMP/restore.out" | mask
t "backup: restore names no FAIL line" 0 "$(grep -c '^FAIL' "$TMP/restore.out")"
GOT="$(sed -nE 's/^ok +([^:]+): integrity ok, ([0-9]+) tables, ([0-9]+) rows as backed up.*/\1 \2 \3/p' "$TMP/restore.out" | sort)"
t "backup: every database restored reads ok" "$(cut -d' ' -f1 <<<"$EXPECT" | paste -sd' ' -)" \
  "$(sed -nE 's/^ok +([^:]+): .*/\1/p' "$TMP/restore.out" | sort | paste -sd' ' -)"
t "backup: ...each passes integrity_check" "$(grep -c . <<<"$EXPECT")" "$(grep -c . <<<"$GOT")"
t "backup: ...with the tables and rows it was backed up with" "$EXPECT" "$GOT"
t "backup: restore says the tree verified" 1 \
  "$(grep -cx 'backup: verified — every database passes integrity_check and holds the rows it was backed up with' "$TMP/restore.out")"

# --- prune and check ----------------------------------------------------------------------------
acrew prune >"$TMP/prune.out" 2>&1
RC=$?
t "backup: prune exits 0" 0 "$RC"
[ "$RC" -eq 0 ] || sed 's/^/  prune: /' "$TMP/prune.out" | mask
t "backup: prune applies the retention policy" 1 \
  "$(grep -cx 'backup: pruned — keeping 7 daily, 4 weekly, 6 monthly' "$TMP/prune.out")"
acrew check >"$TMP/check.out" 2>&1
RC=$?
t "backup: check exits 0" 0 "$RC"
[ "$RC" -eq 0 ] || sed 's/^/  check: /' "$TMP/check.out" | mask
t "backup: the drill bucket checks clean" 1 "$(grep -cx 'backup: the repository checks clean' "$TMP/check.out")"

# --- the scratch host's own record of the four --------------------------------------------------------------
acrew status --json >"$TMP/status.json" 2>/dev/null
t "backup: status records run, restore, prune and check ok" "true true true true" \
  "$(jq -r '.status.drill | [.run.ok, .restore.ok, .prune.ok, .check.ok] | map(tostring) | join(" ")' "$TMP/status.json" 2>/dev/null)"
t "backup: ...and the sentinel would open no backup finding" 0 \
  "$(jq -r '.findings | length' "$TMP/status.json" 2>/dev/null)"
exit 0
