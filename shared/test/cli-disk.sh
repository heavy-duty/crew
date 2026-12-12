#!/usr/bin/env bash
# shared/test/cli-disk.sh — the disk guard (#993), offline.
#
# Three halves. The pure rules, sourced beside stand-ins: a pool figure read
# in either of incus's spellings, the level against the marks (the operator's
# D9: 75 and 90), what a prune keeps, when a trim is due, the snapshot gate.
# Then `crew disk`, `crew host --json`, `crew status` and the host pass against
# a fixture fleet with shims for box and incus: the survey and its gap, a trim
# recorded, a prune past the warn mark that keeps `armed` and the golds, the
# sentinel's two findings, and the critical mark holding every candidate.
# Last, the operator's root itemizer (pool-holders.sh) over a fixture pool
# tree with btrfs and incus stubbed, and its record feeding the survey.
# shellcheck disable=SC2030,SC2031,SC2016  # the pure half runs in its own subshell on purpose; the greps match literal $name
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
unset CREW_DISK_POOL CREW_TICK_SOURCE CREW_DISK_TRIMS_PER_PASS CREW_DISK_TRIM_TIMEOUT_S
unset CREW_FLEET CREW_FLEETS_DIR CREW_ROSTER CREW_FLOOR_STORE CREW_FLEET_WALK CREW_SCHED_RUN CREW_SCHED_INTERNAL
TMP="$(mktemp -d)"
trap '[ -n "${KEEP_TMP:-}" ] || rm -rf "$TMP"' EXIT
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
CLI="$ROOT/cli/crew"
G=$((1024 ** 3))

# The incus stand-in: the pool's figures from $DS/pool ("total used"), in
# --bytes or, with $DS/human, in the human spelling an older incus prints.
SHIM="$TMP/shim"; DS="$TMP/ds"; mkdir -p "$SHIM" "$DS"
export DS
cat >"$SHIM/incus" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "profile device get box-profile root pool") echo default ;;
  "storage info "*)
    [ -f "$DS/pool" ] || exit 1
    read -r total used <"$DS/pool"
    case "$*" in
      *--bytes*) [ -f "$DS/human" ] && { echo "Error: unknown flag: --bytes" >&2; exit 1; }
                 printf 'info:\n  description: ""\n  driver: btrfs\n  name: %s\n  space used: %s\n  total space: %s\nused by: {}\n' "$3" "$used" "$total" ;;
      *) printf 'info:\n  driver: btrfs\n  space used: %s\n  total space: %s\n' "$(cat "$DS/human")" "700.00GiB" ;;
    esac ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$SHIM/incus"

# ── the pure rules ─────────────────────────────────────────────────────────
(
  PASS=0 FAIL=0
  HOST_STATE_DIR="$TMP/pure"; SERVICE_ON=0; CREW_DATA_DIR="$TMP/pure-data"
  export CREW_HOST_CONF="$TMP/pure/host.conf"
  mkdir -p "$HOST_STATE_DIR"
  RESET_LABEL=armed
  PATH="$SHIM:$PATH"
  # shellcheck source=shared/lib/host/size.sh
  source "$ROOT/shared/lib/host/size.sh"
  # shellcheck source=shared/lib/host/policy.sh
  source "$ROOT/shared/lib/host/policy.sh"
  # shellcheck source=shared/lib/host/disk.sh
  source "$ROOT/shared/lib/host/disk.sh"

  t amount-bytes-bare 519156736000 "$(disk_amount_bytes 519156736000)"
  t amount-bytes-with-a-fraction "$((48350 * G / 100))" "$(disk_amount_bytes '483.50GiB')"
  t amount-bytes-decimal-unit 2500000000 "$(disk_amount_bytes '2.5GB')"
  disk_amount_bytes 'lots' >/dev/null 2>&1
  t amount-bytes-refuses-junk 1 "$?"

  t policy-warn-default 75 "$(policy_value DISK_WARN_PCT)"
  t policy-critical-default 90 "$(policy_value DISK_CRITICAL_PCT)"
  t policy-trim-default 24 "$(policy_value DISK_TRIM_HOURS)"
  t policy-refuses-a-mark-of-100 2 "$(policy_set DISK_CRITICAL_PCT=100 2>/dev/null; echo $?)"
  t level-ok "ok 69" "$(disk_level $((4835 * G / 10)) $((700 * G)))"
  t level-warn-at-the-mark "warn 75" "$(disk_level 75 100)"
  t level-warn-below-critical "warn 89" "$(disk_level 89 100)"
  t level-critical-at-the-mark "critical 90" "$(disk_level 90 100)"
  policy_set DISK_WARN_PCT=95 >/dev/null
  t level-a-warn-past-critical-is-no-band "critical 92" "$(disk_level 92 100)"
  t level-a-warn-past-critical-is-no-band-below "ok 89" "$(disk_level 89 100)"
  policy_set DISK_WARN_PCT=75 >/dev/null

  echo "1000 690" >"$DS/pool"
  t pool-read-bytes "1000 690 default" "$(disk_pool_read)"
  t pool-level-now "ok 69" "$(disk_level_now)"
  CREW_DISK_POOL=drillpool
  t pool-name-override drillpool "$(disk_pool_name)"
  unset CREW_DISK_POOL
  touch "$DS/human"; echo '483.50GiB' >"$DS/human"
  t pool-read-human-figures "$((700 * G)) $((48350 * G / 100)) default" "$(disk_pool_read)"
  rm -f "$DS/human" "$DS/pool"
  t pool-unreadable-is-unknown "unknown -" "$(disk_level_now)"
  t gate-unreadable-pool-does-not-refuse 0 "$(disk_snapshot_gate b >/dev/null; echo $?)"
  echo "100 95" >"$DS/pool"
  t gate-critical-refuses 1 "$(disk_snapshot_gate b >/dev/null; echo $?)"
  t gate-says-why 1 "$(disk_snapshot_gate b | grep -c '^  b: REFUSED — the storage pool default is 95% used — critical at 90%, cleared under 88%: no snapshot is cut until then')"
  echo "100 80" >"$DS/pool"
  t gate-warn-cuts 0 "$(disk_snapshot_gate b >/dev/null; echo $?)"

  t prune-keeps-the-keep-list $'pre-upgrade\nmanual' "$(disk_prunable $'armed\nbootstrapped\npristine\ngold-crew-1.2.0\npre-upgrade\nmanual')"
  t prune-nothing-left "" "$(disk_prunable $'armed\nbootstrapped\npristine\ngold-crew-1.2.0')"
  t prune-a-label-only-like-a-kept-one-goes "armed-old" "$(disk_prunable $'armed-old\narmed')"

  # Hysteresis: a level holds until the pool is two points under its mark.
  t hysteresis-89-after-critical-stays-critical "critical 89" "$(disk_level 89 100 critical)"
  t hysteresis-88-after-critical-stays-critical "critical 88" "$(disk_level 88 100 critical)"
  t hysteresis-87-after-critical-clears-to-warn "warn 87" "$(disk_level 87 100 critical)"
  # Critical falling straight past the warn mark lands on warn, never ok, while
  # it is inside warn's own margin.
  t hysteresis-74-after-critical-is-warn "warn 74" "$(disk_level 74 100 critical)"
  t hysteresis-73-after-critical-is-warn "warn 73" "$(disk_level 73 100 critical)"
  t hysteresis-72-after-critical-is-ok "ok 72" "$(disk_level 72 100 critical)"
  t hysteresis-89-from-warn-is-warn "warn 89" "$(disk_level 89 100 warn)"
  t hysteresis-73-after-warn-stays-warn "warn 73" "$(disk_level 73 100 warn)"
  t hysteresis-72-after-warn-clears "ok 72" "$(disk_level 72 100 warn)"
  t hysteresis-74-from-ok-is-ok "ok 74" "$(disk_level 74 100 ok)"
  # Blind after critical is still critical; blind after anything else is unknown.
  mkdir -p "$(disk_dir)"
  rm -f "$DS/pool"
  echo "critical 93 1" >"$(disk_level_file)"
  t blind-after-critical-is-critical "critical ?" "$(disk_level_now)"
  t blind-after-critical-gate-refuses 1 "$(disk_snapshot_gate b | grep -c 'cannot be read; held at critical since 1970-01-01T00:00:01Z (its last reading, past 90%): no snapshot is cut until it reads back under, or the operator releases it (crew disk release)')"
  echo "warn 80 1" >"$(disk_level_file)"
  t blind-after-warn-is-unknown "unknown -" "$(disk_level_now)"
  echo "critical 93 1" >"$(disk_level_file)"
  echo "100 89" >"$DS/pool"
  t level-now-carries-hysteresis "critical 89" "$(disk_level_now)"
  rm -f "$(disk_level_file)"
  t level-now-without-a-record "warn 89" "$(disk_level_now)"

  t trim-due-when-never 0 "$(disk_trim_due b; echo $?)"
  mkdir -p "$(disk_dir)/trim"
  echo "$(date +%s) 2026-12-09T00:00:00Z 0 0" >"$(disk_trim_file b)"
  t trim-not-due-when-recent 1 "$(disk_trim_due b; echo $?)"
  echo "$(( $(date +%s) - 25 * 3600 )) 2026-12-08T00:00:00Z 0 0" >"$(disk_trim_file b)"
  t trim-due-past-the-period 0 "$(disk_trim_due b; echo $?)"
  policy_set DISK_TRIM_HOURS=0 >/dev/null
  t trim-schedule-off 1 "$(disk_trim_due b; echo $?)"

  DISK_LEVEL=warn
  t admission-free-below-critical "" "$(disk_admission_hold)"
  DISK_LEVEL=critical DISK_PCT=93
  t admission-held-at-critical "disk: the storage pool is 93% used — critical at 90%, cleared under 88% — nothing that grows disk is admitted" "$(disk_admission_hold)"
  DISK_PCT="?"
  echo "critical 93 1" >"$(disk_level_file)"
  t admission-held-blind "disk: the storage pool cannot be read; held at critical since 1970-01-01T00:00:01Z (past 90%) — nothing that grows disk is admitted (crew disk release)" "$(disk_admission_hold)"
  t human-figure 22.5GiB "$(disk_human $((22 * G + G / 2)))"
  t human-null "?" "$(disk_human null)"
  echo "pure $PASS $FAIL"
) >"$TMP/pure.out"
grep -v '^pure ' "$TMP/pure.out"
read -r _ p f < <(grep '^pure ' "$TMP/pure.out")
PASS=$((PASS + ${p:-0})); FAIL=$((FAIL + ${f:-1}))

# ── the CLI against a fixture fleet ────────────────────────────────────────
# shellcheck source=shared/lib/platform.sh
source "$ROOT/shared/lib/platform.sh"
export CREW_PLATFORM_BOX_MIN
export CREW_DATA_DIR="$TMP/data" CREW_HOST_STATE_DIR="$TMP/data/state" CREW_FLEETS_DIR="$TMP/data/fleets"
export CREW_HOST_CONF="$TMP/data/host.conf"
export CREW_HOST_CPUS=32 CREW_HOST_MEM_BYTES=$((64 * G)) CREW_HOST_MEM_AVAILABLE_BYTES=$((60 * G))
STATE="$CREW_HOST_STATE_DIR"
FLEETS="$CREW_FLEETS_DIR"
mkdir -p "$STATE"
# The boxes: <box>.state (stopped when absent), <box>.snaps "name size" lines
# (size -1: incus cannot say), <box>.used the root disk's usage. Every
# mutating call lands in $DS/calls.
cat >"$SHIM/box" <<'EOF'
#!/usr/bin/env bash
set -u
cmd="${1:-}"; shift || true
boxes="a-build a-tri stray"
state_of() { cat "$DS/$1.state" 2>/dev/null || echo stopped; }
case "$cmd" in
  --version|-V) printf 'box %s (/opt/box/versions/%s)\n' "$CREW_PLATFORM_BOX_MIN" "$CREW_PLATFORM_BOX_MIN" ;;
  list)
    if [ "${1:-}" = --json ]; then
      printf '['; sep=""; for n in $boxes; do printf '%s{"name":"%s","status":"%s"}' "$sep" "$n" "$(state_of "$n")"; sep=,; done; printf ']\n'
    else printf 'NAME\n'; printf '%s\n' $boxes; fi ;;
  info)
    name="$1"
    [ ! -f "$DS/traceinfo" ] || echo "info $name" >>"$DS/calls"
    # A start that races a sleep: running from the Nth read on.
    if [ -f "$DS/$name.runafter" ]; then
      k=$(( $(cat "$DS/$name.reads" 2>/dev/null || echo 0) + 1 )); echo "$k" >"$DS/$name.reads"
      [ "$k" -le "$(cat "$DS/$name.runafter")" ] || echo running >"$DS/$name.state"
    fi
    if [ "${2:-}" = --json ]; then
      snaps="$(awk '{ printf "%s{\"name\":\"%s\",\"created_at\":\"2026-12-01T00:00:00Z\",\"size\":%s}", (NR > 1 ? "," : ""), $1, $2 }' "$DS/$name.snaps" 2>/dev/null)"
      printf '[{"name":"%s","status":"%s","last_used_at":"%s","expanded_config":{"limits.cpu":"2","limits.memory":"4GiB"},"expanded_devices":{"root":{"size":"30GiB"}},"state":{"status":"%s","disk":{"root":{"usage":%s}}},"snapshots":[%s]}]\n' \
        "$name" "$(state_of "$name")" "$(cat "$DS/$name.lastused" 2>/dev/null || echo 2026-12-01T00:00:00Z)" "$(state_of "$name")" "$(cat "$DS/$name.used" 2>/dev/null || echo 0)" "$snaps"
    else
      printf 'NAME %s\n\nSNAPSHOTS\n' "$name"; awk '{ print "  " $1 }' "$DS/$name.snaps" 2>/dev/null
      printf '\nClone one: box new --name <new> --from %s/<label>\n' "$name"
    fi ;;
  incus)
    name="$1"; shift; [ "${1:-}" = -- ] && shift
    case "$*" in
      "snapshot delete {} "*) echo "delete $name ${*: -1}" >>"$DS/calls"; sed -i "/^${*: -1} /d" "$DS/$name.snaps" ;;
      "exec {} -- fstrim -av") echo "trim $name" >>"$DS/calls"
        [ -f "$DS/$name.trimfail" ] && { echo "fstrim: /: the discard operation is not supported" >&2; exit 1; }
        printf '/boot/efi: 0 B (0 bytes) trimmed on /dev/sda15\n/: 1 GiB (1073741824 bytes) trimmed on /dev/sda1\n' ;;
      *) exit 0 ;;
    esac ;;
  snapshot) echo "snap $1 ${2:-}" >>"$DS/calls" ;;
  start) echo "start $1" >>"$DS/calls"; echo running >"$DS/$1.state"; date -u +%Y-%m-%dT%H:%M:%SZ >"$DS/$1.lastused" ;;
  restore) echo "restore $1 $2" >>"$DS/calls"; [ -f "$DS/restorefail" ] && exit 1; echo $((1024 ** 3)) >"$DS/$1.used" ;;
  down) echo "down $1" >>"$DS/calls"; [ -f "$DS/downfail" ] && exit 1; echo stopped >"$DS/$1.state" ;;
  new) echo "new $*" >>"$DS/calls" ;;
  exec)
    name="$1"; script="${*: -1}"
    case "$script" in
      *'.crew-stage.'*)
        case "$script" in *'.memory-restore.tar'*) f="$DS/$name.memtar" tag=putmem ;; *) f="$DS/$name.put" tag=put ;; esac
        cat >"$f"
        [ -f "$DS/execok" ] && [ "$(state_of "$name")" = running ] || exit 1
        echo "$tag $name" >>"$DS/calls"; exit 0 ;;
    esac
    cat >/dev/null 2>&1 || true
    [ -f "$DS/execok" ] && [ "$(state_of "$name")" = running ] || exit 1
    case "$script" in
      *SLEEP_PRESERVE_LOCK_WAIT_S*) echo "preserve $name" >>"$DS/calls"
        case "$script" in *"SLEEP_PRESERVE_HOLD_S=360"*) echo "preserve-hands-on $name" >>"$DS/calls" ;; esac
        { [ -f "$DS/preservefail" ] || [ -f "$DS/$name.preservefail" ]; } && { echo "FAILED /home/x/duty/trees/r/build-1: its uncommitted work could not be pushed (wip/build/1)"; exit 1; }
        cat "$DS/$name.preserve-out" 2>/dev/null || echo "preserved 0" ;;
      *'.memory-restore.tar'*) echo "writeback $name" >>"$DS/calls"; [ -f "$DS/wbfail" ] && { echo nope; exit 0; }
        case "$script" in *'.memory-pending ]'*) echo "writeback-guarded $name" >>"$DS/calls"; [ -f "$DS/ransince" ] && { echo ran-since; exit 0; } ;; esac
        echo restored ;;
      *'.wake-reason'*) echo "wake $name" >>"$DS/calls" ;;
      true) exit 0 ;;
      *'flock -n "$lock" true'*) if [ -f "$DS/busy" ]; then echo "busy 30"; else echo "idle 0"; fi ;;
      *'echo "::logstart"'*) echo "drain $name" >>"$DS/calls"; [ -f "$DS/drainfail" ] && exit 1
        held=""
        case "$script" in *PROBE_HOLD_LOCK=1*) echo "drain-held $name" >>"$DS/calls"; held="::lockheld $(cat "$DS/$name.held" 2>/dev/null || echo 1)" ;; esac
        case "$script" in *"PROBE_HOLD_S=360"*) echo "drain-holds-360 $name" >>"$DS/calls" ;; esac
        [ ! -f "$DS/slowdrain" ] || sleep 2
        printf '::engine 9.9.9\n::now 2026-12-04T10:00:00Z\n::dirtytrees %s\n' "$(cat "$DS/$name.dirty" 2>/dev/null || echo 0)"
        [ -z "$held" ] || echo "$held"
        printf '::logstart\n::logend\n' ;;
      *'.crew-stop-hold'*) echo "release $name" >>"$DS/calls" ;;
      *'tar -C "$HOME/duty" -cf -'*) echo "setaside $name" >>"$DS/calls"
        if [ -f "$DS/badtar" ]; then printf 'box-state'; else mkdir -p "$DS/duty-$name"; echo m >"$DS/duty-$name/.seen-triage"; tar -C "$DS/duty-$name" -cf - .; fi ;;
      *'.idle-ticks'*) echo 0 ;;
      *'df -Pk'*) echo 10485760 ;;
      *) exit 1 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$SHIM/box"
export PATH="$SHIM:$PATH"
capture() { OUT="$(bash "$CLI" "$@" 2>&1)"; RC=$?; [ -z "${DBG:-}" ] || printf "### crew %s (rc %s)\n%s\n" "$*" "$RC" "$OUT" >>"$DBG"; }
calls() { grep -c "^$1" "$DS/calls" 2>/dev/null || true; }

bash "$CLI" init --fleet a >/dev/null 2>&1
printf 'a-build claude builder\na-tri claude triage\n' >>"$FLEETS/a/fleet.roster"
echo FLEET_REPO=o/a >>"$FLEETS/a/fleet.conf"
printf 'FLEET_MAX_RUNNING=4\nIDLE_TICKS_BEFORE_STOP=3\nHOST_TICK_READY_S=1\n' >>"$FLEETS/a/fleet.conf"
: >"$DS/calls"
echo running >"$DS/a-build.state"
echo $((23 * G)) >"$DS/a-build.used"; echo $((3 * G)) >"$DS/a-tri.used"; echo $((1 * G)) >"$DS/stray.used"
printf 'armed %s\ngold-crew-1.2.0 %s\nmanual %s\n' $((2 * G)) $((1 * G)) -1 >"$DS/a-build.snaps"
printf 'armed %s\n' $((1 * G)) >"$DS/a-tri.snaps"
echo "$((100 * G)) $((60 * G))" >"$DS/pool"

capture disk --json
t disk-json-exits-0 0 "$RC"
t disk-json-level-ok ok "$(jq -r .level <<<"$OUT")"
t disk-json-pool-pct 60 "$(jq -r .pool.pct <<<"$OUT")"
t disk-json-marks "75 90" "$(jq -r '"\(.marks.warn_pct) \(.marks.critical_pct)"' <<<"$OUT")"
t disk-json-instances-sum-every-box $((27 * G)) "$(jq -r .instances_bytes <<<"$OUT")"
t disk-json-a-snapshot-incus-cannot-size-is-unknown null "$(jq -r '.boxes[] | select(.box == "a-build") | .snapshot_bytes' <<<"$OUT")"
t disk-json-snapshots-sum-what-is-known $((1 * G)) "$(jq -r .snapshots_bytes <<<"$OUT")"
t disk-json-names-the-unsized a-build "$(jq -r '.unknown_snapshot_sizes | join(",")' <<<"$OUT")"
t disk-json-gap $((32 * G)) "$(jq -r .gap_bytes <<<"$OUT")"
t disk-json-members-carry-their-fleet "a builder" "$(jq -r '.boxes[] | select(.box == "a-build") | "\(.fleet) \(.role)"' <<<"$OUT")"
t disk-json-a-stray-box-is-no-member false "$(jq -r '.boxes[] | select(.box == "stray") | .member' <<<"$OUT")"
t disk-json-cap $((30 * G)) "$(jq -r '.boxes[] | select(.box == "a-tri") | .cap_bytes' <<<"$OUT")"
t disk-json-is-the-survey-written "$(jq -c 'del(.at)' <<<"$OUT")" "$(jq -c 'del(.at)' "$STATE/disk/survey.json")"

capture disk
t disk-text-pool-line 1 "$(grep -c '^disk — pool default: 60GiB of 100GiB (60%) · OK (warn 75% · critical 90%)$' <<<"$OUT")"
t disk-text-gap-line 1 "$(grep -c 'GAP 32GiB held by nothing an instance accounts for' <<<"$OUT")"
t disk-text-a-row-per-box 3 "$(grep -cE '^  (a-build|a-tri|stray) ' <<<"$OUT")"
t disk-text-sizes-the-snapshots 1 "$(grep -c 'armed=2GiB,gold-crew-1.2.0=1GiB,manual=?' <<<"$OUT")"
t disk-text-names-the-itemizer 1 "$(grep -c 'pool-holders.sh' <<<"$OUT")"

capture disk trim a-build
t trim-exits-0 0 "$RC"
t trim-runs-fstrim-in-the-guest 1 "$(calls 'trim a-build')"
t trim-says-what-it-gave-back 1 "$(grep -c '^  a-build: trimmed — 1GiB discarded to the pool$' <<<"$OUT")"
t trim-is-recorded "1073741824 0" "$(awk '{print $3, $4}' "$STATE/disk/trim/a-build")"
capture disk trim a-tri
t trim-skips-a-stopped-box 1 "$(grep -c 'not running' <<<"$OUT")"
touch "$DS/a-build.trimfail"
capture disk trim a-build
t trim-failure-exits-1 1 "$RC"
t trim-failure-is-recorded 1 "$(awk '{print $4}' "$STATE/disk/trim/a-build")"
rm -f "$DS/a-build.trimfail"
capture disk trim
t trim-without-a-box-is-a-usage-error 2 "$RC"
# A record cut short (a disk that filled mid-write, a hand edit) never costs
# the host reading: host --json still answers, with the disk in it.
cp "$STATE/disk/trim/a-build" "$TMP/trim.keep"
printf '1733700000 2026-12-09T' >"$STATE/disk/trim/a-build"
capture disk --json
t truncated-trim-disk-json-exits-0 0 "$RC"
t truncated-trim-reads-as-unknown "null null" "$(jq -r '.boxes[] | select(.box == "a-build") | "\(.last_trim.bytes) \(.last_trim.rc)"' <<<"$OUT")"
capture host --json
t truncated-trim-host-json-exits-0 0 "$RC"
t truncated-trim-host-json-carries-the-disk ok "$(jq -r .disk.level <<<"$OUT")"
capture status a-build
t truncated-trim-status-exits-0 0 "$RC"
printf 'garbage\n' >"$STATE/disk/trim/a-build"
capture host --json
t garbage-trim-host-json-exits-0 0 "$RC"
cp "$TMP/trim.keep" "$STATE/disk/trim/a-build"
# The record is written whole: no temporary is left beside it.
t trim-record-leaves-no-temporary 0 "$(find "$STATE/disk/trim" -name '*.tmp.*' | wc -l | tr -d ' ')"

# crew host carries the last survey a pass (or crew disk) wrote — no live
# survey, so it asks no box again — and null when there is none, or it is not
# JSON.
capture host --json
t host-json-carries-the-disk ok "$(jq -r .disk.level <<<"$OUT")"
t host-json-disk-gap $((32 * G)) "$(jq -r .disk.gap_bytes <<<"$OUT")"
t host-json-disk-is-the-written-survey "$(jq -c . "$STATE/disk/survey.json")" "$(jq -c .disk <<<"$OUT")"
mv "$STATE/disk/survey.json" "$TMP/survey.keep"
capture host --json
t host-json-without-a-survey-is-null "0 null" "$RC $(jq -c .disk <<<"$OUT")"
echo '{"at": 1, "boxes": [' >"$STATE/disk/survey.json"
capture host --json
t host-json-with-a-broken-survey-is-null "0 null" "$RC $(jq -c .disk <<<"$OUT")"
capture host
t host-text-without-a-readable-survey-says-so 1 "$(grep -c '^disk — no survey yet' <<<"$OUT")"
mv "$TMP/survey.keep" "$STATE/disk/survey.json"
capture host
t host-text-shows-the-gap 1 "$(grep -c 'GAP 32GiB' <<<"$OUT")"
t host-text-says-whose-survey 1 "$(grep -c "^  (the last host pass's survey, at 20" <<<"$OUT")"
capture status
t status-shows-the-pool 1 "$(grep -c '^disk — pool default: ' <<<"$OUT")"
t status-lists-members-only 0 "$(grep -c '^  stray ' <<<"$OUT")"
t status-shows-the-last-trim 1 "$(grep -E '^  a-build ' <<<"$OUT" | grep -c 'FAILED rc 1')"
capture status a-tri
t status-box-disk-line 1 "$(grep -c '^disk: 3GiB used of a 30GiB cap · snapshots: armed 1GiB · last trim: never$' <<<"$OUT")"

# The host pass runs the guard: a board with a triage item makes a-tri a
# candidate, so the pass (and the guard at its top) runs every tick.
cat >"$SHIM/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "auth status") exit 0 ;;
  "issue list") printf 'I 7 2026-12-04T08:00:00Z needs-triage -\n'; exit 0 ;;
  "pr list"|"api graphql") exit 0 ;;
  *) exit 1 ;;
esac
GH
chmod +x "$SHIM/gh"
for b in a-build a-tri; do
  CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" init >/dev/null
  printf '::engine 9.9.9\n::now 2026-12-04T09:00:00Z\n::statefiles .identity\n::filestart .identity\n%s\n::fileend\n::logstart\n::logend\n' "$b-bot" \
    | CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" ingest --box "$b" >/dev/null
done

# ok, dry: the due trim is said and not run; nothing is pruned or held.
rm -f "$STATE/disk/trim/a-build"; : >"$DS/calls"
capture tick --dry-run
t guard-dry-run-says-the-trim-due 1 "$(grep -c '^  a-build: trim due$' <<<"$OUT")"
t guard-dry-run-trims-nothing 0 "$(calls trim)"
t guard-ok-is-quiet 0 "$(grep -c '^disk:' <<<"$OUT")"
t admission-ok-starts-the-candidate 1 "$(grep -c '^  a-tri: starting why=' <<<"$OUT")"

# Past the warn mark, for real: the prune keeps armed and the gold, the due
# member is trimmed, the survey is written.
echo "$((100 * G)) $((80 * G))" >"$DS/pool"
capture tick
t guard-warn-is-said 1 "$(grep -c '^disk: pool default is 80% used (80GiB of 100GiB) — WARN (warn 75% · critical 90%)$' <<<"$OUT")"
t guard-warn-prunes-the-manual-snapshot 1 "$(calls 'delete a-build manual')"
t guard-warn-keeps-armed 0 "$(calls 'delete a-build armed')"
t guard-warn-keeps-the-gold 0 "$(calls 'delete a-build gold-')"
t guard-warn-trims-the-due-member 1 "$(calls 'trim a-build')"
t guard-warn-trims-no-stopped-member 0 "$(calls 'trim a-tri')"
t guard-warn-writes-the-survey warn "$(jq -r .level "$STATE/disk/survey.json")"
t guard-warn-still-admits 1 "$(grep -c '^  a-tri: starting why=' <<<"$OUT")"

# Past the critical mark: every candidate held, for the disk, and no room made.
echo stopped >"$DS/a-tri.state"
echo "$((100 * G)) $((95 * G))" >"$DS/pool"
capture tick --dry-run
t guard-critical-says-growth-stops 1 "$(grep -c 'past its critical mark: nothing is admitted and no snapshot is cut' <<<"$OUT")"
t admission-critical-holds-the-candidate 1 "$(grep -c '^  a-tri: held — disk: the storage pool is 95% used — critical at 90%' <<<"$OUT")"
t admission-critical-starts-nothing 0 "$(grep -c 'starting why=' <<<"$OUT")"

# The sentinel: warn opens disk-warn alone; critical opens disk-critical
# beside it, needing a human; back to warn clears only the critical.
sentinel() { python3 "$ROOT/fleet-floor/server/floor/sentinel.py" run --state "$STATE" --store "a=$FLEETS/a"; }
rm -rf "$STATE/sentinel"
echo "$((100 * G)) $((80 * G))" >"$DS/pool"; bash "$CLI" disk --json >/dev/null 2>&1
S="$(sentinel)"
t sentinel-warn-opens-disk-warn 1 "$(grep -c '^opened	warn	disk-warn:default	' <<<"$S")"
t sentinel-warn-no-critical 0 "$(grep -c 'disk-critical' <<<"$S")"
echo "$((100 * G)) $((93 * G))" >"$DS/pool"; bash "$CLI" disk --json >/dev/null 2>&1
S="$(sentinel)"
t sentinel-critical-opens-disk-critical 1 "$(grep -c '^opened	critical	disk-critical:default	' <<<"$S")"
t sentinel-critical-needs-a-human true "$(jq -r '."disk-critical:default".needs_human' "$STATE/sentinel/findings.json")"
t sentinel-critical-names-the-gap 1 "$(jq -r '."disk-critical:default".what' "$STATE/sentinel/findings.json" | grep -c 'is a gap')"
t sentinel-warn-stays-open 0 "$(grep -c 'disk-warn' <<<"$S")"
echo "$((100 * G)) $((80 * G))" >"$DS/pool"; bash "$CLI" disk --json >/dev/null 2>&1
S="$(sentinel)"
t sentinel-back-under-clears-the-critical 1 "$(grep -c '^cleared	critical	disk-critical:default	' <<<"$S")"
t sentinel-back-under-keeps-the-warn true "$(jq -r 'has("disk-warn:default")' "$STATE/sentinel/findings.json")"
# Blind is not back under: a stale survey, or one whose pool could not be
# read, keeps the open finding open and opens disk-blind beside it.
jq '.at = 1' "$STATE/disk/survey.json" >"$STATE/disk/survey.tmp" && mv "$STATE/disk/survey.tmp" "$STATE/disk/survey.json"
S="$(sentinel)"
t sentinel-a-stale-survey-clears-nothing 0 "$(grep -c '^cleared' <<<"$S")"
t sentinel-a-stale-survey-keeps-the-warn true "$(jq -r 'has("disk-warn:default")' "$STATE/sentinel/findings.json")"
t sentinel-a-stale-survey-opens-disk-blind 1 "$(grep -c '^opened	warn	disk-blind:default	' <<<"$S")"
# The fixture command reads the open set too: over a stale survey, only what
# was open makes the findings, so it must answer disk-warn (kept) here.
t disk-py-cli-keeps-what-was-open "disk-blind disk-warn" "$(python3 "$ROOT/fleet-floor/server/floor/disk.py" findings --state "$STATE" | jq -r '[.[].kind] | sort | join(" ")')"
echo "$((100 * G)) $((93 * G))" >"$DS/pool"; bash "$CLI" disk --json >/dev/null 2>&1
S="$(sentinel)"
t sentinel-a-fresh-reading-clears-disk-blind 1 "$(grep -c '^cleared	warn	disk-blind:default	' <<<"$S")"
rm -f "$DS/pool"; bash "$CLI" disk --json >/dev/null 2>&1
S="$(sentinel)"
t sentinel-an-unreadable-pool-keeps-the-critical true "$(jq -r 'has("disk-critical:default")' "$STATE/sentinel/findings.json")"
t sentinel-an-unreadable-pool-clears-nothing 0 "$(grep -c '^cleared' <<<"$S")"
t sentinel-an-unreadable-pool-opens-disk-blind 1 "$(grep -c '^opened	warn	disk-blind:default	' <<<"$S")"
rm -rf "$STATE/sentinel"
S="$(sentinel)"
t sentinel-blind-with-nothing-open-opens-nothing 0 "$(grep -c 'disk-' <<<"$S")"
rm -rf "$STATE/sentinel"

# Hysteresis and blindness through the host pass. A real pass at 95% records
# critical; 89% stays critical; 87% clears it to warn; a pool that cannot be
# read after critical holds as critical.
echo stopped >"$DS/a-tri.state"
echo "$((100 * G)) $((95 * G))" >"$DS/pool"
capture tick
t guard-records-the-level critical "$(awk '{print $1}' "$STATE/disk/level")"
echo "$((100 * G)) $((89 * G))" >"$DS/pool"
capture tick --dry-run
t hysteresis-tick-89-after-critical-holds 1 "$(grep -c '^  a-tri: held — disk: the storage pool is 89% used — critical at 90%, cleared under 88%' <<<"$OUT")"
# ONE LEVEL: what the floor and the sentinel are told is what the gates hold.
capture disk gate a-tri
t gate-89-after-critical-refuses 1 "$RC"
capture disk --json
t survey-89-after-critical-is-the-gates-level critical "$(jq -r .level <<<"$OUT")"
rm -rf "$STATE/sentinel"; sentinel >/dev/null
t sentinel-89-after-critical-holds-disk-critical true "$(jq -r 'has("disk-critical:default")' "$STATE/sentinel/findings.json")"
echo "$((100 * G)) $((87 * G))" >"$DS/pool"
capture tick --dry-run
t hysteresis-tick-87-clears-the-hold 0 "$(grep -c 'held — disk:' <<<"$OUT")"
t hysteresis-tick-87-is-warn 1 "$(grep -c '^disk: pool default is 87% used .* — WARN' <<<"$OUT")"
capture disk gate a-tri
t gate-87-after-critical-passes 0 "$RC"
capture disk --json
t survey-87-after-critical-is-the-gates-level warn "$(jq -r .level <<<"$OUT")"
sentinel >/dev/null
t sentinel-87-after-critical-clears-disk-critical false "$(jq -r 'has("disk-critical:default")' "$STATE/sentinel/findings.json")"
rm -rf "$STATE/sentinel"
rm -f "$DS/pool"
capture tick --dry-run
t blind-tick-after-critical-says-so 1 "$(grep -c '^disk: pool default cannot be read — HELD at critical since 20' <<<"$OUT")"
t blind-tick-after-critical-holds 1 "$(grep -c '^  a-tri: held — disk: the storage pool cannot be read; held at critical since 20.*(crew disk release)' <<<"$OUT")"
t blind-tick-prunes-nothing 0 "$(grep -c 'would delete\|pruned' <<<"$OUT")"

# THE HELD LEVEL IS VISIBLE: the survey, crew disk, the host JSON and the
# refusal all say it is held, since when, and how it is released.
capture disk --json
t held-survey-level critical "$(jq -r .level <<<"$OUT")"
t held-survey-held true "$(jq -r .held <<<"$OUT")"
t held-survey-since "$(date -u -d "@$(awk '{print $3}' "$STATE/disk/level")" +%Y-%m-%dT%H:%M:%SZ)" "$(jq -r .held_since <<<"$OUT")"
t held-survey-last-readable "critical 95" "$(jq -r '"\(.last_readable.level) \(.last_readable.pct)"' <<<"$OUT")"
capture disk
t held-disk-text-says-held 1 "$(grep -c '^disk — pool default: HELD at critical since 20.*: pool unreadable (last read 95%).*crew disk release$' <<<"$OUT")"
capture host --json
t held-host-json-says-held "critical true" "$(jq -r '"\(.disk.level) \(.disk.held)"' <<<"$OUT")"
capture disk gate a-tri
t held-gate-refuses 1 "$RC"
t held-gate-names-the-release 1 "$(grep -c 'or the operator releases it (crew disk release)' <<<"$OUT")"
# The gate's output contract the floor reads: rc 1 and a REFUSED line.
t gate-contract-refusal-says-REFUSED 1 "$(grep -c '^  a-tri: REFUSED — ' <<<"$OUT")"
# A lost findings.json still alerts: the held level opens disk-critical.
rm -rf "$STATE/sentinel"
S="$(sentinel)"
t held-sentinel-opens-disk-critical 1 "$(grep -c '^opened	critical	disk-critical:default	' <<<"$S")"
t held-sentinel-opens-disk-blind 1 "$(grep -c '^opened	warn	disk-blind:default	' <<<"$S")"
t held-disk-py-cli-shows-disk-blind 1 "$(python3 "$ROOT/fleet-floor/server/floor/disk.py" findings --state "$STATE" | jq '[.[] | select(.kind == "disk-blind")] | length')"
# THE ESCAPE HATCH: crew disk release clears it, logs who and when — but
# only on the tick's OWN proof that it is blind: two host passes in a row that
# ran and could not read the pool. This shell's blindness proves nothing.
CREW_ACTOR=op-tester capture disk release
t release-refused-without-blind-passes 1 "$RC"
t release-refused-says-why 1 "$(grep -c '^  REFUSED — the service tick has not itself been blind for 2 passes in a row (0 so far)' <<<"$OUT")"
t release-refused-at-0-names-the-unit-check 1 "$(grep -c 'An older crew-tick unit never counts blind passes: run `sudo crew service check`' <<<"$OUT")"
t release-refused-keeps-the-level critical "$(awk '{print $1}' "$STATE/disk/level")"
t release-refused-logs-nothing 0 "$([ -s "$STATE/disk/release.log" ] && echo 1 || echo 0)"
# Ticks SKIPPED for the maintenance lock never read the pool: an old level
# file and skipped ticks are not blindness.
read -r lv lp _ <"$STATE/disk/level"; echo "$lv $lp $(( $(date +%s) - 3600 ))" >"$STATE/disk/level"
exec {LOCKFD}>>"$STATE/.host-maintenance.lock"; flock "$LOCKFD"   # this shell holds the lock
capture tick; t skipped-tick-is-skipped 1 "$(grep -c '^tick: SKIPPED — the host maintenance lock is held' <<<"$OUT")"
capture tick
flock -u "$LOCKFD"; exec {LOCKFD}>&-
t skipped-ticks-note-no-blind-pass 0 "$([ -e "$STATE/disk/blind" ] && echo 1 || echo 0)"
CREW_ACTOR=op-tester capture disk release
t release-refused-after-skipped-ticks-and-an-old-level 1 "$RC"
# A `crew tick` from a shell is that shell again: its blind passes never count.
capture tick
capture tick
t manual-blind-ticks-do-not-count 0 "$([ -e "$STATE/disk/blind" ] && echo 1 || echo 0)"
CREW_ACTOR=op-tester capture disk release
t release-refused-after-manual-blind-ticks 1 "$RC"
t release-refused-names-the-service-tick 1 "$(grep -c 'release after the service tick has failed to read it twice' <<<"$OUT")"
# A dry run counts nothing either, even from the timer.
CREW_TICK_SOURCE=timer capture tick --dry-run
t blind-dry-run-leaves-no-blind-file 0 "$([ -e "$STATE/disk/blind" ] && echo 1 || echo 0)"
# One service-timer blind pass is not two.
CREW_TICK_SOURCE=timer capture tick
t blind-pass-is-counted "1 timer" "$(awk '{print $2, $3}' "$STATE/disk/blind")"
CREW_ACTOR=op-tester capture disk release
t release-refused-after-one-blind-pass 1 "$RC"
# A manual blind pass neither adds nor clears.
capture tick
t manual-blind-tick-neither-adds-nor-clears 1 "$(awk '{print $2}' "$STATE/disk/blind")"
# A reading from ANY pass clears the count — a manual one here (95%: still
# critical, freshly read).
echo "$((100 * G)) $((95 * G))" >"$DS/pool"
capture tick
t a-manual-reading-clears-the-blind-count 0 "$([ -e "$STATE/disk/blind" ] && echo 1 || echo 0)"
rm -f "$DS/pool"
CREW_TICK_SOURCE=timer capture tick
CREW_ACTOR=op-tester capture disk release
t release-refused-after-a-reading-between 1 "$RC"
t release-refused-after-a-reading-says-1 1 "$(grep -c '(1 so far)' <<<"$OUT")"
t release-refused-at-1-does-not-blame-the-unit 0 "$(grep -c 'An older crew-tick unit' <<<"$OUT")"
# A count too long to be a number refuses (never an error that lets it through).
cp "$STATE/disk/blind" "$TMP/blind.keep"
echo "1 99999999999999999999 timer" >"$STATE/disk/blind"
CREW_ACTOR=op-tester capture disk release
t release-refused-on-an-overlong-count 1 "$RC"
t release-overlong-count-logs-nothing 0 "$([ -s "$STATE/disk/release.log" ] && echo 1 || echo 0)"
cp "$TMP/blind.keep" "$STATE/disk/blind"
# Two service-timer blind passes in a row: the service is blind, and it releases.
CREW_TICK_SOURCE=timer capture tick
t blind-passes-two-in-a-row 2 "$(awk '{print $2}' "$STATE/disk/blind")"
echo stopped >"$DS/a-tri.state"
CREW_ACTOR=op-tester capture disk release
t release-exits-0 0 "$RC"
t release-says-released 1 "$(grep -c '^  released: the critical level held since 20.* is cleared, by op-tester' <<<"$OUT")"
t release-logs-who 1 "$(grep -c ' by=op-tester held=critical,95,' "$STATE/disk/release.log")"
t release-clears-the-level 0 "$([ -e "$STATE/disk/level" ] && echo 1 || echo 0)"
t release-rewrites-the-stored-survey "false op-tester" "$(jq -r '"\(.held) \(.released.by)"' "$STATE/disk/survey.json")"
capture disk gate a-tri
t release-gate-passes 0 "$RC"
capture tick --dry-run
t release-tick-holds-nothing-for-the-disk 0 "$(grep -c 'held — disk:' <<<"$OUT")"
capture disk --json
t release-survey "unknown false op-tester" "$(jq -r '"\(.level) \(.held) \(.released.by)"' <<<"$OUT")"
S="$(sentinel)"
t release-sentinel-clears-disk-critical 1 "$(grep -c '^cleared	critical	disk-critical:default	' <<<"$S")"
t release-sentinel-keeps-disk-blind-saying-so 1 "$(jq -r '."disk-blind:default".what' "$STATE/sentinel/findings.json" | grep -c 'released by op-tester')"
rm -rf "$STATE/sentinel"
capture disk release
t release-twice-has-nothing-to-release 1 "$(grep -c 'nothing to release: no level is held' <<<"$OUT")"
echo "$((100 * G)) $((50 * G))" >"$DS/pool"
capture disk release
t release-a-readable-pool-has-nothing-to-release 1 "$(grep -c 'nothing to release: the pool default reads now' <<<"$OUT")"
capture disk gate a-tri
t gate-contract-pass-is-rc-0 0 "$RC"
t gate-contract-pass-says-nothing "" "$OUT"
# A release the pool has since overtaken is not shown: a tick reads it again,
# then it goes blind (not held: its last reading was ok) — no release named.
capture tick
rm -f "$DS/pool"
capture disk --json
t release-overtaken-is-not-shown "null unknown false" "$(jq -r '"\(.released) \(.level) \(.held)"' <<<"$OUT")"
echo stopped >"$DS/a-tri.state"   # that tick admitted it; the gates below need it stopped
capture disk gate
t gate-without-a-box-is-a-usage-error 2 "$RC"

# Every verb that grows the pool asks the gate first, at critical: the gold,
# a new box, a start, an upgrade's wake. Nothing reaches box.
echo "$((100 * G)) $((95 * G))" >"$DS/pool"
: >"$DS/calls"
capture gold a-build --force
t gate-gold-at-critical-refuses 1 "$RC"
t gate-gold-at-critical-says-why 1 "$(grep -c '^  a-build: REFUSED — the storage pool default is 95% used' <<<"$OUT")"
t gate-gold-at-critical-cuts-nothing 0 "$(calls 'snap a-build')"
t gate-gold-at-critical-trims-nothing 0 "$(calls 'trim a-build')"
capture new --role builder --agent claude --name a-new --fleet a
t gate-new-at-critical-refuses 1 "$(grep -c '^  a-new: REFUSED — the storage pool default is 95% used.*no box is created' <<<"$OUT")"
t gate-new-at-critical-creates-nothing 0 "$(calls 'new ')"
capture start a-tri
t gate-start-at-critical-starts-nothing 0 "$(calls 'start a-tri')"
t gate-start-at-critical-says-the-tick-will 1 "$(grep -c 'a-tri: on duty; the host tick starts it once the pool is back under' <<<"$OUT")"
capture upgrade a-tri
t gate-upgrade-at-critical-wakes-nothing 0 "$(calls 'start a-tri')"
t gate-upgrade-at-critical-says-skipped 1 "$(grep -c 'upgrade SKIPPED on a-tri' <<<"$OUT")"
# crew up past a refused box: a missing box FIRST is held, and the roster goes
# on — the running box after it is still reached, and the summary is printed.
cp "$FLEETS/a/fleet.roster" "$TMP/roster.keep"
{ echo "a-miss claude builder"; cat "$TMP/roster.keep"; } >"$FLEETS/a/fleet.roster"
: >"$DS/calls"
capture up --fleet a
t up-at-critical-holds-the-missing-box 1 "$(grep -c '^  a-miss: REFUSED — the storage pool default is 95% used.*no box is created' <<<"$OUT")"
t up-at-critical-creates-nothing 0 "$(calls 'new ')"
t up-at-critical-starts-nothing 0 "$(calls 'start ')"
t up-at-critical-reaches-the-running-box-after 1 "$(grep -c 'a-build' <<<"$OUT" | awk '{print ($1 > 0)}')"
t up-at-critical-prints-its-summary 1 "$(grep -c '^up: 2 box(es) HELD by the disk guard — the pool is past its critical mark: a-miss, a-tri$' <<<"$OUT")"
# ONLY a held box in scope: up must not exit 0 on a box it never created.
capture up a-miss --fleet a
t up-only-a-held-box-exits-1 1 "$RC"
t up-only-a-held-box-says-held 1 "$(grep -c '^up: 1 box(es) HELD by the disk guard' <<<"$OUT")"
# The dry run honours the gate: it says WOULD hold, never WOULD create/start.
capture up --dry-run --fleet a
t up-dry-run-at-critical-holds-the-missing-box 1 "$(grep -c '^a-miss: WOULD hold (disk critical) — no box is created$' <<<"$OUT")"
t up-dry-run-at-critical-holds-the-stopped-box 1 "$(grep -c '^a-tri: WOULD hold (disk critical) — not started$' <<<"$OUT")"
t up-dry-run-at-critical-creates-and-starts-nothing 0 "$(grep -c 'WOULD create\|WOULD start' <<<"$OUT")"
t up-dry-run-at-critical-counts-the-held 1 "$(grep -c '^up --dry-run: 0 would be created, 0 started, .* hired, 2 held by the disk guard$' <<<"$OUT")"
capture create-all --fleet a
t create-all-at-critical-holds-and-goes-on 1 "$(grep -c '^create-all: 1 HELD by the disk guard (a-miss)' <<<"$OUT")"
t create-all-at-critical-counts-the-rest 1 "$(grep -c '0 created, 2 existing, 0 failed' <<<"$OUT")"
t create-all-at-critical-exits-1 1 "$RC"
cp "$TMP/roster.keep" "$FLEETS/a/fleet.roster"
# Back under: the gold is cut, and its trim comes before its snapshot.
echo "$((100 * G)) $((50 * G))" >"$DS/pool"
: >"$DS/calls"
capture gold a-build --force
t gate-gold-under-the-mark-cuts 0 "$RC"
t gate-gold-trims-then-snapshots "trim a-build|snap a-build gold-crew-" "$(grep -E '^(trim|snap) a-build' "$DS/calls" | sed 's/gold-crew-.*/gold-crew-/' | paste -sd'|' -)"

# The trims a pass takes are capped, the longest untrimmed first: the rest wait.
echo running >"$DS/a-tri.state"
rm -f "$STATE/disk/trim/a-tri"
echo "$(( $(date +%s) - 30 * 3600 )) 2026-12-08T00:00:00Z 0 0" >"$STATE/disk/trim/a-build"
CREW_DISK_TRIMS_PER_PASS=1 capture tick --dry-run
t trim-cap-takes-the-never-trimmed-first 1 "$(grep -c '^  a-tri: trim due$' <<<"$OUT")"
t trim-cap-leaves-the-rest 0 "$(grep -c '^  a-build: trim due$' <<<"$OUT")"
t trim-cap-says-what-waits 1 "$(grep -c '^  1 more trim(s) due — taken in the next passes, 1 at a time$' <<<"$OUT")"
echo stopped >"$DS/a-tri.state"


# ── pool-holders.sh: the operator's root itemizer ─────────────────────────
MNT="$TMP/pool"; HB="$TMP/hbin"; mkdir -p "$HB"; export HB_DF_FAIL="$TMP/hb-df-fail"
mkdir -p "$MNT/virtual-machines/a-build" "$MNT/virtual-machines/user-1000_a-tri" "$MNT/virtual-machines/gone" \
  "$MNT/virtual-machines-snapshots/a-build/armed" "$MNT/virtual-machines-snapshots/a-build/manual" \
  "$MNT/images/abc123" "$MNT/images/dead00" "$MNT/custom/default_scratch"
dd if=/dev/zero of="$MNT/virtual-machines/a-build/root.img" bs=1M count=2 status=none
cat >"$HB/btrfs" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "filesystem du")
    p="${*: -1}"; p="${p%/}"
    case "$p" in
      # A real shape: a-build and its two snapshots share 16G of base blocks.
      # Each sees them in its Total; the mount counts them once in Set shared.
      */virtual-machines/a-build) t=$((23 << 30)) e=$((7 << 30)) sh=$((16 << 30)) ;;
      */virtual-machines/user-1000_a-tri) t=$((3 << 30)) e=$((3 << 30)) sh=- ;;
      */virtual-machines/gone) t=$((9 << 30)) e=$((9 << 30)) sh=- ;;
      */a-build/armed) t=$((18 << 30)) e=$((2 << 30)) sh=$((16 << 30)) ;;
      */a-build/manual) t=$((21 << 30)) e=$((5 << 30)) sh=$((16 << 30)) ;;
      */images/abc123) t=$((1 << 30)) e=$((1 << 30)) sh=- ;;
      */images/dead00) t=$((4 << 30)) e=$((4 << 30)) sh=- ;;
      */custom/default_scratch) t=$((1 << 30)) e=$((1 << 30)) sh=- ;;
      # The mount: Total 80G (the 16G counted three times), Exclusive 32G,
      # Set shared 16G once — 48G on disk.
      *) t=$((80 << 30)) e=$((32 << 30)) sh=$((16 << 30)) ;;
    esac
    printf '     Total   Exclusive  Set shared  Filename\n%s %s %s %s\n' "$t" "$e" "$sh" "$p" ;;
  "filesystem usage") printf 'Overall:\n    Device size:\t\t%s\n    Device allocated:\t\t%s\n    Used:\t\t\t%s\n' $((100 << 30)) $((70 << 30)) $((60 << 30)) ;;
esac
EOF
cat >"$HB/incus" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "profile device get box-profile root pool") echo default ;;
  "storage info default --bytes") printf 'info:\n  driver: btrfs\n  space used: %s\n  total space: %s\n' $((60 << 30)) $((100 << 30)) ;;
  "list --all-projects --format json") printf '[{"name":"a-build","project":"default","status":"Running"},{"name":"a-tri","project":"user-1000","status":"Stopped"}]\n' ;;
  "image list --all-projects --format json") printf '[{"fingerprint":"abc123"}]\n' ;;
  "exec a-build --project default -- df -B1 --output=used /") [ -f "$HB_DF_FAIL" ] && exit 1; printf '  Used\n4096\n' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$HB/btrfs" "$HB/incus"
H="$(PATH="$HB:$PATH" CREW_POOL_HOLDERS_NOROOT=1 bash "$ROOT/shared/lib/host/pool-holders.sh" --mount "$MNT" --json --record "$STATE/disk")"
t holders-exits-0 0 "$?"
t holders-names-the-instances "a-build a-tri" "$(jq -r '[.items[] | select(.category == "instance") | .instance] | sort | join(" ")' <<<"$H")"
t holders-reads-the-project-prefix user-1000 "$(jq -r '.items[] | select(.instance == "a-tri") | .project' <<<"$H")"
t holders-snapshots-by-exclusive $((5 << 30)) "$(jq -r '.snapshots["a-build/manual"]' <<<"$H")"
t holders-orphans "images/dead00 virtual-machines/gone" "$(jq -r '[.items[] | select(.category == "orphan") | .name] | sort | join(" ")' <<<"$H")"
t holders-images 1 "$(jq -r '.by_category.image.n' <<<"$H")"
t holders-custom-volumes 1 "$(jq -r '.by_category.custom.n' <<<"$H")"
t holders-untrimmed-is-allocated-past-the-guests-use 1 "$(jq -r '.items[] | select(.instance == "a-build") | (.untrimmed_bytes > 0 and .guest_used_bytes == 4096)' <<<"$H" | grep -c true)"
t holders-a-stopped-vm-has-no-untrimmed-figure null "$(jq -r '.items[] | select(.instance == "a-tri") | .untrimmed_bytes' <<<"$H")"
t holders-chunk-slack $((10 << 30)) "$(jq -r .filesystem.chunk_slack_bytes <<<"$H")"
t holders-on-disk-is-exclusive-plus-shared-once $((48 << 30)) "$(jq -r .on_disk_bytes <<<"$H")"
t holders-referenced-counts-each-shared-copy $((80 << 30)) "$(jq -r .referenced_bytes <<<"$H")"
t holders-unexplained-is-used-past-on-disk $((12 << 30)) "$(jq -r .unexplained_bytes <<<"$H")"
t holders-record-is-world-readable 644 "$(stat -c %a "$STATE/disk/holders.json")"
HT="$(PATH="$HB:$PATH" CREW_POOL_HOLDERS_NOROOT=1 bash "$ROOT/shared/lib/host/pool-holders.sh" --mount "$MNT")"
t holders-text-names-the-largest-exclusive-first 1 "$(grep -m1 -E '^  (instance|orphan|snapshot|image|custom) ' <<<"$HT" | grep -c 'virtual-machines/gone')"
t holders-text-unexplained-line 1 "$(grep -c '^UNEXPLAINED: 12GiB' <<<"$HT")"
# A guest that does not answer df is that VM's untrimmed figure unknown, and
# the run goes on.
touch "$HB_DF_FAIL"
HU="$(PATH="$HB:$PATH" CREW_POOL_HOLDERS_NOROOT=1 bash "$ROOT/shared/lib/host/pool-holders.sh" --mount "$MNT" --json)"
t holders-df-failure-still-exits-0 0 "$?"
t holders-df-failure-marks-the-vm-unknown "null untrimmed unknown: the guest did not answer df" "$(jq -r '.items[] | select(.category == "instance" and .instance == "a-build") | "\(.untrimmed_bytes) \(.note)"' <<<"$HU")"
t holders-df-failure-keeps-the-rest a-tri "$(jq -r '.items[] | select(.instance == "a-tri") | .instance' <<<"$HU")"
rm -f "$HB_DF_FAIL"
HR="$(PATH="$HB:$PATH" bash "$ROOT/shared/lib/host/pool-holders.sh" --mount "$MNT" 2>&1)"
t holders-refuses-without-root "$([ "$(id -u)" -eq 0 ] && echo 0 || echo 1)" "$(grep -c 'run as root' <<<"$HR")"

# The record fills the snapshot incus could not size (the warn tick above
# pruned it from the box; it is back, still unsized by incus).
echo "manual -1" >>"$DS/a-build.snaps"
echo "$((100 * G)) $((60 * G))" >"$DS/pool"
capture disk --json
t survey-takes-the-recorded-snapshot-size $((5 << 30)) "$(jq -r '.boxes[] | select(.box == "a-build") | .snapshots[] | select(.name == "manual") | .size_bytes' <<<"$OUT")"
t survey-no-unsized-snapshot-left "" "$(jq -r '.unknown_snapshot_sizes | join(",")' <<<"$OUT")"
t survey-says-when-root-itemized 1 "$(jq -r '.holders.at' <<<"$OUT" | grep -c '^20')"

# ── deep sleep (#993 B2) ───────────────────────────────────────────────────
# The pure rules: thresholds, the roster's sleep= token, the wake spread.
(
  HOST_STATE_DIR="$TMP/sleep-pure"; mkdir -p "$HOST_STATE_DIR"
  export CREW_HOST_CONF="$TMP/sleep-pure/host.conf"
  # shellcheck source=shared/lib/host/policy.sh
  source "$ROOT/shared/lib/host/policy.sh"
  # shellcheck source=shared/lib/host/sleep.sh
  source "$ROOT/shared/lib/host/sleep.sh"
  echo "seconds-7d $(sleep_seconds 7d)"
  echo "seconds-36h $(sleep_seconds 36h)"
  echo "seconds-0 $(sleep_seconds 0)"
  sleep_seconds never >/dev/null; echo "seconds-never-rc $?"
  sleep_seconds 7w >/dev/null; echo "seconds-junk-rc $?"
  printf 'x claude triage sleep=3d\ny claude triage sleep=never\nz claude triage\nw claude triage sleep=soon\nv claude triage sleep=0\n' >"$HOST_STATE_DIR/roster"
  echo "after-token $(sleep_after_of "$HOST_STATE_DIR/roster" x)"
  sleep_after_of "$HOST_STATE_DIR/roster" y >/dev/null; echo "after-never-rc $?"
  sleep_after_of "$HOST_STATE_DIR/roster" w >/dev/null; echo "after-junk-rc $?"
  echo "after-default $(sleep_after_of "$HOST_STATE_DIR/roster" z)"
  sleep_after_of "$HOST_STATE_DIR/roster" v >/dev/null; echo "after-zero-token-rc $?"
  ( policy_set DEEP_SLEEP_AFTER=0 >/dev/null 2>&1; sleep_after_of "$HOST_STATE_DIR/roster" z >/dev/null; echo "after-zero-policy-rc $?"; rm -f "$CREW_HOST_CONF" )
  # A drain counts, a clean stop proves, a start since spends the proof.
  box() { [ "$1" = info ] && printf '[{"last_used_at":"%s"}]\n' "${FAKE_LAST_USED:-2026-12-01T00:00:00Z}"; }
  sleep_note_drain q 0 1; sleep_note_stop q 1
  sleep_drain_fresh q; echo "fresh-after-a-clean-stop-rc $?"
  FAKE_LAST_USED="$(date -u -d '+1 minute' +%Y-%m-%dT%H:%M:%SZ)" sleep_drain_fresh q; echo "fresh-after-a-start-rc $?"
  sleep_note_drain q 2 1; sleep_note_stop q 1
  sleep_drain_fresh q; echo "fresh-after-a-dirty-drain-rc $?"
  sleep_note_drain q 0 1; sleep_note_stop q 0
  sleep_drain_fresh q; echo "fresh-after-an-undrained-stop-rc $?"
  sleep_note_drain q 0 1; printf '%s 0 1\n' $(( $(date +%s) - 3600 )) >"$HOST_STATE_DIR/sleep/drain/q"; sleep_note_stop q 1
  sleep_drain_fresh q; echo "fresh-after-a-stale-drain-rc $?"
  # A clean count from a drain that did not hold the duty lock proves nothing
  # (a duty could run between it and the stop).
  sleep_note_drain q 0 0; sleep_note_stop q 1
  sleep_drain_fresh q; echo "fresh-after-an-unheld-drain-rc $?"
  sleep_note_drain q junk; echo "drain-junk-is-unknown $(awk '{print $2}' "$HOST_STATE_DIR/sleep/drain/q")"
  unset -f box
  echo "policy-default $(policy_value DEEP_SLEEP_AFTER) $(policy_value DEEP_SLEEP_WARN_AFTER) $(policy_value DEEP_SLEEP_PER_PASS) $(policy_value DEEP_SLEEP_WAKES_PER_PASS)"
  policy_set DEEP_SLEEP_AFTER=7 >/dev/null 2>&1; echo "policy-refuses-a-bare-number $?"
  echo "wakes-held-0 [$(sleep_wakes_held 0)]"
  echo "wakes-held-1 $(sleep_wakes_held 1 | grep -c 'spread out')"
) >"$TMP/sleep-pure.out" 2>&1
sp() { awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print; exit }' "$TMP/sleep-pure.out"; }
t sleep-seconds-days 604800 "$(sp seconds-7d)"
t sleep-seconds-hours 129600 "$(sp seconds-36h)"
t sleep-seconds-zero-is-off 0 "$(sp seconds-0)"
t sleep-seconds-never-is-no-duration 1 "$(sp seconds-never-rc)"
t sleep-seconds-junk-is-no-duration 1 "$(sp seconds-junk-rc)"
t sleep-after-the-roster-token 259200 "$(sp after-token)"
t sleep-after-never 1 "$(sp after-never-rc)"
t sleep-after-a-junk-token-never-sleeps 1 "$(sp after-junk-rc)"
t sleep-after-the-policy-default 604800 "$(sp after-default)"
t sleep-after-a-zero-token-is-off 1 "$(sp after-zero-token-rc)"
t sleep-after-a-zero-policy-is-off 1 "$(sp after-zero-policy-rc)"
t sleep-fresh-after-a-clean-stop 0 "$(sp fresh-after-a-clean-stop-rc)"
t sleep-fresh-spent-by-a-start-since 1 "$(sp fresh-after-a-start-rc)"
t sleep-fresh-never-after-a-dirty-drain 1 "$(sp fresh-after-a-dirty-drain-rc)"
t sleep-fresh-never-after-an-undrained-stop 1 "$(sp fresh-after-an-undrained-stop-rc)"
t sleep-fresh-never-after-a-stale-drain 1 "$(sp fresh-after-a-stale-drain-rc)"
t sleep-drain-without-a-count-reads-dirty -1 "$(sp drain-junk-is-unknown)"
t sleep-fresh-needs-the-lock-held 1 "$(sp fresh-after-an-unheld-drain-rc)"
t sleep-policy-defaults "7d 24h 2 1" "$(sp policy-default)"
t sleep-policy-refuses-a-bare-number 2 "$(sp policy-refuses-a-bare-number)"
t sleep-wakes-held-under-the-cap "[]" "$(sp wakes-held-0)"
t sleep-wakes-held-at-the-cap 1 "$(sp wakes-held-1)"

# Who may sleep, and how many a pass, with the world stubbed: a chair fleet,
# an off-duty member, a running one and a candidate of this pass are never
# listed; at most DEEP_SLEEP_PER_PASS sleep; past warn the longest idle sleep
# ahead of their threshold and stop once the pool is back under the margin.
(
  HOST_STATE_DIR="$TMP/sleep-cand"; mkdir -p "$HOST_STATE_DIR/fake/cli" "$HOST_STATE_DIR/p" "$HOST_STATE_DIR/c"
  export CREW_HOST_CONF="$HOST_STATE_DIR/host.conf"
  # shellcheck source=shared/lib/host/policy.sh
  source "$ROOT/shared/lib/host/policy.sh"
  # shellcheck source=shared/lib/host/sleep.sh
  source "$ROOT/shared/lib/host/sleep.sh"
  DISK_HYSTERESIS_PTS=2
  printf 'p1 claude triage\np2 claude triage\np3 claude triage\np4 claude triage\np5 claude triage\np6 claude triage\n' >"$HOST_STATE_DIR/p/fleet.roster"
  printf 'c1 claude planner\n' >"$HOST_STATE_DIR/c/fleet.roster"
  CREW_ROOT="$HOST_STATE_DIR/fake"
  printf '#!/usr/bin/env bash\necho "$3 $4" >>"%s/slept"\n' "$HOST_STATE_DIR" >"$CREW_ROOT/cli/crew"; chmod +x "$CREW_ROOT/cli/crew"
  # shellcheck disable=SC2317  # every stub is reached through the module
  {
  sched_fleets() { printf 'proj\t%s\nplanner\t%s\n' "$HOST_STATE_DIR/p" "$HOST_STATE_DIR/c"; }
  sched_is_chair() { [ "$1" = planner ]; }
  roster_names_in() { awk '{print $1}' "$1/fleet.roster"; }
  intent_of() { case "$1" in p4) echo off-duty ;; *) echo on-duty ;; esac; }
  box_state() { case "$1" in p5) echo running ;; *) echo stopped ;; esac; }
  # Idle: p1 20d, p2 15d, p3 10d, p6 30d, c1 40d — all by their newest session.
  store_py() {
    case "$1" in
      memory-held) : ;;
      last-session) local b; b="${3:-}"; case "$b" in p1) d=20 ;; p2) d=15 ;; p3) d=10 ;; p6) d=30 ;; c1) d=40 ;; *) d=10 ;; esac
        date -u -d "$d days ago" +%Y-%m-%dT%H:%M:%SZ ;;
    esac
  }
  disk_marks() { echo "75 90"; }
  disk_pool_read() { echo "100 $(cat "$HOST_STATE_DIR/used" 2>/dev/null || echo 80)"; }
  }
  for b in p1 p2 p3 p4 p5 p6 c1; do mkdir -p "$HOST_STATE_DIR/sleep/seen"; date -d '60 days ago' +%s >"$HOST_STATE_DIR/sleep/seen/$b"; done
  SLEEP_SKIP_BOXES=p6
  echo "listed $(sleep_candidates 1 | awk '{print $3}' | paste -sd, -)"
  : >"$HOST_STATE_DIR/slept"; sleep_pass 0 ok >/dev/null
  echo "cap $(paste -sd, - <"$HOST_STATE_DIR/slept")"
  # Past warn, thresholds of 60d: only the warn-ahead sleep applies, longest
  # idle first, and it stops once the pool reads under 73%.
  printf 'DEEP_SLEEP_AFTER=60d\nDEEP_SLEEP_PER_PASS=5\n' >"$CREW_HOST_CONF"
  : >"$HOST_STATE_DIR/slept"; sleep_pass 0 ok >/dev/null
  echo "ok-under-threshold [$(paste -sd, - <"$HOST_STATE_DIR/slept")]"
  : >"$HOST_STATE_DIR/slept"; echo 80 >"$HOST_STATE_DIR/used"; sleep_pass 0 warn >/dev/null
  echo "warn-ahead-all $(paste -sd, - <"$HOST_STATE_DIR/slept")"
  : >"$HOST_STATE_DIR/slept"; echo 70 >"$HOST_STATE_DIR/used"; sleep_pass 0 warn >/dev/null
  echo "warn-ahead-stops $(paste -sd, - <"$HOST_STATE_DIR/slept")"
  printf 'DEEP_SLEEP_AFTER=0\n' >"$CREW_HOST_CONF"; echo 80 >"$HOST_STATE_DIR/used"
  : >"$HOST_STATE_DIR/slept"; sleep_pass 0 warn >"$HOST_STATE_DIR/zero.out"
  echo "zero-is-off-at-warn [$(paste -sd, - <"$HOST_STATE_DIR/slept")] $(grep -c 'deep sleep is off for it' "$HOST_STATE_DIR/zero.out")"
  # A wake an hour ago is the member's last use, whatever its sessions say.
  mkdir -p "$HOST_STATE_DIR/sleep/woke"; date -d '1 hour ago' +%s >"$HOST_STATE_DIR/sleep/woke/p1"
  echo "woke-counts $(sleep_candidates 1 | awk '$3 == "p1" { print ($1 < 7200) ? "recent" : "stale" }')"
) >"$TMP/sleep-cand.out" 2>&1
sc() { awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print; exit }' "$TMP/sleep-cand.out"; }
t sleep-candidates-longest-idle-first-none-of-the-excluded "p1,p2,p3" "$(sc listed)"
t sleep-pass-cap-per-pass "p1 idle,p2 idle" "$(sc cap)"
t sleep-pass-ok-sleeps-none-under-threshold "[]" "$(sc ok-under-threshold)"
t sleep-pass-warn-ahead-longest-idle-first "p1 pool-warn,p2 pool-warn,p3 pool-warn" "$(sc warn-ahead-all)"
t sleep-pass-warn-ahead-stops-under-the-margin "p1 pool-warn" "$(sc warn-ahead-stops)"
t sleep-pass-zero-is-off-at-warn "[] 3" "$(sc zero-is-off-at-warn)"
t sleep-idle-counts-from-the-last-wake recent "$(sc woke-counts)"

# The fleet: a-tri stopped, idle ten days (its newest session), with an
# `armed` checkpoint recorded at 9.9.9 and a ledger in the store.
STORE_A="$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" path)"
TEN_DAYS_AGO="$(date -u -d '10 days ago' +%Y-%m-%dT%H:%M:%SZ)"
python3 - "$STORE_A" "$TEN_DAYS_AGO" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("INSERT INTO sessions(box, ts_end, kind, key) VALUES('a-tri', ?, 'triage', 'o/a#1')", (sys.argv[2],))
c.execute("INSERT OR REPLACE INTO state_files(box, name, content) VALUES('a-tri', '.seen-triage', 'o/a#1 2026-11-29T00:00:00Z')")
c.commit()
PY
cat >"$SHIM/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in "auth status") exit 0 ;; "issue list"|"pr list"|"api graphql") exit 0 ;; *) exit 1 ;; esac
GH
echo stopped >"$DS/a-tri.state"; echo stopped >"$DS/a-build.state"
echo $((9 * G)) >"$DS/a-tri.used"
printf 'armed %s\n' $((1 * G)) >"$DS/a-tri.snaps"
mkdir -p "$STATE/sleep/seen"; date -d '11 days ago' +%s >"$STATE/sleep/seen/a-tri"; date +%s >"$STATE/sleep/seen/a-build"
echo "$((100 * G)) $((60 * G))" >"$DS/pool"
rm -f "$FLEETS/a/checkpoints/a-tri.conf"
capture disk gate a-tri
: >"$DS/calls"
capture tick
t sleep-refuses-an-unrecorded-checkpoint 1 "$(grep -c '^  a-tri: not deep-slept — its armed checkpoint records no engine version' <<<"$OUT")"
t sleep-refused-restores-nothing 0 "$(calls restore)"
t sleep-refused-holds-no-memory "" "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-held --box a-tri)"
mkdir -p "$FLEETS/a/checkpoints"; printf 'CHECKPOINT_VERSION=9.9.9\n' >"$FLEETS/a/checkpoints/a-tri.conf"
# fresh BOX — its last stop was a clean drain crew made, and it has not
# started since: the sleep goes straight to the restore (the slow path, which
# starts the box to drain and preserve first, is tested on its own below).
fresh() { mkdir -p "$STATE/sleep/clean"; date +%s >"$STATE/sleep/clean/$1"; echo 2026-12-01T00:00:00Z >"$DS/$1.lastused"; }
fresh a-tri

capture tick --dry-run
t sleep-dry-run-says-who 1 "$(grep -c '^  a-tri: would be deep-slept (idle, idle 10d)$' <<<"$OUT")"
t sleep-dry-run-restores-nothing 0 "$(calls restore)"
t sleep-a-member-idle-under-its-threshold-stays 0 "$(grep -c 'a-build: would be deep-slept' <<<"$OUT")"

capture tick
t sleep-restores-armed 1 "$(calls 'restore a-tri armed')"
t sleep-fresh-drain-starts-nothing 0 "$(calls 'start a-tri')"
t sleep-fresh-drain-spends-its-proof 0 "$([ -e "$STATE/sleep/clean/a-tri" ] && echo 1 || echo 0)"
t sleep-says-what-it-did 1 "$(grep -c '^  a-tri: deep-slept (idle, idle 10d) — its disk back to armed (crew@9.9.9), its memory held in the store; it wakes on its next work$' <<<"$OUT")"
t sleep-records-the-sleeper idle "$(awk '{print $2}' "$STATE/sleep/asleep/a-tri")"
t sleep-holds-the-memory 1 "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-held --box a-tri | grep -c '^20')"
t sleep-runs-ahead-of-the-host-pass-summary 1 "$(grep -c 'member(s) deep-slept: the pool reads' <<<"$OUT")"
t sleep-keeps-the-box 0 "$(calls 'rm ')"

capture host --json
t sleep-host-json-lists-the-sleeper "a-tri idle" "$(jq -r '.asleep[] | "\(.box) \(.reason)"' <<<"$OUT")"
t sleep-host-json-marks-its-box true "$(jq -r '.boxes[] | select(.box == "a-tri") | .asleep' <<<"$OUT")"
t sleep-host-json-others-awake false "$(jq -r '.boxes[] | select(.box == "a-build") | .asleep' <<<"$OUT")"
capture status
t sleep-status-row 1 "$(grep -E '^a-tri +deep-sleep ' <<<"$OUT" | grep -c 'deep asleep since 20.* (idle, idle 10d then) — its disk back to armed, its memory in the store')"
capture status a-tri
t sleep-status-box-line 1 "$(grep -c '^deep sleep: asleep since 20' <<<"$OUT")"

# A sleeper is not slept twice, and its held memory is said as sleep, not as
# a reset's owed write-back.
: >"$DS/calls"
capture tick
t sleep-not-twice 0 "$(calls restore)"
t sleep-said-as-sleep 1 "$(grep -c '^  a-tri: deep asleep since 20.* (idle) — its memory is held in the store and written back when it wakes on work$' <<<"$OUT")"
t sleep-not-said-as-a-reset 0 "$(grep -c "a-tri: memory HELD since" <<<"$OUT")"

# The wake at critical is held with every candidate: it grows disk.
cat >"$SHIM/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "auth status") exit 0 ;;
  "issue list") printf 'I 8 2026-12-08T08:00:00Z needs-triage -\n'; exit 0 ;;
  "pr list"|"api graphql") exit 0 ;;
  *) exit 1 ;;
esac
GH
echo "$((100 * G)) $((95 * G))" >"$DS/pool"
capture tick --dry-run
t sleep-wake-held-at-critical 1 "$(grep -c '^  a-tri: held — disk: the storage pool is 95% used' <<<"$OUT")"
capture start a-tri
t sleep-start-held-at-critical 1 "$(grep -c 'REFUSED' <<<"$OUT")"
t sleep-start-at-critical-leaves-it-asleep 1 "$([ -s "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"

# Under the mark it wakes on its work: started, its memory written back under
# its duty lock BEFORE the wake hands it the reason, and awake.
echo "$((100 * G)) $((60 * G))" >"$DS/pool"
touch "$DS/execok"; : >"$DS/calls"
capture tick
t sleep-wake-starts-it 1 "$(calls 'start a-tri')"
t sleep-wake-ships-the-memory 1 "$(calls 'putmem a-tri')"
t sleep-wake-writes-it-back 1 "$(calls 'writeback a-tri')"
t sleep-wake-writes-back-before-the-first-duty 1 "$(awk '/^writeback a-tri/{w=NR} /^wake a-tri/{k=NR} END{print (w && k && w < k) ? 1 : 0}' "$DS/calls")"
t sleep-wake-ships-the-ledger 1 "$(tar -tf "$DS/a-tri.memtar" 2>/dev/null | grep -c 'seen-triage')"
t sleep-wake-says-so 1 "$(grep -c '^  a-tri: awake from deep sleep (asleep since 20' <<<"$OUT")"
t sleep-wake-clears-the-record 0 "$([ -e "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"
t sleep-wake-releases-the-memory "" "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-held --box a-tri)"
t sleep-wake-notes-the-wake 1 "$([ -s "$STATE/sleep/woke/a-tri" ] && echo 1 || echo 0)"

# A write-back that fails keeps it asleep, and stops the box again rather
# than let its cron run a duty with none of its ledgers.
echo stopped >"$DS/a-tri.state"
sleep_rec="$(date +%s) idle 864000"; mkdir -p "$STATE/sleep/asleep"; echo "$sleep_rec" >"$STATE/sleep/asleep/a-tri"
CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box a-tri
rm -f "$DS"/a-tri.memtar; : >"$DS/calls"
cat >"$SHIM/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "auth status") exit 0 ;;
  "issue list") printf 'I 9 2026-12-08T09:00:00Z needs-triage -\n'; exit 0 ;;
  "pr list"|"api graphql") exit 0 ;;
  *) exit 1 ;;
esac
GH
touch "$DS/wbfail"
capture tick
t sleep-wake-failed-writeback-stays-asleep 1 "$([ -s "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"
t sleep-wake-failed-writeback-stops-it-again 1 "$(calls 'down a-tri')"
t sleep-wake-failed-writeback-says-so 1 "$(grep -c 'a-tri: woke from deep sleep, but its memory did not come back from the store (above) — still asleep' <<<"$OUT")"
t sleep-wake-failed-writeback-hands-no-reason 0 "$(calls 'wake a-tri')"
rm -f "$DS/wbfail"

# `crew start` (the floor's Start) wakes a sleeper the same way: its memory
# written back, guarded by its .memory-pending, before anything runs.
: >"$DS/calls"
capture start a-tri
t sleep-crew-start-writes-it-back 1 "$(calls 'writeback a-tri')"
t sleep-crew-start-write-back-is-guarded 1 "$(calls 'writeback-guarded a-tri')"
t sleep-crew-start-clears-the-record 0 "$([ -e "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"
t sleep-crew-start-releases-the-memory "" "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-held --box a-tri)"
echo "$sleep_rec" >"$STATE/sleep/asleep/a-tri"
CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box a-tri

# A sleeper started by another route (here, by hand) is finished by the next
# tick before anything hands it work.
echo running >"$DS/a-tri.state"; : >"$DS/calls"
capture tick
t sleep-running-sleeper-finished-by-the-tick 1 "$(calls 'writeback a-tri')"
t sleep-running-sleeper-awake 0 "$([ -e "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"

# Past the warn mark the longest idle sleep AHEAD of their threshold, down to
# DEEP_SLEEP_WARN_AFTER; a sleep runs at critical (it only shrinks a disk); a
# line that says sleep=never is said and kept.
echo stopped >"$DS/a-tri.state"; rm -f "$STATE/sleep/woke/a-tri"
python3 - "$STORE_A" "$(date -u -d '2 days ago' +%Y-%m-%dT%H:%M:%SZ)" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("DELETE FROM sessions WHERE box='a-tri'")
c.execute("INSERT INTO sessions(box, ts_end, kind, key) VALUES('a-tri', ?, 'triage', 'o/a#2')", (sys.argv[2],))
c.commit()
PY
date -d '3 days ago' +%s >"$STATE/sleep/seen/a-tri"
fresh a-tri
echo "$((100 * G)) $((60 * G))" >"$DS/pool"
capture tick --dry-run
t sleep-ok-keeps-a-member-under-its-threshold 0 "$(grep -c 'a-tri: would be deep-slept' <<<"$OUT")"
sed -i 's/^a-tri claude triage$/a-tri claude triage sleep=never/' "$FLEETS/a/fleet.roster"
echo "$((100 * G)) $((95 * G))" >"$DS/pool"
capture tick --dry-run
t sleep-never-is-said-at-the-mark 1 "$(grep -c '^  a-tri: idle 2d, but deep sleep is off for it (sleep=never or 0 on its line, or DEEP_SLEEP_AFTER=0) — not deep-slept for the pool$' <<<"$OUT")"
# The token is stripped like creds=/model=: both members are still read.
t sleep-never-token-keeps-the-roster-readable 1 "$(grep -c 'nothing-for 2,' <<<"$OUT")"
sed -i 's/^a-tri claude triage sleep=never$/a-tri claude triage/' "$FLEETS/a/fleet.roster"
: >"$DS/calls"
capture tick
t sleep-at-critical-runs 1 "$(calls 'restore a-tri armed')"
t sleep-at-critical-names-the-pool pool-critical "$(awk '{print $2}' "$STATE/sleep/asleep/a-tri")"
t sleep-at-critical-rereads-the-pool 1 "$(grep -c '1 member(s) deep-slept: the pool reads 95% now — CRITICAL' <<<"$OUT")"

# A reset of a sleeper is its wake: the record goes once its memory is back.
echo "$((100 * G)) $((60 * G))" >"$DS/pool"
capture reset a-tri
t sleep-reset-wakes-it 0 "$([ -e "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"
t sleep-reset-says-so 1 "$(grep -c '^  a-tri: it was deep asleep — awake now$' <<<"$OUT")"

# A restore that fails releases the hold and leaves no record.
echo stopped >"$DS/a-tri.state"; rm -f "$STATE/sleep/woke/a-tri"; date -d '11 days ago' +%s >"$STATE/sleep/seen/a-tri"
python3 - "$STORE_A" "$TEN_DAYS_AGO" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("DELETE FROM sessions WHERE box='a-tri'")
c.execute("INSERT INTO sessions(box, ts_end, kind, key) VALUES('a-tri', ?, 'triage', 'o/a#3')", (sys.argv[2],))
c.commit()
PY
cat >"$SHIM/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in "auth status") exit 0 ;; "issue list"|"pr list"|"api graphql") exit 0 ;; *) exit 1 ;; esac
GH
touch "$DS/restorefail"
fresh a-tri
capture tick
t sleep-failed-restore-says-so 1 "$(grep -c '^  a-tri: deep sleep FAILED — the restore to armed did not take' <<<"$OUT")"
t sleep-failed-restore-leaves-no-record 0 "$([ -e "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"
t sleep-failed-restore-releases-the-hold "" "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-held --box a-tri)"
rm -f "$DS/restorefail"

# The host trims a box whose engine cleaned up since its last trim first,
# due or not (its .trim-owed, as the store pulled it).
echo running >"$DS/a-build.state"
date +%s >"$TMP/now"; printf '%s 0 1073741824 0\n' "$(cat "$TMP/now")" >"$STATE/disk/trim/a-build"
: >"$DS/calls"
capture tick --dry-run
t trim-owed-none-means-not-due 0 "$(grep -c '^  a-build: trim due$' <<<"$OUT")"
python3 - "$STORE_A" "$(( $(cat "$TMP/now") + 60 ))" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("INSERT OR REPLACE INTO state_files(box, name, content) VALUES('a-build', '.trim-owed', ? || ' 5368709120')", (sys.argv[2],))
c.commit()
PY
capture tick --dry-run
t trim-owed-goes-first 1 "$(grep -c '^  a-build: trim due$' <<<"$OUT")"

# ── deep sleep, r1: never sleep undrained state ───────────────────────────
# A stop crew did not drain (crew down --force, a host reboot, a crash) is
# no proof: the box is started, its trees preserved, drained, stopped, and
# only then restored — in that order.
quiet_gh() {
  cat >"$SHIM/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in "auth status") exit 0 ;; "issue list"|"pr list"|"api graphql") exit 0 ;; *) exit 1 ;; esac
GH
}
quiet_gh
sleep_fixture() { # a-tri stopped, on duty, idle 10 days, awake, its memory free
  rm -f "$STATE/sleep/asleep/a-tri" "$STATE/sleep/woke/a-tri" "$STATE/sleep/clean/a-tri"
  CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-release --box a-tri >/dev/null 2>&1
  echo stopped >"$DS/a-tri.state"; echo stopped >"$DS/a-build.state"
  date -d '11 days ago' +%s >"$STATE/sleep/seen/a-tri"
  python3 - "$STORE_A" "$TEN_DAYS_AGO" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("DELETE FROM sessions WHERE box='a-tri'")
c.execute("INSERT INTO sessions(box, ts_end, kind, key) VALUES('a-tri', ?, 'triage', 'o/a#4')", (sys.argv[2],))
c.execute("INSERT OR REPLACE INTO state_files(box, name, content) VALUES('a-tri', '.seen-triage', 'o/a#1 2026-11-29T00:00:00Z')")
c.commit()
PY
  echo "$((100 * G)) $((60 * G))" >"$DS/pool"
  rm -f "$DS/preservefail" "$DS/drainfail" "$DS/busy" "$DS/a-tri.preserve-out" "$DS/traceinfo"
  rm -f "$DS"/*.preservefail "$DS"/*.held "$DS"/*.runafter "$DS"/*.reads "$DS/a-tri.dirty" "$DS/downfail" "$DS/badtar" "$DS/slowdrain"
  rm -rf "$STATE/sleep/failed" "$STATE/sleep/diverged" "$STATE/sleep/superseded"
  : >"$DS/calls"
}
sleep_fixture
printf 'preserved /home/x/duty/trees/o/build-7 -> fork wip/build/7 abc123 (uncommitted work)\npreserved 1\n' >"$DS/a-tri.preserve-out"
capture tick
t sleep-undrained-says-why 1 "$(grep -c '^  a-tri: its last stop was not a clean drain — started to preserve its trees and drain it before it sleeps$' <<<"$OUT")"
t sleep-undrained-order-start-preserve-drain-stop-restore "start preserve drain down restore" \
  "$(grep -E '^(start|preserve|drain|down|restore) a-tri' "$DS/calls" | awk '{print $1}' | paste -sd' ' -)"
t sleep-undrained-says-what-it-preserved 1 "$(grep -c '^  a-tri: preserved /home/x/duty/trees/o/build-7 -> fork wip/build/7 abc123 (uncommitted work)$' <<<"$OUT")"
t sleep-undrained-preserved-before-the-sleep 1 "$(awk '/a-tri: preserved \//{p=NR} /a-tri: deep-slept/{d=NR} END{print (p && d && p < d) ? 1 : 0}' <<<"$OUT")"
t sleep-undrained-then-asleep 1 "$([ -s "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"

# A clean mark older than the box's last start is spent: the same slow path.
sleep_fixture
mkdir -p "$STATE/sleep/clean"; echo $(( $(date +%s) - 600 )) >"$STATE/sleep/clean/a-tri"; date -u +%Y-%m-%dT%H:%M:%SZ >"$DS/a-tri.lastused"
capture tick
t sleep-started-since-its-clean-stop-drains-again 1 "$(calls 'drain a-tri')"

# Trees that cannot all be preserved: no sleep, the box stopped again.
sleep_fixture; touch "$DS/preservefail"
capture tick
t sleep-failed-preservation-does-not-sleep 0 "$(calls 'restore a-tri')"
t sleep-failed-preservation-drains-nothing 0 "$(calls 'drain a-tri')"
t sleep-failed-preservation-stops-it-again 1 "$(calls 'down a-tri')"
t sleep-failed-preservation-says-why 1 "$(grep -c '^  a-tri: not deep-slept — its trees could not all be preserved (rc 1): FAILED /home/x/duty/trees/r/build-1' <<<"$OUT")"
t sleep-failed-preservation-not-asleep 0 "$([ -e "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"
t sleep-failed-preservation-holds-nothing "" "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-held --box a-tri)"
# ...stamped, and not booted again inside DEEP_SLEEP_RETRY_AFTER (24h): the
# next pass leaves it be.
t sleep-failed-preservation-stamped 1 "$(grep -c 'its trees could not all be preserved' "$STATE/sleep/failed/a-tri" 2>/dev/null)"
: >"$DS/calls"
capture tick
t sleep-failed-not-booted-again 0 "$(calls 'start a-tri')"
t sleep-failed-not-listed-again 0 "$(grep -c 'a-tri: its last stop was not a clean drain' <<<"$OUT")"
# ...shown: crew host --json, crew status, and a sentinel finding.
capture host --json
t sleep-failed-in-host-json "sleep-failed" "$(jq -r '.sleep_trouble[] | select(.box == "a-tri") | .kind' <<<"$OUT")"
t sleep-failed-on-its-box-in-host-json 1 "$(jq -r '[.boxes[] | select(.box == "a-tri") | .sleep_trouble.reason] | map(select(. != null and test("preserved"))) | length' <<<"$OUT")"
capture status a-tri
t sleep-failed-in-status 1 "$(grep -c '^deep sleep: last attempt FAILED at .* its trees could not all be preserved: .*; not tried again until ' <<<"$OUT")"
rm -rf "$STATE/sentinel"
S="$(sentinel)"
t sleep-failed-opens-a-finding 1 "$(grep -c '^opened	warn	sleep-failed:a-tri	' <<<"$S")"
# ...with the retry window at 0, it is tried again; a sleep that lands clears
# the stamp, and the finding with it.
echo 'DEEP_SLEEP_RETRY_AFTER=0' >>"$CREW_HOST_CONF"; rm -f "$DS/preservefail"
capture tick
t sleep-retry-after-zero-tries-again 1 "$(calls 'preserve a-tri')"
t sleep-a-sleep-that-lands-clears-the-stamp 0 "$([ -e "$STATE/sleep/failed/a-tri" ] && echo 1 || echo 0)"
t sleep-a-sleep-that-lands-clears-the-finding false "$(jq -r 'has("sleep-failed:a-tri")' "$STATE/sentinel/findings.json")"
sed -i '/^DEEP_SLEEP_RETRY_AFTER=/d' "$CREW_HOST_CONF"; rm -rf "$STATE/sentinel"

# A failed attempt does not spend the pass's cap: the next member sleeps.
# a-build, idle longest, always fails; a-tri sleeps in the same pass, with
# DEEP_SLEEP_PER_PASS at 1.
sleep_fixture; fresh a-tri
date -d '12 days ago' +%s >"$STATE/sleep/seen/a-build"
python3 - "$STORE_A" "$(date -u -d '12 days ago' +%Y-%m-%dT%H:%M:%SZ)" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("DELETE FROM sessions WHERE box='a-build'")
c.execute("INSERT INTO sessions(box, ts_end, kind, key) VALUES('a-build', ?, 'build', 'o/a#9')", (sys.argv[2],))
c.commit()
PY
touch "$DS/a-build.preservefail"; rm -f "$STATE/sleep/clean/a-build"
cp "$FLEETS/a/checkpoints/a-tri.conf" "$FLEETS/a/checkpoints/a-build.conf"
echo 'DEEP_SLEEP_PER_PASS=1' >>"$CREW_HOST_CONF"
capture tick
t sleep-failure-tried-first 1 "$(calls 'preserve a-build')"
t sleep-failure-does-not-spend-the-cap 1 "$([ -s "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"
sed -i '/^DEEP_SLEEP_PER_PASS=/d' "$CREW_HOST_CONF"
python3 - "$STORE_A" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("DELETE FROM sessions WHERE box='a-build' AND key='o/a#9'"); c.commit()
PY
rm -f "$STATE/sleep/seen/a-build" "$DS/a-build.preservefail" "$FLEETS/a/checkpoints/a-build.conf"

# The start to drain it is weighed like the tick's admission: a host short of
# memory skips it this pass — not started, not stamped as a failure.
sleep_fixture
CREW_HOST_MEM_AVAILABLE_BYTES=$((1 * G)) capture tick
t sleep-drain-start-over-budget-not-started 0 "$(calls 'start a-tri')"
t sleep-drain-start-over-budget-says-so 1 "$(grep -c '^  a-tri: not deep-slept this pass — its last stop was not a clean drain, and the start to drain it does not fit (the host has 1GiB available' <<<"$OUT")"
t sleep-drain-start-over-budget-not-stamped 0 "$([ -e "$STATE/sleep/failed/a-tri" ] && echo 1 || echo 0)"

# A drain that fails: no sleep.
sleep_fixture; touch "$DS/drainfail"
capture tick
t sleep-failed-drain-does-not-sleep 0 "$(calls 'restore a-tri')"
t sleep-failed-drain-says-why 1 "$(grep -c '^  a-tri: not deep-slept — its drain to the store failed; stopped again, as it was$' <<<"$OUT")"
t sleep-failed-drain-not-asleep 0 "$([ -e "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"

# The drain takes the duty lock and keeps it to the stop. One that could not
# (a duty took it after the trees were preserved): left running, not slept,
# and the hold released.
sleep_fixture
capture tick
t sleep-drain-asks-for-the-hold 1 "$(calls 'drain-held a-tri')"
# r3: one hold from the preservation to the stop — the preservation hands its
# lock on, and both ask for a hold that outlives the fresh window.
t sleep-preserve-hands-the-lock-on 1 "$(calls 'preserve-hands-on a-tri')"
t sleep-drain-hold-outlives-the-window 1 "$(calls 'drain-holds-360 a-tri')"
sleep_fixture; echo 0 >"$DS/a-tri.held"
capture tick
t sleep-busy-after-the-drain-does-not-sleep 0 "$(calls 'restore a-tri')"
t sleep-busy-after-the-drain-left-running 0 "$(calls 'down a-tri')"
t sleep-busy-after-the-drain-says-so 1 "$(grep -c '^  a-tri: not deep-slept this pass — a duty took its lock between the preservation and the drain' <<<"$OUT")"
t sleep-busy-after-the-drain-releases-the-hold 1 "$(calls 'release a-tri')"
# ...and it is a skip, not a failure: no stamp, so the next pass tries again.
t sleep-busy-after-the-drain-not-stamped 0 "$([ -e "$STATE/sleep/failed/a-tri" ] && echo 1 || echo 0)"
rm -f "$DS/a-tri.held"
# r3: the drain must count nothing left: work the preservation did not put on
# a remote fails the sleep, stamped, the box stopped again and the hold let go.
sleep_fixture; echo 1 >"$DS/a-tri.dirty"
capture tick
t sleep-work-left-after-preserve-does-not-sleep 0 "$(calls 'restore a-tri')"
t sleep-work-left-after-preserve-says-so 1 "$(grep -c '^  a-tri: not deep-slept — its drain still counted 1 piece(s) of work no remote has after the preservation; stopped again' <<<"$OUT")"
t sleep-work-left-after-preserve-stamped 1 "$([ -e "$STATE/sleep/failed/a-tri" ] && echo 1 || echo 0)"
t sleep-work-left-after-preserve-releases 1 "$(calls 'release a-tri')"
t sleep-work-left-after-preserve-stopped stopped "$(cat "$DS/a-tri.state")"
rm -f "$DS/a-tri.dirty"
# r3: the drain is stamped at its START — a slow drain (2s) leaves the
# window counted from before it ran, not from when the stamp was written.
sleep_fixture; touch "$DS/slowdrain"
capture tick
t sleep-drain-stamped-at-its-start 1 "$(awk -v m="$(stat -c %Y "$STATE/sleep/drain/a-tri")" '{print (m - $1 >= 2) ? 1 : 0}' "$STATE/sleep/drain/a-tri")"
rm -f "$DS/slowdrain"
# r3: a stop that fails lets the hold go, wherever it fails.
sleep_fixture; echo running >"$DS/a-tri.state"; touch "$DS/downfail"
capture stop a-tri
t stop-failed-says-so 1 "$(grep -c '^  a-tri: stop FAILED' <<<"$OUT")"
t stop-failed-releases-the-hold 1 "$(calls 'release a-tri')"
rm -f "$DS/downfail"; bash "$CLI" start a-tri >/dev/null 2>&1; echo stopped >"$DS/a-tri.state"

# A running member is never slept, whatever its idleness.
sleep_fixture; echo running >"$DS/a-tri.state"; fresh a-tri
capture tick --dry-run
t sleep-running-never-listed 0 "$(grep -c 'a-tri: would be deep-slept' <<<"$OUT")"
OUT="$(CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$FLEETS/a" bash "$CLI" tick --sleep a-tri idle 864000 2>&1)"
t sleep-running-refused-by-the-verb 1 "$(grep -c '^  a-tri: not deep-slept — its box is running; only a stopped member sleeps$' <<<"$OUT")"
t sleep-running-restores-nothing 0 "$(calls 'restore a-tri')"

# Off duty: never listed, and refused by the verb.
sleep_fixture; fresh a-tri
CREW_CONFIG_DIR="$FLEETS/a" bash "$CLI" stop a-tri >/dev/null 2>&1
capture tick --dry-run
t sleep-held-by-the-operator-never-listed 0 "$(grep -c 'a-tri: would be deep-slept' <<<"$OUT")"
OUT="$(CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$FLEETS/a" bash "$CLI" tick --sleep a-tri idle 864000 2>&1)"
t sleep-held-by-the-operator-refused 1 "$(grep -c '^  a-tri: not deep-slept — stopped by the operator$' <<<"$OUT")"
bash "$CLI" start a-tri >/dev/null 2>&1; echo stopped >"$DS/a-tri.state"

# The store holds none of its memory: refused (it would wake to nothing).
sleep_fixture; fresh a-tri
python3 - "$STORE_A" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("DELETE FROM state_files WHERE box='a-tri'"); c.commit()
PY
capture tick
t sleep-no-memory-refused 1 "$(grep -c '^  a-tri: not deep-slept — the store holds none of its memory (never drained); it would wake to nothing$' <<<"$OUT")"
t sleep-no-memory-restores-nothing 0 "$(calls 'restore a-tri')"

# Its last wake counts as its last use: woken an hour ago, it is not idle.
sleep_fixture; fresh a-tri
date -d '1 hour ago' +%s >"$STATE/sleep/woke/a-tri"
capture tick --dry-run
t sleep-a-recent-wake-is-not-idle 0 "$(grep -c 'a-tri: would be deep-slept' <<<"$OUT")"

# Past the warn mark (and under critical) a member under its own threshold
# sleeps ahead of it — and AHEAD of the snapshot prune in the same pass.
sleep_fixture; fresh a-tri
python3 - "$STORE_A" "$(date -u -d '2 days ago' +%Y-%m-%dT%H:%M:%SZ)" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("UPDATE sessions SET ts_end=? WHERE box='a-tri'", (sys.argv[2],)); c.commit()
PY
date -d '3 days ago' +%s >"$STATE/sleep/seen/a-tri"
printf 'armed %s\ngold-crew-1.2.0 %s\nmanual2 %s\n' $((2 * G)) $((1 * G)) -1 >"$DS/a-build.snaps"
echo "$((100 * G)) $((80 * G))" >"$DS/pool"
capture tick
t sleep-warn-ahead-at-warn pool-warn "$(awk '{print $2}' "$STATE/sleep/asleep/a-tri" 2>/dev/null)"
t sleep-warn-ahead-before-the-prune 1 "$(awk '/a-tri: deep-slept \(pool-warn/{s=NR} /a-build: pruned snapshot manual2/{p=NR} END{print (s && p && s < p) ? 1 : 0}' <<<"$OUT")"

# A sleeper's timed wakes still wake it (its store copy is its truth, drained
# before the sleep): a due release cut is a reason, on time. Two sleepers due
# at once: one is woken this pass, the other held for the next.
sleep_fixture; fresh a-tri
CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box a-tri
date +%s | awk '{print $1 " idle 864000"}' >"$STATE/sleep/asleep/a-tri"
CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box a-build
date +%s | awk '{print $1 " idle 864000"}' >"$STATE/sleep/asleep/a-build"
python3 - "$STORE_A" "$(( $(date +%s) - 60 ))" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
for b in ("a-tri", "a-build"):
    c.execute("INSERT OR REPLACE INTO state_files(box, name, content) VALUES(?, '.release-due-o_a', ?)", (b, "o/a " + sys.argv[2]))
c.commit()
PY
capture tick
t sleep-timed-wake-is-a-reason 1 "$(grep -cE '^  a-(tri|build): starting why=release#o/a' <<<"$OUT")"
t sleep-second-sleeper-held-for-the-next-pass 1 "$(grep -c 'held — deep sleep: 1 of 1 sleeper(s) woken this pass' <<<"$OUT")"
for b in a-tri a-build; do
  python3 - "$STORE_A" "$b" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("DELETE FROM state_files WHERE box=? AND name='.release-due-o_a'", (sys.argv[2],)); c.commit()
PY
done
rm -f "$STATE/sleep/asleep/a-build"; CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-release --box a-build >/dev/null 2>&1

# A write-back that finds the box already ran (its .memory-pending gone): it
# ran from its checkpoint, blind — the store's copy stays authoritative and
# held. Its trees are pushed, what it ran with is set aside, it is stopped
# again, still asleep, and its wakes are held until the operator recovers it.
sleep_fixture
CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box a-tri
date +%s | awk '{print $1 " idle 864000"}' >"$STATE/sleep/asleep/a-tri"
touch "$DS/ransince"
capture start a-tri
t sleep-ran-since-not-written-over 1 "$(grep -c '^  a-tri: memory NOT written back — its own duty ran before the write-back' <<<"$OUT")"
t sleep-ran-since-says-not-awake 1 "$(grep -c '^  a-tri: NOT awake — its own duty ran from its checkpoint before its memory came back' <<<"$OUT")"
t sleep-ran-since-trees-preserved 1 "$(calls 'preserve a-tri')"
t sleep-ran-since-box-state-set-aside 1 "$(find "$STATE/sleep/superseded" -path '*/a-tri-*/box-duty.tar' 2>/dev/null | grep -c .)"
t sleep-ran-since-stopped-again stopped "$(cat "$DS/a-tri.state")"
t sleep-ran-since-still-asleep 1 "$([ -e "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"
t sleep-ran-since-store-stays-held 1 "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-held --box a-tri | grep -c .)"
t sleep-ran-since-store-memory-intact 1 "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" state --box a-tri --name .seen-triage 2>/dev/null | grep -c 'o/a#1')"
t sleep-ran-since-names-the-recovery 1 "$(grep -c '^  a-tri: recover with: crew disk restore-superseded a-tri --yes' <<<"$OUT")"
t sleep-ran-since-set-aside-is-a-tar 1 "$(tar -tf "$(find "$STATE/sleep/superseded" -path '*/a-tri-*/box-duty.tar' | head -1)" 2>/dev/null | grep -c 'seen-triage')"
rm -f "$DS/ransince"
# ...its wakes are held: crew start refuses, the gate refuses, and the sentinel
# says so.
capture start a-tri
t sleep-diverged-start-refused 1 "$(grep -c 'a-tri: REFUSED — its last wake from deep sleep found it had run without its memory' <<<"$OUT")"
capture disk gate a-tri
t sleep-diverged-gate-refused 1 "$RC"
capture status a-tri
t sleep-diverged-in-status 1 "$(grep -c '^deep sleep: DIVERGED' <<<"$OUT")"
rm -rf "$STATE/sentinel"
S="$(sentinel)"
t sleep-diverged-opens-a-finding 1 "$(grep -c '^opened	warn	sleep-diverged:a-tri	' <<<"$S")"
t sleep-diverged-finding-needs-a-human true "$(jq -r '."sleep-diverged:a-tri".needs_human' "$STATE/sentinel/findings.json")"
# r3: the recovery fails CLOSED — no proof the trees were pushed (no
# preserve.out, or one naming a failure), no set-aside tar that lists, or no
# --yes: refused, the disk untouched.
SL_KEEP="$(find "$STATE/sleep/superseded" -mindepth 1 -maxdepth 1 -name 'a-tri-*' | head -1)"
: >"$DS/calls"
capture disk restore-superseded a-tri
t sleep-restore-superseded-needs-yes 1 "$(grep -c '^  a-tri: REFUSED — this puts its disk back to armed; confirm with: crew disk restore-superseded a-tri --yes' <<<"$OUT")"
t sleep-restore-superseded-needs-yes-untouched 0 "$(calls 'restore a-tri')"
mv "$SL_KEEP/preserve.out" "$SL_KEEP/preserve.keep"
capture disk restore-superseded a-tri --yes
t sleep-restore-superseded-no-preserve-out-refused 1 "$(grep -c '^  a-tri: REFUSED — there is no proof its trees were all pushed' <<<"$OUT")"
t sleep-restore-superseded-no-preserve-out-untouched 0 "$(calls 'restore a-tri')"
printf 'FAILED /x: could not be pushed
preserved 0
' >"$SL_KEEP/preserve.out"
capture disk restore-superseded a-tri --yes
t sleep-restore-superseded-a-failure-refused 1 "$(grep -c '^  a-tri: REFUSED — there is no proof its trees were all pushed' <<<"$OUT")"
mv "$SL_KEEP/preserve.keep" "$SL_KEEP/preserve.out"
mv "$SL_KEEP/box-duty.tar" "$SL_KEEP/box-duty.keep"; printf 'box-state' >"$SL_KEEP/box-duty.tar"
capture disk restore-superseded a-tri --yes
t sleep-restore-superseded-bad-tar-refused 1 "$(grep -c '^  a-tri: REFUSED — what it ran with was not set aside' <<<"$OUT")"
: >"$SL_KEEP/box-duty.tar"
capture disk restore-superseded a-tri --yes
t sleep-restore-superseded-empty-tar-refused 1 "$(grep -c '^  a-tri: REFUSED — what it ran with was not set aside' <<<"$OUT")"
t sleep-restore-superseded-refusals-untouched 0 "$(calls 'restore a-tri')"
mv "$SL_KEEP/box-duty.keep" "$SL_KEEP/box-duty.tar"
# r3: a set-aside copy a diverged member points at is never pruned, however old.
touch -d '40 days ago' "$SL_KEEP"
capture tick
t sleep-superseded-diverged-copy-never-pruned 1 "$([ -d "$SL_KEEP" ] && echo 1 || echo 0)"
# ...and the recovery: back to the checkpoint, the store's memory written
# back, awake.
: >"$DS/calls"
capture disk restore-superseded a-tri --yes
t sleep-restore-superseded-restores "1" "$(calls 'restore a-tri armed')"
t sleep-restore-superseded-writes-back 1 "$(calls 'writeback-guarded a-tri')"
t sleep-restore-superseded-restore-before-start 1 "$(awk '/^restore a-tri/{r=NR} /^start a-tri/{s=NR} END{print (r && s && r < s) ? 1 : 0}' "$DS/calls")"
t sleep-restore-superseded-awake 0 "$([ -e "$STATE/sleep/asleep/a-tri" ] && echo 1 || echo 0)"
t sleep-restore-superseded-clears-the-mark 0 "$([ -e "$STATE/sleep/diverged/a-tri" ] && echo 1 || echo 0)"
S="$(sentinel)"
t sleep-restore-superseded-clears-the-finding 1 "$(grep -c '^cleared	warn	sleep-diverged:a-tri	' <<<"$S")"
rm -rf "$STATE/sentinel"
# ...and the set-aside copies are pruned after SLEEP_SUPERSEDED_KEEP_DAYS.
mkdir -p "$STATE/sleep/superseded/old-1"; touch -d '40 days ago' "$STATE/sleep/superseded/old-1"
capture tick
t sleep-superseded-pruned-after-30-days 0 "$([ -e "$STATE/sleep/superseded/old-1" ] && echo 1 || echo 0)"
t sleep-superseded-recovered-copy-pruned-in-time 0 "$([ -d "$SL_KEEP" ] && echo 1 || echo 0)"
echo stopped >"$DS/a-tri.state"

# Starts that would not write its memory back refuse a sleeper: the floor's
# (they ask crew disk gate), crew restart; crew up leaves it asleep.
sleep_fixture
CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box a-tri
date +%s | awk '{print $1 " idle 864000"}' >"$STATE/sleep/asleep/a-tri"
capture disk gate a-tri
t sleep-gate-refuses-a-sleeper "1 1" "$RC $(grep -c '^  a-tri: REFUSED — deep asleep since .*: it is not started this way, which would not write its memory back; crew start a-tri' <<<"$OUT")"
capture restart a-tri
t sleep-restart-refuses-a-sleeper 1 "$(grep -c 'a-tri: REFUSED — deep asleep since' <<<"$OUT")"
t sleep-restart-starts-nothing 0 "$(calls 'start a-tri')"
capture up
t sleep-up-leaves-it-asleep 1 "$(grep -c '^a-tri: deep asleep — left asleep' <<<"$OUT")"
t sleep-up-starts-nothing 0 "$(calls 'start a-tri')"

# The sleep lock: a sleep in progress refuses the floor's start, and a start
# holding it refuses the sleep.
sleep_fixture; fresh a-tri
mkdir -p "$STATE/sleep/lock"
flock "$STATE/sleep/lock/a-tri" sleep 30 &
LOCKER=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do flock -n "$STATE/sleep/lock/a-tri" true 2>/dev/null || break; sleep 0.2; done
capture disk gate a-tri
t sleep-lock-held-refuses-the-gate 1 "$(grep -c '^  a-tri: REFUSED — a deep sleep of it is in progress' <<<"$OUT")"
OUT="$(CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$FLEETS/a" bash "$CLI" tick --sleep a-tri idle 864000 2>&1)"
t sleep-lock-held-refuses-the-sleep 1 "$(grep -c '^  a-tri: not deep-slept — a start holds its lock right now$' <<<"$OUT")"
t sleep-lock-held-restores-nothing 0 "$(calls 'restore a-tri')"
# A start holding the lock holds the tick's admission of it too (not started).
OUT="$(SLEEP_START_LOCK_WAIT_S=1 bash "$CLI" start a-tri 2>&1)"
t sleep-lock-held-refuses-crew-start 1 "$(grep -c '^  a-tri: not started — a deep sleep of it is in progress' <<<"$OUT")"
mkdir -p "$TMP/admit-run/payload"; printf 'why triage#o/a#31\n' >"$TMP/admit-run/payload/a-tri"
OUT="$(SLEEP_START_LOCK_WAIT_S=1 CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_SCHED_RUN="$TMP/admit-run" CREW_CONFIG_DIR="$FLEETS/a" bash "$CLI" tick --admit a-tri 2>&1)"
t sleep-lock-held-refuses-the-admission 1 "$(grep -c '^  a-tri: not started — a deep sleep of it is in progress; next pass' <<<"$OUT")"
t sleep-lock-held-starts-nothing 0 "$(calls 'start a-tri')"
kill "$LOCKER" 2>/dev/null; wait "$LOCKER" 2>/dev/null
# (the refused crew start held it as stopped: back on duty, box stopped)
bash "$CLI" start a-tri >/dev/null 2>&1; echo stopped >"$DS/a-tri.state"

# The stop is read again under the lock right before the restore: a box that
# started meanwhile is not restored, and its memory is released.
sleep_fixture; fresh a-tri; touch "$DS/traceinfo"
OUT="$(CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$FLEETS/a" bash "$CLI" tick --sleep a-tri idle 864000 2>&1)"
# The reads before the last one ahead of the restore: from then on, running.
SL_READS="$(awk '/^restore a-tri/{exit} /^info a-tri/{n++} END{print n - 1}' "$DS/calls")"
sleep_fixture; fresh a-tri; echo "$SL_READS" >"$DS/a-tri.runafter"
OUT="$(CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$FLEETS/a" bash "$CLI" tick --sleep a-tri idle 864000 2>&1)"
[ -z "${DBG:-}" ] || printf '### started-meanwhile (reads %s)\n%s\n' "$SL_READS" "$OUT" >>"$DBG"
t sleep-started-meanwhile-read-under-the-lock 1 "$([ "$SL_READS" -ge 1 ] && echo 1 || echo 0)"
t sleep-started-meanwhile-not-restored 0 "$(calls 'restore a-tri')"
t sleep-started-meanwhile-says-so 1 "$(grep -c '^  a-tri: not deep-slept — its box is running now (started meanwhile); its memory released$' <<<"$OUT")"
t sleep-started-meanwhile-memory-released "" "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-held --box a-tri)"
rm -f "$DS/a-tri.runafter" "$DS/a-tri.reads"; echo stopped >"$DS/a-tri.state"

# A member with work this very pass is a candidate, never slept by the pass.
sleep_fixture; fresh a-tri
cat >"$SHIM/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "auth status") exit 0 ;;
  "issue list") printf 'I 31 2026-12-09T09:00:00Z needs-triage -\n'; exit 0 ;;
  "pr list"|"api graphql") exit 0 ;;
  *) exit 1 ;;
esac
GH
capture tick --dry-run
t sleep-candidate-of-this-pass-not-slept 0 "$(grep -c 'a-tri: would be deep-slept' <<<"$OUT")"
quiet_gh

# A drain records its tree count, and a stop crew made right after a clean
# one is the proof the next sleep needs.
sleep_fixture; echo running >"$DS/a-build.state"; echo 0 >"$DS/a-build.dirty"
bash "$CLI" drain a-build >/dev/null 2>&1
t sleep-drain-records-its-tree-count 0 "$(awk '{print $2}' "$STATE/sleep/drain/a-build" 2>/dev/null)"
bash "$CLI" stop a-build >/dev/null 2>&1
t sleep-clean-stop-is-the-proof 1 "$([ -s "$STATE/sleep/clean/a-build" ] && echo 1 || echo 0)"
bash "$CLI" start a-build >/dev/null 2>&1; echo 2 >"$DS/a-build.dirty"
bash "$CLI" stop a-build >/dev/null 2>&1
t sleep-a-dirty-drain-proves-nothing 0 "$([ -e "$STATE/sleep/clean/a-build" ] && echo 1 || echo 0)"
bash "$CLI" start a-build >/dev/null 2>&1; rm -f "$DS/a-build.dirty"

# The trim handshake through a REAL pull: the box's .trim-owed rides probe.sh
# into the store, and the host trims that box first.
GUEST="$TMP/guest-pull"; mkdir -p "$GUEST/duty"
printf '%s 5368709120\n' "$(( $(date +%s) + 120 ))" >"$GUEST/duty/.trim-owed"
printf 'line\n' >"$GUEST/duty/duty.log"
( cd "$GUEST" && HOME="$GUEST" DUTY_DIR="$GUEST/duty" PROBE_FULL=1 PROBE_LOG_FROM=1 bash "$ROOT/fleet-floor/server/probe.sh" </dev/null 2>/dev/null ) >"$TMP/guest-pull.rec"
t trim-owed-crosses-in-a-real-pull 1 "$(grep -c '^::filestart .trim-owed$' "$TMP/guest-pull.rec")"
CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" ingest --box a-build <"$TMP/guest-pull.rec" >/dev/null 2>&1
t trim-owed-lands-in-the-store 1 "$(CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" state --box a-build --name .trim-owed 2>/dev/null | grep -c ' 5368709120$')"
echo running >"$DS/a-build.state"
date +%s >"$TMP/now"; printf '%s 0 1073741824 0\n' "$(cat "$TMP/now")" >"$STATE/disk/trim/a-build"
capture tick --dry-run
t trim-owed-pulled-goes-first 1 "$(grep -c '^  a-build: trim due$' <<<"$OUT")"
echo stopped >"$DS/a-build.state"

# The guest's preservation script against real repositories: every tree that
# holds work nowhere else is pushed to a wip/ ref and recorded; the trees are
# never touched; a git operation in progress, or a push that fails, fails the
# run (and the member is not slept).
SPD="$TMP/sleep-preserve"; mkdir -p "$SPD/home/duty/trees/repo"
ln -s "$ROOT/shared/lib" "$SPD/home/duty/lib"
git init -q --bare "$SPD/remote.git"
git -C "$SPD" init -q -b main clone
git -C "$SPD/clone" config user.email f@example.com; git -C "$SPD/clone" config user.name f
git -C "$SPD/clone" remote add origin "$SPD/remote.git"
printf 'seed\n' >"$SPD/clone/seed"; git -C "$SPD/clone" add seed; git -C "$SPD/clone" commit -qm seed
git -C "$SPD/clone" push -q origin main
SPT="$SPD/home/duty/trees/repo"
git -C "$SPD/clone" worktree add -q -b build/1 "$SPT/build-1" main
git -C "$SPD/clone" worktree add -q -b build/2 "$SPT/build-2" main
git -C "$SPD/clone" worktree add -q --detach "$SPT/review-3" main
git -C "$SPD/clone" worktree add -q -b build/4 "$SPT/build-4" main
git -C "$SPD/clone" push -q origin build/4
printf 'wip\n' >"$SPT/build-1/new.txt"; printf 'changed\n' >"$SPT/build-1/seed"
printf 'two\n' >"$SPT/build-2/two"; git -C "$SPT/build-2" add two; git -C "$SPT/build-2" -c user.email=f@x -c user.name=f commit -qm two
SP_B2="$(git -C "$SPT/build-2" rev-parse HEAD)"
printf 'review scratch\n' >"$SPT/review-3/scratch.out"
sp_run() { ( cd "$SPD/home" && HOME="$SPD/home" DUTY_DIR="$SPD/home/duty" ME=bot-x bash "$ROOT/shared/lib/host/sleep-preserve.sh" </dev/null 2>&1 ); }
SP_OUT="$(sp_run)"; SP_RC=$?
t sleep-preserve-ok-rc 0 "$SP_RC"
t sleep-preserve-counts-three "preserved 3" "$(tail -1 <<<"$SP_OUT")"
SP_REFS="$(git -C "$SPD/remote.git" for-each-ref --format='%(refname:short)' refs/heads/wip)"
t sleep-preserve-uncommitted-pushed 1 "$(grep -cx 'wip/build/1' <<<"$SP_REFS")"
t sleep-preserve-unpushed-commits-pushed 1 "$(grep -cx "wip/sleep-${SP_B2:0:12}/build/2" <<<"$SP_REFS")"
t sleep-preserve-detached-dirt-pushed 1 "$(grep -cx 'wip/sleep/repo-review-3' <<<"$SP_REFS")"
t sleep-preserve-pushed-clean-branch-left 0 "$(grep -c 'build/4' <<<"$SP_REFS")"
t sleep-preserve-captures-untracked 1 "$(git -C "$SPD/remote.git" show wip/build/1:new.txt 2>/dev/null | grep -cx wip)"
t sleep-preserve-records-each 3 "$(grep -c . "$SPD/home/duty/.sleep-preserved")"
t sleep-preserve-tree-untouched "changed wip" "$(cat "$SPT/build-1/seed") $(cat "$SPT/build-1/new.txt")"
# Again: the dirty trees confirm their refs (no second commit, no force);
# build/2's commits are on a remote ref now, so it holds nothing to push.
t sleep-preserve-again-is-a-no-op "preserved 2" "$(sp_run | tail -1)"
t sleep-preserve-again-pushes-no-new-ref 3 "$(git -C "$SPD/remote.git" for-each-ref refs/heads/wip | grep -c .)"
SP_GITDIR="$(git -C "$SPT/build-4" rev-parse --absolute-git-dir)"
printf '%s\n' "$(git -C "$SPT/build-4" rev-parse HEAD)" >"$SP_GITDIR/MERGE_HEAD"
SP_OUT="$(sp_run)"; SP_RC=$?
t sleep-preserve-git-op-fails-the-run 1 "$SP_RC"
t sleep-preserve-git-op-said 1 "$(grep -c "^FAILED $SPT/build-4: a git operation is in progress (MERGE_HEAD)" <<<"$SP_OUT")"
rm -f "$SP_GITDIR/MERGE_HEAD"
git -C "$SPD/clone" remote set-url origin "$SPD/no-such-remote.git"
printf 'more\n' >"$SPT/build-4/more.txt"
SP_OUT="$(sp_run)"; SP_RC=$?
t sleep-preserve-push-failure-fails-the-run 1 "$SP_RC"
t sleep-preserve-push-failure-said 1 "$(grep -c "^FAILED $SPT/build-4: its uncommitted work could not be pushed" <<<"$SP_OUT")"

# The work no worktree shows (#993 r2): detached commits, stash entries, and
# local branches checked out nowhere. The probe counts each one, so a drain
# that saw any proves nothing, and the guest script pushes each one.
SQ="$TMP/sleep-preserve-2"; mkdir -p "$SQ/home/duty/trees/repo" "$SQ/home/duty/work"
ln -s "$ROOT/shared/lib" "$SQ/home/duty/lib"
git init -q --bare "$SQ/remote.git"
SQC="$SQ/home/duty/work/repo"
git -C "$SQ/home/duty/work" init -q -b main repo
git -C "$SQC" config user.email f@example.com; git -C "$SQC" config user.name f
git -C "$SQC" remote add origin "$SQ/remote.git"
printf 'seed\n' >"$SQC/seed"; git -C "$SQC" add seed; git -C "$SQC" commit -qm seed
git -C "$SQC" push -q origin main
SQT="$SQ/home/duty/trees/repo"
sq_probe() { ( cd "$SQ/home" && HOME="$SQ/home" DUTY_DIR="$SQ/home/duty" PROBE_FULL=1 PROBE_LOG_FROM=1 bash "$ROOT/fleet-floor/server/probe.sh" </dev/null 2>/dev/null ) | sed -n 's/^::dirtytrees //p'; }
sq_run() { ( cd "$SQ/home" && HOME="$SQ/home" DUTY_DIR="$SQ/home/duty" ME=bot-x bash "$ROOT/shared/lib/host/sleep-preserve.sh" </dev/null 2>&1 ); }
t probe-counts-nothing-on-a-clean-repo 0 "$(sq_probe)"
# A detached checkout with a commit no remote has.
git -C "$SQC" worktree add -q --detach "$SQT/review-5" main
printf 'd\n' >"$SQT/review-5/d"; git -C "$SQT/review-5" add d; git -C "$SQT/review-5" commit -qm detached
SQ_DET="$(git -C "$SQT/review-5" rev-parse HEAD)"
t probe-counts-a-detached-commit 1 "$(sq_probe)"
# A stash entry.
printf 'stashed\n' >>"$SQC/seed"; git -C "$SQC" stash -q
SQ_STASH="$(git -C "$SQC" rev-parse refs/stash)"
t probe-counts-a-stash-entry 2 "$(sq_probe)"
# A local branch checked out nowhere, with a commit no remote has.
git -C "$SQC" checkout -q -b feat/loose; printf 'l\n' >"$SQC/l"; git -C "$SQC" add l; git -C "$SQC" commit -qm loose
SQ_LOOSE="$(git -C "$SQC" rev-parse HEAD)"; git -C "$SQC" checkout -q main
t probe-counts-a-local-branch-checked-out-nowhere 3 "$(sq_probe)"
# A worktree with uncommitted work.
git -C "$SQC" worktree add -q -b build/3 "$SQT/build-3" main
printf 'u\n' >"$SQT/build-3/u"
t probe-counts-uncommitted-work 4 "$(sq_probe)"
SQ_OUT="$(sq_run)"; SQ_RC=$?
SQ_REFS="$(git -C "$SQ/remote.git" for-each-ref --format='%(refname:short) %(objectname)' refs/heads/wip)"
t sleep-preserve-2-ok "0 preserved 4" "$SQ_RC $(tail -1 <<<"$SQ_OUT")"
t sleep-preserve-pushes-the-detached-commit 1 "$(grep -cx "wip/sleep-${SQ_DET:0:12}/detached-review-5 $SQ_DET" <<<"$SQ_REFS")"
t sleep-preserve-pushes-the-stash-entry 1 "$(grep -cx "wip/sleep-${SQ_STASH:0:12}/stash-0 $SQ_STASH" <<<"$SQ_REFS")"
t sleep-preserve-stash-carries-its-change 1 "$(git -C "$SQ/remote.git" show "$SQ_STASH:seed" | grep -cx stashed)"
t sleep-preserve-pushes-the-loose-branch 1 "$(grep -cx "wip/sleep-${SQ_LOOSE:0:12}/feat/loose $SQ_LOOSE" <<<"$SQ_REFS")"
t sleep-preserve-pushes-the-uncommitted-work 1 "$(grep -c '^wip/build/3 ' <<<"$SQ_REFS")"
# r3: once on a remote, uncommitted work no longer counts — the drain under
# the same hold sees nothing left — and counts again the moment it changes.
t probe-counts-nothing-once-preserved 0 "$(sq_probe)"
# r4: the remote is asked, never the local tracking ref alone — the wip/ ref
# deleted on the remote, the work counts again, and a drain that counts it
# is no clean stop: the fast path is refused.
git -C "$SQ/remote.git" update-ref -d refs/heads/wip/build/3
t probe-local-tracking-ref-alone-proves-nothing 1 "$(sq_probe)"
t probe-remote-gone-refuses-the-fast-path 1 "$(
  HOST_STATE_DIR="$SQ/host-state"; mkdir -p "$HOST_STATE_DIR"
  export CREW_HOST_CONF="$SQ/host-state/host.conf"
  # shellcheck source=shared/lib/host/policy.sh
  source "$ROOT/shared/lib/host/policy.sh"
  # shellcheck source=shared/lib/host/sleep.sh
  source "$ROOT/shared/lib/host/sleep.sh"
  box() { [ "$1" = info ] && printf '[{"last_used_at":"2026-12-01T00:00:00Z"}]\n'; }
  sleep_note_drain q "$(sq_probe)" 1; sleep_note_stop q 1
  sleep_drain_fresh q && echo 0 || echo 1
)"
# ...and an unreachable remote (offline) counts it too.
git -C "$SQT/build-3" push -q origin "$(git -C "$SQT/build-3" rev-parse refs/remotes/origin/wip/build/3):refs/heads/wip/build/3"
t probe-counts-nothing-once-back-on-the-remote 0 "$(sq_probe)"
# r5: the remote ref force-moved to another commit with the SAME tree: not the
# commit the tracking ref names, so the work counts.
SQ_WIP="$(git -C "$SQ/remote.git" rev-parse refs/heads/wip/build/3)"
SQ_OTHER="$(git -C "$SQ/remote.git" -c user.name=o -c user.email=o@x commit-tree "$SQ_WIP^{tree}" -m moved)"
git -C "$SQ/remote.git" update-ref refs/heads/wip/build/3 "$SQ_OTHER"
t probe-remote-ref-moved-same-tree-counts 1 "$(sq_probe)"
git -C "$SQ/remote.git" update-ref refs/heads/wip/build/3 "$SQ_WIP"
t probe-counts-nothing-once-moved-back 0 "$(sq_probe)"
mv "$SQ/remote.git" "$SQ/remote.away"
t probe-remote-unreachable-counts-the-work 1 "$(sq_probe)"
mv "$SQ/remote.away" "$SQ/remote.git"
printf 'v\n' >>"$SQT/build-3/u"
t probe-counts-work-changed-since-preserved 1 "$(sq_probe)"
git -C "$SQC" worktree remove -f "$SQT/build-3"
# r3: a loose branch that moves on is pushed under its new sha, never as a
# non-fast-forward against its older wip/ ref.
git -C "$SQC" checkout -q feat/loose; printf 'l2\n' >"$SQC/l2"; git -C "$SQC" add l2; git -C "$SQC" commit -qm loose2
git -C "$SQC" reset -q --hard HEAD~2; printf 'l3\n' >"$SQC/l3"; git -C "$SQC" add l3; git -C "$SQC" commit -qm rewritten
SQ_LOOSE2="$(git -C "$SQC" rev-parse HEAD)"; git -C "$SQC" checkout -q main
SQ_OUT="$(sq_run)"; SQ_RC=$?
t sleep-preserve-rewritten-loose-branch-ok 0 "$SQ_RC"
t sleep-preserve-rewritten-loose-branch-pushed 1 "$(git -C "$SQ/remote.git" for-each-ref --format='%(refname:short) %(objectname)' refs/heads/wip | grep -cx "wip/sleep-${SQ_LOOSE2:0:12}/feat/loose $SQ_LOOSE2")"
git -C "$SQC" branch -q -D feat/loose
# r3: the probe reuses a hold already standing (the preservation's) — its
# pidfile is never deleted — and the preservation hands its lock on to one.
mkdir -p "$SQ/tmp"
setsid flock -n "$SQ/home/duty/.duty.lock" sh -c 'echo $$ >"$1"; exec sleep 30' _ "$SQ/tmp/.crew-stop-hold" </dev/null >/dev/null 2>&1 &
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$SQ/tmp/.crew-stop-hold" ] && break; sleep 0.2; done
SQ_HOLDER="$(cat "$SQ/tmp/.crew-stop-hold")"
SQ_P="$( ( cd "$SQ/home" && HOME="$SQ/home" DUTY_DIR="$SQ/home/duty" TMPDIR="$SQ/tmp" PROBE_FULL=1 PROBE_LOG_FROM=1 PROBE_HOLD_LOCK=1 bash "$ROOT/fleet-floor/server/probe.sh" </dev/null 2>/dev/null ) | sed -n 's/^::lockheld //p')"
t probe-reuses-a-standing-hold 1 "$SQ_P"
t probe-never-deletes-a-standing-hold "$SQ_HOLDER" "$(cat "$SQ/tmp/.crew-stop-hold" 2>/dev/null)"
kill "$SQ_HOLDER" 2>/dev/null; rm -f "$SQ/tmp/.crew-stop-hold"; sleep 0.3
SQ_OUT="$( ( cd "$SQ/home" && HOME="$SQ/home" DUTY_DIR="$SQ/home/duty" TMPDIR="$SQ/tmp" ME=bot-x SLEEP_PRESERVE_HOLD_S=30 bash "$ROOT/shared/lib/host/sleep-preserve.sh" </dev/null 2>&1 ) )"
t sleep-preserve-hands-on-ok preserved "$(tail -1 <<<"$SQ_OUT" | cut -d' ' -f1)"
t sleep-preserve-hands-on-holder-alive 1 "$(kill -0 "$(cat "$SQ/tmp/.crew-stop-hold" 2>/dev/null)" 2>/dev/null && echo 1 || echo 0)"
t sleep-preserve-hands-on-lock-still-held 1 "$(flock -n "$SQ/home/duty/.duty.lock" true && echo 0 || echo 1)"
kill "$(cat "$SQ/tmp/.crew-stop-hold")" 2>/dev/null; rm -f "$SQ/tmp/.crew-stop-hold"; sleep 0.3
t sleep-preserve-hands-on-released-by-the-stop 0 "$(flock -n "$SQ/home/duty/.duty.lock" true && echo 0 || echo 1)"
# r4: a pidfile alone proves nothing. A stale one (a live process that is no
# holder, the lock free) is not taken for a hold by the probe, and the
# release kills nothing; a real holder is ended by the release.
sq_release() { ( cd "$SQ/home" && HOME="$SQ/home" DUTY_DIR="$SQ/home/duty" TMPDIR="$SQ/tmp" bash -c "$(
  HOST_STATE_DIR="$SQ/host-state"; export CREW_HOST_CONF="$SQ/host-state/host.conf"
  # shellcheck source=shared/lib/host/policy.sh
  source "$ROOT/shared/lib/host/policy.sh"
  # shellcheck source=shared/lib/host/sleep.sh
  source "$ROOT/shared/lib/host/sleep.sh"
  sleep_hold_release_sh)" </dev/null 2>/dev/null ); }
bash -c 'while :; do sleep 1; done' </dev/null >/dev/null 2>&1 &
SQ_STALE=$!
echo "$SQ_STALE" >"$SQ/tmp/.crew-stop-hold"
SQ_P="$( ( cd "$SQ/home" && HOME="$SQ/home" DUTY_DIR="$SQ/home/duty" TMPDIR="$SQ/tmp" PROBE_FULL=1 PROBE_LOG_FROM=1 PROBE_HOLD_LOCK=1 bash "$ROOT/fleet-floor/server/probe.sh" </dev/null 2>/dev/null ) | sed -n 's/^::lockheld //p')"
t probe-stale-pidfile-not-a-hold 1 "$([ "$(cat "$SQ/tmp/.crew-stop-hold" 2>/dev/null)" != "$SQ_STALE" ] && echo 1 || echo 0)"
t probe-stale-pidfile-takes-its-own-hold 1 "$SQ_P"
t probe-stale-pidfile-process-untouched 1 "$(kill -0 "$SQ_STALE" 2>/dev/null && echo 1 || echo 0)"
# ...the probe's own holder is real: the release ends it and frees the lock.
sq_release; sleep 0.3
t release-ends-a-real-holder 0 "$(flock -n "$SQ/home/duty/.duty.lock" true && echo 0 || echo 1)"
t release-removes-the-pidfile 0 "$([ -e "$SQ/tmp/.crew-stop-hold" ] && echo 1 || echo 0)"
# ...and a stale pidfile: removed, nothing killed — neither a non-holder nor
# a `sleep` while the lock is free.
echo "$SQ_STALE" >"$SQ/tmp/.crew-stop-hold"
sq_release
t release-stale-pidfile-kills-nothing 1 "$(kill -0 "$SQ_STALE" 2>/dev/null && echo 1 || echo 0)"
t release-stale-pidfile-removed 0 "$([ -e "$SQ/tmp/.crew-stop-hold" ] && echo 1 || echo 0)"
sleep 30 >/dev/null 2>&1 &
SQ_SLEEPER=$!
echo "$SQ_SLEEPER" >"$SQ/tmp/.crew-stop-hold"
sq_release
t release-a-sleep-without-the-lock-kills-nothing 1 "$(kill -0 "$SQ_SLEEPER" 2>/dev/null && echo 1 || echo 0)"
# ...and with the lock really held (a duty's), a pidfile naming a process that
# is no holder is still not a hold: the probe says unheld, and the release
# kills neither that process nor the duty.
setsid flock -n "$SQ/home/duty/.duty.lock" sleep 30 </dev/null >/dev/null 2>&1 &
SQ_DUTY=$!; sleep 0.3
echo "$SQ_STALE" >"$SQ/tmp/.crew-stop-hold"
SQ_P="$( ( cd "$SQ/home" && HOME="$SQ/home" DUTY_DIR="$SQ/home/duty" TMPDIR="$SQ/tmp" PROBE_FULL=1 PROBE_LOG_FROM=1 PROBE_HOLD_LOCK=1 bash "$ROOT/fleet-floor/server/probe.sh" </dev/null 2>/dev/null ) | sed -n 's/^::lockheld //p')"
t probe-non-holder-pidfile-with-the-lock-taken-is-unheld 0 "$SQ_P"
echo "$SQ_STALE" >"$SQ/tmp/.crew-stop-hold"
sq_release
t release-non-holder-pidfile-kills-nothing 1 "$(kill -0 "$SQ_STALE" 2>/dev/null && echo 1 || echo 0)"
t release-non-holder-pidfile-leaves-the-duty 1 "$(kill -0 "$SQ_DUTY" 2>/dev/null && echo 1 || echo 0)"
# r5: ...nor a pidfile naming an unrelated `sleep` — alive, a holder's name,
# the lock held, but not by it (it has no fd on the lock): the probe takes no
# borrowed hold (its own fails: busy), and the release kills nothing.
echo "$SQ_SLEEPER" >"$SQ/tmp/.crew-stop-hold"
SQ_P="$( ( cd "$SQ/home" && HOME="$SQ/home" DUTY_DIR="$SQ/home/duty" TMPDIR="$SQ/tmp" PROBE_FULL=1 PROBE_LOG_FROM=1 PROBE_HOLD_LOCK=1 bash "$ROOT/fleet-floor/server/probe.sh" </dev/null 2>/dev/null ) | sed -n 's/^::lockheld //p')"
t probe-unrelated-sleep-with-the-lock-taken-is-unheld 0 "$SQ_P"
echo "$SQ_SLEEPER" >"$SQ/tmp/.crew-stop-hold"
sq_release
t release-unrelated-sleep-with-the-lock-taken-kills-nothing 1 "$(kill -0 "$SQ_SLEEPER" 2>/dev/null && echo 1 || echo 0)"
t release-unrelated-sleep-leaves-the-duty 1 "$(kill -0 "$SQ_DUTY" 2>/dev/null && echo 1 || echo 0)"
kill "$SQ_DUTY" 2>/dev/null; pkill -f "flock -n $SQ/home/duty/.duty.lock sleep 30" 2>/dev/null
kill "$SQ_STALE" "$SQ_SLEEPER" 2>/dev/null; wait "$SQ_STALE" "$SQ_SLEEPER" 2>/dev/null
# Ignored files are not preserved, and what each tree drops is recorded.
printf 'node_modules/\n' >"$SQC/.gitignore"; git -C "$SQC" add .gitignore; git -C "$SQC" commit -qm ignore; git -C "$SQC" push -q origin main
mkdir -p "$SQC/node_modules/a" "$SQC/node_modules/b"; : >"$SQC/node_modules/a/x"
SQ_OUT="$(sq_run)"
t sleep-preserve-says-what-is-dropped 1 "$(grep -c "^dropped $SQC: 1 ignored entry, not preserved (node_modules(1))" <<<"$SQ_OUT")"
t sleep-preserve-records-what-is-dropped 1 "$(grep -c " $SQC ignored 1 node_modules(1)$" "$SQ/home/duty/.sleep-preserved")"
# Never forced: a remote ref of the name it would push that holds something
# else (put there by hand) refuses the push, and the run fails with it
# untouched.
git -C "$SQC" checkout -q -b feat/diverged main; printf 'mine\n' >"$SQC/m"; git -C "$SQC" add m; git -C "$SQC" commit -qm mine; git -C "$SQC" checkout -q main
SQ_MINE="$(git -C "$SQC" rev-parse feat/diverged)"; SQ_NAME="wip/sleep-${SQ_MINE:0:12}/feat/diverged"
git -C "$SQ" clone -q "$SQ/remote.git" other; git -C "$SQ/other" -c user.email=o@x -c user.name=o commit -q --allow-empty -m theirs
git -C "$SQ/other" push -q origin "HEAD:refs/heads/$SQ_NAME"
SQ_THEIRS="$(git -C "$SQ/remote.git" rev-parse "refs/heads/$SQ_NAME")"
SQ_OUT="$(sq_run)"; SQ_RC=$?
t sleep-preserve-never-forces-rc 1 "$SQ_RC"
t sleep-preserve-never-forces-says-so 1 "$(grep -c "^FAILED $SQC: local branch feat/diverged (checked out nowhere) has commits no remote has could not be pushed ($SQ_NAME" <<<"$SQ_OUT")"
t sleep-preserve-never-forces-remote-untouched "$SQ_THEIRS" "$(git -C "$SQ/remote.git" rev-parse "refs/heads/$SQ_NAME")"
git -C "$SQC" branch -q -D feat/diverged
# Never a secret: an untracked .env.local and a token in a stashed or loose
# commit each fail the run, name the path, and push nothing.
SQ_TOK="gh""p_$(head -c 400 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 36)"
SQ_BEFORE="$(git -C "$SQ/remote.git" for-each-ref refs/heads/wip | grep -c .)"
git -C "$SQC" worktree add -q -b build/9 "$SQT/build-9" main
printf 'GH_TOKEN=%s\n' "$SQ_TOK" >"$SQT/build-9/.env.local"; printf 'w\n' >"$SQT/build-9/w"
SQ_OUT="$(sq_run)"; SQ_RC=$?
t sleep-preserve-secret-fails-the-run 1 "$SQ_RC"
t sleep-preserve-secret-names-the-path 1 "$(grep -c "^FAILED $SQT/build-9: its uncommitted work holds secret-shaped content (secret-shaped path: .env.local[;)]" <<<"$SQ_OUT")"
t sleep-preserve-secret-never-printed 0 "$(grep -c "$SQ_TOK" <<<"$SQ_OUT")"
t sleep-preserve-secret-pushes-nothing "$SQ_BEFORE" "$(git -C "$SQ/remote.git" for-each-ref refs/heads/wip | grep -c .)"
rm -f "$SQT/build-9/.env.local"
git -C "$SQC" checkout -q -b feat/leak main; printf 'k=%s\n' "$SQ_TOK" >"$SQC/k"; git -C "$SQC" add k; git -C "$SQC" commit -qm leak; git -C "$SQC" checkout -q main
SQ_OUT="$(sq_run)"; SQ_RC=$?
t sleep-preserve-secret-in-a-loose-branch-fails 1 "$SQ_RC"
t sleep-preserve-secret-in-a-loose-branch-said 1 "$(grep -c "feat/leak.*holds secret-shaped content (token-shaped content in: k) — NOT pushed (wip/sleep-[0-9a-f]\{12\}/feat/leak)" <<<"$SQ_OUT")"
t sleep-preserve-secret-loose-branch-not-on-the-remote 0 "$(git -C "$SQ/remote.git" for-each-ref --format='%(refname)' refs/heads/wip | grep -c '/feat/leak$')"

suite_finish
