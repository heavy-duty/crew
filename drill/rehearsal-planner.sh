#!/usr/bin/env bash
# drill/rehearsal-planner.sh — the host's planner on a real box (#938).
#
# A leg that stands on its own, like `service`: it makes what it reads and
# acts on no role's box. Three sandboxes on the round's GitHub account — the
# planner's home (crew-drill-log), a project fleet's repository the escalation is
# raised in (crew-drill-planner-a) and the one the work belongs to
# (crew-drill-planner-b) — two project fleets over them in a scratch index, and
# the planner made by `crew planner init`, minted, hired and logged in from the
# round's pool, on the round's model. Then the whole loop, with real sessions:
#
#   1. an issue in -a labelled `cross-repo` (work that belongs in -b) wakes the planner;
#   2. with PLANNER_AUTONOMY=propose its session PROPOSES in its home — an issue
#      labelled `proposal` — and files nothing in -b;
#   3. the round labels the proposal `approved`, and the next wake carries it
#      out: an issue in -b, `needs-triage`, the escalation routed back (its
#      `cross-repo` label gone, a comment naming -b) and a `decision` record.
#
# Every reading is the planner's own output on GitHub, not the engine's log.
# Usage: drill/rehearsal-planner.sh <agent>. Needs --creds (a gh entry for the box
# and an agent login) and the round's gh login (the sandboxes' owner).
# shellcheck disable=SC2317  # cleanup and the until_true predicates are called by name (the EXIT trap, until_true)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT="${1:-claude}"
PLANNER_BOX=crew-drill-planner
CREW="$ROOT/cli/crew"
SESSION_WAIT_S="${REHEARSAL_PLANNER_WAIT_S:-2400}"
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
MINTED=0; REPOS_MADE=""
cleanup() {
  local rc=$?
  if [ "${REHEARSAL_KEEP:-0}" = 1 ]; then
    [ "$MINTED" -eq 0 ] || echo "teardown: $PLANNER_BOX KEPT (--keep) — remove it with: drill/teardown.sh --box $PLANNER_BOX --yes"
    [ -z "$REPOS_MADE" ] || echo "teardown: sandboxes KEPT (--keep):$REPOS_MADE — gh repo delete each when done"
  else
    if [ "$MINTED" -eq 1 ]; then
      if box rm --force "$PLANNER_BOX" >/dev/null 2>&1; then echo "teardown: removed $PLANNER_BOX"
      else echo "teardown: WARNING — could not remove $PLANNER_BOX; remove it with: drill/teardown.sh --box $PLANNER_BOX --yes" >&2; fi
    fi
    for r in $REPOS_MADE; do
      if gh repo delete "$r" --yes >/dev/null 2>&1; then echo "teardown: deleted $r"
      else echo "teardown: WARNING — could not delete $r (the round's gh needs delete_repo)" >&2; fi
    done
  fi
  rm -rf -- "$TMP"
  [ -z "${REHEARSAL_PLANNER_STATUS:-}" ] || printf '%s\n' "$VERDICTS" >>"$REHEARSAL_PLANNER_STATUS"
  trap - EXIT
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "== planner — the host's planner on a real box (#938)"
command -v box >/dev/null || { skip "planner: the leg ran" "no 'box' on PATH: a box host"; exit 0; }
[ -n "${REHEARSAL_CREDS:-}" ] || { skip "planner: the leg ran" "needs --creds: the planner's box logs in from the round's pool"; exit 0; }
gh_entry="$(tr ',' '\n' <<<"$REHEARSAL_CREDS" | sed -n 's/^gh://p' | head -1)"
BOT="$(sed -n 's/^login=//p' "${CREW_CREDENTIALS_DIR:-}/entries/gh--$gh_entry/meta" 2>/dev/null | head -1)"
OWNER="$(gh api user --jq .login 2>/dev/null | tr -d '\r')"
if [ -z "$BOT" ] || [ -z "$OWNER" ]; then skip "planner: the leg ran" "the box's login (gh:$gh_entry) or the round's own gh login is unreadable"; exit 0; fi
[ "$BOT" != "$OWNER" ] || { skip "planner: the leg ran" "the box and the round are one GitHub account (#835): two gh entries in --creds"; exit 0; }
HOME_R="$OWNER/crew-drill-log"; A_R="$OWNER/crew-drill-planner-a"; B_R="$OWNER/crew-drill-planner-b"

# --- the sandboxes, their labels, and the box's account as a collaborator ---
for r in "$HOME_R" "$A_R" "$B_R"; do
  if gh repo view "$r" >/dev/null 2>&1; then
    fail "planner: a clean sandbox $r" "it exists before the leg (a kept round?) — delete it first"; exit 0
  fi
  gh repo create "$r" --public --add-readme >/dev/null 2>&1 || { fail "planner: sandbox $r created"; exit 0; }
  REPOS_MADE="$REPOS_MADE $r"
  for l in cross-repo:5319e7 proposal:c5def5 approved:0e8a16 decision:bfd4f2 needs-triage:fbca04; do
    gh api "repos/$r/labels" -f name="${l%%:*}" -f color="${l#*:}" >/dev/null 2>&1 || true
  done
done
ok "planner: three sandboxes, the planner's home and two fleets' repositories"

# --- two project fleets and the planner, in a scratch index ---
if ! "$CREW" init --fleet proj-a >/dev/null 2>&1 || ! "$CREW" init --fleet proj-b >/dev/null 2>&1; then
  fail "planner: the project fleets made by crew init"; exit 0
fi
echo "FLEET_REPO=$A_R" >>"$CREW_FLEETS_DIR/proj-a/fleet.conf"; echo "FLEET_REPO=$B_R" >>"$CREW_FLEETS_DIR/proj-b/fleet.conf"
"$CREW" planner init --repo "$HOME_R" --name "$PLANNER_BOX" --agent "$AGENT" --login "$BOT" >"$TMP/init.out" 2>&1
t "planner: crew planner init makes the planner" 0 "$?"
sed -i "s|^$PLANNER_BOX $AGENT planner size=s\$|$PLANNER_BOX $AGENT planner size=s$(drill_model_token "$AGENT")|" "$CREW_FLEETS_DIR/planner/fleet.roster"
t "planner: ...reading both fleets' repositories beside its own" 1 \
  "$("$CREW" planner | grep -c "reads beside it: $(printf '%s\n%s\n' "$A_R" "$B_R" | sort | paste -sd' ' -)$")"
"$CREW" policy set PLANNER_AUTONOMY=propose >/dev/null

if box info "$PLANNER_BOX" >/dev/null 2>&1; then fail "planner: no $PLANNER_BOX before the leg" "it exists — drill/teardown.sh --box $PLANNER_BOX --yes"; exit 0; fi
MINTED=1
"$CREW" --fleet planner up "$PLANNER_BOX" >"$TMP/up.out" 2>&1
t "planner: its box minted, started and hired on this tree" 0 "$?"
[ "$(box info "$PLANNER_BOX" --json 2>/dev/null | grep -c '"[Rr]unning"')" -ge 1 ] || { fail "planner: its box runs" "$(tail -3 "$TMP/up.out")"; exit 0; }
"$CREW" --fleet planner creds push "$PLANNER_BOX" --entries "$REHEARSAL_CREDS" >"$TMP/creds.out" 2>&1
t "planner: the pool logs it in ($REHEARSAL_CREDS)" 0 "$?"
for r in "$HOME_R" "$A_R" "$B_R"; do
  gh api -X PUT "repos/$r/collaborators/$BOT" -f permission=push >/dev/null 2>&1 || true
done
box_in "$PLANNER_BOX" -- bash -lc "gh api /user/repository_invitations --jq '.[] | select(.repository.owner.login == \"$OWNER\") | .id' \
  | while read -r i; do gh api -X PATCH /user/repository_invitations/\$i >/dev/null; done" </dev/null >/dev/null 2>&1
collab_all() { local r; for r in "$HOME_R" "$A_R" "$B_R"; do gh api "repos/$r/collaborators/$BOT" >/dev/null 2>&1 || return 1; done; }
until_true 120 collab_all; t "planner: its login may write issues in all three" 0 "$?"
# Today's plan is marked done on both sides: this leg reads the event lane.
"$CREW" policy set PLANNER_PLAN_HOUR=23 >/dev/null
mkdir -p "$CREW_FLEETS_DIR/planner/store/wake"; date +%F >"$CREW_FLEETS_DIR/planner/store/wake/$PLANNER_BOX.plan-last"
box_in "$PLANNER_BOX" -- bash -lc 'date +%F > ~/duty/.plan-last' </dev/null >/dev/null 2>&1

# --- 1. an escalation wakes it, and it proposes ---
ESC="$(gh issue create -R "$A_R" --label cross-repo --title "The release notes belong in $B_R" \
  --body "This fleet cannot do it: $B_R needs a file NOTES.md with one line, \"hello from the planner drill\". That repository is not ours, so this is left for the planner." 2>/dev/null | sed -n 's|.*/issues/\([0-9]*\)$|\1|p')"
[ -n "$ESC" ] || { fail "planner: the escalation opened in $A_R"; exit 0; }
ok "planner: an escalation labelled cross-repo in $A_R (#$ESC)"
OUT="$("$CREW" --fleet planner tick 2>&1)"
t "planner: the tick wakes it for the escalation" 1 "$(grep -c "^  $PLANNER_BOX: .*why=.*escalation#$A_R#$ESC" <<<"$OUT")"
proposed() { [ "$(gh issue list -R "$HOME_R" --label proposal --state open --json number --jq 'length' 2>/dev/null)" -ge 1 ]; }
until_true "$SESSION_WAIT_S" proposed; rc=$?
t "planner: its session proposes in its home, labelled proposal" 0 "$rc"
if [ "$rc" -ne 0 ]; then
  # rc31's round read only "no proposal" and tore the evidence down: say what
  # the session did, from its box and its home, before teardown does.
  echo "  read: issues in $HOME_R: $(gh issue list -R "$HOME_R" --state all --json number,title,labels --jq '[.[] | "#\(.number) \(.title) [\([.labels[].name] | join(","))]"] | join("; ")' 2>/dev/null)"
  echo "  read: comments on $A_R#$ESC: $(gh api "repos/$A_R/issues/$ESC/comments" --jq 'length' 2>/dev/null)"
  echo "  read: $PLANNER_BOX's duty.log, last lines:"
  box_in "$PLANNER_BOX" -- bash -lc 'tail -n 25 ~/duty/duty.log' </dev/null 2>/dev/null | sed 's/^/    /'
fi
PROP="$(gh issue list -R "$HOME_R" --label proposal --state open --json number --jq '.[0].number' 2>/dev/null)"
t "planner: ...and files nothing in $B_R before it is approved" 0 "$(gh issue list -R "$B_R" --state all --json number --jq 'length' 2>/dev/null)"
t "planner: ...and leaves the escalation labelled until then" 1 "$(gh issue view "$ESC" -R "$A_R" --json labels --jq '[.labels[].name] | index("cross-repo") != null' 2>/dev/null | grep -c true)"
[ -n "$PROP" ] || exit 0

# --- 2. approved: the next wake carries it out ---
gh issue edit "$PROP" -R "$HOME_R" --add-label approved >/dev/null 2>&1
t "planner: the round approves proposal #$PROP" 1 "$(gh issue view "$PROP" -R "$HOME_R" --json labels --jq '[.labels[].name] | index("approved") != null' 2>/dev/null | grep -c true)"
# The box's last session may still hold its lock: the wake waits for it.
idle_box() { box_in "$PLANNER_BOX" -- bash -lc 'flock -n ~/duty/.duty.lock true' </dev/null >/dev/null 2>&1; }
until_true 600 idle_box || true
OUT="$("$CREW" --fleet planner tick 2>&1)"
t "planner: the approval wakes it from its own repository" 1 "$(grep -c "^  $PLANNER_BOX: .*why=.*log#$HOME_R#$PROP" <<<"$OUT")"
filed() { [ "$(gh issue list -R "$B_R" --state open --json number --jq 'length' 2>/dev/null)" -ge 1 ]; }
until_true "$SESSION_WAIT_S" filed; t "planner: it files the work in $B_R once approved" 0 "$?"
CHILD="$(gh issue list -R "$B_R" --state open --json number --jq '.[0].number' 2>/dev/null)"
t "planner: ...labelled needs-triage, for that fleet's triage" 1 \
  "$(gh issue view "${CHILD:-0}" -R "$B_R" --json labels --jq '[.labels[].name] | index("needs-triage") != null' 2>/dev/null | grep -c true)"
routed() { [ "$(gh issue view "$ESC" -R "$A_R" --json labels,comments --jq "([.labels[].name] | index(\"cross-repo\") == null) and ([.comments[].body] | any(test(\"crew-drill-planner-b\")))" 2>/dev/null)" = true ]; }
until_true 300 routed; t "planner: the escalation is routed back: cross-repo removed, a comment naming $B_R" 0 "$?"
t "planner: every call leaves a decision record in its home" 1 \
  "$(gh issue list -R "$HOME_R" --label decision --state all --json number --jq 'length >= 1' 2>/dev/null | grep -c true)"
t "planner: it never makes anything ready or assigns anyone in $B_R" 0 \
  "$(gh issue list -R "$B_R" --state all --json labels,assignees --jq '[.[] | select(([.labels[].name] | index("ready") != null) or (.assignees | length > 0))] | length' 2>/dev/null)"
exit 0
