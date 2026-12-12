#!/usr/bin/env bash
# drill/rehearsal-chairs.sh — the sentinel and the mechanic on real boxes (#941, #942).
#
# A leg that stands on its own, like `planner`: it makes what it reads and acts
# on no role's box. One sandbox on the round's GitHub account (the chairs'
# home, crew-drill-chairs), a project fleet in a scratch index whose one member
# is a real box (the TARGET, minted and hired, never logged in), and the two
# chairs made by `crew sentinel init` and `crew mechanic init`, minted, hired
# and logged in from the round's pool, on the round's model. Then the whole
# loop, with real sessions and the host's own executor:
#
#   1. the target is awake but its store's last tick is 25 minutes old: the
#      host's instruments open `silent:<target>` (no session — code);
#   2. the finding wakes the SENTINEL, staged with the evidence; its session
#      writes one diagnosis in the home, labelled `diagnosis` and
#      `needs-action`, recommending a remedy — and runs nothing;
#   3. the diagnosis wakes the MECHANIC, which reads that issue alone and
#      answers with one `crew-action:` line on the target, labelled
#      `remedied`; under MECHANIC_AUTONOMY=propose the host waits;
#   4. the round labels it `approved`; the next host tick RUNS the action on
#      the target, comments what happened, labels it `done` and closes it.
#
# Every reading is the chairs' own output on GitHub and the host's tick, not
# the engine's log. Usage: drill/rehearsal-chairs.sh <agent>. Needs --creds
# (a gh entry for the boxes and an agent login) and the round's gh login (the
# sandbox's owner), on a different GitHub account (#835).
# shellcheck disable=SC2317  # cleanup and the until_true predicates are called by name (the EXIT trap, until_true)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT="${1:-claude}"
SENTINEL_BOX=crew-drill-sentinel
MECHANIC_BOX=crew-drill-mechanic
TARGET_BOX=crew-drill-chairs-target
CREW="$ROOT/cli/crew"
SESSION_WAIT_S="${REHEARSAL_CHAIRS_WAIT_S:-2400}"
if [ -r "$ROOT/drill/model.sh" ]; then . "$ROOT/drill/model.sh"; else drill_model_token() { :; }; fi
if [ -r "$ROOT/shared/lib/box-entry.sh" ]; then
  # shellcheck disable=SC1091
  . "$ROOT/shared/lib/box-entry.sh"
else
  # shellcheck disable=SC2317  # reached only without shared/lib
  box_in() { local b="$1"; shift; box exec "$b" "$@"; }
fi

VERDICTS=""
ok()   { echo "ok   $1"; VERDICTS="$VERDICTS"$'\n'"ok $1"; }
fail() { echo "FAIL $1${2:+  — $2}"; VERDICTS="$VERDICTS"$'\n'"FAIL $1${2:+ — $2}"; }
skip() { echo "skip $1${2:+  — $2}"; VERDICTS="$VERDICTS"$'\n'"skip $1${2:+ — $2}"; }
t() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "expected [$2] got [$3]"; fi; }
# until_true SECONDS CMD… — poll every 20 s until CMD succeeds; 1 on timeout.
until_true() { local end=$((SECONDS + $1)); shift; while [ "$SECONDS" -lt "$end" ]; do "$@" && return 0; sleep 20; done; return 1; }

TMP="$(mktemp -d)"
export XDG_CONFIG_HOME="$TMP/xdg" CREW_HOST_STATE_DIR="$TMP/hoststate" CREW_FLEETS_DIR="$TMP/fleets"
export CREW_HOST_CONF="$TMP/hoststate/host.conf"
unset CREW_CONFIG_DIR CREW_FLEET CREW_ROSTER CREW_FLOOR_ROSTER CREW_FLEET_WALK CREW_SCHED_RUN CREW_SCHED_INTERNAL
mkdir -p "$XDG_CONFIG_HOME" "$CREW_HOST_STATE_DIR"
MINTED=""; REPOS_MADE=""
cleanup() {
  local rc=$? b r
  if [ "${REHEARSAL_KEEP:-0}" = 1 ]; then
    for b in $MINTED; do echo "teardown: $b KEPT (--keep) — remove it with: drill/teardown.sh --box $b --yes"; done
    [ -z "$REPOS_MADE" ] || echo "teardown: sandboxes KEPT (--keep):$REPOS_MADE — gh repo delete each when done"
  else
    for b in $MINTED; do
      if box rm --force "$b" >/dev/null 2>&1; then echo "teardown: removed $b"
      else echo "teardown: WARNING — could not remove $b; remove it with: drill/teardown.sh --box $b --yes" >&2; fi
    done
    for r in $REPOS_MADE; do
      if gh repo delete "$r" --yes >/dev/null 2>&1; then echo "teardown: deleted $r"
      else echo "teardown: WARNING — could not delete $r (the round's gh needs delete_repo)" >&2; fi
    done
  fi
  rm -rf -- "$TMP"
  [ -z "${REHEARSAL_CHAIRS_STATUS:-}" ] || printf '%s\n' "$VERDICTS" >>"$REHEARSAL_CHAIRS_STATUS"
  trap - EXIT
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "== chairs — the sentinel diagnoses, the mechanic proposes, the host acts (#941, #942)"
command -v box >/dev/null || { skip "chairs: the leg ran" "no 'box' on PATH: a box host"; exit 0; }
[ -n "${REHEARSAL_CREDS:-}" ] || { skip "chairs: the leg ran" "needs --creds: the chairs' boxes log in from the round's pool"; exit 0; }
gh_entry="$(tr ',' '\n' <<<"$REHEARSAL_CREDS" | sed -n 's/^gh://p' | head -1)"
BOT="$(sed -n 's/^login=//p' "${CREW_CREDENTIALS_DIR:-}/entries/gh--$gh_entry/meta" 2>/dev/null | head -1)"
OWNER="$(gh api user --jq .login 2>/dev/null | tr -d '\r')"
if [ -z "$BOT" ] || [ -z "$OWNER" ]; then skip "chairs: the leg ran" "the boxes' login (gh:$gh_entry) or the round's own gh login is unreadable"; exit 0; fi
[ "$BOT" != "$OWNER" ] || { skip "chairs: the leg ran" "the boxes and the round are one GitHub account (#835): two gh entries in --creds"; exit 0; }
HOME_R="$OWNER/crew-drill-chairs"; PROJ_R="$OWNER/crew-drill-chairs-proj"
for b in "$SENTINEL_BOX" "$MECHANIC_BOX" "$TARGET_BOX"; do
  if box info "$b" >/dev/null 2>&1; then fail "chairs: no $b before the leg" "it exists — drill/teardown.sh --box $b --yes"; exit 0; fi
done

# --- the sandboxes and the labels the chairs and the host speak ---
for r in "$HOME_R" "$PROJ_R"; do
  if gh repo view "$r" >/dev/null 2>&1; then
    fail "chairs: a clean sandbox $r" "it exists before the leg (a kept round?) — delete it first"; exit 0
  fi
  gh repo create "$r" --public --add-readme >/dev/null 2>&1 || { fail "chairs: sandbox $r created"; exit 0; }
  REPOS_MADE="$REPOS_MADE $r"
done
for l in diagnosis:bfd4f2 needs-action:d93f0b needs-human:e99695 no-action:c2e0c6 remedied:5319e7 proposal:c5def5 approved:0e8a16 done:ededed; do
  gh api "repos/$HOME_R/labels" -f name="${l%%:*}" -f color="${l#*:}" >/dev/null 2>&1 || true
done
ok "chairs: two sandboxes, the chairs' home and the project fleet's repository"

# --- the project fleet and its one member, the target: a real box ---
"$CREW" init --fleet proj >/dev/null 2>&1 || { fail "chairs: the project fleet made by crew init"; exit 0; }
echo "FLEET_REPO=$PROJ_R" >>"$CREW_FLEETS_DIR/proj/fleet.conf"
printf '%s %s builder size=s\n' "$TARGET_BOX" "$AGENT" >>"$CREW_FLEETS_DIR/proj/fleet.roster"
MINTED="$MINTED $TARGET_BOX"
"$CREW" --fleet proj up "$TARGET_BOX" >"$TMP/up-target.out" 2>&1
t "chairs: the target minted, started and hired (no login: it never works)" 0 "$?"
[ "$(box info "$TARGET_BOX" --json 2>/dev/null | grep -c '"[Rr]unning"')" -ge 1 ] || { fail "chairs: the target runs" "$(tail -3 "$TMP/up-target.out")"; exit 0; }

# --- the two chairs ---
"$CREW" sentinel init --repo "$HOME_R" --name "$SENTINEL_BOX" --agent "$AGENT" >"$TMP/init-s.out" 2>&1
t "chairs: crew sentinel init makes the sentinel" 0 "$?"
"$CREW" mechanic init --repo "$HOME_R" --name "$MECHANIC_BOX" --agent "$AGENT" >"$TMP/init-m.out" 2>&1
t "chairs: crew mechanic init makes the mechanic" 0 "$?"
sed -i "s|^$SENTINEL_BOX $AGENT sentinel size=s\$|$SENTINEL_BOX $AGENT sentinel size=s$(drill_model_token "$AGENT")|" "$CREW_FLEETS_DIR/sentinel/fleet.roster"
sed -i "s|^$MECHANIC_BOX $AGENT mechanic size=s\$|$MECHANIC_BOX $AGENT mechanic size=s$(drill_model_token "$AGENT")|" "$CREW_FLEETS_DIR/mechanic/fleet.roster"
"$CREW" policy set MECHANIC_AUTONOMY=propose >/dev/null
for chair in sentinel mechanic; do
  b="$SENTINEL_BOX"; [ "$chair" = mechanic ] && b="$MECHANIC_BOX"
  MINTED="$MINTED $b"
  # rc32's sentinel `up` read red and cleanup deleted its output unread
  # (#964): a red step prints its tail, and the leg stops there, since every
  # later row reads a chair that never came up.
  "$CREW" --fleet "$chair" up "$b" >"$TMP/up-$chair.out" 2>&1; step_rc=$?
  t "chairs: the $chair's box minted, started and hired on this tree" 0 "$step_rc"
  if [ "$step_rc" -ne 0 ]; then
    echo "  read: crew --fleet $chair up $b, last lines:"; tail -n 20 "$TMP/up-$chair.out" | sed 's/^/    /'; exit 0
  fi
  "$CREW" --fleet "$chair" creds push "$b" --entries "$REHEARSAL_CREDS" >"$TMP/creds-$chair.out" 2>&1; step_rc=$?
  t "chairs: the pool logs the $chair in ($REHEARSAL_CREDS)" 0 "$step_rc"
  if [ "$step_rc" -ne 0 ]; then
    echo "  read: crew --fleet $chair creds push $b, last lines:"; tail -n 20 "$TMP/creds-$chair.out" | sed 's/^/    /'; exit 0
  fi
done
gh api -X PUT "repos/$HOME_R/collaborators/$BOT" -f permission=push >/dev/null 2>&1 || true
box_in "$SENTINEL_BOX" -- bash -lc "gh api /user/repository_invitations --jq '.[] | select(.repository.owner.login == \"$OWNER\") | .id' \
  | while read -r i; do gh api -X PATCH /user/repository_invitations/\$i >/dev/null; done" </dev/null >/dev/null 2>&1
collab() { gh api "repos/$HOME_R/collaborators/$BOT" >/dev/null 2>&1; }
until_true 120 collab; t "chairs: their login may write issues in the home" 0 "$?"

# --- 1. the finding: the target awake, its last tick 25 minutes old: it ticked
# every five minutes, then a run started and never ended (planted below) ---
STORE="$CREW_FLEETS_DIR/proj/store/fleet.sqlite"
CREW_CONFIG_DIR="$CREW_FLEETS_DIR/proj" python3 "$ROOT/fleet-floor/server/floor/store.py" init >/dev/null 2>&1 || true
python3 - "$STORE" "$TARGET_BOX" <<'PY'
import sqlite3, sys, datetime
# rc31's round: one planted tick and nothing else read to the sentinel as a box
# it could not explain (needs-human). A silent box's real shape: ticks every
# five minutes, clean, then a run that started and never ended, 25 minutes ago:
# a wedged tick, which a restart clears.
c = sqlite3.connect(sys.argv[1])
now = datetime.datetime.now(datetime.timezone.utc)
iso = lambda m: (now - datetime.timedelta(minutes=m)).strftime("%Y-%m-%dT%H:%M:%SZ")
n = (c.execute("SELECT max(n) FROM duty_log WHERE box=?", (sys.argv[2],)).fetchone()[0] or 0)
for m in (55, 50, 45, 40, 35, 30):
    for ev in ("start", "idle: no work on the board", "end"):
        line = "%s duty run %s" % (iso(m), ev) if ev != "idle: no work on the board" else "%s %s" % (iso(m), ev)
        n += 1
        c.execute("INSERT OR IGNORE INTO duty_log(box, ts, line, n) VALUES(?,?,?,?)", (sys.argv[2], iso(m), line, n))
    c.execute("INSERT OR IGNORE INTO ticks(box, ts, event, line) VALUES(?,?,?,?)",
              (sys.argv[2], iso(m), "end", "%s duty run end" % iso(m)))
n += 1
c.execute("INSERT OR IGNORE INTO duty_log(box, ts, line, n) VALUES(?,?,?,?)",
          (sys.argv[2], iso(25), "%s duty run start" % iso(25), n))
c.commit()
PY
OUT="$("$CREW" --fleet sentinel tick 2>&1)"
t "chairs: the instruments open silent:$TARGET_BOX — code, no session" 1 "$(grep -c "sentinel: OPENED critical silent:$TARGET_BOX" <<<"$OUT")"
t "chairs: crew sentinel lists it" 1 "$("$CREW" sentinel --json 2>/dev/null | jq "[.[] | select(.id == \"silent:$TARGET_BOX\")] | length" 2>/dev/null)"

# --- 2. the finding wakes the sentinel, which diagnoses and runs nothing ---
OUT="$("$CREW" --fleet sentinel tick 2>&1)"
t "chairs: the next tick wakes the sentinel for the finding" 1 "$(grep -c "^  $SENTINEL_BOX: .*why=.*finding#silent:$TARGET_BOX" <<<"$OUT")"
diagnosed() { [ "$(gh issue list -R "$HOME_R" --label diagnosis --state open --json number --jq 'length' 2>/dev/null)" -ge 1 ]; }
until_true "$SESSION_WAIT_S" diagnosed; t "chairs: the sentinel writes a diagnosis in the home, labelled diagnosis" 0 "$?"
DIAG="$(gh issue list -R "$HOME_R" --label diagnosis --state open --json number --jq '.[0].number' 2>/dev/null)"
[ -n "$DIAG" ] || exit 0
verdict() { gh issue view "$DIAG" -R "$HOME_R" --json labels --jq '[.labels[].name | select(. == "needs-action" or . == "needs-human" or . == "no-action")] | join(",")' 2>/dev/null; }
labelled() { [ -n "$(verdict)" ]; }
until_true 300 labelled || true
t "chairs: ...its verdict is needs-action (a box awake that stopped ticking: restart or re-stage)" needs-action "$(verdict)"
if [ "$(verdict)" != needs-action ]; then
  # rc31's round read needs-human and nothing else: the diagnosis's own words,
  # before teardown deletes the home.
  echo "  read: diagnosis #$DIAG in $HOME_R, its last lines:"
  gh issue view "$DIAG" -R "$HOME_R" --json body --jq '.body' 2>/dev/null | awk 'NF' | tail -n 15 | sed 's/^/    /'
fi
t "chairs: ...titled for its finding" 1 "$(gh issue view "$DIAG" -R "$HOME_R" --json title --jq '.title' 2>/dev/null | grep -c "silent:$TARGET_BOX")"
t "chairs: ...and the sentinel ran nothing on the target (no remedy yet)" 0 "$(gh issue list -R "$HOME_R" --label remedied --state all --json number --jq 'length' 2>/dev/null)"
[ "$(verdict)" = needs-action ] || exit 0

# --- 3. the diagnosis wakes the mechanic, which proposes one named action ---
idle_box() { box_in "$1" -- bash -lc 'flock -n ~/duty/.duty.lock true' </dev/null >/dev/null 2>&1; }
until_true 600 idle_box "$SENTINEL_BOX" || true
OUT="$("$CREW" --fleet mechanic tick 2>&1)"
t "chairs: the tick wakes the mechanic for the diagnosis" 1 "$(grep -c "^  $MECHANIC_BOX: .*why=.*remedy#$HOME_R#$DIAG" <<<"$OUT")"
remedied() { [ "$(gh issue view "$DIAG" -R "$HOME_R" --json labels --jq '[.labels[].name] | index("remedied") != null' 2>/dev/null)" = true ]; }
until_true "$SESSION_WAIT_S" remedied; t "chairs: the mechanic answers it and labels it remedied" 0 "$?"
ACTION="$(gh api "repos/$HOME_R/issues/$DIAG/comments" --jq '.[].body' 2>/dev/null | grep -E '^crew-action: ' | tail -1)"
t "chairs: ...with one crew-action line the host runs, on the target" 1 \
  "$(grep -cE "^crew-action: (restart|restage|drain) $TARGET_BOX\$|^crew-action: hold $TARGET_BOX [a-z-]+ until " <<<"$ACTION")"
t "chairs: ...proposed, under MECHANIC_AUTONOMY=propose" 1 "$(gh issue view "$DIAG" -R "$HOME_R" --json labels --jq '[.labels[].name] | index("proposal") != null' 2>/dev/null | grep -c true)"
OUT="$("$CREW" --fleet mechanic tick 2>&1)"
t "chairs: the host waits for approval before it runs anything" 1 "$(grep -c "mechanic: #$DIAG waits for approval" <<<"$OUT")"
[ -n "$ACTION" ] || exit 0

# --- 4. approved: the host runs it, says what happened, and closes it ---
gh issue edit "$DIAG" -R "$HOME_R" --add-label approved >/dev/null 2>&1
t "chairs: the round approves the remedy on #$DIAG" 1 "$(gh issue view "$DIAG" -R "$HOME_R" --json labels --jq '[.labels[].name] | index("approved") != null' 2>/dev/null | grep -c true)"
until_true 600 idle_box "$MECHANIC_BOX" || true
OUT="$("$CREW" --fleet mechanic tick 2>&1)"
act="$(awk '{print $2}' <<<"$ACTION")"
t "chairs: the next tick runs '$act $TARGET_BOX' — ok" 1 "$(grep -c "mechanic: ran '$act $TARGET_BOX' for #$DIAG — ok" <<<"$OUT")"
t "chairs: ...comments what it ran on the diagnosis" 1 \
  "$(gh api "repos/$HOME_R/issues/$DIAG/comments" --jq '[.[].body | select(startswith("The host ran"))] | length' 2>/dev/null)"
t "chairs: ...labels it done and closes it" "CLOSED true" \
  "$(gh issue view "$DIAG" -R "$HOME_R" --json state,labels --jq '"\(.state) \([.labels[].name] | index("done") != null)"' 2>/dev/null)"
if [ "$act" = hold ]; then
  lane="$(awk '{print $4}' <<<"$ACTION")"
  t "chairs: ...the hold is on the target's own box" 1 "$(box_in "$TARGET_BOX" -- bash -lc "grep -c host-hold ~/duty/.session-terminal.$lane" </dev/null 2>/dev/null | tr -d '\r')"
fi
OUT="$("$CREW" --fleet mechanic tick 2>&1)"
t "chairs: a remedy runs once: the next tick runs nothing" 0 "$(grep -c "mechanic: ran " <<<"$OUT")"
exit 0
