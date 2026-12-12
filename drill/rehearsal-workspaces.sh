#!/usr/bin/env bash
# drill/rehearsal-workspaces.sh — the `workspaces` (#814) and `floor-provision`
# (#815) legs, on a real box host.
#
#   workspaces       one floor in front of two fleets: each fleet's page and API
#                    hold only its own members; an action or a roster save on one
#                    fleet cannot reach a box of the other; the host tick counts
#                    the boxes every fleet runs; an unknown fleet is a 404; the
#                    unscoped API is the home fleet's.
#   floor-provision  a fleet made from the floor, empty; one triage member added
#                    with a roster save; Up's plan names exactly that box; the
#                    confirmed Create mints, starts and hires it as a streamed
#                    job; Hire again is a no-op at the same version; a second job
#                    is refused while one runs; Credentials logs it in from the
#                    round's own pool entry; one host tick on the empty registry
#                    starts nothing; the journal holds a line per job; a removed
#                    row leaves the box standing.
#
# Everything this leg makes lives under its own XDG_CONFIG_HOME and host state
# directory: the operator's fleets, index and host maintenance lock are never
# read or written. The round's fleet here is a definition over the round's own
# drill boxes; the leg's one box is crew-drill-floor, which it removes at the
# end unless the round keeps its boxes (REHEARSAL_KEEP=1).
#
# Verdicts go to REHEARSAL_WORKSPACES_STATUS and REHEARSAL_PROVISION_STATUS,
# one `ok|FAIL|skip <why>` line per case, folded by rehearsal-all.sh.
set -uo pipefail

BOXES=""
AGENT="claude"
LEGS_RUN="workspaces floor-provision"
usage() { echo "usage: drill/rehearsal-workspaces.sh --boxes \"<crew-drill-…> ...\" [--agent <name>] [--legs \"workspaces floor-provision\"]"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --boxes) BOXES="$2"; shift 2 ;;
    --agent) AGENT="$2"; shift 2 ;;
    --legs) LEGS_RUN="$2"; shift 2 ;;
    *) usage; exit 1 ;;
  esac
done
[ -n "${BOXES// /}" ] || { usage; exit 1; }
for b in $BOXES; do
  case "$b" in crew-drill-*) ;; *) echo "refusing non-drill box '$b'" >&2; exit 1 ;; esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The model each member the round writes runs (#915). A harness copy with no
# drill/model.sh beside it writes no model=, as before.
if [ -r "$ROOT/drill/model.sh" ]; then . "$ROOT/drill/model.sh"; else drill_model_of() { :; }; drill_model_token() { :; }; fi
# The one door into a box (#792): box_in enters as the agent on box 0.11.0 and
# later. A copy of this script with no shared/lib beside it (a test harness)
# keeps today's door.
if [ -r "$ROOT/shared/lib/box-entry.sh" ]; then
  # shellcheck disable=SC1091
  . "$ROOT/shared/lib/box-entry.sh"
else
  # shellcheck disable=SC2317  # reached only without shared/lib
  box_in() { local b="$1"; shift; box exec "$b" "$@"; }
fi
CREW="$ROOT/cli/crew"
PROV_BOX="crew-drill-floor"
command -v box >/dev/null || { echo "drill/rehearsal-workspaces.sh runs on a box HOST — no 'box' on PATH"; exit 1; }
command -v curl >/dev/null || { echo "drill/rehearsal-workspaces.sh needs curl"; exit 1; }

WS_VERDICTS=""; PV_VERDICTS=""; CUR=ws
verdict() { if [ "$CUR" = ws ]; then WS_VERDICTS="$WS_VERDICTS"$'\n'"$1"; else PV_VERDICTS="$PV_VERDICTS"$'\n'"$1"; fi; }
ok()   { echo "ok   $1"; verdict "ok $1"; }
fail() { echo "FAIL $1${2:+  — $2}"; verdict "FAIL $1${2:+ — $2}"; }
skip() { echo "skip $1${2:+  — $2}"; verdict "skip $1${2:+ — $2}"; }
t() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected [$2] got [$3]"; fi; }
want() { case " $LEGS_RUN " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

TMP="$(mktemp -d)"
export XDG_CONFIG_HOME="$TMP/xdg" CREW_HOST_STATE_DIR="$TMP/hoststate"
unset CREW_CONFIG_DIR CREW_FLEET CREW_FLEETS_DIR CREW_ROSTER CREW_FLOOR_ROSTER CREW_FLEET_WALK
mkdir -p "$XDG_CONFIG_HOME" "$CREW_HOST_STATE_DIR"
# The service's index (#822), here a scratch one: the round's fleet is `default`.
export CREW_FLEETS_DIR="$TMP/fleets"
FLEETS="$CREW_FLEETS_DIR"; DEF="$FLEETS/default"
PASS_W="$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | cut -c1-20)"
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
SRV=""
MINTED=0

# shellcheck disable=SC2317  # invoked by the EXIT trap below
cleanup() {
  local rc=$?
  [ -z "$SRV" ] || { kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; }
  if [ "$MINTED" -eq 1 ]; then
    if [ "${REHEARSAL_KEEP:-0}" = 1 ]; then
      echo "teardown: $PROV_BOX KEPT (--keep) — remove it with: drill/teardown.sh --box $PROV_BOX --yes"
    elif box rm --force "$PROV_BOX" >/dev/null 2>&1; then
      echo "teardown: removed $PROV_BOX"
    else
      echo "teardown: WARNING — could not remove $PROV_BOX; remove it with: drill/teardown.sh --box $PROV_BOX --yes" >&2
    fi
  fi
  rm -rf -- "$TMP"
  [ -z "${REHEARSAL_WORKSPACES_STATUS:-}" ] || printf '%s\n' "$WS_VERDICTS" >>"$REHEARSAL_WORKSPACES_STATUS"
  [ -z "${REHEARSAL_PROVISION_STATUS:-}" ] || printf '%s\n' "$PV_VERDICTS" >>"$REHEARSAL_PROVISION_STATUS"
  trap - EXIT
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# def_repo DIR — a fleet's one repository, FLEET_REPO in its fleet.conf (#1014).
def_repo() { sed -n 's/^FLEET_REPO=//p' "$1/fleet.conf" 2>/dev/null | tail -1 | tr -d "\"' "; }
api() {  # api METHOD PATH [BODY-FILE] -> "<body>\n<status>"
  if [ -n "${3:-}" ]; then
    curl -s -u "operator:$PASS_W" -X "$1" -H 'Content-Type: application/json' --data-binary "@$3" -w '\n%{http_code}' "http://127.0.0.1:$PORT$2"
  else
    curl -s -u "operator:$PASS_W" -X "$1" -w '\n%{http_code}' "http://127.0.0.1:$PORT$2"
  fi
}
post() { printf '%s' "$3" >"$TMP/body.json"; api "$1" "$2" "$TMP/body.json"; }
# A world mutation (#932): JSON, and the floor's own header, or the door is 403.
wpost() {
  printf '%s' "$3" >"$TMP/body.json"
  curl -s -u "operator:$PASS_W" -X "$1" -H 'Content-Type: application/json' -H 'X-Crew-Floor: 1' \
    --data-binary "@$TMP/body.json" -w '\n%{http_code}' "http://127.0.0.1:$PORT$2"
}
hdr() { curl -s -o /dev/null -D - -u "operator:$PASS_W" "http://127.0.0.1:$PORT$1" | tr -d '\r'; }
bodyof() { sed '$d'; }
codeof() { tail -1; }
jf() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)" 2>/dev/null; }

# --- the host: the round's fleet (default) and a second, empty one -----------------
echo "== workspaces — one floor, several fleets (#814)"
if ! "$CREW" init --fleet default >"$TMP/init.out" 2>&1; then
  echo "could not build the round's fleet with crew init: $(cat "$TMP/init.out")" >&2; exit 1
fi
: >"$DEF/fleet.roster"
for b in $BOXES; do printf '%s %s %s%s\n' "$b" "$AGENT" "${b#crew-drill-}" "$(drill_model_token "$AGENT")" >>"$DEF/fleet.roster"; done
printf 'FLEET_MAX_RUNNING=%s\n' "$(wc -w <<<"$BOXES")" >>"$DEF/fleet.conf"
# A scratch fleet's repository starts empty, and the chairs' rows below need a
# repository to name (rc31's round: `crew planner init --repo ""`). The drilled
# repository itself: public, read only (crew flow), never written.
[ -n "$(def_repo "$DEF")" ] || printf 'FLEET_REPO=heavy-duty/crew\n' >>"$DEF/fleet.conf"
"$CREW" init --fleet second >"$TMP/init2.out" 2>&1 || { echo "crew init --fleet second failed: $(cat "$TMP/init2.out")" >&2; exit 1; }
ok "two fleets on the host: the round's ($(wc -w <<<"$BOXES") boxes) and an empty one, both made by the CLI"

# The world's data dir (#932) — its layout, the seats the collector assigns,
# the training queue — a scratch one: unset, the collector falls back to the
# HOST's (service.conf's, then /var/lib/crew), and the rows below write a layout
# and demolish a fleet.
mkdir -p "$TMP/data"
CREW_DATA_DIR="$TMP/data" \
CREW_FLOOR_PASS="$PASS_W" CREW_FLOOR_USER=operator CREW_FLOOR_PORT="$PORT" CREW_FLOOR_BIND=127.0.0.1 \
CREW_FLOOR_INTERVAL=10 CREW_FLOOR_VERSION="$("$CREW" --version 2>/dev/null | head -1)" \
  python3 "$ROOT/fleet-floor/server/floor.py" >"$TMP/floor.log" 2>&1 &
SRV=$!
for _ in $(seq 1 120); do
  [ "$(api GET /api/fleets | codeof)" = 200 ] && [ "$(api GET /f/second/api/roster | codeof)" = 200 ] && break
  kill -0 "$SRV" 2>/dev/null || break
  sleep 0.5
done
if ! kill -0 "$SRV" 2>/dev/null; then
  fail "the floor came up over both fleets" "$(tail -5 "$TMP/floor.log")"; exit 1
fi
# The first poll of the round's fleet, before any reading of its units.
for _ in $(seq 1 120); do
  [ "$(api GET /api/fleet | bodyof | jf "len(d.get('units',[]))")" -ge 1 ] 2>/dev/null && break
  sleep 1
done

if want workspaces; then
  CUR=ws
  F="$(api GET /api/fleets | bodyof)"
  t "workspaces: the floor lists both fleets, the round's first" "default second" "$(jf "' '.join(f['id'] for f in d['fleets'])" <<<"$F")"
  t "workspaces: the round's fleet page holds only its boxes" "$(tr ' ' '\n' <<<"$BOXES" | sort | paste -sd' ' -)" \
    "$(api GET /f/default/api/fleet | bodyof | jf "' '.join(sorted(u['box'] for u in d['units']))")"
  t "workspaces: the second fleet's page holds none of them" "0" \
    "$(api GET /f/second/api/fleet | bodyof | jf "len(d['units'])")"
  t "workspaces: the unscoped API is the home fleet's" \
    "$(api GET /f/default/api/fleet | bodyof | jf "' '.join(sorted(u['box'] for u in d['units']))")" \
    "$(api GET /api/fleet | bodyof | jf "' '.join(sorted(u['box'] for u in d['units']))")"
  t "workspaces: an unknown fleet is 404 on the API" 404 "$(api GET /f/nope/api/fleet | codeof)"
  # The page is the world's (#932): every fleet's old address is sent to the
  # world, and the world page says there is no such fleet.
  t "workspaces: an unknown fleet's old address goes to the world, which names it (#932)" "302 /?fleet=nope" \
    "$(hdr /f/nope/ | sed -n 's/^HTTP\/[0-9.]* \([0-9]*\).*/\1/p' | head -1) $(hdr /f/nope/ | sed -n 's/^[Ll]ocation: //p')"
  first_box="${BOXES%% *}"
  before_cron="$(box_in "$first_box" -- bash -lc 'crontab -l 2>/dev/null | md5sum' </dev/null 2>/dev/null)"
  R="$(post POST /f/second/api/command "{\"action\":\"pause\",\"box\":\"$first_box\"}")"
  case "$(codeof <<<"$R")" in 4*) ok "workspaces: a pause posted to the second fleet naming a round box is refused" ;;
    *) fail "workspaces: a pause posted to the second fleet naming a round box is refused" "HTTP $(codeof <<<"$R")" ;; esac
  t "workspaces: ...and the box's crontab is untouched" "$before_cron" \
    "$(box_in "$first_box" -- bash -lc 'crontab -l 2>/dev/null | md5sum' </dev/null 2>/dev/null)"
  t "workspaces: ...and no pause marker was written for it" 0 "$(find "$DEF/store/paused" "$FLEETS/second/store/paused" -name "$first_box" 2>/dev/null | grep -c .)"
  etag="$(api GET /f/second/api/roster | bodyof | jf "d['etag']")"
  R="$(post POST /f/second/api/command "{\"action\":\"roster-set\",\"etag\":\"$etag\",\"members\":[{\"box\":\"$first_box\",\"agent\":\"$AGENT\",\"roles\":[\"triage\"]}]}")"
  t "workspaces: a roster save in the second fleet listing a round box is refused" 400 "$(codeof <<<"$R")"
  t "workspaces: ...naming the round's fleet" 1 "$(bodyof <<<"$R" | jf "d['error']" | grep -c "already on fleet 'default''s roster")"
  printf '%s %s triage\n' "$first_box" "$AGENT" >>"$FLEETS/second/fleet.roster"
  OUT="$("$CREW" --fleet second up --dry-run 2>&1)"
  t "workspaces: crew up in the second fleet would refuse the round box" 1 "$(grep -c "^$first_box: WOULD REFUSE — fleet 'default'" <<<"$OUT")"
  t "workspaces: ...and plans nothing for it" 0 "$(grep -c "^$first_box: WOULD \(create\|start\|hire\)" <<<"$OUT")"
  sed -i "/^$first_box /d" "$FLEETS/second/fleet.roster"
  OUT="$("$CREW" --fleet second tick --dry-run 2>&1)"
  running="$(for b in $BOXES; do box info "$b" --json 2>/dev/null | grep -c '"running"\|"Running"'; done | awk '$1>0{c++} END{print c+0}')"
  t "workspaces: the second fleet's tick weighs the round's running boxes (#935)" 1 \
    "$(grep -c "^host: memory .* awake ($running boxes)" <<<"$OUT")"
  # The host's scheduler on real boxes (#935, #936): the host pass weighs each
  # awake box at the memory incus says it carries — the same figure crew host
  # reads — and the policy is the host's, set from the floor through the CLI.
  # Dry-run and the policy put back: nothing here stops or starts a round box.
  "$CREW" --fleet default tick --dry-run >/dev/null 2>&1
  sched_dir="$("$CREW" policy --json 2>/dev/null | jf "d['sched_dir']")"
  dry_mem="$(jf "d['memory']['awake_bytes']" <"$sched_dir/last.dry.json")"
  host_mem="$("$CREW" --fleet default host --json 2>/dev/null | jf "sum(b.get('memory_bytes') or 0 for b in d['boxes'] if b.get('member') and b.get('state') == 'running')")"
  t "workspaces: the host pass weighs the round's boxes at what incus says they carry (#935)" "$host_mem" "$dry_mem"
  R="$(post POST /api/policy '{"set":{"HOST_AGING_TICKS":"5"}}')"
  t "workspaces: the floor sets the host's policy (#935)" 200 "$(codeof <<<"$R")"
  t "workspaces: ...and crew policy reads it back, from the file" "5 file" \
    "$("$CREW" policy --json | jf "next(k['value'] + ' ' + k['source'] for k in d['keys'] if k['key'] == 'HOST_AGING_TICKS')")"
  R="$(post POST /api/policy '{"set":{"HOST_CPU_RATIO_PCT":"lots"}}')"
  t "workspaces: the floor's policy refuses a value its key does not take" 400 "$(codeof <<<"$R")"
  "$CREW" policy set HOST_AGING_TICKS=6 >/dev/null 2>&1
  # The planner (#938): made by the CLI, reading every project fleet's repository.
  if "$CREW" planner init --repo "$(def_repo "$DEF")" --name crew-drill-planner >"$TMP/planner.out" 2>&1; then
    ok "workspaces: crew planner init makes the host's planner (#938)"
  else
    fail "workspaces: crew planner init makes the host's planner (#938)" "$(tail -2 "$TMP/planner.out")"
  fi
  t "workspaces: ...a fleet apart, listed as the planner" 1 \
    "$(api GET /api/fleets | bodyof | jf "sum(1 for f in d['fleets'] if f['id'] == 'planner' and f.get('planner'))")"
  t "workspaces: ...that reads the round's repositories beside its own" 1 \
    "$("$CREW" planner | grep -c "reads beside it: .*$(def_repo "$DEF")")"
  t "workspaces: ...and the floor's dock finds it" "True" "$(api GET /api/planner | bodyof | jf "d.get('present')")"
  # The other chairs (#941, #942), the instruments on the round's real
  # stores, Needs you and spend (#943, #944). No chair box is minted here.
  "$CREW" sentinel init --repo "$(def_repo "$DEF")" --name crew-drill-sentinel >/dev/null 2>&1
  "$CREW" mechanic init --repo "$(def_repo "$DEF")" --name crew-drill-mechanic >/dev/null 2>&1
  t "workspaces: crew sentinel init and crew mechanic init make the other chairs, listed apart (#941, #942)" "mechanic planner sentinel" \
    "$(api GET /api/fleets | bodyof | jf "' '.join(sorted(f['id'] for f in d['fleets'] if f.get('chair')))")"
  t "workspaces: the instruments read the round's real stores (#941)" 0 "$("$CREW" sentinel --json >/dev/null 2>&1; echo $?)"
  t "workspaces: crew usage --json reads the round's fleet (#944)" 1 \
    "$("$CREW" --fleet default usage --json 2>/dev/null | jf "int(any(f['fleet'] == 'default' for f in d['by_fleet']) or d['total']['7d']['sessions'] == 0)")"
  t "workspaces: Needs you answers (#943)" 200 "$(api GET /api/queue | codeof)"
  t "workspaces: the floor's spend answers (#944)" 200 "$(api GET /api/spend | codeof)"
  # Pressure (#945-#947): a dry pass is not history, so this asks for the
  # answer's shape over whatever the host's own ticks have recorded.
  t "workspaces: crew pressure --json answers over the host's history (#945)" 1 \
    "$("$CREW" pressure --json 2>/dev/null | jf "int(d['passes'] >= 0 and len(d['hourly']) == 24 and 'accounts' in d)")"
  t "workspaces: the floor's pressure answers (#945)" 200 "$(api GET /api/pressure | codeof)"
  # Flow (#948) through the engine's App: an answer, even with no PR merged.
  # rc32's red row dropped crew flow's stderr, which named GitHub's refusal
  # (#963): a red row prints it.
  FLOW_REPO="$(def_repo "$DEF")"
  FLOW_OUT="$("$CREW" flow --json --refresh 2>"$TMP/flow.err")"
  FLOW_READ="$(jf "int(any(r['repo'] == '$FLOW_REPO' for r in d['repos']))" <<<"$FLOW_OUT")"
  t "workspaces: crew flow --json answers for the round's repository (#948)" 1 "$FLOW_READ"
  [ "$FLOW_READ" = 1 ] || echo "  read: crew flow's stderr: $(tail -n 3 "$TMP/flow.err" | paste -sd' ' -)"
  rm -rf -- "$FLEETS/planner" "$FLEETS/sentinel" "$FLEETS/mechanic"
  # The floor is the HUD (#930), and a member's Messages tab reads a reply back:
  # a message from the floor runs one session of the box's own CLI, the poll
  # reports that session ended (matched by the log the message named), and the
  # reply reads back over /api/logs, the way the page reads it. Only a real box
  # runs the session, which is why these rows are the drill's: the suite's stub
  # can say the message started and nothing after.
  # The page is the world (#932): a fleet's old address sends the browser to
  # its building, and the world page carries the HUD.
  t "workspaces: a fleet's old address sends the browser to its building in the world (#932)" "302 /?fleet=default" \
    "$(hdr /f/default/ | sed -n 's/^HTTP\/[0-9.]* \([0-9]*\).*/\1/p' | head -1) $(hdr /f/default/ | sed -n 's/^[Ll]ocation: //p')"
  PAGE_HTML="$(api GET '/?fleet=default' | bodyof)"
  t "workspaces: the served page is the HUD — the Call's and the Cell's hotbars (#930)" "1 1" \
    "$(grep -c 'id="callbar"' <<<"$PAGE_HTML") $(grep -c 'id="cellbar"' <<<"$PAGE_HTML")"
  MSG_BOX="$(api GET /f/default/api/fleet | bodyof | jf "next((u['box'] for u in d['units'] if u.get('hired')=='yes' and u.get('state') in ('idle','working')), '')")"
  if [ -z "$MSG_BOX" ]; then
    skip "workspaces: a message from the floor reads its reply back (#930)" "no round box is running and hired"
  else
    R="$(post POST /f/default/api/command "{\"action\":\"message\",\"box\":\"$MSG_BOX\",\"prompt\":\"Reply with the single word PONG and nothing else.\"}")"
    MSG_LOG="$(bodyof <<<"$R" | jf "d['results'][0]['out']" | sed -n 's/^session started; log .*\/\([^/]*\.log\)$/\1/p')"
    t "workspaces: a message from the floor starts a session on $MSG_BOX, naming its log (#930)" "200 1" \
      "$(codeof <<<"$R") $([ -n "$MSG_LOG" ] && echo 1 || echo 0)"
    MSG_OUT=""
    if [ -n "$MSG_LOG" ]; then
      for _ in $(seq 1 180); do
        MSG_OUT="$(api GET /f/default/api/fleet | bodyof | jf "next((s.get('out') or '?' for u in d['units'] if u['box']=='$MSG_BOX' for s in (u.get('sessions') or []) if s.get('kind')=='operator' and s.get('log')=='$MSG_LOG'), '')")"
        [ -n "$MSG_OUT" ] && break
        sleep 5
      done
    fi
    t "workspaces: ...the poll reports that session ended, ok" ok "${MSG_OUT:-not ended in 15m}"
    MSG_REPLY="$( [ -n "$MSG_LOG" ] && api GET "/f/default/api/logs?box=$MSG_BOX&file=$MSG_LOG" | bodyof)"
    t "workspaces: ...and its reply reads back from the floor" 1 "$(grep -ci 'pong' <<<"$MSG_REPLY" | awk '{print ($1>0)}')"
    [ "$MSG_OUT" = ok ] || printf '%s\n' "$MSG_REPLY" | tail -8 | sed 's/^/  reply: /'
  fi

  # --- Fleet World (#932) on real boxes ------------------------------------
  # The world over this host's two fleets: its pages and assets, the state the
  # page draws from (the round's real boxes, seated by the collector), the
  # layout's round trip and its door, the training queue and Needs you's reject
  # (their refusals: a real training mints a box, a real reject writes to
  # GitHub), and a demolish, for real, of the empty scratch fleet. The layout
  # is the scratch data dir's; nothing here touches a round box.
  echo "== workspaces — Fleet World (#932)"
  t "world: / is the world page, under its CSP" "200 1" \
    "$(hdr / | sed -n 's/^HTTP\/[0-9.]* \([0-9]*\).*/\1/p' | head -1) $(hdr / | grep -ci "^content-security-policy: default-src 'self'")"
  t "world: /phone/ is the phone app, under the same CSP" "200 1" \
    "$(hdr /phone/ | sed -n 's/^HTTP\/[0-9.]* \([0-9]*\).*/\1/p' | head -1) $(hdr /phone/ | grep -ci "^content-security-policy: default-src 'self'")"
  MAN="$(api GET /assets/manifest.json | bodyof)"
  n_assets="$(jf "len(d['assets'])" <<<"$MAN")"
  bad_assets=""
  for a in $(jf "' '.join(x['name'] for x in d['assets'])" <<<"$MAN"); do
    c="$(curl -s -o /dev/null -w '%{http_code}' -I -u "operator:$PASS_W" "http://127.0.0.1:$PORT/$a")"
    [ "$c" = 200 ] || bad_assets="$bad_assets $a=$c"
  done
  if [ "${n_assets:-0}" -gt 0 ] && [ -z "$bad_assets" ]; then
    ok "world: every asset the asset manifest lists is served ($n_assets)"
  else
    fail "world: every asset the asset manifest lists is served" "${n_assets:-no} listed;${bad_assets:- none missing}"
  fi
  t "world: the source tree is not served" 404 "$(api GET /server/floor.py | codeof)"
  WS="$(api GET '/api/world/state?fresh=1' | bodyof)"
  t "world: the state is live and holds both fleets" "True default second" \
    "$(jf "str(d['live']) + ' ' + ' '.join(sorted(f['id'] for f in d['fleets'] if not f['chair']))" <<<"$WS")"
  t "world: the round's fleet holds its boxes" "$(tr ' ' '\n' <<<"$BOXES" | sort | paste -sd' ' -)" \
    "$(jf "' '.join(sorted(u['box'] for f in d['fleets'] if f['id']=='default' for u in f['units']))" <<<"$WS")"
  t "world: each round box carries its roster line's role" "" \
    "$(jf "' '.join(u['box'] for f in d['fleets'] if f['id']=='default' for u in f['units'] if u.get('role') != u['box'].replace('crew-drill-',''))" <<<"$WS")"
  t "world: each hired round box has a behaviour and a plate the page can draw" "" \
    "$(jf "' '.join(u['box'] for f in d['fleets'] if f['id']=='default' for u in f['units'] if u.get('hired')=='yes' and (u.get('behaviour') not in ('working','idle','asleep','held','silent','training') or u.get('hp') is None))" <<<"$WS")"
  t "world: the collector seated every round box, no two on one seat" "$(wc -w <<<"$BOXES") $(wc -w <<<"$BOXES")" \
    "$(jf "(lambda s: str(len(s)) + ' ' + str(len(set(map(str, s)))))([u['seat'] for f in d['fleets'] if f['id']=='default' for u in f['units'] if u.get('seat') is not None])" <<<"$WS")"
  # The layout: placed the way the builder places it (the planner first, then
  # the sentinel and the mechanic, then the crews), read back, and its door.
  W0="$(api GET /api/world | bodyof)"
  etag0="$(jf "d['etag']" <<<"$W0")"
  LAYOUT="$(python3 -c "import json,sys;d=json.load(sys.stdin);B=[('planner','planner',0,32),('sentinel','sentinel',-33,32),('mechanic','mechanic',34,32),('crew','default',-26,-8),('crew','second',26,-8)];print(json.dumps(dict(d['world'],buildings=[{'type':t,'fleet':f,'x':x,'z':z,'rot':0} for t,f,x,z in B])))" <<<"$W0")"
  R="$(post PUT /api/world "{\"etag\":\"$etag0\",\"world\":$LAYOUT}")"
  t "world: a layout write without the floor's header is refused" 403 "$(codeof <<<"$R")"
  R="$(wpost PUT /api/world "{\"etag\":\"$etag0\",\"world\":$LAYOUT}")"
  t "world: the layout places the host's buildings and both fleets' (#932)" 200 "$(codeof <<<"$R")"
  t "world: ...and reads back in build order" "planner sentinel mechanic default second" \
    "$(api GET /api/world | bodyof | jf "' '.join(b['fleet'] for b in d['world']['buildings'])")"
  R="$(wpost PUT /api/world "{\"etag\":\"$etag0\",\"world\":$LAYOUT}")"
  t "world: a write over a stale etag is refused" 409 "$(codeof <<<"$R")"
  t "world: the state marks both fleets placed" "True True" \
    "$(api GET '/api/world/state?fresh=1' | bodyof | jf "' '.join(str(f['placed']) for f in sorted(d['fleets'], key=lambda f: f['id']) if f['id'] in ('default','second'))")"
  # Training and Needs you: read, and a refusal each.
  t "world: the training queue answers" "200 True" \
    "$(api GET /api/world/train | codeof) $(api GET /api/world/train | bodyof | jf "str(isinstance(d['queue'], list))")"
  t "world: a room refuses to train a chair's role" 400 \
    "$(wpost POST /api/world/train "{\"fleet\":\"default\",\"role\":\"planner\",\"agent\":\"$AGENT\"}" | codeof)"
  t "world: Needs you's reject refuses an unknown source" 400 \
    "$(wpost POST /api/queue/reject '{"source":"nope","ref":1}' | codeof)"
  # Demolish, for real, on the empty scratch fleet: a wrong name is refused,
  # the right one removes the fleet, its building and its definition.
  t "world: demolish refuses a confirmation that is not the fleet's name" 400 \
    "$(wpost POST /api/world/demolish '{"fleet":"second","confirm":"secnod"}' | codeof)"
  R="$(wpost POST /api/world/demolish '{"fleet":"second","confirm":"second"}')"
  t "world: demolish removes the empty scratch fleet (#932)" 200 "$(codeof <<<"$R")"
  t "world: ...it is gone from the floor, the layout and the disk" "default|default|absent" \
    "$(api GET /api/fleets | bodyof | jf "' '.join(f['id'] for f in d['fleets'] if not f.get('chair'))")|$(api GET /api/world | bodyof | jf "' '.join(b['fleet'] for b in d['world']['buildings'] if b['type']=='crew')")|$([ -e "$FLEETS/second" ] && echo present || echo absent)"
  t "world: ...and the round's boxes are untouched" "$(tr ' ' '\n' <<<"$BOXES" | sort | paste -sd' ' -)" \
    "$(api GET /f/default/api/fleet | bodyof | jf "' '.join(sorted(u['box'] for u in d['units']))")"
fi

if want floor-provision; then
  CUR=pv
  echo
  echo "== floor-provision — a fleet built from the floor (#815)"
  case "$(box list --json 2>/dev/null)" in *"\"$PROV_BOX\""*)
    fail "floor-provision: $PROV_BOX does not exist yet" "an earlier round left it; drill/teardown.sh --box $PROV_BOX --yes"
    exit 0 ;;
  esac
  R="$(post POST /api/fleets '{"id":"prov"}')"
  t "floor-provision: New fleet creates it" 200 "$(codeof <<<"$R")"
  t "floor-provision: ...empty" 0 "$(grep -cvE '^[[:space:]]*(#|$)' "$FLEETS/prov/fleet.roster" 2>/dev/null)"
  t "floor-provision: ...with no repository yet" "" "$(def_repo "$FLEETS/prov")"
  for _ in $(seq 1 60); do [ "$(api GET /f/prov/api/roster | codeof)" = 200 ] && break; sleep 0.5; done
  etag="$(api GET /f/prov/api/roster | bodyof | jf "d['etag']")"
  # The member's model, chosen from the floor (#915): the editor offers the
  # profile's models, an unknown one is refused, and the save carries the
  # drill's own (nothing, for a profile that offers no choice).
  PROV_MODEL="$(drill_model_of "$AGENT")"
  if [ -n "$PROV_MODEL" ]; then
    t "floor-provision: the editor offers $AGENT's models, $PROV_MODEL among them" 1 \
      "$(api GET /f/prov/api/roster | bodyof | jf "1 if '$PROV_MODEL' in d['models']['$AGENT']['models'] else 0")"
    R="$(post POST /f/prov/api/command "{\"action\":\"roster-set\",\"etag\":\"$etag\",\"members\":[{\"box\":\"$PROV_BOX\",\"agent\":\"$AGENT\",\"roles\":[\"triage\"],\"model\":\"no-such-model\"}]}")"
    t "floor-provision: a roster save naming a model the profile does not offer is refused" "400 1" \
      "$(codeof <<<"$R") $(bodyof <<<"$R" | jf "d['error']" | grep -c "unknown model 'no-such-model'")"
  fi
  R="$(post POST /f/prov/api/command "{\"action\":\"roster-set\",\"etag\":\"$etag\",\"members\":[{\"box\":\"$PROV_BOX\",\"agent\":\"$AGENT\",\"roles\":[\"triage\"],\"model\":\"$PROV_MODEL\"}]}")"
  t "floor-provision: a roster save adds the triage member" 200 "$(codeof <<<"$R")"
  waitjob() {  # waitjob ID [SECONDS]
    local end=$((SECONDS + ${2:-60})) st
    while :; do
      st="$(api GET "/f/prov/api/jobs?id=$1" | bodyof | jf "d['state']")"
      [ "$st" != running ] && { echo "$st"; return 0; }
      [ "$SECONDS" -lt "$end" ] || { echo timeout; return 1; }
      sleep 2
    done
  }
  R="$(post POST /f/prov/api/jobs "{\"verb\":\"up\",\"plan\":true}")"
  plan="$(bodyof <<<"$R" | jf "d['job']['id']")"
  waitjob "$plan" 120 >/dev/null
  PLAN_OUT="$(api GET "/f/prov/api/jobs?id=$plan" | bodyof | jf "'\n'.join(d['output'])")"
  t "floor-provision: Up's plan names that box" "1 1" "$(grep -c "^$PROV_BOX: WOULD create" <<<"$PLAN_OUT") $(grep -c "^$PROV_BOX: WOULD hire" <<<"$PLAN_OUT")"
  t "floor-provision: ...and no box of the round's fleet" 0 "$(grep -c '^crew-drill-\(triage\|builder\|reviewer\):' <<<"$PLAN_OUT")"
  t "floor-provision: Create without its own plan is refused" 409 "$(post POST /f/prov/api/jobs "{\"verb\":\"create\",\"box\":\"$PROV_BOX\"}" | codeof)"
  R="$(post POST /f/prov/api/jobs "{\"verb\":\"create\",\"box\":\"$PROV_BOX\",\"plan\":true}")"
  cplan="$(bodyof <<<"$R" | jf "d['job']['id']")"
  waitjob "$cplan" 120 >/dev/null
  R="$(post POST /f/prov/api/jobs "{\"verb\":\"create\",\"box\":\"$PROV_BOX\",\"confirm\":\"$cplan\"}")"
  t "floor-provision: the confirmed Create starts" 202 "$(codeof <<<"$R")"
  run="$(bodyof <<<"$R" | jf "d['job']['id']")"
  MINTED=1
  sleep 3
  R="$(post POST /f/prov/api/jobs "{\"verb\":\"hire\",\"box\":\"$PROV_BOX\"}")"
  t "floor-provision: a second job is refused while Create runs" 409 "$(codeof <<<"$R")"
  t "floor-provision: ...naming the running job" 1 "$(bodyof <<<"$R" | jf "d['error']" | grep -c "crew up $PROV_BOX on fleet prov")"
  t "floor-provision: the running job reports a step" 1 "$(api GET "/f/prov/api/jobs?id=$run" | bodyof | jf "1 if d['step'] else 0")"
  st="$(waitjob "$run" 1800)"
  RUN_OUT="$(api GET "/f/prov/api/jobs?id=$run" | bodyof | jf "'\n'.join(d['output'])")"
  t "floor-provision: Create finished" "done 0" "$st $(api GET "/f/prov/api/jobs?id=$run" | bodyof | jf "d['rc']")"
  [ "$st" = "done" ] || printf '%s\n' "$RUN_OUT" | tail -20 | sed 's/^/  create: /'
  t "floor-provision: ...streaming its output" 1 "$([ "$(wc -l <<<"$RUN_OUT")" -ge 3 ] && echo 1 || echo 0)"
  if [ -n "$PROV_MODEL" ]; then
    t "floor-provision: ...its hire names the model chosen on the floor" 1 \
      "$(grep -c "model: $PROV_MODEL (named for this member)" <<<"$RUN_OUT")"
  fi
  want_ver="$("$CREW" --version 2>/dev/null | awk '{print $2}' | head -1)"
  hired=""
  for _ in $(seq 1 30); do
    hired="$(api GET /f/prov/api/fleet | bodyof | jf "[(u.get('hired'),u.get('engine','')) for u in d['units'] if u['box']=='$PROV_BOX'][0]")"
    case "$hired" in *"'yes'"*) break ;; esac
    sleep 5
  done
  t "floor-provision: the member reads hired on the next poll" 1 "$(grep -c "'yes'" <<<"$hired")"
  t "floor-provision: ...on the round's engine" 1 "$(grep -cF "$want_ver" <<<"$hired")"
  R="$(post POST /f/prov/api/jobs "{\"verb\":\"hire\",\"box\":\"$PROV_BOX\"}")"
  hire="$(bodyof <<<"$R" | jf "d['job']['id']")"
  st="$(waitjob "$hire" 600)"
  HIRE_OUT="$(api GET "/f/prov/api/jobs?id=$hire" | bodyof | jf "'\n'.join(d['output'])")"
  t "floor-provision: Hire again finishes" "done" "$st"
  t "floor-provision: ...as a no-op at the same version" 1 "$(grep -c "^$PROV_BOX: already hired at .* matches, skipping" <<<"$HIRE_OUT")"
  # A hired member whose crontab lost its tick line (#912). That is how
  # dev-server-1's triage was found after the rc26 upgrade, and neither console
  # could put it back on duty: hire skipped a box at its version, and the row
  # offered Upgrade alone. The state is made by hand on this leg's own member,
  # with rehearsal_disarm_cron's filter, and put back from the floor.
  # shellcheck disable=SC2016  # expanded by the box's shell
  box_in "$PROV_BOX" -- bash -lc 'tmp=$(mktemp); crontab -l 2>/dev/null | grep -vF ~/duty/bin/tick.sh >"$tmp" || true; crontab "$tmp"; rc=$?; rm -f "$tmp"; exit "$rc"' </dev/null >/dev/null 2>&1
  t "floor-provision: the member's tick line is removed by hand" 0 "$?"
  arm=""
  for _ in $(seq 1 30); do
    arm="$(api GET /f/prov/api/fleet | bodyof | jf "[(u.get('hired'),u.get('disarmed'),u.get('paused')) for u in d['units'] if u['box']=='$PROV_BOX'][0]")"
    [ "$arm" = "('yes', True, False)" ] && break
    sleep 5
  done
  t "floor-provision: ...and the next poll reads it hired, disarmed, not paused" "('yes', True, False)" "$arm"
  t "floor-provision: ...the reading the served page's row offers Hire beside Upgrade on" 1 \
    "$(api GET /f/prov/ | bodyof | grep -c 'if(st==="hired"&&u&&u.disarmed&&!u.paused)return .*data-job="hire".*+upg;')"
  R="$(post POST /f/prov/api/jobs "{\"verb\":\"hire\",\"box\":\"$PROV_BOX\"}")"
  hire="$(bodyof <<<"$R" | jf "d['job']['id']")"
  st="$(waitjob "$hire" 600)"
  HIRE_OUT="$(api GET "/f/prov/api/jobs?id=$hire" | bodyof | jf "'\n'.join(d['output'])")"
  t "floor-provision: Hire from the floor on the disarmed member finishes" "done 0" "$st $(api GET "/f/prov/api/jobs?id=$hire" | bodyof | jf "d['rc']")"
  t "floor-provision: ...re-installing to arm it, not skipping" 1 "$(grep -c "^$PROV_BOX: already hired at .*, but its cron is NOT armed — re-installing crew@.* to arm it" <<<"$HIRE_OUT")"
  t "floor-provision: ...and the member's crontab holds the tick line again" 1 \
    "$(box_in "$PROV_BOX" -- bash -lc 'crontab -l 2>/dev/null | grep -cE "^[^#].*tick\.sh" || true' </dev/null 2>/dev/null | tr -d '\r' | tail -1 | awk '{print ($1 > 0) ? 1 : 0}')"
  arm=""
  for _ in $(seq 1 30); do
    arm="$(api GET /f/prov/api/fleet | bodyof | jf "[u.get('disarmed') for u in d['units'] if u['box']=='$PROV_BOX'][0]")"
    [ "$arm" = "False" ] && break
    sleep 5
  done
  t "floor-provision: ...and the next poll no longer reads it disarmed" "False" "$arm"
  # Credentials, from the round's own pool entry: the secret goes from the
  # pool file into a 0600 request body, never into an argv.
  gh_entry="$(sed -n 's/.*\bgh:\([A-Za-z0-9._-]*\).*/\1/p' <<<"${REHEARSAL_CREDS:-}")"
  if [ -n "$gh_entry" ] && [ -r "${CREW_CREDENTIALS_DIR:-}/entries/gh--$gh_entry/secret" ]; then
    ( umask 077; python3 - "$CREW_CREDENTIALS_DIR/entries/gh--$gh_entry/secret" "$PROV_BOX" >"$TMP/cred.json" <<'PY'
import json, sys
print(json.dumps({"action": "credentials-set", "box": sys.argv[2], "service": "gh", "kind": "token",
                  "secret": open(sys.argv[1]).read().strip()}))
PY
    )
    R="$(api POST /f/prov/api/command "$TMP/cred.json")"; rm -f "$TMP/cred.json"
    t "floor-provision: Credentials sets the gh token from the floor" 200 "$(codeof <<<"$R")"
    t "floor-provision: ...and the box says it is logged in" 1 "$(bodyof <<<"$R" | jf "d.get('verdict','')" | grep -c '^gh: set — logged in as ')"
  else
    skip "floor-provision: Credentials sets the gh token from the floor" "no --creds gh:<name> pool entry handed to this round"
  fi
  OUT="$("$CREW" --fleet prov tick 2>&1)"
  t "floor-provision: one host tick on the empty registry starts nothing" 1 "$(grep -c '^tick: started 0, woke 0,' <<<"$OUT")"
  JOURNAL="$FLEETS/prov/.jobs-journal.log"
  t "floor-provision: the journal holds one line per job (two plans, Create, two Hires)" 5 "$(grep -c ' fleet=prov verb=' "$JOURNAL" 2>/dev/null)"
  # A member's size from the floor (#922), on a real box: the floor reads it,
  # a cpu and disk resize on the running member applies through the graceful
  # restart, a memory resize on the stopped member applies at once, and a
  # smaller disk is refused in its plan. After the journal row, which counts
  # the jobs above it.
  prov_limits() {  # → "cpu memory disk" the instance carries
    box info "$PROV_BOX" --json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin); d = d[0] if isinstance(d, list) else d
c = d.get("expanded_config") or d.get("config") or {}
r = (d.get("expanded_devices") or d.get("devices") or {}).get("root") or {}
print(c.get("limits.cpu", "?"), c.get("limits.memory", "?"), r.get("size", "?"))' 2>/dev/null
  }
  prov_state() { box info "$PROV_BOX" --json 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);d=d[0] if isinstance(d,list) else d;print(str(d.get("status") or "").lower())' 2>/dev/null; }
  RESIZE_OUT_FILE="$TMP/resize.out"; : >"$RESIZE_OUT_FILE"
  resize_job() {  # resize_job JSON-ARGS → "<state> <rc>", the run's output in $RESIZE_OUT_FILE
    # (it runs inside $(...), so a variable it set would never reach the caller)
    local plan run
    plan="$(post POST /f/prov/api/jobs "{\"verb\":\"resize\",\"box\":\"$PROV_BOX\",$1,\"plan\":true}" | bodyof | jf "d['job']['id']")"
    [ -n "$plan" ] || { printf '%s\n' "the plan did not start" >"$RESIZE_OUT_FILE"; echo "none -"; return; }
    waitjob "$plan" 120 >/dev/null
    RESIZE_PLAN_OUT="$(api GET "/f/prov/api/jobs?id=$plan" | bodyof | jf "'\n'.join(d['output'])")"
    if [ "$(api GET "/f/prov/api/jobs?id=$plan" | bodyof | jf "d['rc']")" != 0 ]; then
      printf '%s\n' "$RESIZE_PLAN_OUT" >"$RESIZE_OUT_FILE"; echo "plan-failed $(api GET "/f/prov/api/jobs?id=$plan" | bodyof | jf "d['rc']")"; return
    fi
    run="$(post POST /f/prov/api/jobs "{\"verb\":\"resize\",\"box\":\"$PROV_BOX\",$1,\"confirm\":\"$plan\"}" | bodyof | jf "d['job']['id']")"
    [ -n "$run" ] || { printf '%s\n' "the confirmation did not start" >"$RESIZE_OUT_FILE"; echo "none -"; return; }
    local st; st="$(waitjob "$run" 900)"
    printf '%s\n' "$(api GET "/f/prov/api/jobs?id=$run" | bodyof | jf "'\n'.join(d['output'])")" >"$RESIZE_OUT_FILE"
    echo "$st $(api GET "/f/prov/api/jobs?id=$run" | bodyof | jf "d['rc']")"
  }
  read -r pc pm pd <<<"$(prov_limits)"
  t "floor-provision: the floor reads the member's size, and nothing pending" "True False" \
    "$(api GET '/f/prov/api/host?fresh=1' | bodyof | jf "str(any(b['box']=='$PROV_BOX' and b['member'] for b in d['boxes']))+' '+str([b['pending'] for b in d['boxes'] if b['box']=='$PROV_BOX'][0])")"
  echo "  floor-provision: $PROV_BOX carries $pc cpu / $pm / $pd"
  # Running, with the graceful restart: one more cpu, 4GiB more disk, the same memory.
  RCPU=$((pc + 1)); RDISK="$(( ${pd%GiB} + 4 ))GiB"
  st="$(resize_job "\"cpu\":\"$RCPU\",\"disk\":\"$RDISK\",\"memory\":\"$pm\",\"restart\":true")"
  RESIZE_OUT="$(cat "$RESIZE_OUT_FILE")"
  t "floor-provision: Resize on the running member, with the graceful restart, finishes" "done 0" "$st"
  [ "$st" = "done 0" ] || printf '%s\n' "$RESIZE_OUT" | tail -12 | sed 's/^/  resize: /'
  t "floor-provision: ...restarting it to apply" 1 "$(grep -c '^restart: 1 restarted' <<<"$RESIZE_OUT")"
  t "floor-provision: ...and the box carries the new size" "$RCPU $pm $RDISK" "$(prov_limits)"
  t "floor-provision: ...its line says so" 1 "$(grep -cE "^$PROV_BOX .* size=$RCPU/$pm/$RDISK\$" "$FLEETS/prov/fleet.roster")"
  t "floor-provision: ...and it is running again" running "$(prov_state)"
  # Not asserted: whether a VM's root filesystem grows into a larger disk on
  # its own is what this reading is here to show.
  echo "  floor-provision: the guest's root filesystem after the resize: $(box_in "$PROV_BOX" -- df -h / 2>/dev/null </dev/null | tail -1 | tr -s ' ')"
  # Stopped: a memory change applies at once, and the box stays stopped.
  post POST /f/prov/api/command "{\"action\":\"power-off\",\"box\":\"$PROV_BOX\",\"force\":true}" >/dev/null
  for _ in $(seq 1 60); do [ "$(prov_state)" = stopped ] && break; sleep 2; done
  RMEM="$(( ${pm%GiB} + 1 ))GiB"
  st="$(resize_job "\"memory\":\"$RMEM\"")"
  RESIZE_OUT="$(cat "$RESIZE_OUT_FILE")"
  t "floor-provision: Resize on the stopped member finishes" "done 0" "$st"
  [ "$st" = "done 0" ] || printf '%s\n' "$RESIZE_OUT" | tail -12 | sed 's/^/  resize: /'
  t "floor-provision: ...applied at once, with no restart" "1 0" \
    "$(grep -c '^  applied; it takes effect when the box next starts$' <<<"$RESIZE_OUT") $(grep -c '^restart:' <<<"$RESIZE_OUT")"
  t "floor-provision: ...the box carries it and is still stopped" "$RCPU $RMEM $RDISK stopped" "$(prov_limits) $(prov_state)"
  post POST /f/prov/api/command "{\"action\":\"power-on\",\"box\":\"$PROV_BOX\"}" >/dev/null
  for _ in $(seq 1 60); do [ "$(prov_state)" = running ] && break; sleep 2; done
  t "floor-provision: ...and Start brings it up at that size" "running" "$(prov_state)"
  # Refused in the plan: a disk smaller than the box carries.
  st="$(resize_job "\"disk\":\"20GiB\"")"
  RESIZE_OUT="$(cat "$RESIZE_OUT_FILE")"
  t "floor-provision: a smaller disk is refused in its plan, nothing written" "plan-failed 1 1 1" \
    "$st $(grep -c 'no local storage driver shrinks a root disk' <<<"$RESIZE_OUT") $(grep -cE "^$PROV_BOX .* size=$RCPU/$RMEM/$RDISK\$" "$FLEETS/prov/fleet.roster")"
  # A hired member on duty is not removed from the roster (#898): it is
  # unhired first, from the floor, which hands its claims back and stops its
  # box. Then its row goes, and the box is left standing (stopped).
  R="$(post POST /f/prov/api/command "{\"action\":\"unhire\",\"box\":\"$PROV_BOX\"}")"
  t "floor-provision: Unhire from the floor answers" 200 "$(codeof <<<"$R")"
  t "floor-provision: ...and the member is off duty" 1 "$(bodyof <<<"$R" | jf "d['results'][0]['out']" | grep -c '^off duty — disarmed and stopped')"
  etag="$(api GET /f/prov/api/roster | bodyof | jf "d['etag']")"
  R="$(post POST /f/prov/api/command "{\"action\":\"roster-set\",\"etag\":\"$etag\",\"members\":[{\"box\":\"crew-drill-ghost\",\"agent\":\"$AGENT\",\"roles\":[\"triage\"]}]}")"
  t "floor-provision: the member's row is removed" 200 "$(codeof <<<"$R")"
  t "floor-provision: ...and its box is left standing" 1 "$(box list --json 2>/dev/null | grep -c "\"$PROV_BOX\"")"
fi
exit 0
