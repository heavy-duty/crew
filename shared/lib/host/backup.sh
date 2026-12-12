#!/usr/bin/env bash
# shared/lib/host/backup.sh — `crew backup`: off-host backups of the host's
# stores and config with restic (#984). Sourced by cli/crew.
#
#   crew backup run                  stage, then snapshot to the repository
#   crew backup prune                forget past 7 daily, 4 weekly, 6 monthly; prune
#   crew backup check                restic check of the repository
#   crew backup restore --to <dir>   restore a snapshot to <dir> and verify it
#   crew backup snapshots            list the repository's snapshots and hosts
#   crew backup status [--json]      the last success, its age, each op's outcome
#
# WHAT IS BACKED UP: every fleet's definition and store ($CREW_DATA_DIR/fleets),
# the host's state dir (the scheduler's history, the sentinel), host.conf and
# service.conf. Each SQLite database goes through SQLite's online backup API
# into a staging dir first (fleet-floor/server/floor/backup.py), never as a
# live file copy. Secrets stay out: the credential pools, the engine's App
# key, floor.env and this file's own configuration.
#
# CONFIGURATION is restic's own environment, read from ONE file that only
# root can read, $CREW_ETC_DIR/backup.env (CREW_BACKUP_ENV overrides it for
# fixtures):
#
#   RESTIC_REPOSITORY=s3:https://fsn1.your-objectstorage.com/<bucket>/crew
#   RESTIC_PASSWORD_FILE=/etc/crew/backup.password
#   AWS_ACCESS_KEY_ID=...
#   AWS_SECRET_ACCESS_KEY=...
#
# The file is read, never sourced, and only the keys below are accepted. The
# file and the password file must belong to the caller and be closed to group
# and others. Their values go to restic's environment and nowhere else: never
# to argv, a log line, status.json or the journal. Any value that shows up in
# restic's output is masked before it is printed.
#
# On a service host every verb but status runs as root (the units run it
# so). cli/crew does not re-run `crew backup` as the service account.

BACKUP_KEEP_DAILY=7
BACKUP_KEEP_WEEKLY=4
BACKUP_KEEP_MONTHLY=6
BACKUP_TAG=crew
# CREW_BACKUP_DRILL=1 — the release drill's `backup` leg (#991). Its snapshots
# carry the tag crew-drill and the host crew-drill-<hostname>. Every real
# verb selects --tag crew, so no real forget, restore or listing ever picks a
# drill snapshot, and the drill's own forget touches only drill snapshots.
# Drill mode is refused unless backup.drill, beside backup.env, names the very
# repository backup.env sets (backup_drill_check): a stale export in a root
# shell cannot turn a real backup into a drill one. Every drill op says DRILL
# MODE, and its status record carries the tag.
[ "${CREW_BACKUP_DRILL:-}" != 1 ] || BACKUP_TAG=crew-drill
backup_host() { # the host name snapshots are taken and restored under
  if [ "${CREW_BACKUP_DRILL:-}" = 1 ]; then printf 'crew-drill-%s\n' "$(hostname)"; else hostname; fi
}
BACKUP_ENV_KEYS="RESTIC_REPOSITORY RESTIC_PASSWORD_FILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION AWS_SESSION_TOKEN RESTIC_CACHE_DIR RESTIC_COMPRESSION RESTIC_PACK_SIZE"
# The values a printed line must never carry (filled by backup_load_env).
declare -a BACKUP_SECRETS=()
declare -A BACKUP_ENV=()

backup_env_file() { printf '%s\n' "${CREW_BACKUP_ENV:-$CREW_ETC_DIR/backup.env}"; }
backup_dir() { printf '%s/backup\n' "$HOST_STATE_DIR"; }
backup_py() { python3 "$CREW_ROOT/fleet-floor/server/floor/backup.py" "$@"; }
backup_log() { # MESSAGE — one line in the backup log; never a secret
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >>"$(backup_dir)/backup.log" 2>/dev/null || true
}
backup_record() { # OP OK [ERROR] [SNAPSHOT]
  backup_py record --state "$HOST_STATE_DIR" --op "$1" --ok "$2" --error "${3:-}" --snapshot "${4:-}" --tag "$BACKUP_TAG" || true
}

# backup_private FILE — closed to everyone but its owner, who is the caller.
backup_private() {
  local owner mode
  owner="$(stat -c %u "$1" 2>/dev/null)" || return 1
  mode="$(stat -c %a "$1" 2>/dev/null)" || return 1
  [ "$owner" = "$(id -u)" ] || { echo "$1 belongs to uid $owner, not to $(id -un)"; return 1; }
  [ $(( 8#$mode & 8#077 )) -eq 0 ] || { echo "$1 is mode $mode: group and others must have no access (chmod 600)"; return 1; }
}

# backup_drill_check — in drill mode, the marker beside backup.env: the
# caller's, writable by its owner alone, naming exactly the repository.
backup_drill_marker() { printf '%s/backup.drill\n' "$(dirname -- "$(backup_env_file)")"; }
backup_drill_check() {
  [ "${CREW_BACKUP_DRILL:-}" = 1 ] || return 0
  local m owner mode named
  m="$(backup_drill_marker)"
  [ -f "$m" ] || { echo "refused: drill mode (CREW_BACKUP_DRILL=1) needs $m naming the drill repository; unset CREW_BACKUP_DRILL for a real backup"; return 1; }
  owner="$(stat -c %u "$m" 2>/dev/null)" || owner="?"
  mode="$(stat -c %a "$m" 2>/dev/null)" || mode=777
  [ "$owner" = "$(id -u)" ] || { echo "refused: drill mode: $m belongs to uid $owner, not to $(id -un)"; return 1; }
  [ $(( 8#$mode & 8#022 )) -eq 0 ] || { echo "refused: drill mode: $m is mode $mode: only its owner may write it"; return 1; }
  named="$(sed -n '/[^[:space:]]/{s/^[[:space:]]*//;s/[[:space:]]*$//;p;q;}' "$m")"
  [ "$named" = "${BACKUP_ENV[RESTIC_REPOSITORY]}" ] ||
    { echo "refused: drill mode: $m does not name the repository $(backup_env_file) sets"; return 1; }
}

# backup_load_env — read the configuration into BACKUP_ENV, or say why not.
backup_load_env() {
  local f line key val why
  f="$(backup_env_file)"
  [ -f "$f" ] || { echo "not configured: $f is missing (shared/docs/host-maintenance.md, Backups)"; return 1; }
  why="$(backup_private "$f")" || { echo "refused: $why"; return 1; }
  BACKUP_ENV=(); BACKUP_SECRETS=()
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    line="${line#export }"
    key="${line%%=*}"; val="${line#*=}"
    [ "$key" != "$line" ] || { echo "refused: $f has a line that is not KEY=VALUE"; return 1; }
    case "$val" in \"*\") val="${val#\"}"; val="${val%\"}" ;; \'*\') val="${val#\'}"; val="${val%\'}" ;; esac
    case " $BACKUP_ENV_KEYS " in
      *" $key "*) BACKUP_ENV[$key]="$val" ;;
      *) echo "refused: $f sets $key, which is not one crew passes to restic ($BACKUP_ENV_KEYS)"; return 1 ;;
    esac
    case "$key" in AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN) [ -z "$val" ] || BACKUP_SECRETS+=("$val") ;; esac
  done <"$f"
  [ -n "${BACKUP_ENV[RESTIC_REPOSITORY]:-}" ] || { echo "not configured: $f sets no RESTIC_REPOSITORY"; return 1; }
  [ -n "${BACKUP_ENV[RESTIC_PASSWORD_FILE]:-}" ] || { echo "not configured: $f sets no RESTIC_PASSWORD_FILE"; return 1; }
  [ -f "${BACKUP_ENV[RESTIC_PASSWORD_FILE]}" ] ||
    { echo "not configured: the password file ${BACKUP_ENV[RESTIC_PASSWORD_FILE]} is missing"; return 1; }
  why="$(backup_private "${BACKUP_ENV[RESTIC_PASSWORD_FILE]}")" || { echo "refused: $why"; return 1; }
  backup_drill_check || return 1
  command -v restic >/dev/null 2>&1 || { echo "restic is not installed (apt-get install restic)"; return 1; }
  return 0
}

# backup_mask — stdin to stdout with every configured secret replaced.
backup_mask() {
  local line s
  while IFS= read -r line || [ -n "$line" ]; do
    for s in ${BACKUP_SECRETS[@]+"${BACKUP_SECRETS[@]}"}; do line="${line//"$s"/***}"; done
    printf '%s\n' "$line"
  done
}

# backup_restic ARGS... — restic with the configuration in ITS environment
# only (a subshell's exports, never argv); combined output in BACKUP_OUT,
# masked, and restic's exit status returned.
BACKUP_OUT=""
backup_restic() {
  local rc=0 k
  BACKUP_OUT="$(
    for k in "${!BACKUP_ENV[@]}"; do export "$k=${BACKUP_ENV[$k]}"; done
    unset RESTIC_PASSWORD RESTIC_PASSWORD_COMMAND
    exec restic "$@" 2>&1
  )" || rc=$?
  BACKUP_OUT="$(printf '%s' "$BACKUP_OUT" | backup_mask)"
  return "$rc"
}
backup_tail() { printf '%s\n' "$BACKUP_OUT" | grep -v '^{' | sed '/^[[:space:]]*$/d' | tail -n 1; }

# backup_needs_root VERB — on a service host the configuration is root's.
backup_needs_root() {
  [ "$SERVICE_ON" -eq 1 ] || return 0
  [ "$(id -u)" -eq 0 ] || die "crew backup $1 runs as root (sudo crew backup $1): its credentials are root's alone"
}

# backup_lock — one backup operation at a time; never the host maintenance
# lock, so a long upload never makes the tick skip.
backup_lock() {
  local d
  d="$(backup_dir)"
  mkdir -p "$d" || die "cannot create $d"
  chmod 0750 "$d" 2>/dev/null || true
  need_flock
  exec {BACKUP_LOCK_FD}>>"$d/.lock" || die "cannot open the backup lock $d/.lock"
  if ! flock -n "$BACKUP_LOCK_FD"; then
    echo "backup: SKIPPED — another crew backup is running"
    exit "$EXIT_NOTHING_TO_DO"
  fi
}

# backup_begin OP — lock, then the configuration; a configuration that is
# missing or refused is a FAILED op, recorded, so the schedule alerts on it.
backup_begin() {
  local why
  backup_lock
  if ! why="$(backup_load_env)"; then
    # A refusal is recorded under the crew tag, drill mode or not: a stale
    # CREW_BACKUP_DRILL on a real host must alert, never vanish into the
    # drill's own records (#991 review).
    [ "$1" = snapshots ] || BACKUP_TAG=crew backup_record "$1" 0 "$why"
    backup_log "$1 FAILED: $why"
    die "backup $1: $why"
  fi
  # backup_load_env ran in a subshell for its message; load it here for real.
  backup_load_env >/dev/null
  [ "${CREW_BACKUP_DRILL:-}" != 1 ] || echo "backup: DRILL MODE — snapshots tagged $BACKUP_TAG under the host $(backup_host) ($(backup_drill_marker))"
}

backup_fail() { # OP WHY — record, log, say, exit 1
  backup_record "$1" 0 "$2"
  backup_log "$1 FAILED: $2"
  die "backup $1: $2"
}

backup_run() {
  local stage snap summary rc=0
  # Nothing this run writes is for anyone but its owner (root).
  umask 077
  backup_begin run
  stage="$(backup_dir)/stage"
  rm -rf -- "$stage"
  mkdir -m 0700 "$stage" || backup_fail run "cannot create $stage"
  local -a files=()
  [ ! -f "$(policy_file)" ] || files+=(--file "host/host.conf=$(policy_file)")
  [ ! -f "$SERVICE_CONF" ] || files+=(--file "host/service.conf=$SERVICE_CONF")
  summary="$(backup_py stage --stage "$stage" --tree "fleets=$(fleets_dir)" --tree "state=$HOST_STATE_DIR" \
    ${files[@]+"${files[@]}"} 2>&1)" || { rm -rf -- "$stage"; backup_fail run "$(tail -n1 <<<"$summary")"; }
  # Staged first, so a host with nothing to back up never makes a repository.
  # The repository is made on the first run: restic says 10 for "none there".
  backup_restic cat config || rc=$?
  if [ "$rc" -eq 10 ]; then
    backup_restic init || { rm -rf -- "$stage"; backup_fail run "restic init failed: $(backup_tail)"; }
    echo "backup: initialised the repository"
    backup_log "run: initialised the repository"
  elif [ "$rc" -ne 0 ]; then
    rm -rf -- "$stage"
    backup_fail run "the repository did not open: $(backup_tail)"
  fi
  # From inside the stage, so the snapshot's tree is fleets/, state/, host/
  # and MANIFEST.json, and its path is the same every night (restic's parent).
  rc=0
  cd "$stage" || backup_fail run "cannot enter $stage"
  backup_restic backup --tag "$BACKUP_TAG" --host "$(backup_host)" --json . || rc=$?
  cd / || true
  rm -rf -- "$stage"
  [ "$rc" -eq 0 ] || backup_fail run "restic backup failed (exit $rc): $(backup_tail)"
  # BACKUP_OUT carries restic's stderr too (a "retrying after … 503" warning
  # is plain text): read it line by line and skip what is not JSON, so a
  # stray line can neither fail jq nor end the run before it is recorded.
  snap="$(printf '%s\n' "$BACKUP_OUT" | jq -rR 'fromjson? | select(.message_type? == "summary") | .snapshot_id // empty' 2>/dev/null | tail -n1)" || true
  [ -n "$snap" ] || backup_fail run "restic backup named no snapshot"
  backup_record run 1 "" "$snap"
  backup_log "run ok: snapshot ${snap:0:8} ($summary)"
  echo "backup: snapshot ${snap:0:8} — $summary"
}

backup_prune() {
  backup_begin prune
  backup_restic forget --tag "$BACKUP_TAG" --group-by host,tags \
    --keep-daily "$BACKUP_KEEP_DAILY" --keep-weekly "$BACKUP_KEEP_WEEKLY" --keep-monthly "$BACKUP_KEEP_MONTHLY" ||
    backup_fail prune "restic forget failed: $(backup_tail)"
  backup_restic prune || backup_fail prune "restic prune failed: $(backup_tail)"
  backup_record prune 1
  backup_log "prune ok: kept $BACKUP_KEEP_DAILY daily, $BACKUP_KEEP_WEEKLY weekly, $BACKUP_KEEP_MONTHLY monthly"
  echo "backup: pruned — keeping $BACKUP_KEEP_DAILY daily, $BACKUP_KEEP_WEEKLY weekly, $BACKUP_KEEP_MONTHLY monthly"
}

backup_check() {
  backup_begin check
  backup_restic check || backup_fail check "restic check failed: $(backup_tail)"
  backup_record check 1
  backup_log "check ok"
  echo "backup: the repository checks clean"
}

# backup_snapshot_lines — the repository's crew snapshots, oldest first: id,
# time, host. Configuration already loaded; restic's output already masked.
backup_snapshot_lines() {
  if ! backup_restic snapshots --tag "$BACKUP_TAG" --json; then
    echo "  (restic snapshots failed: $(backup_tail))"
    return 1
  fi
  local rows
  rows="$(printf '%s\n' "$BACKUP_OUT" | jq -rR 'fromjson? | .[]? | "  \(.short_id // .id[0:8])  \(.time[0:19] | sub("T"; " "))  \(.hostname)"' 2>/dev/null)" || true
  if [ -n "$rows" ]; then printf '%s\n' "$rows"; else echo "  (no snapshot)"; fi
}

backup_snapshots() {
  backup_begin snapshots
  echo "backup: snapshots in the repository (id, time UTC, host)"
  backup_snapshot_lines || die "backup snapshots: restic snapshots failed"
}

# backup_restore DIR [SNAPSHOT] [HOST] — into a dir of the operator's choosing,
# never over the live stores; then every database is verified against the
# snapshot's MANIFEST.json. The restored tree is the store in clear: it is made 0700 under
# umask 077. --to must not be a symlink (one planted at a guessable path would
# redirect the restore, the chmod and the ownership check alike), its parent
# must exist, and an existing dir someone else owns is refused.
backup_restore() {
  local to="$1" snap="${2:-}" host="${3:-}" abs parent live out rc=0 owner
  umask 077
  while [ "${#to}" -gt 1 ] && [ "${to%/}" != "$to" ]; do to="${to%/}"; done
  [ -n "$to" ] || usage_error "backup restore --to: empty"
  [ ! -L "$to" ] || die "backup restore --to $to: a symlink — restore into a real dir of your own (mktemp -d)"
  parent="$(dirname -- "$to")"
  [ -d "$parent" ] || die "backup restore --to $to: $parent does not exist — make the dir first (mktemp -d)"
  abs="$(cd -- "$parent" && pwd -P)" || die "backup restore --to $to: cannot enter $parent"
  abs="${abs%/}/$(basename -- "$to")"
  if [ -e "$abs" ]; then
    [ -d "$abs" ] || die "backup restore --to $abs: not a directory"
    owner="$(stat -c %u "$abs")"
    [ "$owner" = "$(id -u)" ] ||
      die "backup restore --to $abs: owned by uid $owner, not by $(id -un) — restore into a dir of your own (mktemp -d)"
    [ -z "$(ls -A "$abs" 2>/dev/null)" ] ||
      die "backup restore --to $abs: not empty — restore into a new or empty directory"
  fi
  for live in "$(fleets_dir)" "$HOST_STATE_DIR" "$CREW_DATA_DIR"; do
    [ -d "$live" ] || continue
    live="$(realpath -- "$live")"
    case "$abs/" in "$live"/*)
      usage_error "backup restore --to $abs: inside the live $live — restore somewhere else, then move files in with the service stopped" ;;
    esac
  done
  backup_begin restore
  # mkdir refuses what exists, so nothing can be swapped in between the checks
  # above and this; an existing dir is ours, checked above, and not a link.
  if [ -d "$abs" ] && [ ! -L "$abs" ]; then
    chmod 0700 "$abs" || backup_fail restore "cannot chmod $abs"
  else
    mkdir -m 0700 "$abs" || backup_fail restore "cannot create $abs"
  fi
  # The latest snapshot is THIS host's by default (run tags it --host
  # "$(hostname)"), so a repository other hosts share never hands the drill
  # theirs; --host names another, the old machine when restoring onto a new one.
  [ -n "$host" ] || host="$(backup_host)"
  local -a pick=(latest --host "$host")
  [ -z "$snap" ] || pick=("$snap")
  if ! backup_restic restore "${pick[@]}" --tag "$BACKUP_TAG" --target "$abs"; then
    local why
    why="$(backup_tail)"
    if [ -z "$snap" ]; then
      echo "backup: no snapshot of host '$host' restored ($why). The repository holds:"
      # A repository that cannot list either (down, bad password) must still
      # reach backup_fail below: set -e would otherwise end the run unrecorded.
      backup_snapshot_lines || true
      echo "backup: restore another host's latest with --host <name>, or one snapshot with --snapshot <id>"
    fi
    backup_fail restore "restic restore failed: $why"
  fi
  echo "backup: restored snapshot ${snap:-latest of $host} into $abs"
  out="$(backup_py verify --root "$abs" --live "fleets=$(fleets_dir)" --live "state=$HOST_STATE_DIR")" || rc=$?
  printf '%s\n' "$out"
  if [ "$rc" -ne 0 ]; then backup_fail restore "the restored tree did not verify: $(grep -m1 '^FAIL' <<<"$out")"; fi
  backup_record restore 1
  backup_log "restore ok: ${snap:-latest} into $abs, verified"
  echo "backup: verified — every database passes integrity_check and holds the rows it was backed up with"
}
