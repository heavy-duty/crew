#!/usr/bin/env bash
# shared/test/common.sh — standalone common subject suite.
set -uo pipefail
# This suite's box stubs model a box 0.10 host and predate #792's door: the
# stamp entry is pinned here, and both doors are box-entry.sh's suite to test.
export CREW_BOX_ENTRY_MODE=stamp

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
export DUTY_DIR="$TMP"
export HOME="${HOME:-$TMP}"
# shellcheck source=shared/lib/common.sh
source "$SHARED/lib/common.sh"
# shellcheck source=shared/lib/duty-builder.sh
source "$SHARED/lib/duty-builder.sh"
# The round-predicate fixtures (shared/test/round-fixtures.sh).
# shellcheck source=shared/test/round-fixtures.sh
source "$HERE/round-fixtures.sh"
# shellcheck source=drill/rehearsal-fixtures.sh
source "$ROOT/drill/rehearsal-fixtures.sh"
# shellcheck source=drill/rehearsal-hygiene.sh
source "$ROOT/drill/rehearsal-hygiene.sh"
# shellcheck source=drill/rehearsal-resume.sh
source "$ROOT/drill/rehearsal-resume.sh"
# shellcheck source=drill/rehearsal-attention.sh
source "$ROOT/drill/rehearsal-attention.sh"
# shellcheck source=drill/rehearsal-attention-audit.sh
source "$ROOT/drill/rehearsal-attention-audit.sh"
# shellcheck source=drill/rehearsal-boot.sh
source "$ROOT/drill/rehearsal-boot.sh"
# shellcheck source=drill/rehearsal-breaker.sh
source "$ROOT/drill/rehearsal-breaker.sh"

t phase0-verifier-covers-suite-roots covered \
  "$(phase0_split_coverage_result "$ROOT/drill/rehearsal.sh")"

# Source common.sh against a scratch DUTY_DIR.
rm -rf "$TMP"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
export DUTY_DIR="$TMP"
export HOME="${HOME:-$TMP}"
# shellcheck disable=SC1091
source "$SHARED/lib/common.sh"
# shellcheck disable=SC1091
source "$SHARED/lib/duty-builder.sh"

PIPE_GUARD_FIXTURE="$TMP/pipefail-grep-q.fixture"
printf '%s%s\n' 'if producer | ' 'grep --binary-files=text -Fq MATCH; then :; fi' >"$PIPE_GUARD_FIXTURE"
guard_mutation="$(pipefail_grep_q_sites "$PIPE_GUARD_FIXTURE")"
case "$guard_mutation" in
  *"$PIPE_GUARD_FIXTURE:1:"*) r1=red ;; *) r1=MISSED ;;
esac
t pipefail-grep-q-guard-reds-on-reintroduction red "$r1"
rm -f "$PIPE_GUARD_FIXTURE"

guard_findings="$(pipefail_grep_q_sites)"
t pipefail-grep-q-guard-finds-zero "" "$guard_findings"

pipefail_population="$(pipefail_grep_q_population)"
for inherited in \
    "$ROOT/fleet-floor/test/floor/units.sh" \
    "$ROOT/drill/rehearsal-attention.sh" \
    "$ROOT/drill/install-payload.sh" \
    "$SHARED/lib/duty-builder.sh" \
    "$SHARED/lib/duty-review.sh" \
    "$SHARED/lib/duty-attention.sh"; do
  case "$pipefail_population" in
    *"$inherited"*) r1=inherited ;; *) r1=MISSING ;; esac
  t "pipefail-population-inherits-${inherited##*/}" inherited "$r1"
done

# #449: the live pipefail-setting entrypoints, and the one file that can only
# arrive behind them. Deleting the widened candidate lines reds every row.
for admitted in \
    "$ROOT/cli/crew" \
    "$ROOT/install.sh" \
    "$SHARED/install.sh" \
    "$ROOT/dist/curl-install.sh" \
    "$ROOT/dist/fetch.sh" \
    "$ROOT/dist/make-installer.sh" \
    "$ROOT/dist/release-artifact.sh" \
    "$SHARED/lib/version-skew.sh"; do
  case "$pipefail_population" in
    *"$admitted"*) r1=admitted ;; *) r1=MISSING ;; esac
  t "pipefail-population-admits-${admitted#"$ROOT"/}" admitted "$r1"
done

# The membership above is only worth its criterion if version-skew.sh arrived
# through a parent. It seeds nothing of its own, and both parents carry the
# literal source edge the derivation matches and are in the population
# themselves — a run that seeded it by name would pass the row above and fail
# these three.
if grep -Eq '^[[:space:]]*set[[:space:]]+[^#]*pipefail' "$SHARED/lib/version-skew.sh"
then r1=SEEDS-ITSELF; else r1=by-edge; fi
t pipefail-version-skew-seeds-nothing by-edge "$r1"
for parent in "$ROOT/cli/crew" "$ROOT/install.sh"; do
  r1=MISSING-EDGE
  if grep -Eq '^[[:space:]]*(source|\.)[[:space:]].*/version-skew\.sh' "$parent"; then
    case "$pipefail_population" in *"$parent"*) r1=parent ;; *) r1=PARENT-OUTSIDE ;; esac
  fi
  t "pipefail-version-skew-parent-${parent#"$ROOT"/}" parent "$r1"
done

# Criterion 6: tick.sh is a candidate the derivation reaches and declines. The
# exclusion must be its missing pipefail, not the candidate set's reach — so
# assert both halves, or a future widening could satisfy this vacuously.
pipefail_candidates="$(pipefail_grep_q_candidates | sort -u)"
if grep -qxF "$SHARED/bin/tick.sh" <<<"$pipefail_candidates"
then r1=candidate; else r1=UNREACHED; fi
t pipefail-tick-is-a-candidate candidate "$r1"
if grep -Eq '^[[:space:]]*set[[:space:]]+[^#]*pipefail' "$SHARED/bin/tick.sh"
then r1=SETS-PIPEFAIL; else r1=sets-none; fi
t pipefail-tick-sets-no-pipefail sets-none "$r1"
case "$pipefail_population" in
  *"$SHARED/bin/tick.sh"*) r1=INCLUDED ;; *) r1=excluded ;; esac
t pipefail-population-excludes-tick.sh excluded "$r1"

# #449: the payload exemption is a shape, not a path. This fixture carries the
# four live payload spellings under a filename no clause names — under the old
# rehearsal-app.sh clause every one of them flags. The control on line 5 is
# assembled rather than written so this suite does not carry the live shape,
# and it proves the fixture is exempt by that shape and not inert.
PAYLOAD_FIXTURE="$TMP/remote-payload.fixture"
cat >"$PAYLOAD_FIXTURE" <<'PAYLOADS'
if bxn "$b" 'crontab -l 2>/dev/null | grep -qE "^[^#].*tick\.sh"' 2>/dev/null; then :; fi
armed()   { box exec "$1" -- bash -lc "crontab -l 2>/dev/null | grep -qE '^[^#].*tick\.sh'" >/dev/null 2>&1; }
paused()  { box exec "$1" -- bash -lc "crontab -l 2>/dev/null | grep -q '^#CREW-FLOOR-PAUSED'" >/dev/null 2>&1; }
present() { box exec "$1" -- bash -lc 'crontab -l 2>/dev/null | grep -qF "$HOME/duty/bin/tick.sh"' >/dev/null 2>&1; }
PAYLOADS
printf '%s%s\n' 'if producer | ' 'grep -q CONTROL; then :; fi' >>"$PAYLOAD_FIXTURE"
# Lines 6-8 are the negative the shape rule owes: a payload opener whose grep
# sits OUTSIDE the payload quote is a local pipeline under this file's own
# pipefail, so it must flag. One line per payload spelling, plus a local
# pipeline wrapped around a payload that has a pipe of its own — the case a
# body-contains-a-pipe test cannot separate. Assembled for the same reason the
# control is: written literally they would flag this suite.
payload_gq='grep -q'
cat >>"$PAYLOAD_FIXTURE" <<PAYLOAD_LOCALS
box exec "\$1" -- bash -lc 'crontab -l' | $payload_gq OUTSIDE
out=\$(bxn "\$b" 'echo hi'); printf '%s\n' "\$out" | $payload_gq OUTSIDE
box exec "\$1" -- bash -lc 'crontab -l | $payload_gq INSIDE' | $payload_gq OUTSIDE
PAYLOAD_LOCALS
# Lines 9-12 are the negative the invocation-context bound owes: opener-shaped
# text that is data, not an invocation, because it sits inside an ordinary
# quoted string. Its apparent quote has no mate, so a matcher that looks for
# opener shapes anywhere on the line reads the rest of the line as an
# unterminated payload and erases the local pipeline — a silent pass. Both
# spellings, and both quote pairings, because the lookalike works either way.
cat >>"$PAYLOAD_FIXTURE" <<PAYLOAD_LOOKALIKES
echo 'bash -lc "' | $payload_gq OUTSIDE
note='bxn box "'; producer | $payload_gq OUTSIDE
echo "bash -lc '" | $payload_gq OUTSIDE
note="bxn box '"; producer | $payload_gq OUTSIDE
PAYLOAD_LOOKALIKES
payload_findings="$(pipefail_grep_q_sites "$PAYLOAD_FIXTURE")"
payload_exempt="$(awk -F: '$2 < 5 { print }' <<<"$payload_findings")"
t pipefail-payload-exempt-by-shape "" "$payload_exempt"
payload_control="$(awk -F: '$2 == 5 { print $2 }' <<<"$payload_findings")"
t pipefail-payload-fixture-control-flags 5 "$payload_control"
payload_local="$(awk -F: '$2 > 5 && $2 < 9 { print $2 }' <<<"$payload_findings" \
  | sort -n | paste -sd' ' -)"
t pipefail-payload-local-pipe-flags "6 7 8" "$payload_local"
payload_lookalike="$(awk -F: '$2 > 8 { print $2 }' <<<"$payload_findings" \
  | sort -n | paste -sd' ' -)"
t pipefail-payload-lookalike-flags "9 10 11 12" "$payload_lookalike"
rm -f "$PAYLOAD_FIXTURE"

# The two live sites: present, so this cannot pass by their disappearance, and
# unflagged now that cli/crew is in the population. (Four until #898: the
# drill's control block no longer arms or comments a crontab, so its
# drill_cron_armed and drill_cron_paused readers went with it.)
payload_live="$(awk '
  /(bxn|bash[[:space:]]+-lc)/ && /[|][[:space:]]*grep[[:space:]]+-[[:alnum:]]*q/ { n++ }
  END { print n+0 }' "$ROOT/cli/crew" "$ROOT/drill/rehearsal-app.sh")"
t pipefail-payload-live-sites-present 2 "$payload_live"
payload_live_findings="$(pipefail_grep_q_sites "$ROOT/cli/crew" "$ROOT/drill/rehearsal-app.sh")"
t pipefail-payload-live-sites-unflagged "" "$payload_live_findings"

# The old predicate is deliberately assembled so the guard does not mistake
# this regression fixture for a live site. Its producer writes a match, pauses,
# then writes again: pipefail exposes grep -q closing the pipe as rc 141.
slow_lines() { env printf '%s\n' MATCH; sleep 0.05; env printf '%s\n' more; }
set -o pipefail
eval 'slow_lines | gr'"ep -qx MATCH" >/dev/null 2>&1
old_slow_rc=$?
slow_materialized="$(slow_lines)"
grep -qx MATCH <<<"$slow_materialized"; new_slow_match_rc=$?
grep -qx ABSENT <<<"$slow_materialized"; new_slow_miss_rc=$?
case "$old_slow_rc" in 0) r1=MATCHED ;; *) r1=nonzero ;; esac
t pipefail-materialized-old-race nonzero "$r1"
t pipefail-materialized-match 0 "$new_slow_match_rc"
t pipefail-materialized-nonmatch 1 "$new_slow_miss_rc"
unset -f slow_lines

# Drive the two converted awk-range call sites with a producer that pauses
# after its match. The old predicate is assembled so the source guard itself
# does not carry the prohibited spelling.
slow_awk() { env printf '%s\n' MATCH; sleep 0.05; env printf '%s\n' more; }
old_pipe='slow_awk | '
old_match='grep -q MATCH'
if eval "$old_pipe$old_match"; then old_predicate_rc=0; else old_predicate_rc=$?; fi
case "$old_predicate_rc" in 0) r1=FALSE-GREEN ;; *) r1=red ;; esac
t pipefail-awk-range-old-shape-reds red "$r1"
awk() { slow_awk; }
if awk_range_grep_q ignored ignored MATCH; then r1=matched; else r1=MISSED; fi
t pipefail-awk-range-basic-survives-race matched "$r1"
if awk_range_grep_Fq ignored ignored MATCH; then r1=matched; else r1=MISSED; fi
t pipefail-awk-range-fixed-survives-race matched "$r1"
if awk_range_grep_q ignored ignored ABSENT; then r1=FALSE-POSITIVE; else r1=absent; fi
t pipefail-awk-range-keeps-negative-direction absent "$r1"
unset -f awk slow_awk
unset old_match old_pipe old_predicate_rc guard_findings guard_mutation
unset pipefail_population inherited PIPE_GUARD_FIXTURE
unset admitted parent pipefail_candidates PAYLOAD_FIXTURE
unset payload_findings payload_exempt payload_control payload_live payload_live_findings

# #411: force the box-existence producer to pause after its matching line.
# The stub is deliberately `box list`, so this exercises the predicate's
# contract at its real boundary. The former pipeline returns 141 when the
# producer wakes and writes the final name after grep has exited successfully.
box_exists_source="$(sed -n '/^box_exists()/p' "$ROOT/cli/crew")"
eval "$box_exists_source"
# shellcheck disable=SC2317  # called by the box_exists body loaded through eval
box() {
  [ "${1:-}" = list ] || return 2
  printf '%s\n' crew-drill crew-drill-triage
  sleep 0.05
  printf '%s\n' crew-drill-builder
}
# shellcheck disable=SC2317  # called by the box_exists body loaded through eval
box_names() { box list; }
if box_exists crew-drill-triage; then r1=found; else r1=MISSED; fi
t box-exists-survives-a-descheduled-producer found "$r1"
if box_exists someone-elses-box; then r1=FALSE-POSITIVE; else r1=absent; fi
t box-exists-keeps-the-negative-direction absent "$r1"
unset -f box box_names box_exists
unset box_exists_source

# Keep ambient operator configuration out of fixture resolution. These static
# assertions make removing either half of the suite guard fail visibly.
r1=guarded
for suite in "${SUITES[@]}"; do
  grep -Fqx 'unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG' "$HERE/$suite.sh" || r1=MISSING
done
t suite-unsets-ambient-crew-config guarded "$r1"
r1=guarded
for suite in "${SUITES[@]}"; do
  # shellcheck disable=SC2016  # Match the literal assignment in this file.
  grep -Fqx 'export XDG_CONFIG_HOME="$TMP/xdg-empty"' "$HERE/$suite.sh" || r1=MISSING
done
t suite-pins-empty-xdg-config guarded "$r1"


if unknown_out="$(bash "$ROOT/drill/rehearsal.sh" --agent nosuchagent 2>&1)"; then
  unknown_rc=0
else
  unknown_rc=$?
fi
t rehearsal-unknown-agent-rc 1 "$unknown_rc"
case "$unknown_out" in
  *"unknown agent 'nosuchagent'"*"claude"*"codex"*"grok"*"kimi"*) r1=listed ;;
  *) r1=missing ;;
esac
t rehearsal-unknown-agent-list listed "$r1"

# --- the suite tree mirrors the source tree (#507) --------------------------
# D2 is an invariant about the LAYOUT, not about the seven modules this split
# happened to produce: every shared/lib/common/<m>.sh is covered by a
# shared/test/common/<m>.sh, and the runner is told about it. Stated in
# shared/README.md and enforced here, because a documented invariant nothing
# reads is the next module's silent coverage hole.
#
# Both directions. A module with no suite is the failure D2 names; a suite
# with no module is a file the split left behind and nobody runs against
# anything.
mirror_missing_suite=""
mirror_missing_module=""
mirror_unregistered=""
for mirror_mod in "$SHARED"/lib/common/*.sh; do
  mirror_name="$(basename "$mirror_mod" .sh)"
  [ -f "$HERE/common/$mirror_name.sh" ] \
    || mirror_missing_suite="$mirror_missing_suite $mirror_name"
  case " ${SUITES[*]} " in
    *" common/$mirror_name "*) ;;
    *) mirror_unregistered="$mirror_unregistered $mirror_name" ;;
  esac
done
for mirror_suite in "$HERE"/common/*.sh; do
  mirror_name="$(basename "$mirror_suite" .sh)"
  [ -f "$SHARED/lib/common/$mirror_name.sh" ] \
    || mirror_missing_module="$mirror_missing_module $mirror_name"
done
t common-module-has-mirrored-suite "" "$mirror_missing_suite"
t common-suite-has-mirrored-module "" "$mirror_missing_module"
t common-module-suite-registered "" "$mirror_unregistered"

if "$SHARED/test/claim.test.sh"; then r1=0; else r1=$?; fi
t claim-regression-suite 0 "$r1"

# ── #759 — duty.sh consumes the wake reason, publishes the identity, counts idle ticks ──
W759_DUTY="$SHARED/bin/duty.sh"
# shellcheck disable=SC2016  # the pin quotes the engine's source line verbatim
t duty-reads-the-wake-reason 1 "$(grep -c 'WAKE_REASON="$(head -c 200 "$DUTY_DIR/.wake-reason"' "$W759_DUTY")"
# shellcheck disable=SC2016  # the pin quotes the engine's source line verbatim
t duty-consumes-the-wake-reason 1 "$(grep -c '^rm -f "$DUTY_DIR/.wake-reason"$' "$W759_DUTY")"
t duty-exports-the-reason-to-sessions 1 "$(grep -c '^export WAKE_REASON$' "$W759_DUTY")"
# shellcheck disable=SC2016  # the pin quotes the engine's source line verbatim
t duty-publishes-the-identity 1 "$(grep -c 'printf .%s.n. "$ME" >"$DUTY_DIR/.identity"' "$W759_DUTY")"
# The idle counter is written on every exit path: as many accountings as
# `duty run end` lines, and each immediately after one (the reaper's own
# adjacency pin reads the line before the end).
t duty-idle-accounts-on-every-exit "$(grep -cE '^[[:space:]]*log "duty run end"$' "$W759_DUTY")" \
  "$(grep -A1 -E '^[[:space:]]*log "duty run end"$' "$W759_DUTY" | grep -cE '^[[:space:]]*idle_ticks_account$')"
W759_HOME="$TMP/idle-home"; mkdir -p "$W759_HOME"
eval "$(sed -n '/^idle_ticks_account() {/,/^}/p' "$SHARED/lib/common/session.sh")"
( DUTY_DIR="$W759_HOME"; rm -f "$DUTY_DIR/.tick-acted"; idle_ticks_account; idle_ticks_account; cat "$DUTY_DIR/.idle-ticks" ) >"$TMP/idle-out"
t duty-idle-ticks-count-up 2 "$(cat "$TMP/idle-out")"
( DUTY_DIR="$W759_HOME"; : >"$DUTY_DIR/.tick-acted"; idle_ticks_account; cat "$DUTY_DIR/.idle-ticks" ) >"$TMP/idle-out"
t duty-a-session-resets-the-count 0 "$(cat "$TMP/idle-out")"
( DUTY_DIR="$W759_HOME"; rm -f "$DUTY_DIR/.tick-acted"; printf 'junk\n' >"$DUTY_DIR/.idle-ticks"; idle_ticks_account; cat "$DUTY_DIR/.idle-ticks" ) >"$TMP/idle-out"
t duty-a-corrupt-count-restarts-at-one 1 "$(cat "$TMP/idle-out")"
# #981: a tick the CI gate held only to wait for CI is not idle — the count
# stays where it was, so the host never stops a box that owes a request the
# moment CI settles — and duty.sh clears the mark every tick.
( DUTY_DIR="$W759_HOME"; rm -f "$DUTY_DIR/.tick-acted"; printf '2\n' >"$DUTY_DIR/.idle-ticks"; : >"$DUTY_DIR/.tick-held-ci"
  idle_ticks_account; idle_ticks_account; idle_ticks_account; idle_ticks_account; cat "$DUTY_DIR/.idle-ticks" ) >"$TMP/idle-out"
t duty-981-a-ci-hold-is-not-idle 2 "$(cat "$TMP/idle-out")"
# duty.sh's own tick-start line, run: a hold from the last tick does not
# outlive it, so a tick that holds nothing counts idle again.
W981_START="$(grep -E '^rm -f "\$DUTY_DIR/\.tick-acted"' "$W759_DUTY")"
( DUTY_DIR="$W759_HOME"; printf '2\n' >"$DUTY_DIR/.idle-ticks"; : >"$DUTY_DIR/.tick-held-ci"; : >"$DUTY_DIR/.tick-acted"
  eval "$W981_START"; idle_ticks_account; cat "$DUTY_DIR/.idle-ticks" ) >"$TMP/idle-out"
t duty-981-the-hold-mark-is-cleared-each-tick 3 "$(cat "$TMP/idle-out")"
unset -f idle_ticks_account

# ── #794 — the outside-repos attention alert, carried vs uncarried ──────────
# Driven through the real duty_attention over a scratch DUTY_DIR, with gh,
# alert and the log stubbed: every demand here is outside repos.txt, so the
# function returns after the report and the alert and no session is reached.
W794_DIR="$TMP/w794"
w794_tick() { # ROWS — one tick; prints the alerts it sent, one per line
  (
    BOT_ROLES="${BOT_ROLES:-}"; DUTY_DIR="$W794_DIR"
    # shellcheck source=shared/lib/common.sh
    source "$SHARED/lib/common.sh"
    # shellcheck source=shared/lib/duty-attention.sh
    source "$SHARED/lib/duty-attention.sh"
    DUTY_DIR="$W794_DIR" REPOS_FILE="$W794_DIR/repos.txt" FLEET_REPOS_FILE="$W794_DIR/fleet-repos.txt"
    LABEL_ATTENTION=attention
    gh() { printf '%s\n' "$W794_ROWS"; }
    alert() { printf 'ALERT %s\n' "$*"; }
    log() { printf 'LOG %s\n' "$*" >>"$W794_DIR/log"; }
    warn() { printf 'WARN %s\n' "$*" >>"$W794_DIR/log"; }
    hostname() { echo box-a; }
    W794_ROWS="$1" duty_attention
  )
}
rm -rf "$W794_DIR"; mkdir -p "$W794_DIR"
printf 'me/own\n' >"$W794_DIR/repos.txt"
printf '# header\nme/sib\n' >"$W794_DIR/fleet-repos.txt"
r1="$(W794_ROWS='' w794_tick "$(printf 'me/sib 1 2026-11-22T10:00:00Z\nme/lost 2 2026-11-22T10:00:00Z')")"
t w794-only-the-uncarried-demand-alerts 1 "$(grep -c '^ALERT 📥 box-a: .* — me/lost#2 — ' <<<"$r1" || true)"
t w794-the-carried-demand-is-not-in-the-alert 0 "$(grep -c 'me/sib#1' <<<"$r1" || true)"
t w794-the-carried-demand-is-logged-as-carried 1 \
  "$(grep -c '^WARN attention: carried by the fleet: 1 item(s) in repos another fleet member carries, left to it and not alerted — me/sib#1(' "$W794_DIR/log" || true)"
t w794-the-carried-state-names-it 'me/sib#1 2026-11-22T10:00:00Z' "$(cat "$W794_DIR/.suppressed-attention-carried")"
t w794-the-outside-state-names-only-the-uncarried 'me/lost#2 2026-11-22T10:00:00Z' "$(cat "$W794_DIR/.suppressed-attention-scope")"
# The same demand UPDATED (a comment moved updated_at): logged anew, not re-alerted.
r1="$(w794_tick "$(printf 'me/sib 1 2026-11-22T10:05:00Z\nme/lost 2 2026-11-22T10:05:00Z')")"
t w794-an-update-does-not-re-alert 0 "$(grep -c '^ALERT' <<<"$r1" || true)"
t w794-an-update-is-still-logged 1 "$(grep -c 'outside repos.txt: 1 item(s) .* me/lost#2(2026-11-22T10:05:00Z)' "$W794_DIR/log" || true)"
# A NEW uncarried demand alerts, naming the whole standing set.
r1="$(w794_tick "$(printf 'me/lost 2 2026-11-22T10:05:00Z\nme/lost 3 2026-11-22T10:06:00Z')")"
t w794-a-new-demand-alerts-again 1 "$(grep -c '^ALERT 📥 box-a: .* — me/lost#2 me/lost#3 — ' <<<"$r1" || true)"
# The set empties, then the same demand comes back: it speaks up again.
w794_tick "$(printf 'me/own 9 2026-11-22T10:07:00Z')" >/dev/null
t w794-an-emptied-set-clears-the-alert-state absent "$([ -e "$W794_DIR/.alerted-attention-scope" ] && echo present || echo absent)"
r1="$(w794_tick "$(printf 'me/lost 2 2026-11-22T10:08:00Z')")"
t w794-a-returning-demand-alerts-again 1 "$(grep -c '^ALERT' <<<"$r1" || true)"
# A standalone box (no fleet-repos.txt) alerts every outside demand, as before.
rm -rf "$W794_DIR"; mkdir -p "$W794_DIR"; printf 'me/own\n' >"$W794_DIR/repos.txt"
r1="$(w794_tick "$(printf 'me/sib 1 2026-11-22T10:00:00Z')")"
t w794-without-a-fleet-file-every-outside-demand-alerts 1 "$(grep -c '^ALERT 📥 box-a: .* — me/sib#1 — ' <<<"$r1" || true)"

suite_finish
