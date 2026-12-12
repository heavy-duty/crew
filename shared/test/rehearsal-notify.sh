#!/usr/bin/env bash
# shared/test/rehearsal-notify.sh — the drill legs' helpers: the boot check, notify, triage fixtures, reviewer ordering.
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


# --- rehearsal boot-check verdict: what the gate SAID, not that it ran (#427) ---
# The drill's assertion was `test -s ~/duty/boot-check.log`, which passes on a
# FAILED probe line and on a log full of WARN. Every mutation below is staged
# against the input the assertion actually reads — a fixture boot-check.log
# under a stubbed bx() — so the decision boundary runs here without a drill
# host, a box or a credential.
BOOT_LOG=""
boot_run() {  # boot_run <agent> <boot-check.log text>
  BOOT_LOG="$2"
  (
    bx() { printf '%s\n' "$BOOT_LOG"; }
    ok()   { printf 'ok   %s\n' "$1"; }
    fail() { printf 'FAIL %s\n' "$1"; }
    rehearsal_boot_load
    rehearsal_boot_probe_ok "$1"
    rehearsal_boot_warn_free "$1"
  ) 2>&1
}

BOOT_OK_LOG="== boot check 2026-08-09T10:00:00+00:00 ==
github.com
  - Logged in to github.com account drill-bot (oauth_token)
/dev/root  49G  8.5G  38G  19% /
cli probe: ok"
BOOT_WARN_LINE='2026-08-09T10:00:00Z WARN: boot gate: auth probe failed — duty continues degraded'

# A logged-in box's boot block: both assertions green, and both rows named.
boot_out="$(boot_run kimi "$BOOT_OK_LOG")"
t rehearsal-boot-ok-verdict-passes 1 \
  "$(grep -cFx 'ok   boot check: cli probe verdict is ok for kimi' <<<"$boot_out")"
t rehearsal-boot-warn-free-passes 1 \
  "$(grep -cFx 'ok   boot check: no WARN for kimi' <<<"$boot_out")"

# Must fail: a `cli probe` verdict other than `ok` reds, naming the verdict
# and quoting the line — the two things `boot check ran` could never say.
boot_out="$(boot_run kimi "${BOOT_OK_LOG/cli probe: ok/cli probe: FAILED}")"
t rehearsal-boot-failed-verdict-mutation-reds 1 \
  "$(grep -cFx 'FAIL boot check: cli probe verdict is ok for kimi' <<<"$boot_out")"
t rehearsal-boot-failed-verdict-quotes-the-line 1 \
  "$(grep -cFx '  read: cli probe: FAILED' <<<"$boot_out")"
t rehearsal-boot-failed-verdict-names-the-verdict 1 \
  "$(grep -cFx "  verdict 'FAILED' for kimi, expected 'ok'" <<<"$boot_out")"
t rehearsal-boot-failed-verdict-leaves-warn-free-green 1 \
  "$(grep -cFx 'ok   boot check: no WARN for kimi' <<<"$boot_out")"

# Must fail: a WARN in the boot check reds, quoted — and the agent is the one
# the assertion was given, which is why this case is drilled under a second
# name. Neither assertion is spelled for an agent.
boot_out="$(boot_run grok "$BOOT_OK_LOG
$BOOT_WARN_LINE")"
t rehearsal-boot-warn-mutation-reds 1 \
  "$(grep -cFx 'FAIL boot check: no WARN for grok' <<<"$boot_out")"
t rehearsal-boot-warn-mutation-quotes-the-line 1 \
  "$(grep -cFx "    $BOOT_WARN_LINE" <<<"$boot_out")"
t rehearsal-boot-warn-mutation-names-the-agent 1 \
  "$(grep -cFx '  read: 1 WARN line(s) in the last boot block for grok, first:' <<<"$boot_out")"
t rehearsal-boot-warn-mutation-leaves-probe-green 1 \
  "$(grep -cFx 'ok   boot check: cli probe verdict is ok for grok' <<<"$boot_out")"

# The log is APPENDED to, one block per boot. A box drilled creds-free, logged
# in and re-drilled carries the pre-auth block forever: a whole-file read
# would answer for a boot other than the one under test, in both directions.
boot_out="$(boot_run kimi "== boot check 2026-08-09T09:00:00+00:00 ==
$BOOT_WARN_LINE
cli probe: FAILED
$BOOT_OK_LOG")"
t rehearsal-boot-stale-preauth-block-does-not-red 2 \
  "$(grep -c '^ok   boot check' <<<"$boot_out")"
boot_out="$(boot_run kimi "$BOOT_OK_LOG
== boot check 2026-08-09T11:00:00+00:00 ==
cli probe: FAILED")"
t rehearsal-boot-stale-ok-block-does-not-vouch 1 \
  "$(grep -cFx 'FAIL boot check: cli probe verdict is ok for kimi' <<<"$boot_out")"

# A block with no probe line at all reds naming that, rather than passing on
# the absence of a verdict it never read.
boot_out="$(boot_run codex "== boot check 2026-08-09T10:00:00+00:00 ==
/dev/root  49G  8.5G  38G  19% /")"
t rehearsal-boot-missing-probe-line-reds 1 \
  "$(grep -cFx 'FAIL boot check: cli probe verdict is ok for codex' <<<"$boot_out")"
t rehearsal-boot-missing-probe-line-says-what-it-read 1 \
  "$(grep -cFx "  read: no 'cli probe:' line in the last boot block for codex" <<<"$boot_out")"

# A box that stopped answering leaves the block empty. BOTH rows red on that —
# an unreadable log is not a verdict, and it is not a clean boot either: the
# WARN-free row greening here would score the box's silence as proof, which is
# the `test -s` mistake this whole block exists to undo. Both name the read
# rather than the log's shape, so the operator chases the box and not a boot
# log that was fine. `boot check ran` cannot cover this: it is a separate box
# request, and a box can stop answering between the two.
boot_out="$(
  (
    bx() { return 1; }
    ok()   { printf 'ok   %s\n' "$1"; }
    fail() { printf 'FAIL %s\n' "$1"; }
    rehearsal_boot_load
    rehearsal_boot_probe_ok claude
    rehearsal_boot_warn_free claude
  ) 2>&1
)"
t rehearsal-boot-unreadable-log-reds 1 \
  "$(grep -cFx 'FAIL boot check: cli probe verdict is ok for claude' <<<"$boot_out")"
t rehearsal-boot-unreadable-log-reds-the-warn-free-row 1 \
  "$(grep -cFx 'FAIL boot check: no WARN for claude' <<<"$boot_out")"
t rehearsal-boot-unreadable-log-greens-neither-row 0 \
  "$(grep -c '^ok   boot check' <<<"$boot_out")"
t rehearsal-boot-unreadable-log-names-the-read-on-both-rows 2 \
  "$(grep -cFx '  read: nothing — ~/duty/boot-check.log did not come back from the box for claude' <<<"$boot_out")"

# A read that SUCCEEDED and came back empty is a different fact from a box that
# never answered, and the WARN-free row may not green on it either: `grep`
# finding no WARN in an empty block certifies a boot it never saw.
boot_out="$(boot_run claude "")"
t rehearsal-boot-empty-block-reds-the-warn-free-row 1 \
  "$(grep -cFx 'FAIL boot check: no WARN for claude' <<<"$boot_out")"
t rehearsal-boot-empty-block-says-what-it-read 1 \
  "$(grep -cFx '  read: an empty last boot block for claude — no WARN in nothing is not a clean boot' <<<"$boot_out")"

# No agent name appears in the assertions: the agent is the argument, and the
# call site passes $AGENT.
boot_names=0
for boot_profile in "$SHARED"/conf/agents/*.conf; do
  if grep -Fqi "$(basename "$boot_profile" .conf)" "$ROOT/drill/rehearsal-boot.sh"; then
    boot_names=$((boot_names + 1))
  fi
done
t rehearsal-boot-no-agent-name-in-the-assertions 0 "$boot_names"

# `boot check ran` survives and still fires first, so an empty log keeps
# reading the way it does today.
boot_ran_line="$(grep -n 'check "boot check ran"' "$ROOT/drill/rehearsal.sh" \
  | head -1 | cut -d: -f1)"
boot_load_line="$(grep -n 'rehearsal_boot_load' "$ROOT/drill/rehearsal.sh" \
  | head -1 | cut -d: -f1)"
if [ -n "$boot_ran_line" ] && [ -n "$boot_load_line" ] \
    && [ "$boot_ran_line" -lt "$boot_load_line" ]; then
  r1=first
else
  r1=MISORDERED
fi
t rehearsal-boot-ran-still-fires-first first "$r1"

# shellcheck disable=SC2016  # match the literal source line and the $AGENT rows
if grep -Fq '. "$ROOT/drill/rehearsal-boot.sh"' "$ROOT/drill/rehearsal.sh" \
    && grep -Fq 'rehearsal_boot_probe_ok "$AGENT"' "$ROOT/drill/rehearsal.sh" \
    && grep -Fq 'rehearsal_boot_warn_free "$AGENT"' "$ROOT/drill/rehearsal.sh"; then
  r1=wired
else
  r1=MISSING
fi
t rehearsal-boot-helper-sourced-and-called-with-the-drilled-agent wired "$r1"

# The pre-auth arm records both as skips with their reasons, never as passes —
# and each reason must be TRUE of the file its assertion reads. Pin the reasons
# and not the prefix: `(box is not gh-authenticated` is shared by every wording
# a row could carry, including the one triage struck at `09:2xZ`, so a case
# grepping only that far passes on a false explanation as readily as on the
# right one. Distinctive substring per row, so a reword stays free and a
# reason swap does not.
# shellcheck disable=SC2016  # match the literal $AGENT skip rows
boot_skip_probe='skip "boot check: cli probe verdict is ok for $AGENT (box is not gh-authenticated'
# shellcheck disable=SC2016
boot_skip_warn='skip "boot check: no WARN for $AGENT (box is not gh-authenticated'
if ! grep -Fq "$boot_skip_probe" "$ROOT/drill/rehearsal.sh"; then
  r1=PROBE-ROW-MISSING
elif ! grep -Fq "$boot_skip_warn" "$ROOT/drill/rehearsal.sh"; then
  r1=WARN-ROW-MISSING
else
  boot_probe_row="$(grep -F "$boot_skip_probe" "$ROOT/drill/rehearsal.sh")"
  boot_warn_row="$(grep -F "$boot_skip_warn" "$ROOT/drill/rehearsal.sh")"
  if ! grep -Fq 'correct pre-auth verdict' <<<"$boot_probe_row"; then
  r1=PROBE-REASON-UNPINNED
  elif ! grep -Fq 'declined to vouch' <<<"$boot_warn_row"; then
  r1=WARN-REASON-UNPINNED
  else
  r1=skipped
  fi
fi
t rehearsal-boot-preauth-arm-skips-both-with-reasons skipped "$r1"

# And the mechanism triage measured away: the WARN-free row's reason was `the
# expected login WARN is asserted below` until `09:2xZ` proved that WARN is
# written to ~/duty/duty.log — the file `pre-auth: login WARN logged` reads —
# and never to the ~/duty/boot-check.log this row reads. Two different files,
# so the contradiction the old reason cited was never possible. Neither skip
# reason may name a file its assertion does not read; the rest of this block
# keeps saying `login WARN` legitimately, so the scan is the skip rows only.
boot_skip_rows="$(grep -F 'skip "boot check: ' "$ROOT/drill/rehearsal.sh")"
if grep -Eq 'login WARN|duty\.log' <<<"$boot_skip_rows"; then
  r1=REASON-CITES-A-FILE-IT-DOES-NOT-READ
else
  r1=own-file
fi
t rehearsal-boot-preauth-skip-reasons-name-only-the-file-they-read own-file "$r1"

# The gate itself. The case above greps only that the two skip rows EXIST, so
# it survives an `if true` — the skips live on in an `else` nothing reaches —
# and the `08:3xZ` gate would regress silently into the shape that reds every
# creds-free round. Pin the arm instead: scan up from each call to the nearest
# `if` and require it to be the gate, with nothing closing that arm in
# between. The `in between` half matters because the isolation gate above is
# spelled identically, so a deleted gate would otherwise re-anchor onto it and
# pass.
boot_arm=ok
# shellcheck disable=SC2016  # match the literal gate line, unexpanded
boot_gate='if [ "$GH_AUTHED" -eq 1 ]; then'
for boot_call in rehearsal_boot_load rehearsal_boot_probe_ok rehearsal_boot_warn_free; do
  boot_call_line="$(grep -n "^[[:space:]]*$boot_call\\b" "$ROOT/drill/rehearsal.sh" \
    | head -1 | cut -d: -f1)"
  if [ -z "$boot_call_line" ]; then boot_arm="$boot_call:UNCALLED"; break; fi
  boot_if_line="$(head -n "$boot_call_line" "$ROOT/drill/rehearsal.sh" \
    | grep -n '^[[:space:]]*if ' | tail -1 | cut -d: -f1)"
  if [ -z "$boot_if_line" ]; then boot_arm="$boot_call:UNGATED"; break; fi
  if [ "$(sed -n "${boot_if_line}p" "$ROOT/drill/rehearsal.sh")" != "$boot_gate" ]; then
    boot_arm="$boot_call:WRONG-GATE"; break
  fi
  boot_closers="$(sed -n "$((boot_if_line + 1)),$((boot_call_line - 1))p" \
    "$ROOT/drill/rehearsal.sh" | grep -cE '^[[:space:]]*(fi|else)[[:space:]]*$')"
  if [ "$boot_closers" -ne 0 ]; then boot_arm="$boot_call:OUTSIDE-THE-ARM"; break; fi
done
t rehearsal-boot-calls-sit-inside-the-gh-authed-arm ok "$boot_arm"

# #422: the real-host hygiene leg reads remote trees, the durable PR comment,
# and duty.log ordering. Keep those reads as sourceable predicates so their
# must-fail mutations run here without a host, a remote or a drill box.
HYG_TREE=$'README.md\nhygiene-fixture.txt\nhygiene-root-untracked.txt\nhygiene-untracked/nested.txt'
if rehearsal_hygiene_tip_has_all_dirt "$HYG_TREE"; then r1=complete; else r1=MISSING; fi
t rehearsal-hygiene-tip-has-all-dirt complete "$r1"
if rehearsal_hygiene_tip_has_all_dirt "${HYG_TREE%$'\n'*}"; then r1=FALSE_PASS; else r1=red; fi
t rehearsal-hygiene-missing-nested-file-reds red "$r1"
HYG_CONTENTS=$'working fixture-1\nroot fixture-1\nnested fixture-1'
if rehearsal_hygiene_tip_has_expected_contents "$HYG_CONTENTS" fixture-1; then
  r1=complete
else
  r1=MISSING
fi
t rehearsal-hygiene-tip-has-all-dirty-bytes complete "$r1"
if rehearsal_hygiene_tip_has_expected_contents \
    "${HYG_CONTENTS/root fixture-1/wrong bytes}" fixture-1; then
  r1=FALSE_PASS
else
  r1=red
fi
t rehearsal-hygiene-wrong-tip-bytes-red red "$r1"

HYG_RECORD=$'🗃️ Uncommitted work preserved before this branch\x27s worktree was removed\n`build/hygiene-builder`\x27s worktree was dirty. The work is on the `origin` remote as `wip/build/hygiene-builder`, holding 1 modified, 2 untracked file(s).\nPart of that work was **staged and differed from the working tree**, so the index has its own snapshot one commit below the tip — reach it with `git checkout FETCH_HEAD^`.'
if rehearsal_hygiene_record_names_payload "$HYG_RECORD" origin \
    wip/build/hygiene-builder; then r1=complete; else r1=MISSING; fi
t rehearsal-hygiene-record-names-payload complete "$r1"
if rehearsal_hygiene_record_names_payload \
    "${HYG_RECORD/1 modified, 2 untracked/1 modified, 1 untracked}" \
    origin wip/build/hygiene-builder; then r1=FALSE_PASS; else r1=red; fi
t rehearsal-hygiene-miscounted-record-reds red "$r1"

HYG_ORDER=$'engine: branch done\ndrill hygiene: preservation push landed\ndrill hygiene: forced removal invoked\nengine: branch removed'
if rehearsal_hygiene_push_precedes_removal "$HYG_ORDER"; then r1=ordered; else r1=WRONG; fi
t rehearsal-hygiene-push-precedes-removal ordered "$r1"
HYG_REVERSED=$'engine: branch done\ndrill hygiene: forced removal invoked\ndrill hygiene: preservation push landed\nengine: branch removed'
if rehearsal_hygiene_push_precedes_removal "$HYG_REVERSED"; then r1=FALSE_PASS; else r1=red; fi
t rehearsal-hygiene-removal-before-push-reds red "$r1"

HYG_SNAPSHOT=$' MM README.md\n?? hygiene-root-untracked.txt\n?? hygiene-untracked/nested.txt\nbytes for all three paths\nstaged bytes'
if rehearsal_hygiene_refusal_is_intact "$HYG_SNAPSHOT" "$HYG_SNAPSHOT" \
    'WARN: preservation failed; keeping worktree' ''; then r1=intact; else r1=LOST; fi
t rehearsal-hygiene-refusal-keeps-bytes-and-reports-once intact "$r1"
if rehearsal_hygiene_refusal_is_intact "$HYG_SNAPSHOT" \
    "${HYG_SNAPSHOT/hygiene-untracked\/nested.txt/REMOVED}" \
    'WARN: preservation failed; keeping worktree' ''; then r1=FALSE_PASS; else r1=red; fi
t rehearsal-hygiene-failed-push-removal-reds red "$r1"
if rehearsal_hygiene_refusal_is_intact "$HYG_SNAPSHOT" "$HYG_SNAPSHOT" \
    'WARN: preservation failed; keeping worktree' \
    'WARN: preservation failed again'; then r1=FALSE_PASS; else r1=red; fi
t rehearsal-hygiene-repeated-report-reds red "$r1"
if rehearsal_hygiene_box_path_is_resolved \
    /home/box-user/duty/.rehearsal-hygiene-refusal-ledger; then
  r1=resolved
else
  r1=WRONG
fi
t rehearsal-hygiene-ledger-is-absolute-box-path resolved "$r1"
# shellcheck disable=SC2016  # deliberate pre-fix mutation
if rehearsal_hygiene_box_path_is_resolved \
    '$HOME/duty/.rehearsal-hygiene-refusal-ledger'; then
  r1=FALSE_PASS
else
  r1=red
fi
t rehearsal-hygiene-unexpanded-ledger-path-reds red "$r1"

HYG_RESET_COMMAND=""
bx() { HYG_RESET_COMMAND="$1"; }
if rehearsal_hygiene_reset_refusal_ledger \
    /home/box-user/duty/.rehearsal-hygiene-refusal-ledger \
    && [ "$HYG_RESET_COMMAND" = \
      "rm -f '/home/box-user/duty/.rehearsal-hygiene-refusal-ledger'" ]; then
  r1=fresh
else
  r1=STALE
fi
t rehearsal-hygiene-refusal-ledger-reset-at-run-boundary fresh "$r1"

bx() {
  case "$1" in
    *"'fork' HEAD"*) return 0 ;;
    *) return 1 ;;
  esac
}
if rehearsal_hygiene_remote_is_reachable /home/box/duty/work/owner__repo fork; then
  r1=reachable
else
  r1=WRONG
fi
t rehearsal-hygiene-selected-remote-reachable reachable "$r1"
if rehearsal_hygiene_remote_is_reachable /home/box/duty/work/owner__repo origin; then
  r1=FALSE_PASS
else
  r1=red
fi
t rehearsal-hygiene-unreachable-selected-remote-reds red "$r1"

if rehearsal_hygiene_resources_are_absent '' '' 0 0; then r1=clean; else r1=WRONG; fi
t rehearsal-hygiene-two-remote-teardown-clean clean "$r1"
if rehearsal_hygiene_resources_are_absent '' \
    $'deadbeef\trefs/heads/build/hygiene-builder' 0 0; then
  r1=FALSE_PASS
else
  r1=red
fi
t rehearsal-hygiene-origin-fixture-branch-left-behind-reds red "$r1"

t rehearsal-hygiene-summary-skipped-phase-incomplete \
  "INCOMPLETE hygiene  (phase 2 skipped)" \
  "$(rehearsal_hygiene_summary 1 ' builder' 2)"
t rehearsal-hygiene-summary-attempted-phase-is-not-called-skipped \
  "INCOMPLETE hygiene  (phase 2 ran without a hygiene result)" \
  "$(rehearsal_hygiene_summary \
    1 ' builder' 2 'phase 2 ran without a hygiene result')"
t rehearsal-hygiene-summary-failure-stays-failure \
  "FAIL       hygiene" "$(rehearsal_hygiene_summary 1 ' builder' 1)"
t rehearsal-hygiene-mixed-fail-then-skip-stays-failure 1 \
    "$(rehearsal_hygiene_combine_result \
      "$(rehearsal_hygiene_combine_result 2 1)" 2)"
t rehearsal-hygiene-mixed-fail-then-pass-stays-failure 1 \
  "$(rehearsal_hygiene_combine_result \
    "$(rehearsal_hygiene_combine_result 2 1)" 0)"
t rehearsal-hygiene-mixed-skip-then-pass-is-ok 0 \
    "$(rehearsal_hygiene_combine_result \
      "$(rehearsal_hygiene_combine_result 2 2)" 0)"
t rehearsal-hygiene-failure-reds-green-round 1 \
  "$(rehearsal_hygiene_round_result 0 1)"
t rehearsal-hygiene-pass-does-not-clear-incomplete-round 2 \
  "$(rehearsal_hygiene_round_result 2 0)"
t rehearsal-hygiene-phase1-failure-does-not-red-green-leg \
  "ok         hygiene  (preservation + refusal)" \
  "$(rehearsal_hygiene_summary 1 '' 0)"
HYG_RESULT_FILE="$TMP/rehearsal-hygiene-result"
REHEARSAL_HYGIENE_RESULT_FILE="$HYG_RESULT_FILE" rehearsal_hygiene_record_result 1
t rehearsal-hygiene-role-result-is-explicit 1 "$(cat "$HYG_RESULT_FILE")"

HYG_COMBINE_MUTATED="$TMP/rehearsal-hygiene-without-failure-precedence.sh"
# shellcheck disable=SC2016  # deliberate literal mutation of the precedence clause
sed 's/\[ "$current" -eq 1 \] || //' \
  "$ROOT/drill/rehearsal-hygiene.sh" >"$HYG_COMBINE_MUTATED"
if bash -c '. "$1"; [ "$(rehearsal_hygiene_combine_result 1 0)" -eq 1 ]' \
    _ "$HYG_COMBINE_MUTATED"; then
  r1=FALSE_PASS
else
  r1=red
fi
t rehearsal-hygiene-removed-failure-precedence-reds red "$r1"

HYG_ROUND_MUTATED="$TMP/rehearsal-hygiene-without-round-failure.sh"
# shellcheck disable=SC2016  # deliberate literal mutation of the failure fold
sed 's/if \[ "$hygiene_result" -eq 1 \]; then/if false; then/' \
  "$ROOT/drill/rehearsal-hygiene.sh" >"$HYG_ROUND_MUTATED"
if bash -c '. "$1"; [ "$(rehearsal_hygiene_round_result 0 1)" -eq 1 ]' \
    _ "$HYG_ROUND_MUTATED"; then
  r1=FALSE_PASS
else
  r1=red
fi
t rehearsal-hygiene-removed-round-failure-fold-reds red "$r1"

hygiene_wiring=missing
# shellcheck disable=SC2016  # these are literal wiring strings, not expansions
if grep -Fq -- '--no-hygiene-drill' "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq '. "$HERE/rehearsal-hygiene.sh"' \
      "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'hygiene  (preservation + refusal)' \
      "$ROOT/drill/rehearsal-hygiene.sh" \
    && grep -Fq '"$bad_pr" "$refusal_ledger" "$ME2"' \
      "$ROOT/drill/rehearsal-hygiene.sh" \
    && grep -Fq 'rehearsal_hygiene_reset_refusal_ledger "$refusal_ledger"' \
      "$ROOT/drill/rehearsal-hygiene.sh" \
    && grep -Fq 'REHEARSAL_HYGIENE_RESULT_FILE="${ROLE_HYGIENE_FILE[$role]}"' \
      "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'overall="$(rehearsal_hygiene_round_result "$overall" "$hygiene_result")"' \
      "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'ROLE_HYGIENE_FILES+=("${ROLE_HYGIENE_FILE[$role]}")' \
      "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'trap cleanup_role_hygiene_files EXIT' \
      "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'rehearsal_hygiene_drill "$SANDBOX" "$ROLE"' "$ROOT/drill/rehearsal.sh"; then
  hygiene_wiring=wired
fi
t rehearsal-hygiene-opt-out-summary-and-live-leg-wired wired "$hygiene_wiring"
HYG_ALL_MUTATED="$TMP/rehearsal-all-without-hygiene-source.sh"
# shellcheck disable=SC2016  # deliberate literal source-line mutation
sed '/\. "$HERE\/rehearsal-hygiene.sh"/d' \
  "$ROOT/drill/rehearsal-all.sh" >"$HYG_ALL_MUTATED"
# shellcheck disable=SC2016  # the removed source line is deliberately literal
if grep -Fq '. "$HERE/rehearsal-hygiene.sh"' "$HYG_ALL_MUTATED"; then
  r1=FALSE_PASS
else
  r1=red
fi
t rehearsal-hygiene-missing-helper-source-reds red "$r1"

# --- rehearsal notify leg: the watch-set union, both halves (#423) ---------
# shellcheck source=drill/rehearsal-notify.sh
source "$ROOT/drill/rehearsal-notify.sh"

NOTIFY_WORK=owner/crew-drill-reviewer
NOTIFY_EXTRA=owner/crew-drill-reviewer-notify
NOTIFY_WORK_PR=31
NOTIFY_EXTRA_PR=7
NOTIFY_WORK_LINE="2026-08-08T12:00:01Z $NOTIFY_WORK#$NOTIFY_WORK_PR: notified needs-human at abc1234 (msg 5501)"
NOTIFY_EXTRA_LINE="2026-08-08T12:00:02Z $NOTIFY_EXTRA#$NOTIFY_EXTRA_PR: notified needs-human at def5678 (msg 5502)"
NOTIFY_RUN_LOG="2026-08-08T12:00:00Z notify run start
$NOTIFY_WORK_LINE
$NOTIFY_EXTRA_LINE
2026-08-08T12:00:03Z sweep done — 2 repos, 2 flagged, 2 pending
2026-08-08T12:00:03Z notify run end"

notify_union() {
  rehearsal_notify_union_from_log \
    "$NOTIFY_WORK" "$NOTIFY_WORK_PR" "$NOTIFY_EXTRA" "$NOTIFY_EXTRA_PR" "$1"
}

notify_out="$(notify_union "$NOTIFY_RUN_LOG" 2>&1)"
notify_rc=$?
t notify-union-both-halves-on-one-run-rc 0 "$notify_rc"
t notify-union-both-halves-say-nothing "" "$notify_out"

# THE required mutation: the pre-#316 shadowing behaviour, staged against the
# input the assertion reads. notify-repos.txt used to REPLACE repos.txt, so
# the half that disappears is the work registry's — and a leg asserting only
# the notify half would pass the bug unchanged.
NOTIFY_SHADOW_LOG="${NOTIFY_RUN_LOG/"$NOTIFY_WORK_LINE"$'\n'/}"
notify_out="$(notify_union "$NOTIFY_SHADOW_LOG" 2>&1)"
notify_rc=$?
t notify-union-pre-316-shadow-mutation-reds 5 "$notify_rc"
case "$notify_out" in
  *"$NOTIFY_WORK#$NOTIFY_WORK_PR (repos.txt half)"*) r1=named ;;
  *) r1=missing ;;
esac
t notify-union-shadow-failure-names-the-missing-repo named "$r1"

NOTIFY_EXTRA_DROPPED_LOG="${NOTIFY_RUN_LOG/"$NOTIFY_EXTRA_LINE"$'\n'/}"
notify_out="$(notify_union "$NOTIFY_EXTRA_DROPPED_LOG" 2>&1)"
notify_rc=$?
t notify-union-notify-half-dropped-reds 6 "$notify_rc"
case "$notify_out" in
  *"$NOTIFY_EXTRA#$NOTIFY_EXTRA_PR (notify-repos.txt half)"*) r1=named ;;
  *) r1=missing ;;
esac
t notify-union-notify-half-failure-names-the-missing-repo named "$r1"

notify_rc=0
notify_union "2026-08-08T12:00:00Z notify run start
2026-08-08T12:00:03Z sweep done — 2 repos, 0 flagged, 0 pending
2026-08-08T12:00:03Z notify run end" >/dev/null 2>&1 || notify_rc=$?
t notify-union-neither-half-reds 7 "$notify_rc"

# "On the same tick" is the assertion, not "eventually both". Two runs a tick
# apart satisfy every per-repo grep and are exactly what a shadowing notifier
# alternating its watch set would produce.
NOTIFY_TWO_RUN_LOG="2026-08-08T12:00:00Z notify run start
$NOTIFY_WORK_LINE
2026-08-08T12:00:03Z sweep done — 1 repos, 1 flagged, 1 pending
2026-08-08T12:00:03Z notify run end
2026-08-08T12:05:00Z notify run start
$NOTIFY_EXTRA_LINE
2026-08-08T12:05:03Z sweep done — 1 repos, 1 flagged, 2 pending
2026-08-08T12:05:03Z notify run end"
notify_out="$(notify_union "$NOTIFY_TWO_RUN_LOG" 2>&1)"
notify_rc=$?
t notify-union-split-across-two-ticks-reds 5 "$notify_rc"

# A send that failed still writes the sweep's line, with no message id. The
# criterion is that the notification REACHED the operator.
notify_rc=0
notify_union "${NOTIFY_RUN_LOG/(msg 5501)/(msg none)}" >/dev/null 2>&1 || notify_rc=$?
t notify-union-unsent-message-is-not-a-delivery 5 "$notify_rc"

notify_rc=0
notify_union "2026-08-08T12:00:00Z notify run start
$NOTIFY_WORK_LINE
$NOTIFY_EXTRA_LINE" >/dev/null 2>&1 || notify_rc=$?
t notify-union-unterminated-run-is-no-run 7 "$notify_rc"

t notify-last-run-is-the-last-complete-one "$NOTIFY_EXTRA_LINE" \
  "$(rehearsal_notify_last_run_from_log "$NOTIFY_TWO_RUN_LOG" | sed -n '2p')"

# Containment, read off the notifier's own count of what it swept: a fleet
# repository surviving in notify-repos.txt shows up here and nowhere else.
if rehearsal_notify_watch_set_is_from_log 2 "$NOTIFY_RUN_LOG"; then r1=contained; else r1=WRONG; fi
t notify-watch-set-is-the-two-sandboxes contained "$r1"
if rehearsal_notify_watch_set_is_from_log 2 \
    "${NOTIFY_RUN_LOG/sweep done — 2 repos,/sweep done — 7 repos,}"; then
  r1=WRONG
else
  r1=refused
fi
t notify-watch-set-fleet-leak-mutation-reds refused "$r1"

# The interlock, re-asserted: the union widens the watch set and never the
# work set.
if rehearsal_notify_work_registry_intact "$NOTIFY_WORK" "$NOTIFY_WORK" "$NOTIFY_WORK"; then
  r1=intact
else
  r1=WRONG
fi
t notify-work-registry-intact intact "$r1"
notify_rc=0
rehearsal_notify_work_registry_intact "$NOTIFY_WORK" "$NOTIFY_WORK" \
  "$NOTIFY_WORK
heavy-duty/crew" >/dev/null 2>&1 || notify_rc=$?
t notify-work-registry-moved-reds 5 "$notify_rc"
notify_rc=0
rehearsal_notify_work_registry_intact "$NOTIFY_WORK" \
  "$NOTIFY_WORK
heavy-duty/crew" "$NOTIFY_WORK
heavy-duty/crew" >/dev/null 2>&1 || notify_rc=$?
t notify-work-registry-already-wide-reds 6 "$notify_rc"

# The interlock's rule applied to the second file.
NOTIFY_PRE_DRILL="heavy-duty/crew
heavy-duty/ceremony"
if rehearsal_notify_candidate_is_safe "$NOTIFY_EXTRA" "$NOTIFY_WORK" "$NOTIFY_PRE_DRILL"; then
  r1=safe
else
  r1=WRONG
fi
t notify-candidate-minted-sandbox-is-safe safe "$r1"
notify_rc=0
rehearsal_notify_candidate_is_safe not-a-slug "$NOTIFY_WORK" "$NOTIFY_PRE_DRILL" >/dev/null 2>&1 || notify_rc=$?
t notify-candidate-malformed-refused 5 "$notify_rc"
notify_rc=0
rehearsal_notify_candidate_is_safe "$NOTIFY_WORK" "$NOTIFY_WORK" "$NOTIFY_PRE_DRILL" >/dev/null 2>&1 || notify_rc=$?
t notify-candidate-work-sandbox-refused 6 "$notify_rc"
notify_out="$(rehearsal_notify_candidate_is_safe heavy-duty/ceremony "$NOTIFY_WORK" "$NOTIFY_PRE_DRILL" 2>&1)"
notify_rc=$?
t notify-candidate-pre-drill-registry-refused 7 "$notify_rc"
case "$notify_out" in
  *"heavy-duty/ceremony is named in this host's pre-drill registry"*) r1=named ;;
  *) r1=missing ;;
esac
t notify-candidate-refusal-names-the-repo named "$r1"

# --- the leg, driven under a stubbed bx() ---------------------------------
NOTIFY_BX_CALLS="$TMP/rehearsal-notify-bx-calls"
NOTIFY_READS="$TMP/rehearsal-notify-work-reads"
NOTIFY_NOTIFY_READS="$TMP/rehearsal-notify-watch-reads"
# Box-side paths: these tildes are expanded by the BOX's login shell inside
# bx(), which is the whole reason the drill stores them unexpanded.
# shellcheck disable=SC2088
NOTIFY_BACKUP_PATH='~/duty/notify-repos.txt.pre-drill-99'
# shellcheck disable=SC2088
NOTIFY_WORK_BACKUP_PATH='~/duty/repos.txt.pre-drill-99'
notify_snap_reply() {  # $1 present|absent|<anything else = the box did not answer>, $2 contents
  case "$1" in
    present) printf 'present\n'; [ -n "$2" ] && printf '%s\n' "$2"; return 0 ;;
    absent)  printf 'absent\n'; return 0 ;;
    *)       return 255 ;;
  esac
}
notify_stub_bx() {  # $1 the box command, $2 how the second repos.txt read answers
  local n
  printf '%s\n' "$1" >>"$NOTIFY_BX_CALLS"
  case "$1" in
    *getMe*)               printf 'ok\n' ;;
    *fleet.defaults.conf*) printf 'state:needs-human\n' ;;
    # The interlock's backup of the work registry, read through the same
    # three-state snapshot as everything else — this is the read the notify
    # half's safety check is made of. Matched BEFORE the plain repos.txt read
    # below, whose pattern the snapshot's own `cat ~/duty/repos.txt.pre-drill-99`
    # would otherwise match first.
    *"-e ~/duty/repos.txt.pre-drill"*)
      notify_snap_reply "$NOTIFY_WORK_BACKUP_STATE" "$NOTIFY_WORK_BACKUP_TEXT" ;;
    *"cat ~/duty/repos.txt"*)
      n="$(( $(cat "$NOTIFY_READS") + 1 ))"
      printf '%s\n' "$n" >"$NOTIFY_READS"
      if [ "$n" -le 1 ] || [ "$NOTIFY_SECOND_READ" = same ]; then
        printf '%s\n' "$NOTIFY_WORK"
      else
        printf '%s\nheavy-duty/crew\n' "$NOTIFY_WORK"
      fi ;;
    # The three-state read of notify-repos.txt, answered as a real box would:
    # `present` with the contents, `present` alone for a file that exists and
    # is empty, `absent`, or a box that does not answer at all.
    #
    # Counted, because the leg reads this file on both sides of its own write:
    # reads 1 (the pre-drill capture) and 2 (the writer's absence probe) are
    # the pre-drill box, and the read-back in the restore check is the box
    # AFTER teardown. The stub restores nothing, so the default post state is a
    # file that is present and empty — which is exactly what the old
    # `cat … || true` read-back reported on every path, and what the two
    # capture cases below are asserting against.
    *"-e ~/duty/notify-repos.txt"*)
      n="$(( $(cat "$NOTIFY_NOTIFY_READS") + 1 ))"
      printf '%s\n' "$n" >"$NOTIFY_NOTIFY_READS"
      if [ "$n" -le 2 ]; then
        notify_snap_reply "$NOTIFY_PRE_STATE" "$NOTIFY_PRE_TEXT"
      else
        notify_snap_reply "$NOTIFY_POST_STATE" "$NOTIFY_POST_TEXT"
      fi ;;
    *) : ;;
  esac
}
notify_run_leg() {  # $1 how the post-write repos.txt read answers
  NOTIFY_SECOND_READ="$1"
  NOTIFY_PRE_STATE="${2:-present}"
  NOTIFY_PRE_TEXT="${3:-}"
  NOTIFY_WORK_BACKUP_STATE="${4:-present}"
  NOTIFY_WORK_BACKUP_TEXT="$NOTIFY_PRE_DRILL"
  NOTIFY_POST_STATE="${5:-present}"
  NOTIFY_POST_TEXT=""
  : >"$NOTIFY_BX_CALLS"
  printf '0\n' >"$NOTIFY_READS"
  printf '0\n' >"$NOTIFY_NOTIFY_READS"
  REHEARSAL_NOTIFY_BACKUP=""
  REHEARSAL_NOTIFY_ABSENT=0
  (
    REPOS_BACKUP="$NOTIFY_WORK_BACKUP_PATH"
    bx() { notify_stub_bx "$1"; }
    gh() { case "$1 $2" in "repo view") return 0 ;; *) return 2 ;; esac; }
    ok()   { printf 'ok   %s\n' "$1"; }
    fail() { printf 'FAIL %s\n' "$1"; }
    skip() { printf 'skip %s\n' "$1"; }
    rehearsal_notify_drill "$NOTIFY_WORK" owner reviewer 2>&1
    printf 'rc=%s\n' "$?"
  )
}

# Must fail: a leg that widened repos.txt reds and ABORTS — the interlock
# outranks the coverage, so the round never reaches the union it came for.
notify_out="$(notify_run_leg widened)"
t notify-widened-work-registry-aborts-the-round "rc=2" "$(tail -n 1 <<<"$notify_out")"
t notify-widened-work-registry-reds-by-name 1 \
  "$(grep -cF 'FAIL notify: repos.txt unchanged' <<<"$notify_out")"
t notify-widened-work-registry-never-reaches-the-union 0 \
  "$(grep -cF 'notify: both halves of the union' <<<"$notify_out")"
t notify-widened-work-registry-runs-no-notify-tick 0 \
  "$(grep -cF 'tick.sh notify' "$NOTIFY_BX_CALLS")"

# The same leg with a stable registry gets past the interlock and restores
# both files on the way out.
notify_out="$(notify_run_leg same)"
t notify-stable-work-registry-passes-the-interlock 1 \
  "$(grep -cF 'ok   notify: repos.txt unchanged' <<<"$notify_out")"
t notify-stable-work-registry-restores-both 1 \
  "$(grep -cF 'ok   notify: teardown restored both registries' <<<"$notify_out")"
t notify-write-replaces-the-fleet-notify-list 1 \
  "$(grep -cF "printf '%s\\n' '$NOTIFY_WORK-notify' > ~/duty/notify-repos.txt" "$NOTIFY_BX_CALLS")"

# A box that shipped a real notify-repos.txt is captured as those bytes, not
# as the empty string a `cat … || true` used to hand back. Proven where it
# matters: the leg's own restore comparison, whose stub puts nothing back, now
# NOTICES — under the old capture it compared "" against "" and passed.
notify_out="$(notify_run_leg same present 'heavy-duty/ceremony')"
t notify-pre-drill-capture-keeps-the-fleet-bytes 1 \
  "$(grep -cF 'FAIL notify: teardown restored both registries' <<<"$notify_out")"
notify_out="$(notify_run_leg same present)"
t notify-pre-drill-capture-empty-file-is-not-a-mismatch 1 \
  "$(grep -cF 'ok   notify: teardown restored both registries' <<<"$notify_out")"

# Must fail: the box stops answering when the leg reads notify-repos.txt back
# after its own restore. The pre-drill file here was present and EMPTY, which
# is the one shape the old `cat … || true` read-back could not tell from
# silence — "" compared equal to "" and the leg reported both registries
# restored, on a box nobody had heard from. The authoritative comparison is
# rehearsal_cleanup's, but this one runs where the leg can still report and it
# should not be the weaker read of the two (claude-bot, round 3).
notify_out="$(notify_run_leg same present '' present unanswerable)"
t notify-in-leg-restore-unanswerable-read-is-not-empty-bytes 1 \
  "$(grep -cF 'FAIL notify: teardown restored both registries' <<<"$notify_out")"
t notify-in-leg-restore-unanswerable-read-is-never-a-pass 0 \
  "$(grep -cF 'ok   notify: teardown restored both registries' <<<"$notify_out")"

# Must fail: the box does not answer when asked what notify-repos.txt held.
# The old read was `cat … 2>/dev/null || true`, so this arrived as empty bytes
# with CAPTURED=1 — and teardown then compared the restored fleet registry
# against "" and passed. Nothing may be written on this path: the absence
# branch of the probe is what licenses teardown's `rm -f`.
notify_out="$(notify_run_leg same unanswerable)"
t notify-unreadable-pre-drill-registry-reds 1 \
  "$(grep -cF 'FAIL notify: the box could not be asked what notify-repos.txt held before the drill' <<<"$notify_out")"
t notify-unreadable-pre-drill-registry-emits-no-ok-union 0 \
  "$(grep -cF 'notify: both halves of the union' <<<"$notify_out")"
t notify-unreadable-pre-drill-registry-writes-nothing 0 \
  "$(grep -cF "> ~/duty/notify-repos.txt" "$NOTIFY_BX_CALLS")"
t notify-unreadable-pre-drill-registry-runs-no-notify-tick 0 \
  "$(grep -cF 'tick.sh notify' "$NOTIFY_BX_CALLS")"

# Must fail: the guard that refuses fleet repositories cannot read the half of
# the host's watch set that the interlock put aside. The read was
# `cat $REPOS_BACKUP ~/duty/notify-repos.txt 2>/dev/null || true` with a caller
# that took the output and no status, so a missing or unreadable backup handed
# the check a SHORTER list at rc 0 — and a check that silently narrows to what
# it can still read is not the refusal the criterion asks for. Nothing may be
# written on this path: the refusal has to land before the registry write.
for notify_backup_state in unanswerable absent; do
  notify_out="$(notify_run_leg same present '' "$notify_backup_state")"
  t "notify-unvouched-work-backup-$notify_backup_state-reds" 1 \
    "$(grep -cF "FAIL notify: the host's pre-drill registries can be read before the notify half is chosen" <<<"$notify_out")"
  t "notify-unvouched-work-backup-$notify_backup_state-writes-nothing" 0 \
    "$(grep -cF "> ~/duty/notify-repos.txt" "$NOTIFY_BX_CALLS")"
  t "notify-unvouched-work-backup-$notify_backup_state-runs-no-notify-tick" 0 \
    "$(grep -cF 'tick.sh notify' "$NOTIFY_BX_CALLS")"
  t "notify-unvouched-work-backup-$notify_backup_state-emits-no-ok-union" 0 \
    "$(grep -cF 'notify: both halves of the union' <<<"$notify_out")"
  t "notify-unvouched-work-backup-$notify_backup_state-mints-no-second-sandbox-write" 0 \
    "$(grep -cF "printf '%s\\n' '$NOTIFY_WORK-notify' > ~/duty/notify-repos.txt" "$NOTIFY_BX_CALLS")"
done
# The round says which, in the verdict block below where the leg's own verdicts
# are read: notify-verdict-unvouched-work-backup-is-a-fail.

# The list the guard reads is really BOTH halves. A repository named only in
# the pre-drill repos.txt backup is refused as the notify candidate, which is
# the half a partial read used to drop.
notify_pre_drill_probe() {  # $1 candidate, $2 backup state, $3 handle: set|unset
  local cand="$1" state="$2" handle="${3:-set}" notify_pre
  (
    NOTIFY_PROBE_STATE="$state"
    REPOS_BACKUP=""
    [ "$handle" = set ] && REPOS_BACKUP="$NOTIFY_WORK_BACKUP_PATH"
    bx() {
      case "$1" in
        *"-e ~/duty/repos.txt.pre-drill"*) notify_snap_reply "$NOTIFY_PROBE_STATE" 'heavy-duty/rig' ;;
        *) return 255 ;;
      esac
    }
    if ! notify_pre="$(rehearsal_notify_pre_drill_registry 'heavy-duty/ceremony' 2>/dev/null)"; then
      printf 'refused\n'
      exit 0
    fi
    rehearsal_notify_candidate_is_safe "$cand" "$NOTIFY_WORK" "$notify_pre" >/dev/null 2>&1
    printf 'rc=%s\n' "$?"
  )
}
t notify-pre-drill-union-refuses-the-work-half "rc=7" \
  "$(notify_pre_drill_probe heavy-duty/rig present)"
t notify-pre-drill-union-refuses-the-notify-half "rc=7" \
  "$(notify_pre_drill_probe heavy-duty/ceremony present)"
t notify-pre-drill-union-passes-a-minted-sandbox "rc=0" \
  "$(notify_pre_drill_probe "$NOTIFY_EXTRA" present)"
t notify-pre-drill-union-refuses-to-answer-unvouched refused \
  "$(notify_pre_drill_probe heavy-duty/rig unanswerable)"
t notify-pre-drill-union-refuses-to-answer-when-the-backup-is-gone refused \
  "$(notify_pre_drill_probe heavy-duty/rig absent)"
t notify-pre-drill-union-refuses-to-answer-with-no-handle refused \
  "$(notify_pre_drill_probe heavy-duty/rig present unset)"
unset -f notify_pre_drill_probe

# The same refusal at the level of the writer itself, which is where the
# `rm -f` is decided: an unanswerable probe leaves no backup path behind, so
# teardown has nothing to restore and nothing to delete.
(
  bx() { return 255; }
  REHEARSAL_NOTIFY_ABSENT=0
  rehearsal_notify_write_registry "$NOTIFY_EXTRA" >/dev/null 2>&1
  printf 'rc=%s absent=%s backup=[%s]\n' \
    "$?" "$REHEARSAL_NOTIFY_ABSENT" "$REHEARSAL_NOTIFY_BACKUP"
) >"$TMP/notify-write-unanswerable"
t notify-write-unanswerable-probe-refuses 'rc=1 absent=0 backup=[]' \
  "$(cat "$TMP/notify-write-unanswerable")"

# --- the operator-channel preflight, against a stubbed Telegram -----------
#
# The preflight has two halves and they fail apart. `getMe` answers "is this
# token a bot"; what the leg needs is that the bot can reach the chat the
# engine actually sends to (`CHAT="$(cat "$HOME/.tg_chat_id")"`,
# shared/bin/notify.sh:64). Probing only the first meant a valid token on a
# missing, wrong, or inaccessible chat returned `ok`, staged both fixtures,
# and had its `(msg none)` deliveries graded as a LEG FAILURE — where #423
# says an unreachable operator channel is a named skip and nothing else
# (codex-bot, round 4).
#
# Driven by EXECUTING the box-side script under a fake HOME with `curl`
# shimmed, not by grepping its text: the question is which requests it makes
# and what it concludes from each answer. Still no network — the shim is on
# PATH ahead of the real binary and every reply is local.
NOTIFY_CHAN_HOME="$TMP/notify-channel-home"
NOTIFY_CHAN_SHIM="$TMP/notify-channel-shim"
NOTIFY_CHAN_CURL="$TMP/notify-channel-curl-calls"
mkdir -p "$NOTIFY_CHAN_HOME" "$NOTIFY_CHAN_SHIM"
cat >"$NOTIFY_CHAN_SHIM/curl" <<'NOTIFY_CURL_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$NOTIFY_CHAN_CURL"
url=""
for arg in "$@"; do case "$arg" in https://*) url="$arg" ;; esac; done
case "$url" in
  *getMe*)   state="$NOTIFY_CHAN_GETME" ;;
  *getChat*) state="$NOTIFY_CHAN_GETCHAT" ;;
  *)         state=ok ;;
esac
case "$state" in
  transport) exit 7 ;;
  refused)   printf '{"ok":false,"description":"stub refusal"}\n' ;;
  *)         printf '{"ok":true,"result":{"id":-100200}}\n' ;;
esac
NOTIFY_CURL_STUB
chmod +x "$NOTIFY_CHAN_SHIM/curl"
export NOTIFY_CHAN_CURL
NOTIFY_CHAN_ID='-1002003004'
notify_channel_probe() {  # $1 token bytes|missing, $2 chat bytes|missing, $3 getMe, $4 getChat
  if [ "$1" = missing ]; then rm -f "$NOTIFY_CHAN_HOME/.tg_bot_token"
  else printf '%s' "$1" >"$NOTIFY_CHAN_HOME/.tg_bot_token"; fi
  if [ "$2" = missing ]; then rm -f "$NOTIFY_CHAN_HOME/.tg_chat_id"
  else printf '%s' "$2" >"$NOTIFY_CHAN_HOME/.tg_chat_id"; fi
  : >"$NOTIFY_CHAN_CURL"
  (
    export NOTIFY_CHAN_GETME="${3:-ok}" NOTIFY_CHAN_GETCHAT="${4:-ok}"
    bx() { HOME="$NOTIFY_CHAN_HOME" PATH="$NOTIFY_CHAN_SHIM:$PATH" bash -c "$1"; }
    rehearsal_notify_channel_status
  )
}

notify_chan="$(notify_channel_probe tok-abc "$NOTIFY_CHAN_ID" ok ok)"
t notify-channel-token-and-chat-both-good ok "$notify_chan"
t notify-channel-probes-the-configured-chat 1 \
  "$(grep -cF "chat_id=$NOTIFY_CHAN_ID" "$NOTIFY_CHAN_CURL")"
t notify-channel-chat-probe-is-a-read 0 \
  "$(grep -cF sendMessage "$NOTIFY_CHAN_CURL")"

# The case the whole point turns on: the token is unimpeachable and the chat
# is not. `getMe` alone cannot tell this from a healthy channel.
notify_chan="$(notify_channel_probe tok-abc "$NOTIFY_CHAN_ID" ok refused)"
t notify-channel-valid-token-unreachable-chat-is-not-ok chat-unreachable "$notify_chan"
t notify-channel-valid-token-unreachable-chat-asked-both 2 \
  "$(grep -c . "$NOTIFY_CHAN_CURL")"

# …and its converse, so the two reasons keep distinct subjects: a refused
# token is `rejected`, and the chat is never probed with a token already known
# to be bad.
notify_chan="$(notify_channel_probe tok-abc "$NOTIFY_CHAN_ID" refused ok)"
t notify-channel-refused-token-is-rejected rejected "$notify_chan"
t notify-channel-refused-token-never-probes-the-chat 0 \
  "$(grep -cF getChat "$NOTIFY_CHAN_CURL")"

t notify-channel-transport-failure-is-unreachable unreachable \
  "$(notify_channel_probe tok-abc "$NOTIFY_CHAN_ID" transport ok)"
t notify-channel-chat-transport-failure-is-unreachable unreachable \
  "$(notify_channel_probe tok-abc "$NOTIFY_CHAN_ID" ok transport)"
t notify-channel-missing-token-is-no-credentials no-credentials \
  "$(notify_channel_probe missing "$NOTIFY_CHAN_ID" ok ok)"
t notify-channel-missing-chat-id-is-no-credentials no-credentials \
  "$(notify_channel_probe tok-abc missing ok ok)"

# A readable file holding nothing is not a credential: carried into the
# request it would have asked Telegram about the empty chat id and read the
# refusal as `chat-unreachable`, which names the wrong fault.
notify_chan="$(notify_channel_probe tok-abc "" ok ok)"
t notify-channel-empty-chat-id-is-no-credentials no-credentials "$notify_chan"
t notify-channel-empty-chat-id-asks-nothing 0 "$(grep -c . "$NOTIFY_CHAN_CURL")"
notify_chan="$(notify_channel_probe "" "$NOTIFY_CHAN_ID" ok ok)"
t notify-channel-empty-token-is-no-credentials no-credentials "$notify_chan"
t notify-channel-empty-token-asks-nothing 0 "$(grep -c . "$NOTIFY_CHAN_CURL")"
unset -f notify_channel_probe

# The new reason travels the same road as the old ones: a skip naming it, no
# ok row anywhere in the leg, and no tick.
notify_out="$(
  bx() { printf 'chat-unreachable\n'; }
  ok()   { printf 'ok   %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  skip() { printf 'skip %s\n' "$1"; }
  rehearsal_notify_drill "$NOTIFY_WORK" owner reviewer 2>&1
  printf 'rc=%s\n' "$?"
)"
t notify-unreachable-chat-rc "rc=0" "$(tail -n 1 <<<"$notify_out")"
t notify-unreachable-chat-skips-with-its-reason 1 \
  "$(grep -cF 'skip notify: union over repos.txt and notify-repos.txt (operator channel unreachable on this host: chat-unreachable)' <<<"$notify_out")"
t notify-unreachable-chat-is-never-a-pass 0 "$(grep -c '^ok   ' <<<"$notify_out")"

# Must fail (recorded, not hidden): an unreachable channel is a visible skip
# naming the reason, and never an ok.
notify_out="$(
  bx() { printf 'no-credentials\n'; }
  ok()   { printf 'ok   %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  skip() { printf 'skip %s\n' "$1"; }
  rehearsal_notify_drill "$NOTIFY_WORK" owner reviewer 2>&1
  printf 'rc=%s\n' "$?"
)"
t notify-unreachable-channel-rc "rc=0" "$(tail -n 1 <<<"$notify_out")"
t notify-unreachable-channel-skips-with-its-reason 1 \
  "$(grep -cF 'skip notify: union over repos.txt and notify-repos.txt (operator channel unreachable on this host: no-credentials)' <<<"$notify_out")"
t notify-unreachable-channel-is-never-a-pass 0 "$(grep -c '^ok   ' <<<"$notify_out")"

notify_out="$(
  bx() { printf 'ok\n'; }
  skip() { printf 'skip %s\n' "$1"; }
  REHEARSAL_NOTIFY_DRILL=0 rehearsal_notify_drill "$NOTIFY_WORK" owner reviewer 2>&1
)"
t notify-opt-out-skips-the-leg 1 \
  "$(grep -cF 'skip notify: union over repos.txt and notify-repos.txt (--no-notify-drill)' <<<"$notify_out")"

# Restore is by pre-drill STATE, not by rewriting a default: a file the leg
# created is removed, one it replaced is moved back.
: >"$NOTIFY_BX_CALLS"
REHEARSAL_NOTIFY_BACKUP="$NOTIFY_BACKUP_PATH"
REHEARSAL_NOTIFY_ABSENT=1
bx() { printf '%s\n' "$1" >>"$NOTIFY_BX_CALLS"; }
rehearsal_notify_restore_registry
t notify-restore-removes-a-file-the-leg-created 1 \
  "$(grep -cF 'rm -f ~/duty/notify-repos.txt' "$NOTIFY_BX_CALLS")"
t notify-restore-clears-its-backup-handle "" "$REHEARSAL_NOTIFY_BACKUP"
: >"$NOTIFY_BX_CALLS"
REHEARSAL_NOTIFY_BACKUP="$NOTIFY_BACKUP_PATH"
REHEARSAL_NOTIFY_ABSENT=0
rehearsal_notify_restore_registry
t notify-restore-moves-the-pre-drill-file-back 1 \
  "$(grep -cF 'mv ~/duty/notify-repos.txt.pre-drill-99 ~/duty/notify-repos.txt' "$NOTIFY_BX_CALLS")"
: >"$NOTIFY_BX_CALLS"
REHEARSAL_NOTIFY_BACKUP=""
rehearsal_notify_restore_registry
t notify-restore-is-a-noop-when-the-leg-never-wrote 0 \
  "$(wc -l <"$NOTIFY_BX_CALLS" | tr -d ' ')"

# A handoff fixture is recorded by the CALLER, because the stager is read
# through a command substitution and a subshell's list would be lost exactly
# where a killed run needs it. Left open, these occupy the builder slot on a
# host whose gh identity is also the box's.
REHEARSAL_NOTIFY_FIXTURES=""
rehearsal_notify_record_fixture "$NOTIFY_WORK" "$NOTIFY_WORK_PR"
rehearsal_notify_record_fixture "$NOTIFY_EXTRA" "$NOTIFY_EXTRA_PR"
: >"$NOTIFY_BX_CALLS"
gh() { case "$1 $2" in "api -X") printf '%s\n' "$*" >>"$NOTIFY_BX_CALLS" ;; *) return 2 ;; esac; }
rehearsal_notify_close_fixtures
t notify-fixture-teardown-closes-both 2 "$(wc -l <"$NOTIFY_BX_CALLS" | tr -d ' ')"
t notify-fixture-teardown-closes-the-work-half 1 \
  "$(grep -cF "repos/$NOTIFY_WORK/pulls/$NOTIFY_WORK_PR" "$NOTIFY_BX_CALLS")"
t notify-fixture-teardown-closes-the-notify-half 1 \
  "$(grep -cF "repos/$NOTIFY_EXTRA/pulls/$NOTIFY_EXTRA_PR" "$NOTIFY_BX_CALLS")"
t notify-fixture-teardown-clears-the-list "" "$REHEARSAL_NOTIFY_FIXTURES"
: >"$NOTIFY_BX_CALLS"
rehearsal_notify_close_fixtures
t notify-fixture-teardown-is-idempotent 0 "$(wc -l <"$NOTIFY_BX_CALLS" | tr -d ' ')"
unset -f gh

# --- a fixture that exists survives whatever failed after it ---------------
#
# Two ways the round-4 review found an open handoff PR escaping the list that
# exists to close it (codex-bot):
#
#   1. the stager printed its number only after the label steps, so a label
#      application that failed returned empty — the caller recorded nothing
#      and the PR created a moment earlier was open with nobody holding it;
#   2. close_fixtures cleared the WHOLE list even when a PATCH failed, so the
#      EXIT pass inherited an empty list and retried nothing.
#
# Both are driven here with a gh stub that fails exactly one step.
NOTIFY_GH_CALLS="$TMP/notify-gh-calls"
NOTIFY_GH_PR_SEQ="$TMP/notify-gh-pr-seq"
NOTIFY_GH_FAIL_AT=""
NOTIFY_GH_CLOSE_FAIL=""
printf '0\n' >"$NOTIFY_GH_PR_SEQ"
notify_gh_stub() {
  local n
  printf '%s\n' "$*" >>"$NOTIFY_GH_CALLS"
  case "$*" in
    "repo view "*|"repo create "*) return 0 ;;
    *" -X PATCH "*)
      if [ -n "$NOTIFY_GH_CLOSE_FAIL" ]; then
        case "$*" in *"$NOTIFY_GH_CLOSE_FAIL"*) return 1 ;; esac
      fi
      return 0 ;;
    *git/ref/heads/main*) printf 'deadbeefdeadbeefdeadbeef\n'; return 0 ;;
    # Matched before the repository-level label creation below, whose pattern
    # is a prefix of this one.
    *issues/*/labels*)
      [ "$NOTIFY_GH_FAIL_AT" = label ] && return 1
      return 0 ;;
    *"/pulls -f title="*)
      n="$(( $(cat "$NOTIFY_GH_PR_SEQ") + 1 ))"
      printf '%s\n' "$n" >"$NOTIFY_GH_PR_SEQ"
      [ "$NOTIFY_GH_FAIL_AT" = create ] && return 1
      printf '%s\n' "$n"
      return 0 ;;
    *) return 0 ;;
  esac
}

# The stager itself: a number the caller can act on, and a status that still
# says the fixture is not usable as a notifiable event.
(
  NOTIFY_GH_FAIL_AT=label
  : >"$NOTIFY_GH_CALLS"
  printf '0\n' >"$NOTIFY_GH_PR_SEQ"
  gh() { notify_gh_stub "$@"; }
  notify_staged="$(rehearsal_notify_stage_handoff_pr owner/sandbox slug state:needs-human)"
  printf 'rc=%s pr=[%s]\n' "$?" "$notify_staged"
) >"$TMP/notify-stage-label-failure" 2>&1
t notify-stage-label-failure-still-yields-the-number 'rc=1 pr=[1]' \
  "$(cat "$TMP/notify-stage-label-failure")"
(
  NOTIFY_GH_FAIL_AT=create
  : >"$NOTIFY_GH_CALLS"
  printf '0\n' >"$NOTIFY_GH_PR_SEQ"
  gh() { notify_gh_stub "$@"; }
  notify_staged="$(rehearsal_notify_stage_handoff_pr owner/sandbox slug state:needs-human)"
  printf 'rc=%s pr=[%s]\n' "$?" "$notify_staged"
) >"$TMP/notify-stage-create-failure" 2>&1
t notify-stage-create-failure-has-nothing-to-track 'rc=1 pr=[]' \
  "$(cat "$TMP/notify-stage-create-failure")"

# The leg around it: a labelling failure grades the staging red AND closes the
# PR it created. Under the round-4 code the PATCH below never happened.
notify_stage_run() {  # $1 the gh step that fails, $2 the close that fails
  NOTIFY_SECOND_READ=same
  NOTIFY_PRE_STATE=present
  NOTIFY_PRE_TEXT=""
  NOTIFY_WORK_BACKUP_STATE=present
  NOTIFY_WORK_BACKUP_TEXT="$NOTIFY_PRE_DRILL"
  NOTIFY_POST_STATE=present
  NOTIFY_POST_TEXT=""
  : >"$NOTIFY_BX_CALLS"
  : >"$NOTIFY_GH_CALLS"
  printf '0\n' >"$NOTIFY_READS"
  printf '0\n' >"$NOTIFY_NOTIFY_READS"
  printf '0\n' >"$NOTIFY_GH_PR_SEQ"
  REHEARSAL_NOTIFY_BACKUP=""
  REHEARSAL_NOTIFY_ABSENT=0
  REHEARSAL_NOTIFY_FIXTURES=""
  (
    REPOS_BACKUP="$NOTIFY_WORK_BACKUP_PATH"
    NOTIFY_GH_FAIL_AT="${1:-}"
    NOTIFY_GH_CLOSE_FAIL="${2:-}"
    bx() { notify_stub_bx "$1"; }
    gh() { notify_gh_stub "$@"; }
    ok()   { printf 'ok   %s\n' "$1"; }
    fail() { printf 'FAIL %s\n' "$1"; }
    skip() { printf 'skip %s\n' "$1"; }
    rehearsal_notify_drill "$NOTIFY_WORK" owner reviewer >/dev/null 2>&1
    printf 'fixture-rows=%s\n' "$(grep -c . <<<"$REHEARSAL_NOTIFY_FIXTURES")"
    printf 'fixtures=[%s]\n' \
      "$(grep . <<<"$REHEARSAL_NOTIFY_FIXTURES" | paste -sd';' -)"
  )
}

notify_out="$(notify_stage_run label)"
t notify-fixture-unlabelled-pr-is-closed-by-the-leg 1 \
  "$(grep -cF "api -X PATCH repos/$NOTIFY_WORK/pulls/1 -f state=closed" "$NOTIFY_GH_CALLS")"
t notify-fixture-unlabelled-pr-in-the-notify-half-is-closed-too 1 \
  "$(grep -cF "api -X PATCH repos/$NOTIFY_EXTRA/pulls/2 -f state=closed" "$NOTIFY_GH_CALLS")"
t notify-fixture-unlabelled-pr-leaves-nothing-open 'fixture-rows=0' \
  "$(grep -F 'fixture-rows=' <<<"$notify_out")"

# A PR that was never created is not tracked and not closed: the list holds
# objects that exist, and nothing else.
notify_out="$(notify_stage_run create)"
t notify-fixture-uncreated-pr-is-never-closed 0 \
  "$(grep -cF 'api -X PATCH' "$NOTIFY_GH_CALLS")"
t notify-fixture-uncreated-pr-is-not-tracked 'fixture-rows=0' \
  "$(grep -F 'fixture-rows=' <<<"$notify_out")"

# A close that failed leaves its row behind for the EXIT pass, which is the
# only thing that can still retry it.
notify_out="$(notify_stage_run "" "pulls/2")"
t notify-fixture-failed-close-survives-the-leg 'fixture-rows=1' \
  "$(grep -F 'fixture-rows=' <<<"$notify_out")"
t notify-fixture-failed-close-survives-by-name "fixtures=[$NOTIFY_EXTRA 2]" \
  "$(grep -F 'fixtures=' <<<"$notify_out")"

# …and the retry itself, at the level of the closer: the row that failed is
# re-attempted and the rows that closed are not re-closed.
REHEARSAL_NOTIFY_FIXTURES=""
rehearsal_notify_record_fixture "$NOTIFY_WORK" "$NOTIFY_WORK_PR"
rehearsal_notify_record_fixture "$NOTIFY_EXTRA" "$NOTIFY_EXTRA_PR"
: >"$NOTIFY_GH_CALLS"
NOTIFY_GH_CLOSE_FAIL="pulls/$NOTIFY_EXTRA_PR"
gh() { notify_gh_stub "$@"; }
rehearsal_notify_close_fixtures 2>/dev/null
notify_close_rc=$?
t notify-fixture-failed-close-is-reported 1 "$notify_close_rc"
t notify-fixture-failed-close-stays-on-the-list "$NOTIFY_EXTRA $NOTIFY_EXTRA_PR" \
  "$(grep . <<<"$REHEARSAL_NOTIFY_FIXTURES")"
: >"$NOTIFY_GH_CALLS"
NOTIFY_GH_CLOSE_FAIL=""
rehearsal_notify_close_fixtures 2>/dev/null
t notify-fixture-failed-close-is-retried 1 \
  "$(grep -cF "repos/$NOTIFY_EXTRA/pulls/$NOTIFY_EXTRA_PR" "$NOTIFY_GH_CALLS")"
t notify-fixture-retry-does-not-reclose-the-closed-half 0 \
  "$(grep -cF "repos/$NOTIFY_WORK/pulls/$NOTIFY_WORK_PR" "$NOTIFY_GH_CALLS")"
t notify-fixture-retry-empties-the-list "" "$REHEARSAL_NOTIFY_FIXTURES"
unset -f gh notify_stage_run

# Both registries in ONE step: rehearsal_cleanup restores the notify half too,
# so an abnormal exit cannot leave a box watching a torn-down sandbox.
: >"$NOTIFY_BX_CALLS"
(
  # shellcheck source=drill/rehearsal-safety.sh
  source "$ROOT/drill/rehearsal-safety.sh"
  BOX_NAME=crew-drill-reviewer
  REPOS_BACKUP="$NOTIFY_WORK_BACKUP_PATH"
  REHEARSAL_NOTIFY_BACKUP="$NOTIFY_BACKUP_PATH"
  REHEARSAL_NOTIFY_ABSENT=0
  bx() { printf '%s\n' "$1" >>"$NOTIFY_BX_CALLS"; }
  rehearsal_cleanup 0
) >/dev/null 2>&1
t notify-cleanup-restores-the-notify-registry 1 \
  "$(grep -cF 'mv ~/duty/notify-repos.txt.pre-drill-99 ~/duty/notify-repos.txt' "$NOTIFY_BX_CALLS")"
t notify-cleanup-still-restores-the-work-registry 1 \
  "$(grep -cF 'mv ~/duty/repos.txt.pre-drill-99 ~/duty/repos.txt' "$NOTIFY_BX_CALLS")"
# The leg writes its OWN verdict where the round summary reads it — the first
# review round found the summary reading the ROLE's exit code, which is 0 both
# for a union asserted and for a channel-unreachable skip (#423).
NOTIFY_STATUS_FILE="$TMP/notify-verdicts"
REHEARSAL_NOTIFY_STATUS="$NOTIFY_STATUS_FILE"
notify_leg_verdicts() {  # $1 how the post-write repos.txt read answers
  NOTIFY_SECOND_READ="$1"
  NOTIFY_PRE_STATE="${2:-present}"
  NOTIFY_PRE_TEXT="${3:-}"
  NOTIFY_WORK_BACKUP_STATE="${4:-present}"
  NOTIFY_WORK_BACKUP_TEXT="$NOTIFY_PRE_DRILL"
  NOTIFY_POST_STATE=present
  NOTIFY_POST_TEXT=""
  : >"$NOTIFY_BX_CALLS"
  : >"$NOTIFY_STATUS_FILE"
  printf '0\n' >"$NOTIFY_READS"
  printf '0\n' >"$NOTIFY_NOTIFY_READS"
  REHEARSAL_NOTIFY_BACKUP=""
  REHEARSAL_NOTIFY_ABSENT=0
  REHEARSAL_NOTIFY_CAPTURED=0
  (
    ROLE=reviewer
    REPOS_BACKUP="$NOTIFY_WORK_BACKUP_PATH"
    bx() { notify_stub_bx "$1"; }
    gh() { case "$1 $2" in "repo view") return 0 ;; *) return 2 ;; esac; }
    ok() { :; }; fail() { :; }; skip() { :; }
    rehearsal_notify_drill "$NOTIFY_WORK" owner reviewer >/dev/null 2>&1
  )
  cat "$NOTIFY_STATUS_FILE"
}
notify_out="$(notify_leg_verdicts widened)"
t notify-verdict-widened-registry-is-a-fail 1 \
  "$(grep -cF 'reviewer fail repos.txt widened while the union was being staged' <<<"$notify_out")"
t notify-verdict-widened-registry-records-no-pass 0 "$(grep -c ' ok ' <<<"$notify_out")"
notify_out="$(notify_leg_verdicts same)"
t notify-verdict-unstageable-fixture-is-a-fail 1 \
  "$(grep -cF "reviewer fail the repos.txt half's handoff fixture could not be staged" <<<"$notify_out")"
t notify-verdict-unstageable-fixture-records-no-pass 0 "$(grep -c ' ok ' <<<"$notify_out")"
# A box that will not say what its notify-repos.txt held is a fail, not a
# silent empty capture that teardown then vouches for.
notify_out="$(notify_leg_verdicts same unanswerable)"
t notify-verdict-unreadable-pre-drill-registry-is-a-fail 1 \
  "$(grep -cF 'reviewer fail the pre-drill notify-repos.txt could not be read' <<<"$notify_out")"
t notify-verdict-unreadable-pre-drill-registry-records-no-pass 0 "$(grep -c ' ok ' <<<"$notify_out")"
# ...and so is a box that will not say what the interlock put aside: the guard
# on the notify half cannot run, so the leg stops and the round says why rather
# than reporting a leg that simply passed.
notify_out="$(notify_leg_verdicts same present '' unanswerable)"
t notify-verdict-unvouched-work-backup-is-a-fail 1 \
  "$(grep -cF "reviewer fail the host's pre-drill work registry could not be read; the notify half was never written" <<<"$notify_out")"
t notify-verdict-unvouched-work-backup-records-no-pass 0 "$(grep -c ' ok ' <<<"$notify_out")"

unset -f bx notify_stub_bx notify_run_leg notify_union notify_leg_verdicts

# --- wiring: where the leg runs, and what clears up after it --------------
# shellcheck disable=SC2016  # match the literal source line in rehearsal.sh
if grep -Fq '. "$ROOT/drill/rehearsal-notify.sh"' "$ROOT/drill/rehearsal.sh"; then
  notify_wiring=wired
else
  notify_wiring=MISSING
fi
t notify-helper-sourced-in-rehearsal wired "$notify_wiring"
# Positional, because "after the safety interlock and before the role blocks"
# is the criterion: the call has to sit between the interlock's last row and
# the first thing phase 2 does with a tick.
#
# The interlock's last row is the attention CENSUS since #714, and it is
# emitted inside rehearsal-safety.sh rather than here, so the anchor is the
# call that takes it. The criterion has not moved — that call is still the last
# thing the preamble does before the notify union widens the watch set.
# shellcheck disable=SC2016  # match the literal call in rehearsal.sh
notify_interlock_block="$(sed -n '/rehearsal_attention_census_take "\$SANDBOX"/,/-- attention wake --/p' \
    "$ROOT/drill/rehearsal.sh")"
# shellcheck disable=SC2016  # match the literal call in rehearsal.sh
if grep -Fq 'rehearsal_notify_drill "$SANDBOX"' <<<"$notify_interlock_block"; then
  notify_wiring=wired
else
  notify_wiring=MISSING
fi
t notify-leg-called-after-the-interlock wired "$notify_wiring"
# shellcheck disable=SC2016  # match the literal call site in rehearsal.sh
notify_call_block="$(sed -n '/rehearsal_notify_drill "\$SANDBOX"/,/^  fi$/p' "$ROOT/drill/rehearsal.sh")"
if grep -Fq 'exit 1' <<<"$notify_call_block"; then
  notify_wiring=wired
else
  notify_wiring=MISSING
fi
t notify-abort-return-stops-the-round wired "$notify_wiring"
if grep -Fq -- '--no-notify-drill' "$ROOT/drill/rehearsal-all.sh" \
    && grep -Fq 'notify  (repos.txt + notify-repos.txt union)' "$ROOT/drill/rehearsal-all.sh"; then
  notify_wiring=wired
else
  notify_wiring=MISSING
fi
t notify-all-opt-out-and-summary-wired wired "$notify_wiring"
# shellcheck disable=SC2016  # match teardown.sh's literal role-expansion text
if grep -Fq 'crew-drill-%s-notify' "$ROOT/drill/teardown.sh" \
    && grep -Fq 'crew-drill-$role-notify' "$ROOT/drill/teardown.sh"; then
  notify_wiring=wired
else
  notify_wiring=MISSING
fi
t notify-second-sandbox-torn-down wired "$notify_wiring"
# shellcheck disable=SC2016  # match the literal guard in rehearsal.sh
if grep -Fq 'rehearsal_notify_close_fixtures' "$ROOT/drill/rehearsal.sh"; then
  notify_wiring=wired
else
  notify_wiring=MISSING
fi
t notify-fixtures-closed-on-every-exit-path wired "$notify_wiring"
# The handoff label is the engine's, never retyped in the drill.
t notify-handoff-label-not-retyped-in-drill 0 \
  "$(grep -R -F 'state:needs-human' "$ROOT/drill" | wc -l | tr -d ' ')"

# --- the leg's own verdict, and the round summary that reads it (#423) -----
#
# The first review round found that rehearsal-all.sh read the leg's outcome
# off rehearsal.sh's exit code, which is 0 for a union asserted AND for a
# channel-unreachable skip — so a round that asserted nothing reported
# `ok notify`, and a role that failed elsewhere reported `FAIL notify`. The
# leg now writes its own verdict; these drive both halves.
: >"$NOTIFY_STATUS_FILE"

# The pure fold, first: worst wins across the roles that wrote a line.
t notify-verdict-fold-ok "ok both halves on one tick" \
  "$(rehearsal_notify_worst_verdict 'reviewer ok both halves on one tick')"
t notify-verdict-fold-skip-outranks-ok "skip operator channel unreachable: no-credentials" \
  "$(rehearsal_notify_worst_verdict 'triage ok both halves on one tick
reviewer skip operator channel unreachable: no-credentials')"
t notify-verdict-fold-fail-outranks-skip "fail the union was not delivered on one tick" \
  "$(rehearsal_notify_worst_verdict 'triage skip operator channel unreachable: no-credentials
reviewer fail the union was not delivered on one tick')"
t notify-verdict-fold-fail-outranks-a-later-ok "fail the union was not delivered on one tick" \
  "$(rehearsal_notify_worst_verdict 'triage fail the union was not delivered on one tick
reviewer ok both halves on one tick')"
# No line at all is not a verdict: the summary must not be able to read one.
if rehearsal_notify_worst_verdict '' >/dev/null 2>&1; then fold_out='a verdict'; else fold_out=none; fi
t notify-verdict-fold-empty-is-no-verdict none "$fold_out"
# A token the summary cannot classify grades as fail, never as a pass.
t notify-verdict-fold-unreadable-token-is-a-fail "fail wat" \
  "$(rehearsal_notify_worst_verdict 'reviewer sideways wat')"

# The two the round summary turns on: an unreachable channel, and the opt-out.
: >"$NOTIFY_STATUS_FILE"
(
  ROLE=reviewer
  bx() { printf 'no-credentials\n'; }
  ok() { :; }; fail() { :; }; skip() { :; }
  rehearsal_notify_drill "$NOTIFY_WORK" owner reviewer >/dev/null 2>&1
)
t notify-verdict-unreachable-channel-is-a-skip-naming-it \
  "reviewer skip operator channel unreachable: no-credentials" \
  "$(cat "$NOTIFY_STATUS_FILE")"
: >"$NOTIFY_STATUS_FILE"
(
  REHEARSAL_NOTIFY_DRILL=0
  ROLE=reviewer
  bx() { :; }
  ok() { :; }; fail() { :; }; skip() { :; }
  rehearsal_notify_drill "$NOTIFY_WORK" owner reviewer >/dev/null 2>&1
)
t notify-verdict-opt-out-is-an-announced-skip "reviewer skip --no-notify-drill" \
  "$(cat "$NOTIFY_STATUS_FILE")"

# The aggregation, executable: a real rehearsal-all.sh with stubbed siblings.
AGG="$TMP/notify-agg"
mkdir -p "$AGG/source"
git -C "$AGG/source" init -q
git -C "$AGG/source" config user.name fixture
git -C "$AGG/source" config user.email fixture@example.invalid
git -C "$AGG/source" commit -qm fixture --allow-empty
cp "$ROOT/drill/rehearsal-all.sh" "$ROOT/drill/rehearsal-notify.sh" \
  "$ROOT/drill/rehearsal-verdict.sh" "$ROOT/drill/fleet-lifecycle.sh" \
  "$ROOT/drill/rehearsal-hygiene.sh" "$ROOT/drill/rehearsal-breaker.sh" "$AGG/"
# These aggregation cases stub the role drill and grade only summary folding.
# Give that copied orchestrator a local tree so the real phase-0 resolver does
# not fetch the default remote once per fixture before reaching the stub.
# shellcheck disable=SC2016  # inject the literal fixture environment lookup
sed -i 's|^INSTALL_TREE=""$|INSTALL_TREE="${AGG_DIR:-.}/source"|' \
  "$AGG/rehearsal-all.sh"
# shellcheck disable=SC2016  # verify the literal fixture environment lookup
grep -q 'INSTALL_TREE="${AGG_DIR:-.}/source"' "$AGG/rehearsal-all.sh" ||
  { echo "fixture setup failed: rehearsal-all tree injection did not apply" >&2; exit 1; }
cat >"$AGG/rehearsal.sh" <<'AGGSH'
#!/usr/bin/env bash
# Stub role drill: writes the verdict the case asked for — the way the leg
# does, into REHEARSAL_NOTIFY_STATUS — and exits with the case's rc. The two
# are independent on purpose: that independence is what is under test.
role=""
while [ $# -gt 0 ]; do case "$1" in --role) role="$2"; shift 2 ;; *) shift ;; esac; done
v="$(cat "$AGG_DIR/$role.verdict" 2>/dev/null || true)"
[ -z "$v" ] || printf '%s %s\n' "$role" "$v" >>"$REHEARSAL_NOTIFY_STATUS"
v="$(cat "$AGG_DIR/$role.resume" 2>/dev/null || true)"
[ -z "$v" ] || printf '%s %s\n' "$role" "$v" >>"$REHEARSAL_RESUME_STATUS"
v="$(cat "$AGG_DIR/$role.breaker" 2>/dev/null || true)"
[ -z "$v" ] || printf '%s\n' "$v" >"$REHEARSAL_BREAKER_RESULT_FILE"
v="$(cat "$AGG_DIR/$role.breaker-reason" 2>/dev/null || true)"
[ -z "$v" ] || printf '%s\n' "$v" >"$REHEARSAL_BREAKER_REASON_FILE"
exit "$(cat "$AGG_DIR/$role.rc" 2>/dev/null || echo 0)"
AGGSH
printf '#!/usr/bin/env bash\nexit 0\n' >"$AGG/teardown.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$AGG/rehearsal-app.sh"
# The workspaces / floor-provision legs (#814, #815) read green here: these
# rounds are about the notify, resume and breaker rows, and their totals.
# shellcheck disable=SC2016  # the stub's own source text, expanded where it runs
printf '#!/usr/bin/env bash\n[ -z "${REHEARSAL_WORKSPACES_STATUS:-}" ] || echo "ok ws" >>"$REHEARSAL_WORKSPACES_STATUS"\n[ -z "${REHEARSAL_PROVISION_STATUS:-}" ] || echo "ok pv" >>"$REHEARSAL_PROVISION_STATUS"\nexit 0\n' >"$AGG/rehearsal-workspaces.sh"
# shellcheck disable=SC2016  # the stub's own source text, expanded where it runs
printf '#!/usr/bin/env bash\n[ -z "${REHEARSAL_SERVICE_STATUS:-}" ] || echo "ok svc" >>"$REHEARSAL_SERVICE_STATUS"\nexit 0\n' >"$AGG/rehearsal-service.sh"
# shellcheck disable=SC2016  # the stub's own variables, expanded when it runs
printf '#!/usr/bin/env bash\n[ -z "${REHEARSAL_PLANNER_STATUS:-}" ] || echo "ok planner" >>"$REHEARSAL_PLANNER_STATUS"\nexit 0\n' >"$AGG/rehearsal-planner.sh"
# shellcheck disable=SC2016  # the stub's own variables, expanded when it runs
printf '#!/usr/bin/env bash\n[ -z "${REHEARSAL_CHAIRS_STATUS:-}" ] || echo "ok chairs" >>"$REHEARSAL_CHAIRS_STATUS"\nexit 0\n' >"$AGG/rehearsal-chairs.sh"
# shellcheck disable=SC2016  # the stub's own variables, expanded when it runs
printf '#!/usr/bin/env bash\n[ -z "${REHEARSAL_BACKUP_STATUS:-}" ] || echo "ok backup" >>"$REHEARSAL_BACKUP_STATUS"\nexit 0\n' >"$AGG/rehearsal-backup.sh"
chmod +x "$AGG/rehearsal.sh" "$AGG/teardown.sh" "$AGG/rehearsal-app.sh" "$AGG/rehearsal-workspaces.sh" "$AGG/rehearsal-service.sh" "$AGG/rehearsal-planner.sh" "$AGG/rehearsal-chairs.sh" "$AGG/rehearsal-backup.sh"
agg_case() {  # $1 role, $2 notify verdict, $3 rc, $4 resume verdict
  printf '%s' "$2" >"$AGG/$1.verdict"
  printf '%s\n' "$3" >"$AGG/$1.rc"
  printf '%s' "${4:-}" >"$AGG/$1.resume"
}
agg_run() {  # $1 roles, then extra flags
  local roles="$1"; shift
  # Every sibling leg the notify fold is not under test with is switched off,
  # --no-hygiene-drill (#422), --no-breaker-drill (#424),
  # --no-attention-drill (#440), --no-attention-audit-drill (#441) and
  # --no-release-drill (#762) included: these
  # cases assert what the NOTIFY
  # verdict does to `overall`, and a neighbour's row moving it would red them
  # for a reason that is not theirs. The composition of the two folds gets its
  # own case below, with the hygiene leg deliberately left on.
  AGG_DIR="$AGG" bash "$AGG/rehearsal-all.sh" --roles "$roles" \
    --no-app --no-config-drill --no-install-drill --no-resume-drill \
    --no-attention-drill --no-attention-audit-drill --no-release-drill --no-fleet-drill \
    --no-hygiene-drill --no-breaker-drill ${1+"$@"} 2>&1
}

# The breaker has its own enabled/incomplete partition: an enabled leg that no
# role reached is INCOMPLETE and cannot leave a green exit status, while the
# operator's explicit opt-out remains an announced green skip.
agg_breaker_run() {
  AGG_DIR="$AGG" bash "$AGG/rehearsal-all.sh" --roles '' \
    --no-app --no-config-drill --no-install-drill --no-resume-drill \
    --no-attention-drill --no-attention-audit-drill --no-release-drill --no-fleet-drill \
    --no-workspaces-drill --no-floor-provision-drill --no-service-drill --no-planner-drill --no-chairs-drill --no-backup-drill \
    --no-hygiene-drill --no-notify-drill ${1+"$@"} 2>&1
}
if agg_out="$(agg_breaker_run)"; then agg_rc=0; else agg_rc=$?; fi
t breaker-agg-enabled-no-role-is-incomplete 1 \
  "$(grep -cF 'INCOMPLETE breaker  (no role reached a box)' <<<"$agg_out")"
t breaker-agg-enabled-no-role-rc 2 "$agg_rc"
if agg_out="$(agg_breaker_run --no-breaker-drill)"; then agg_rc=0; else agg_rc=$?; fi
t breaker-agg-opt-out-is-an-announced-skip 1 \
  "$(grep -cF 'skip       breaker  (--no-breaker-drill)' <<<"$agg_out")"
t breaker-agg-opt-out-rc 0 "$agg_rc"
printf '2\n' >"$AGG/reviewer.breaker"
printf 'claude profile missing bot_session_terminal\n' \
  >"$AGG/reviewer.breaker-reason"
if agg_out="$(AGG_DIR="$AGG" bash "$AGG/rehearsal-all.sh" \
    --roles reviewer --no-app --no-config-drill --no-install-drill \
    --no-resume-drill --no-attention-drill --no-attention-audit-drill --no-release-drill \
    --no-fleet-drill --no-hygiene-drill --no-notify-drill 2>&1)"; then
  agg_rc=0
else
  agg_rc=$?
fi
t breaker-agg-unhooked-profile-names-reason 1 \
  "$(grep -cF \
    'INCOMPLETE breaker  (claude profile missing bot_session_terminal)' \
    <<<"$agg_out")"
t breaker-agg-unhooked-profile-is-not-a-green-round 2 "$agg_rc"
rm -f -- "$AGG/reviewer.breaker" "$AGG/reviewer.breaker-reason"

# The criterion: an unreachable operator channel produces a skip naming it and
# NEVER a pass — in the round summary too, which is where a round's verdict is
# actually read. The role exits 0, exactly as it did when this reported `ok`.
agg_case reviewer 'skip operator channel unreachable: no-credentials' 0
if agg_out="$(agg_run reviewer)"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-unreachable-channel-emits-no-ok-row 0 \
  "$(grep -c 'ok         notify' <<<"$agg_out")"
t notify-agg-unreachable-channel-names-the-reason 1 \
  "$(grep -cF 'INCOMPLETE notify  (leg skipped: operator channel unreachable: no-credentials — union UNPROVEN)' <<<"$agg_out")"
t notify-agg-unreachable-channel-is-not-a-green-round 2 "$agg_rc"

# The union actually asserted is the one thing that prints `ok notify`.
agg_case reviewer 'ok both halves on one tick' 0
if agg_out="$(agg_run reviewer)"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-asserted-union-is-a-pass 1 \
  "$(grep -cF 'ok         notify  (repos.txt + notify-repos.txt union)' <<<"$agg_out")"
t notify-agg-asserted-union-rc 0 "$agg_rc"

# The inverse conflation: a role that failed for its own reasons must not be
# able to red the notify row, and must not hide the leg's own pass.
agg_case triage '' 1
agg_case reviewer 'ok both halves on one tick' 0
if agg_out="$(agg_run "triage reviewer")"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-unrelated-role-failure-is-not-a-notify-fail 0 \
  "$(grep -c 'FAIL       notify' <<<"$agg_out")"
t notify-agg-unrelated-role-failure-keeps-the-leg-pass 1 \
  "$(grep -c 'ok         notify' <<<"$agg_out")"
t notify-agg-unrelated-role-failure-still-reds-its-role 1 \
  "$(grep -c 'FAIL       triage' <<<"$agg_out")"
t notify-agg-unrelated-role-failure-rc 1 "$agg_rc"

# And the other direction: the leg's own failure reds the round even where
# every role exited 0 — under the old wiring this printed `ok notify`.
agg_case triage '' 0
agg_case reviewer 'fail the union was not delivered on one tick (rc 5)' 0
if agg_out="$(agg_run reviewer)"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-leg-failure-reds-the-round 1 \
  "$(grep -cF 'FAIL       notify  (the union was not delivered on one tick (rc 5))' <<<"$agg_out")"
t notify-agg-leg-failure-rc 1 "$agg_rc"

# No verdict at all is phase 2 never reaching the leg: INCOMPLETE, never ok.
agg_case reviewer '' 0
if agg_out="$(agg_run reviewer)"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-no-verdict-is-incomplete 1 \
  "$(grep -cF 'INCOMPLETE notify  (phase 2 never reached the leg — union UNPROVEN)' <<<"$agg_out")"
t notify-agg-no-verdict-emits-no-ok-row 0 "$(grep -c 'ok         notify' <<<"$agg_out")"
t notify-agg-no-verdict-rc 2 "$agg_rc"
agg_case reviewer '' 1
if agg_out="$(agg_run reviewer)"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-no-box-reached-says-so 1 \
  "$(grep -cF 'INCOMPLETE notify  (no role reached a box — union UNPROVEN)' <<<"$agg_out")"

# The announced omission stays a skip and keeps the round green: an operator
# who says their host has no channel gets a clean round; nobody else does.
agg_case reviewer '' 0
if agg_out="$(agg_run reviewer --no-notify-drill)"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-opt-out-is-an-announced-skip 1 \
  "$(grep -cF 'skip       notify  (--no-notify-drill)' <<<"$agg_out")"
t notify-agg-opt-out-rc 0 "$agg_rc"

# ...but the flag switches off the notify VERDICT, not the round. With the
# leg's verdict as its only escalation route, a teardown that left the wrong
# bytes disappeared under --no-notify-drill; the role's own rc has to carry
# it, which is what cleanup_all's `exit "$rc"` restores.
agg_case reviewer '' 1
if agg_out="$(agg_run reviewer --no-notify-drill)"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-opt-out-still-reds-a-failed-role 1 "$(grep -c '^## *FAIL *reviewer' <<<"$agg_out")"
t notify-agg-opt-out-failed-role-rc 1 "$agg_rc"

# The resume fold uses the same executable aggregator, with the other legs
# opted out so every mutation below grades the resume row alone.
resume_agg_run() {  # $1 roles, then extra flags
  local roles="$1"; shift
  AGG_DIR="$AGG" bash "$AGG/rehearsal-all.sh" --roles "$roles" \
    --no-app --no-config-drill --no-install-drill --no-hygiene-drill \
    --no-attention-drill --no-attention-audit-drill --no-release-drill --no-fleet-drill \
    --no-breaker-drill --no-notify-drill ${1+"$@"} 2>&1
}

# Reported defect: the builder leg skipped while the role exited 0. The row
# must name the omission and the round must be incomplete, never `ok resume`.
agg_case builder '' 0 'skip builder fixture PR unavailable'
if agg_out="$(resume_agg_run builder)"; then agg_rc=0; else agg_rc=$?; fi
t resume-agg-unavailable-fixture-emits-no-ok-row 0 \
  "$(grep -c 'ok         resume' <<<"$agg_out")"
t resume-agg-unavailable-fixture-names-row 1 \
  "$(grep -cF 'INCOMPLETE resume  (leg skipped: builder fixture PR unavailable)' <<<"$agg_out")"
t resume-agg-unavailable-fixture-rc 2 "$agg_rc"

# The inverse: an unrelated builder assertion can red its role without
# rewriting a successful resume verdict as `FAIL resume`.
agg_case builder '' 1 'ok wake + zero-action stop'
if agg_out="$(resume_agg_run builder)"; then agg_rc=0; else agg_rc=$?; fi
t resume-agg-unrelated-builder-failure-emits-no-resume-fail 0 \
  "$(grep -c 'FAIL       resume' <<<"$agg_out")"
t resume-agg-unrelated-builder-failure-keeps-resume-ok 1 \
  "$(grep -cF 'ok         resume  (wake + zero-action stop)' <<<"$agg_out")"
t resume-agg-unrelated-builder-failure-still-reds-round 1 "$agg_rc"

# Missing, malformed, and omitted verdicts cover the remaining enabled rows.
agg_case builder '' 0
if agg_out="$(resume_agg_run builder)"; then agg_rc=0; else agg_rc=$?; fi
t resume-agg-no-verdict-is-incomplete 1 \
  "$(grep -cF 'INCOMPLETE resume  (builder phase 2 never reached the leg)' <<<"$agg_out")"
t resume-agg-no-verdict-rc 2 "$agg_rc"
agg_case builder '' 0 'sideways unreadable'
if agg_out="$(resume_agg_run builder)"; then agg_rc=0; else agg_rc=$?; fi
t resume-agg-unreadable-token-is-fail 1 \
  "$(grep -cF 'FAIL       resume  (unreadable)' <<<"$agg_out")"
t resume-agg-unreadable-token-rc 1 "$agg_rc"
agg_case triage '' 0
if agg_out="$(resume_agg_run triage)"; then agg_rc=0; else agg_rc=$?; fi
t resume-agg-builder-omitted-is-incomplete 1 \
  "$(grep -cF 'INCOMPLETE resume  (builder role omitted)' <<<"$agg_out")"
t resume-agg-builder-omitted-rc 2 "$agg_rc"
agg_case builder '' 0
if agg_out="$(resume_agg_run builder --no-resume-drill)"; then agg_rc=0; else agg_rc=$?; fi
t resume-agg-opt-out-is-the-only-skip-row 1 \
  "$(grep -cF 'skip       resume  (--no-resume-drill)' <<<"$agg_out")"
t resume-agg-opt-out-rc 0 "$agg_rc"

# --- the two legs' folds compose, they do not overwrite each other (#422) --
#
# #422's hygiene leg and this one both fold a verdict into the same `overall`,
# in that order. Both are worst-wins, so neither may talk the other's failure
# back down to a pass — an `ok notify` beside a red hygiene round must still
# exit 1, and a red notify leg beside a hygiene round that says nothing must
# still exit 1. `agg_run` above switches the sibling off precisely so this is
# the one place the interaction is asserted rather than assumed.
agg_hygiene_run() {  # $1 roles, $2 the hygiene result the role box records
  local roles="$1" hyg="$2"
  AGG_DIR="$AGG" AGG_HYGIENE="$hyg" bash "$AGG/rehearsal-all.sh" --roles "$roles" \
    --no-app --no-config-drill --no-install-drill --no-resume-drill \
    --no-attention-drill --no-attention-audit-drill --no-release-drill --no-breaker-drill \
    --no-fleet-drill 2>&1
}
# The stub writes the hygiene result the way the live leg does — into the file
# rehearsal-all.sh hands it, per role — on top of the notify verdict it already
# writes. The two channels stay independent, which is the property under test.
cat >"$AGG/rehearsal.sh" <<'AGGSH'
#!/usr/bin/env bash
role=""
while [ $# -gt 0 ]; do case "$1" in --role) role="$2"; shift 2 ;; *) shift ;; esac; done
v="$(cat "$AGG_DIR/$role.verdict" 2>/dev/null || true)"
[ -z "$v" ] || printf '%s %s\n' "$role" "$v" >>"$REHEARSAL_NOTIFY_STATUS"
[ -z "${AGG_HYGIENE:-}" ] || printf '%s\n' "$AGG_HYGIENE" >"$REHEARSAL_HYGIENE_RESULT_FILE"
exit "$(cat "$AGG_DIR/$role.rc" 2>/dev/null || echo 0)"
AGGSH
chmod +x "$AGG/rehearsal.sh"

agg_case reviewer 'ok both halves on one tick' 0
if agg_out="$(agg_hygiene_run reviewer 1)"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-hygiene-failure-does-not-clear-the-round 1 "$agg_rc"
t notify-agg-hygiene-failure-keeps-the-notify-pass 1 \
  "$(grep -c 'ok         notify' <<<"$agg_out")"

agg_case reviewer 'fail the notify-repos.txt half never arrived' 0
if agg_out="$(agg_hygiene_run reviewer 0)"; then agg_rc=0; else agg_rc=$?; fi
t notify-agg-hygiene-pass-does-not-clear-the-notify-failure 1 "$agg_rc"
t notify-agg-hygiene-pass-keeps-the-notify-fail-row 1 \
  "$(grep -c 'FAIL       notify' <<<"$agg_out")"

# Both legs mint a temp file per round and bash keeps exactly ONE EXIT handler,
# so a second `trap … EXIT` here would silently replace the first and leak the
# losing leg's file every round. One handler; it removes both.
t notify-all-installs-one-exit-trap 1 \
  "$(grep -c '^trap .* EXIT$' "$ROOT/drill/rehearsal-all.sh")"
# shellcheck disable=SC2016  # the handler line is deliberately literal
if grep -Fq 'rm -f -- "$NOTIFY_STATUS"' "$ROOT/drill/rehearsal-all.sh"; then
  r1=removed
else
  r1=LEAKED
fi
t notify-status-file-removed-by-the-one-exit-handler removed "$r1"
AGG_TRAP_MUTATED="$TMP/rehearsal-all-two-traps.sh"
# shellcheck disable=SC2016  # deliberate literal mutation of the handler body
sed '/rm -f -- "\$NOTIFY_STATUS"/d' "$ROOT/drill/rehearsal-all.sh" >"$AGG_TRAP_MUTATED"
# shellcheck disable=SC2016  # the removed line is deliberately literal
if grep -Fq 'rm -f -- "$NOTIFY_STATUS"' "$AGG_TRAP_MUTATED"; then
  r1=FALSE_PASS
else
  r1=red
fi
t notify-status-left-unremoved-reds red "$r1"

# Restore the plain stub for anything downstream that drives it.
cat >"$AGG/rehearsal.sh" <<'AGGSH'
#!/usr/bin/env bash
role=""
while [ $# -gt 0 ]; do case "$1" in --role) role="$2"; shift 2 ;; *) shift ;; esac; done
v="$(cat "$AGG_DIR/$role.verdict" 2>/dev/null || true)"
[ -z "$v" ] || printf '%s %s\n' "$role" "$v" >>"$REHEARSAL_NOTIFY_STATUS"
exit "$(cat "$AGG_DIR/$role.rc" 2>/dev/null || echo 0)"
AGGSH
chmod +x "$AGG/rehearsal.sh"

# --- teardown compares BOTH registries against their pre-drill bytes ------
#
# A restore that exits 0 having moved the wrong bytes leaves the box working
# or watching a set nobody chose, while the round reports a clean teardown.
# So the comparison is after both restores, and it controls the verdict.
# Driven in its own process rather than a (..) group: rehearsal_cleanup reads
# BOX_NAME and REPOS_BACKUP from the round's scope, and a fixture that shadows
# them in a subshell makes every one of those reads a subshell read.
CLEANUP_DRIVER="$TMP/notify-cleanup-driver.sh"
#
# The stub answers as a box does, in three states and not two: `present` with
# the contents, `absent`, or nothing at all because the box has gone away. The
# last one is what round 2 was about — it used to read as "there was no
# backup", and the comparison then returned success having compared nothing.
cat >"$CLEANUP_DRIVER" <<'CLEANSH'
#!/usr/bin/env bash
set -uo pipefail
. "$ROOT/drill/rehearsal-notify.sh"
. "$ROOT/drill/rehearsal-safety.sh"
BOX_NAME=fixture
REPOS_BACKUP='~/duty/repos.txt.pre-drill-99'
# Whether this round's `cp` actually ran. The handle above is set BEFORE that
# copy in rehearsal_begin_isolation, so it is not the same fact and the case
# chooses it separately.
REHEARSAL_BACKUP_TAKEN="$CLEAN_BACKUP_TAKEN"
REHEARSAL_NOTIFY_BACKUP="$CLEAN_NOTIFY_BACKUP"
# After the sources: sourcing rehearsal-notify.sh resets these to their
# start-of-round defaults, which is the state the case is choosing.
REHEARSAL_NOTIFY_CAPTURED="$CLEAN_CAPTURED"
REHEARSAL_NOTIFY_ABSENT="$CLEAN_ABSENT"
REHEARSAL_NOTIFY_PRE_TEXT="$CLEAN_NOTIFY_PRE"
rehearsal_disarm_cron() { return 0; }
snap_reply() {  # $1 present|absent|unanswerable, $2 the contents
  case "$1" in
    present) printf 'present\n'; [ -n "$2" ] && printf '%s\n' "$2"; return 0 ;;
    absent)  printf 'absent\n'; return 0 ;;
    *)       return 255 ;;
  esac
}
bx() {
  case "$1" in
    # The restores, matched before the probes: their command names the same
    # paths, and what a case is choosing there is whether the mv/rm worked.
    *"mv ~/duty/repos.txt.pre-drill"*)        return "$CLEAN_REPOS_RESTORE_RC" ;;
    *"mv ~/duty/notify-repos.txt.pre-drill"*) return "$CLEAN_NOTIFY_RESTORE_RC" ;;
    *"rm -f ~/duty/notify-repos.txt"*)        return "$CLEAN_NOTIFY_RESTORE_RC" ;;
    *"-e ~/duty/repos.txt.pre-drill"*) snap_reply "$CLEAN_BACKUP_STATE" "$CLEAN_REPOS_PRE" ;;
    *"-e ~/duty/notify-repos.txt"*)    snap_reply "$CLEAN_NOTIFY_STATE" "$CLEAN_NOTIFY_AFTER" ;;
    *"-e ~/duty/repos.txt"*)           snap_reply "$CLEAN_REPOS_STATE" "$CLEAN_REPOS_AFTER" ;;
    *) return 0 ;;
  esac
}
rehearsal_cleanup "$1"
printf 'rc=%s\n' "$?"
CLEANSH
export ROOT CLEAN_BACKUP_STATE CLEAN_REPOS_PRE CLEAN_REPOS_STATE CLEAN_REPOS_AFTER
export CLEAN_NOTIFY_STATE CLEAN_NOTIFY_AFTER CLEAN_CAPTURED CLEAN_ABSENT CLEAN_NOTIFY_PRE
export CLEAN_REPOS_RESTORE_RC CLEAN_NOTIFY_RESTORE_RC CLEAN_NOTIFY_BACKUP
export REHEARSAL_NOTIFY_STATUS CLEAN_BACKUP_TAKEN
CLEANUP_VERDICTS="$TMP/notify-cleanup-verdicts"
cleanup_run() {  # $1 rc handed in
  REHEARSAL_NOTIFY_STATUS="$CLEANUP_VERDICTS"
  : >"$CLEANUP_VERDICTS"
  bash "$CLEANUP_DRIVER" "$1" 2>&1
}
CLEAN_BACKUP_STATE=present
CLEAN_BACKUP_TAKEN=1
CLEAN_REPOS_PRE='owner/one
owner/two'
CLEAN_REPOS_STATE=present
CLEAN_REPOS_AFTER="$CLEAN_REPOS_PRE"
CLEAN_REPOS_RESTORE_RC=0
CLEAN_NOTIFY_STATE=present
CLEAN_NOTIFY_AFTER='owner/watched'
CLEAN_NOTIFY_RESTORE_RC=0
CLEAN_NOTIFY_BACKUP=''
CLEAN_CAPTURED=1
CLEAN_ABSENT=0
CLEAN_NOTIFY_PRE='owner/watched'
clean_out="$(cleanup_run 0)"
t notify-cleanup-matching-registries-pass "rc=0" "$(tail -n 1 <<<"$clean_out")"
# Only ever worsens: an rc it was handed survives a clean comparison.
t notify-cleanup-passes-the-handed-rc-through "rc=2" "$(tail -n 1 <<<"$(cleanup_run 2)")"

# Must fail: the work registry restored with the wrong bytes.
CLEAN_REPOS_AFTER='owner/one'
clean_out="$(cleanup_run 0)"
t notify-cleanup-wrong-work-registry-bytes-red "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-wrong-work-registry-names-the-file 1 \
  "$(grep -cF 'TEARDOWN: ~/duty/repos.txt differs from its pre-drill contents' <<<"$clean_out")"
CLEAN_REPOS_AFTER="$CLEAN_REPOS_PRE"

# Must fail: the notify registry restored with the wrong bytes.
CLEAN_NOTIFY_AFTER='heavy-duty/ceremony'
clean_out="$(cleanup_run 0)"
t notify-cleanup-wrong-notify-registry-bytes-red "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-wrong-notify-registry-names-the-file 1 \
  "$(grep -cF 'TEARDOWN: ~/duty/notify-repos.txt differs from its pre-drill contents' <<<"$clean_out")"
CLEAN_NOTIFY_AFTER='owner/watched'

# Absent before the drill means absent after it — both ways round.
CLEAN_ABSENT=1
CLEAN_NOTIFY_STATE=absent
t notify-cleanup-absent-before-and-gone-after-passes "rc=0" "$(tail -n 1 <<<"$(cleanup_run 0)")"
CLEAN_NOTIFY_STATE=present
clean_out="$(cleanup_run 0)"
t notify-cleanup-file-left-behind-reds "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-file-left-behind-says-there-was-none 1 \
  "$(grep -cF 'TEARDOWN: ~/duty/notify-repos.txt is still in place; the box had none before the drill' <<<"$clean_out")"
CLEAN_ABSENT=0

# A leg that never captured has nothing to vouch for: the notify half is not
# asserted, and the work half still is.
CLEAN_CAPTURED=0
CLEAN_NOTIFY_AFTER='heavy-duty/ceremony'
t notify-cleanup-uncaptured-leg-asserts-nothing "rc=0" "$(tail -n 1 <<<"$(cleanup_run 0)")"
CLEAN_REPOS_AFTER='owner/one'
t notify-cleanup-uncaptured-leg-still-checks-the-work-registry "rc=1" \
  "$(tail -n 1 <<<"$(cleanup_run 0)")"
CLEAN_REPOS_AFTER="$CLEAN_REPOS_PRE"
# Nothing backed up is nothing to vouch for either — but only when the box
# SAID so, AND this round never made a copy. See the unanswerable-probe cases
# below for the first difference and the deleted-backup case for the second.
CLEAN_BACKUP_STATE=absent
CLEAN_BACKUP_TAKEN=0
CLEAN_REPOS_AFTER='whatever the box has'
t notify-cleanup-backup-never-taken-asserts-nothing "rc=0" "$(tail -n 1 <<<"$(cleanup_run 0)")"

# Must fail: the copy WAS made — so ~/duty/repos.txt was truncated and the only
# pre-drill bytes on the box were in that backup — and the box now says the
# backup is not there. This is a positively MEASURED loss, and it used to take
# the same branch as "there was nothing to back up": rc 0, comparing nothing,
# with the box left holding whatever the drill wrote (#423, round 3).
CLEAN_BACKUP_TAKEN=1
clean_out="$(cleanup_run 0)"
t notify-cleanup-deleted-backup-reds "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-deleted-backup-says-so 1 \
  "$(grep -cF 'TEARDOWN: the pre-drill repos.txt backup this round made is gone' <<<"$clean_out")"
t notify-cleanup-deleted-backup-verdict-names-the-state 1 \
  "$(grep -cF 'fail teardown could not find the pre-drill repos.txt backup this round made' "$CLEANUP_VERDICTS")"
# ...and it is not confused with the box that would not answer at all, which
# has its own reason string.
t notify-cleanup-deleted-backup-is-not-the-unanswerable-reason 0 \
  "$(grep -cF 'the box did not say whether the pre-drill repos.txt backup was there' <<<"$clean_out")"
CLEAN_BACKUP_STATE=present
CLEAN_REPOS_AFTER="$CLEAN_REPOS_PRE"
CLEAN_CAPTURED=1
CLEAN_NOTIFY_AFTER='owner/watched'

# --- the box that stops answering, and the restore that does not run ------
#
# Every case below passed before round 2: each one ends in a `cat … || true`
# or a `test -f` whose failure was indistinguishable from an absent file, so
# teardown vouched for a registry nobody had looked at.

# Must fail: the backup probe is unanswerable. "The box did not say" is not
# "there was no backup", and the second reading is the one that returns 0.
CLEAN_BACKUP_STATE=unanswerable
clean_out="$(cleanup_run 0)"
t notify-cleanup-unanswerable-backup-probe-reds "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-unanswerable-backup-probe-says-so 1 \
  "$(grep -cF 'TEARDOWN: the box did not say whether the pre-drill repos.txt backup was there' <<<"$clean_out")"
t notify-cleanup-unanswerable-backup-probe-verdict-names-the-state 1 \
  "$(grep -cF 'fail teardown could not read the pre-drill repos.txt backup' "$CLEANUP_VERDICTS")"
CLEAN_BACKUP_STATE=present

# Must fail: the restore itself did not run. It used to print a warning and
# leave the comparison to a probe that had already decided there was nothing
# to compare.
CLEAN_REPOS_RESTORE_RC=255
clean_out="$(cleanup_run 0)"
t notify-cleanup-failed-work-restore-reds "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-failed-work-restore-names-the-file 1 \
  "$(grep -cF 'TEARDOWN: ~/duty/repos.txt could not be restored' <<<"$clean_out")"
t notify-cleanup-failed-work-restore-verdict-says-restore 1 \
  "$(grep -cF 'fail teardown could not restore repos.txt' "$CLEANUP_VERDICTS")"
CLEAN_REPOS_RESTORE_RC=0

# Must fail: the read-back after the restore is unanswerable. The pre-drill
# bytes here are EMPTY, which is the exact shape the old `cat … || true` let
# through — an unreadable file came back as "" and compared equal.
CLEAN_REPOS_PRE=''
CLEAN_REPOS_STATE=unanswerable
clean_out="$(cleanup_run 0)"
t notify-cleanup-unreadable-work-registry-reds "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-unreadable-work-registry-is-not-empty-bytes 1 \
  "$(grep -cF 'TEARDOWN: ~/duty/repos.txt could not be read back after the restore' <<<"$clean_out")"
# ...and a box that really did have an empty repos.txt still passes.
CLEAN_REPOS_STATE=present
CLEAN_REPOS_AFTER=''
t notify-cleanup-empty-work-registry-restored-passes "rc=0" "$(tail -n 1 <<<"$(cleanup_run 0)")"
# ...while one the restore left missing entirely does not.
CLEAN_REPOS_STATE=absent
clean_out="$(cleanup_run 0)"
t notify-cleanup-missing-work-registry-reds "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-missing-work-registry-says-so 1 \
  "$(grep -cF 'TEARDOWN: ~/duty/repos.txt is not there after the restore' <<<"$clean_out")"
CLEAN_REPOS_STATE=present
CLEAN_REPOS_PRE='owner/one
owner/two'
CLEAN_REPOS_AFTER="$CLEAN_REPOS_PRE"

# The same three, on the notify half. A backup path is set so the restore is
# actually attempted — that is the call whose failure is under test.
# shellcheck disable=SC2088  # a box-side path: the tilde expands in the box
CLEAN_NOTIFY_BACKUP='~/duty/notify-repos.txt.pre-drill-99'
CLEAN_NOTIFY_RESTORE_RC=255
clean_out="$(cleanup_run 0)"
t notify-cleanup-failed-notify-restore-reds "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-failed-notify-restore-names-the-file 1 \
  "$(grep -cF 'TEARDOWN: ~/duty/notify-repos.txt could not be restored' <<<"$clean_out")"
t notify-cleanup-failed-notify-restore-verdict-says-restore 1 \
  "$(grep -cF 'fail teardown could not restore notify-repos.txt' "$CLEANUP_VERDICTS")"
CLEAN_NOTIFY_RESTORE_RC=0
CLEAN_NOTIFY_BACKUP=''

CLEAN_NOTIFY_PRE=''
CLEAN_NOTIFY_STATE=unanswerable
clean_out="$(cleanup_run 0)"
t notify-cleanup-unreadable-notify-registry-reds "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-unreadable-notify-registry-is-not-empty-bytes 1 \
  "$(grep -cF 'TEARDOWN: ~/duty/notify-repos.txt could not be read back after the restore' <<<"$clean_out")"
CLEAN_NOTIFY_STATE=present
CLEAN_NOTIFY_AFTER=''
t notify-cleanup-empty-notify-registry-restored-passes "rc=0" "$(tail -n 1 <<<"$(cleanup_run 0)")"
CLEAN_NOTIFY_STATE=absent
clean_out="$(cleanup_run 0)"
t notify-cleanup-missing-notify-registry-reds "rc=1" "$(tail -n 1 <<<"$clean_out")"
t notify-cleanup-missing-notify-registry-says-so 1 \
  "$(grep -cF 'TEARDOWN: ~/duty/notify-repos.txt is not there after the restore' <<<"$clean_out")"
# An unanswerable read is not the absence the ABSENT branch asserts either:
# the box that shipped no notify-repos.txt must still be READ to say so.
CLEAN_ABSENT=1
CLEAN_NOTIFY_STATE=unanswerable
t notify-cleanup-unanswerable-read-is-not-the-absence-asserted "rc=1" \
  "$(tail -n 1 <<<"$(cleanup_run 0)")"
CLEAN_ABSENT=0
CLEAN_NOTIFY_STATE=present
CLEAN_NOTIFY_PRE='owner/watched'
CLEAN_NOTIFY_AFTER='owner/watched'

# --- the verdict has to reach the EXIT trap's exit status -----------------
#
# It did not. drill/rehearsal.sh runs under `set -uo pipefail` with no -e, and
# a `return` from an EXIT-trap function does not change the shell's exit
# status — so the comparison above was computed, printed, and discarded, and a
# standalone `--role X` round exited 0 on a registry left holding the wrong
# bytes. This case used to grep for the wiring line, which is exactly why it
# passed while the property did not hold; it now runs rehearsal.sh's REAL
# cleanup_all, extracted from the file, and reads the status.
CLEANUP_ALL_SRC="$TMP/notify-cleanup-all.sh"
awk '/^cleanup_all\(\) \{$/,/^\}$/' "$ROOT/drill/rehearsal.sh" >"$CLEANUP_ALL_SRC"
t notify-cleanup-all-extracted-from-the-real-file 1 \
  "$(grep -c '^cleanup_all() {$' "$CLEANUP_ALL_SRC")"
CLEANUP_ALL_DRIVER="$TMP/notify-cleanup-all-driver.sh"
cat >"$CLEANUP_ALL_DRIVER" <<'EXITSH'
#!/usr/bin/env bash
set -uo pipefail
CLEANUP_RETURNS="$1"   # what the case makes the teardown comparison say
BOX_TOUCHED=1
BOX_NAME=""
ACQUIRE_TMP=""
REHEARSAL_NOTIFY_FIXTURES=""
REHEARSAL_FIXTURE_REPO=""; REHEARSAL_FIXTURE_PRS=""; REHEARSAL_FIXTURE_ISSUES=""
REHEARSAL_FIXTURE_BRANCHES=""; REHEARSAL_FIXTURE_BUILDER_AUTHOR=""
REHEARSAL_FIXTURE_BUILDER_ISSUES=""
bx() { return 0; }
rehearsal_cleanup() { return "$CLEANUP_RETURNS"; }
rehearsal_cleanup_owned_fixtures() {
  [ -z "${CLEANUP_OWNED_CALLED:-}" ] || printf 'called\n' >"$CLEANUP_OWNED_CALLED"
}
. "$CLEANUP_ALL_SRC"
trap cleanup_all EXIT
exit 0
EXITSH
export CLEANUP_ALL_SRC
bash "$CLEANUP_ALL_DRIVER" 1 >/dev/null 2>&1
t notify-cleanup-verdict-reaches-the-exit-status 1 "$?"
bash "$CLEANUP_ALL_DRIVER" 0 >/dev/null 2>&1
t notify-cleanup-clean-teardown-keeps-the-exit-status 0 "$?"
CLEANUP_OWNED_CALLED="$TMP/cleanup-owned-called"
export CLEANUP_OWNED_CALLED
rm -f "$CLEANUP_OWNED_CALLED"
bash "$CLEANUP_ALL_DRIVER" 0 >/dev/null 2>&1
t rehearsal-exit-path-runs-owned-fixture-cleanup called \
  "$(cat "$CLEANUP_OWNED_CALLED" 2>/dev/null || true)"
unset CLEANUP_OWNED_CALLED

# --- rehearsal triage fixtures: installed queue labels and cleanup (#417) --
QUEUE_LABEL_SIX_HOME="$TMP/queue-label-six-home"
QUEUE_LABEL_FIVE_HOME="$TMP/queue-label-five-home"
ANSWER_MARK_HOME="$TMP/answer-mark-home"
mkdir -p \
  "$QUEUE_LABEL_SIX_HOME/duty/conf" \
  "$QUEUE_LABEL_FIVE_HOME/duty/conf" \
  "$ANSWER_MARK_HOME/duty/conf"
printf '%s\n' \
  'LABEL_READY=ready' \
  'LABEL_CLAIMED=claimed' \
  'LABEL_BLOCKED=blocked' \
  'LABEL_EPIC=epic' \
  'LABEL_NEEDS_TRIAGE=needs-triage' \
  >"$QUEUE_LABEL_SIX_HOME/duty/conf/fleet.defaults.conf"
printf '%s\n' \
  'LABEL_READY=ready' \
  'LABEL_CLAIMED=claimed' \
  'LABEL_BLOCKED=blocked' \
  'LABEL_NEEDS_TRIAGE=needs-triage' \
  >"$QUEUE_LABEL_FIVE_HOME/duty/conf/fleet.defaults.conf"
printf '%s\n' 'MARK_ANSWERED="fixture answered at head"' \
  >"$ANSWER_MARK_HOME/duty/conf/fleet.defaults.conf"

bx() { HOME="$QUEUE_LABEL_FIXTURE_HOME" bash -c "$1"; }
ok() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; }

QUEUE_LABEL_FIXTURE_HOME="$QUEUE_LABEL_SIX_HOME"
if queue_label_six_out="$(rehearsal_load_installed_queue_labels 2>&1)"; then
  queue_label_six_rc=0
else
  queue_label_six_rc=$?
fi
t rehearsal-queue-label-six-rc 0 "$queue_label_six_rc"
t rehearsal-queue-label-six-records-ok 1 \
  "$(grep -cFx 'ok   triage: installed queue-label set resolves five names' \
    <<<"$queue_label_six_out")"

QUEUE_LABEL_FIXTURE_HOME="$QUEUE_LABEL_FIVE_HOME"
if queue_label_five_out="$(rehearsal_load_installed_queue_labels 2>&1)"; then
  queue_label_five_rc=0
else
  queue_label_five_rc=$?
fi
t rehearsal-queue-label-five-rc 1 "$queue_label_five_rc"
t rehearsal-queue-label-five-records-fail 1 \
  "$(grep -cFx 'FAIL triage: installed queue-label set resolves five names' \
    <<<"$queue_label_five_out")"
t rehearsal-queue-label-five-names-values 'blocked claimed needs-triage ready' \
  "$(sed -n 's/^  //p' <<<"$queue_label_five_out" | paste -sd' ' -)"
QUEUE_LABEL_FIXTURE_HOME="$ANSWER_MARK_HOME"
if rehearsal_load_installed_answer_mark >/dev/null; then
  answer_mark_rc=0
else
  answer_mark_rc=$?
fi
t rehearsal-answer-mark-load-rc 0 "$answer_mark_rc"
t rehearsal-answer-mark-loads-installed-value 'fixture answered at head' \
  "$REHEARSAL_MARK_ANSWERED"
REHEARSAL_MARK_ANSWERED=stale-value
QUEUE_LABEL_FIXTURE_HOME="$QUEUE_LABEL_SIX_HOME"
if rehearsal_load_installed_answer_mark >/dev/null; then
  answer_mark_missing_rc=0
else
  answer_mark_missing_rc=$?
fi
t rehearsal-answer-mark-missing-rc 1 "$answer_mark_missing_rc"
t rehearsal-answer-mark-missing-clears-output '' "$REHEARSAL_MARK_ANSWERED"
unset -f bx ok fail

# One registry covers the common attention fixture and every role-specific
# object. Cleanup addresses only the exact IDs this round recorded; a title or
# author prefix is never membership (#493).
REHEARSAL_FIXTURE_REPO=""
REHEARSAL_FIXTURE_PRS=""
REHEARSAL_FIXTURE_ISSUES=""
REHEARSAL_FIXTURE_BRANCHES=""
REHEARSAL_FIXTURE_BUILDER_AUTHOR=""
REHEARSAL_FIXTURE_BUILDER_ISSUES=""
rehearsal_fixture_record_issue owner/sandbox 41
rehearsal_fixture_record_issue owner/sandbox 42
rehearsal_fixture_record_pr owner/sandbox 51
rehearsal_fixture_record_branch owner/sandbox drill-review
t rehearsal-owned-fixtures-record-repository owner/sandbox "$REHEARSAL_FIXTURE_REPO"
t rehearsal-owned-fixtures-record-issues '41 42' "$REHEARSAL_FIXTURE_ISSUES"
t rehearsal-owned-fixtures-record-prs 51 "$REHEARSAL_FIXTURE_PRS"
t rehearsal-owned-fixtures-record-branches drill-review "$REHEARSAL_FIXTURE_BRANCHES"

REHEARSAL_OWNED_GH_CALLS="$TMP/rehearsal-owned-gh-calls"
: >"$REHEARSAL_OWNED_GH_CALLS"
gh() {
  printf '%s\n' "$*" >>"$REHEARSAL_OWNED_GH_CALLS"
  case "$*" in
    'api repos/owner/sandbox/pulls/51')
      printf '%s\n' '{"head":{"repo":{"full_name":"owner/sandbox"},"ref":"drill-review"}}' ;;
  esac
}
rehearsal_cleanup_owned_fixtures >/dev/null
t rehearsal-owned-cleanup-closes-exactly-recorded 4 \
  "$(grep -cE 'api -X (PATCH|DELETE)' "$REHEARSAL_OWNED_GH_CALLS" | tr -d ' ')"
t rehearsal-owned-cleanup-closes-recorded-pr 1 \
  "$(grep -cF 'api -X PATCH repos/owner/sandbox/pulls/51' "$REHEARSAL_OWNED_GH_CALLS")"
t rehearsal-owned-cleanup-deletes-recorded-sandbox-branch 1 \
  "$(grep -cF 'api -X DELETE repos/owner/sandbox/git/refs/heads/drill-review' "$REHEARSAL_OWNED_GH_CALLS")"
t rehearsal-owned-cleanup-closes-recorded-issues 2 \
  "$(grep -cF 'repos/owner/sandbox/issues/' "$REHEARSAL_OWNED_GH_CALLS")"
t rehearsal-owned-cleanup-does-not-use-prefix-or-author 0 \
  "$(grep -cE 'crew-drill|author|pulls\?state=open' "$REHEARSAL_OWNED_GH_CALLS" | tr -d ' ')"
t rehearsal-owned-cleanup-clears-registry '|||||' \
  "$REHEARSAL_FIXTURE_REPO|$REHEARSAL_FIXTURE_PRS|$REHEARSAL_FIXTURE_ISSUES|$REHEARSAL_FIXTURE_BRANCHES|$REHEARSAL_FIXTURE_BUILDER_AUTHOR|$REHEARSAL_FIXTURE_BUILDER_ISSUES"

# A failed leg still reaches the same cleanup. A failed close preserves the
# registry for EXIT/retry; the next successful pass clears it, so a second
# --reuse round starts without manufactured resumable state.
rehearsal_fixture_record_issue owner/sandbox 61
gh() {
  printf '%s\n' "$*" >>"$REHEARSAL_OWNED_GH_CALLS"
  return 1
}
if rehearsal_cleanup_owned_fixtures >/dev/null 2>&1; then
  owned_failure_rc=0
else
  owned_failure_rc=$?
fi
t rehearsal-failed-leg-cleanup-reports-failure 1 "$owned_failure_rc"
t rehearsal-failed-leg-keeps-retry-registry 'owner/sandbox||61|||' \
  "$REHEARSAL_FIXTURE_REPO|$REHEARSAL_FIXTURE_PRS|$REHEARSAL_FIXTURE_ISSUES|$REHEARSAL_FIXTURE_BRANCHES|$REHEARSAL_FIXTURE_BUILDER_AUTHOR|$REHEARSAL_FIXTURE_BUILDER_ISSUES"
gh() { printf '%s\n' "$*" >>"$REHEARSAL_OWNED_GH_CALLS"; }
rehearsal_cleanup_owned_fixtures >/dev/null
t rehearsal-second-cleanup-clears-first-round-fixture '|||||' \
  "$REHEARSAL_FIXTURE_REPO|$REHEARSAL_FIXTURE_PRS|$REHEARSAL_FIXTURE_ISSUES|$REHEARSAL_FIXTURE_BRANCHES|$REHEARSAL_FIXTURE_BUILDER_AUTHOR|$REHEARSAL_FIXTURE_BUILDER_ISSUES"

# The issue is durable before the asynchronous builder starts. Cleanup uses
# that exact provenance to discover a PR created during the wait, then closes
# its PR, branch and issue before another --reuse round can begin.
rehearsal_fixture_record_builder_issue owner/sandbox builder-bot 61
: >"$REHEARSAL_OWNED_GH_CALLS"
gh() {
  printf '%s\n' "$*" >>"$REHEARSAL_OWNED_GH_CALLS"
  case "$*" in
    'api repos/owner/sandbox/pulls?state=open&per_page=100 --paginate')
      printf '%s\n' '[{"number":62,"body":"Closes #61","user":{"login":"builder-bot"}}]' ;;
    'api repos/owner/sandbox/pulls/62')
      printf '%s\n' '{"head":{"repo":{"full_name":"owner/sandbox"},"ref":"build/61-fixture"}}' ;;
  esac
}
rehearsal_cleanup_owned_fixtures >/dev/null
t rehearsal-async-builder-pr-is-discovered-from-owned-issue 1 \
  "$(grep -cF 'api repos/owner/sandbox/pulls?state=open&per_page=100 --paginate' "$REHEARSAL_OWNED_GH_CALLS")"
t rehearsal-async-builder-pr-is-closed-on-failure-exit 1 \
  "$(grep -cF 'api -X PATCH repos/owner/sandbox/pulls/62' "$REHEARSAL_OWNED_GH_CALLS")"
t rehearsal-async-builder-branch-is-deleted-on-failure-exit 1 \
  "$(grep -cF 'api -X DELETE repos/owner/sandbox/git/refs/heads/build/61-fixture' "$REHEARSAL_OWNED_GH_CALLS")"
t rehearsal-async-builder-cleanup-clears-reuse-state '|||||' \
  "$REHEARSAL_FIXTURE_REPO|$REHEARSAL_FIXTURE_PRS|$REHEARSAL_FIXTURE_ISSUES|$REHEARSAL_FIXTURE_BRANCHES|$REHEARSAL_FIXTURE_BUILDER_AUTHOR|$REHEARSAL_FIXTURE_BUILDER_ISSUES"

gh() {
  printf '%s\n' '[
    {"number":71,"title":"drill: stranded builder","pull_request":{}},
    {"number":72,"title":"operator object"}
  ]'
}
t rehearsal-reuse-dirty-sandbox-names-pr-and-issue \
  'pull #71 — drill: stranded builder|issue #72 — operator object' \
  "$(rehearsal_open_sandbox_objects owner/sandbox | paste -sd'|' -)"
if reuse_refusal_out="$(rehearsal_assert_reuse_sandbox_clean 1 owner/sandbox 2>&1)"; then
  reuse_refusal_rc=0
else
  reuse_refusal_rc=$?
fi
t rehearsal-reuse-dirty-sandbox-refuses 1 "$reuse_refusal_rc"
t rehearsal-reuse-dirty-sandbox-refusal-names-objects 2 \
  "$(grep -Ec '(pull #71|issue #72)' <<<"$reuse_refusal_out")"
# shellcheck disable=SC2317  # invoked indirectly by the reuse assertion helper
gh() { printf '%s\n' '[]'; }
if rehearsal_assert_reuse_sandbox_clean 1 owner/sandbox >/dev/null 2>&1; then
  reuse_clean_rc=0
else
  reuse_clean_rc=$?
fi
t rehearsal-reuse-clean-sandbox-proceeds 0 "$reuse_clean_rc"
# shellcheck disable=SC2317  # must remain unreachable when reuse is disabled
gh() { return 1; }
if rehearsal_assert_reuse_sandbox_clean 0 owner/sandbox >/dev/null 2>&1; then
  fresh_sandbox_rc=0
else
  fresh_sandbox_rc=$?
fi
t rehearsal-non-reuse-does-not-query-sandbox 0 "$fresh_sandbox_rc"
unset -f gh

# The builder prerequisite resolves from the fork network, not from the
# conventional repository name. This is the collision GitHub answers by
# naming the fork crew-drill-builder-1.
gh() {
  printf '%s\n' '[
    {"full_name":"box-bot/crew-drill-builder-1","owner":{"login":"box-bot"}},
    {"full_name":"other/crew-drill-builder","owner":{"login":"other"}}
  ]'
}
t rehearsal-builder-renamed-fork-resolves box-bot/crew-drill-builder-1 \
  "$(rehearsal_resolve_builder_fork host/crew-drill-builder box-bot)"

if missing_fork_out="$(rehearsal_resolve_builder_fork host/crew-drill-builder nobody 2>&1)"; then
  missing_fork_rc=0
else
  missing_fork_rc=$?
fi
t rehearsal-builder-missing-fork-refuses 1 "$missing_fork_rc"
t rehearsal-builder-missing-fork-names-prerequisite 1 \
  "$(grep -cF 'no fork of host/crew-drill-builder is owned by box identity nobody' <<<"$missing_fork_out")"

gh() {
  printf '%s\n' '[
    {"full_name":"box-bot/crew-drill-builder","owner":{"login":"box-bot"}},
    {"full_name":"box-bot/crew-drill-builder-1","owner":{"login":"box-bot"}}
  ]'
}
if ambiguous_fork_out="$(rehearsal_resolve_builder_fork host/crew-drill-builder box-bot 2>&1)"; then
  ambiguous_fork_rc=0
else
  ambiguous_fork_rc=$?
fi
t rehearsal-builder-ambiguous-forks-refuse 1 "$ambiguous_fork_rc"
t rehearsal-builder-ambiguous-forks-name-both 2 \
  "$(grep -Ec 'box-bot/crew-drill-builder(-1)?$' <<<"$ambiguous_fork_out")"
unset -f gh

# The executable helper above is also bound to the CLI path. Removing the
# --reuse refusal call from rehearsal.sh makes this mutation guard fail.
# shellcheck disable=SC2016  # matching literal rehearsal variable references
t rehearsal-reuse-cli-calls-clean-start-assertion 1 \
  "$(grep -c 'rehearsal_assert_reuse_sandbox_clean "\$REUSE" "\$SANDBOX"' "$ROOT/drill/rehearsal.sh")"
phase2_line="$(grep -nF '== phase 2: authenticated' "$ROOT/drill/rehearsal.sh" | head -1 | cut -d: -f1)"
builder_fork_gate_line="$(grep -nF 'box-owned sandbox fork resolves before first tick' \
  "$ROOT/drill/rehearsal.sh" | head -1 | cut -d: -f1)"
phase2_first_tick_line="$(awk -v start="$phase2_line" \
  'NR > start && /bx "~\/duty\/bin\/tick.sh"/ { print NR; exit }' "$ROOT/drill/rehearsal.sh")"
builder_fork_gate_precedes_tick=0
if [ -n "$phase2_line" ] && [ -n "$builder_fork_gate_line" ] \
    && [ -n "$phase2_first_tick_line" ] \
    && [ "$builder_fork_gate_line" -gt "$phase2_line" ] \
    && [ "$builder_fork_gate_line" -lt "$phase2_first_tick_line" ]; then
  builder_fork_gate_precedes_tick=1
fi
t rehearsal-builder-fork-gate-precedes-first-tick 1 "$builder_fork_gate_precedes_tick"

# Every object filer records the returned ID in the caller shell immediately;
# this is what keeps failure paths from escaping the EXIT registry.
t rehearsal-common-attention-fixture-is-recorded 1 \
  "$(grep -A3 'inum=.*rehearsal_mint_attention_demand' "$ROOT/drill/rehearsal.sh" | grep -c 'rehearsal_fixture_record_issue' | tr -d ' ')"
# shellcheck disable=SC2016  # matching literal rehearsal variable references
t rehearsal-triage-fixtures-are-recorded 1 \
  "$(grep -Ec 'rehearsal_fixture_record_issue "\$SANDBOX" "\$tnum"' "$ROOT/drill/rehearsal.sh")"
# shellcheck disable=SC2016  # matching literal rehearsal variable references
t rehearsal-builder-fixtures-are-recorded 2 \
  "$(( $(grep -c 'rehearsal_fixture_record_builder_issue "\$SANDBOX" "\$ME2" "\$bnum"' "$ROOT/drill/rehearsal.sh") + $(grep -c 'rehearsal_fixture_record_pr "\$SANDBOX" "\$bpr"' "$ROOT/drill/rehearsal.sh") ))"
# shellcheck disable=SC2016  # matching literal rehearsal variable references
t rehearsal-reviewer-fixture-is-recorded 1 \
  "$(grep -c 'rehearsal_fixture_record_pr "\$SANDBOX" "\$pr"' "$ROOT/drill/rehearsal.sh")"
# shellcheck disable=SC2016  # matching literal rehearsal variable references
t rehearsal-reviewer-branch-is-recorded-at-creation 1 \
  "$(grep -B1 'refs/heads/\$br' "$ROOT/drill/rehearsal.sh" | grep -c 'rehearsal_fixture_record_branch "\$SANDBOX" "\$br"')"

EMPTY_BUILDER_PRS='[]'
STALE_BUILDER_PRS='[{"number":6,"body":"Closes #5"}]'
RIGHT_BUILDER_PRS='[{"number":6,"body":"Closes #5"},{"number":12,"body":"Closes #179"}]'
PREFIX_BUILDER_PRS='[{"number":13,"body":"Closes #1790"}]'
DUPLICATE_BUILDER_PRS='[{"number":12,"body":"Closes #179"},{"number":14,"body":"Fixes #179"}]'

t rehearsal-builder-stale-pr-occupies-slot 6 \
  "$(rehearsal_builder_slot_prs_from_json "$STALE_BUILDER_PRS")"
if empty_builder_out="$(rehearsal_builder_pr_for_issue_from_json 179 "$EMPTY_BUILDER_PRS")"; then
  empty_builder_rc=0
else
  empty_builder_rc=$?
fi
t rehearsal-builder-empty-response-refused '' "$empty_builder_out"
t rehearsal-builder-empty-response-lookup-fails 1 "$empty_builder_rc"
if stale_builder_out="$(rehearsal_builder_pr_for_issue_from_json 179 "$STALE_BUILDER_PRS")"; then
  stale_builder_rc=0
else
  stale_builder_rc=$?
fi
t rehearsal-builder-stale-pr-cannot-satisfy-this-run '' "$stale_builder_out"
t rehearsal-builder-stale-pr-lookup-fails 1 "$stale_builder_rc"
t rehearsal-builder-run-specific-pr-resolves 12 \
  "$(rehearsal_builder_pr_for_issue_from_json 179 "$RIGHT_BUILDER_PRS")"
if prefix_builder_out="$(rehearsal_builder_pr_for_issue_from_json 179 "$PREFIX_BUILDER_PRS")"; then
  prefix_builder_rc=0
else
  prefix_builder_rc=$?
fi
t rehearsal-builder-wrong-issue-prefix-refused '' "$prefix_builder_out"
t rehearsal-builder-wrong-issue-prefix-lookup-fails 1 "$prefix_builder_rc"
if duplicate_builder_out="$(rehearsal_builder_pr_for_issue_from_json 179 "$DUPLICATE_BUILDER_PRS")"; then
  duplicate_builder_rc=0
else
  duplicate_builder_rc=$?
fi
t rehearsal-builder-duplicate-current-prs-refused '' "$duplicate_builder_out"
t rehearsal-builder-duplicate-current-prs-lookup-fails 1 "$duplicate_builder_rc"

BUILDER_HEAD="$(printf 'b%.0s' {1..40})"
BUILDER_OTHER_HEAD="$(printf 'c%.0s' {1..40})"
BUILDER_MARK='📣 round answered at head'
BUILDER_ROUND_STARTED_AT='2026-08-08T12:01:00Z'
BUILDER_PANEL_CONTENT="$(rehearsal_builder_fixture_panel_content builder host-reviewer)"
t rehearsal-builder-fixture-panel-is-author-specific \
  'panel[builder]=host-reviewer' "$BUILDER_PANEL_CONTENT"

if rehearsal_builder_is_draft_from_json '{"draft":true}'; then builder_draft_result=draft; else builder_draft_result=ready; fi
t rehearsal-builder-draft-object-read draft "$builder_draft_result"
if rehearsal_builder_is_draft_from_json '{"draft":false}'; then builder_draft_result=DRAFT; else builder_draft_result=refused; fi
t rehearsal-builder-ready-object-refused refused "$builder_draft_result"

BUILDER_COMMENTS='[
  {"user":{"login":"builder"},"body":"📣 round answered at head '"$BUILDER_HEAD"'","created_at":"2026-08-08T12:02:00Z"},
  {"user":{"login":"somebody-else"},"body":"📣 round answered at head '"$BUILDER_OTHER_HEAD"'","created_at":"2026-08-08T12:02:00Z"}
]'
if rehearsal_builder_has_answer_signal_from_json \
    "$BUILDER_MARK" builder "$BUILDER_HEAD" "$BUILDER_ROUND_STARTED_AT" "$BUILDER_COMMENTS"; then builder_signal_result=found; else builder_signal_result=missing; fi
t rehearsal-builder-current-head-signal-found found "$builder_signal_result"
if rehearsal_builder_has_answer_signal_from_json \
    "$BUILDER_MARK" builder "$BUILDER_OTHER_HEAD" "$BUILDER_ROUND_STARTED_AT" "$BUILDER_COMMENTS"; then builder_signal_result=WRONG; else builder_signal_result=refused; fi
t rehearsal-builder-other-author-signal-refused refused "$builder_signal_result"
BUILDER_TRAILING_SIGNALS="$(jq -cn \
  --arg head "$BUILDER_HEAD" --arg mark "$BUILDER_MARK" '[
    {user:{login:"builder"},body:($mark + " " + $head + " — all points answered"),created_at:"2026-08-08T12:02:00Z"},
    {user:{login:"builder"},body:($mark + " " + $head + "\n"),created_at:"2026-08-08T12:02:00Z"}
  ]')"
if rehearsal_builder_has_answer_signal_from_json \
    "$BUILDER_MARK" builder "$BUILDER_HEAD" "$BUILDER_ROUND_STARTED_AT" "$BUILDER_TRAILING_SIGNALS"; then
  builder_signal_result=found
else
  builder_signal_result=missing
fi
t rehearsal-builder-engine-compatible-trailing-signal-found found \
  "$builder_signal_result"

if rehearsal_builder_head_is_from_json \
    "$BUILDER_HEAD" '{"head":{"sha":"'"$BUILDER_HEAD"'"}}'; then
  builder_head_result=stable
else
  builder_head_result=moved
fi
t rehearsal-builder-fixture-head-stability-read stable "$builder_head_result"

BUILDER_PENDING_STATUS='{"statuses":[
  {"context":"drill/builder-head-settle","state":"success","created_at":"2026-08-08T12:00:00Z"},
  {"context":"drill/builder-head-settle","state":"pending","created_at":"2026-08-08T12:01:00Z"},
  {"context":"other","state":"failure","created_at":"2026-08-08T12:02:00Z"}
]}'
t rehearsal-builder-latest-check-state-is-pending pending \
  "$(rehearsal_builder_check_state_from_json \
    drill/builder-head-settle "$BUILDER_PENDING_STATUS")"
t rehearsal-builder-missing-check-context-is-empty '' \
  "$(rehearsal_builder_check_state_from_json missing "$BUILDER_PENDING_STATUS")"

BUILDER_REQUESTED='{"users":[{"login":"host-reviewer"}],"teams":[]}'
BUILDER_UNREQUESTED='{"users":[],"teams":[]}'
if rehearsal_builder_requested_from_json host-reviewer "$BUILDER_REQUESTED"; then builder_request_result=requested; else builder_request_result=missing; fi
t rehearsal-builder-settled-head-request-found requested "$builder_request_result"
if rehearsal_builder_requested_from_json host-reviewer "$BUILDER_UNREQUESTED"; then builder_request_result=EARLY; else builder_request_result=withheld; fi
t rehearsal-builder-pending-head-request-withheld withheld "$builder_request_result"

gh() {
  case "$*" in
    *pulls/9/requested_reviewers*) return 1 ;;
    *) return 2 ;;
  esac
}
if rehearsal_builder_not_requested owner/sandbox 9 host-reviewer; then
  builder_request_result=FAIL_OPEN
else
  builder_request_result=refused
fi
t rehearsal-builder-request-fetch-error-fails-closed refused \
  "$builder_request_result"
unset -f gh

t rehearsal-builder-signal-window-waits-before-signal waiting \
  "$(rehearsal_builder_signal_window_from_json \
    "$BUILDER_MARK" builder "$BUILDER_HEAD" "$BUILDER_ROUND_STARTED_AT" drill/builder-head-settle \
    '[]' "$BUILDER_PENDING_STATUS")"
t rehearsal-builder-signal-window-caught-at-pending caught \
  "$(rehearsal_builder_signal_window_from_json \
    "$BUILDER_MARK" builder "$BUILDER_HEAD" "$BUILDER_ROUND_STARTED_AT" drill/builder-head-settle \
    "$BUILDER_COMMENTS" "$BUILDER_PENDING_STATUS")"
t rehearsal-builder-stale-same-head-signal-waits waiting \
  "$(rehearsal_builder_signal_window_from_json \
    "$BUILDER_MARK" builder "$BUILDER_HEAD" '2026-08-08T12:03:00Z' drill/builder-head-settle \
    "$BUILDER_COMMENTS" "$BUILDER_PENDING_STATUS")"
BUILDER_SETTLED_STATUS='{"statuses":[
  {"context":"drill/builder-head-settle","state":"success","created_at":"2026-08-08T12:03:00Z"}
]}'
t rehearsal-builder-immediate-check-conclusion-is-named-skip-state closed:success \
  "$(rehearsal_builder_signal_window_from_json \
    "$BUILDER_MARK" builder "$BUILDER_HEAD" "$BUILDER_ROUND_STARTED_AT" drill/builder-head-settle \
    "$BUILDER_COMMENTS" "$BUILDER_SETTLED_STATUS")"
gh() {
  case "$*" in
    *issues/9/comments*) printf '%s\n' "$BUILDER_COMMENTS" ;;
    *commits/"$BUILDER_HEAD"/status*) printf '%s\n' "$BUILDER_SETTLED_STATUS" ;;
    *) return 2 ;;
  esac
}
BUILDER_WINDOW_SKIP_OUT="$({
  ok() { printf 'ok   %s\n' "$1"; }
  skip() { printf 'skip %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  rehearsal_wait_builder_signal_window \
    1 owner/sandbox 9 "$BUILDER_MARK" builder "$BUILDER_HEAD" \
    "$BUILDER_ROUND_STARTED_AT" drill/builder-head-settle
})"
t rehearsal-builder-immediate-check-conclusion-names-window 1 \
  "$(grep -cFx \
    'skip builder: pending-check signal window closed before it could be observed (check success); round answer signal was present' \
    <<<"$BUILDER_WINDOW_SKIP_OUT")"
unset -f gh

for builder_prereq_case in mark boundary; do
  builder_prereq_mark="$BUILDER_MARK"
  builder_prereq_after="$BUILDER_ROUND_STARTED_AT"
  builder_prereq_reason='changes-requested review boundary unresolved'
  if [ "$builder_prereq_case" = mark ]; then
    builder_prereq_mark=''
    builder_prereq_reason='installed answer mark unresolved'
  else
    builder_prereq_after=''
  fi
  gh() { printf 'unexpected gh call\n'; return 1; }
  BUILDER_PREREQ_OUT="$({
    ok() { printf 'ok   %s\n' "$1"; }
    skip() { printf 'skip %s\n' "$1"; }
    fail() { printf 'FAIL %s\n' "$1"; }
    rehearsal_wait_builder_signal_window_with_prereqs \
      1 owner/sandbox 9 "$builder_prereq_mark" builder "$BUILDER_HEAD" \
      "$builder_prereq_after" drill/builder-head-settle
  })"
  t "rehearsal-builder-$builder_prereq_case-prereq-skips-window" 1 \
    "$(grep -cFx \
      "skip builder: round answer signal window unavailable ($builder_prereq_reason)" \
      <<<"$BUILDER_PREREQ_OUT")"
  t "rehearsal-builder-$builder_prereq_case-prereq-cannot-pass-window" 0 \
    "$(grep -c '^ok   builder: round answer' <<<"$BUILDER_PREREQ_OUT")"
  t "rehearsal-builder-$builder_prereq_case-prereq-does-not-query" 0 \
    "$(grep -cFx 'unexpected gh call' <<<"$BUILDER_PREREQ_OUT")"
  unset -f gh
done

# Mutation required by #418: stage the disabled draft-return path as the PR
# object the sourceable assertion reads. It must name the live leg assertion,
# never silently pass a ready PR as if conversion happened.
BUILDER_DRAFT_MUTATION_OUT="$({
  ok() { printf 'ok   %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  check() { local name="$1"; shift; if "$@"; then ok "$name"; else fail "$name"; fi; }
  check "builder: changes-requested round returns PR to draft" \
    rehearsal_builder_is_draft_from_json '{"draft":false}'
})"
t rehearsal-builder-disabled-draft-return-reds 1 \
  "$(grep -cFx 'FAIL builder: changes-requested round returns PR to draft' \
    <<<"$BUILDER_DRAFT_MUTATION_OUT")"

# A premature request at the unsettled head must red the same assertion the
# live leg runs after the builder tick has completed.
# shellcheck disable=SC2317  # gh is invoked indirectly through the sourced helper
gh() {
  case "$*" in
    *pulls/9/requested_reviewers*) printf '%s\n' "$BUILDER_REQUESTED" ;;
    *) return 2 ;;
  esac
}
BUILDER_REQUEST_MUTATION_OUT="$({
  ok() { printf 'ok   %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  check() { local name="$1"; shift; if "$@"; then ok "$name"; else fail "$name"; fi; }
  check "builder: panel request withheld while head check is pending" \
    rehearsal_builder_not_requested owner/sandbox 9 host-reviewer
})"
t rehearsal-builder-premature-request-reds 1 \
  "$(grep -cFx \
    'FAIL builder: panel request withheld while head check is pending' \
    <<<"$BUILDER_REQUEST_MUTATION_OUT")"
unset -f gh

# A failed drill-owned success status must red at setup rather than waiting on
# the downstream request assertion for a transition that never happened.
# shellcheck disable=SC2317  # gh is invoked indirectly through the sourced helper
gh() { return 1; }
BUILDER_SETTLE_MUTATION_OUT="$({
  ok() { printf 'ok   %s\n' "$1"; }
  fail() { printf 'FAIL %s\n' "$1"; }
  check() { local name="$1"; shift; if "$@"; then ok "$name"; else fail "$name"; fi; }
  check "builder: settled head status established" \
    rehearsal_set_builder_head_status owner/sandbox "$BUILDER_HEAD" \
    drill/builder-head-settle success 'drill releases the settled-head panel request'
})"
t rehearsal-builder-settle-write-failure-reds-at-setup 1 \
  "$(grep -cFx 'FAIL builder: settled head status established' \
    <<<"$BUILDER_SETTLE_MUTATION_OUT")"
unset -f gh

# Pin the live sequence too: host verdict, pending status, concurrent draft
# observation, signal-at-pending assertion, withheld request, success, request.
BUILDER_LIVE_BLOCK="$(sed -n '/builder_head=.*pulls.*head.sha/,/panel request issued after head settles/p' \
  "$ROOT/drill/rehearsal.sh")"
while IFS='|' read -r builder_live_case builder_live_token; do
  if grep -Fq "$builder_live_token" <<<"$BUILDER_LIVE_BLOCK"; then
    t "rehearsal-builder-live-fix-round-$builder_live_case" wired wired
  else
    t "rehearsal-builder-live-fix-round-$builder_live_case" wired MISSING
  fi
done <<'EOF'
1|event=REQUEST_CHANGES
2|host changes-requested review submitted
3|state=pending
4|pending head status established
5|builder_tick_pid=$!
6|changes-requested round returns PR to draft
7|rehearsal_wait_builder_signal_window_with_prereqs
8|builder_round_started_at
9|panel request withheld while head check is pending
10|rehearsal_set_builder_head_status
11|settled head status established
12|panel request issued after head settles
EOF
# shellcheck disable=SC2016  # match the literal background-pid wait in the drill
case "$BUILDER_LIVE_BLOCK" in
  *'wait "$builder_tick_pid"'*'panel request withheld while head check is pending'*'rehearsal_set_builder_head_status'*)
    builder_gate_order=ordered ;;
  *) builder_gate_order=WRONG ;;
esac
t rehearsal-builder-pending-gate-probed-after-tick ordered \
  "$builder_gate_order"

OCCUPIED_BUILDER_OUT="$({
  fail() { printf 'FAIL %s\n' "$1"; }
  skip() { printf 'skip %s\n' "$1"; }
  rehearsal_report_occupied_builder_slot builder
})"
t rehearsal-builder-occupied-slot-fails-opened-pr 1 \
  "$(grep -cFx 'FAIL builder: opened a PR for the ready issue' <<<"$OCCUPIED_BUILDER_OUT")"
t rehearsal-builder-occupied-slot-fails-run-specific-authorship 1 \
  "$(grep -cFx "FAIL builder: PR authored by builder for this run's fixture issue" \
    <<<"$OCCUPIED_BUILDER_OUT")"
t rehearsal-builder-occupied-slot-skips-unreachable-checks \
  'builder fixture is unassigned (ready+assigned is not pickable)|builder: PR branch is build/*|builder: issue moved off ready (claimed)|builder: no duplicate PR on re-tick|builder: fixture panel names the host reviewer|builder: initial PR is ready for its fixture panel|builder: host reviewer requested for initial round|builder: installed round-answer mark resolves|builder: host changes-requested review submitted|builder: pending head status established|builder: changes-requested round returns PR to draft|builder: round answer is signalled while head check is pending|builder: fix round kept the fixture head stable|builder: panel request withheld while head check is pending|builder: settled head status established|builder: panel request issued after head settles' \
  "$(sed -n 's/^skip //p' <<<"$OCCUPIED_BUILDER_OUT" | paste -sd'|' -)"

MISSING_BUILDER_PR_OUT="$({
  skip() { printf 'skip %s\n' "$1"; }
  rehearsal_report_missing_builder_pr
})"
t rehearsal-builder-missing-pr-skips-unreachable-checks \
  'builder: initial PR is ready for its fixture panel|builder: host reviewer requested for initial round|builder: installed round-answer mark resolves|builder: host changes-requested review submitted|builder: pending head status established|builder: changes-requested round returns PR to draft|builder: round answer is signalled while head check is pending|builder: fix round kept the fixture head stable|builder: panel request withheld while head check is pending|builder: settled head status established|builder: panel request issued after head settles' \
  "$(sed -n 's/^skip //p' <<<"$MISSING_BUILDER_PR_OUT" | paste -sd'|' -)"

# --- rehearsal reviewer announce ordering (#192) --------------------------
# shellcheck source=drill/review-order.sh
source "$ROOT/drill/review-order.sh"
REVIEW_HEAD="$(printf 'a%.0s' {1..40})"
REVIEW_BEFORE_COMMENTS='[{"user":{"login":"reviewer"},"body":"🔎 reviewing head '"$REVIEW_HEAD"'","created_at":"2026-07-30T10:00:00Z","guest_clock":"2099-01-01T00:00:00Z"}]'
REVIEW_AFTER_COMMENTS='[{"user":{"login":"reviewer"},"body":"🔎 reviewing head '"$REVIEW_HEAD"'","created_at":"2026-07-30T10:06:00Z","guest_clock":"2000-01-01T00:00:00Z"}]'
REVIEW_VERDICTS='[{"user":{"login":"reviewer"},"commit_id":"'"$REVIEW_HEAD"'","state":"APPROVED","submitted_at":"2026-07-30T10:05:00Z"}]'

if rehearsal_review_announce_precedes_verdict_from_json \
    reviewer "$REVIEW_HEAD" "$REVIEW_BEFORE_COMMENTS" "$REVIEW_VERDICTS"; then
  review_order_rc=0
else
  review_order_rc=$?
fi
t rehearsal-review-announce-before-verdict-rc 0 "$review_order_rc"

if review_order_out="$(rehearsal_review_announce_precedes_verdict_from_json \
    reviewer "$REVIEW_HEAD" "$REVIEW_AFTER_COMMENTS" "$REVIEW_VERDICTS" 2>&1)"; then
  review_order_rc=0
else
  review_order_rc=$?
fi
t rehearsal-review-announce-after-verdict-rc 5 "$review_order_rc"
case "$review_order_out" in
  *"review ordering: announce must precede verdict"*) r1=named ;;
  *) r1=missing ;;
esac
t rehearsal-review-announce-after-verdict-names-ordering named "$r1"
# The mutation leaves the two existing predicates satisfied: the announce is
# still present at this head and still appears exactly once.
t rehearsal-review-after-verdict-presence-still-passes 1 \
  "$(jq -r --arg h "$REVIEW_HEAD" '[.[] | select(.body == ("🔎 reviewing head " + $h))] | length' \
    <<<"$REVIEW_AFTER_COMMENTS")"
t rehearsal-review-after-verdict-dedup-still-passes 1 \
  "$(jq -r '[.[] | select(.body | startswith("🔎 reviewing head"))] | length' \
    <<<"$REVIEW_AFTER_COMMENTS")"


suite_finish
