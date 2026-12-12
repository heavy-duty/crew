#!/usr/bin/env bash
# shared/test/cli-config.sh — a fleet's settings from the console (#1015),
# offline: `crew config get|set|unset <fleet>` against fixture fleets in a
# fixture index, then the floor's /api/config over it (fleet-floor/test/config.py).
#
# The rows read what the CLI printed and what it left in fleet.conf, the
# roster and the journal: the schema (type, range, enum), the file-only and
# unknown keys refused, the overrides written in the fleet's own fleet.conf
# and never in the shipped defaults, the dry run, the lock, the atomic write,
# and every way a value could carry shell into a file the box sources.
# The literals below are payloads and source text, `$` and all.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
CLI="$ROOT/cli/crew"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG CREW_FLEET CREW_FLEETS_DIR CREW_ROSTER CREW_FLOOR_STORE CREW_FLEET_WALK
export XDG_CONFIG_HOME="$TMP/xdg-empty" CREW_HOST_STATE_DIR="$TMP/hoststate"
export CREW_DATA_DIR="$TMP/data" CREW_ETC_DIR="$TMP/etc" CREW_ACTOR=tester
FLEETS="$CREW_DATA_DIR/fleets"
for id in lf dev; do
  mkdir -p "$FLEETS/$id"
  cp "$ROOT/examples/fleet.conf" "$ROOT/examples/repos.txt" "$FLEETS/$id/"
  printf '# members\nalpha claude builder\nbeta  claude reviewer  sleep=never\n' >"$FLEETS/$id/fleet.roster"
done
LF="$FLEETS/lf"; CONF="$LF/fleet.conf"; ROSTER="$LF/fleet.roster"; JOURNAL="$LF/.config-journal.log"
crew() { bash "$CLI" "$@"; }
capture() { OUT="$(crew "$@" 2>&1)"; RC=$?; }
sum() { sha256sum "$1" | cut -d' ' -f1; }
DEFAULTS_SUM="$(sum "$ROOT/shared/conf/fleet.defaults.conf")"

# --- get ------------------------------------------------------------------------
# Two fleets and none chosen: config names its fleet on the line, so it is not
# refused as a verb that would guess.
capture config get lf
t get-exits-0 0 "$RC"
t get-a-key-set-here 1 "$(grep -cE '^  FLEET_HUMAN +danmt +set here$' <<<"$OUT")"
t get-a-default 1 "$(grep -cE '^  FLEET_MAX_RUNNING +2 +default$' <<<"$OUT")"
t get-a-members-sleep-set-here 1 "$(grep -cE '^  sleep\.beta +never +set here$' <<<"$OUT")"
t get-a-members-sleep-from-the-host 1 "$(grep -cE '^  sleep\.alpha +7d +default$' <<<"$OUT")"
t get-names-the-file-only-keys 1 "$(grep -c '^  file-only (shown, never written here):.* LABEL_READY .*TIMEOUT_ATTENTION.*REAPER_INTERVAL.*RELEASE_TRACKS' <<<"$OUT")"
capture config get dev --json
t get-json-another-fleet "$FLEETS/dev/fleet.conf" "$(jq -r '.file' <<<"$OUT")"
t get-json-key-shape '"FLEET_MAX_RUNNING 2 default 2 true running"' \
  "$(jq -c '.keys[] | select(.key == "FLEET_MAX_RUNNING") | "\(.key) \(.value) \(.source) \(.default) \(.writable) \(.group)"' <<<"$OUT")"
t get-json-file-only-apart '[true,false]' \
  "$(jq -c '[any(.file_only[]; .key == "DOCTRINE_REPO"), any(.keys[]; .key == "DOCTRINE_REPO")]' <<<"$OUT")"
t get-json-every-writable-key-has-a-hint 0 "$(jq '[.keys[] | select(.hint == "")] | length' <<<"$OUT")"
capture config get lf BUDGET_WINDOW
t get-one-key 1 "$(grep -cE '^  BUDGET_WINDOW +86400 +default$' <<<"$OUT")"
capture config get lf LABEL_READY
t get-a-file-only-key-says-so 1 "$(grep -c 'LABEL_READY .*file-only: edit the file by hand' <<<"$OUT")"
capture config get lf NOPE
t get-an-unknown-key-is-2 2 "$RC"
capture config get nope
t get-an-unknown-fleet-is-1 1 "$RC"
capture config get
t get-without-a-fleet-is-2 2 "$RC"

# --- set: the schema --------------------------------------------------------------
CONF_SUM="$(sum "$CONF")"
for bad in FLEET_MAX_RUNNING=0 FLEET_MAX_RUNNING=65 FLEET_MAX_RUNNING=abc FLEET_MAX_RUNNING=07 FLEET_MAX_RUNNING= \
           BUDGET_WINDOW=60 SESSION_BUDGET_ALERT_PCT=101 SESSION_MEM_MAX_PCT_BUILDER=-1 VITALS_DISK_LOW_PCT=0 \
           FLEET_HUMAN= FLEET_HUMAN=-danmt 'FLEET_HUMAN=a b' 'FLEET_FLOOR_ALERT_CHANNEL=-x' \
           'FLEET_FLOOR_ALERT_CHANNEL=../../bin/sh -c x' sleep.alpha=7 sleep.alpha=1w sleep.gamma=7d; do
  capture config set lf "$bad"
  t "schema-refuses[$bad]" 2 "$RC"
done
capture config set lf LABEL_READY=go
t file-only-is-refused 2 "$RC"
t file-only-names-the-file 1 "$(grep -c "LABEL_READY is file-only (#1015).*edit $CONF by hand" <<<"$OUT")"
for k in TIMEOUT_ATTENTION DOCTRINE_REPO RELEASE_TRACKS REAPER_LOG_DAYS MARK_PICKUP PANEL_RISK_MAX_FILES AUTO_APPROVE_REREQUEST FLEET_BENCH; do
  capture config set lf "$k=1"
  t "file-only-refused[$k]" "2 1" "$RC $(grep -c 'is file-only' <<<"$OUT")"
done
capture config set lf NOPE=1
t unknown-is-refused "2 1" "$RC $(grep -c "unknown key 'NOPE'" <<<"$OUT")"
# FLEET_REPO (#1014) is not writable yet: unknown until its schema line lands.
capture config set lf FLEET_REPO=acme/site
t fleet-repo-not-writable-yet 2 "$RC"
capture config set lf FLEET_MAX_RUNNING=3 FLEET_MAX_RUNNING=4
t a-key-named-twice-is-refused 2 "$RC"
capture config set lf FLEET_MAX_RUNNING
t not-key-value-is-refused 2 "$RC"
# All or nothing: one bad pair and the good one is not written either.
capture config set lf FLEET_MAX_RUNNING=5 TICK_BLIND_TICKS=abc
t one-bad-pair-refuses-all 2 "$RC"
t refusals-leave-fleet-conf "$CONF_SUM" "$(sum "$CONF")"
t refusals-write-no-journal 0 "$([ -e "$JOURNAL" ] && echo 1 || echo 0)"

# --- set: the dry run -------------------------------------------------------------
capture config set lf FLEET_MAX_RUNNING=4 sleep.alpha=36h --dry-run
t dry-run-exits-0 0 "$RC"
t dry-run-says-so 1 "$(grep -c '^config lf: dry run, nothing written$' <<<"$OUT")"
t dry-run-before-and-after 1 "$(grep -c '^  FLEET_MAX_RUNNING: 2 (default) -> 4 (set here)$' <<<"$OUT")"
t dry-run-member-before-and-after 1 "$(grep -c '^  sleep.alpha: 7d (default) -> 36h (set here)$' <<<"$OUT")"
t dry-run-writes-nothing "$CONF_SUM" "$(sum "$CONF")"
t dry-run-journals-nothing 0 "$([ -e "$JOURNAL" ] && echo 1 || echo 0)"

# --- set: the write ----------------------------------------------------------------
chmod 600 "$CONF"
INODE="$(stat -c %i "$CONF")"
capture config set lf FLEET_MAX_RUNNING=4 BUDGET_WINDOW=7200 'FLEET_FLOOR_ALERT_CHANNEL=ntfy publish crew-floor' VITALS_DISK_LOW_PCT=
t set-exits-0 0 "$RC"
t set-says-before-and-after 1 "$(grep -c '^  FLEET_MAX_RUNNING: 2 (default) -> 4 (set here)$' <<<"$OUT")"
# Numbers bare: the host tick's budget reader takes only KEY=<digits> (tick_veto).
t set-writes-a-number-bare 1 "$(grep -c '^FLEET_MAX_RUNNING=4$' "$CONF")"
t set-the-tick-budget-reader-takes-it 1 "$(sed -n '/^BUDGET_[A-Z_]*=[0-9]*$/p' "$CONF" | grep -c '^BUDGET_WINDOW=7200$')"
t set-writes-a-string-single-quoted 1 "$(grep -c "^FLEET_FLOOR_ALERT_CHANNEL='ntfy publish crew-floor'$" "$CONF")"
t set-writes-an-empty-number 1 "$(grep -c '^VITALS_DISK_LOW_PCT=""$' "$CONF")"
t set-keeps-the-operators-lines 1 "$(grep -c '^FLEET_HUMAN="danmt"$' "$CONF")"
t set-never-edits-the-defaults "$DEFAULTS_SUM" "$(sum "$ROOT/shared/conf/fleet.defaults.conf")"
t set-is-a-rename-not-an-in-place-write 1 "$([ "$(stat -c %i "$CONF")" != "$INODE" ] && echo 1 || echo 0)"
t set-keeps-the-mode 600 "$(stat -c %a "$CONF")"
t set-leaves-no-temporary-file 0 "$(find "$LF" -name '.fleet.conf.*' | n)"
# What a box reads: the file sourced after the defaults.
t set-reads-back-sourced "4|ntfy publish crew-floor|7200" \
  "$(bash -c 'source "$1"; source "$2"; printf "%s|%s|%s" "$FLEET_MAX_RUNNING" "$FLEET_FLOOR_ALERT_CHANNEL" "$BUDGET_WINDOW"' _ \
       "$ROOT/shared/conf/fleet.defaults.conf" "$CONF")"
capture config get lf FLEET_MAX_RUNNING
t set-get-says-set-here 1 "$(grep -cE '^  FLEET_MAX_RUNNING +4 +set here$' <<<"$OUT")"
t set-journal-before-and-after 1 "$(grep -c '^[0-9TZ:-]* config set actor=tester fleet=lf FLEET_MAX_RUNNING before=2(default) after=4(fleet)$' "$JOURNAL")"
t set-journal-a-line-per-key 4 "$(n <"$JOURNAL")"
t set-host-job-log 1 "$(grep -c 'config set fleet=lf FLEET_MAX_RUNNING BUDGET_WINDOW FLEET_FLOOR_ALERT_CHANNEL VITALS_DISK_LOW_PCT by tester' "$CREW_HOST_STATE_DIR"/*.log 2>/dev/null | awk -F: '{ s += $NF } END { print s + 0 }')"
# Again: rewritten in place, one line, never appended twice.
capture config set lf FLEET_MAX_RUNNING=6
t set-again-one-line 1 "$(grep -c '^FLEET_MAX_RUNNING=' "$CONF")"
t set-again-the-new-value 1 "$(grep -c '^FLEET_MAX_RUNNING=6$' "$CONF")"
t set-again-one-header 1 "$(grep -c '^# Set from the console (crew config set, #1015)' "$CONF")"
# A hand-written assignment (exported, later duplicated) is replaced where it is.
printf 'export IDLE_TICKS_BEFORE_STOP=5\n# a note\nIDLE_TICKS_BEFORE_STOP=7\n' >>"$CONF"
capture config set lf IDLE_TICKS_BEFORE_STOP=9
t set-replaces-a-hand-edit 1 "$(grep -c 'IDLE_TICKS_BEFORE_STOP' "$CONF")"
t set-keeps-a-hand-note 1 "$(grep -c '^# a note$' "$CONF")"
capture config set lf IDLE_TICKS_BEFORE_STOP=9 --json
t set-json-changes '{"key":"IDLE_TICKS_BEFORE_STOP","before":"9","before_source":"fleet","after":"9","after_source":"fleet"}' \
  "$(jq -c '.changes[0]' <<<"$OUT")"
t set-json-not-dry false "$(jq -r '.dry_run' <<<"$OUT")"

# --- unset ---------------------------------------------------------------------------
capture config unset lf FLEET_MAX_RUNNING --dry-run
t unset-dry-run-says-the-default 1 "$(grep -c '^  FLEET_MAX_RUNNING: 6 (set here) -> 2 (default)$' <<<"$OUT")"
t unset-dry-run-keeps-the-line 1 "$(grep -c '^FLEET_MAX_RUNNING=6$' "$CONF")"
capture config unset lf FLEET_MAX_RUNNING IDLE_TICKS_BEFORE_STOP
t unset-exits-0 0 "$RC"
t unset-drops-the-lines 0 "$(grep -cE '^(FLEET_MAX_RUNNING|IDLE_TICKS_BEFORE_STOP|export IDLE_TICKS_BEFORE_STOP)=' "$CONF")"
capture config get lf FLEET_MAX_RUNNING
t unset-reads-the-default 1 "$(grep -cE '^  FLEET_MAX_RUNNING +2 +default$' <<<"$OUT")"
capture config unset lf LABEL_READY
t unset-file-only-is-refused 2 "$RC"
capture config unset lf FLEET_MAX_RUNNING=2
t unset-takes-keys-only 2 "$RC"

# --- deep sleep per member ---------------------------------------------------------------
capture config set lf sleep.alpha=36h
t sleep-set-exits-0 0 "$RC"
t sleep-set-lands-on-the-roster-line 1 "$(grep -c '^alpha claude builder  sleep=36h$' "$ROSTER")"
t sleep-set-keeps-the-header 1 "$(grep -c '^# members$' "$ROSTER")"
t sleep-set-the-host-reads-it 36h "$(bash -c 'source "$1/shared/lib/host/sleep.sh"; sleep_token_of "$2" alpha' _ "$ROOT" "$ROSTER")"
capture config set lf sleep.alpha=never
t sleep-set-again-one-token 1 "$(grep -c 'sleep=' <<<"$(grep '^alpha ' "$ROSTER")")"
capture config unset lf sleep.beta
t sleep-unset-drops-the-token 1 "$(grep -c '^beta claude reviewer$' "$ROSTER")"
capture config get lf sleep.beta
t sleep-unset-reads-the-hosts 1 "$(grep -cE '^  sleep\.beta +7d +default$' <<<"$OUT")"
t sleep-journalled 1 "$(grep -c 'config unset actor=tester fleet=lf sleep.beta before=never(fleet) after=7d(default)' "$JOURNAL")"

# --- the lock -------------------------------------------------------------------------------
CONF_SUM="$(sum "$CONF")"
exec {held}>>"$LF/.config.lock"
flock "$held"
OUT="$(CREW_CONFIG_LOCK_WAIT_S=0 crew config set lf TICK_BLIND_TICKS=4 2>&1)"; RC=$?
exec {held}>&-
t lock-held-is-refused 1 "$RC"
t lock-held-says-so 1 "$(grep -c 'another change to its settings holds' <<<"$OUT")"
t lock-held-writes-nothing "$CONF_SUM" "$(sum "$CONF")"
capture config set lf TICK_BLIND_TICKS=4
t lock-free-writes 0 "$RC"

# --- shell injection: refused, nothing written, nothing run ---------------------------------
CONF_SUM="$(sum "$CONF")"; ROSTER_SUM="$(sum "$ROSTER")"; JOURNAL_N="$(n <"$JOURNAL")"
PWN="$TMP/pwned"
i=0
for payload in \
  "x\$(touch $PWN)" "\$(touch $PWN)" "x\`touch $PWN\`" "x\"; touch $PWN; \"" "x'; touch $PWN; '" \
  "x; touch $PWN" "x && touch $PWN" "x | touch $PWN" "x > $PWN" "x\\" "\${PATH}" "\$HOME" \
  $'x\ntouch '"$PWN" $'x\rFLEET_MAX_RUNNING=9' $'x\ttab' "x#y" "x*" "x?" "x(y)" "x{y}" "x<y" "x~" "x!" \
  "$(printf 'x%.0s' {1..401})"; do
  i=$((i + 1))
  for k in FLEET_HUMAN FLEET_FLOOR_ALERT_CHANNEL FLEET_MAX_RUNNING sleep.alpha; do
    capture config set lf "$k=$payload"
    t "injection-refused[$i:$k]" 2 "$RC"
    # As a key, too: KEY itself never reaches the file unchecked.
  done
  capture config set lf "$payload=1"
  t "injection-as-a-key-refused[$i]" 2 "$RC"
done
t injection-fleet-conf-untouched "$CONF_SUM" "$(sum "$CONF")"
t injection-roster-untouched "$ROSTER_SUM" "$(sum "$ROSTER")"
t injection-nothing-journalled "$JOURNAL_N" "$(n <"$JOURNAL")"
bash -c 'source "$1" >/dev/null 2>&1' _ "$CONF"
t injection-nothing-ran 0 "$([ -e "$PWN" ] && echo 1 || echo 0)"
# The widest value the alert channel takes reads back byte for byte, sourced.
WIDE='/usr/local/bin/notify-send.sh --url=https://ntfy.example:443/crew_floor@host,a+b%20 -q'
capture config set lf "FLEET_FLOOR_ALERT_CHANNEL=$WIDE"
t injection-the-widest-value-is-taken 0 "$RC"
t injection-the-widest-value-reads-back "$WIDE" "$(bash -c 'source "$1"; printf "%s" "$FLEET_FLOOR_ALERT_CHANNEL"' _ "$CONF")"
t injection-the-floor-alert-reader-agrees "$WIDE" \
  "$(bash -c 'source "$1" >/dev/null || exit; printf "%s" "${FLEET_FLOOR_ALERT_CHANNEL:-}"' crew-floor-config "$CONF")"

# --- a symlinked fleet.conf stays a link ----------------------------------------------------
mv "$FLEETS/dev/fleet.conf" "$TMP/dev-fleet.conf"
ln -s "$TMP/dev-fleet.conf" "$FLEETS/dev/fleet.conf"
capture config set dev FLEET_MAX_RUNNING=3
t symlink-set-exits-0 0 "$RC"
t symlink-stays-a-link 1 "$([ -L "$FLEETS/dev/fleet.conf" ] && echo 1 || echo 0)"
t symlink-target-written 1 "$(grep -c '^FLEET_MAX_RUNNING=3$' "$TMP/dev-fleet.conf")"
t another-fleet-untouched 1 "$(grep -c '^FLEET_MAX_RUNNING=3$' "$CONF" | awk '{ print ($1 == 0) }')"

# --- the floor's /api/config over the same CLI ----------------------------------------------
if out="$(python3 "$ROOT/fleet-floor/test/config.py" 2>&1)"; then r=ok; else r=FAILED; printf '%s\n' "$out" | grep -v '^ok '; fi
t floor-route-suite ok "$r"
t floor-route-suite-ran-its-assertions 1 "$(grep -c '^config: passed [1-9][0-9]*, failed 0$' <<<"$out")"

suite_finish
