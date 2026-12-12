#!/usr/bin/env bash
# shared/test/host-sched.sh — the host's policy and its scheduler (#935, #936),
# offline.
#
# Two halves. The first sources policy.sh and sched.sh beside stand-ins for
# the host's readings and drives the pure rules: host.conf read and written,
# the budget it yields, a priority off a board row, the ranking key, aging.
# The second runs `crew tick` across two fleets in a fixture index with shims
# for box and gh, and reads what the host pass decided: who starts first, who
# is stopped to make room and who never is, the planner's reserved slot.
# shellcheck disable=SC2030,SC2031,SC2119  # each half runs in its own subshell on purpose, and policy_show is called bare
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
unset CREW_FLEET CREW_FLEETS_DIR CREW_ROSTER CREW_FLOOR_STORE CREW_FLEET_WALK CREW_SCHED_RUN CREW_SCHED_INTERNAL
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"

# ── the pure rules ─────────────────────────────────────────────────────────
(
  PASS=0 FAIL=0   # this subshell's own count; the parent adds it once
  HOST_STATE_DIR="$TMP/pure"; SERVICE_ON=0; CREW_DATA_DIR="$TMP/pure-data"
  export CREW_HOST_CONF="$TMP/pure/host.conf"
  mkdir -p "$HOST_STATE_DIR"
  # shellcheck source=shared/lib/host/size.sh
  source "$ROOT/shared/lib/host/size.sh"
  # shellcheck source=shared/lib/host/policy.sh
  source "$ROOT/shared/lib/host/policy.sh"
  # shellcheck source=shared/lib/host/sched.sh
  source "$ROOT/shared/lib/host/sched.sh"
  export CREW_HOST_MEM_BYTES=$((40 * 1024 ** 3)) CREW_HOST_CPUS=8

  # remedy_line keeps its own pipefail: called from a shell without it, a
  # comment it cannot decode still fails the read. What it printed is only
  # the older action (which remedy_pass then drops, the read having failed).
  remedy_gh() { printf 'mech-bot\tUser\t2026-12-04T09:00:00Z\t%s\n' "$(printf 'crew-action: drain b1' | base64 -w0)"
                printf 'mech-bot\tUser\t2026-12-04T09:01:00Z\t!!not-base64!!\n'; }
  t remedy-line-fails-on-an-undecodable-comment-without-a-callers-pipefail "1 [one	box	crew-action: drain b1	2026-12-04T09:00:00Z]" \
    "$(set +o pipefail; out="$(remedy_line o/m 1 "box mech-bot")"; echo "$? [$out]")"
  unset -f remedy_gh

  # host.conf: defaults, a write, a hand edit that is not a value.
  t policy-default-reserve 2GiB "$(policy_value HOST_MEMORY_RESERVE)"
  t policy-default-source default "$(policy_source HOST_CPU_RATIO_PCT)"
  # 40 GiB less 2 GiB less 10% (4 GiB): 34 GiB for boxes; 8 CPUs × 200%.
  t policy-memory-budget $((34 * 1024 ** 3)) "$(policy_memory_budget)"
  t policy-cpu-budget 16 "$(policy_cpu_budget)"
  printf '# kept\nHOST_CPU_RATIO_PCT=150\n' >"$CREW_HOST_CONF"
  policy_set HOST_MEMORY_RESERVE=4GiB 'HOST_SHARES=lf=3 dev=1'
  t policy-set-rc 0 "$?"
  t policy-set-keeps-comments 1 "$(grep -c '^# kept$' "$CREW_HOST_CONF")"
  t policy-set-keeps-other-keys 150 "$(policy_value HOST_CPU_RATIO_PCT)"
  t policy-set-writes 4GiB "$(policy_value HOST_MEMORY_RESERVE)"
  t policy-share-named 3 "$(policy_share lf)"
  t policy-share-unnamed-is-1 1 "$(policy_share other)"
  policy_set HOST_MEMORY_RESERVE=8GiB
  t policy-set-rewrites-in-place 1 "$(grep -c '^HOST_MEMORY_RESERVE=' "$CREW_HOST_CONF")"
  policy_set HOST_CPU_RATIO_PCT=abc 2>/dev/null
  t policy-set-refuses-a-bad-value 2 "$?"
  policy_set NOPE=1 2>/dev/null
  t policy-set-refuses-an-unknown-key 2 "$?"
  policy_set HOST_MEMORY_RESERVE=1GiB HOST_AGING_TICKS=x 2>/dev/null
  t policy-set-is-all-or-nothing 8GiB "$(policy_value HOST_MEMORY_RESERVE)"
  echo 'HOST_AGING_TICKS=soon' >>"$CREW_HOST_CONF"
  t policy-an-invalid-file-value-reads-as-default 6 "$(policy_value HOST_AGING_TICKS)"
  t policy-an-invalid-file-value-is-said invalid "$(policy_source HOST_AGING_TICKS)"
  t policy-show-says-invalid 1 "$(policy_show | grep -c 'HOST_AGING_TICKS .*INVALID in the file (soon)')"
  t policy-planner-autonomy-default propose "$(policy_value PLANNER_AUTONOMY)"
  t policy-valid-minters 0 "$(policy_valid TRUSTED_MINTERS 'dan-claude-bot,planner-bot[bot]'; echo $?)"
  t policy-invalid-minters 1 "$(policy_valid TRUSTED_MINTERS 'not a login'; echo $?)"

  # Classes and priorities.
  t class-attention 0 "$(sched_why_class 'attention#o/r#1')"
  t class-finishing-work 1 "$(sched_why_class 'ready#o/r#2,review#o/r#3')"
  t class-new-work 2 "$(sched_why_class 'ready#o/r#2')"
  t class-board-sweep 3 "$(sched_why_class 'board#o/r')"
  t class-planner-reasons-finish 1 "$(sched_why_class 'escalation#o/r#4')"
  t prio-of-labels 0 "$(sched_prio_of_labels 'ready,priority:p1,priority:p0')"
  t prio-of-no-label "" "$(sched_prio_of_labels 'ready')"
  rows=$'I 12 t ready,priority:p0 -\nI 13 t ready -\nP 20 t me 0 - ok ok - 12\nP 21 t me 0 - ok ok priority:p3 12\nP 22 t me 0 - ok ok - -\nP 23 t me 0 - ok ok'
  t prio-issue-label 0 "$(sched_item_prio "$rows" ready 12)"
  t prio-issue-unlabelled-is-p2 2 "$(sched_item_prio "$rows" ready 13)"
  t prio-pr-takes-its-closing-issues 0 "$(sched_item_prio "$rows" review 20)"
  t prio-pr-own-label-wins 3 "$(sched_item_prio "$rows" pr 21)"
  t prio-pr-nothing-known-is-p2 2 "$(sched_item_prio "$rows" review 22)"
  t prio-pr-old-row-shape-is-p2 2 "$(sched_item_prio "$rows" review 23)"
  t prio-board-is-p2 2 "$(sched_item_prio "$rows" board "")"

  # Aging: one step per AGING held passes, never past p0; 0 is off.
  t aging-none-yet 2 "$(sched_effective_prio 2 5 6)"
  t aging-one-step 1 "$(sched_effective_prio 2 6 6)"
  t aging-floors-at-p0 0 "$(sched_effective_prio 3 60 6)"
  t aging-off 3 "$(sched_effective_prio 3 60 0)"

  # The ranking key: the planner, then class, then priority, then the share.
  declare -A FM=([a]=0 [b]=$((16 * 1024 ** 3))) FS=([a]=1 [b]=1)
  k() { sched_rank_key "$1" 6 $((32 * 1024 ** 3)) 2 FM FS; }
  la=$'a\td\tx1\t2\t2\t1001\t4\t1\t2\t0\tready#o/r#1'
  lb=$'b\td\tx2\t2\t2\t2001\t4\t1\t2\t0\tready#o/r#2'
  lc=$'b\td\tx3\t1\t3\t2002\t4\t1\t2\t0\treview#o/r#3'
  ld=$'planner\td\tx4\t3\t3\t3001\t4\t1\t2\t0\tplan#daily'
  lp=$'b\td\tx5\t2\t0\t2003\t4\t1\t2\t0\tready#o/r#5'
  t rank-the-fleet-under-its-share-goes-first 1 "$([[ "$(k "$la")" < "$(k "$lb")" ]] && echo 1 || echo 0)"
  t rank-class-beats-the-share 1 "$([[ "$(k "$lc")" < "$(k "$la")" ]] && echo 1 || echo 0)"
  t rank-priority-beats-the-share 1 "$([[ "$(k "$lp")" < "$(k "$la")" ]] && echo 1 || echo 0)"
  t rank-the-planner-first 1 "$([[ "$(k "$ld")" < "$(k "$lc")" ]] && echo 1 || echo 0)"
  # Both fleets awake: a with 8 GiB on a weight of 1, b with 16 GiB on 4 —
  # b is further under its share, so it goes first.
  FM[a]=$((8 * 1024 ** 3)); FS[b]=4
  t rank-a-heavier-share-lifts-a-fleet 1 "$([[ "$(k "$lb")" < "$(k "$la")" ]] && echo 1 || echo 0)"
  FM[a]=0
  # Held passes lift a candidate past an equal one that just arrived.
  # shellcheck disable=SC2034  # FS and FM are read through sched_rank_key's namerefs
  FS[b]=1
  # shellcheck disable=SC2034  # read through the nameref, as above
  FM[b]=0
  mkdir -p "$(sched_dir)/held"; echo 6 >"$(sched_dir)/held/x2"
  t rank-a-held-candidate-ages-ahead 1 "$([[ "$(k "$lb")" < "$(k "$la")" ]] && echo 1 || echo 0)"
  t held-count-bump 7 "$(sched_held_count x2 bump)"
  t held-count-clear 0 "$(sched_held_count x2 clear)"

  # LIMITED: a reset in the future holds; none named, one try per retry window.
  store_py() { [ "$1" = limited ] && printf '%s\n' "${SP_LIMITED:-}"; }
  SP_LIMITED=$'build\t'"$(( $(date +%s) + 3600 ))"$'\tterminal'
  SCHED_LIMITED_WHY=""
  sched_limited_wait bx "$TMP" 3600; t limited-until-reset 0 "$?"
  t limited-says-until 1 "$(grep -c 'LIMITED on the build lane until ' <<<"$SCHED_LIMITED_WHY")"
  SP_LIMITED=$'build\t\tterminal'
  sched_limited_wait by "$TMP" 3600; t limited-no-reset-first-try-goes 1 "$?"
  sched_limited_wait by "$TMP" 3600; t limited-no-reset-waits-for-the-window 0 "$?"
  SP_LIMITED=""
  sched_limited_wait bz "$TMP" 3600; t limited-none 1 "$?"
  suite_finish >"$TMP/pure.result"
) | grep -v '^$' | grep -v '^passed '
PURE_FAIL="$(grep -c '^FAIL' "$TMP/pure.out" 2>/dev/null || true)"

# ── the host pass, end to end ──────────────────────────────────────────────
# shellcheck source=shared/lib/platform.sh
source "$ROOT/shared/lib/platform.sh"
export CREW_PLATFORM_BOX_MIN
CLI="$ROOT/cli/crew"
SHIM="$TMP/shim"; STATE="$TMP/state"; mkdir -p "$SHIM" "$STATE"
export HS_STATE="$STATE"
export CREW_DATA_DIR="$TMP/data" CREW_ETC_DIR="$TMP/etc" CREW_HOST_STATE_DIR="$TMP/hoststate"
export CREW_HOST_CPUS=32 CREW_HOST_MEM_AVAILABLE_BYTES=$((256 * 1024 ** 3))
FLEETS="$CREW_DATA_DIR/fleets"
# The boxes: every one of the fixture's members; a box's state is
# <box>.state (stopped when absent); <box>.lock makes it busy.
cat >"$SHIM/box" <<'EOF'
#!/usr/bin/env bash
set -u
cmd="${1:-}"; shift || true
boxes="a-build a-tri b-rev b-build planner-1"
state_of() { cat "$HS_STATE/$1.state" 2>/dev/null || echo stopped; }
case "$cmd" in
  --version|-V) printf 'box %s (/opt/box/versions/%s)\n' "$CREW_PLATFORM_BOX_MIN" "$CREW_PLATFORM_BOX_MIN" ;;
  list)
    if [ "${1:-}" = --json ]; then
      printf '['; sep=""; for n in $boxes; do printf '%s{"name":"%s","state":"%s"}' "$sep" "$n" "$(state_of "$n")"; sep=,; done; printf ']\n'
    else printf 'NAME\n'; printf '%s\n' $boxes; fi ;;
  info) printf '[{"name":"%s","status":"%s"}]\n' "$1" "$(state_of "$1")" ;;
  start) echo "start $1" >>"$HS_STATE/calls"; echo running >"$HS_STATE/$1.state" ;;
  down) echo "down $1" >>"$HS_STATE/calls"; echo stopped >"$HS_STATE/$1.state" ;;
  exec)
    name="$1"; script="${*: -1}"; cat >/dev/null 2>&1 || true
    [ "$(state_of "$name")" = running ] || exit 1
    case "$script" in
      true) exit 0 ;;
      *'flock -n "$lock" true'*) if [ -s "$HS_STATE/$name.lock" ]; then echo "busy $(cat "$HS_STATE/$name.lock")"; else echo "idle 0"; fi ;;
      *'echo "::logstart"'*) echo "drain $name" >>"$HS_STATE/calls"; printf '::engine 9.9.9\n::now 2026-12-04T10:00:00Z\n::logstart\n::logend\n' ;;
      *'.wake-reason'*) echo "wake $name" >>"$HS_STATE/calls" ;;
      *'.idle-ticks'*) cat "$HS_STATE/$name.idle" 2>/dev/null || echo 0 ;;
      *'.session-terminal.'*) echo "hold $name $(printf '%s' "$script" | grep -o "'[0-9]*' > ~/duty/.session-terminal\.[a-z-]*" | tr -d "'")" >>"$HS_STATE/calls" ;;
      *) exit 1 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$SHIM/box"
cat >"$SHIM/gh" <<'EOF'
#!/usr/bin/env bash
repo=""; jqx=""; prev=""; for a in "$@"; do [ "$prev" = -R ] && repo="$a"; [ "$prev" = --jq ] && jqx="$a"; prev="$a"; done
f="$HS_STATE/board.$(printf '%s' "$repo" | tr '/' '_')"
case "$*" in
  *"issue list -R o/mech"*"--label remedied"*) printf '%s\n' "${HS_REMEDY_ROWS:-}"; exit 0 ;;
  # The issue's comments, as GitHub gives them, through the host's own --jq.
  # Each comment with its time: 10:00 (the sentinel's diagnosis), :01
  # (BEFORE), :02 (the main one), :03 (STRANGER), :04 (ALSO). A comment's
  # updated_at is its created_at unless edited: HS_REMEDY_BEFORE_EDITED,
  # HS_REMEDY_ALSO_EDITED.
  # HS_REMEDY_READ_FAIL: the second page fails after the first was printed;
  # HS_REMEDY_B64_BAD: a body that does not decode (raw, past the --jq).
  "api --paginate repos/o/mech/issues/"*"/comments"*"--jq"*)
    c() { jq -nc --arg l "$1" --arg ty "$2" --arg c "$3" --arg u "${5:-$3}" --arg b "$4" \
            '{user: {login: $l, type: $ty}, created_at: $c, updated_at: $u, body: $b}'; }
    page() { jq -r "$jqx" <<<"[$(paste -sd, -)]"; }
    c sent-bot User 2026-12-04T10:00:00Z 'diagnosis follows' | page
    [ -z "${HS_REMEDY_B64_BAD:-}" ] || { printf 'mech-bot\tUser\t2026-12-04T10:01:00Z\t!!not-base64!!\n'; exit 0; }
    [ -z "${HS_REMEDY_READ_FAIL:-}" ] || { c mech-bot User 2026-12-04T10:01:00Z 'crew-action: drain b-build' | page; exit 1; }
    {
      [ -z "${HS_REMEDY_BEFORE:-}" ] || c mech-bot User 2026-12-04T10:01:00Z "$HS_REMEDY_BEFORE" "${HS_REMEDY_BEFORE_EDITED:-}"
      c "${HS_REMEDY_AUTHOR:-mech-bot}" "${HS_REMEDY_TYPE:-User}" 2026-12-04T10:02:00Z "${HS_REMEDY_BODY:-$(printf 'the reason\n%s' "${HS_REMEDY_ACTION:-}")}"
      [ -z "${HS_REMEDY_STRANGER:-}" ] || c stranger User 2026-12-04T10:03:00Z "$HS_REMEDY_STRANGER"
      [ -z "${HS_REMEDY_ALSO:-}" ] || c mech-bot User 2026-12-04T10:04:00Z "$HS_REMEDY_ALSO" "${HS_REMEDY_ALSO_EDITED:-}"
    } | page
    exit 0 ;;
  # The issue's events, as GitHub gives them, through the host's own --jq:
  # another label added later (10:09), `approved` taken off (10:08), an event
  # with no label (10:07) — none an approval — and `approved` added at
  # HS_APPROVED_AT, when set. HS_EVENTS_FAIL: the read fails.
  "api --paginate repos/o/mech/issues/"*"/events"*"--jq"*)
    [ -z "${HS_EVENTS_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }
    ev='[{"event":"labeled","label":{"name":"remedied"},"created_at":"2026-12-04T10:09:00Z"},{"event":"unlabeled","label":{"name":"approved"},"created_at":"2026-12-04T10:08:00Z"},{"event":"commented","created_at":"2026-12-04T10:07:00Z"}'
    [ -z "${HS_APPROVED_AT:-}" ] || ev="$ev"',{"event":"labeled","label":{"name":"approved"},"created_at":"'"$HS_APPROVED_AT"'"}'
    jq -r "$jqx" <<<"$ev]"; exit ;;
  "api -X POST repos/o/mech/"*|"api -X PATCH repos/o/mech/"*|"api -X DELETE repos/o/mech/"*) echo "gh $*" >>"$HS_STATE/ghwrites"; exit 0 ;;
esac
case "$1 $2" in
  "auth status") exit 0 ;;
  "issue list") grep '^I ' "$f" 2>/dev/null; exit 0 ;;
  "pr list") grep '^P ' "$f" 2>/dev/null; exit 0 ;;
  "api graphql") exit 0 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$SHIM/gh"
export PATH="$SHIM:$PATH"
capture() { OUT="$(bash "$CLI" "$@" 2>&1)"; RC=$?; [ -z "${HS_DEBUG:-}" ] || printf '### crew %s (rc %s)\n%s\n' "$*" "$RC" "$OUT" >>"$HS_DEBUG"; }
calls() { grep -c "^$1" "$STATE/calls" 2>/dev/null || true; }

bash "$CLI" init --fleet a >/dev/null 2>&1; bash "$CLI" init --fleet b >/dev/null 2>&1
printf 'a-build claude builder\na-tri claude triage\n' >>"$FLEETS/a/fleet.roster"
printf 'b-rev codex reviewer\nb-build claude builder\n' >>"$FLEETS/b/fleet.roster"
echo FLEET_REPO=o/a >>"$FLEETS/a/fleet.conf"; echo FLEET_REPO=o/b >>"$FLEETS/b/fleet.conf"
for f in a b; do printf 'FLEET_MAX_RUNNING=4\nIDLE_TICKS_BEFORE_STOP=3\nHOST_TICK_READY_S=5\n' >>"$FLEETS/$f/fleet.conf"; done
# Every member's login and an empty record, so the tick reads whose work is whose.
for b in a-build a-tri; do CREW_CONFIG_DIR="$FLEETS/a" python3 "$ROOT/fleet-floor/server/floor/store.py" init >/dev/null; done
for b in b-rev b-build; do CREW_CONFIG_DIR="$FLEETS/b" python3 "$ROOT/fleet-floor/server/floor/store.py" init >/dev/null; done
login_of() {  # login_of FLEET BOX LOGIN
  printf '::engine 9.9.9\n::now 2026-12-04T09:00:00Z\n::statefiles .identity\n::filestart .identity\n%s\n::fileend\n::logstart\n::logend\n' "$3" \
    | CREW_CONFIG_DIR="$FLEETS/$1" python3 "$ROOT/fleet-floor/server/floor/store.py" ingest --box "$2" >/dev/null
}
login_of a a-build a-bot; login_of a a-tri a-tri-bot; login_of b b-rev b-rev-bot; login_of b b-build b-bot

reset_world() { rm -rf "$CREW_HOST_STATE_DIR/sched" "$FLEETS"/*/store/wake; : >"$STATE/calls"; rm -f "$STATE"/*.state "$STATE"/*.lock; }

# (1) Class across fleets: fleet a sorts first, but its only candidate is the
# triage sweep (class 3) while b's reviewer has a review (class 1). The budget
# holds one m box: b's review starts, a's sweep waits. 12 GiB → 8.8 GiB.
export CREW_HOST_MEM_BYTES=$((12 * 1024 ** 3))
reset_world
printf 'I 7 2026-12-04T08:00:00Z needs-triage -\n' >"$STATE/board.o_a"
printf 'P 30 2026-12-04T08:00:00Z someone 0 b-rev-bot ok ok - -\n' >"$STATE/board.o_b"
capture tick --dry-run
t class-review-in-the-later-fleet-starts 1 "$(grep -c '^  b-rev: starting why=review#o/b#30$' <<<"$OUT")"
t class-the-earlier-fleets-sweep-waits 1 "$(grep -c '^  a-tri: held — memory: 8GiB of 8GiB awake, it needs 4GiB' <<<"$OUT")"
t class-one-host-pass 1 "$(grep -c '^== host$' <<<"$OUT")"

# (2) Priority across fleets, same class: a's ready issue is p2, b's is p0.
reset_world
printf 'I 8 2026-12-04T08:00:00Z ready -\n' >"$STATE/board.o_a"
printf 'I 9 2026-12-04T08:00:00Z ready,priority:p0 -\n' >"$STATE/board.o_b"
capture tick --dry-run
t prio-the-p0-builder-starts 1 "$(grep -c '^  b-build: starting why=ready#o/b#9$' <<<"$OUT")"
t prio-the-p2-builder-waits 1 "$(grep -c '^  a-build: held — memory:' <<<"$OUT")"
t prio-the-queue-is-written 1 "$(jq -e '.queue | length >= 2' "$CREW_HOST_STATE_DIR/sched/last.dry.json" >/dev/null && echo 1 || echo 0)"
t prio-the-queue-names-the-order "b-build a-build" "$(jq -r '[.queue[] | select(.box == "b-build" or .box == "a-build") | .box] | join(" ")' "$CREW_HOST_STATE_DIR/sched/last.dry.json")"

# (3) A real start, then a held member's wait is counted, and cleared once it starts.
reset_world
capture tick
t start-really-starts 1 "$(calls 'start b-build')"
t start-notes-why-it-is-awake 1 "$(grep -c ' b ' "$CREW_HOST_STATE_DIR/sched/awake/b-build" 2>/dev/null)"
t held-a-pass-is-counted 1 "$(cat "$CREW_HOST_STATE_DIR/sched/held/a-build" 2>/dev/null)"
t start-hands-the-box-its-reason 1 "$(calls 'wake b-build')"
t start-records-the-digest-on-admission 1 "$([ -f "$FLEETS/b/store/wake/b-build.o_b.digest" ] && echo 1 || echo 0)"
t held-records-no-digest 0 "$(find "$FLEETS/a/store/wake" -name 'a-build.*' 2>/dev/null | wc -l | tr -d ' ')"

# (4) Making room: b-build is awake on a p3 item (class 2, p3), idle, past its
# stay; a p0 review in fleet a arrives... a has no reviewer, so: a's builder on
# a p0 ready issue (class 2, p0) — two steps above p3 — stops it.
reset_world
echo running >"$STATE/b-build.state"
mkdir -p "$CREW_HOST_STATE_DIR/sched/awake"
printf '%s b 2 3 ready#o/b#9\n' "$(( $(date +%s) - 3600 ))" >"$CREW_HOST_STATE_DIR/sched/awake/b-build"
printf 'I 8 2026-12-04T08:00:00Z ready,priority:p0 -\n' >"$STATE/board.o_a"
: >"$STATE/board.o_b"
echo 1 >"$STATE/b-build.idle"
capture tick
t room-the-idle-p3-box-is-stopped "drain b-build|down b-build" "$(grep -E '^(drain|down) b-build' "$STATE/calls" | paste -sd'|' -)"
t room-the-p0-candidate-starts 1 "$(calls 'start a-build')"
t room-is-counted 1 "$(grep -c '^host: started 1, held [0-9]*, stopped for room 1;' <<<"$OUT")"
t room-the-stopped-box-forgets-its-note 0 "$([ -e "$CREW_HOST_STATE_DIR/sched/awake/b-build" ] && echo 1 || echo 0)"
# ...and never past the disk's critical mark (#993): the same world with the
# pool at 95% holds the p0 candidate for the disk and stops nobody for it —
# the stopped box's room would only go to a box that grows the pool.
cat >"$SHIM/incus" <<'INCUSEOF'
#!/usr/bin/env bash
case "$*" in
  "profile device get box-profile root pool") echo default ;;
  "storage info default --bytes") printf 'info:\n  space used: 95\n  total space: 100\n' ;;
  *) exit 1 ;;
esac
INCUSEOF
chmod +x "$SHIM/incus"
reset_world
echo running >"$STATE/b-build.state"
mkdir -p "$CREW_HOST_STATE_DIR/sched/awake"
printf '%s b 2 3 ready#o/b#9\n' "$(( $(date +%s) - 3600 ))" >"$CREW_HOST_STATE_DIR/sched/awake/b-build"
printf 'I 8 2026-12-04T08:00:00Z ready,priority:p0 -\n' >"$STATE/board.o_a"
capture tick
t disk-critical-makes-no-room "" "$(grep -E '^(drain|down) b-build' "$STATE/calls" | paste -sd'|' -)"
t disk-critical-holds-the-p0-candidate 1 "$(grep -c '^  a-build: held — disk: the storage pool is 95% used' <<<"$OUT")"
t disk-critical-starts-nothing 0 "$(calls 'start a-build')"
rm -f "$SHIM/incus"; rm -rf "$CREW_HOST_STATE_DIR/disk"

# ...never a box in a session,
reset_world
echo running >"$STATE/b-build.state"; printf 'held 40\n' >"$STATE/b-build.lock"
mkdir -p "$CREW_HOST_STATE_DIR/sched/awake"
printf '%s b 2 3 ready#o/b#9\n' "$(( $(date +%s) - 3600 ))" >"$CREW_HOST_STATE_DIR/sched/awake/b-build"
capture tick
t room-never-a-box-in-a-session 0 "$(calls 'down b-build')"
t room-the-candidate-waits-instead 1 "$(grep -c '^  a-build: held — memory:' <<<"$OUT")"
rm -f "$STATE/b-build.lock"
# ...never one just started,
reset_world
echo running >"$STATE/b-build.state"
mkdir -p "$CREW_HOST_STATE_DIR/sched/awake"
printf '%s b 2 3 ready#o/b#9\n' "$(date +%s)" >"$CREW_HOST_STATE_DIR/sched/awake/b-build"
capture tick
t room-never-one-inside-its-stay 0 "$(calls 'down b-build')"
# ...never for a step too small (p1 over p2),
reset_world
echo running >"$STATE/b-build.state"
mkdir -p "$CREW_HOST_STATE_DIR/sched/awake"
printf '%s b 2 2 ready#o/b#9\n' "$(( $(date +%s) - 3600 ))" >"$CREW_HOST_STATE_DIR/sched/awake/b-build"
printf 'I 8 2026-12-04T08:00:00Z ready,priority:p1 -\n' >"$STATE/board.o_a"
capture tick
t room-not-for-a-single-step 0 "$(calls 'down b-build')"
# ...and never one started by hand (no note).
reset_world
echo running >"$STATE/b-build.state"
printf 'I 8 2026-12-04T08:00:00Z ready,priority:p0 -\n' >"$STATE/board.o_a"
capture tick
t room-never-one-started-by-hand 0 "$(calls 'down b-build')"

# (5) Over the budget with nothing asked: back under, the noted idle box first.
reset_world
echo running >"$STATE/a-build.state"; echo running >"$STATE/b-build.state"
mkdir -p "$CREW_HOST_STATE_DIR/sched/awake"
printf '%s b 2 3 ready#o/b#9\n' "$(( $(date +%s) - 3600 ))" >"$CREW_HOST_STATE_DIR/sched/awake/b-build"
: >"$STATE/board.o_a"; : >"$STATE/board.o_b"
capture tick
t over-budget-is-said 1 "$(grep -c 'the host is over its memory budget by' <<<"$OUT")"
t over-budget-stops-the-noted-idle-box 1 "$(calls 'down b-build')"
t over-budget-leaves-the-hand-started-one 0 "$(calls 'down a-build')"

# (6) The planner (#938): made by crew planner init, admitted past the budget,
# never stopped for room or idleness, woken by an escalation anywhere.
reset_world
capture planner init --repo o/log --name planner-1 --login planner-bot
t planner-init-exits-0 0 "$RC"
t planner-init-writes-the-member "planner-1 claude planner size=s" "$(awk '!/^[[:space:]]*(#|$)/' "$FLEETS/planner/fleet.roster")"
t planner-init-home-repo FLEET_REPO=o/log "$(grep '^FLEET_REPO=' "$FLEETS/planner/fleet.conf")"
t planner-init-trusts-its-login planner-bot "$(bash "$CLI" policy --json | jq -r '.keys[] | select(.key == "TRUSTED_MINTERS") | .value')"
capture planner init --repo o/log --name planner-1 --login planner-bot
t planner-init-again-is-a-no-op 1 "$(awk '!/^[[:space:]]*(#|$)/' "$FLEETS/planner/fleet.roster" | wc -l | tr -d ' ')"
capture planner
t planner-show-reads-the-fleets-repos 1 "$(grep -c 'reads beside it: o/a o/b$' <<<"$OUT")"
CREW_CONFIG_DIR="$FLEETS/planner" python3 "$ROOT/fleet-floor/server/floor/store.py" init >/dev/null
login_of planner planner-1 planner-bot
export CREW_HOST_CONF="$CREW_HOST_STATE_DIR/host.conf"
bash "$CLI" policy set PLANNER_PLAN_HOUR=23 >/dev/null
# "Before its hour" is 12:00 on a clock the test holds: at 23:xx UTC the real
# one has reached 23 and the plan is due (#951: CI at 23:30 read it).
mkdir -p "$TMP/clock"
printf '#!/bin/sh\n[ "$*" = "+%%H" ] && { echo 12; exit 0; }\nexec %s "$@"\n' "$(command -v date)" >"$TMP/clock/date"
chmod +x "$TMP/clock/date"
printf 'I 3 2026-12-04T08:00:00Z needs-triage,cross-repo -\n' >"$STATE/board.o_a"
: >"$STATE/board.o_b"; printf 'I 1 2026-12-04T08:00:00Z - -\n' >"$STATE/board.o_log"
echo running >"$STATE/b-build.state"
mkdir -p "$CREW_HOST_STATE_DIR/sched/awake"
printf '%s b 2 3 ready#o/b#9\n' "$(( $(date +%s) - 3600 ))" >"$CREW_HOST_STATE_DIR/sched/awake/b-build"
PATH="$TMP/clock:$PATH" capture tick --dry-run
t planner-reads-every-fleets-board 1 "$(grep -c '^  planner-1: starting why=.*escalation#o/a#3' <<<"$OUT")"
t planner-reads-its-own-repo 1 "$(grep -c '^  planner-1: starting why=.*log#o/log#1' <<<"$OUT")"
t planner-plan-not-due-before-its-hour 0 "$(grep -c 'plan#daily' <<<"$OUT")"
bash "$CLI" policy set PLANNER_PLAN_HOUR=00 >/dev/null
capture tick
t planner-plan-due-from-its-hour 1 "$(grep -c '^  planner-1: starting why=.*plan#daily' <<<"$OUT")"
t planner-is-admitted-past-the-budget 1 "$(calls 'start planner-1')"
t planner-plan-is-marked-once-carried "$(date +%F)" "$(cat "$FLEETS/planner/store/wake/planner-1.plan-last" 2>/dev/null)"
: >"$STATE/calls"; echo 9 >"$STATE/planner-1.idle"
printf 'I 8 2026-12-04T08:00:00Z ready,priority:p0 -\n' >"$STATE/board.o_a"
capture tick
t planner-is-never-stopped-for-idleness 1 "$(grep -c '^  planner-1: the planner — kept awake, idle 9' <<<"$OUT")"
t planner-is-never-stopped 0 "$(calls 'down planner-1')"
t planner-plan-not-twice-a-day 0 "$(grep -c 'plan#daily' <<<"$OUT")"
unset CREW_HOST_CONF

# (7) The sentinel's instruments (#941): six sessions dying at launch on
# a-build, one alert on opening, none on the next tick, one on clearing.
reset_world
cat >"$TMP/alert.sh" <<'ALERT'
#!/usr/bin/env bash
cat >>"$HS_STATE/alerts"
ALERT
chmod +x "$TMP/alert.sh"
printf 'FLEET_FLOOR_ALERT_CHANNEL="%s"\n' "$TMP/alert.sh" >>"$FLEETS/a/fleet.conf"
: >"$STATE/board.o_a"; : >"$STATE/board.o_b"; : >"$STATE/board.o_log"
python3 - "$FLEETS/a/store/fleet.sqlite" <<'PY'
import sqlite3, sys, base64, datetime
c = sqlite3.connect(sys.argv[1])
banner = base64.b64encode("You've hit your weekly limit · resets 1pm (UTC)".encode()).decode()
now = datetime.datetime.now(datetime.timezone.utc)
for i in range(6):
    t = (now - datetime.timedelta(minutes=10 * i)).strftime("%Y-%m-%dT%H:%M:%SZ")
    c.execute("INSERT INTO sessions(box, ts_end, kind, key, rc, dur_s, outcome, reply_tail, input_tokens, output_tokens, pool) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
              ("a-build", t, "build", "o/a#%d" % i, 1, 2, "TERMINAL", banner, 0, 0, "agent--max-claude"))
c.commit()
PY
capture tick
t sentinel-opens-dying-at-launch 1 "$(grep -c '^  sentinel: OPENED critical dying-at-launch:a-build/build — 6 build sessions on a-build ended at launch' <<<"$OUT")"
t sentinel-alerts-once-on-opening 1 "$(grep -c 'dying-at-launch:a-build/build' "$STATE/alerts" 2>/dev/null)"
capture sentinel --json
t sentinel-lists-the-finding 1 "$(jq '[.[] | select(.id == "dying-at-launch:a-build/build" and .needs_human)] | length' <<<"$OUT")"
capture tick
t sentinel-does-not-re-alert-a-standing-finding 1 "$(grep -c 'dying-at-launch:a-build/build' "$STATE/alerts" 2>/dev/null)"
python3 -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('DELETE FROM sessions'); c.commit()" "$FLEETS/a/store/fleet.sqlite"
capture tick
t sentinel-clears-and-says-so 1 "$(grep -c '^  sentinel: cleared dying-at-launch:a-build/build' <<<"$OUT")"
t sentinel-alerts-once-on-clearing 1 "$(grep -c '^✅ .*cleared .*dying-at-launch:a-build/build' "$STATE/alerts" 2>/dev/null)"
# A candidate held by its fleet's cap for 30 passes: held-long.
login_of b b-rev b-rev-bot
echo running >"$STATE/b-build.state"; echo 'FLEET_MAX_RUNNING=1' >>"$FLEETS/b/fleet.conf"
printf 'P 31 2026-12-04T08:00:00Z someone 0 b-rev-bot ok ok - -\n' >"$STATE/board.o_b"
mkdir -p "$CREW_HOST_STATE_DIR/sched/held"; echo 30 >"$CREW_HOST_STATE_DIR/sched/held/b-rev"
capture tick
t sentinel-flags-held-long 1 "$(grep -c 'OPENED warn held-long:b-rev' <<<"$OUT")"
# Pressure (#945-#947): the pass is history, the hold names its cause, the
# candidate's oldest reason and its login ride on the decision.
H="$CREW_HOST_STATE_DIR/sched/history.sqlite"
t pressure-every-real-pass-recorded 1 "$(python3 -c 'import sqlite3,sys; print(int(sqlite3.connect(sys.argv[1]).execute("SELECT COUNT(*) FROM passes").fetchone()[0] >= 1))' "$H" 2>/dev/null)"
t pressure-hold-cause-is-caps "b-rev caps" "$(python3 -c 'import sqlite3,sys; print(*sqlite3.connect(sys.argv[1]).execute("SELECT box, cause FROM holds WHERE box = ?", ("b-rev",)).fetchone())' "$H" 2>/dev/null)"
t pressure-decision-carries-since-and-login "2026-12-04T08:00:00Z b-rev-bot" "$(jq -r '.queue[] | select(.box == "b-rev") | "\(.since) \(.login)"' "$CREW_HOST_STATE_DIR/sched/last.json")"
t pressure-record-is-idempotent unchanged "$(python3 "$ROOT/fleet-floor/server/floor/pressure.py" record --state "$CREW_HOST_STATE_DIR")"
capture pressure --json
t pressure-json-held-now-by-cause 1 "$(jq '.now.held_by_cause.caps' <<<"$OUT")"
t pressure-json-longest-wait-from-since 1 "$(jq '.now.longest_wait_s > 0' <<<"$OUT" | grep -c true)"
t pressure-json-has-24-hours 24 "$(jq '.hourly | length' <<<"$OUT")"
capture pressure
t pressure-text-says-held 1 "$(grep -c '^  held: .*caps' <<<"$OUT")"
capture pressure --hours 0
t pressure-refuses-a-zero-window 2 "$RC"
# The aggregates, pure (#945-#948): causes read off the pass's own words,
# flow from a GraphQL page, an account's headroom against its last limit.
PURE_PY="$(cd "$ROOT/fleet-floor/server" && python3 - <<'PYEOF'
from floor import pressure as P
print("cause", P.cause_of("memory: 8GiB of 8GiB awake, it needs 4GiB"), P.cause_of("cpu: 7 of 8 awake, it needs 2"),
      P.cause_of("host cap: 4 of 4 boxes running across the host's fleets"), P.cause_of("2 of 2 boxes running"),
      P.cause_of("spend: fleet a used 3 of its 2 daily tokens"), P.cause_of("its login is LIMITED on the build lane until x"),
      P.cause_of("the host has 1GiB available, short of 4GiB and its reserve"))
page = {"data": {"repository": {"pullRequests": {"nodes": [
  {"number": 1, "createdAt": "2026-12-03T10:00:00Z", "mergedAt": "2026-12-03T14:00:00Z",
   "reviews": {"nodes": [{"state": "CHANGES_REQUESTED"}, {"state": "APPROVED"}]},
   "closingIssuesReferences": {"nodes": [{"timelineItems": {"nodes": [{"createdAt": "2026-12-03T08:00:00Z", "label": {"name": "ready"}}]}}]},
   "commits": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {"nodes": [
     {"startedAt": "2026-12-03T13:00:00Z", "completedAt": "2026-12-03T13:10:00Z"},
     {}, {"startedAt": "2026-12-03T13:02:00Z", "completedAt": "2026-12-03T13:20:00Z"}]}}}}]}},
  {"number": 2, "createdAt": "2026-11-01T10:00:00Z", "mergedAt": "2026-11-02T10:00:00Z"}]}}}, "fleet": "a"}
f = P.fold_flow({"o/a": page}, {"by_fleet": [{"fleet": "a", "7d": {"cost_usd": 12.5}}]}, now=P._epoch("2026-12-04T09:00:00Z"))
r = f["repos"][0]
print("flow", r["merged"], r["lead_p50_s"], r["open_p50_s"], r["rounds_avg"], r["ci_p50_s"], r["cost_per_merged_usd"])
# A page cached before #963 (suites x runs) still folds; the query asks the rollup.
old = {"data": {"repository": {"pullRequests": {"nodes": [
  {"number": 3, "createdAt": "2026-12-03T10:00:00Z", "mergedAt": "2026-12-03T14:00:00Z",
   "commits": {"nodes": [{"commit": {"checkSuites": {"nodes": [{"checkRuns": {"nodes": [
     {"startedAt": "2026-12-03T13:00:00Z", "completedAt": "2026-12-03T13:05:00Z"}]}}]}}}]}}]}}}}
print("flowcache", P.fold_flow({"o/a": old}, now=P._epoch("2026-12-04T09:00:00Z"))["repos"][0]["ci_p50_s"],
      int("statusCheckRollup" in P.FLOW_QUERY), int("checkSuites" in P.FLOW_QUERY))
a = P.accounts({"by_account": [{"account": "acct", "7d": {"tokens": 90}, "limit_hits": 1, "last_limit": {"at": "x", "tokens_7d_before": 100}}],
                "dying_at_launch": [{"account": "acct", "n": 3}]}, {"acct": 7200})
print("acct", a[0]["headroom"], a[0]["limited_hours_7d"], a[0]["wasted_24h"])
PYEOF
)"
t pressure-causes "cause memory cpu caps caps spend limited memory" "$(grep '^cause' <<<"$PURE_PY")"
t pressure-flow-from-ready-to-merged "flow 1 21600 14400 2.0 1200 12.5" "$(grep '^flow ' <<<"$PURE_PY")"
t pressure-flow-rollup-not-suites-x-runs "flowcache 300 1 0" "$(grep '^flowcache' <<<"$PURE_PY")"
t pressure-account-headroom "acct 0.1 2.0 3" "$(grep '^acct' <<<"$PURE_PY")"
sed -i '/^FLEET_MAX_RUNNING=1$/d' "$FLEETS/b/fleet.conf"
sed -i '/FLEET_FLOOR_ALERT_CHANNEL/d' "$FLEETS/a/fleet.conf"

# (8) Spend (#944): crew usage --json reads every fleet; a daily ceiling
# holds a fleet's new work and never its attention. A roomy host, so memory
# holds nothing here.
reset_world
export CREW_HOST_MEM_BYTES=$((64 * 1024 ** 3))
python3 - "$FLEETS/b/store/fleet.sqlite" <<'PY'
import sqlite3, sys, datetime
c = sqlite3.connect(sys.argv[1])
t = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
c.execute("INSERT INTO sessions(box, ts_end, kind, key, rc, dur_s, outcome, input_tokens, output_tokens, model, pool) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
          ("b-build", t, "build", "o/b#1", 0, 600, "ok", 4000, 1000, "claude-haiku-5-5", "agent--max-1"))
c.commit()
PY
capture --fleet a usage --json
t usage-json-reads-every-fleet 5000 "$(jq '.by_fleet[] | select(.fleet == "b") | .["24h"].tokens' <<<"$OUT")"
t usage-json-prices-the-claude-5-family 1 "$(jq '[.by_fleet[] | select(.fleet == "b") | .["24h"] | select(.unpriced == 0 and .cost_usd > 0)] | length' <<<"$OUT")"
t usage-json-names-the-account 1 "$(jq '[.by_account[] | select(.account == "agent--max-1")] | length' <<<"$OUT")"
bash "$CLI" policy set "FLEET_DAILY_TOKENS=b=1000" >/dev/null
printf 'I 9 2026-12-04T08:00:00Z ready,priority:p0 -\n' >"$STATE/board.o_b"; : >"$STATE/board.o_a"
capture tick --dry-run
t ceiling-holds-the-fleets-new-work 1 "$(grep -c '^  b-build: held — spend: fleet b used 5000 of its 1000 daily tokens' <<<"$OUT")"
login_of b b-rev b-rev-bot
printf 'I 9 2026-12-04T08:00:00Z ready,priority:p0 -\nI 10 2026-12-04T08:00:00Z attention,ready b-bot\n' >"$STATE/board.o_b"
capture tick --dry-run
t ceiling-never-holds-attention 1 "$(grep -c '^  b-build: starting why=.*attention#o/b#10' <<<"$OUT")"
bash "$CLI" policy set FLEET_DAILY_TOKENS= >/dev/null
export CREW_HOST_MEM_BYTES=$((12 * 1024 ** 3))

# (9) The host runs the mechanic's remedies (#942): only once approved under
# propose, never outside the vocabulary or on a box no fleet lists.
reset_world
capture mechanic init --repo o/mech --name mech-1
t mechanic-init-exits-0 0 "$RC"
t mechanic-init-writes-the-member "mech-1 claude mechanic size=s" "$(awk '!/^[[:space:]]*(#|$)/' "$FLEETS/mechanic/fleet.roster")"
capture sentinel init --repo o/mech --name sent-1
t sentinel-init-writes-the-member "sent-1 claude sentinel size=s" "$(awk '!/^[[:space:]]*(#|$)/' "$FLEETS/sentinel/fleet.roster")"
login_of mechanic mech-1 mech-bot
echo running >"$STATE/b-build.state"
when="$(date -u -d '+3 hours' +%Y-%m-%dT%H:%MZ)"
export HS_REMEDY_ROWS="5 needs-action,remedied" HS_REMEDY_ACTION="crew-action: hold b-build build until $when"
capture tick
t remedy-waits-for-approval-under-propose 1 "$(grep -c '^  mechanic: #5 waits for approval (o/mech)' <<<"$OUT")"
t remedy-nothing-run-before-approval 0 "$(calls 'hold b-build')"
export HS_REMEDY_ROWS="5 needs-action,remedied,approved"
capture tick
t remedy-runs-once-approved 1 "$(grep -c "^  mechanic: ran 'hold b-build' for #5 — ok" <<<"$OUT")"
t remedy-writes-the-hold-on-the-box 1 "$(calls 'hold b-build')"
t remedy-comments-and-closes 1 "$(grep -c 'api -X PATCH repos/o/mech/issues/5' "$STATE/ghwrites")"
export HS_REMEDY_ROWS="6 needs-action,remedied,approved" HS_REMEDY_ACTION="crew-action: wipe b-build"
capture tick
t remedy-outside-the-vocabulary-is-refused 1 "$(grep -c "^  mechanic: #6 refused — 'wipe' is not an action the host runs" <<<"$OUT")"
export HS_REMEDY_ROWS="7 needs-action,remedied,approved" HS_REMEDY_ACTION="crew-action: restart nobody-box"
capture tick
t remedy-on-a-box-no-fleet-lists-is-refused 1 "$(grep -c "^  mechanic: #7 refused — 'nobody-box' is no project fleet's member" <<<"$OUT")"
export HS_REMEDY_ROWS="8 needs-action,remedied" HS_REMEDY_ACTION="crew-action: hold b-build build until $when"
bash "$CLI" policy set MECHANIC_AUTONOMY=ring1 >/dev/null; : >"$STATE/calls"
capture tick
t remedy-ring1-runs-without-approval 1 "$(calls 'hold b-build')"
bash "$CLI" policy set MECHANIC_AUTONOMY=propose >/dev/null
# A mechanic fleet not migrated (#1014) runs no remedy, and says why rather
# than nothing (#1028 review M4).
sed -i 's|^FLEET_REPO=o/mech$|FLEET_REPO=|' "$FLEETS/mechanic/fleet.conf"; printf 'o/mech\n' >"$FLEETS/mechanic/repos.txt"
: >"$STATE/calls"
capture tick
t remedy-unmigrated-mechanic-is-said 1 "$(grep -cxF '  remedies: not run — the mechanic'"'"'s fleet not migrated (repos.txt) — crew --fleet mechanic fleet migrate-repo' <<<"$OUT")"
t remedy-unmigrated-mechanic-runs-nothing 0 "$(calls 'hold b-build')"
bash "$CLI" --fleet mechanic fleet migrate-repo >/dev/null 2>&1
t remedy-migrated-mechanic-has-its-home-again o/mech "$(sed -n 's/^FLEET_REPO=//p' "$FLEETS/mechanic/fleet.conf" | tail -1)"
# Only the mechanic's own login (or the engine's App) names the action, read
# from every page: a stranger's later line is not the action.
export HS_REMEDY_ROWS="9 needs-action,remedied,approved" HS_REMEDY_ACTION="crew-action: restage b-build"
export HS_REMEDY_STRANGER="crew-action: drain b-build"; : >"$STATE/calls"
capture tick
t remedy-a-strangers-line-is-not-the-action "1 0" "$(grep -c "^  mechanic: ran 'restage b-build' for #9" <<<"$OUT") $(grep -c "ran 'drain" <<<"$OUT")"
unset HS_REMEDY_STRANGER
export HS_REMEDY_ROWS="10 needs-action,remedied,approved" HS_REMEDY_AUTHOR="someone-else"
capture tick
t remedy-a-line-by-nobody-the-host-trusts-runs-nothing 1 "$(grep -c "^  mechanic: #10 names no action" <<<"$OUT")"
# The engine's App: its bot login names the service's remedies.
mkdir -p "$CREW_HOST_STATE_DIR/engine"
printf '{"id": 42, "slug": "crew-engine", "owner": "o"}\n' >"$CREW_HOST_STATE_DIR/engine/app.json"
: >"$CREW_HOST_STATE_DIR/engine/app.pem"
# Only the line that ends an engine remedy comment, right after its marker.
export HS_REMEDY_ROWS="11 needs-action,remedied,approved" HS_REMEDY_AUTHOR="crew-engine[bot]" HS_REMEDY_TYPE=Bot
export HS_REMEDY_BODY=$'**Action:** `restage b-build`\n\n```text\nwhy\n```\n\n<!-- crew-remedy m1 -->\ncrew-action: restage b-build\n'
capture tick
t remedy-the-apps-line-after-its-marker-is-the-action 1 "$(grep -c "^  mechanic: ran 'restage b-build' for #11" <<<"$OUT")"
export HS_REMEDY_ROWS="12 needs-action,remedied,approved"
export HS_REMEDY_BODY=$'a finding quoting a log:\ncrew-action: drain b-build\nand more'
capture tick
t remedy-a-line-the-app-quotes-elsewhere-is-no-action 1 "$(grep -c "^  mechanic: #12 names no action" <<<"$OUT")"
export HS_REMEDY_ROWS="13 needs-action,remedied,approved"
export HS_REMEDY_BODY=$'x <!-- crew-remedy m1 -->\ncrew-action: drain b-build'
capture tick
t remedy-a-marker-not-on-its-own-line-is-no-action 1 "$(grep -c "^  mechanic: #13 names no action" <<<"$OUT")"
export HS_REMEDY_ROWS="14 needs-action,remedied,approved" HS_REMEDY_TYPE=User
export HS_REMEDY_BODY=$'<!-- crew-remedy m1 -->\ncrew-action: drain b-build'
capture tick
t remedy-a-user-with-the-apps-name-is-not-the-app 1 "$(grep -c "^  mechanic: #14 names no action" <<<"$OUT")"
# The service (the App) and a mechanic box both answered (#994). The App
# posted `restart b-rev`, a person rejected it and turned the service off;
# the box then answered `hold`, approved: the App's older line must not run.
# The box's line the newest: ambiguous, left for a person — switch or not.
export HS_REMEDY_ROWS="18 needs-action,remedied,approved" HS_REMEDY_TYPE=Bot HS_REMEDY_ALSO="crew-action: hold b-build build until $when"
export HS_REMEDY_BODY=$'<!-- crew-remedy m2 -->\ncrew-action: restart b-rev'
: >"$STATE/calls"; : >"$STATE/ghwrites"
capture tick
t remedy-both-answered-off-the-apps-older-line-never-runs 0 "$(grep -c "^  mechanic: ran " <<<"$OUT")"
t remedy-both-answered-off-left-for-a-person 1 "$(grep -c "^  mechanic: #18 — the service (the engine's App) and a mechanic box both answered (the box's line is the newest) — ambiguous, left for a person (Needs you)$" <<<"$OUT")"
# Said on the issue, not only in the tick's log: commented once, labelled
# `ambiguous`, `approved` taken off — so Needs you lists it.
t remedy-ambiguous-commented-on-the-issue 1 "$(grep -c "api -X POST repos/o/mech/issues/18/comments -f body=Two mechanics answered this diagnosis: the service (the engine's App) with .restart b-rev. and a mechanic box with .hold b-build build until" "$STATE/ghwrites")"
t remedy-ambiguous-the-comment-names-the-newest 1 "$(grep -c "The newest is the box's, .hold b-build build until [^.]*.: approving it again runs that one" "$STATE/ghwrites")"
t remedy-ambiguous-labelled 1 "$(grep -c 'api -X POST repos/o/mech/issues/18/labels -f labels\[\]=ambiguous' "$STATE/ghwrites")"
t remedy-ambiguous-unapproved 1 "$(grep -c 'api -X DELETE repos/o/mech/issues/18/labels/approved' "$STATE/ghwrites")"
t remedy-ambiguous-not-done 0 "$(grep -c 'labels\[\]=done' "$STATE/ghwrites")"
# Under ring1 (no approval needed), labelled ambiguous already: said once, not again.
: >"$STATE/ghwrites"
export HS_REMEDY_ROWS="18 needs-action,remedied,ambiguous"
bash "$CLI" policy set MECHANIC_AUTONOMY=ring1 >/dev/null
capture tick
t remedy-ambiguous-ring1-waits-for-a-person "1 0 0" "$(grep -c "^  mechanic: #18 — still ambiguous (two mechanics answered) — waits for a person (Needs you)$" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT") $(grep -c 'issues/18' "$STATE/ghwrites")"
# Approved after the newest answer once, the approval since taken off: it
# chooses nothing — only `approved` still on the issue does.
export HS_APPROVED_AT=2026-12-04T10:05:00Z
capture tick
t remedy-an-approval-taken-off-chooses-nothing "1 0" "$(grep -c "^  mechanic: #18 — still ambiguous (two mechanics answered) — waits for a person (Needs you)$" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT")"
# The person approves after the newest answer: that answer runs (the box's
# hold here), and the App's older restart never does.
export HS_REMEDY_ROWS="18 needs-action,remedied,ambiguous,approved"
capture tick
t remedy-approved-after-the-newest-runs-it "1 0" "$(grep -c "^  mechanic: ran 'hold b-build' for #18" <<<"$OUT") $(grep -c "ran 'restart" <<<"$OUT")"
t remedy-approved-after-the-newest-says-so 1 "$(grep -c "^  mechanic: #18 — both mechanics answered; approved at 2026-12-04T10:05:00Z, after the newest answer (2026-12-04T10:04:00Z): it runs$" <<<"$OUT")"
bash "$CLI" policy set MECHANIC_AUTONOMY=propose >/dev/null
# An approval older than the newest answer chooses nothing.
export HS_REMEDY_ROWS="18 needs-action,remedied,approved" HS_APPROVED_AT=2026-12-04T10:03:00Z
: >"$STATE/ghwrites"
capture tick
t remedy-approved-before-the-newest-chooses-nothing "1 0" "$(grep -c "^  mechanic: #18 — .* ambiguous, left for a person (Needs you)$" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT")"
# Labelled ambiguous and still approved (taking `approved` off failed, or an
# answer came after the approval): Needs you would not list it — taken off
# again, nothing else written.
export HS_REMEDY_ROWS="18 needs-action,remedied,ambiguous,approved"
: >"$STATE/ghwrites"
capture tick
t remedy-ambiguous-still-approved-unapproved-again "1 1 1 0" "$(grep -c "^  mechanic: #18 — still ambiguous" <<<"$OUT") $(grep -c 'issues/18' "$STATE/ghwrites") $(grep -c 'api -X DELETE repos/o/mech/issues/18/labels/approved' "$STATE/ghwrites") $(grep -c "^  mechanic: ran " <<<"$OUT")"
# Its label events unreadable: never read as "not approved" — left as it is,
# nothing written (a person's approval is not taken off on a failed read).
export HS_REMEDY_ROWS="18 needs-action,remedied,approved" HS_EVENTS_FAIL=1
: >"$STATE/ghwrites"
capture tick
t remedy-events-unread-left-as-it-is "1 0 0" "$(grep -c "^  mechanic: #18 — its label events could not be read — left as it is this tick$" <<<"$OUT") $(grep -c 'issues/18' "$STATE/ghwrites") $(grep -c "^  mechanic: ran " <<<"$OUT")"
unset HS_REMEDY_ALSO HS_APPROVED_AT HS_EVENTS_FAIL
# The App's line the newest, the service off: still a person's call.
export HS_REMEDY_ROWS="19 needs-action,remedied,approved" HS_REMEDY_BEFORE="crew-action: drain b-build"
export HS_REMEDY_BODY=$'<!-- crew-remedy m3 -->\ncrew-action: restage b-build'
capture tick
t remedy-app-newest-service-off-left-for-a-person "1 0" "$(grep -c "^  mechanic: #19 — .* both answered (the service is off) — ambiguous, left for a person (Needs you)$" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT")"
t remedy-app-newest-the-comment-names-the-newest 1 "$(grep -c "The newest is the service's, .restage b-build.: approving it again runs that one" "$STATE/ghwrites")"
# Labelled ambiguous under ring1, then the service turned on, the App's line
# still the newest: still a person's — the switch does not release it.
export HS_REMEDY_ROWS="19 needs-action,remedied,ambiguous"
bash "$CLI" policy set MECHANIC_AUTONOMY=ring1 >/dev/null
printf 'MECHANIC_SERVICE_BOX=crew-host\n' >>"$FLEETS/mechanic/fleet.conf"
capture tick
t remedy-ambiguous-then-service-on-still-waits "1 0" "$(grep -c "^  mechanic: #19 — still ambiguous (two mechanics answered) — waits for a person (Needs you)$" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT")"
sed -i '/^MECHANIC_SERVICE_BOX=/d' "$FLEETS/mechanic/fleet.conf"
bash "$CLI" policy set MECHANIC_AUTONOMY=propose >/dev/null
# Approved after the App's newest line, the service off: the App's line runs,
# the box's set aside — said on the issue.
export HS_REMEDY_ROWS="19 needs-action,remedied,ambiguous,approved" HS_APPROVED_AT=2026-12-04T10:05:00Z
: >"$STATE/ghwrites"
capture tick
t remedy-approved-after-the-apps-newest-runs-it "1 0" "$(grep -c "^  mechanic: ran 'restage b-build' for #19" <<<"$OUT") $(grep -c "ran 'drain" <<<"$OUT")"
# shellcheck disable=SC2016  # literal backticks, as the comment writes them
t remedy-approved-after-the-apps-newest-the-comment-says-so 1 "$(grep -c 'the line of the engine App ran, and a mechanic box line (`crew-action: drain b-build`) was set aside' "$STATE/ghwrites")"
unset HS_APPROVED_AT
export HS_REMEDY_ROWS="19 needs-action,remedied,approved"
# ...and with the service on, the App's newest line is the action, said so.
printf 'MECHANIC_SERVICE_BOX=crew-host\n' >>"$FLEETS/mechanic/fleet.conf"
: >"$STATE/ghwrites"
capture tick
t remedy-app-newest-service-on-runs "1 0" "$(grep -c "^  mechanic: ran 'restage b-build' for #19" <<<"$OUT") $(grep -c "ran 'drain" <<<"$OUT")"
t remedy-app-newest-service-on-says-so 1 "$(grep -c "^  mechanic: #19 — .* the service is on and its line is the newest: the App's line is the action, the box's (crew-action: drain b-build) is set aside$" <<<"$OUT")"
# shellcheck disable=SC2016  # literal backticks, as the comment writes them
t remedy-app-newest-service-on-the-comment-says-so 1 "$(grep -c 'the line of the engine App ran, and a mechanic box line (`crew-action: drain b-build`) was set aside' "$STATE/ghwrites")"
# The box's line the newest though the service is on (the box answered
# despite standing down): ambiguous, left for a person.
unset HS_REMEDY_BEFORE
export HS_REMEDY_ROWS="20 needs-action,remedied,approved" HS_REMEDY_ALSO="crew-action: drain b-build"
capture tick
t remedy-box-newest-service-on-left-for-a-person "1 0" "$(grep -c "^  mechanic: #20 — .* both answered (the box's line is the newest) — ambiguous, left for a person (Needs you)$" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT")"
unset HS_REMEDY_ALSO
sed -i '/^MECHANIC_SERVICE_BOX=/d' "$FLEETS/mechanic/fleet.conf"
unset HS_REMEDY_BODY HS_REMEDY_TYPE
# Ambiguous holds whatever is read later: one of the two answers no longer
# read (the App unconfigured, a login unread, a comment deleted) does not
# make the other the action. Only the App's line read, under ring1: waits.
export HS_REMEDY_ROWS="21 needs-action,remedied,ambiguous" HS_REMEDY_AUTHOR="crew-engine[bot]" HS_REMEDY_TYPE=Bot
export HS_REMEDY_BODY=$'<!-- crew-remedy m4 -->\ncrew-action: restage b-build'
bash "$CLI" policy set MECHANIC_AUTONOMY=ring1 >/dev/null
: >"$STATE/ghwrites"
capture tick
t remedy-ambiguous-one-answer-left-ring1-waits "1 0" "$(grep -c "^  mechanic: #21 — still ambiguous, and only one of the two answers is read now — waits for a person (Needs you; removing the ambiguous label lets the usual rules run it)$" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT")"
bash "$CLI" policy set MECHANIC_AUTONOMY=propose >/dev/null
# Only the box's line read, `approved` from before that line: waits, and
# `approved` is taken off again.
export HS_REMEDY_ROWS="21 needs-action,remedied,ambiguous,approved" HS_REMEDY_AUTHOR=mech-bot HS_REMEDY_TYPE=User HS_APPROVED_AT=2026-12-04T10:01:00Z
export HS_REMEDY_BODY=$'the reason\ncrew-action: drain b-build'
: >"$STATE/ghwrites"
capture tick
t remedy-ambiguous-one-answer-stale-approval-waits "1 0 1" "$(grep -c "^  mechanic: #21 — still ambiguous" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT") $(grep -c 'api -X DELETE repos/o/mech/issues/21/labels/approved' "$STATE/ghwrites")"
# Approved after it, still only one side read: the approval was for the
# newest of two answers, which cannot be told now — waits, runs nothing.
export HS_APPROVED_AT=2026-12-04T10:05:00Z
: >"$STATE/ghwrites"
capture tick
t remedy-ambiguous-one-answer-fresh-approval-still-waits "1 0" "$(grep -c "^  mechanic: #21 — still ambiguous, and only one of the two answers is read now" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT")"
# A line edited after the approval is newer than it (updated_at): the
# approval no longer chooses — both answered, the box's edited the newest.
export HS_REMEDY_ROWS="22 needs-action,remedied,ambiguous,approved" HS_REMEDY_AUTHOR="crew-engine[bot]" HS_REMEDY_TYPE=Bot
export HS_REMEDY_BODY=$'<!-- crew-remedy m5 -->\ncrew-action: restage b-build' HS_REMEDY_ALSO="crew-action: drain b-build" HS_REMEDY_ALSO_EDITED=2026-12-04T10:06:00Z
: >"$STATE/ghwrites"
capture tick
t remedy-edited-after-the-approval-waits "1 0 1" "$(grep -c "^  mechanic: #22 — still ambiguous" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT") $(grep -c 'api -X DELETE repos/o/mech/issues/22/labels/approved' "$STATE/ghwrites")"
unset HS_REMEDY_ALSO HS_REMEDY_ALSO_EDITED HS_APPROVED_AT HS_REMEDY_BODY HS_REMEDY_TYPE
# An older comment edited later never makes its line the action: the last
# line in the thread is (an edit only dates the answers, for an approval).
export HS_REMEDY_ROWS="23 needs-action,remedied,approved" HS_REMEDY_AUTHOR=mech-bot HS_REMEDY_TYPE=User
export HS_REMEDY_BEFORE="crew-action: drain b-build" HS_REMEDY_BEFORE_EDITED=2026-12-04T10:06:00Z HS_REMEDY_BODY=$'the reason\ncrew-action: restage b-build'
capture tick
t remedy-an-edited-older-line-does-not-win "1 0" "$(grep -c "^  mechanic: ran 'restage b-build' for #23" <<<"$OUT") $(grep -c "ran 'drain" <<<"$OUT")"
unset HS_REMEDY_BEFORE HS_REMEDY_BEFORE_EDITED
# A line holding a tab (or any control character) is no action: a tab would
# forge the record's time field.
export HS_REMEDY_ROWS="24 needs-action,remedied,approved" HS_REMEDY_BODY=$'the reason\ncrew-action: drain b-build\t2000-01-01T00:00:00Z'
capture tick
t remedy-a-line-with-a-tab-is-no-action "1 0" "$(grep -c "^  mechanic: #24 names no action" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT")"
export HS_REMEDY_ROWS="25 needs-action,remedied,approved" HS_REMEDY_AUTHOR="crew-engine[bot]" HS_REMEDY_TYPE=Bot
export HS_REMEDY_BODY=$'<!-- crew-remedy m6 -->\ncrew-action: drain b-build\t2000-01-01T00:00:00Z'
capture tick
t remedy-an-app-line-with-a-tab-is-no-action "1 0" "$(grep -c "^  mechanic: #25 names no action" <<<"$OUT") $(grep -c "^  mechanic: ran " <<<"$OUT")"
export HS_REMEDY_AUTHOR=mech-bot
unset HS_REMEDY_BODY HS_REMEDY_TYPE
# A thread that could not be read whole runs nothing (a partial read could
# hold only an older action).
export HS_REMEDY_ROWS="15 needs-action,remedied,approved" HS_REMEDY_AUTHOR=mech-bot HS_REMEDY_READ_FAIL=1; : >"$STATE/calls"
capture tick
t remedy-a-thread-not-read-whole-is-left-for-a-person "1 0" \
  "$(grep -c "^  mechanic: #15 — its thread could not be read whole — left for a person" <<<"$OUT") $(grep -c "ran 'drain" <<<"$OUT")"
unset HS_REMEDY_READ_FAIL
# ...nor one whose comment cannot be decoded.
export HS_REMEDY_ROWS="17 needs-action,remedied,approved" HS_REMEDY_B64_BAD=1
capture tick
t remedy-a-comment-not-decoded-is-left-for-a-person 1 \
  "$(grep -c "^  mechanic: #17 — its thread could not be read whole — left for a person" <<<"$OUT")"
unset HS_REMEDY_B64_BAD
rm -rf "$CREW_HOST_STATE_DIR/engine"
# Neither the App nor a mechanic login known: nobody's line is the action.
cp "$FLEETS/mechanic/fleet.roster" "$TMP/mech.roster"
printf 'mech-2 claude mechanic\n' >"$FLEETS/mechanic/fleet.roster"
export HS_REMEDY_ROWS="16 needs-action,remedied,approved"
capture tick
t remedy-no-trusted-author-known-is-left-for-a-person 1 \
  "$(grep -c "^  mechanic: #16 — the host knows no author whose crew-action it runs" <<<"$OUT")"
cp "$TMP/mech.roster" "$FLEETS/mechanic/fleet.roster"
unset HS_REMEDY_ROWS HS_REMEDY_ACTION HS_REMEDY_AUTHOR

# ── the sentinel's and the mechanic's duties, offline (#941, #942) ─────────
(
  PASS=0 FAIL=0   # this subshell's own count; the parent adds it once
  DUTY_DIR="$TMP/chair-duty"; WORK_DIR="$TMP/chair-work"; mkdir -p "$DUTY_DIR" "$WORK_DIR"
  PROMPTS_DIR="$ROOT/shared/prompts"; REPOS_FILE="$DUTY_DIR/repos.txt"; ME="chair-bot"
  printf 'o/mech\n' >"$REPOS_FILE"
  # shellcheck source=shared/lib/common/conf.sh
  source "$ROOT/shared/lib/common/conf.sh"
  # shellcheck source=shared/lib/common/ledger.sh
  source "$ROOT/shared/lib/common/ledger.sh" 2>/dev/null || true
  log() { echo "LOG $*"; }; warn() { echo "WARN $*"; }
  ensure_checkout() { return 0; }
  gh() {
    case "$*" in
      *"issue list -R o/mech"*"--label needs-action"*) printf '12 2026-12-04T09:00:00Z\n' ;;
      *"issue view 12 -R o/mech"*) printf -- '--- #12 diagnosis: limited:b-build\nThe login is limited until 13:00. needs-action: hold the build lane.\n' ;;
    esac
  }
  run_session() { printf 'SESSION %s %s\n' "$1" "$2" >>"$DUTY_DIR/sessions"; printf '%s' "$5" >"$DUTY_DIR/prompt.$1"; RUN_SESSION_RC=0; }
  # shellcheck source=shared/lib/duty-chairs.sh
  source "$ROOT/shared/lib/duty-chairs.sh"
  printf '{"findings":[{"id":"limited:b-build","since":"2026-12-04T09:00:00Z","what":"its login is LIMITED"}]}' >"$DUTY_DIR/sentinel-evidence.json"
  duty_sentinel >/dev/null
  t sentinel-duty-one-session-per-new-finding "SESSION sentinel o/mech" "$(cat "$DUTY_DIR/sessions")"
  t sentinel-duty-prompt-names-the-finding 1 "$(grep -c '^- limited:b-build: its login is LIMITED$' "$DUTY_DIR/prompt.sentinel")"
  t sentinel-duty-prompt-never-acts 1 "$(grep -c 'You never act.' "$DUTY_DIR/prompt.sentinel")"
  : >"$DUTY_DIR/sessions"; duty_sentinel >/dev/null
  t sentinel-duty-a-diagnosed-finding-buys-nothing "" "$(cat "$DUTY_DIR/sessions")"
  duty_mechanic >/dev/null
  t mechanic-duty-one-session "SESSION mechanic o/mech" "$(cat "$DUTY_DIR/sessions")"
  t mechanic-duty-is-given-the-diagnosis 1 "$(grep -c 'The login is limited until 13:00. needs-action: hold the build lane.' "$DUTY_DIR/prompt.mechanic")"
  t mechanic-duty-is-given-no-evidence 0 "$(grep -c 'sentinel-evidence' "$DUTY_DIR/prompt.mechanic")"
  # shellcheck disable=SC2016  # literal backticks, as the prompt writes them
  t mechanic-duty-proposes-by-default 1 "$(grep -c 'remedied` and `proposal`' "$DUTY_DIR/prompt.mechanic")"
  t mechanic-duty-no-slot-left 0 "$(grep -c '{{' "$DUTY_DIR/prompt.mechanic")"
  # The mechanic as a service (#994): the switch staged into the box's conf
  # stands its duty down — no session, said — and only while it is set.
  : >"$DUTY_DIR/sessions"; rm -f "$DUTY_DIR/.seen-mechanic"
  OUTD="$(MECHANIC_SERVICE_BOX=crew-host duty_mechanic)"
  t mechanic-duty-stands-down-while-the-service-answers "" "$(cat "$DUTY_DIR/sessions")"
  t mechanic-duty-says-it-stands-down 1 "$(grep -c '^LOG mechanic: the mechanic runs as a service in crew-host — this box stands down (no session)$' <<<"$OUTD")"
  duty_mechanic >/dev/null
  t mechanic-duty-answers-again-once-it-is-unset "SESSION mechanic o/mech" "$(cat "$DUTY_DIR/sessions")"
  suite_finish >"$TMP/chair.result"
)
CHAIR_RESULT="$(cat "$TMP/chair.result" 2>/dev/null)"
PASS=$((PASS + $(sed -n 's/^passed \([0-9]*\), failed \([0-9]*\)$/\1/p' <<<"$CHAIR_RESULT" | tail -1)))
FAIL=$((FAIL + $(sed -n 's/^passed \([0-9]*\), failed \([0-9]*\)$/\2/p' <<<"$CHAIR_RESULT" | tail -1)))

# ── the planner's duty, offline (#938) ─────────────────────────────────────────
(
  PASS=0 FAIL=0   # this subshell's own count; the parent adds it once
  PATH="$TMP/clock:$PATH"   # 12:00, before PLANNER_PLAN_HOUR=23 (#951)
  DUTY_DIR="$TMP/lead-duty"; WORK_DIR="$TMP/lead-work"; mkdir -p "$DUTY_DIR" "$WORK_DIR"
  PROMPTS_DIR="$ROOT/shared/prompts"; REPOS_FILE="$DUTY_DIR/repos.txt"; ME="planner-bot"
  TIMEOUT_PLANNER=60; TIMEOUT_PLAN=60
  printf 'o/log\n' >"$REPOS_FILE"; printf 'o/a\no/b\n' >"$DUTY_DIR/planner-repos.txt"
  # shellcheck source=shared/lib/common/conf.sh
  source "$ROOT/shared/lib/common/conf.sh"
  # shellcheck source=shared/lib/common/ledger.sh
  source "$ROOT/shared/lib/common/ledger.sh" 2>/dev/null || true
  log() { echo "LOG $*"; }; warn() { echo "WARN $*"; }
  ensure_checkout() { return 0; }
  gh() {
    case "$*" in
      *"-R o/a "*"--label cross-repo"*) printf '3\t2026-12-04T08:00:00Z\tneeds the box first\n' ;;
      *"--label cross-repo"*) return 0 ;;
      *"-R o/log "*) printf '1\t2026-12-04T09:00:00Z\tplan the resize\n' ;;
    esac
  }
  run_session() { printf 'SESSION %s %s\n' "$1" "$2" >>"$DUTY_DIR/sessions"; printf '%s' "$5" >"$DUTY_DIR/prompt.$1"; RUN_SESSION_RC=0; }
  # shellcheck source=shared/lib/duty-planner.sh
  source "$ROOT/shared/lib/duty-planner.sh"
  PLANNER_PLAN_HOUR=23 WAKE_REASON=escalation#o/a#3 duty_planner >/dev/null
  t planner-duty-one-session-for-what-moved "SESSION planner o/log" "$(cat "$DUTY_DIR/sessions")"
  t planner-duty-prompt-names-the-escalation 1 "$(grep -c '^- escalation o/a#3: needs the box first$' "$DUTY_DIR/prompt.planner")"
  t planner-duty-prompt-names-its-own-item 1 "$(grep -c '^- home o/log#1: plan the resize$' "$DUTY_DIR/prompt.planner")"
  t planner-duty-prompt-reads-every-repo 1 "$(grep -c 'You read these repositories, each gated by its own fleet.s triage: o/log o/a o/b' "$DUTY_DIR/prompt.planner")"
  t planner-duty-proposes-by-default 1 "$(grep -c 'Propose before you file' "$DUTY_DIR/prompt.planner")"
  t planner-duty-no-slot-left 0 "$(grep -c '{{' "$DUTY_DIR/prompt.planner")"
  t planner-duty-ledgers-what-it-answered 2 "$(wc -l <"$DUTY_DIR/.seen-planner" | tr -d ' ')"
  : >"$DUTY_DIR/sessions"
  PLANNER_PLAN_HOUR=23 WAKE_REASON=cron duty_planner >/dev/null
  t planner-duty-nothing-moved-no-session "" "$(cat "$DUTY_DIR/sessions")"
  PLANNER_PLAN_HOUR=00 PLANNER_AUTONOMY=direct WAKE_REASON=plan#daily duty_planner >/dev/null
  t planner-duty-plan-pass "SESSION plan o/log" "$(cat "$DUTY_DIR/sessions")"
  t planner-duty-direct-autonomy-acts 1 "$(grep -c 'Act directly on plans' "$DUTY_DIR/prompt.plan")"
  t planner-duty-plan-stamped "$(date +%F)" "$(cat "$DUTY_DIR/.plan-last")"
  # (#962) A home with no open issue, under duty.sh's own `set -euo pipefail`:
  # the escalation elsewhere still buys its session and the tick lives. Not in
  # an `||` list, where bash would switch `set -e` off and hide the exit.
  DUTY_DIR="$TMP/lead-duty-empty"; mkdir -p "$DUTY_DIR"; REPOS_FILE="$DUTY_DIR/repos.txt"
  printf 'o/log\n' >"$REPOS_FILE"; printf 'o/a\no/b\n' >"$DUTY_DIR/planner-repos.txt"
  gh() {
    case "$*" in
      *"-R o/a "*"--label cross-repo"*) printf '3\t2026-12-04T08:00:00Z\tneeds the box first\n' ;;
    esac
  }
  (
    set -euo pipefail
    PLANNER_PLAN_HOUR=23 WAKE_REASON=escalation#o/a#3 duty_planner >/dev/null
    echo lived >"$DUTY_DIR/lived"
  )
  t planner-duty-empty-home-tick-lives lived "$(cat "$DUTY_DIR/lived" 2>/dev/null)"
  t planner-duty-empty-home-still-wakes "SESSION planner o/log" "$(cat "$DUTY_DIR/sessions" 2>/dev/null)"
  suite_finish >"$TMP/lead.result"
)
LEAD_RESULT="$(cat "$TMP/lead.result" 2>/dev/null)"
PASS=$((PASS + $(sed -n 's/^passed \([0-9]*\), failed \([0-9]*\)$/\1/p' <<<"$LEAD_RESULT" | tail -1)))
FAIL=$((FAIL + $(sed -n 's/^passed \([0-9]*\), failed \([0-9]*\)$/\2/p' <<<"$LEAD_RESULT" | tail -1)))

PURE_RESULT="$(cat "$TMP/pure.result" 2>/dev/null)"
PASS=$((PASS + $(sed -n 's/^passed \([0-9]*\), failed \([0-9]*\)$/\1/p' <<<"$PURE_RESULT" | tail -1)))
FAIL=$((FAIL + $(sed -n 's/^passed \([0-9]*\), failed \([0-9]*\)$/\2/p' <<<"$PURE_RESULT" | tail -1)))
: "$PURE_FAIL"
suite_finish
