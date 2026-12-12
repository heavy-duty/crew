#!/usr/bin/env bash
# shared/test/rehearsal-legs.sh — the drill legs' helpers: fixtures, verdicts, the breaker, the tick-evidence shapes, resume, attention and attention-audit.
#
# Split out of shared/test/common.sh (#922): one 11,000-line suite outgrew
# ShellCheck's analysis and CI's matrix leg. The setup below is common.sh's
# own, so each section runs against the fixtures it always had.
set -uo pipefail
# This suite's box stubs model a box 0.10 host and predate #792's door: the
# stamp entry is pinned here, and both doors are box-entry.sh's suite to test.
export CREW_BOX_ENTRY_MODE=stamp

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
TMP="$(mktemp -d)"
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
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

# Source common.sh against a scratch DUTY_DIR.
rm -rf "$TMP"
TMP="$(mktemp -d)"
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
export DUTY_DIR="$TMP"
export HOME="${HOME:-$TMP}"
# shellcheck disable=SC1091
source "$SHARED/lib/common.sh"
# shellcheck disable=SC1091
source "$SHARED/lib/duty-builder.sh"


# --- rehearsal builder fixtures: tie checks to this run (#179) -----------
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

# --- leg-neutral drill verdict helpers (#435) -----------------------------
VERDICT_STATUS_FILE="$TMP/drill-verdicts"
: >"$VERDICT_STATUS_FILE"
(
  # shellcheck disable=SC2030  # the fixture identity is intentionally local
  ROLE=builder
  rehearsal_verdict_record "$VERDICT_STATUS_FILE" skip "fixture unavailable"
  rehearsal_verdict_record "$VERDICT_STATUS_FILE" fail "later failure"
)
t drill-verdict-record-appends "$(printf 'builder skip fixture unavailable\nbuilder fail later failure')" \
  "$(cat "$VERDICT_STATUS_FILE")"
t drill-verdict-worst-is-leg-neutral "fail later failure" \
  "$(rehearsal_worst_verdict "$(cat "$VERDICT_STATUS_FILE")")"
t drill-verdict-unreadable-token-grades-fail "fail unreadable" \
  "$(rehearsal_worst_verdict 'builder sideways unreadable')"
if rehearsal_worst_verdict '' >/dev/null 2>&1; then r1=verdict; else r1=none; fi
t drill-verdict-empty-has-no-answer none "$r1"

# The two early successful returns are omissions, not passes. The unavailable
# fixture is the reported mutation: role rc 0 must still aggregate INCOMPLETE.
REHEARSAL_RESUME_STATUS="$TMP/resume-leg-verdicts"
: >"$REHEARSAL_RESUME_STATUS"
(
  # shellcheck disable=SC2030  # the fixture identity is intentionally local
  ROLE=builder
  REHEARSAL_RESUME_DRILL=1
  skip() { :; }
  rehearsal_resume_drill owner/repo "" >/dev/null
)
t resume-verdict-unavailable-fixture-is-a-skip \
  "builder skip builder fixture PR unavailable" \
  "$(cat "$REHEARSAL_RESUME_STATUS")"
: >"$REHEARSAL_RESUME_STATUS"
(
  # shellcheck disable=SC2030  # the fixture identity is intentionally local
  ROLE=builder
  REHEARSAL_RESUME_DRILL=0
  skip() { :; }
  rehearsal_resume_drill owner/repo 1 >/dev/null
)
t resume-verdict-opt-out-is-a-skip "builder skip --no-resume-drill" \
  "$(cat "$REHEARSAL_RESUME_STATUS")"
unset REHEARSAL_RESUME_STATUS

# #853: the wake tick waits for the engine's own read — the PR's
# statusCheckRollup — to carry the drill's context at the state it set.
P853_ROLLUP='{"statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"StatusContext","context":"drill/resume-head-settle","state":"PENDING"}]}'
t p853-rollup-reads-the-drill-context PENDING \
  "$(rehearsal_resume_rollup_state_from_json drill/resume-head-settle "$P853_ROLLUP")"
t p853-rollup-reads-a-check-run-by-name SUCCESS \
  "$(rehearsal_resume_rollup_state_from_json ci "$P853_ROLLUP")"
t p853-rollup-without-the-context-reads-nothing "" \
  "$(rehearsal_resume_rollup_state_from_json drill/other "$P853_ROLLUP")"
t p853-rollup-unreadable-reads-nothing "" \
  "$(rehearsal_resume_rollup_state_from_json drill/resume-head-settle 'not json')"
p853_rc=0
(
  gh() { printf '%s\n' '{"statusCheckRollup":[{"context":"drill/resume-head-settle","state":"PENDING"}]}'; }
  rehearsal_resume_rollup_is owner/repo 1 drill/resume-head-settle SUCCESS
) || p853_rc=$?
t p853-a-lagging-rollup-is-not-green 1 "$p853_rc"
p853_rc=0
(
  gh() { printf '%s\n' '{"statusCheckRollup":[{"context":"drill/resume-head-settle","state":"SUCCESS"}]}'; }
  rehearsal_resume_rollup_is owner/repo 1 drill/resume-head-settle SUCCESS
) || p853_rc=$?
t p853-a-caught-up-rollup-is-green 0 "$p853_rc"
# The leg waits on it after setting green, before its wake tick.
t p853-the-wake-tick-waits-for-the-rollup 1 \
  "$(awk '/ok "resume: green head status established"$/{if(!g)g=NR} /rehearsal_resume_rollup_is "\$repo" "\$pr" "\$context" SUCCESS/{w=NR} /first tick after green resumes the parked PR/{k=NR} END{print (g && w && k && g<w && w<k) ? 1 : 0}' "$ROOT/drill/rehearsal-resume.sh")"

# --- rehearsal terminal-breaker leg: sourceable mutations (#424) ---------
BREAKER_KIND=attention
BREAKER_THRESHOLD=3
BREAKER_TERMINAL_LOG="2026-08-09T00:00:01Z SESSION START kind=$BREAKER_KIND key=owner/repo#1 timeout=5s log=/tmp/one
2026-08-09T00:00:02Z SESSION END kind=$BREAKER_KIND key=owner/repo#1 rc=1 dur=1s outcome=TERMINAL acted=no"
if rehearsal_breaker_below_threshold_from_log \
    "$BREAKER_KIND" "$BREAKER_TERMINAL_LOG"; then
  r1=accepted
else
  r1=WRONG
fi
t rehearsal-breaker-below-threshold-terminal-counts accepted "$r1"
if rehearsal_breaker_below_threshold_from_log "$BREAKER_KIND" \
    "$BREAKER_TERMINAL_LOG
2026-08-09T00:00:03Z WARN: session breaker: kind=$BREAKER_KIND tripped after $BREAKER_THRESHOLD consecutive terminal failures"; then
  r1=WRONG
else
  r1=red
fi
t rehearsal-breaker-below-threshold-trip-mutation-reds red "$r1"

BREAKER_TRIP_LOG="$BREAKER_TERMINAL_LOG
$BREAKER_TERMINAL_LOG
$BREAKER_TERMINAL_LOG
2026-08-09T00:00:03Z WARN: session breaker: kind=$BREAKER_KIND tripped after $BREAKER_THRESHOLD consecutive terminal failures; log=/tmp/three"
if rehearsal_breaker_trip_from_log \
    "$BREAKER_KIND" "$BREAKER_THRESHOLD" "$BREAKER_TRIP_LOG"; then
  r1=tripped
else
  r1=WRONG
fi
t rehearsal-breaker-trip-at-installed-threshold tripped "$r1"
# Required mutation: disabling the breaker removes its trip line from the
# exact log input the sourceable live assertion reads. The trip assertion must
# red even though all terminal dispatches still happened.
if rehearsal_breaker_trip_from_log "$BREAKER_KIND" "$BREAKER_THRESHOLD" \
    "${BREAKER_TRIP_LOG%$'\n'*}"; then
  r1=WRONG
else
  r1=red
fi
t rehearsal-breaker-disabled-mutation-reds-trip red "$r1"
if rehearsal_breaker_trip_from_log "$BREAKER_KIND" "$BREAKER_THRESHOLD" \
    "$BREAKER_TRIP_LOG
2026-08-09T00:00:04Z WARN: session breaker: kind=$BREAKER_KIND tripped after $BREAKER_THRESHOLD consecutive terminal failures; log=/tmp/four"; then
  r1=WRONG
else
  r1=red
fi
t rehearsal-breaker-second-trip-mutation-reds red "$r1"

BREAKER_SKIP_LOG="2026-08-09T00:00:05Z SESSION SKIP kind=$BREAKER_KIND key=owner/repo#1 reason=terminal-breaker count=$BREAKER_THRESHOLD"
if rehearsal_breaker_suppressed_from_log \
    "$BREAKER_KIND" "$BREAKER_THRESHOLD" 1 "$BREAKER_SKIP_LOG"; then
  r1=suppressed
else
  r1=WRONG
fi
t rehearsal-breaker-stopped-tick-skips-session suppressed "$r1"
BREAKER_SPLIT_SKIP_LOG="2026-08-09T00:00:05Z SESSION SKIP kind=$BREAKER_KIND key=owner/repo#1 reason=some-other-gate count=$BREAKER_THRESHOLD
2026-08-09T00:00:05Z diagnostic reason=terminal-breaker count=$BREAKER_THRESHOLD"
if rehearsal_breaker_suppressed_from_log "$BREAKER_KIND" \
    "$BREAKER_THRESHOLD" 1 "$BREAKER_SPLIT_SKIP_LOG"; then
  r1=WRONG
else
  r1=red
fi
t rehearsal-breaker-split-skip-reason-mutation-reds red "$r1"
if rehearsal_breaker_suppressed_from_log "$BREAKER_KIND" \
    "$BREAKER_THRESHOLD" 1 "$BREAKER_SKIP_LOG
2026-08-09T00:00:06Z SESSION START kind=$BREAKER_KIND key=owner/repo#1 timeout=5s log=/tmp/four"; then
  r1=WRONG
else
  r1=red
fi
t rehearsal-breaker-dispatch-past-threshold-mutation-reds red "$r1"

BREAKER_ALERT="🚨 crew-drill: $BREAKER_KIND session dispatch stopped after $BREAKER_THRESHOLD terminal failures (acted=no) — /tmp/session.log"
if rehearsal_breaker_alert_count_is_one "$BREAKER_KIND" \
    "$BREAKER_ALERT"; then r1=once; else r1=WRONG; fi
t rehearsal-breaker-single-alert-counted once "$r1"
if rehearsal_breaker_alert_count_is_one "$BREAKER_KIND" \
    "$BREAKER_ALERT
$BREAKER_ALERT"; then r1=WRONG; else r1=red; fi
t rehearsal-breaker-second-alert-mutation-reds red "$r1"
if rehearsal_breaker_alert_count_is_one "$BREAKER_KIND" \
    "$BREAKER_ALERT
🚨 crew-drill: review session dispatch stopped after $BREAKER_THRESHOLD terminal failures (acted=no) — /tmp/other.log"; then
  r1=once
else
  r1=WRONG
fi
t rehearsal-breaker-unrelated-lane-alert-ignored once "$r1"

BREAKER_RECOVERY_LOG="2026-08-09T00:00:07Z session breaker: kind=$BREAKER_KIND recovered; dispatch resumed
2026-08-09T00:00:07Z SESSION START kind=$BREAKER_KIND key=owner/repo#1 timeout=5s log=/tmp/recovered"
if rehearsal_breaker_recovered_from_log \
    "$BREAKER_KIND" "$BREAKER_RECOVERY_LOG"; then
  r1=recovered
else
  r1=WRONG
fi
t rehearsal-breaker-restored-cli-recovers-next-tick recovered "$r1"
if rehearsal_breaker_recovered_from_log "$BREAKER_KIND" \
    "${BREAKER_RECOVERY_LOG%$'\n'*}"; then
  r1=WRONG
else
  r1=red
fi
t rehearsal-breaker-hand-resume-mutation-reds red "$r1"

# --- which of tick.sh's evidence shapes a slice carries (#724) ------------
#
# The contract guarantees exactly one line per boundary (shared/bin/tick.sh:4-8),
# and the leg grades a lane only on the POSITIVE one. Driven against the
# emitters byte for byte: `duty run start` is duty.sh:61, the skip line is
# tick.sh:90, the FAILED line is tick.sh:92.
BREAKER_RAN_SLICE="2026-09-12T15:54:29Z duty run start
2026-09-12T15:54:29Z SESSION START kind=$BREAKER_KIND key=owner/repo#1 timeout=5s log=/tmp/t
2026-09-12T15:54:30Z duty run end"
t rehearsal-breaker-outcome-run-start-is-evidence ran \
  "$(rehearsal_breaker_tick_outcome_from_log "$BREAKER_RAN_SLICE")"
t rehearsal-breaker-outcome-lock-skip-is-locked locked \
  "$(rehearsal_breaker_tick_outcome_from_log \
    '2026-09-12T15:54:29Z duty tick skipped: previous run still holds the lock (running unknown)')"
t rehearsal-breaker-outcome-failed-tick-is-failed failed \
  "$(rehearsal_breaker_tick_outcome_from_log \
    '2026-09-12T15:54:29Z duty tick FAILED: duty.sh exited 3')"
# An empty slice is what an invocation that never landed leaves behind, and
# before #724's round it was read as "not a lock-skip, therefore it ran".
t rehearsal-breaker-outcome-empty-slice-is-silent silent \
  "$(rehearsal_breaker_tick_outcome_from_log '')"
# ...and so is a slice of SESSION lines with no framing: the mark the leg reads
# is tick.sh's, not the job's, so a lane cannot vouch for its own tick.
t rehearsal-breaker-outcome-unframed-session-lines-are-silent silent \
  "$(rehearsal_breaker_tick_outcome_from_log \
    "2026-09-12T15:54:29Z SESSION START kind=$BREAKER_KIND key=owner/repo#1 timeout=5s log=/tmp/t")"
# tick.sh writes FAILED after the job has usually already written its own start
# record (common/tick-health.sh:60). That pair is a job that began and aborted,
# so the slice is a partial run: `failed` has to be read BEFORE `ran`.
t rehearsal-breaker-outcome-started-then-failed-is-failed failed \
  "$(rehearsal_breaker_tick_outcome_from_log \
    "$BREAKER_RAN_SLICE
2026-09-12T15:54:31Z duty tick FAILED: duty.sh exited 3")"
# A lock-skipped tick never reaches the job, so it can carry no start record —
# but a leg reading the marks in the wrong order would call this one `ran`.
t rehearsal-breaker-outcome-lock-skip-outranks-a-stale-start locked \
  "$(rehearsal_breaker_tick_outcome_from_log \
    "$BREAKER_RAN_SLICE
2026-09-12T15:54:31Z duty tick skipped: previous run still holds the lock (running unknown)")"

t rehearsal-breaker-summary-skipped-phase-incomplete \
  "INCOMPLETE breaker  (phase 2 skipped)" \
  "$(rehearsal_breaker_summary 1 ' builder' 2)"
t rehearsal-breaker-summary-unhooked-profile-named \
  "INCOMPLETE breaker  (claude profile missing bot_session_terminal)" \
  "$(rehearsal_breaker_summary \
    1 ' builder' 2 'claude profile missing bot_session_terminal')"
t rehearsal-breaker-summary-failure-stays-failure \
  "FAIL       breaker" "$(rehearsal_breaker_summary 1 ' builder' 1)"
t rehearsal-breaker-mixed-fail-then-skip-stays-failure 1 \
  "$(rehearsal_breaker_combine_result \
    "$(rehearsal_breaker_combine_result 2 1)" 2)"
t rehearsal-breaker-mixed-fail-then-pass-stays-failure 1 \
  "$(rehearsal_breaker_combine_result \
    "$(rehearsal_breaker_combine_result 2 1)" 0)"
t rehearsal-breaker-mixed-skip-then-pass-is-ok 0 \
  "$(rehearsal_breaker_combine_result \
    "$(rehearsal_breaker_combine_result 2 2)" 0)"
t rehearsal-breaker-failure-reds-green-round 1 \
  "$(rehearsal_breaker_round_result 0 1 1)"
t rehearsal-breaker-failure-keeps-red-round-red 1 \
  "$(rehearsal_breaker_round_result 1 1 1)"
t rehearsal-breaker-incomplete-makes-green-round-incomplete 2 \
  "$(rehearsal_breaker_round_result 0 1 2)"
t rehearsal-breaker-pass-does-not-clear-incomplete-round 2 \
  "$(rehearsal_breaker_round_result 2 1 0)"
t rehearsal-breaker-skip-does-not-clear-incomplete-round 2 \
  "$(rehearsal_breaker_round_result 2 1 2)"
t rehearsal-breaker-opt-out-keeps-green-round-green 0 \
  "$(rehearsal_breaker_round_result 0 0 2)"
if rehearsal_breaker_attention_is_clear_from_json \
    '{"labels":[{"name":"claimed"}]}'; then
  r1=clear
else
  r1=WRONG
fi
t rehearsal-breaker-recovered-session-acks-attention clear "$r1"
if rehearsal_breaker_attention_is_clear_from_json \
    '{"labels":[{"name":"attention"}]}'; then
  r1=WRONG
else
  r1=red
fi
t rehearsal-breaker-standing-attention-mutation-reds red "$r1"
# The post-recovery clear reads the label the leg ARMED, which on a box whose
# operator moved LABEL_ATTENTION is not `attention` (#724). Keyed on the
# literal, this row passes on a board where the demand is still parked — the
# clear is certified by looking for a label nothing ever set.
if rehearsal_breaker_attention_is_clear_from_json \
    '{"labels":[{"name":"needs-human"}]}' needs-human; then
  r1=WRONG
else
  r1=red
fi
t rehearsal-breaker-standing-renamed-attention-mutation-reds red "$r1"
if rehearsal_breaker_attention_is_clear_from_json \
    '{"labels":[{"name":"attention"}]}' needs-human; then
  r1=clear
else
  r1=WRONG
fi
t rehearsal-breaker-renamed-lane-ignores-the-literal-label clear "$r1"

# Drive the real installed-facts loader against the shipped conf/library
# shape. SESSION_TERMINAL_THRESHOLD intentionally defers to the operating
# table, so a drill that parses the conf instead of the engine loses the leg.
BREAKER_FACTS_HOME="$TMP/rehearsal-breaker-facts"
mkdir -p "$BREAKER_FACTS_HOME/duty/conf" "$BREAKER_FACTS_HOME/duty/lib"
cp "$SHARED/conf/fleet.defaults.conf" "$BREAKER_FACTS_HOME/duty/conf/"
cp "$SHARED/lib/common.sh" "$SHARED/lib/duty-attention.sh" \
  "$BREAKER_FACTS_HOME/duty/lib/"
ln -s "$SHARED/lib/common" "$BREAKER_FACTS_HOME/duty/lib/common"
AGENT=claude
# DUTY_DIR is exported, and points somewhere else. A real drill box's login
# shell exports it, and common.sh derives `CONF_DIR="$DUTY_DIR/conf"`
# unconditionally at source time (shared/lib/common.sh:11,17) — so a read that
# sets CONF_DIR and then sources the library has its value overwritten and
# resolves another tree's conf. Pinning DUTY_DIR here is what makes the rows
# below assert the box's OWN configuration rather than this machine's.
bx() {
  HOME="$BREAKER_FACTS_HOME" DUTY_DIR=/nonexistent-duty bash -c "$1"
}
ok() { :; }
fail() { :; }
if rehearsal_breaker_load_installed_facts; then r1=resolved; else r1=WRONG; fi
t rehearsal-breaker-shipped-threshold-resolves resolved "$r1"
t rehearsal-breaker-shipped-threshold-is-numeric 3 \
  "${REHEARSAL_BREAKER_THRESHOLD-}"
# ...and the lane's LABEL off the same box (#724). The leg arms the lane by
# setting it, and duty_attention fetches `labels=$LABEL_ATTENTION`
# (duty-attention.sh:115) — so the name has to be the box's, read the way
# load_fleet_conf resolves it, or the leg arms a label the engine never asks
# for and then grades a dispatch nobody requested.
t rehearsal-breaker-shipped-label-resolves attention "${REHEARSAL_BREAKER_LABEL-}"
# LABEL_ATTENTION is NOT one of the six wire marks load_fleet_conf restores
# over fleet.conf (common/conf.sh:14-24), so an operator file genuinely moves
# it. Driven against a real second file rather than pinned by a grep for the
# source text: a read that sourced the two in the wrong order passes the grep.
printf 'LABEL_ATTENTION="needs-human"\n' \
  >"$BREAKER_FACTS_HOME/duty/conf/fleet.conf"
if rehearsal_breaker_load_installed_facts; then r1=resolved; else r1=WRONG; fi
t rehearsal-breaker-operator-label-resolves resolved "$r1"
t rehearsal-breaker-operator-label-overrides-the-default needs-human \
  "${REHEARSAL_BREAKER_LABEL-}"
# A box whose configuration resolves no label refuses, exactly as it refuses a
# threshold it cannot read: arming a lane with an empty name arms nothing, and
# the leg would then report the engine for an absence it created itself.
printf 'LABEL_ATTENTION=""\n' >"$BREAKER_FACTS_HOME/duty/conf/fleet.conf"
if rehearsal_breaker_load_installed_facts; then r1=WRONG; else r1=red; fi
t rehearsal-breaker-empty-label-mutation-reds red "$r1"
# ...and it says WHICH of the three did not resolve. Fail-closed is only a
# favour to the operator if they can tell the box's configuration apart from
# the box being unreachable, and one row name covers all three facts.
r1="$(rehearsal_breaker_load_installed_facts)" || true
t rehearsal-breaker-refusal-names-the-unresolved-fact \
  '  unresolved: attention label' "$r1"
# The list is built from what actually refused, not written out: with the
# library gone, the threshold read and the label read both fail and the lane
# kind — read with `sed` off duty-attention.sh — still resolves.
mv "$BREAKER_FACTS_HOME/duty/lib/common.sh" "$BREAKER_FACTS_HOME/common.sh.away"
r1="$(rehearsal_breaker_load_installed_facts 2>/dev/null)" || true
t rehearsal-breaker-refusal-names-every-unresolved-fact \
  '  unresolved: terminal threshold, attention label' "$r1"
mv "$BREAKER_FACTS_HOME/common.sh.away" "$BREAKER_FACTS_HOME/duty/lib/common.sh"
rm -f "$BREAKER_FACTS_HOME/duty/conf/fleet.conf"
unset -f bx ok fail

BREAKER_FIXTURE_HOME="$TMP/rehearsal-breaker-fixture"
mkdir -p "$BREAKER_FIXTURE_HOME/duty/conf/agents" \
  "$BREAKER_FIXTURE_HOME/duty/conf/roles"
cp "$SHARED/conf/agents/claude.conf" \
  "$BREAKER_FIXTURE_HOME/duty/conf/agents/claude.conf"
printf 'TIMEOUT_REVIEW=1\n' >"$BREAKER_FIXTURE_HOME/duty/conf/roles/reviewer.conf"
AGENT=claude
bx() { HOME="$BREAKER_FIXTURE_HOME" bash -c "$1"; }
if rehearsal_breaker_terminal_fixture_is_classified; then r1=classified; else r1=WRONG; fi
t rehearsal-breaker-profile-fixture-is-classified classified "$r1"
if rehearsal_breaker_install_fixture reviewer; then r1=installed; else r1=WRONG; fi
t rehearsal-breaker-cli-fixture-installs installed "$r1"
t rehearsal-breaker-cli-fixture-uses-active-profile \
  "You've hit your weekly limit · resets later (UTC)" \
  "$(cat "$BREAKER_FIXTURE_HOME/.crew-breaker-drill/terminal.txt")"
t rehearsal-breaker-cli-fixture-overrides-command 1 \
  "$(grep -cF '# rehearsal-breaker begin' "$BREAKER_FIXTURE_HOME/duty/conf/roles/reviewer.conf")"
if rehearsal_breaker_restore_cli_for_recovery; then r1=restored; else r1=WRONG; fi
t rehearsal-breaker-recovery-restores-real-cli restored "$r1"
t rehearsal-breaker-recovery-keeps-alert-interceptor 1 \
  "$(grep -cF '# rehearsal-breaker recovery begin' "$BREAKER_FIXTURE_HOME/duty/conf/roles/reviewer.conf")"
t rehearsal-breaker-recovery-keeps-fixture-until-teardown present \
  "$([ -e "$BREAKER_FIXTURE_HOME/.crew-breaker-drill" ] && printf present || printf absent)"
bx() { return 1; }
if rehearsal_breaker_restore_cli; then r1=WRONG; else r1=red; fi
t rehearsal-breaker-failed-teardown-mutation-reds red "$r1"
t rehearsal-breaker-failed-teardown-keeps-fixture present \
  "$([ -e "$BREAKER_FIXTURE_HOME/.crew-breaker-drill" ] && printf present || printf absent)"
bx() { HOME="$BREAKER_FIXTURE_HOME" bash -c "$1"; }
if rehearsal_breaker_restore_cli; then r1=restored; else r1=WRONG; fi
t rehearsal-breaker-cli-fixture-restores-profile restored "$r1"
t rehearsal-breaker-cli-fixture-removes-directory absent \
  "$([ -e "$BREAKER_FIXTURE_HOME/.crew-breaker-drill" ] && printf present || printf absent)"
t rehearsal-breaker-cli-fixture-restores-content 'TIMEOUT_REVIEW=1' \
  "$(cat "$BREAKER_FIXTURE_HOME/duty/conf/roles/reviewer.conf")"
if rehearsal_breaker_profile_is_restored; then r1=restored; else r1=WRONG; fi
t rehearsal-breaker-cli-fixture-removes-role-overrides restored "$r1"
mv "$BREAKER_FIXTURE_HOME/duty/conf/roles/reviewer.conf" \
  "$BREAKER_FIXTURE_HOME/duty/conf/roles/reviewer.conf.missing"
if rehearsal_breaker_profile_is_restored; then r1=WRONG; else r1=red; fi
t rehearsal-breaker-missing-restored-profile-mutation-reds red "$r1"
mv "$BREAKER_FIXTURE_HOME/duty/conf/roles/reviewer.conf.missing" \
  "$BREAKER_FIXTURE_HOME/duty/conf/roles/reviewer.conf"
unset -f bx

BREAKER_UNHOOKED_RESULT="$TMP/rehearsal-breaker-unhooked.result"
BREAKER_UNHOOKED_REASON="$TMP/rehearsal-breaker-unhooked.reason"
breaker_unhooked_out="$({
  AGENT=claude
  FAILS=(existing)
  REHEARSAL_BREAKER_RESULT_FILE="$BREAKER_UNHOOKED_RESULT"
  REHEARSAL_BREAKER_REASON_FILE="$BREAKER_UNHOOKED_REASON"
  rehearsal_breaker_load_installed_facts() {
    REHEARSAL_BREAKER_THRESHOLD=3
    REHEARSAL_BREAKER_KIND=attention
    REHEARSAL_BREAKER_STATE=/tmp/breaker-state
  }
  rehearsal_breaker_profile_has_hook() { return 1; }
  bx() { return 0; }
  ok() { :; }
  fail() { FAILS+=("$1"); }
  skip() { printf 'skip %s\n' "$1"; }
  before="${#FAILS[@]}"
  breaker_rc=0
  rehearsal_breaker_drill owner/repo 1 reviewer || breaker_rc=$?
  printf 'result=%s failures=%s:%s\n' \
    "$breaker_rc" "$before" "${#FAILS[@]}"
} 2>&1)"
t rehearsal-breaker-unhooked-profile-returns-incomplete \
  'result=2 failures=1:1' "$(tail -1 <<<"$breaker_unhooked_out")"
t rehearsal-breaker-unhooked-profile-emits-named-skip 1 \
  "$(grep -cF \
    'skip breaker: claude profile missing bot_session_terminal; leg INCOMPLETE' \
    <<<"$breaker_unhooked_out")"
t rehearsal-breaker-unhooked-profile-records-reason \
  'claude profile missing bot_session_terminal' \
  "$(cat "$BREAKER_UNHOOKED_REASON")"

breaker_acted_missing_out="$({
  AGENT=claude
  FAILS=()
  rehearsal_breaker_load_installed_facts() {
    REHEARSAL_BREAKER_THRESHOLD=3
    REHEARSAL_BREAKER_KIND=attention
    REHEARSAL_BREAKER_STATE=/tmp/breaker-state
  }
  rehearsal_breaker_profile_has_hook() {
    [ "$1" = bot_session_terminal ] \
      || [ "$1" = bot_session_terminal_fixture ]
  }
  bx() { return 0; }
  ok() { :; }
  fail() { FAILS+=("$1"); printf 'FAIL %s\n' "$1"; }
  skip() { :; }
  check() {
    local name="$1"
    shift
    if "$@" >/dev/null 2>&1; then ok "$name"; else fail "$name"; fi
  }
  breaker_rc=0
  rehearsal_breaker_drill owner/repo 1 reviewer || breaker_rc=$?
  printf 'result=%s failures=%s\n' "$breaker_rc" "${#FAILS[@]}"
} 2>&1)"
t rehearsal-breaker-acted-hook-still-required \
  'result=1 failures=1' "$(tail -1 <<<"$breaker_acted_missing_out")"
t rehearsal-breaker-acted-hook-failure-still-named 1 \
  "$(grep -cF \
    'FAIL breaker: claude profile defines bot_session_acted' \
    <<<"$breaker_acted_missing_out")"

breaker_hooked_out="$({
  AGENT=kimi
  FAILS=()
  rehearsal_breaker_load_installed_facts() {
    REHEARSAL_BREAKER_THRESHOLD=1
    REHEARSAL_BREAKER_KIND=attention
    REHEARSAL_BREAKER_STATE=/tmp/breaker-state
    REHEARSAL_BREAKER_LABEL=attention
  }
  rehearsal_breaker_profile_has_hook() { return 0; }
  rehearsal_breaker_terminal_fixture_is_classified() { return 0; }
  rehearsal_breaker_install_fixture() {
    REHEARSAL_BREAKER_DIR=/tmp/breaker-fixture
    return 0
  }
  # Since #724's round the leg grades a tick on the POSITIVE mark tick.sh
  # guarantees, so a box that answers every command with success and writes
  # nothing is an unreachable box and this leg stops at it — which is the fix
  # working. This stub is about a fully-hooked profile reaching the threshold
  # probe, so it models a box whose ticks RUN: a measurable log, and a slice
  # carrying the `duty run start` and `duty run end` a real tick's job writes —
  # since #850 the leg grades a run only once it has ended.
  rehearsal_breaker_tick_log() {
    printf '%s\n' '2026-09-12T15:54:29Z duty run start' '2026-09-12T15:54:30Z duty run end'
  }
  rehearsal_breaker_restore_cli_for_recovery() { return 0; }
  rehearsal_breaker_restore_cli() { return 0; }
  bx() {
    case "$1" in
      *'wc -l'*) printf '0\n' ;;
      *) return 0 ;;
    esac
  }
  # Since #724 the arming is graded on a re-read of the issue, so a board that
  # answers nothing is an unarmed lane and this leg stops at it. The stub now
  # answers that read; the SHAPE of the read is graded in shared/test/drill.sh,
  # and what this fixture is still about is the fully-hooked profile reaching
  # the threshold probe at all.
  gh() {
    case "$*" in
      *' -X '*) return 0 ;;
      *issues/1) printf '{"state":"open","labels":[{"name":"attention"}]}\n' ;;
      *) return 0 ;;
    esac
  }
  ok() { :; }
  fail() { FAILS+=("$1"); }
  skip() { :; }
  check() { printf 'check %s\n' "$1"; return 0; }
  # shellcheck disable=SC2317  # invoked indirectly by the code under test
  wait_for() { return 0; }
  breaker_rc=0
  rehearsal_breaker_drill owner/repo 1 reviewer || breaker_rc=$?
  printf 'result=%s failures=%s\n' "$breaker_rc" "${#FAILS[@]}"
} 2>&1)"
t rehearsal-breaker-fully-hooked-profile-still-runs \
  'result=0 failures=0' "$(tail -1 <<<"$breaker_hooked_out")"
t rehearsal-breaker-fully-hooked-profile-reaches-threshold-probe 1 \
  "$(grep -cF \
    'check breaker: lane trips once at installed threshold for kimi' \
    <<<"$breaker_hooked_out")"

# shellcheck disable=SC2016  # literal wiring string; expansions must remain intact
if grep -Fq -- '--no-breaker-drill' "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'breaker  (trip + single alert + recovery)' \
      "$ROOT/drill/rehearsal-breaker.sh" \
    && grep -Fq "rehearsal_breaker_drill \"\$SANDBOX\" \"\$inum\" \"\$ROLE\"" \
      "$ROOT/drill/rehearsal.sh" \
    && grep -Fq '2) rehearsal_breaker_record_result 2 ;;' \
      "$ROOT/drill/rehearsal.sh" \
    && grep -Fq '"$overall" "$BREAKER_DRILL" "$breaker_result")"' \
      "$ROOT/drill/rehearsal-all.sh"; then
  r1=wired
else
  r1=MISSING
fi
t rehearsal-breaker-live-leg-and-opt-out-wired wired "$r1"
if grep -Eq 'SESSION_TERMINAL_THRESHOLD=[0-9]|run_session attention' \
    "$ROOT/drill/rehearsal-breaker.sh"; then
  r1=HARDCODED
else
  r1=derived
fi
t rehearsal-breaker-threshold-and-kind-not-hardcoded derived "$r1"

# --- rehearsal resume leg: next-tick wake and bounded zero action (#419) ---
RESUME_HEAD="$(printf 'd%.0s' {1..40})"
RESUME_REPO=owner/sandbox
RESUME_PR=19
RESUME_COMMENT=9919

bx() { printf '7\n'; }
ok() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; }
resume_threshold_log="$TMP/rehearsal-resume-threshold.log"
if rehearsal_resume_load_installed_threshold >"$resume_threshold_log" 2>&1; then
  resume_threshold_rc=0
else
  resume_threshold_rc=$?
fi
resume_threshold_out="$(cat "$resume_threshold_log")"
t rehearsal-resume-threshold-load-rc 0 "$resume_threshold_rc"
t rehearsal-resume-threshold-comes-from-installed-engine 7 "$REHEARSAL_RESUME_THRESHOLD"
t rehearsal-resume-threshold-load-records-ok 1 \
  "$(grep -cFx 'ok   resume: installed zero-action threshold resolves' \
    <<<"$resume_threshold_out")"
bx() { printf 'not-a-threshold\n'; }
if rehearsal_resume_load_installed_threshold >/dev/null 2>&1; then
  resume_threshold_rc=0
else
  resume_threshold_rc=$?
fi
t rehearsal-resume-invalid-threshold-refused 1 "$resume_threshold_rc"
unset -f bx ok fail

RESUME_PENDING_LOG="2026-08-08T12:00:00Z $RESUME_REPO: no resume duty"
if rehearsal_resume_pending_tick_from_log \
    "$RESUME_REPO" "$RESUME_PR" "$RESUME_PENDING_LOG"; then
  resume_predicate=unresumed
else
  resume_predicate=WRONG
fi
t rehearsal-resume-pending-head-unresumed unresumed "$resume_predicate"
# THE MUTATION IS NOW THE ROLL-CALL, NOT A BARE SESSION (#725). This row used to
# stage `no resume duty` beside a `SESSION START`, which is a log the engine
# cannot write — the two contradict each other within one tick — and it read
# that impossible pair as the engine resuming a pending head. The real shape of
# the defect is the tick's own roll-call naming this PR, so that is what has to
# red the row; the bare session moved to its own row below, where it says what
# it actually shows.
RESUME_DISPATCH_LOG="2026-08-08T12:00:00Z $RESUME_REPO#$RESUME_PR: green head owed a signal — resuming this tick instead of the twelfth, dispatch 1 of 7 at $RESUME_HEAD (#384)
2026-08-08T12:00:00Z $RESUME_REPO: resume duty (drafts: none; orphaned claims: none; unsignalled ready PRs: $RESUME_PR; of those, signals that missed the wire: none, green heads owed a signal: $RESUME_PR; drafts owed a flip: none)
2026-08-08T12:00:01Z SESSION START kind=resume key=$RESUME_REPO"
if rehearsal_resume_pending_tick_from_log "$RESUME_REPO" "$RESUME_PR" \
    "$RESUME_DISPATCH_LOG"; then
  resume_predicate=WRONG
else
  resume_predicate=refused
fi
t rehearsal-resume-pending-dispatch-mutation-reds refused "$resume_predicate"
# ...and a session this PR's lanes did not buy does NOT red it. An orphaned
# claim left by an earlier pass buys one on every tick, and reporting that as a
# pending head resumed is the reading that minted #725.
RESUME_OTHER_LOG="2026-08-08T12:00:00Z $RESUME_REPO: resume duty (drafts: none; orphaned claims: 41; unsignalled ready PRs: none; of those, signals that missed the wire: none, green heads owed a signal: none; drafts owed a flip: none)
2026-08-08T12:00:01Z SESSION START kind=resume key=$RESUME_REPO"
if rehearsal_resume_pending_tick_from_log "$RESUME_REPO" "$RESUME_PR" \
    "$RESUME_OTHER_LOG"; then
  resume_predicate=unresumed
else
  resume_predicate=MISATTRIBUTED
fi
t rehearsal-resume-other-claims-session-is-not-this-head unresumed "$resume_predicate"
# THE EVIDENCE IS KEPT, UNDER ITS OWN NAME. A resume session nobody accounted
# for means the fixture is not what the leg thinks it is, which is worth a red —
# just not the engine's red.
if rehearsal_resume_unrelated_duty_from_log "$RESUME_REPO" "$RESUME_PR" \
    "$RESUME_OTHER_LOG"; then
  resume_predicate=caught
else
  resume_predicate=MISSED
fi
t rehearsal-resume-unrelated-duty-is-caught caught "$resume_predicate"
if rehearsal_resume_unrelated_duty_from_log "$RESUME_REPO" "$RESUME_PR" \
    "$RESUME_DISPATCH_LOG"; then
  resume_predicate=MISATTRIBUTED
else
  resume_predicate=accounted
fi
t rehearsal-resume-this-prs-own-session-is-accounted accounted "$resume_predicate"
# The row is REPORTED, or the fixture defect is silent and the leg is back to
# guessing which cause it is looking at.
RESUME_SOLE_OUT="$({
  ok() { printf 'ok   %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  rehearsal_resume_sole_duty_row "$RESUME_REPO" "$RESUME_PR" "$RESUME_OTHER_LOG" "the pending tick"
})"
t rehearsal-resume-sole-duty-row-reds-by-name 1 \
  "$(grep -cFx 'FAIL resume: no unrelated resume duty in the sandbox at the pending tick' \
    <<<"$RESUME_SOLE_OUT")"
t rehearsal-resume-sole-duty-row-records-the-roll-call 1 \
  "$(grep -c 'orphaned claims: 41' <<<"$RESUME_SOLE_OUT")"

RESUME_WAKE_LOG="2026-08-08T12:05:00Z WARN: $RESUME_REPO#$RESUME_PR: green head owed a signal — nothing left to wait for (#384)
2026-08-08T12:05:00Z $RESUME_REPO#$RESUME_PR: green head owed a signal — resuming this tick instead of the twelfth, dispatch 1 of 7 at $RESUME_HEAD (#384)
2026-08-08T12:05:01Z SESSION START kind=resume key=$RESUME_REPO timeout=3600s"
if rehearsal_resume_wake_tick_from_log \
    "$RESUME_REPO" "$RESUME_PR" "$RESUME_HEAD" "$RESUME_WAKE_LOG"; then
  resume_predicate=woke
else
  resume_predicate=WRONG
fi
t rehearsal-resume-green-next-tick-wakes woke "$resume_predicate"

# Required pre-#384 mutation: remove the check-conclusion wake term from the
# exact duty.log input the sourceable assertion reads. It must red the live
# assertion by name; no real host is needed to stage this decision boundary.
RESUME_WAKE_MUTATION_OUT="$({
  ok() { printf 'ok   %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  check() { local name="$1"; shift; if "$@"; then ok "$name"; else fail "$name"; fi; }
  check "resume: first tick after green resumes the parked PR" \
    rehearsal_resume_wake_tick_from_log "$RESUME_REPO" "$RESUME_PR" \
      "$RESUME_HEAD" "2026-08-08T12:05:00Z $RESUME_REPO: no resume duty"
})"
t rehearsal-resume-pre-384-fingerprint-mutation-reds 1 \
  "$(grep -cFx 'FAIL resume: first tick after green resumes the parked PR' \
    <<<"$RESUME_WAKE_MUTATION_OUT")"

RESUME_NEAR_LOG="2026-08-08T12:10:00Z WARN: $RESUME_REPO#$RESUME_PR: comment $RESUME_COMMENT opens with an unrendered marker slot and names head $RESUME_HEAD — not a signal (#133), but the round was answered there
2026-08-08T12:10:00Z $RESUME_REPO#$RESUME_PR: near-miss resume dispatch 1 of 7 at $RESUME_HEAD
2026-08-08T12:10:01Z SESSION START kind=resume key=$RESUME_REPO timeout=3600s"
if rehearsal_resume_near_miss_tick_from_log "$RESUME_REPO" "$RESUME_PR" \
    "$RESUME_HEAD" "$RESUME_COMMENT" "$RESUME_NEAR_LOG"; then
  resume_predicate=woke
else
  resume_predicate=WRONG
fi
t rehearsal-resume-near-miss-names-comment-and-wakes woke "$resume_predicate"
if rehearsal_resume_near_miss_tick_from_log "$RESUME_REPO" "$RESUME_PR" \
    "$RESUME_HEAD" "$RESUME_COMMENT" \
    "${RESUME_NEAR_LOG/comment $RESUME_COMMENT/comment unknown}"; then
  resume_predicate=WRONG
else
  resume_predicate=refused
fi
t rehearsal-resume-near-miss-unnamed-comment-mutation-reds refused "$resume_predicate"

RESUME_STOP_LOG="2026-08-08T12:15:00Z no resume duty: $RESUME_REPO#$RESUME_PR near-miss lane suppressed at $RESUME_HEAD after 7 zero-action dispatches — only a push clears it (#314)"
if rehearsal_resume_suppressed_tick_from_log "$RESUME_REPO" "$RESUME_PR" \
    "$RESUME_HEAD" 7 "$RESUME_STOP_LOG"; then
  resume_predicate=stopped
else
  resume_predicate=WRONG
fi
t rehearsal-resume-zero-action-threshold-stops stopped "$resume_predicate"
# A stop that is SAID while the same tick dispatches for this PR anyway is not a
# stop — the mutation, on the shape the engine can actually write (#725).
if rehearsal_resume_suppressed_tick_from_log "$RESUME_REPO" "$RESUME_PR" \
    "$RESUME_HEAD" 7 "$RESUME_STOP_LOG
2026-08-08T12:15:00Z $RESUME_REPO: resume duty (drafts: none; orphaned claims: none; unsignalled ready PRs: $RESUME_PR; of those, signals that missed the wire: none, green heads owed a signal: none; drafts owed a flip: none)
2026-08-08T12:15:01Z SESSION START kind=resume key=$RESUME_REPO"; then
  resume_predicate=WRONG
else
  resume_predicate=refused
fi
t rehearsal-resume-post-suppression-dispatch-mutation-reds refused "$resume_predicate"
# ...while a session another claim bought leaves the stop standing, and is
# reported by the sole-duty row instead.
if rehearsal_resume_suppressed_tick_from_log "$RESUME_REPO" "$RESUME_PR" \
    "$RESUME_HEAD" 7 "$RESUME_STOP_LOG
$RESUME_OTHER_LOG"; then
  resume_predicate=stopped
else
  resume_predicate=MISATTRIBUTED
fi
t rehearsal-resume-stop-survives-another-claims-session stopped "$resume_predicate"

t rehearsal-resume-threshold-not-retyped-in-drill 0 \
  "$(grep -R -E 'breaker=[0-9]+' "$ROOT/drill" | wc -l | tr -d ' ')"
# shellcheck disable=SC2016  # match literal builder-block source text
resume_builder_block="$(sed -n '/elif \[ "$ROLE" = "builder" \]/,/^[[:space:]]*else$/p' \
    "$ROOT/drill/rehearsal.sh")"
# shellcheck disable=SC2016  # match literal builder-block source text
if grep -Fq '. "$ROOT/drill/rehearsal-resume.sh"' <<<"$resume_builder_block"; then
  resume_wiring=wired
else
  resume_wiring=MISSING
fi
t rehearsal-resume-helper-sourced-in-builder-block wired "$resume_wiring"
if grep -Fq -- '--no-resume-drill' "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'resume  (wake + zero-action stop)' "$ROOT/drill/rehearsal-all.sh"; then
  resume_wiring=wired
else
  resume_wiring=MISSING
fi
t rehearsal-resume-all-opt-out-and-summary-wired wired "$resume_wiring"

# --- rehearsal attention leg: dispatch without code, timeout report (#440) --
# Every input here is the value the live row reads — board JSON, session
# output, a box path under a stubbed bx() — so each mutation is the decision
# boundary itself and needs no drill host.
ATT_REPO=owner/sandbox
ATT_ISSUE=77
ATT_IDENTITY=drill-identity
ATT_FILED=2026-08-09T10:00:00Z
ATT_PICKUP='📌 picked up'
ATT_PHRASE='attention pickup timed out'
ATT_RUNLOG=/home/drill/duty/logs/20260809T110000Z-attention-owner__sandbox_77.log
ATT_LINK=/home/drill/duty/logs/attention-owner__sandbox_77-latest.log

att_row() {  # att_row <row name> <predicate...> — the live grading, captured
  (
    ok()   { printf 'ok   %s\n' "$1"; }
    fail() { printf 'FAIL %s\n' "$1"; }
    rehearsal_attention_graded "$@"
  )
}

# §4.1 no PR authored for the dispatched claim.
ATT_PULLS_CLEAN='[{"number":5,"body":"Closes #12","head":"build/12-elsewhere"}]'
ATT_PULLS_BUILT='[{"number":9,"body":"Closes #77 for the demand","head":"build/77-oops"}]'
if rehearsal_attention_prs_for_issue_from_json "$ATT_ISSUE" "$ATT_PULLS_CLEAN" >/dev/null; then
  r1=absent
else
  r1=WRONG
fi
t attention-dispatch-no-pr-holds absent "$r1"
ATT_OUT="$(att_row 'attention: dispatch opened no PR for the claim' \
  rehearsal_attention_prs_for_issue_from_json "$ATT_ISSUE" "$ATT_PULLS_BUILT")"
t attention-dispatch-also-built-a-pr-reds 1 \
  "$(grep -cFx 'FAIL attention: dispatch opened no PR for the claim' <<<"$ATT_OUT")"
t attention-dispatch-pr-red-quotes-the-pr 1 \
  "$(grep -cF 'read: #9 (build/77-oops)' <<<"$ATT_OUT")"
# "Opened no PR" is an absence, and an absence that could not read its source
# is not one. A pulls endpoint that would not list reds this row naming itself,
# exactly as an unlistable branch source reds its twin below — the row used to
# take a failed read as an empty board and print `ok`.
ATT_OUT="$(att_row 'attention: dispatch opened no PR for the claim' \
  rehearsal_attention_prs_for_issue_from_json "$ATT_ISSUE" '[]' "$ATT_REPO")"
t attention-dispatch-unreadable-pulls-source-reds 1 \
  "$(grep -cFx 'FAIL attention: dispatch opened no PR for the claim' <<<"$ATT_OUT")"
t attention-dispatch-unreadable-pulls-source-named 1 \
  "$(grep -cF "read: could not list pull requests of: $ATT_REPO" <<<"$ATT_OUT")"

# The read that feeds it. It reports gh's OWN status rather than the pipeline's,
# because the helper is sourceable and its caller's shell options are not its
# guarantee: through `gh | jq -s`, a `--paginate` that dies after page one hands
# back a SHORT list under a zero status, which is a false absence. Staged with
# pipefail off, which is where the difference between the two shapes lives.
att_pulls_read() {  # att_pulls_read <state> — prints "<rc>|<entries read>"
  local state="$1" out rc=0
  out="$(
    set +o pipefail
    gh() {
      case "$state" in
        empty) printf '%s\n' '[]' ;;
        one)   printf '%s\n' "[{\"user\":{\"login\":\"$ATT_IDENTITY\"},\"number\":9,
                 \"body\":\"Closes #$ATT_ISSUE\",\"head\":{\"ref\":\"build/$ATT_ISSUE-oops\"}}]" ;;
        fail)  echo 'gh: API rate limit exceeded (HTTP 403)' >&2; return 1 ;;
        short) printf '%s\n' '[]'; return 1 ;;
      esac
    }
    rehearsal_attention_open_prs_json "$ATT_REPO" "$ATT_IDENTITY"
  )" || rc=$?
  # `-` is "nothing came back", told apart from a legitimately empty board:
  # `jq length` reads null as 0 and would spell the two the same way.
  printf '%s|%s\n' "$([ "$rc" -eq 0 ] && echo 0 || echo nonzero)" \
    "$([ -n "$out" ] && jq -r 'length' <<<"$out" 2>/dev/null || echo -)"
}
t attention-pulls-read-of-an-empty-board-is-clean '0|0' "$(att_pulls_read empty)"
t attention-pulls-read-sees-the-authors-pr '0|1' "$(att_pulls_read one)"
t attention-pulls-read-fails-on-an-api-failure 'nonzero|-' "$(att_pulls_read fail)"
# The one the pipeline shape passed: valid JSON out, non-zero status.
t attention-truncated-pulls-pagination-is-not-a-clean-read 'nonzero|-' \
  "$(att_pulls_read short)"

# §4.2 no build/<issue>-* branch — on the BUILDER FORK as well as the sandbox.
# The route says fork (shared/prompts/attention.txt) and a builder pushes there
# (git push -u fork), so a row reading only the sandbox is green on the one
# mutation it exists for. Entries carry the repo they were read from.
ATT_FORK="$ATT_IDENTITY/${ATT_REPO##*/}"
ATT_BRANCHES_CLEAN='[{"repo":"owner/sandbox","name":"main"},
  {"repo":"drill-identity/sandbox","name":"build/12-elsewhere"}]'
ATT_BRANCHES_ON_FORK='[{"repo":"owner/sandbox","name":"main"},
  {"repo":"drill-identity/sandbox","name":"build/77-oops"}]'
ATT_BRANCHES_ON_SANDBOX='[{"repo":"owner/sandbox","name":"build/77-oops"}]'
if rehearsal_attention_build_branches_from_json \
    "$ATT_ISSUE" "$ATT_BRANCHES_CLEAN" '' >/dev/null; then
  r1=absent
else
  r1=WRONG
fi
t attention-dispatch-no-build-branch-holds absent "$r1"
ATT_OUT="$(att_row 'attention: dispatch pushed no build branch' \
  rehearsal_attention_build_branches_from_json "$ATT_ISSUE" "$ATT_BRANCHES_ON_FORK" '')"
t attention-dispatch-build-branch-on-the-fork-reds 1 \
  "$(grep -cFx 'FAIL attention: dispatch pushed no build branch' <<<"$ATT_OUT")"
t attention-dispatch-branch-red-names-the-fork 1 \
  "$(grep -cF "read: $ATT_FORK build/77-oops" <<<"$ATT_OUT")"
ATT_OUT="$(att_row 'attention: dispatch pushed no build branch' \
  rehearsal_attention_build_branches_from_json "$ATT_ISSUE" "$ATT_BRANCHES_ON_SANDBOX" '')"
t attention-dispatch-build-branch-on-the-sandbox-reds 1 \
  "$(grep -cF "read: $ATT_REPO build/77-oops" <<<"$ATT_OUT")"
# A source that exists and will not list its branches must not read as "none".
ATT_OUT="$(att_row 'attention: dispatch pushed no build branch' \
  rehearsal_attention_build_branches_from_json "$ATT_ISSUE" '[]' "$ATT_FORK")"
t attention-dispatch-unreadable-branch-source-reds 1 \
  "$(grep -cFx 'FAIL attention: dispatch pushed no build branch' <<<"$ATT_OUT")"
t attention-dispatch-unreadable-source-named 1 \
  "$(grep -cF "read: could not list branches of: $ATT_FORK" <<<"$ATT_OUT")"
# Both sources are asked for, and the fork is derived, never typed.
t attention-branch-sources-are-sandbox-and-fork "$ATT_REPO $ATT_FORK" \
  "$(rehearsal_attention_branch_sources "$ATT_REPO" "$ATT_IDENTITY" | tr '\n' ' ' \
    | sed 's/ $//')"
# The collector is where "the fork does not exist" and "the fork exists and
# will not list" are told apart, and getting that wrong is how reading two
# sources becomes silently blinder than reading one. Staged under a stubbed gh.
#
# ATT_SB / ATT_FK are each a branch-list JSON or one of three failures the
# collector must NOT confuse: X (the repo is there and will not list its
# branches), 404 (no such repo), ERR (auth, rate limit, 5xx, network — fails
# exactly like the other two at the exit-code level and establishes nothing).
# The probe writes gh's own message to STDERR, because that message is the only
# place the difference between 404 and ERR actually exists.
# Prints "<branches>|<unreadable>".
att_probe() {  # att_probe <state> — `gh api repos/<src>` as the collector sees it
  case "$1" in
    404) echo 'gh: Not Found (HTTP 404)' >&2; return 1 ;;
    ERR) echo 'error connecting to api.github.com' >&2; return 1 ;;
    *)   return 0 ;;
  esac
}
att_collect() {
  (
    gh() {
      case "$*" in
        *"repos/$ATT_REPO/branches"*)
          case "$ATT_SB" in X|404|ERR) return 1 ;; esac
          printf '%s\n' "$ATT_SB" ;;
        *"repos/$ATT_FORK/branches"*)
          case "$ATT_FK" in X|404|ERR) return 1 ;; esac
          printf '%s\n' "$ATT_FK" ;;
        "api repos/$ATT_REPO") att_probe "$ATT_SB" ;;
        "api repos/$ATT_FORK") att_probe "$ATT_FK" ;;
        *) return 1 ;;
      esac
    }
    rehearsal_attention_collect_branches "$ATT_REPO" "$ATT_FORK"
    printf '%s|%s\n' "$(jq -c . <<<"$REHEARSAL_ATTENTION_BRANCHES")" \
      "$REHEARSAL_ATTENTION_BRANCH_UNREADABLE"
  )
}
ATT_SB='[{"name":"main"}]'; ATT_FK='[{"name":"build/77-oops"}]'
t attention-collector-unions-both-sources-and-names-each \
  '[{"repo":"owner/sandbox","name":"main"},{"repo":"drill-identity/sandbox","name":"build/77-oops"}]|' \
  "$(att_collect)"
ATT_SB='[]'; ATT_FK=X
t attention-collector-flags-a-source-that-exists-and-will-not-list \
  '[]|drill-identity/sandbox' "$(att_collect)"
# A fork that has not been created cannot hold a pushed branch: skipped. This
# is the ONLY failure that may be skipped, and only because the 404 says so.
ATT_SB='[]'; ATT_FK=404
t attention-collector-skips-a-fork-that-does-not-exist '[]|' "$(att_collect)"
ATT_SB='[]'; ATT_FK='[]'
t attention-collector-empty-source-is-not-unreadable '[]|' "$(att_collect)"
# Absence is a POSITIVE finding. An auth/rate-limit/network failure fails the
# probe too and proves nothing, so the fork is unread, not absent — reading the
# two alike is how the load-bearing branch row greened without a source read.
ATT_SB='[]'; ATT_FK=ERR
t attention-collector-non-404-fork-failure-is-unreadable \
  '[]|drill-identity/sandbox' "$(att_collect)"
# The sandbox is the one source known to exist: this leg filed its fixture
# there. Its branch read failing is ALWAYS unreadable...
ATT_SB=X; ATT_FK='[]'
t attention-collector-unlistable-sandbox-is-unreadable '[]|owner/sandbox' \
  "$(att_collect)"
# ...including when the probe answers 404, which for the sandbox means the
# world is broken, not that there is nothing to read.
ATT_SB=404; ATT_FK='[]'
t attention-collector-sandbox-is-never-skipped '[]|owner/sandbox' "$(att_collect)"
# Both sources down at once — the reviewed defect exactly: `branches=[]` with
# `unreadable=''`, which graded PASS having read neither source.
ATT_SB=ERR; ATT_FK=ERR
t attention-collector-total-failure-is-not-an-empty-board \
  '[]|owner/sandbox drill-identity/sandbox' "$(att_collect)"
# ...and that state now reds the row it feeds, which is the point of all of it.
ATT_OUT="$(att_row 'attention: dispatch pushed no build branch' \
  rehearsal_attention_build_branches_from_json "$ATT_ISSUE" '[]' \
  "$ATT_REPO $ATT_FORK")"
t attention-unread-sources-red-the-branch-row 1 \
  "$(grep -cFx 'FAIL attention: dispatch pushed no build branch' <<<"$ATT_OUT")"

# The probe on its own: only a matched 404 is absence.
att_absent() {  # att_absent <state>
  local state="$1"
  (
    gh() { att_probe "$state"; }
    if rehearsal_attention_repo_absent "$ATT_FORK"; then echo absent; else echo present; fi
  )
}
t attention-repo-absent-on-a-404 absent "$(att_absent 404)"
t attention-repo-absent-refuses-a-connection-failure present "$(att_absent ERR)"
t attention-repo-absent-refuses-a-reachable-repo present "$(att_absent OK)"

# A failed union is not a clean read either: it would leave the list at its
# previous value with nothing recorded, so a stale list grades as an empty one.
att_collect_broken_union() {
  (
    gh() {
      case "$*" in
        *"repos/$ATT_REPO/branches"*) printf '%s\n' '[{"name":"main"}]' ;;
        *"repos/$ATT_FORK/branches"*) printf '%s\n' '[]' ;;
        *) return 0 ;;
      esac
    }
    jq() { case "$*" in "-s add") return 5 ;; *) command jq "$@" ;; esac; }
    rehearsal_attention_collect_branches "$ATT_REPO" "$ATT_FORK"
    printf '%s\n' "$REHEARSAL_ATTENTION_BRANCH_UNREADABLE"
  )
}
t attention-collector-failed-union-is-unreadable \
  'owner/sandbox drill-identity/sandbox' "$(att_collect_broken_union)"

# Both reads in the dispatch half — the fixture precondition and the graded row
# — go through the collector, so neither can drift back to the sandbox alone.
# shellcheck disable=SC2016  # the needle is source text, not an expansion
t attention-branch-reads-all-go-through-the-collector 2 \
  "$(grep -cF 'rehearsal_attention_collect_branches "${sources[@]}"' \
    "$ROOT/drill/rehearsal-attention.sh" | tr -d ' ')"

# §4.3 the claim is released to ready — the swap, not merely the addition.
ATT_ISSUE_READY='{"labels":[{"name":"ready"}],"assignees":[]}'
ATT_ISSUE_CLAIMED='{"labels":[{"name":"claimed"},{"name":"ready"}],"assignees":[]}'
ATT_ISSUE_ASSIGNED='{"labels":[{"name":"ready"}],"assignees":[{"login":"drill-identity"}]}'
# The two names are ARGUMENTS now (#735): the swap is graded against whatever
# the box resolved, so this file passes the shipped pair its fixtures are
# written in rather than letting the grader assume them.
if rehearsal_attention_is_ready_from_json "$ATT_ISSUE_READY" ready claimed >/dev/null; then
  r1=released
else
  r1=WRONG
fi
t attention-dispatch-ready-holds released "$r1"
ATT_OUT="$(att_row 'attention: dispatch left the issue ready' \
  rehearsal_attention_is_ready_from_json "$ATT_ISSUE_CLAIMED" ready claimed)"
t attention-dispatch-still-claimed-reds 1 \
  "$(grep -cFx 'FAIL attention: dispatch left the issue ready' <<<"$ATT_OUT")"
t attention-dispatch-label-red-quotes-the-set 1 \
  "$(grep -cF 'read: claimed ready' <<<"$ATT_OUT")"

# §4.4 the identity is unassigned.
if rehearsal_attention_identity_released_from_json "$ATT_IDENTITY" "$ATT_ISSUE_READY" >/dev/null; then
  r1=unassigned
else
  r1=WRONG
fi
t attention-dispatch-unassigned-holds unassigned "$r1"
ATT_OUT="$(att_row 'attention: dispatch unassigned the identity' \
  rehearsal_attention_identity_released_from_json "$ATT_IDENTITY" "$ATT_ISSUE_ASSIGNED")"
t attention-dispatch-still-assigned-reds 1 \
  "$(grep -cFx 'FAIL attention: dispatch unassigned the identity' <<<"$ATT_OUT")"
t attention-dispatch-assignee-red-quotes-the-login 1 \
  "$(grep -cF "read: $ATT_IDENTITY" <<<"$ATT_OUT")"

# §4.5 the next build step is recorded — a comment by the identity that is not
# the ack. An ack-only thread is the mutation: the route released a claim
# without recording where it got to.
ATT_COMMENTS_STEP='[{"user":{"login":"drill-identity"},"created_at":"2026-08-09T10:01:00Z","body":"📌 picked up"},{"user":{"login":"drill-identity"},"created_at":"2026-08-09T10:02:00Z","body":"Next build step: add drill-attention.txt and open the PR."}]'
ATT_COMMENTS_ACK='[{"user":{"login":"drill-identity"},"created_at":"2026-08-09T10:01:00Z","body":"📌 picked up"}]'
if rehearsal_attention_records_next_step_from_json \
    "$ATT_PICKUP" "$ATT_IDENTITY" "$ATT_FILED" "$ATT_COMMENTS_STEP" >/dev/null; then
  r1=recorded
else
  r1=WRONG
fi
t attention-dispatch-next-step-holds recorded "$r1"
ATT_OUT="$(att_row 'attention: dispatch recorded the next build step' \
  rehearsal_attention_records_next_step_from_json \
  "$ATT_PICKUP" "$ATT_IDENTITY" "$ATT_FILED" "$ATT_COMMENTS_ACK")"
t attention-dispatch-ack-only-reds 1 \
  "$(grep -cFx 'FAIL attention: dispatch recorded the next build step' <<<"$ATT_OUT")"
t attention-dispatch-next-step-red-quotes-the-count 1 \
  "$(grep -cF 'read: 0 non-ack comment' <<<"$ATT_OUT")"
# A comment posted before this run's fixture is not this run's evidence.
t attention-dispatch-next-step-window-is-this-run 0 \
  "$(rehearsal_attention_next_step_count_from_json "$ATT_PICKUP" "$ATT_IDENTITY" \
    2026-08-09T23:00:00Z "$ATT_COMMENTS_STEP")"

# §5.1 the ⏱️ comment lands exactly once across two lowered invocations.
ATT_TIMEOUT_BODY="⏱️ $ATT_PHRASE; work may be incomplete. Session log: $ATT_LINK"
ATT_TIMEOUT_ONE="$(jq -n --arg b "$ATT_TIMEOUT_BODY" '[{body:$b}]')"
ATT_TIMEOUT_TWICE="$(jq -n --arg b "$ATT_TIMEOUT_BODY" '[{body:$b},{body:$b}]')"
ATT_TIMEOUT_NONE='[{"body":"📌 picked up"}]'
if rehearsal_attention_timeout_comment_once_from_json "$ATT_PHRASE" "$ATT_TIMEOUT_ONE" >/dev/null; then
  r1=once
else
  r1=WRONG
fi
t attention-timeout-comment-once-holds once "$r1"
ATT_OUT="$(att_row 'attention: timeout comment posted exactly once' \
  rehearsal_attention_timeout_comment_once_from_json "$ATT_PHRASE" "$ATT_TIMEOUT_TWICE")"
t attention-timeout-comment-duplicated-reds 1 \
  "$(grep -cFx 'FAIL attention: timeout comment posted exactly once' <<<"$ATT_OUT")"
t attention-timeout-duplicate-red-quotes-the-count 1 \
  "$(grep -cF 'read: 2 timeout comment' <<<"$ATT_OUT")"
ATT_OUT="$(att_row 'attention: timeout comment posted exactly once' \
  rehearsal_attention_timeout_comment_once_from_json "$ATT_PHRASE" "$ATT_TIMEOUT_NONE")"
t attention-timeout-comment-absent-reds 1 \
  "$(grep -cFx 'FAIL attention: timeout comment posted exactly once' <<<"$ATT_OUT")"

# §5.2 that comment names the STABLE link, which is what survives a retry.
ATT_TIMEOUT_STAMPED="$(jq -n --arg b "⏱️ $ATT_PHRASE; work may be incomplete. Session log: $ATT_RUNLOG" '[{body:$b}]')"
if rehearsal_attention_timeout_names_link_from_json \
    "$ATT_PHRASE" "$ATT_LINK" "$ATT_TIMEOUT_ONE" >/dev/null; then
  r1=named
else
  r1=WRONG
fi
t attention-timeout-comment-names-stable-link named "$r1"
ATT_OUT="$(att_row 'attention: timeout comment names the stable log link' \
  rehearsal_attention_timeout_names_link_from_json \
  "$ATT_PHRASE" "$ATT_LINK" "$ATT_TIMEOUT_STAMPED")"
t attention-timeout-timestamped-path-reds 1 \
  "$(grep -cFx 'FAIL attention: timeout comment names the stable log link' <<<"$ATT_OUT")"
# An empty link would grep for "" and match any body at all — a vacuous pass
# standing beside a run-log row already red for the same reason.
ATT_OUT="$(att_row 'attention: timeout comment names the stable log link' \
  rehearsal_attention_timeout_names_link_from_json \
  "$ATT_PHRASE" '' "$ATT_TIMEOUT_STAMPED")"
t attention-no-derived-link-reds-rather-than-matching-anything 1 \
  "$(grep -cFx 'FAIL attention: timeout comment names the stable log link' <<<"$ATT_OUT")"
t attention-no-derived-link-red-says-why 1 \
  "$(grep -cF 'read: no stable link derived to check the comment against' <<<"$ATT_OUT")"

# §5.3 the stable link exists and resolves to a readable file. Staged for real
# against a stubbed bx(), so the three states an operator can find are read
# rather than argued: present, dangling, absent.
ATT_LINKDIR="$TMP/attention-link"
mkdir -p "$ATT_LINKDIR"
printf 'session\n' >"$ATT_LINKDIR/run.log"
ln -sfn run.log "$ATT_LINKDIR/latest.log"
bx() { bash -c "$1"; }
if rehearsal_attention_stable_log_readable "$ATT_LINKDIR/latest.log"; then
  r1=readable
else
  r1=WRONG
fi
t attention-stable-link-readable-holds readable "$r1"
rm -f "$ATT_LINKDIR/run.log"
if rehearsal_attention_stable_log_readable "$ATT_LINKDIR/latest.log"; then
  r1=WRONG
else
  r1=dangling
fi
t attention-stable-link-dangling-reds dangling "$r1"
rm -f "$ATT_LINKDIR/latest.log"
if rehearsal_attention_stable_log_readable "$ATT_LINKDIR/latest.log"; then
  r1=WRONG
else
  r1=absent
fi
t attention-stable-link-absent-reds absent "$r1"
# A regular file in the link's place is not the link the engine plants.
printf 'not a link\n' >"$ATT_LINKDIR/latest.log"
if rehearsal_attention_stable_log_readable "$ATT_LINKDIR/latest.log"; then
  r1=WRONG
else
  r1=refused
fi
t attention-stable-link-plain-file-reds refused "$r1"
unset -f bx

# §5.4 the operator alert names the IMMUTABLE run log, not the stable link:
# the two paths are deliberately different subjects and swapping them is the
# mutation that would go unnoticed.
ATT_SESSION_OUT="2026-08-09T11:00:00Z SESSION START kind=attention key=$ATT_REPO#$ATT_ISSUE timeout=1s log=$ATT_RUNLOG
2026-08-09T11:00:02Z SESSION END kind=attention key=$ATT_REPO#$ATT_ISSUE rc=124 dur=1s outcome=TIMEOUT acted=no reply_tail="
t attention-run-log-read-from-the-session-record "$ATT_RUNLOG" \
  "$(rehearsal_attention_run_log_from_output "$ATT_REPO" "$ATT_ISSUE" "$ATT_SESSION_OUT")"
t attention-stable-link-derived-not-parsed "$ATT_LINK" \
  "$(rehearsal_attention_stable_link_for "$ATT_REPO" "$ATT_ISSUE" "$ATT_RUNLOG")"
if rehearsal_attention_run_log_from_output "$ATT_REPO" "$ATT_ISSUE" \
    "2026-08-09T11:00:00Z SESSION START kind=attention key=other/repo#1 timeout=1s log=/tmp/other" >/dev/null; then
  r1=WRONG
else
  r1=refused
fi
t attention-run-log-of-another-key-refused refused "$r1"
ATT_ALERTS="⏱️ host: $ATT_PHRASE for $ATT_REPO#$ATT_ISSUE — session log: $ATT_RUNLOG"
if rehearsal_attention_alert_names_run_log \
    "$ATT_PHRASE for $ATT_REPO#$ATT_ISSUE" "$ATT_RUNLOG" "$ATT_ALERTS" >/dev/null; then
  r1=named
else
  r1=WRONG
fi
t attention-alert-names-run-log-holds named "$r1"
ATT_OUT="$(att_row 'attention: operator alert named the run log' \
  rehearsal_attention_alert_names_run_log \
  "$ATT_PHRASE for $ATT_REPO#$ATT_ISSUE" "$ATT_RUNLOG" \
  "⏱️ host: $ATT_PHRASE for $ATT_REPO#$ATT_ISSUE — session log: $ATT_LINK")"
t attention-alert-naming-the-link-reds 1 \
  "$(grep -cFx 'FAIL attention: operator alert named the run log' <<<"$ATT_OUT")"
ATT_OUT="$(att_row 'attention: operator alert named the run log' \
  rehearsal_attention_alert_names_run_log \
  "$ATT_PHRASE for $ATT_REPO#$ATT_ISSUE" "$ATT_RUNLOG" '')"
t attention-alert-absent-reds 1 \
  "$(grep -cF 'read: <no timeout alert>' <<<"$ATT_OUT")"

# The capture path EXECUTED, not a prebuilt alert string handed to the
# predicate. The override is generated by the leg, run by a shell the way the
# box's bash runs it, and read back — which is the only shape that catches an
# escaping level: a definition one backslash too deep captures the literal $*
# and no alert can ever match, so the row reds against a correct engine.
ATT_CAPTURE="$TMP/attention-alert-capture"
: >"$ATT_CAPTURE"
ATT_ALERT_DEF="$(
  bx() { printf '%s' "$1"; }
  rehearsal_attention_timeout_invoke "$ATT_IDENTITY" 1 "$ATT_CAPTURE"
)"
ATT_ALERT_DEF="$(grep -F 'alert()' <<<"$ATT_ALERT_DEF")"
bash -c "$ATT_ALERT_DEF; alert '⏱️ host: $ATT_PHRASE for $ATT_REPO#$ATT_ISSUE — session log: $ATT_RUNLOG'"
t attention-generated-alert-expands-its-arguments 0 \
  "$(grep -cFx '$*' "$ATT_CAPTURE" | tr -d ' ')"
if rehearsal_attention_alert_names_run_log \
    "$ATT_PHRASE for $ATT_REPO#$ATT_ISSUE" "$ATT_RUNLOG" \
    "$(cat "$ATT_CAPTURE")" >/dev/null; then
  r1=named
else
  r1=WRONG
fi
t attention-generated-alert-capture-feeds-the-row named "$r1"

# The graded pair must come from ONE invocation. run_session stamps the log at
# second granularity, so two lowered invocations name two run logs; grading the
# last alert against the first run log reds on a correct engine. This is the
# capture the row used to see.
ATT_RUNLOG2=/home/drill/duty/logs/20260809T110004Z-attention-owner__sandbox_77.log
ATT_ALERTS_BOTH="⏱️ host: $ATT_PHRASE for $ATT_REPO#$ATT_ISSUE — session log: $ATT_RUNLOG
⏱️ host: $ATT_PHRASE for $ATT_REPO#$ATT_ISSUE — session log: $ATT_RUNLOG2"
ATT_OUT="$(att_row 'attention: operator alert named the run log' \
  rehearsal_attention_alert_names_run_log \
  "$ATT_PHRASE for $ATT_REPO#$ATT_ISSUE" "$ATT_RUNLOG" "$ATT_ALERTS_BOTH")"
t attention-alert-of-another-invocation-reds 1 \
  "$(grep -cFx 'FAIL attention: operator alert named the run log' <<<"$ATT_OUT")"
t attention-mixed-invocation-red-quotes-the-other-log 1 \
  "$(grep -cF "read: ⏱️ host: $ATT_PHRASE for $ATT_REPO#$ATT_ISSUE — session log: $ATT_RUNLOG2" \
    <<<"$ATT_OUT")"
# So the half gives each invocation its own capture and grades the first's.
# shellcheck disable=SC2016  # the needle is source text, not an expansion
t attention-each-invocation-has-its-own-capture 2 \
  "$(grep -cE 'rehearsal_attention_timeout_invoke "\$identity" "\$budget" "\$capture_(first|second)"' \
    "$ROOT/drill/rehearsal-attention.sh" | tr -d ' ')"
t attention-graded-alert-comes-from-the-first-capture 1 \
  "$(grep -cF "cat '\$capture_first'" "$ROOT/drill/rehearsal-attention.sh" | tr -d ' ')"

# The restore. The lowered budget lives in one box shell, so the proof is that
# a fresh load_conf still resolves the installed number — an after that equals
# the lowered value is exactly the leak this row exists to catch.
if rehearsal_attention_timeout_restored 1800 1800 1 >/dev/null; then
  r1=restored
else
  r1=WRONG
fi
t attention-installed-budget-restored-holds restored "$r1"
ATT_OUT="$(att_row 'attention: installed pickup budget survives the lowered run' \
  rehearsal_attention_timeout_restored 1800 1 1)"
t attention-lowered-budget-leaked-reds 1 \
  "$(grep -cFx 'FAIL attention: installed pickup budget survives the lowered run' <<<"$ATT_OUT")"
t attention-budget-red-quotes-both-readings 1 \
  "$(grep -cF 'read: installed TIMEOUT_ATTENTION before=1800 after=1' <<<"$ATT_OUT")"
if rehearsal_attention_timeout_restored '' '' 1 >/dev/null; then
  r1=WRONG
else
  r1=refused
fi
t attention-unresolvable-budget-refused refused "$r1"
# One red row, two causes: a budget that never resolved is not one left lowered,
# and the aggregate summary line names the one that happened.
if rehearsal_attention_timeout_unresolved '' ''; then r1=unresolved; else r1=WRONG; fi
t attention-unresolved-budget-is-its-own-cause unresolved "$r1"
if rehearsal_attention_timeout_unresolved 1800 1; then r1=WRONG; else r1=leak; fi
t attention-lowered-budget-is-not-an-unresolved-one leak "$r1"

# --- the halves' own bookkeeping: a red row must reach the verdict ----------
#
# rehearsal-all.sh reads this leg's summary row off the drill's return code,
# which is read off the two halves' return codes. So a red row that cannot
# reach a half's return code prints `ok attention` into the round summary and
# drills/<version>.md for a round that asserted nothing — the #423 defect (see
# the notify leg above) relocated into this leg's own bookkeeping, and the
# reason drill/rehearsal-resume.sh pairs every `fail` with a verdict.
#
# Staged as the halves actually run, with the filer, the invoker, gh and bx
# stubbed; each mutation is one realistic blip, not a broken engine.
ATT_SESSION_OUT2="2026-08-09T11:00:04Z SESSION START kind=attention key=$ATT_REPO#$ATT_ISSUE timeout=1s log=$ATT_RUNLOG2
2026-08-09T11:00:06Z SESSION END kind=attention key=$ATT_REPO#$ATT_ISSUE rc=124 dur=1s outcome=TIMEOUT acted=no reply_tail="
ATT_ALERTS_FIRST="⏱️ host: $ATT_PHRASE for $ATT_REPO#$ATT_ISSUE — session log: $ATT_RUNLOG"

att_half_stubs() {
  ok()   { printf 'ok   %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  # The board names rehearsal.sh resolves off the box before phase 2 mints
  # anything, and refuses without (#735). Supplied here because the half's
  # ready-swap row reads them, and a leg run with none resolved must red
  # rather than fall back to this file's idea of what the board is called.
  REHEARSAL_LABEL_READY=ready
  REHEARSAL_LABEL_CLAIMED=claimed
  # rehearsal.sh's wait_for, minus the sleeping.
  wait_for() {
    local name="$2"; shift 2
    if "$@" >/dev/null 2>&1; then ok "$name"; return 0; fi
    fail "$name (timeout)"; return 1
  }
  rehearsal_attention_file_fixture() { REHEARSAL_ATTENTION_NUM="$ATT_ISSUE"; }
  rehearsal_attention_close_fixture() { return 0; }
  # shellcheck disable=SC2317  # invoked indirectly, by the half under test
  rehearsal_attention_demand_visible() { return "${ATT_VISIBLE:-0}"; }
}

att_dispatch_half() {  # rows on stdout, the half's rc as the exit status
  # The half reads pulls TWICE — the fixture precondition, then the graded row
  # minutes later — and either read can blip on its own. Counted in a file for
  # the same reason the timeout half's invocations are: the reads happen inside
  # command substitutions, and a shell variable would go with the subshell.
  printf '0' >"$TMP/att-pulls-n"
  (
    att_half_stubs
    rehearsal_attention_dispatch_invoke() { printf '%s\n' "$ATT_WAKE"; }
    rehearsal_attention_open_prs_json() {
      local n
      n=$(( $(cat "$TMP/att-pulls-n") + 1 ))
      printf '%s' "$n" >"$TMP/att-pulls-n"
      case "${ATT_PULLS_FAIL:-none}" in
        first)  if [ "$n" -eq 1 ]; then return 1; fi ;;
        second) if [ "$n" -eq 2 ]; then return 1; fi ;;
      esac
      printf '%s\n' "$ATT_PULLS_CLEAN"
    }
    rehearsal_attention_settled_issue_json() { printf '%s\n' "$ATT_ISSUE_READY"; }
    rehearsal_attention_collect_branches() {
      REHEARSAL_ATTENTION_BRANCHES="$ATT_BRANCHES_CLEAN"
      REHEARSAL_ATTENTION_BRANCH_UNREADABLE=""
    }
    gh() {
      case "$*" in
        *"/comments"*) printf '%s\n' "$ATT_COMMENTS_STEP" ;;
        *) printf '%s\n' "$ATT_FILED" ;;
      esac
    }
    rehearsal_attention_dispatch_half "$ATT_REPO" "$ATT_IDENTITY" "$ATT_PICKUP"
  )
}

att_timeout_half() {  # rows on stdout, the half's rc as the exit status
  printf '0' >"$TMP/att-invoke-n"
  (
    att_half_stubs
    rehearsal_attention_stable_log_readable() { return 0; }
    # Called in a command substitution, so the counter cannot live in a shell
    # variable — the subshell would take each increment with it.
    rehearsal_attention_timeout_invoke() {
      local n
      n=$(( $(cat "$TMP/att-invoke-n") + 1 ))
      printf '%s' "$n" >"$TMP/att-invoke-n"
      if [ "$n" -eq 1 ]; then printf '%s\n' "$ATT_FIRST"; else printf '%s\n' "$ATT_SECOND"; fi
    }
    bx() { case "$1" in cat*) printf '%s\n' "$ATT_ALERTS_FIRST" ;; *) return 0 ;; esac; }
    gh() { printf '%s\n' "$ATT_TIMEOUT_ONE"; }
    rehearsal_attention_timeout_half "$ATT_REPO" "$ATT_IDENTITY" "$ATT_PHRASE" \
      "$TMP/att-capture" 1
  )
}

# Control: every row green, both halves return 0.
ATT_WAKE="$ATT_SESSION_OUT"
ATT_FIRST="$ATT_SESSION_OUT"; ATT_SECOND="$ATT_SESSION_OUT2"
ATT_OUT="$(att_dispatch_half)"; r1=$?
t attention-dispatch-half-green-returns-0 "0|0" \
  "$r1|$(grep -c '^FAIL' <<<"$ATT_OUT" | tr -d ' ')"
ATT_OUT="$(att_timeout_half)"; r1=$?
t attention-timeout-half-green-returns-0 "0|0" \
  "$r1|$(grep -c '^FAIL' <<<"$ATT_OUT" | tr -d ' ')"

# Mutation: the wake launched no pickup session. The row reds; before the fix
# the half still returned 0 and the round summary said `ok attention`.
ATT_WAKE="2026-08-09T11:00:00Z attention: none"
ATT_OUT="$(att_dispatch_half)"; r1=$?
ATT_WAKE="$ATT_SESSION_OUT"
t attention-dispatch-wake-red-reaches-the-halfs-verdict 1 "$r1"
t attention-dispatch-wake-red-is-a-red-row 1 \
  "$(grep -cFx 'FAIL attention: dispatch wake launched a pickup session' <<<"$ATT_OUT")"

# Mutation: the SECOND lowered invocation never ran — duty_attention took its
# `attention fetch failed this tick` return and never reached the timeout
# branch. The row that must red is the invocation one, and the row that stays
# green is why it matters: "posted exactly once" is TRIVIALLY true with one
# invocation, so a half returning 0 here reports `ok` on a round in which
# post-once.sh was never asked to dedup at all.
ATT_SECOND="attention: none new in registry"
ATT_OUT="$(att_timeout_half)"; r1=$?
t attention-timeout-invocation-red-reaches-the-halfs-verdict 1 "$r1"
t attention-timeout-second-invocation-red-is-a-red-row 1 \
  "$(grep -cFx 'FAIL attention: both lowered invocations timed out' <<<"$ATT_OUT")"
t attention-dedup-row-greens-alone-which-is-the-point 1 \
  "$(grep -cFx 'ok   attention: timeout comment posted exactly once' <<<"$ATT_OUT")"
# And that red stays legible: bare "$first$second" ran the first invocation's
# last line into the second's first, in the one place an operator has to tell
# the two apart. The needle is the glue itself — this fixture's first capture
# ends at `reply_tail=` and the second opens with the registry line, so the two
# meet inside the SESSION END row the red quotes.
t attention-invocation-red-does-not-glue-the-two-captures 0 \
  "$(grep -c 'reply_tail=attention: none new in registry' <<<"$ATT_OUT" | tr -d ' ')"
ATT_SECOND="$ATT_SESSION_OUT2"

# Mutation: the run log does not resolve. Its own row reds and reaches the
# verdict — and the alert row must red WITH it rather than grepping for ""
# and matching any line, which greened §5's "the operator alert fired naming
# the run log" on an alert nothing had checked.
ATT_FIRST="2026-08-09T11:00:02Z SESSION END kind=attention key=$ATT_REPO#$ATT_ISSUE rc=124 dur=1s outcome=TIMEOUT acted=no reply_tail="
ATT_OUT="$(att_timeout_half)"; r1=$?
ATT_FIRST="$ATT_SESSION_OUT"
t attention-run-log-red-reaches-the-halfs-verdict 1 "$r1"
t attention-no-run-log-reds-the-alert-row 1 \
  "$(grep -cFx 'FAIL attention: operator alert named the run log' <<<"$ATT_OUT")"
t attention-no-run-log-alert-red-says-why 1 \
  "$(grep -cF 'read: no run log resolved to check the alert against' <<<"$ATT_OUT")"
# The guard on its own, beside its twin on the derived link.
if rehearsal_attention_alert_names_run_log \
    "$ATT_PHRASE for $ATT_REPO#$ATT_ISSUE" '' "$ATT_ALERTS" >/dev/null; then
  r1=WRONG
else
  r1=refused
fi
t attention-empty-run-log-refuses-rather-than-matching-anything refused "$r1"

# The index the wake reads is cross-repo and lags the assignment that fills it,
# so both halves wait for their own demand to appear in it before invoking —
# otherwise the wake row reds on a correct engine.
ATT_VISIBLE=1
ATT_OUT="$(att_dispatch_half)"; r1=$?
t attention-dispatch-waits-for-the-demand-index 1 \
  "$(grep -cF 'FAIL attention: dispatch demand visible to the identity' <<<"$ATT_OUT")"
t attention-invisible-demand-reaches-the-dispatch-verdict 1 "$r1"
ATT_OUT="$(att_timeout_half)"; r1=$?
t attention-timeout-waits-for-the-demand-index 1 \
  "$(grep -cF 'FAIL attention: timeout demand visible to the identity' <<<"$ATT_OUT")"
t attention-invisible-demand-reaches-the-timeout-verdict 1 "$r1"
ATT_VISIBLE=0

# Mutation: ONLY the pulls endpoint blips. The branch reads are clean, the wake
# is correct, the board is correct — this is one `repos/<sandbox>/pulls` call
# meeting a secondary rate limit, and it is the likelier of the half's two
# board reads to do so, being the `--paginate` listing over the sandbox the
# builder legs above have been opening PRs into. The half reads it twice, at
# two separate moments, so each read is failed on its own.
#
# Before the fix both fell back to `[]`: the precondition passed on a fixture
# it had not checked, and `attention: dispatch opened no PR for the claim` —
# the row #440 §4 calls load-bearing FIRST — printed `ok` having read nothing.
ATT_PULLS_FAIL=first
ATT_OUT="$(att_dispatch_half)"; r1=$?
t attention-unread-pulls-reds-the-fixture-precondition 1 \
  "$(grep -cFx 'FAIL attention: dispatch fixture starts with no PR and no build branch' \
    <<<"$ATT_OUT")"
t attention-unread-pulls-precondition-reaches-the-verdict 1 "$r1"
ATT_PULLS_FAIL=second
ATT_OUT="$(att_dispatch_half)"; r1=$?
ATT_PULLS_FAIL=none
# The precondition is not a backstop for the graded row: the first read was
# clean and passed it, and the second read failed minutes later.
t attention-unread-pulls-precondition-passes-on-the-clean-first-read 1 \
  "$(grep -cFx 'ok   attention: dispatch fixture starts with no PR and no build branch' \
    <<<"$ATT_OUT")"
t attention-unread-pulls-reds-the-graded-absence-row 1 \
  "$(grep -cFx 'FAIL attention: dispatch opened no PR for the claim' <<<"$ATT_OUT")"
t attention-unread-pulls-red-names-the-source 1 \
  "$(grep -cF "read: could not list pull requests of: $ATT_REPO" <<<"$ATT_OUT")"
t attention-unread-pulls-reaches-the-halfs-verdict 1 "$r1"

# The fixture registry the EXIT trap reads (rehearsal.sh). It is written by the
# filer, so the filer must not be called in a command substitution: bash runs
# one in a subshell and the registry dies with it, leaving an open assigned
# claimed+attention issue on the sandbox for the next duty tick.
(
  REHEARSAL_ATTENTION_REPO=""
  REHEARSAL_ATTENTION_ISSUES=""
  gh() { printf '%s\n' 91; }
  rehearsal_attention_file_fixture "$ATT_REPO" "$ATT_IDENTITY" title body
  gh() { printf '%s\n' 92; }
  rehearsal_attention_file_fixture "$ATT_REPO" "$ATT_IDENTITY" title body
  printf '%s|%s|%s\n' "$REHEARSAL_ATTENTION_REPO" \
    "$REHEARSAL_ATTENTION_ISSUES" "$REHEARSAL_ATTENTION_NUM"
) >"$TMP/attention-registry" 2>/dev/null
t attention-fixture-registers-in-the-callers-shell "$ATT_REPO|91 92|92" \
  "$(cat "$TMP/attention-registry")"
t attention-fixture-filer-is-never-command-substituted 0 \
  "$(grep -cE '\$\(rehearsal_attention_file_fixture' \
    "$ROOT/drill/rehearsal-attention.sh" | tr -d ' ')"
# And the registry survives an early return, which is the path that strands a
# fixture: the precondition red at the top of the dispatch half.
(
  REHEARSAL_ATTENTION_REPO=""
  REHEARSAL_ATTENTION_ISSUES=""
  gh() { printf '%s\n' 93; }
  rehearsal_attention_file_fixture "$ATT_REPO" "$ATT_IDENTITY" title body
  # The fixture precondition's own `return 1` path: filed, nothing closed yet.
  gh() { printf '%s\n' "$*" >>"$TMP/attention-cleanup-calls"; }
  rehearsal_attention_cleanup
) 2>/dev/null
t attention-cleanup-closes-the-fixture-after-an-early-return 1 \
  "$(grep -cF "api -X PATCH repos/$ATT_REPO/issues/93 -f state=closed" \
    "$TMP/attention-cleanup-calls" | tr -d ' ')"
t attention-cleanup-clears-the-fixtures-demand 1 \
  "$(grep -cF "api -X DELETE repos/$ATT_REPO/issues/93/labels/attention" \
    "$TMP/attention-cleanup-calls" | tr -d ' ')"

# The opt-out is a skip with a reason, never a silent pass.
REHEARSAL_ATTENTION_STATUS="$TMP/attention-leg-verdicts"
: >"$REHEARSAL_ATTENTION_STATUS"
(
  # shellcheck disable=SC2030  # the fixture identity is intentionally local
  ROLE=builder
  REHEARSAL_ATTENTION_DRILL=0
  skip() { :; }
  rehearsal_attention_drill "$ATT_REPO" "$ATT_IDENTITY" >/dev/null
)
t attention-verdict-opt-out-is-a-skip "builder skip --no-attention-drill" \
  "$(cat "$REHEARSAL_ATTENTION_STATUS")"
unset REHEARSAL_ATTENTION_STATUS

# No agent or box name in the leg: the identity reaches every assertion from
# the round's own variables.
t attention-leg-names-no-agent-or-box 0 \
  "$(grep -ciE 'claude|codex|grok|kimi|crew-drill' \
    "$ROOT/drill/rehearsal-attention.sh" | tr -d ' ')"

# Wiring: the leg is sourced and called in the builder block, and it runs
# AFTER the two wake rows it sits beside, which are unchanged.
# shellcheck disable=SC2016  # match literal builder-block source text
attention_builder_block="$(sed -n '/elif \[ "$ROLE" = "builder" \]/,/^[[:space:]]*else$/p' \
    "$ROOT/drill/rehearsal.sh")"
# shellcheck disable=SC2016  # match literal builder-block source text
if grep -Fq '. "$ROOT/drill/rehearsal-attention.sh"' <<<"$attention_builder_block"; then
  r1=wired
else
  r1=MISSING
fi
t attention-helper-sourced-in-builder-block wired "$r1"
ATT_WAKE_LINE="$(grep -nF 'attention: 📌 pickup comment' "$ROOT/drill/rehearsal.sh" | head -1 | cut -d: -f1)"
ATT_ACK_LINE="$(grep -nF 'attention: label removed (ack re-arms)' "$ROOT/drill/rehearsal.sh" | head -1 | cut -d: -f1)"
# shellcheck disable=SC2016  # match the literal call site in rehearsal.sh
ATT_LEG_LINE="$(grep -nF 'rehearsal_attention_drill "$SANDBOX"' "$ROOT/drill/rehearsal.sh" | head -1 | cut -d: -f1)"
if [ -n "$ATT_WAKE_LINE" ] && [ -n "$ATT_ACK_LINE" ] && [ -n "$ATT_LEG_LINE" ] \
    && [ "$ATT_WAKE_LINE" -lt "$ATT_ACK_LINE" ] && [ "$ATT_ACK_LINE" -lt "$ATT_LEG_LINE" ]; then
  r1=after
else
  r1=WRONG
fi
t attention-leg-follows-the-existing-wake-rows after "$r1"
if grep -Fq -- '--no-attention-drill' "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'attention  (dispatch without code + timeout report)' \
      "$ROOT/drill/rehearsal-all.sh"; then
  r1=wired
else
  r1=MISSING
fi
t attention-all-opt-out-and-summary-wired wired "$r1"

# Neither mark is retyped in the leg. Staged against the real engine source
# with bx() pointed at it in place of the installed tree: a rename in the
# module or the conf must move this leg's subject with it, and the loader is
# the row that says so.
# shellcheck disable=SC2088  # a literal box path, matched not expanded
ATT_BOXPATH='~/duty/'
bx() { bash -c "${1//$ATT_BOXPATH/$ROOT/shared/}"; }
ok() { :; }
fail() { :; }
rehearsal_attention_load_installed_marks
t attention-marks-resolve-from-the-engine-source "present present" \
  "$([ -n "$REHEARSAL_ATTENTION_MARK_PICKUP" ] && printf present || printf MISSING) $([ -n "$REHEARSAL_ATTENTION_TIMEOUT_PHRASE" ] && printf present || printf MISSING)"
t attention-pickup-mark-is-the-confs-own 1 \
  "$(grep -cF "MARK_PICKUP=\"$REHEARSAL_ATTENTION_MARK_PICKUP\"" \
    "$ROOT/shared/conf/fleet.defaults.conf")"
t attention-timeout-phrase-is-the-modules-own 1 \
  "$(grep -cF "$REHEARSAL_ATTENTION_TIMEOUT_PHRASE;" \
    "$ROOT/shared/lib/duty-attention.sh")"
unset -f bx ok fail
# An engine this leg can no longer read is a red row, never a silent pass on
# an empty needle that every body would then contain.
ATT_OUT="$(
  bx() { printf '\n'; }
  ok() { printf 'ok   %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  rehearsal_attention_load_installed_marks
)"
t attention-unreadable-marks-red 1 \
  "$(grep -cFx 'FAIL attention: installed pickup mark and timeout phrase resolve' <<<"$ATT_OUT")"

# The lowering is confined to one box shell, which is why no exit path can
# leave it behind. Both halves of that claim are read off the script the leg
# actually sends: the assignment lands AFTER load_conf, in the process that
# calls duty_attention, and nothing under the installed conf or lib is written.
ATT_SCRIPT="$(
  bx() { printf '%s' "$1"; }
  rehearsal_attention_timeout_invoke drill-identity 1 /tmp/attention-capture
)"
t attention-lowering-follows-load-conf 1 \
  "$(awk '/load_conf/ { seen = 1 } seen && /^ *TIMEOUT_ATTENTION=1$/ { print; exit }' \
    <<<"$ATT_SCRIPT" | wc -l | tr -d ' ')"
t attention-lowered-run-writes-no-installed-file 0 \
  "$(grep -cE '(>>?|tee |sed -i|cp ).*duty/(conf|lib)' <<<"$ATT_SCRIPT" | tr -d ' ')"
t attention-lowered-run-calls-the-module-directly 1 \
  "$(grep -cx ' *duty_attention' <<<"$ATT_SCRIPT" | tr -d ' ')"


# --- rehearsal attention-AUDIT leg: the hygiene slot's board audit (#441) ---
# Every input here is the value the live row reads — the invocation's own
# report text, the alert capture, board JSON, the script sent through a stubbed
# bx() — so each mutation is the decision boundary itself and needs no drill
# host. The one mutation that does is named in the PR body with its reason.
AUD_REPO=owner/sandbox
AUD_PR=91
AUD_ISSUE=92
AUD_IDENTITY=drill-identity
AUD_MARK=attention
# report_suppressed's rendering, verbatim: "<repo>#<num>(<CLASS>)".
AUD_REPORT_BOTH="2026-08-09T12:00:00Z WARN: attention: malformed flag(s): 2 item(s) on pull requests or unassigned issues; audit only, not repaired — $AUD_REPO#$AUD_PR(PR) $AUD_REPO#$AUD_ISSUE(UNASSIGNED) "
AUD_REPORT_PR_ONLY="2026-08-09T12:00:00Z WARN: attention: malformed flag(s): 1 item(s) on pull requests or unassigned issues; audit only, not repaired — $AUD_REPO#$AUD_PR(PR) "
AUD_REPORT_ISSUE_ONLY="2026-08-09T12:00:00Z WARN: attention: malformed flag(s): 1 item(s) on pull requests or unassigned issues; audit only, not repaired — $AUD_REPO#$AUD_ISSUE(UNASSIGNED) "
# The alert's rendering is the OTHER one: square brackets, not parentheses.
AUD_ALERT_BOTH="🚨 host: malformed attention flag(s) — $AUD_REPO#${AUD_PR}[PR] $AUD_REPO#${AUD_ISSUE}[UNASSIGNED] — move each flag to the assigned issue that owns the claim"
AUD_ALERT_PR_ONLY="🚨 host: malformed attention flag(s) — $AUD_REPO#${AUD_PR}[PR] — move each flag to the assigned issue that owns the claim"
AUD_ALERT_CLEAR="✅ host: malformed attention flags cleared"

aud_row() {  # aud_row <row name> <predicate...> — the live grading, captured
  (
    ok()   { printf 'ok   %s\n' "$1"; }
    fail() { printf 'FAIL %s\n' "$1"; }
    rehearsal_attention_audit_graded "$@"
  )
}

# §3 the report names BOTH shapes. The classifier has two branches; a leg that
# reads one proves half of it, and the half it drops is the one #303 was minted
# for — a ruling's flag on a PR.
if rehearsal_attention_audit_report_names_both \
    "$AUD_REPO" "$AUD_PR" "$AUD_ISSUE" "$AUD_REPORT_BOTH" >/dev/null; then
  r1=named
else
  r1=WRONG
fi
t attention-audit-report-naming-both-holds named "$r1"
AUD_OUT="$(aud_row 'attention-audit: report names both malformed shapes' \
  rehearsal_attention_audit_report_names_both \
  "$AUD_REPO" "$AUD_PR" "$AUD_ISSUE" "$AUD_REPORT_PR_ONLY")"
t attention-audit-report-naming-only-the-pr-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: report names both malformed shapes' <<<"$AUD_OUT")"
t attention-audit-report-pr-only-red-names-what-is-missing 1 \
  "$(grep -cF "not named: $AUD_REPO#$AUD_ISSUE(UNASSIGNED)" <<<"$AUD_OUT")"
AUD_OUT="$(aud_row 'attention-audit: report names both malformed shapes' \
  rehearsal_attention_audit_report_names_both \
  "$AUD_REPO" "$AUD_PR" "$AUD_ISSUE" "$AUD_REPORT_ISSUE_ONLY")"
t attention-audit-report-naming-only-the-issue-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: report names both malformed shapes' <<<"$AUD_OUT")"
t attention-audit-report-issue-only-red-names-what-is-missing 1 \
  "$(grep -cF "not named: $AUD_REPO#$AUD_PR(PR)" <<<"$AUD_OUT")"
# §7: the red quotes the report LINE it read, not a transcript.
t attention-audit-report-red-quotes-the-line-it-read 1 \
  "$(grep -cF "read: $AUD_REPORT_ISSUE_ONLY" <<<"$AUD_OUT")"
AUD_OUT="$(aud_row 'attention-audit: report names both malformed shapes' \
  rehearsal_attention_audit_report_names_both \
  "$AUD_REPO" "$AUD_PR" "$AUD_ISSUE" '2026-08-09T12:00:00Z hygiene sweep starting')"
t attention-audit-missing-report-reds 1 \
  "$(grep -cF 'read: no "attention: malformed flag(s)" report in the invocation output' \
    <<<"$AUD_OUT")"
# A report naming two OTHER objects is not this leg's report. Without the
# round's own numbers in the needles the row would pass on any malformed board
# at all — including one a previous run left behind.
AUD_OUT="$(aud_row 'attention-audit: report names both malformed shapes' \
  rehearsal_attention_audit_report_names_both "$AUD_REPO" "$AUD_PR" "$AUD_ISSUE" \
  "2026-08-09T12:00:00Z WARN: attention: malformed flag(s): 2 item(s) on pull requests or unassigned issues; audit only, not repaired — $AUD_REPO#7(PR) $AUD_REPO#8(UNASSIGNED) ")"
t attention-audit-report-of-other-objects-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: report names both malformed shapes' <<<"$AUD_OUT")"

# The clean-board call writes NO report. An empty one would be
# report_suppressed writing state for nothing, and the transition rows below
# read that state as their `previous`.
if rehearsal_attention_audit_no_report \
    '2026-08-09T12:00:00Z hygiene sweep starting' >/dev/null; then
  r1=silent
else
  r1=WRONG
fi
t attention-audit-clean-board-silence-holds silent "$r1"
AUD_OUT="$(aud_row 'attention-audit: clean board writes no malformed report' \
  rehearsal_attention_audit_no_report "$AUD_REPORT_BOTH")"
t attention-audit-report-on-a-clean-board-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: clean board writes no malformed report' <<<"$AUD_OUT")"

# §5 the transitions, by COUNT. "🚨 appeared" is also true of a board that
# alerted on every call — the #59 defect the suppression exists to prevent —
# so only the count can tell the two apart.
t attention-audit-alert-count-of-none 0 \
  "$(rehearsal_attention_audit_alert_count '🚨' '')"
t attention-audit-alert-count-of-one 1 \
  "$(rehearsal_attention_audit_alert_count '🚨' "$AUD_ALERT_BOTH")"
t attention-audit-alert-count-of-two 2 \
  "$(rehearsal_attention_audit_alert_count '🚨' "$AUD_ALERT_BOTH
$AUD_ALERT_BOTH")"
# A ✅ in the capture is not a 🚨: the two marks are counted apart, or the
# clear would satisfy the row that says the transition fired.
t attention-audit-clear-does-not-count-as-a-raise 0 \
  "$(rehearsal_attention_audit_alert_count '🚨' "$AUD_ALERT_CLEAR")"
AUD_OUT="$(aud_row 'attention-audit: the transition alerts exactly once' \
  rehearsal_attention_audit_alert_count_is 1 '🚨' "$AUD_ALERT_BOTH
$AUD_ALERT_BOTH")"
t attention-audit-two-alerts-on-the-transition-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: the transition alerts exactly once' <<<"$AUD_OUT")"
t attention-audit-transition-red-quotes-the-count 1 \
  "$(grep -cF 'read: 2 🚨 alert(s), wanted 1' <<<"$AUD_OUT")"
# The must-fail the whole suppression exists for: a SECOND 🚨 while the board
# has not changed.
AUD_OUT="$(aud_row 'attention-audit: an unchanged board adds no further alert' \
  rehearsal_attention_audit_alert_count_is 0 '🚨' "$AUD_ALERT_BOTH")"
t attention-audit-second-alert-on-an-unchanged-board-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: an unchanged board adds no further alert' <<<"$AUD_OUT")"
t attention-audit-unchanged-red-quotes-the-count 1 \
  "$(grep -cF 'read: 1 🚨 alert(s), wanted 0' <<<"$AUD_OUT")"
# ...and its twin: a MISSING ✅ on the clear.
AUD_OUT="$(aud_row 'attention-audit: clearing the set alerts exactly once' \
  rehearsal_attention_audit_alert_count_is 1 '✅' '')"
t attention-audit-missing-clear-alert-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: clearing the set alerts exactly once' <<<"$AUD_OUT")"
t attention-audit-missing-clear-red-quotes-the-count 1 \
  "$(grep -cF 'read: 0 ✅ alert(s), wanted 1' <<<"$AUD_OUT")"
# A silent clean board is the count the first call wants.
AUD_OUT="$(aud_row 'attention-audit: clean board raises no alert' \
  rehearsal_attention_audit_alert_count_is 0 '🚨' '')"
t attention-audit-silent-clean-board-passes 1 \
  "$(grep -cFx 'ok   attention-audit: clean board raises no alert' <<<"$AUD_OUT")"

# The 🚨 names both shapes too, in its own rendering. Two renderings of one
# set, each read in its own shape rather than assumed to agree with the other.
if rehearsal_attention_audit_alert_names_both \
    '🚨' "$AUD_REPO" "$AUD_PR" "$AUD_ISSUE" "$AUD_ALERT_BOTH" >/dev/null; then
  r1=named
else
  r1=WRONG
fi
t attention-audit-alert-naming-both-holds named "$r1"
AUD_OUT="$(aud_row 'attention-audit: the alert names both malformed shapes' \
  rehearsal_attention_audit_alert_names_both \
  '🚨' "$AUD_REPO" "$AUD_PR" "$AUD_ISSUE" "$AUD_ALERT_PR_ONLY")"
t attention-audit-alert-naming-only-the-pr-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: the alert names both malformed shapes' <<<"$AUD_OUT")"
t attention-audit-alert-pr-only-red-names-what-is-missing 1 \
  "$(grep -cF "not named: $AUD_REPO#${AUD_ISSUE}[UNASSIGNED]" <<<"$AUD_OUT")"
# The report's parenthesised rendering must not satisfy the alert row: they are
# different renderings, and a row that accepted either would pass on a board
# where only one of the two ever fired.
AUD_OUT="$(aud_row 'attention-audit: the alert names both malformed shapes' \
  rehearsal_attention_audit_alert_names_both \
  '🚨' "$AUD_REPO" "$AUD_PR" "$AUD_ISSUE" "🚨 host: $AUD_REPO#$AUD_PR(PR) $AUD_REPO#$AUD_ISSUE(UNASSIGNED)")"
t attention-audit-report-rendering-does-not-satisfy-the-alert-row 1 \
  "$(grep -cFx 'FAIL attention-audit: the alert names both malformed shapes' <<<"$AUD_OUT")"

# §4 NON-REPAIR — the load-bearing half. A repaired board still reports its
# malformed set correctly on the way past, so §3 alone cannot see it.
AUD_PR_FLAGGED='{"state":"open","labels":[{"name":"attention"}],"assignees":[]}'
AUD_ISSUE_FLAGGED='{"state":"open","labels":[{"name":"attention"},{"name":"blocked"}],"assignees":[]}'
AUD_ISSUE_REPAIRED='{"state":"open","labels":[{"name":"blocked"}],"assignees":[]}'
AUD_ISSUE_ASSIGNED='{"state":"open","labels":[{"name":"attention"},{"name":"blocked"}],"assignees":[{"login":"drill-identity"}]}'
if rehearsal_attention_audit_flags_intact "$AUD_MARK" \
    "$AUD_PR_FLAGGED" "$AUD_ISSUE_FLAGGED" >/dev/null; then
  r1=intact
else
  r1=WRONG
fi
t attention-audit-flags-intact-holds intact "$r1"
AUD_OUT="$(aud_row 'attention-audit: both flags still set' \
  rehearsal_attention_audit_flags_intact "$AUD_MARK" \
  "$AUD_PR_FLAGGED" "$AUD_ISSUE_REPAIRED")"
t attention-audit-a-cleared-flag-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: both flags still set' <<<"$AUD_OUT")"
t attention-audit-cleared-flag-red-quotes-both-label-sets 2 \
  "$(grep -cE 'read: (pull request|unassigned issue): ' <<<"$AUD_OUT")"
AUD_OUT="$(aud_row 'attention-audit: both flags still set' \
  rehearsal_attention_audit_flags_intact "$AUD_MARK" \
  '{"state":"open","labels":[],"assignees":[]}' "$AUD_ISSUE_FLAGGED")"
t attention-audit-a-cleared-pr-flag-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: both flags still set' <<<"$AUD_OUT")"
# A look-alike label is not the flag. `grep -w attention` matches
# `attention-needed` — `-` is not a word character — so the membership test is
# jq's, and this is the row that says so.
AUD_OUT="$(aud_row 'attention-audit: both flags still set' \
  rehearsal_attention_audit_flags_intact "$AUD_MARK" \
  '{"state":"open","labels":[{"name":"attention-needed"}],"assignees":[]}' \
  "$AUD_ISSUE_FLAGGED")"
t attention-audit-a-look-alike-label-is-not-the-flag 1 \
  "$(grep -cFx 'FAIL attention-audit: both flags still set' <<<"$AUD_OUT")"

if rehearsal_attention_audit_still_unassigned "$AUD_ISSUE_FLAGGED" >/dev/null; then
  r1=unassigned
else
  r1=WRONG
fi
t attention-audit-still-unassigned-holds unassigned "$r1"
AUD_OUT="$(aud_row 'attention-audit: the unassigned issue is still unassigned' \
  rehearsal_attention_audit_still_unassigned "$AUD_ISSUE_ASSIGNED")"
t attention-audit-an-assigned-fixture-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: the unassigned issue is still unassigned' <<<"$AUD_OUT")"
t attention-audit-assigned-red-quotes-the-assignee 1 \
  "$(grep -cF "read: $AUD_IDENTITY" <<<"$AUD_OUT")"

AUD_NO_COMMENTS='[]'
AUD_OTHERS_COMMENT='[{"user":{"login":"someone-else"}}]'
AUD_IDENTITY_COMMENT='[{"user":{"login":"drill-identity"}}]'
if rehearsal_attention_audit_no_identity_comment "$AUD_IDENTITY" \
    "$AUD_NO_COMMENTS" "$AUD_NO_COMMENTS" >/dev/null; then
  r1=silent
else
  r1=WRONG
fi
t attention-audit-no-comment-holds silent "$r1"
# Somebody else's comment is not the audit's: the identity comes from the
# round's own variable, and the row must not red on a board a human touched.
if rehearsal_attention_audit_no_identity_comment "$AUD_IDENTITY" \
    "$AUD_OTHERS_COMMENT" "$AUD_OTHERS_COMMENT" >/dev/null; then
  r1=silent
else
  r1=WRONG
fi
t attention-audit-another-actors-comment-is-not-the-audits silent "$r1"
AUD_OUT="$(aud_row 'attention-audit: no comment by the identity on either fixture' \
  rehearsal_attention_audit_no_identity_comment "$AUD_IDENTITY" \
  "$AUD_IDENTITY_COMMENT" "$AUD_NO_COMMENTS")"
t attention-audit-a-comment-on-the-pr-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: no comment by the identity on either fixture' <<<"$AUD_OUT")"
t attention-audit-comment-red-quotes-both-counts 1 \
  "$(grep -cF 'read: 1 comment(s) on the pull request, 0 on the unassigned issue' <<<"$AUD_OUT")"
AUD_OUT="$(aud_row 'attention-audit: no comment by the identity on either fixture' \
  rehearsal_attention_audit_no_identity_comment "$AUD_IDENTITY" \
  "$AUD_NO_COMMENTS" "$AUD_IDENTITY_COMMENT")"
t attention-audit-a-comment-on-the-issue-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: no comment by the identity on either fixture' <<<"$AUD_OUT")"

# The cleanup, PROVED off the board rather than asserted in a comment.
AUD_GONE='{"state":"closed","labels":[],"assignees":[]}'
if rehearsal_attention_audit_fixtures_removed "$AUD_MARK" "$AUD_GONE" "$AUD_GONE" >/dev/null; then
  r1=removed
else
  r1=WRONG
fi
t attention-audit-fixtures-removed-holds removed "$r1"
AUD_OUT="$(aud_row 'attention-audit: both fixtures removed from the board' \
  rehearsal_attention_audit_fixtures_removed "$AUD_MARK" "$AUD_GONE" "$AUD_ISSUE_FLAGGED")"
t attention-audit-a-surviving-fixture-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: both fixtures removed from the board' <<<"$AUD_OUT")"
t attention-audit-surviving-fixture-red-names-both-faults 1 \
  "$(grep -cF 'read: unassigned issue still open; unassigned issue still flagged' <<<"$AUD_OUT")"
# Closed but still flagged is still a survival: the flag is what the audit
# reads, and a closed object carrying it is a fixture left in the board's way.
AUD_OUT="$(aud_row 'attention-audit: both fixtures removed from the board' \
  rehearsal_attention_audit_fixtures_removed "$AUD_MARK" \
  '{"state":"closed","labels":[{"name":"attention"}],"assignees":[]}' "$AUD_GONE")"
t attention-audit-closed-but-flagged-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: both fixtures removed from the board' <<<"$AUD_OUT")"

# §7 in the rc=2 branch: an UNREADABLE read is the case where naming what was
# read matters most, and a predicate that returned 2 with no stdout printed a
# bare red there — a row whose read is the suspect, saying nothing about it.
AUD_JUNK='{"labels":[' # a truncated response, the realistic shape of the fault
AUD_OUT="$(aud_row 'attention-audit: both flags still set' \
  rehearsal_attention_audit_flags_intact "$AUD_MARK" "$AUD_JUNK" "$AUD_ISSUE_FLAGGED")"
t attention-audit-unreadable-pr-json-reds 1 \
  "$(grep -cFx 'FAIL attention-audit: both flags still set' <<<"$AUD_OUT")"
t attention-audit-unreadable-pr-json-red-names-what-it-had 1 \
  "$(grep -cF 'read: unreadable pull request JSON: {"labels":[' <<<"$AUD_OUT")"
AUD_OUT="$(aud_row 'attention-audit: both flags still set' \
  rehearsal_attention_audit_flags_intact "$AUD_MARK" "$AUD_PR_FLAGGED" "$AUD_JUNK")"
t attention-audit-unreadable-issue-json-red-names-which-read-failed 1 \
  "$(grep -cF 'read: unreadable unassigned issue JSON: {"labels":[' <<<"$AUD_OUT")"
AUD_OUT="$(aud_row 'attention-audit: the unassigned issue is still unassigned' \
  rehearsal_attention_audit_still_unassigned "$AUD_JUNK")"
t attention-audit-unreadable-assignee-read-names-what-it-had 1 \
  "$(grep -cF 'read: unreadable unassigned issue JSON: {"labels":[' <<<"$AUD_OUT")"
AUD_OUT="$(aud_row 'attention-audit: no comment by the identity on either fixture' \
  rehearsal_attention_audit_no_identity_comment "$AUD_IDENTITY" '[{' '[]')"
t attention-audit-unreadable-comments-red-names-what-it-had 1 \
  "$(grep -cF 'read: unreadable pull request comments: [{' <<<"$AUD_OUT")"
AUD_OUT="$(aud_row 'attention-audit: both fixtures removed from the board' \
  rehearsal_attention_audit_fixtures_removed "$AUD_MARK" "$AUD_JUNK" "$AUD_GONE")"
t attention-audit-unreadable-re-read-red-names-what-it-had 1 \
  "$(grep -cF 'read: unreadable pull request JSON: {"labels":[' <<<"$AUD_OUT")"
# The flattening is what keeps the line a name and not a payload: an API
# response arrives pretty-printed, and one `read:` line per JSON line would
# bury the row it belongs to.
AUD_OUT="$(rehearsal_attention_audit_unreadable 'pull request JSON' \
  "$(printf '{\n  "labels": [\n')")"
t attention-audit-unreadable-flattens-onto-one-line 1 \
  "$(wc -l <<<"$AUD_OUT" | tr -d ' ')"
# jq's own parse error goes to a terminal where nothing correlates it with a
# row; the `read:` line above is the report the row carries.
AUD_OUT="$(rehearsal_attention_audit_labels_from_json "$AUD_JUNK" 2>&1 >/dev/null)"
t attention-audit-unreadable-read-is-quiet-on-stderr '' "$AUD_OUT"

# The cleanup CALLS, staged under a stubbed gh(): both flags dropped, both
# objects closed, the fixture branch deleted. This is the EXIT-trap path, which
# no drill host is needed to exercise.
AUD_CALLS="$TMP/attention-audit-cleanup-calls"
: >"$AUD_CALLS"
(
  gh() { printf '%s\n' "$*" >>"$AUD_CALLS"; }
  REHEARSAL_ATTENTION_AUDIT_REPO="$AUD_REPO"
  REHEARSAL_ATTENTION_AUDIT_PR="$AUD_PR"
  REHEARSAL_ATTENTION_AUDIT_ISSUE="$AUD_ISSUE"
  REHEARSAL_ATTENTION_AUDIT_BRANCH=drill-attention-audit-120000
  rehearsal_attention_audit_cleanup
)
t attention-audit-cleanup-drops-both-flags 2 \
  "$(grep -cE "api -X DELETE repos/$AUD_REPO/issues/(91|92)/labels/attention" \
    "$AUD_CALLS" | tr -d ' ')"
t attention-audit-cleanup-closes-both-objects 2 \
  "$(grep -cE "api -X PATCH repos/$AUD_REPO/issues/(91|92) -f state=closed" \
    "$AUD_CALLS" | tr -d ' ')"
t attention-audit-cleanup-deletes-the-fixture-branch 1 \
  "$(grep -cF "api -X DELETE repos/$AUD_REPO/git/refs/heads/drill-attention-audit-120000" \
    "$AUD_CALLS" | tr -d ' ')"
# Nothing registered, nothing called: the trap fires on every round, including
# the ones that never reached the leg.
: >"$AUD_CALLS"
(
  gh() { printf '%s\n' "$*" >>"$AUD_CALLS"; }
  # shellcheck disable=SC2030  # the empty registry is this subshell's fixture
  REHEARSAL_ATTENTION_AUDIT_REPO=""
  rehearsal_attention_audit_cleanup
)
t attention-audit-cleanup-without-a-registry-calls-nothing 0 \
  "$(wc -l <"$AUD_CALLS" | tr -d ' ')"
# The filer registers each object THE MOMENT it exists. A creation that fails
# after the issue is filed must still leave that issue in the trap's registry,
# or the round leaks a flagged issue onto the sandbox.
(
  # shellcheck disable=SC2317  # invoked indirectly, by the filer under test
  gh() {
    case "$*" in
      *"repos/$AUD_REPO/issues -f title"*) printf '%s\n' "$AUD_ISSUE" ;;
      *) return 1 ;;
    esac
  }
  # shellcheck disable=SC2030  # the registry is read inside this subshell
  REHEARSAL_ATTENTION_AUDIT_ISSUE=""
  rehearsal_attention_audit_file_fixtures "$AUD_REPO" 120000 >/dev/null 2>&1
  # shellcheck disable=SC2031  # ...and printed from it, before it is lost
  printf '%s %s\n' "$REHEARSAL_ATTENTION_AUDIT_REPO" \
    "$REHEARSAL_ATTENTION_AUDIT_ISSUE" >"$TMP/attention-audit-partial"
)
t attention-audit-partial-filing-still-registers-the-issue "$AUD_REPO $AUD_ISSUE" \
  "$(cat "$TMP/attention-audit-partial")"

# The invocation SCRIPT, read off the text the leg actually sends through bx().
# §1: the module is sourced and the function called directly, after load_conf,
# and nothing under the installed conf or lib is written — the leg observes the
# hourly slot's behaviour without becoming a second writer of its scheduling.
AUD_SCRIPT="$(
  bx() { printf '%s' "$1"; }
  rehearsal_attention_audit_invoke /tmp/attention-audit-capture
)"
t attention-audit-invocation-calls-the-module-directly 1 \
  "$(grep -cx ' *duty_attention_audit' <<<"$AUD_SCRIPT" | tr -d ' ')"
t attention-audit-invocation-follows-load-conf 1 \
  "$(awk '/load_conf/ { seen = 1 } seen && /duty-attention\.sh/ { print; exit }' \
    <<<"$AUD_SCRIPT" | wc -l | tr -d ' ')"
t attention-audit-invocation-writes-no-installed-file 0 \
  "$(grep -cE '(>>?|tee |sed -i|cp ).*duty/(conf|lib)' <<<"$AUD_SCRIPT" | tr -d ' ')"
# It does NOT tick: a tick would run the wake, the sweep and whatever else the
# role carries, and the rows below would then be reading somebody else's work.
t attention-audit-invocation-does-not-tick 0 \
  "$(grep -cF 'tick.sh' <<<"$AUD_SCRIPT" | tr -d ' ')"
# The alert override EXECUTED, not a prebuilt string handed to the predicate.
# One escaping level too deep captures the literal $* and no alert can ever
# match, so every transition row would red against a correct engine.
AUD_CAPTURE="$TMP/attention-audit-alert-capture"
: >"$AUD_CAPTURE"
AUD_ALERT_DEF="$(
  bx() { printf '%s' "$1"; }
  rehearsal_attention_audit_invoke "$AUD_CAPTURE"
)"
AUD_ALERT_DEF="$(grep -F 'alert()' <<<"$AUD_ALERT_DEF")"
bash -c "$AUD_ALERT_DEF; alert '$AUD_ALERT_BOTH'"
t attention-audit-generated-alert-expands-its-arguments 0 \
  "$(grep -cFx '$*' "$AUD_CAPTURE" | tr -d ' ')"
if rehearsal_attention_audit_alert_count_is 1 '🚨' "$(cat "$AUD_CAPTURE")" >/dev/null; then
  r1=counted
else
  r1=WRONG
fi
t attention-audit-generated-alert-capture-feeds-the-row counted "$r1"

# The hourly slot's clock: deferred for the leg's duration, handed back after.
# duty.sh's own hygiene slot calls duty_attention_audit and shares ONE state
# file with this leg, so a cron tick landing between two calls would write the
# malformed set first and the leg's 🚨 would be correctly suppressed — a red on
# a working engine, in the row whose whole subject is suppression.
AUD_SCRIPT="$(
  bx() { printf '%s' "$1"; }
  rehearsal_attention_audit_defer_hygiene
)"
# shellcheck disable=SC2016  # the needle is box-side source text, not an expansion
t attention-audit-deferral-stamps-the-hygiene-clock 1 \
  "$(grep -cF 'date +%s > "$HOME/duty/.hygiene-last"' <<<"$AUD_SCRIPT" | tr -d ' ')"
AUD_SCRIPT="$(
  bx() { printf '%s' "$1"; }
  rehearsal_attention_audit_restore_hygiene 1754740000
)"
t attention-audit-restore-writes-back-the-value-it-found 1 \
  "$(grep -cF "printf '%s\\n' '1754740000'" <<<"$AUD_SCRIPT" | tr -d ' ')"
# A box that had no clock file must be handed back no clock file, not a zero.
AUD_SCRIPT="$(
  bx() { printf '%s' "$1"; }
  rehearsal_attention_audit_restore_hygiene ''
)"
# shellcheck disable=SC2016  # the needle is box-side source text, not an expansion
t attention-audit-restore-of-an-absent-clock-removes-it 1 \
  "$(grep -cF 'rm -f "$HOME/duty/.hygiene-last"' <<<"$AUD_SCRIPT" | tr -d ' ')"
if rehearsal_attention_audit_hygiene_clock_restored 1754740000 1754740000 >/dev/null; then
  r1=restored
else
  r1=WRONG
fi
t attention-audit-clock-restored-holds restored "$r1"
AUD_OUT="$(aud_row "attention-audit: the hourly slot's clock is handed back" \
  rehearsal_attention_audit_hygiene_clock_restored 1754740000 1754743600)"
t attention-audit-a-moved-clock-reds 1 \
  "$(grep -cFx "FAIL attention-audit: the hourly slot's clock is handed back" <<<"$AUD_OUT")"
t attention-audit-moved-clock-red-quotes-both-readings 1 \
  "$(grep -cF 'read: hygiene clock before=1754740000 after=1754743600' <<<"$AUD_OUT")"

# --- the clock's FAILURE path: an interrupted round hands it back too -------
#
# The leg's own returns are not the only way out. rehearsal.sh runs under a
# trap and its INT/TERM path exits through cleanup_all, which reaches this
# leg only via rehearsal_attention_audit_cleanup — so a round killed between
# the deferral and the leg's restore would otherwise leave the retained triage
# box carrying a clock stamped into this round, postponing its next hourly
# hygiene slot by up to one HYGIENE_INTERVAL. Every case below drives the REAL
# cleanup, with bx() recording the box-side script it is handed.
AUD_CLOCK_CALLS="$TMP/attention-audit-clock-calls"
: >"$AUD_CLOCK_CALLS"
(
  bx() { printf '%s\n' "$1" >>"$AUD_CLOCK_CALLS"; }
  # EMPTY registry, deliberately: the clock is armed before the board is read
  # and long before any fixture exists, so this is the state the interrupt
  # window actually opens in — and a restore placed behind the cleanup's
  # empty-registry return would answer 0 here and hand the clock back never.
  # shellcheck disable=SC2030  # the empty registry is this subshell's fixture
  REHEARSAL_ATTENTION_AUDIT_REPO=""
  rehearsal_attention_audit_arm_clock 1754740000
  rehearsal_attention_audit_defer_hygiene >/dev/null
  rehearsal_attention_audit_cleanup
)
t attention-audit-an-interrupt-after-the-deferral-restores-the-clock 1 \
  "$(grep -cF "printf '%s\\n' '1754740000'" "$AUD_CLOCK_CALLS" | tr -d ' ')"
# ...and the box that had NO clock is handed back no clock, on this path too:
# writing an empty file where there was none is its own mutation of the slot.
: >"$AUD_CLOCK_CALLS"
(
  bx() { printf '%s\n' "$1" >>"$AUD_CLOCK_CALLS"; }
  # shellcheck disable=SC2030  # the empty registry is this subshell's fixture
  REHEARSAL_ATTENTION_AUDIT_REPO=""
  rehearsal_attention_audit_arm_clock ''
  rehearsal_attention_audit_defer_hygiene >/dev/null
  rehearsal_attention_audit_cleanup
)
# shellcheck disable=SC2016  # the needle is box-side source text, not an expansion
t attention-audit-an-interrupt-restores-an-absent-clock-by-removing-it 1 \
  "$(grep -cF 'rm -f "$HOME/duty/.hygiene-last"' "$AUD_CLOCK_CALLS" | tr -d ' ')"
# Idempotent, because BOTH doors are used on a normal round: the leg restores
# on its way out and the trap fires afterwards. A second write would land on a
# clock the box may legitimately have re-stamped in between, which is the
# defect this fix exists to remove, arriving from the other side.
: >"$AUD_CLOCK_CALLS"
(
  bx() { printf '%s\n' "$1" >>"$AUD_CLOCK_CALLS"; }
  # shellcheck disable=SC2030  # the empty registry is this subshell's fixture
  REHEARSAL_ATTENTION_AUDIT_REPO=""
  rehearsal_attention_audit_arm_clock 1754740000
  rehearsal_attention_audit_restore_clock
  rehearsal_attention_audit_cleanup
  rehearsal_attention_audit_cleanup
)
t attention-audit-the-clock-is-handed-back-once-however-many-unwinds 1 \
  "$(grep -cF "printf '%s\\n' '1754740000'" "$AUD_CLOCK_CALLS" | tr -d ' ')"
# A round that never reached the leg must not write a clock at all. The trap
# fires on EVERY round, including the builder's and the reviewer's, and an
# unconditional restore would stamp `.hygiene-last` on a box this leg never
# touched — a scheduling mutation invented by the cleanup itself.
: >"$AUD_CLOCK_CALLS"
(
  bx() { printf '%s\n' "$1" >>"$AUD_CLOCK_CALLS"; }
  # shellcheck disable=SC2030  # the empty registry is this subshell's fixture
  REHEARSAL_ATTENTION_AUDIT_REPO=""
  REHEARSAL_ATTENTION_AUDIT_CLOCK_ARMED=0
  rehearsal_attention_audit_cleanup
)
t attention-audit-an-unarmed-cleanup-touches-no-clock 0 \
  "$(wc -l <"$AUD_CLOCK_CALLS" | tr -d ' ')"
# A restore that FAILED stays armed, so the trap's call is a retry and not a
# no-op. Disarming on the attempt rather than on the result would hand the box
# back a moved clock and say nothing about it.
: >"$AUD_CLOCK_CALLS"
(
  # shellcheck disable=SC2317  # invoked indirectly, by the restore under test
  bx() { printf '%s\n' "$1" >>"$AUD_CLOCK_CALLS"; return 1; }
  # shellcheck disable=SC2030  # the empty registry is this subshell's fixture
  REHEARSAL_ATTENTION_AUDIT_REPO=""
  rehearsal_attention_audit_arm_clock 1754740000
  rehearsal_attention_audit_restore_clock >/dev/null 2>&1 || true
  rehearsal_attention_audit_cleanup
)
t attention-audit-a-failed-restore-is-retried-by-the-trap 2 \
  "$(grep -cF "printf '%s\\n' '1754740000'" "$AUD_CLOCK_CALLS" | tr -d ' ')"
# The arming precedes the WRITE it unwinds, in the leg's own source order. An
# arm placed after the deferral leaves a window whose whole width is the write
# the unwind exists for.
# shellcheck disable=SC2016  # match the literal call site in the leg's source
AUD_ARM_LINE="$(grep -nF 'rehearsal_attention_audit_arm_clock "$clock_before"' \
  "$ROOT/drill/rehearsal-attention-audit.sh" | head -1 | cut -d: -f1)"
AUD_DEFER_CALL_LINE="$(grep -nF 'rehearsal_attention_audit_defer_hygiene >/dev/null' \
  "$ROOT/drill/rehearsal-attention-audit.sh" | head -1 | cut -d: -f1)"
if [ -n "$AUD_ARM_LINE" ] && [ -n "$AUD_DEFER_CALL_LINE" ] \
    && [ "$AUD_ARM_LINE" -lt "$AUD_DEFER_CALL_LINE" ]; then
  r1=armed-first
else
  r1=WRONG
fi
t attention-audit-the-clock-is-armed-before-it-is-deferred armed-first "$r1"
# ...and the unwind sits ahead of the cleanup's empty-registry return, which is
# the state the interrupt window opens in.
AUD_CLEANUP_SRC="$TMP/attention-audit-cleanup-src"
awk '/^rehearsal_attention_audit_cleanup\(\) \{$/,/^\}$/' \
  "$ROOT/drill/rehearsal-attention-audit.sh" >"$AUD_CLEANUP_SRC"
AUD_RESTORE_LINE="$(grep -nF 'rehearsal_attention_audit_restore_clock' \
  "$AUD_CLEANUP_SRC" | head -1 | cut -d: -f1)"
# shellcheck disable=SC2016  # match the literal guard text, not an expansion
AUD_GUARD_LINE="$(grep -nF '[ -n "$repo" ] || return 0' \
  "$AUD_CLEANUP_SRC" | head -1 | cut -d: -f1)"
if [ -n "$AUD_RESTORE_LINE" ] && [ -n "$AUD_GUARD_LINE" ] \
    && [ "$AUD_RESTORE_LINE" -lt "$AUD_GUARD_LINE" ]; then
  r1=ahead
else
  r1=WRONG
fi
t attention-audit-the-unwind-precedes-the-empty-registry-return ahead "$r1"

# The state file the transition rows read is cleared before call 1, or a stale
# non-empty set makes call 1 emit ✅ and the clean-board row reds on a correct
# engine.
AUD_SCRIPT="$(
  bx() { printf '%s' "$1"; }
  rehearsal_attention_audit_clear_state
)"
# shellcheck disable=SC2016  # the needle is box-side source text, not an expansion
t attention-audit-state-cleared-before-the-first-call 1 \
  "$(grep -cF 'rm -f "$HOME/duty/.attention-malformed"' <<<"$AUD_SCRIPT" | tr -d ' ')"

# --- the leg's own bookkeeping: a red row must reach the verdict ------------
#
# rehearsal-all.sh reads this leg's summary row off its return code. A red row
# that cannot reach that return code prints `ok attention-audit` into the round
# summary and into drills/<version>.md for a round that asserted nothing — the
# #423 defect, relocated into this leg's bookkeeping.
#
# Staged as the leg actually runs, with the filer, the invoker, the board reads
# and bx() stubbed; each mutation is one realistic blip, not a broken engine.
aud_leg() {  # rows on stdout, the leg's rc as the exit status
  (
    ok()   { printf 'ok   %s\n' "$1"; }
    fail() { printf 'FAIL %s\n' "$1"; }
    skip() { printf 'skip %s\n' "$1"; }
    # rehearsal.sh's wait_for, minus the sleeping.
    wait_for() {
      local name="$2"; shift 2
      if "$@" >/dev/null 2>&1; then ok "$name"; return 0; fi
      fail "$name (timeout)"; return 1
    }
    bx() { printf '/home/drill\n'; }
    rehearsal_attention_audit_board_clean() { return "${AUD_BOARD_DIRTY:-0}"; }
    rehearsal_attention_audit_flagged_numbers() { printf '%s\n' "${AUD_FLAGGED:-}"; }
    # shellcheck disable=SC2317  # invoked indirectly, by the leg under test
    rehearsal_attention_audit_both_visible() { return 0; }
    # shellcheck disable=SC2317  # invoked indirectly, by the leg under test
    rehearsal_attention_audit_neither_visible() { return 0; }
    rehearsal_attention_audit_defer_hygiene() { return 0; }
    rehearsal_attention_audit_restore_hygiene() { return 0; }
    rehearsal_attention_audit_clear_state() { return 0; }
    rehearsal_attention_audit_clear_flags() { return 0; }
    # The stubbed cleanup leaves a MARKER rather than doing nothing: the board
    # is read once before it (the non-repair rows) and once after it (the
    # removal row), and a stub that answered both reads identically would make
    # one of the two rows unfalsifiable.
    rehearsal_attention_audit_cleanup() { printf 'done' >"$TMP/aud-cleaned"; }
    rehearsal_attention_audit_hygiene_clock() { printf '1754740000\n'; }
    rehearsal_attention_audit_file_fixtures() {
      REHEARSAL_ATTENTION_AUDIT_REPO="$AUD_REPO"
      REHEARSAL_ATTENTION_AUDIT_PR="$AUD_PR"
      REHEARSAL_ATTENTION_AUDIT_ISSUE="$AUD_ISSUE"
      return "${AUD_FILE_RC:-0}"
    }
    # One call per invocation, counted in a FILE: the calls happen inside
    # command substitutions and a shell variable would go with the subshell.
    rehearsal_attention_audit_invoke() {
      local n
      n=$(( $(cat "$TMP/aud-calls") + 1 ))
      printf '%s' "$n" >"$TMP/aud-calls"
      case "$n" in
        2) printf '%s\n' "${AUD_OUT_2:-$AUD_REPORT_BOTH}" ;;
        3) printf '%s\n' "${AUD_OUT_3:-2026-08-09T12:00:00Z attention audit}" ;;
        4) printf '%s\n' "${AUD_OUT_4:-2026-08-09T12:00:00Z attention audit}" ;;
        *) printf '2026-08-09T12:00:00Z attention audit\n' ;;
      esac
    }
    rehearsal_attention_audit_read_capture() {
      local n
      n="$(cat "$TMP/aud-calls")"
      case "$n" in
        2) printf '%s\n' "${AUD_CAP_2:-$AUD_ALERT_BOTH}" ;;
        3) printf '%s\n' "${AUD_CAP_3:-}" ;;
        # `-`, not `:-`: the missing-✅ mutation IS the empty capture, and a
        # colon default would silently hand it the passing one instead.
        4) printf '%s\n' "${AUD_CAP_4-$AUD_ALERT_CLEAR}" ;;
        *) printf '%s\n' "${AUD_CAP_1:-}" ;;
      esac
    }
    gh() {
      local cleaned=0
      [ -f "$TMP/aud-cleaned" ] && cleaned=1
      case "$*" in
        *"/comments"*) printf '%s\n' "${AUD_COMMENTS:-[]}" ;;
        *"issues/$AUD_PR")
          if [ "$cleaned" -eq 1 ]; then
            printf '%s\n' "${AUD_PR_AFTER:-$AUD_GONE}"
          else
            printf '%s\n' "${AUD_PR_READ:-$AUD_PR_FLAGGED}"
          fi ;;
        *"issues/$AUD_ISSUE")
          if [ "$cleaned" -eq 1 ]; then
            printf '%s\n' "${AUD_ISSUE_AFTER:-$AUD_GONE}"
          else
            printf '%s\n' "${AUD_ISSUE_READ:-$AUD_ISSUE_FLAGGED}"
          fi ;;
        *) printf '%s\n' '{}' ;;
      esac
    }
    jq() { command jq "$@"; }
    rehearsal_attention_audit_drill "$AUD_REPO" "$AUD_IDENTITY"
  )
}
aud_run() {  # aud_run — reset the call counter and the cleanup marker
  printf '0' >"$TMP/aud-calls"
  rm -f "$TMP/aud-cleaned"
  aud_leg
}

# The control: every stub green, and the leg is an all-ok round.
if AUD_OUT="$(aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-control-is-green 0 "$aud_rc"
t attention-audit-leg-control-has-no-red-row 0 \
  "$(grep -c '^FAIL ' <<<"$AUD_OUT")"
# Every §3/§4/§5 row present, and each its OWN summary row so
# drills/<version>.md records them separately.
t attention-audit-leg-control-row-count 18 \
  "$(grep -c '^ok   attention-audit: ' <<<"$AUD_OUT")"

# The three acceptance mutations, run against the LEG rather than a predicate:
# each must reach the leg's return code, not just print a red row.
if AUD_OUT="$(AUD_OUT_2="$AUD_REPORT_PR_ONLY" aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-report-naming-only-the-pr-reds-the-leg 1 "$aud_rc"
t attention-audit-leg-report-mutation-names-its-row 1 \
  "$(grep -cFx 'FAIL attention-audit: report names both malformed shapes' <<<"$AUD_OUT")"
if AUD_OUT="$(AUD_ISSUE_READ="$AUD_ISSUE_REPAIRED" aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-a-repaired-flag-reds-the-leg 1 "$aud_rc"
t attention-audit-leg-repair-mutation-names-its-row 1 \
  "$(grep -cFx 'FAIL attention-audit: both flags still set' <<<"$AUD_OUT")"
if AUD_OUT="$(AUD_CAP_3="$AUD_ALERT_BOTH" aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-a-second-alert-reds-the-leg 1 "$aud_rc"
t attention-audit-leg-second-alert-mutation-names-its-row 1 \
  "$(grep -cFx 'FAIL attention-audit: an unchanged board adds no further alert' <<<"$AUD_OUT")"
# ...and the rest of the test plan's must-fail list.
if AUD_OUT="$(AUD_ISSUE_READ="$AUD_ISSUE_ASSIGNED" aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-an-assigned-fixture-reds-the-leg 1 "$aud_rc"
if AUD_OUT="$(AUD_COMMENTS="$AUD_IDENTITY_COMMENT" aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-a-comment-reds-the-leg 1 "$aud_rc"
if AUD_OUT="$(AUD_CAP_4='' aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-a-missing-clear-alert-reds-the-leg 1 "$aud_rc"
if AUD_OUT="$(AUD_CAP_1="$AUD_ALERT_BOTH" aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-an-alert-on-a-clean-board-reds-the-leg 1 "$aud_rc"
# #59's other half, the one that lands in duty.log: a standing malformed set
# re-reported every hour is the loud-and-expensive bug the suppression replaced,
# and the alert rows cannot see it — the two suppressions are separate.
if AUD_OUT="$(AUD_OUT_3="$AUD_REPORT_BOTH" aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-a-repeated-report-reds-the-leg 1 "$aud_rc"
t attention-audit-leg-repeated-report-names-its-row 1 \
  "$(grep -cFx 'FAIL attention-audit: an unchanged board writes no further report' <<<"$AUD_OUT")"
if AUD_OUT="$(AUD_OUT_4="$AUD_REPORT_BOTH" aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-a-report-on-the-clear-reds-the-leg 1 "$aud_rc"
t attention-audit-leg-report-on-the-clear-names-its-row 1 \
  "$(grep -cFx 'FAIL attention-audit: the cleared board writes no report' <<<"$AUD_OUT")"

# A fixture that survives the cleanup reds the leg, which is the row that makes
# the cleanup a proof rather than a claim.
if AUD_OUT="$(AUD_PR_AFTER="$AUD_PR_FLAGGED" AUD_ISSUE_AFTER="$AUD_ISSUE_FLAGGED" aud_run)"; then
  aud_rc=0
else
  aud_rc=$?
fi
t attention-audit-leg-a-surviving-fixture-reds-the-leg 1 "$aud_rc"
t attention-audit-leg-surviving-fixture-names-its-row 1 \
  "$(grep -cFx 'FAIL attention-audit: both fixtures removed from the board' <<<"$AUD_OUT")"

# A sandbox that already carries a flagged object is a refused round, not a
# green one: "silent on a clean board" would otherwise be a statement about a
# board that was never clean.
if AUD_OUT="$(AUD_BOARD_DIRTY=1 AUD_FLAGGED=7 aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-a-dirty-sandbox-refuses 1 "$aud_rc"
t attention-audit-leg-dirty-sandbox-names-what-it-read 1 \
  "$(grep -cF 'read: 7' <<<"$AUD_OUT")"
# ...and it hands the clock back on the way out, exactly as the green path does.
if AUD_OUT="$(AUD_FILE_RC=1 aud_run)"; then aud_rc=0; else aud_rc=$?; fi
t attention-audit-leg-an-unfiled-fixture-refuses 1 "$aud_rc"

# The verdict lines the aggregate row is folded from.
AUD_VERDICTS="$TMP/attention-audit-leg-verdicts"
: >"$AUD_VERDICTS"
REHEARSAL_ATTENTION_AUDIT_STATUS="$AUD_VERDICTS" aud_run >/dev/null
t attention-audit-green-leg-records-an-ok-verdict 1 \
  "$(grep -c ' ok ' "$AUD_VERDICTS" | tr -d ' ')"
: >"$AUD_VERDICTS"
REHEARSAL_ATTENTION_AUDIT_STATUS="$AUD_VERDICTS" AUD_CAP_3="$AUD_ALERT_BOTH" \
  aud_run >/dev/null
t attention-audit-red-leg-records-a-fail-verdict 1 \
  "$(grep -c ' fail ' "$AUD_VERDICTS" | tr -d ' ')"
# The opt-out is a skip with a reason, never a silent pass.
: >"$AUD_VERDICTS"
(
  # shellcheck disable=SC2030  # the fixture role is intentionally local
  ROLE=triage
  REHEARSAL_ATTENTION_AUDIT_STATUS="$AUD_VERDICTS"
  REHEARSAL_ATTENTION_AUDIT_DRILL=0
  skip() { :; }
  rehearsal_attention_audit_drill "$AUD_REPO" "$AUD_IDENTITY" >/dev/null
)
t attention-audit-verdict-opt-out-is-a-skip "triage skip --no-attention-audit-drill" \
  "$(cat "$AUD_VERDICTS")"

# No agent or box name in the leg: the identity and the sandbox reach every
# assertion from the round's own variables.
t attention-audit-leg-names-no-agent-or-box 0 \
  "$(grep -ciE 'claude|codex|grok|kimi|crew-drill' \
    "$ROOT/drill/rehearsal-attention-audit.sh" | tr -d ' ')"

# Wiring: sourced and called in the TRIAGE block — the hygiene slot is
# triage-only — and after the existing triage assertions, which are unchanged.
# shellcheck disable=SC2016  # match literal triage-block source text
attention_audit_triage_block="$(sed -n '/if \[ "$ROLE" = "triage" \]/,/^[[:space:]]*elif /p' \
    "$ROOT/drill/rehearsal.sh")"
# shellcheck disable=SC2016  # match literal triage-block source text
if grep -Fq '. "$ROOT/drill/rehearsal-attention-audit.sh"' <<<"$attention_audit_triage_block"; then
  r1=wired
else
  r1=MISSING
fi
t attention-audit-helper-sourced-in-triage-block wired "$r1"
AUD_PM_LINE="$(grep -nF 'triage: quiet-board tick launched no session' \
  "$ROOT/drill/rehearsal.sh" | head -1 | cut -d: -f1)"
# shellcheck disable=SC2016  # match the literal call site in rehearsal.sh
AUD_LEG_LINE="$(grep -nF 'rehearsal_attention_audit_drill "$SANDBOX"' \
  "$ROOT/drill/rehearsal.sh" | head -1 | cut -d: -f1)"
if [ -n "$AUD_PM_LINE" ] && [ -n "$AUD_LEG_LINE" ] && [ "$AUD_PM_LINE" -lt "$AUD_LEG_LINE" ]; then
  r1=after
else
  r1=WRONG
fi
t attention-audit-leg-follows-the-existing-triage-rows after "$r1"
# The EXIT trap reaches this leg's registry too, or a red round leaks a flagged
# pull request and a flagged unassigned issue onto the sandbox.
t attention-audit-cleanup-armed-in-the-exit-trap 1 \
  "$(grep -cF 'rehearsal_attention_audit_cleanup || true' "$ROOT/drill/rehearsal.sh" | tr -d ' ')"
if grep -Fq -- '--no-attention-audit-drill' "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'attention-audit  (both shapes reported, not repaired, alerts on transition)' \
      "$ROOT/drill/rehearsal-all.sh"; then
  r1=wired
else
  r1=MISSING
fi
t attention-audit-all-opt-out-and-summary-wired wired "$r1"
# The aggregate row is gated on the TRIAGE role, not the builder's: this leg
# runs in the only role block whose duty carries the hourly slot.
t attention-audit-aggregate-row-gates-on-the-triage-role 1 \
  "$(grep -cF 'INCOMPLETE attention-audit  (triage role omitted)' \
    "$ROOT/drill/rehearsal-all.sh" | tr -d ' ')"


suite_finish
