#!/usr/bin/env bash
# shared/test/drill-backup.sh — the `backup` drill leg (#991), offline.
#
# drill/rehearsal-backup.sh is driven with the real cli/crew against stubs that
# log every call: sudo (passwordless unless SUDO_RC says otherwise; runs the
# command as this user, so crew's ownership checks hold for the fixture's
# backup.env and its backup.drill marker) and restic (snapshots as directory
# copies under a local "bucket" or under STUB_S3_ROOT for an s3 one, told to
# fail or damage by env; any other repository it refuses, so a guard that
# lets one through fails here and never writes into the checkout). The leg
# runs from $TMP for the same reason.
# The grading cases swap cli/crew for a fake that prints the lines a case
# needs. No real host, no real bucket, no root. Each case reads the leg's
# verdict lines, what it asked restic for, and what it left behind.
set -uo pipefail
# CREW_TEST_RESTIC=real (CI, #991): no restic on PATH fails at once, as in cli-backup.
if [ "${CREW_TEST_RESTIC:-}" = real ] && ! command -v restic >/dev/null 2>&1; then
  echo "drill-backup: FAIL — CREW_TEST_RESTIC=real but no restic on PATH; the stub is no substitute (#991)" >&2
  exit 1
fi
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
unset CREW_BACKUP_ENV CREW_FLEET
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
LEG="$ROOT/drill/rehearsal-backup.sh"
SECRET="sekrit-Zx81Qw"

BIN="$TMP/bin"; mkdir -p "$BIN"
export LOG="$TMP/calls"
cat >"$BIN/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >>"$LOG"
[ "${1:-}" = -n ] && shift
[ "${1:-}" = true ] && exit "${SUDO_RC:-0}"
[ "${SUDO_RC:-0}" -eq 0 ] || { echo "sudo: a password is required" >&2; exit 1; }
# NO_RESTIC: root's PATH has no restic (this suite's own PATH may well have one).
[ -z "${NO_RESTIC:-}" ] || [ "$*" != "sh -c command -v restic" ] || exit 1
exec "$@"
EOF
cat >"$BIN/restic" <<'EOF'
#!/usr/bin/env bash
# A stub restic: snapshots are directory copies under $RESTIC_REPOSITORY's path.
set -u
echo "restic $*" >>"$LOG"
# Only an absolute local path, or an s3 URL kept under STUB_S3_ROOT: never a
# path relative to wherever the stub happens to run.
case "$RESTIC_REPOSITORY" in
  local:/*) repo="${RESTIC_REPOSITORY#local:}" ;;
  s3:https://*) [ -n "${STUB_S3_ROOT:-}" ] || { echo "stub restic: no STUB_S3_ROOT" >&2; exit 1; }
                repo="$STUB_S3_ROOT/${RESTIC_REPOSITORY#s3:https://}" ;;
  *) echo "stub restic: refuses repository $RESTIC_REPOSITORY: not an absolute local path" >&2; exit 1 ;;
esac
case "$repo" in /*) ;; *) echo "stub restic: refuses a relative repository" >&2; exit 1 ;; esac
[ -r "${RESTIC_PASSWORD_FILE:-/nonexistent}" ] || { echo "Fatal: no password" >&2; exit 1; }
sub="$1"; shift
# A refusal names the repository the ways restic and S3 do: the URL, the
# https URL of an object, the host-and-path, and the virtual-hosted bucket.
case " ${STUB_FAIL:-} " in *" $sub "*)
  hp="${RESTIC_REPOSITORY#s3:https://}"; h="${hp%%/*}"; b="${hp#*/}"; b="${b%%/*}"
  case "$RESTIC_REPOSITORY" in
    s3:*) echo "Fatal: $sub refused at $RESTIC_REPOSITORY: Head \"https://$hp/config\": 403 Forbidden; via $hp; bucket $b.$h; lookup ${h%%:*}; key ${AWS_SECRET_ACCESS_KEY:-}" >&2 ;;
    *) echo "Fatal: $sub refused at $RESTIC_REPOSITORY for key ${AWS_SECRET_ACCESS_KEY:-}" >&2 ;;
  esac
  exit 1 ;;
esac
case "$sub" in
  cat) [ -f "$repo/config" ] || { echo "Fatal: repository does not exist" >&2; exit 10; } ;;
  init) mkdir -p "$repo/snapshots" && echo stub >"$repo/config" && echo "created restic repository" ;;
  backup)
    id="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    d="$repo/snapshots/$(printf '%04d' "$(find "$repo/snapshots" -mindepth 1 -maxdepth 1 -type d | wc -l)")-$id"
    mkdir -p "$d" && cp -a . "$d/"
    printf '{"message_type":"summary","snapshot_id":"%s"}\n' "$id" ;;
  restore)
    snap="$1"; shift; target=""
    while [ "$#" -gt 0 ]; do case "$1" in --target) target="$2"; shift 2 ;; *) shift ;; esac; done
    if [ "$snap" = latest ]; then d="$(find "$repo/snapshots" -mindepth 1 -maxdepth 1 -type d | sort | tail -n 1)"
    else d="$(find "$repo/snapshots" -mindepth 1 -maxdepth 1 -type d -name "*-$snap*" | head -n 1)"; fi
    [ -n "$d" ] || { echo "Fatal: no snapshot" >&2; exit 1; }
    cp -a "$d/." "$target/"
    # STUB_DAMAGE: the restore loses rows, as a torn upload would.
    [ -z "${STUB_DAMAGE:-}" ] || python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("DELETE FROM events WHERE id > 100"); c.commit()' \
      "$target/fleets/drill/store/fleet.sqlite" ;;
  snapshots) echo '[]' ;;
  forget|prune|check) echo "$sub ok" ;;
  *) echo "stub restic: unknown $sub" >&2; exit 1 ;;
esac
EOF
# stat: FAKE_MARKER_UID answers another owner for the backup.drill marker.
REAL_STAT="$(command -v stat)"; export REAL_STAT
cat >"$BIN/stat" <<'EOF'
#!/usr/bin/env bash
if [ -n "${FAKE_MARKER_UID:-}" ] && [ "$1 $2" = "-c %u" ] && [ "${3##*/}" = backup.drill ]; then echo "$FAKE_MARKER_UID"; exit 0; fi
exec "$REAL_STAT" "$@"
EOF
chmod +x "$BIN/sudo" "$BIN/restic" "$BIN/stat"
export STUB_S3_ROOT="$TMP/s3"

# The operator's configuration, as the PR's operator steps write it (here the
# caller's own, mode 600, as crew requires of root's on the real host).
ETCF="$TMP/etc-crew"; mkdir -p "$ETCF"
printf 'drill-password\n' >"$ETCF/backup.password"
# writeenv REPOSITORY [EXTRA-LINE] — backup.env, and the backup.drill marker
# naming REPOSITORY (as root's would on the drill host: the caller's here,
# writable by its owner alone).
writeenv() {
  printf 'RESTIC_REPOSITORY=%s\nRESTIC_PASSWORD_FILE=%s\nAWS_ACCESS_KEY_ID=keyid\nAWS_SECRET_ACCESS_KEY=%s\nRESTIC_CACHE_DIR=%s\n%s' \
    "$1" "$ETCF/backup.password" "$SECRET" "$TMP/restic-cache" "${2:+$2
}" >"$ETCF/backup.env"
  chmod 600 "$ETCF/backup.env" "$ETCF/backup.password"
  writemarker "$1"
}
writemarker() { printf '%s\n' "$1" >"$ETCF/backup.drill"; chmod 644 "$ETCF/backup.drill"; }

# leg — one run of the leg; its output in OUT, its rc in RC, its status
# channel in STATUS, every stub call in $LOG.
leg() {
  : >"$LOG"; STATUS="$TMP/status"; : >"$STATUS"
  rm -rf "$TMP/scratch"; mkdir -p "$TMP/scratch"
  OUT="$(cd "$TMP" && PATH="$BIN:$PATH" REHEARSAL_BACKUP_ENV="$ETCF/backup.env" REHEARSAL_BACKUP_TMPDIR="$TMP/scratch" \
    REHEARSAL_BACKUP_STATUS="$STATUS" bash "$LEG" 2>&1)"
  RC=$?
}
restic_subs() { sed -n 's/^restic \([a-z]*\).*/\1/p' "$LOG" | paste -sd' ' -; }

# --- a green drill ------------------------------------------------------------------
BUCKET="$TMP/bucket-drill"
writeenv "local:$BUCKET"
leg
t backup-leg-green-exits-0 0 "$RC"
[ -z "${SHOW_LEG:-}" ] || printf "%s\n" "$OUT"
t backup-leg-green-no-fail 0 "$(grep -c '^FAIL' "$STATUS" || true)"
t backup-leg-green-no-skip 0 "$(grep -c '^skip' "$STATUS" || true)"
t backup-leg-green-run-reading 1 "$(grep -cE '^ok backup: run snapshots the scratch host to the drill bucket \([0-9a-f]{8}\)$' "$STATUS")"
t backup-leg-green-every-db-ok 1 "$(grep -cx 'ok backup: every database restored reads ok' "$STATUS")"
t backup-leg-green-rows-as-backed-up 1 "$(grep -cx 'ok backup: ...with the tables and rows it was backed up with' "$STATUS")"
t backup-leg-green-prune 1 "$(grep -cx 'ok backup: prune applies the retention policy' "$STATUS")"
t backup-leg-green-check 1 "$(grep -cx 'ok backup: the drill bucket checks clean' "$STATUS")"
t backup-leg-green-status-records-the-four 1 "$(grep -cx 'ok backup: status records run, restore, prune and check ok' "$STATUS")"
t backup-leg-green-no-finding 1 "$(grep -cx 'ok backup: ...and the sentinel would open no backup finding' "$STATUS")"
# The order an operator runs them: run (opening the repository first), restore, prune, check.
t backup-leg-green-restic-in-order "cat init backup restore forget prune check" "$(restic_subs)"
# As root, every verb, with the host's credentials and a scratch host.
t backup-leg-every-crew-call-is-sudo-n-in-drill-mode 5 "$(grep -cE "^sudo -n env CREW_ETC_DIR=$TMP/scratch/crew-drill-backup\.[A-Za-z0-9]{6}/etc .* CREW_BACKUP_ENV=$ETCF/backup.env CREW_BACKUP_DRILL=1 $ROOT/cli/crew backup (run|restore|prune|check|status)( |$)" "$LOG")"
# The drill's snapshot never mixes with the host's: its own tag and host.
t backup-leg-snapshot-is-tagged-crew-drill 1 "$(grep -c "^restic backup --tag crew-drill --host crew-drill-$(hostname) --json \.$" "$LOG")"
t backup-leg-prune-forgets-only-drill-snapshots 1 "$(grep -c '^restic forget --tag crew-drill --group-by host,tags ' "$LOG")"
GREEN_SNAP="$(sed -nE 's/^ok backup: run snapshots the scratch host to the drill bucket \(([0-9a-f]{8})\)$/\1/p' "$STATUS")"
t backup-leg-restores-the-snapshot-run-made 1 "$(grep -c "^restic restore $GREEN_SNAP --tag crew-drill --target " "$LOG")"
t backup-leg-...and-reads-it-back 1 "$(grep -cx 'ok backup: restore restored the snapshot run made' "$STATUS")"
t backup-leg-restores-into-a-root-mktemp-dir 1 \
  "$(grep -cE "^sudo -n mktemp -d $TMP/scratch/crew-restore\.XXXXXX$" "$LOG")"
t backup-leg-restore-to-that-dir 1 \
  "$(grep -cE "crew backup restore --to $TMP/scratch/crew-restore\.[A-Za-z0-9]{6} --snapshot $GREEN_SNAP$" "$LOG")"
t backup-leg-snapshot-reached-the-bucket 1 "$(find "$BUCKET/snapshots" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
t backup-leg-snapshot-holds-the-seeded-store 1 \
  "$(find "$BUCKET/snapshots" -path '*/fleets/drill/store/fleet.sqlite' | grep -c .)"
t backup-leg-removes-its-scratch 0 "$(find "$TMP/scratch" -mindepth 1 | grep -c . || true)"
t backup-leg-says-what-it-removed 1 "$(grep -c '^teardown: the scratch host and the restore removed' <<<"$OUT")"
t backup-leg-never-prints-the-secret 0 "$(grep -c "$SECRET" <<<"$OUT"; true)"
t backup-leg-never-prints-the-repository 0 "$(grep -c "$BUCKET" <<<"$OUT"; true)"
# A second round against the same bucket: the repository is opened, not made again.
leg
t backup-leg-second-round-green 0 "$(grep -c '^FAIL' "$STATUS" || true)"
t backup-leg-second-round-opens-the-repository "cat backup restore forget prune check" "$(restic_subs)"

# --- the verification graded: a restore that lost rows ---------------------------------
STUB_DAMAGE=1 leg
t backup-leg-damaged-restore-exits-0 0 "$RC"
t backup-leg-damaged-restore-exit-is-red 1 "$(grep -c '^FAIL backup: restore exits 0' "$STATUS")"
t backup-leg-damaged-restore-names-the-fail-line 1 "$(grep -c '^FAIL backup: restore names no FAIL line' "$STATUS")"
t backup-leg-damaged-restore-rows-differ 1 "$(grep -c '^FAIL backup: ...with the tables and rows it was backed up with' "$STATUS")"
t backup-leg-damaged-restore-prints-crews-lines 1 "$(grep -c '^  restore: FAIL  fleets/drill/store/fleet.sqlite: row counts differ from the backup in events (120, restored 100)$' <<<"$OUT")"
t backup-leg-damaged-restore-still-prunes-and-checks "cat backup restore forget prune check" "$(restic_subs)"
t backup-leg-damaged-restore-status-is-red 1 "$(grep -c '^FAIL backup: status records run, restore, prune and check ok' "$STATUS")"

# --- a run that fails stops the leg -------------------------------------------------------
rm -rf "$BUCKET"
STUB_FAIL=backup leg
t backup-leg-failed-run-is-red 1 "$(grep -c '^FAIL backup: run snapshots the scratch host to the drill bucket' "$STATUS")"
t backup-leg-failed-run-restores-nothing "cat init backup" "$(restic_subs)"
t backup-leg-failed-run-prints-what-run-said 1 "$(grep -c '^  run: crew: backup run: restic backup failed' <<<"$OUT")"
t backup-leg-failed-run-masks-the-secret 0 "$(grep -c "$SECRET" <<<"$OUT"; true)"
# restic names the repository in its error: the leg masks it in what it prints and records.
t backup-leg-failed-run-masks-the-repository 0 "$(grep -c 'bucket-drill' <<<"$OUT"; true)"
t backup-leg-failed-run-records-no-repository 0 "$(grep -c 'bucket-drill' "$STATUS"; true)"
t backup-leg-failed-run-says-repository-masked 1 "$(grep -c '^  run: .*refused at <repository> ' <<<"$OUT")"
t backup-leg-failed-run-fail-tail-is-masked 1 "$(grep -c '^FAIL backup: run snapshots the scratch host to the drill bucket — .*<repository>' "$STATUS")"
t backup-leg-failed-run-removes-its-scratch 0 "$(find "$TMP/scratch" -mindepth 1 | grep -c . || true)"

# --- prune and check fail on their own -------------------------------------------------------
rm -rf "$BUCKET"
STUB_FAIL=prune leg
t backup-leg-failed-prune-is-red 1 "$(grep -c '^FAIL backup: prune exits 0' "$STATUS")"
t backup-leg-failed-prune-still-checks 1 "$(grep -cx 'ok backup: the drill bucket checks clean' "$STATUS")"
STUB_FAIL=check leg
t backup-leg-failed-check-is-red 1 "$(grep -c '^FAIL backup: the drill bucket checks clean' "$STATUS")"
t backup-leg-failed-check-restore-still-green 1 "$(grep -cx 'ok backup: ...with the tables and rows it was backed up with' "$STATUS")"

# --- the same leg against the real restic and a local repository, when there is one ---------
REAL_RESTIC="$(command -v restic 2>/dev/null || true)"
[ "${CREW_TEST_RESTIC:-}" != stub ] || REAL_RESTIC=""
if [ -n "$REAL_RESTIC" ]; then
  echo "drill-backup: the real-restic case runs $("$REAL_RESTIC" version | head -n 1)"
  RB="$TMP/bin-real"; mkdir -p "$RB"; cp "$BIN/sudo" "$RB/sudo"; ln -s "$REAL_RESTIC" "$RB/restic"
  writeenv "local:$TMP/bucket-drill-real"
  BIN="$RB" leg
  t backup-leg-real-restic-no-fail 0 "$(grep -c '^FAIL' "$STATUS" || true)"
  t backup-leg-real-restic-every-reading-ok 15 "$(grep -c '^ok ' "$STATUS")"
  [ "$(grep -c '^FAIL' "$STATUS")" -eq 0 ] || printf '%s\n' "$OUT"
  writeenv "local:$BUCKET"
else
  echo "drill-backup: no real restic (none on PATH, or CREW_TEST_RESTIC=stub) — the real-restic case is skipped; the stub cases ran"
fi

# --- what the leg needs: each missing one is one skip, and nothing runs -------------------------
SUDO_RC=1 leg
t backup-leg-no-sudo-skips "skip backup: the leg ran — needs passwordless sudo on the drill host (sudo -n)" "$(grep . "$STATUS")"
t backup-leg-no-sudo-exits-0 0 "$RC"
mv "$ETCF/backup.env" "$ETCF/backup.env.off"
leg
t backup-leg-no-credentials-skips "skip backup: the leg ran — needs the drill bucket's credentials in $ETCF/backup.env (the PR's operator steps)" "$(grep . "$STATUS")"
mv "$ETCF/backup.env.off" "$ETCF/backup.env"
# A repository that is not a drill bucket, even with the marker naming it.
NOT_DRILL='skip backup: the leg ran — the repository.s bucket has no .drill. in its name'
refused() { # NAME REPOSITORY [EXTRA-LINE] — writes it, runs the leg, reads one skip and nothing run
  writeenv "$2" "${3:-}"
  leg
  t "backup-leg-refuses-$1" 1 "$(grep -c "^$NOT_DRILL" "$STATUS")"
  t "backup-leg-refuses-$1-calls-no-restic" "" "$(restic_subs)"
  t "backup-leg-refuses-$1-runs-no-crew" 0 "$(grep -c 'cli/crew' "$LOG"; true)"
  t "backup-leg-refuses-$1-prints-no-repository" 0 "$(grep -c 'crew-prod' <<<"$OUT"; true)"
}
refused a-prod-bucket "s3:https://fsn1.your-objectstorage.com/crew-prod/crew"
refused nodrill-prod "s3:https://fsn1.your-objectstorage.com/nodrill-crew-prod/crew"
refused an-endpoint-host-with-drill "s3:https://drill.example.com/crew-prod/crew"
refused a-path-below-the-bucket "s3:https://fsn1.your-objectstorage.com/crew-prod/drill"
refused a-bare-endpoint "s3:https://drill-crew-prod.example.com"
refused another-backend "sftp:backup@drill-host:/srv/crew-prod-drill"
# crew's own parser decides which repository is checked (#991 review): a drill
# line followed by an exported, quoted prod line is prod, as crew reads it.
writeenv "local:$BUCKET" "  export RESTIC_REPOSITORY='s3:https://fsn1.your-objectstorage.com/crew-prod/crew'"
writemarker "s3:https://fsn1.your-objectstorage.com/crew-prod/crew"
leg
t backup-leg-reads-the-repository-as-crew-does 1 "$(grep -c "^$NOT_DRILL" "$STATUS")"
t backup-leg-reads-the-repository-as-crew-does-runs-nothing "" "$(restic_subs)"
writeenv "local:$BUCKET" "  export RESTIC_REPOSITORY='s3:https://fsn1.your-objectstorage.com/crew-prod/crew'"
leg
t backup-leg-a-marker-naming-the-shadowed-line-is-refused 1 "$(grep -c "^skip backup: the leg ran — crew refuses the drill configuration: refused: drill mode: $ETCF/backup.drill does not name the repository" "$STATUS")"
t backup-leg-...prints-no-repository 0 "$(grep -cE 'crew-prod|bucket-drill' <<<"$OUT"; true)"
# ...and crew's quoting and `export ` are read, not refused: the same drill repository, spelled so.
writeenv "local:$TMP/elsewhere" "  export RESTIC_REPOSITORY=\"local:$BUCKET\""
writemarker "local:$BUCKET"
leg
t backup-leg-a-quoted-exported-drill-line-runs 0 "$(grep -c '^skip\|^FAIL' "$STATUS"; true)"
# The marker: missing, naming another repository, or writable by others.
writeenv "local:$BUCKET"
rm -f "$ETCF/backup.drill"
leg
t backup-leg-no-marker-skips 1 "$(grep -c "^skip backup: the leg ran — crew refuses the drill configuration: refused: drill mode (CREW_BACKUP_DRILL=1) needs $ETCF/backup.drill naming the drill repository" "$STATUS")"
t backup-leg-no-marker-calls-no-restic "" "$(restic_subs)"
writemarker "local:$TMP/another-drill"
leg
t backup-leg-a-marker-for-another-repository-skips 1 "$(grep -c "^skip backup: the leg ran — crew refuses the drill configuration: refused: drill mode: $ETCF/backup.drill does not name the repository" "$STATUS")"
writemarker "local:$BUCKET"; chmod 666 "$ETCF/backup.drill"
leg
t backup-leg-a-marker-others-can-write-skips 1 "$(grep -c "^skip backup: the leg ran — crew refuses the drill configuration: refused: drill mode: $ETCF/backup.drill is mode 666: only its owner may write it" "$STATUS")"
writeenv "local:$BUCKET"
FAKE_MARKER_UID=4242 leg
t backup-leg-a-marker-another-user-owns-skips 1 "$(grep -c "^skip backup: the leg ran — crew refuses the drill configuration: refused: drill mode: $ETCF/backup.drill belongs to uid 4242, not to $(id -un)" "$STATUS")"
t backup-leg-a-marker-another-user-owns-calls-no-restic "" "$(restic_subs)"
# A host that runs a crew service: its timers would back up to the same bucket.
: >"$ETCF/service.conf"
leg
t backup-leg-a-crew-service-host-skips 1 "$(grep -c "^skip backup: the leg ran — this host runs a crew service ($ETCF/service.conf)" "$STATUS")"
t backup-leg-a-crew-service-host-calls-no-restic "" "$(restic_subs)"
rm -f "$ETCF/service.conf"

# --- an s3 drill bucket: the branch a real drill takes ----------------------------------
S3H="objects.example.test"; S3B="crew-drill-backups"
writeenv "s3:https://$S3H/$S3B/crew"
leg
t backup-leg-s3-green 0 "$(grep -c '^FAIL\|^skip' "$STATUS"; true)"
t backup-leg-s3-every-reading-ok 15 "$(grep -c '^ok ' "$STATUS")"
t backup-leg-s3-snapshot-reached-the-bucket 1 "$(find "$STUB_S3_ROOT/$S3H/$S3B/crew/snapshots" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
STUB_FAIL=backup leg
t backup-leg-s3-failed-run-is-red 1 "$(grep -c '^FAIL backup: run snapshots the scratch host to the drill bucket' "$STATUS")"
# Each way restic names it is masked whole: the URL, an object's https URL, the
# host-and-path, the bucket and the endpoint host.
S3_MASKED='Fatal: backup refused at <repository>: Head "<repository>/config": 403 Forbidden; via <repository>; bucket <repository>.<repository>; lookup <repository>; key ***'
t backup-leg-s3-failure-printed-masked-in-the-dump-and-the-fail-line 2 "$(grep -cF "$S3_MASKED" <<<"$OUT")"
t backup-leg-s3-failure-recorded-masked 1 "$(grep -cF "$S3_MASKED" "$STATUS")"
t backup-leg-s3-no-bucket-host-or-url-printed 0 "$(grep -cE "$S3B|$S3H|https://" <<<"$OUT"; true)"
t backup-leg-s3-no-bucket-host-or-url-recorded 0 "$(grep -cE "$S3B|$S3H|https://" "$STATUS"; true)"
# An endpoint with a port: a DNS error prints the host without it (#991 review).
writeenv "s3:https://minio.lan:9000/crew-drill-backups/crew"
STUB_FAIL=backup leg
t backup-leg-s3-port-failure-is-red 1 "$(grep -c '^FAIL backup: run snapshots the scratch host to the drill bucket' "$STATUS")"
t backup-leg-s3-port-bare-host-masked 1 "$(grep -cF 'lookup <repository>; key ***' "$STATUS")"
t backup-leg-s3-port-no-host-printed 0 "$(grep -c 'minio' <<<"$OUT"; true)"
t backup-leg-s3-port-no-host-recorded 0 "$(grep -c 'minio' "$STATUS"; true)"
# A bucket that is a prefix of the endpoint host: masked longest first, no part of the host shows.
writeenv "s3:https://crew-drill.s3.example.test/crew-drill/crew"
STUB_FAIL=backup leg
t backup-leg-s3-prefix-bucket-masked-whole 1 "$(grep -cF 'bucket <repository>.<repository>; lookup <repository>; key ***' "$STATUS")"
t backup-leg-s3-prefix-no-host-part-printed 0 "$(grep -cE 'example|crew-drill\.' <<<"$OUT"; true)"
t backup-leg-s3-prefix-no-host-part-recorded 0 "$(grep -cE 'example|crew-drill\.' "$STATUS"; true)"
writeenv "local:$BUCKET"
NO_RESTIC=1 leg
t backup-leg-no-restic-skips 1 "$(grep -c '^skip backup: the leg ran — needs restic on the drill host' "$STATUS")"
t backup-leg-no-restic-runs-no-crew 0 "$(grep -c 'cli/crew' "$LOG"; true)"

# --- the grading, against a fake crew that prints what each case needs ---------------
# The verification lines a sound restore of the leg's seed prints.
FAKE="$TMP/fake-crew"
cat >"$FAKE" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = backup ] || exit 2
case "${2:-}" in
  run) echo "backup: snapshot 0123abcd — staged 4 files and 2 databases" ;;
  restore)
    # FAKE_INT: the operator's Ctrl-C lands on the leg while restore runs.
    [ -z "${FAKE_INT:-}" ] || kill -INT "$PPID"
    echo "backup: restored snapshot 0123abcd into $4"
    printf '%b' "${FAKE_LINES:-ok    fleets/drill/store/fleet.sqlite: integrity ok, 2 tables, 127 rows as backed up; live has 127\nok    state/sched/history.sqlite: integrity ok, 1 tables, 30 rows as backed up; live has 30\n}"
    [ -n "${FAKE_NO_VERIFIED:-}" ] || echo "backup: verified — every database passes integrity_check and holds the rows it was backed up with" ;;
  prune) echo "backup: pruned — keeping 7 daily, 4 weekly, 6 monthly" ;;
  check) echo "backup: the repository checks clean" ;;
  status) echo '{"status":{"drill":{"run":{"ok":true},"restore":{"ok":true},"prune":{"ok":true},"check":{"ok":true}}},"findings":[]}' ;;
esac
EOF
chmod +x "$FAKE"
fake() { REHEARSAL_BACKUP_CLI="$FAKE" leg; }
fake
t backup-grade-fake-sound-restore-is-green 0 "$(grep -c '^FAIL\|^skip' "$STATUS"; true)"
FAKE_LINES='ok    fleets/drill/store/fleet.sqlite: integrity ok, 2 tables, 126 rows as backed up\nok    state/sched/history.sqlite: integrity ok, 1 tables, 30 rows as backed up\n' fake
t backup-grade-counts-other-than-the-seed-are-red 1 "$(grep -c '^FAIL backup: ...with the tables and rows it was backed up with' "$STATUS")"
t backup-grade-...though-every-name-is-there 1 "$(grep -cx 'ok backup: every database restored reads ok' "$STATUS")"
FAKE_LINES='ok    fleets/drill/store/fleet.sqlite: integrity ok, 1 tables, 127 rows as backed up\nok    state/sched/history.sqlite: integrity ok, 1 tables, 30 rows as backed up\n' fake
t backup-grade-a-table-short-is-red 1 "$(grep -c '^FAIL backup: ...with the tables and rows it was backed up with' "$STATUS")"
FAKE_LINES='ok    fleets/drill/store/fleet.sqlite: integrity ok, 2 tables, 127 rows as backed up\nok    fleets/other/store/fleet.sqlite: integrity ok, 1 tables, 3 rows as backed up\nok    state/sched/history.sqlite: integrity ok, 1 tables, 30 rows as backed up\n' fake
t backup-grade-an-extra-database-is-red 1 "$(grep -c '^FAIL backup: every database restored reads ok' "$STATUS")"
FAKE_LINES='ok    fleets/drill/store/fleet.sqlite: integrity ok, 2 tables, 127 rows as backed up\n' fake
t backup-grade-a-missing-database-is-red 1 "$(grep -c '^FAIL backup: every database restored reads ok' "$STATUS")"
t backup-grade-...and-its-integrity-reading-too 1 "$(grep -c '^FAIL backup: ...each passes integrity_check' "$STATUS")"
FAKE_NO_VERIFIED=1 fake
t backup-grade-no-verified-line-is-red 1 "$(grep -c '^FAIL backup: restore says the tree verified' "$STATUS")"
t backup-grade-...the-only-red-reading 1 "$(grep -c '^FAIL' "$STATUS")"
# An interrupt mid-restore ends the leg there and still cleans up.
FAKE_INT=1 fake
t backup-interrupt-exits-130 130 "$RC"
t backup-interrupt-stops-the-leg 0 "$(grep -c 'crew backup prune' "$LOG"; true)"
t backup-interrupt-removes-the-scratch-host-and-the-restore 0 "$(find "$TMP/scratch" -mindepth 1 | grep -c . || true)"
t backup-interrupt-still-records-what-ran 1 "$(grep -c '^ok backup: run snapshots the scratch host to the drill bucket (0123abcd)$' "$STATUS")"

# CREW_TEST_RESTIC=real with no restic on PATH fails at once and says why.
mkdir -p "$TMP/no-restic"
OUT="$(CREW_TEST_RESTIC=real PATH="$TMP/no-restic" "$BASH" "$HERE/drill-backup.sh" 2>&1)"; RC=$?
t drill-backup-restic-real-expected-but-missing-fails 1 "$RC"
t drill-backup-restic-real-expected-but-missing-says-so 1 "$(grep -c '^drill-backup: FAIL — CREW_TEST_RESTIC=real but no restic on PATH' <<<"$OUT")"

suite_finish
