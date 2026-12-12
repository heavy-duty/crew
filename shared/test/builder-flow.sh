#!/usr/bin/env bash
# shared/test/builder-flow.sh — the builder's jq predicates and flow: blockers, converged, round-log, the handoff, build duty, the two-boundary rule.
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


# --- blockers.jq: corpus-shaped fixtures --------------------------------
BJQ="$SHARED/lib/jq/blockers.jq"
S='{"5":"CLOSED","6":"MERGED","10":"CLOSED","7":"OPEN"}'

# The canonical body shape from the triage contract, all blockers landed —
# including one inside the clause's parentheses; "Blocks #13" is the inverse
# relation and must not parse.
b1='[{"number":21,"body":"Part of #1. Blocked by #5, #6 (and #10 for the bootstrap). Blocks #13 (needs a tag)."}]'
t blockers-landed "21" "$(jq -r --argjson S "$S" -f "$BJQ" <<<"$b1")"

# One blocker still open → stays blocked.
b2='[{"number":22,"body":"Blocked by #5 and #7."}]'
t blockers-open "" "$(jq -r --argjson S "$S" -f "$BJQ" <<<"$b2")"

# Unknown number → fail-safe: counts as still-open.
b3='[{"number":23,"body":"Blocked by #999."}]'
t blockers-unknown "" "$(jq -r --argjson S "$S" -f "$BJQ" <<<"$b3")"

# Cross-repo blocker must NOT resolve against the local number map — triage
# flips those by hand (TRIAGE.md). #5 is CLOSED locally, but this "#5" is
# other-org/other-repo#5.
b4='[{"number":24,"body":"Blocked by other-org/other-repo#5."}]'
t blockers-crossrepo "" "$(jq -r --argjson S "$S" -f "$BJQ" <<<"$b4")"

# Lowercase clause, sentence-final stop honored: #7 after the period is not
# part of the clause.
b5='[{"number":25,"body":"blocked by #5. Also mentions #7 later."}]'
t blockers-lowercase "25" "$(jq -r --argjson S "$S" -f "$BJQ" <<<"$b5")"

# No clause at all → no lead.
b6='[{"number":26,"body":"Depends on vibes."},{"number":27,"body":null}]'
t blockers-none "" "$(jq -r --argjson S "$S" -f "$BJQ" <<<"$b6")"

# Two issues, one unblockable → only that one reported.
b7='[{"number":28,"body":"Blocked by #5."},{"number":29,"body":"Blocked by #7."}]'
t blockers-mixed "28" "$(jq -r --argjson S "$S" -f "$BJQ" <<<"$b7")"

# --- #632: a cross-repo blocker is a member keyed by its whole token ------
# The member set itself, read through the file's own `def blockers` (the same
# extraction the (e)/(f) byte-identity assertion makes), so each grammar rule
# below is pinned on what reaches $b rather than only on the verdict.
BJQ_DEF="$(sed -n '/^def blockers:/,/;$/p' "$BJQ")"
bjq_set() { jq -nc --arg b "$1" "$BJQ_DEF"' ($b | blockers)'; }

# heavy-duty/landing-site#40's declaration verbatim: the locals landed and the
# cross-repo gate still standing. Its bare number is ABSENT from $S, which is
# the live shape — $S is built from this repository's board. Under the grammar
# as shipped the qualified reference was dropped before the state test, `all`
# ran over the two survivors and emitted 40: the false lead that fired twice.
S632='{"38":"CLOSED","39":"CLOSED"}'
LS40='Blocked by #38, #39, heavy-duty/incubator#421.'
b8="$(jq -nc --arg b "$LS40" '[{number:40,body:$b}]')"
t blockers-crossrepo-mixed-holds "" "$(jq -r --argjson S "$S632" -f "$BJQ" <<<"$b8")"
t blockers-crossrepo-member-is-whole-token \
  '["38","39","heavy-duty/incubator#421"]' "$(bjq_set "$LS40")"

# The wrong-repo collision: the cross-repo number PRESENT in $S as CLOSED —
# this repository's own #421. A naive bare-#N widening resolves
# incubator#421 against it and emits 40 by the same false lead; keyed by the
# whole token the member can never resolve, reads OPEN, and holds.
S632C='{"38":"CLOSED","39":"CLOSED","421":"CLOSED"}'
t blockers-crossrepo-collision-holds "" "$(jq -r --argjson S "$S632C" -f "$BJQ" <<<"$b8")"

# The unowned form `repo#N` (TRIAGE.md's other spelling) is a member too, and
# holds the same way against a CLOSED local of the same number.
b9='[{"number":41,"body":"Blocked by box#236."}]'
t blockers-unowned-crossrepo-holds "" "$(jq -r --argjson S '{"236":"CLOSED"}' -f "$BJQ" <<<"$b9")"
t blockers-unowned-member-is-whole-token '["box#236","7"]' "$(bjq_set 'Blocked by box#236 and #7.')"

# A closed same-repo blocker beside the cross-repo one is still NOT what holds
# the issue: drop the cross-repo member and the same locals release it. This
# is the control that the hold above is the reference's and not the locals'.
b10='[{"number":42,"body":"Blocked by #38, #39."}]'
t blockers-crossrepo-control-locals-release "42" "$(jq -r --argjson S "$S632" -f "$BJQ" <<<"$b10")"

# The alternation is ordered so a bare #N is keyed by its NUMBER, never
# captured with its "#": an all-optional owner prefix also matches a bare
# reference, after which $S misses and every local blocker silently reads
# OPEN — blockers-landed and blockers-mixed red the moment that happens, and
# this pins the member itself.
t blockers-bare-member-is-bare-number '["5"]' "$(bjq_set 'Blocked by #5.')"

# --- #632: the clause ends at a sentence boundary, not the first literal "."
# A qualified token carries no "." of its own, so the stop that closes the
# sentence after it ends the clause and the token stays whole.
t blockers-clause-ends-after-qualified-token \
  '["heavy-duty/la-familia-site#5"]' "$(bjq_set 'Blocked by heavy-duty/la-familia-site#5. Part of #9.')"
# A "." followed by a letter or digit is inside a token, not a terminator, so
# a parenthesised aside naming a version no longer truncates the declaration
# at its dot — under the literal-"." span this read ["5"] and dropped #6.
t blockers-dot-inside-token-keeps-clause '["5","6"]' \
  "$(bjq_set 'Blocked by #5 (see v1.2 notes), #6. Blocks #7.')"
# ";" terminates too, as ceremony's reconciler reads it.
t blockers-semicolon-ends-clause '["5"]' "$(bjq_set 'Blocked by #5; #6 is only prose.')"
# A soft-wrapped declaration continues across its newline (ceremony's own
# fixture shape): a newline is not a sentence end.
t blockers-soft-wrap-continues '["12","7"]' \
  "$(bjq_set $'Blocked by #12 (first),\n#7 (soft-wrapped second). Blocks #44.')"

# --- #632: a quoted marker is a quotation, not a declaration -------------
# crew#642's shape: a body quoting ANOTHER issue's hold clause in prose, in a
# code span, followed by a sentence listing stranded numbers before the first
# "." — this parsed to a six-member phantom set and was repaired by hand with
# a hyphen. The issue's own Dependencies line declares nothing.
B642=$'> [#589](https://github.com/o/r/issues/589) declares `Blocked by #588` and is open and `blocked`, so the blocker parse over every open `blocked` body finds this number: *"an issue that strands nothing is `post-merge` working as intended"* — this one stranded #589, and #590, #607, #624 and #632 behind it.\n\n**Blocked by: nothing.** No file is touched.'
t blockers-quoted-clause-in-prose-is-not-declared '[]' "$(bjq_set "$B642")"
# ...and with every number of that phantom set CLOSED, the issue is not a
# lead: no member, no nomination.
b11="$(jq -nc --arg b "$B642" '[{number:642,body:$b}]')"
S642='{"588":"CLOSED","589":"CLOSED","590":"CLOSED","607":"CLOSED","624":"CLOSED","632":"CLOSED"}'
t blockers-quoted-clause-no-phantom-lead "" "$(jq -r --argjson S "$S642" -f "$BJQ" <<<"$b11")"
# crew#602's shape: the two-word phrase in backticks ending a paragraph, a
# table of issue links right after it. The span used to run through the
# table into [#240].
t blockers-quoted-phrase-before-table-is-not-declared '[]' \
  "$(bjq_set $'The paragraph ends on `Blocked by`\n\n| issue | why |\n|---|---|\n| [#240](https://github.com/o/r/issues/240) | prose |')"
# A quotation in double quotes is a quotation too.
t blockers-quoted-clause-in-quotes-is-not-declared '[]' \
  "$(bjq_set '*"Blocked by #5"* is how #9 reads its gate.')"
# A live declaration beside a quoted one keeps exactly its own members.
# A `.` or `;` INSIDE PARENTHESES never ends the clause (#763 review): the
# parenthetical is prose about a member, and the members after it are still
# declared. Outside parentheses the `; ` terminator stands.
t blockers-a-semicolon-inside-parentheses-does-not-end-the-clause '["5","7"]' \
  "$(bjq_set 'Blocked by #5 (the step; see logs) and #7.')"
t blockers-a-dot-inside-parentheses-does-not-end-the-clause '["5","7"]' \
  "$(bjq_set 'Blocked by #5 (see the log. it is long) and #7.')"
t blockers-a-semicolon-outside-parentheses-still-ends-it '["5"]' \
  "$(bjq_set 'Blocked by #5; #7 is unrelated.')"
t blockers-a-dotted-repository-inside-parentheses-survives '["foo.js/bar#3","9"]' \
  "$(bjq_set 'Blocked by foo.js/bar#3 (upstream) and #9.')"
# Every level of parentheses, and a parenthesis never closed: the aside runs
# to the end of its line (#763 re-review).
t blockers-nested-parentheses-do-not-end-the-clause '["5","7"]' \
  "$(bjq_set 'Blocked by #5 (see (the step); logs) and #7.')"
t blockers-an-unclosed-parenthesis-runs-to-the-end-of-its-line '["5","7"]' \
  "$(bjq_set 'Blocked by #5 (the step; see logs and #7.')"
t blockers-an-unclosed-parenthesis-does-not-swallow-the-next-line '["5"]' \
  "$(bjq_set $'Blocked by #5 (the step; see logs.\n\nUnrelated: #7 is closed.')"
# ...nor the next SENTENCE: a full stop, a space and a capital inside an
# unclosed aside is prose moving on, and the clause ends with the aside
# (#763 round 3 — "Follow-up #7 tracks the docs" held the issue on #7).
t blockers-an-unclosed-parenthesis-ends-at-a-sentence-break '["5"]' \
  "$(bjq_set 'Blocked by #5 (lands soon. Follow-up #7 tracks the docs.')"
t blockers-a-lowercase-continuation-inside-an-unclosed-aside-is-not-a-break '["5","7"]' \
  "$(bjq_set 'Blocked by #5 (see the log. it is long, and #7 too.')"
# A sentence may open on a reference: "#7 is the follow-up" after the stop is
# the next sentence, not the aside going on (#763 round 4).
t blockers-a-sentence-opening-on-a-reference-is-a-break '["5"]' \
  "$(bjq_set 'Blocked by #5 (pending CI. #7 is the follow-up.')"
# shellcheck disable=SC2016  # the backticks are the fixture body's own prose
t blockers-live-clause-beside-quote '["5"]' \
  "$(bjq_set 'Blocked by #5. The sibling declares `Blocked by #7` and holds.')"
# A struck-through or emphasised marker still declares: markup around the
# marker is not quotation.
t blockers-struck-and-bold-markers-still-declare '["5","6"]' \
  "$(bjq_set '~~Blocked by #5.~~ **Blocked by #6.** Collision, measured per file.')"

# --- converged.jq: handoff predicate ------------------------------------
CJQ="$SHARED/lib/jq/converged.jq"
PANEL='["rev-a","rev-b"]'
mk_pr() {  # head mergeable labels requests reviews
  jq -n --arg head "$1" --arg m "$2" --argjson labels "$3" --argjson reqs "$4" --argjson revs "$5" \
    '{data:{repository:{pullRequest:{
      headRefOid:$head, mergeable:$m,
      labels:{nodes:($labels|map({name:.}))},
      reviewRequests:{nodes:($reqs|map({requestedReviewer:{login:.}}))},
      latestOpinionatedReviews:{nodes:$revs}}}}}'
}
H="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
CJ_OLD="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
REVS_OK='[{"author":{"login":"rev-a"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"'$H'"}}]'
REVS_STALE='[{"author":{"login":"rev-a"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"'$CJ_OLD'"}}]'
# The maintainer (#452). Off-panel by construction — that is the whole reason
# the human's verdict needed its own term here — and the ONE off-panel identity
# this predicate reads.
CJ_HUMAN="danmt"
# The clock D1's ordering is read against, #286's rule applied to the human's
# verdict: CJ_T_BLOCK is when the block landed, CJ_T_SIG_NEW a signal that
# ANSWERS it, CJ_T_SIG_OLD one that merely PREDATES it.
CJ_T_SIG_OLD="2026-08-11T09:00:00Z"
CJ_T_BLOCK="2026-08-11T10:00:00Z"
CJ_T_SIG_NEW="2026-08-11T11:00:00Z"
# No signal posted — the shape answered-head.jq returns when the session has
# never declared a round answered on this PR, and the default here because most
# of these fixtures are indifferent to it.
CJ_NO_SIG='{"sha":"","createdAt":""}'
CJ_ME="builder-me"
CJ_MARK="🤝 handed off at head"   # MARK_HANDOFF, the wire string (fleet.defaults.conf)
cj() {  # cj [signal-json] [panel-json] [human]
  jq -r --argjson panel "${2:-$PANEL}" --argjson roster "${4:-${2:-$PANEL}}" --arg me "$CJ_ME" --arg mark_handoff "$CJ_MARK" \
    --arg human "${3-$CJ_HUMAN}" --argjson signal "${1:-$CJ_NO_SIG}" -f "$CJQ"
}

t converged-true true \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$REVS_OK" | cj)"
t converged-outstanding-req false \
  "$(mk_pr "$H" MERGEABLE '[]' '["rev-b"]' "$REVS_OK" | cj)"
t converged-offpanel-req-ignored true \
  "$(mk_pr "$H" MERGEABLE '[]' '["danmt"]' "$REVS_OK" | cj)"
t converged-stale-approval false \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$REVS_STALE" | cj)"
# The refire guard is the engine's own mark since #535, never the label: a
# head carrying my `MARK_HANDOFF <head>` comment is handed-off, and the label
# alone changes nothing in either direction.
t converged-already-handed handed-off \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$REVS_OK" \
     | jq --arg me "$CJ_ME" --arg body "$CJ_MARK $H" '.data.repository.pullRequest.comments = {nodes:[{author:{login:$me},body:$body}]}' | cj)"
t converged-label-alone-is-not-handed true \
  "$(mk_pr "$H" MERGEABLE '["state:needs-human"]' '[]' "$REVS_OK" | cj)"
t converged-unknown-mergeable defer-unknown \
  "$(mk_pr "$H" UNKNOWN '[]' '[]' "$REVS_OK" | cj)"
t converged-conflicting false \
  "$(mk_pr "$H" CONFLICTING '[]' '[]' "$REVS_OK" | cj)"
# An empty panel must never converge vacuously (bare panel= line).
t converged-empty-panel false \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' '[]' | cj '' '[]')"

# --- #452: the HUMAN's own verdict disqualifies convergence -------------------
# BUILDER.md's Handoff ends "address what comes back and re-hand-off the same
# way", and this predicate is what made that impossible: every wake is scoped to
# $panel and the maintainer is off-panel, so a human CHANGES_REQUESTED left this
# true — the panel still approved the head, and a review does not move
# mergeable. The reconciler took state:needs-human off, the next tick refired
# the handoff, re-requested the human and re-set the label, and the reconciler's
# human-request clause made it stick. The PR bounced back at the human carrying
# a fresh nag and the change request never reached the builder.
CJ_BLOCK_AT_HEAD='[{"author":{"login":"rev-a"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"'$CJ_HUMAN'"},"state":"CHANGES_REQUESTED","submittedAt":"'$CJ_T_BLOCK'","commit":{"oid":"'$H'"}}]'
CJ_BLOCK_SUPERSEDED='[{"author":{"login":"rev-a"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"'$CJ_HUMAN'"},"state":"CHANGES_REQUESTED","submittedAt":"'$CJ_T_BLOCK'","commit":{"oid":"'$CJ_OLD'"}}]'
CJ_HUMAN_APPROVED='[{"author":{"login":"rev-a"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"'$CJ_HUMAN'"},"state":"APPROVED","submittedAt":"'$CJ_T_BLOCK'","commit":{"oid":"'$H'"}}]'
cj_sig() { jq -cn --arg sha "$1" --arg at "$2" '{sha:$sha,createdAt:$at}'; }

# The headline: a standing human block at the head, never answered.
t converged-human-block-at-head false \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_BLOCK_AT_HEAD" | cj)"
# D1's SPEND, and the reason the disqualifier is not simply permanent: an answer
# with argument moves no head, so request-panel.jq finds nobody to re-request —
# the panel already approves this tree — and only the handoff can put the PR back
# in front of the human. A signal at this head, posted after the block, converges.
t converged-human-block-answered true \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_BLOCK_AT_HEAD" | cj "$(cj_sig "$H" "$CJ_T_SIG_NEW")")"
# MUST-FAIL, the #286 ordering: a signal that PREDATES the block did not answer
# it. Reading the sha alone — the licence before #286 gave it a createdAt — would
# let one signal posted before the human ever reviewed cancel every later block.
t converged-human-block-stale-signal false \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_BLOCK_AT_HEAD" | cj "$(cj_sig "$H" "$CJ_T_SIG_OLD")")"
# An equal-second tie holds, exactly as it does in request-panel.jq: fail-closed
# costs one tick and the next signal clears it.
t converged-human-block-tied-signal false \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_BLOCK_AT_HEAD" | cj "$(cj_sig "$H" "$CJ_T_BLOCK")")"
# A signal for some OTHER head is not a signal at this one, however new it is.
t converged-human-block-signal-other-head false \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_BLOCK_AT_HEAD" | cj "$(cj_sig "$CJ_OLD" "$CJ_T_SIG_NEW")")"
# MUST-FAIL, D1's HEAD SCOPING. The block sits at a superseded head and the panel
# approves the current one — the builder pushed the fix. This MUST converge: the
# handoff is the only thing that re-requests the human, so an any-head
# disqualifier would stop the very act that clears it. Deadlock, not caution.
t converged-human-block-superseded-head true \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_BLOCK_SUPERSEDED" | cj)"
# The human approving changes nothing — only CHANGES_REQUESTED closes a round.
t converged-human-approved true \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_HUMAN_APPROVED" | cj)"
# MUST-FAIL, D3: $human ALONE, never "not in $panel". An advisory off-panel
# reviewer stays advisory (BUILDER.md) and triage does not vote on PRs. Keying on
# panel membership passes every other case here and blocks every handoff on the
# board the first time anyone off-panel leaves a verdict.
CJ_ADVISORY_BLOCK='[{"author":{"login":"rev-a"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"dan-claude-bot"},"state":"CHANGES_REQUESTED","submittedAt":"'$CJ_T_BLOCK'","commit":{"oid":"'$H'"}}]'
t converged-advisory-block-ignored true \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_ADVISORY_BLOCK" | cj)"
# An empty $human matches nobody: what a caller that is not asking about a round
# passes, and the guard that keeps a fleet with no FLEET_HUMAN configured from
# matching a review whose author.login the API returned as null.
t converged-empty-human-arg-ignores-block true \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_BLOCK_AT_HEAD" | cj '' '' '')"
# A block with NO submittedAt holds, the same fail-closed direction: an absent
# timestamp cannot prove the signal answered it.
CJ_BLOCK_UNTIMED="$(printf '%s' "$CJ_BLOCK_AT_HEAD" | jq -c 'map(del(.submittedAt))')"
t converged-human-block-untimed-holds false \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$CJ_BLOCK_UNTIMED" | cj "$(cj_sig "$H" "$CJ_T_SIG_NEW")")"

# --- round-log.jq: render bounded round facts into the PR body (#504) --------
# Input is the GraphQL pullRequest payload; output is the NEW body when a round
# is un-recorded, or "" when every round is already marked. A round is a head
# SHA with an opinionated verdict. The body gets facts and a permalink to the
# author's existing reply — never the reply bytes. Each row retains the legacy
# `<!-- round:<sha> -->` idempotency marker, so old verbatim entries are kept.
RLJQ="$SHARED/lib/jq/round-log.jq"
RL_ME="me-bot"
RL_O1="1111111111111111111111111111111111111111"
RL_O2="2222222222222222222222222222222222222222"
mk_rl() {  # <body> <reviews-json> <comments-json> [commits-json] [head-oid-json]
  jq -n --arg body "$1" --argjson reviews "$2" --argjson comments "$3" \
    --argjson commits "${4:-[]}" --argjson head "${5:-null}" \
    '{data:{repository:{pullRequest:{
      body:$body, headRefOid:$head, commits:{nodes:$commits},
      reviews:{nodes:$reviews}, comments:{nodes:$comments}}}}}'
}
RL_REVS="$(printf '[{"author":{"login":"rev-a"},"state":"CHANGES_REQUESTED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T01:00:00Z"},{"author":{"login":"rev-a"},"state":"CHANGES_REQUESTED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T03:00:00Z"}]' "$RL_O1" "$RL_O2")"
RL_REVS1="$(printf '[{"author":{"login":"rev-a"},"state":"CHANGES_REQUESTED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T01:00:00Z"}]' "$RL_O1")"
RL_COMS='[{"author":{"login":"me-bot"},"body":"answering round one","url":"https://example.test/reply-1","createdAt":"2026-01-01T02:00:00Z"},{"author":{"login":"me-bot"},"body":"answering round two","url":"https://example.test/reply-2","createdAt":"2026-01-01T04:00:00Z"}]'
# rl = handoff/record-all mode ($final=true): finalize every round including the
# live last one — the record-all semantics these fixtures assert. rl_live =
# per-tick mode ($final=false): defer the live round, record only superseded ones.
rl_args() {
  jq -r --arg me "$RL_ME" --argjson final "$1" \
    --arg mark_answered '📣 round answered at head' \
    --arg mark_addressing '🔧 addressing round on head' \
    --arg mark_resume '⟲ resuming from' \
    --arg mark_handoff '🤝 handed off at head' \
    -f "$RLJQ"
}
rl() { rl_args true; }
rl_live() { rl_args false; }

# Two rounds, both answered, no markers in body → fixed-shape rows, oldest first.
RL_OUT="$(mk_rl "Body preamble." "$RL_REVS" "$RL_COMS" | rl)"
case "$RL_OUT" in *"## Round log"*) r1=yes ;; *) r1=no ;; esac
t roundlog-appends-section yes "$r1"
case "$RL_OUT" in *"round:$RL_O1"*"round:$RL_O2"*) r1=ordered ;; *) r1=no ;; esac
t roundlog-markers-oldest-first ordered "$r1"
case "$RL_OUT" in *"[reply](https://example.test/reply-1)"*"[reply](https://example.test/reply-2)"*) r1=both ;; *) r1=no ;; esac
t roundlog-both-reply-links-present both "$r1"
case "$RL_OUT" in *"answering round"*) r1=COPIED ;; *) r1=bounded ;; esac
t roundlog-reply-bytes-are-not-copied bounded "$r1"
case "$RL_OUT" in *"| 1 | \`$RL_O1\` | @rev-a requested changes |"*) r1=yes ;; *) r1=no ;; esac
t roundlog-row-carries-head-and-verdicts yes "$r1"

# Both markers already in the body → nothing to add (the retried-tick no-op).
RL_OUT2="$(mk_rl "preamble <!-- round:$RL_O1 --> and <!-- round:$RL_O2 -->" "$RL_REVS" "$RL_COMS" | rl)"
t roundlog-idempotent-empty "" "$RL_OUT2"

# A terminal passing round can have no author reply; its link cell is an em dash.
RL_OUT3="$(mk_rl "Body." "$RL_REVS1" '[]' | rl)"
case "$RL_OUT3" in *"| 1 | \`$RL_O1\` | @rev-a requested changes | — |"*) r1=yes ;; *) r1=no ;; esac
t roundlog-no-reply-recorded yes "$r1"

# An existing `## Round log` section is extended; sibling sections are kept.
RL_BODY_SEC="$(printf 'Intro.\n\n## Round log\n\nolder entry\n\n## Worklog\n\n- [x] a')"
RL_OUT4="$(mk_rl "$RL_BODY_SEC" "$RL_REVS1" "$RL_COMS" | rl)"
case "$RL_OUT4" in *"## Worklog"*"- [x] a"*) r1=kept ;; *) r1=LOST ;; esac
t roundlog-preserves-sibling-sections kept "$r1"
case "$RL_OUT4" in *"older entry"*"round:$RL_O1"*"## Worklog"*) r1=in-section ;; *) r1=no ;; esac
t roundlog-inserts-into-existing-section in-section "$r1"

# A sibling table after the Round log is not a candidate row. A renderer whose
# row scan runs to end-of-body rewrites Evidence's first row as round 1.
RL_SIBLING_TABLE="$(printf '%s\n\n## Evidence\n\n| item | result |\n| --- | --- |\n| sibling bytes | stay here |' "$RL_BODY_SEC")"
RL_SIBLING_OUT="$(mk_rl "$RL_SIBLING_TABLE" "$RL_REVS1" "$RL_COMS" | rl)"
case "$RL_SIBLING_OUT" in *"| sibling bytes | stay here |"*) r1=kept ;; *) r1=REWRITTEN ;; esac
t roundlog-never-treats-a-sibling-table-as-a-round-row kept "$r1"
case "$RL_SIBLING_OUT" in *"| item | result |"*) r1=kept ;; *) r1=REWRITTEN ;; esac
t roundlog-never-rewrites-a-sibling-table-header kept "$r1"

# A fact header quoted outside Round log is not evidence that the section owns
# a fact table. The renderer must still add the scoped table and its row.
RL_QUOTED_HEADER="$(printf '## Worklog\n\nQuoted shape: %s\n\n## Round log\n\nlegacy entry' '| # | head | verdicts | reply | requested | done |')"
RL_QUOTED_OUT="$(mk_rl "$RL_QUOTED_HEADER" "$RL_REVS1" "$RL_COMS" | rl)"
t roundlog-outside-header-does-not-suppress-scoped-table 2 \
  "$(grep -cF '| # | head | verdicts | reply | requested | done |' <<<"$RL_QUOTED_OUT")"
case "$RL_QUOTED_OUT" in *"## Round log"*"round:$RL_O1"*) r1=scoped ;; *) r1=MISSING ;; esac
t roundlog-outside-header-keeps-rendered-row-in-section scoped "$r1"

# A Round log can legally be the body's first section. The migration must add
# its fact table there rather than append a duplicate `## Round log` section.
RL_FIRST="$(mk_rl '## Round log

legacy preamble' "$RL_REVS1" "$RL_COMS" | rl)"
t roundlog-start-of-body-section-is-not-duplicated 1 \
  "$(grep -c '^## Round log$' <<<"$RL_FIRST")"

# Round 1 already recorded, round 2 not → only round 2 appended (no dup).
RL_OUT5="$(mk_rl "has <!-- round:$RL_O1 --> already" "$RL_REVS" "$RL_COMS" | rl)"
case "$RL_OUT5" in *"round:$RL_O2"*) r1=yes ;; *) r1=no ;; esac
t roundlog-partial-appends-missing yes "$r1"
case "$RL_OUT5" in *"reply-1"*) r1=DUP ;; *) r1=clean ;; esac
t roundlog-partial-skips-recorded clean "$r1"

# The builder's prose and Current state are owned bytes. Rendering replaces
# only the first four cells of an existing row and leaves both prose cells and
# Current state intact.
RL_AUTHORED="$(printf 'Intro.\n\n## Round log\n\n### Current state\n\nBuilder state stays byte-for-byte.\n\n### Rounds\n\n| # | head | verdicts | reply | requested | done |\n| --- | --- | --- | --- | --- | --- |\n| 1 | — | — | — | asked prose exactly | done prose exactly |')"
RL_AUTHORED_OUT="$(mk_rl "$RL_AUTHORED" "$RL_REVS1" "$RL_COMS" | rl)"
case "$RL_AUTHORED_OUT" in *"Builder state stays byte-for-byte."*) r1=kept ;; *) r1=LOST ;; esac
t roundlog-preserves-current-state kept "$r1"
case "$RL_AUTHORED_OUT" in *"| asked prose exactly | done prose exactly "*"round:$RL_O1"*) r1=kept ;; *) r1=LOST ;; esac
t roundlog-preserves-builder-prose-cells kept "$r1"

# Legacy verbatim rounds do not occupy fact-table positions. Match an authored
# migration row by its leading round-number cell and preserve its prose.
RL_MIGRATION="$(printf '## Round log\n\nlegacy one <!-- round:%s -->\nlegacy two <!-- round:%s -->\n\n%s\n%s\n| 3 | — | — | — | migration ask | migration done |' \
  "$RL_O1" "$RL_O2" '| # | head | verdicts | reply | requested | done |' \
  '| --- | --- | --- | --- | --- | --- |')"
RL_O3="3333333333333333333333333333333333333333"
RL_REVS3="$(printf '[{"author":{"login":"rev-a"},"state":"CHANGES_REQUESTED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T01:00:00Z"},{"author":{"login":"rev-a"},"state":"CHANGES_REQUESTED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T03:00:00Z"},{"author":{"login":"rev-a"},"state":"CHANGES_REQUESTED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T05:00:00Z"}]' "$RL_O1" "$RL_O2" "$RL_O3")"
RL_COMS3="$(printf '[{"author":{"login":"me-bot"},"body":"reply three","url":"https://example.test/reply-3","createdAt":"2026-01-01T06:00:00Z"}]')"
RL_MIGRATION_OUT="$(mk_rl "$RL_MIGRATION" "$RL_REVS3" "$RL_COMS3" | rl)"
t roundlog-migration-authored-row-is-not-duplicated 1 \
  "$(grep -c '^| 3 |' <<<"$RL_MIGRATION_OUT")"
case "$RL_MIGRATION_OUT" in *"| migration ask | migration done "*"round:$RL_O3"*) r1=kept ;; *) r1=LOST ;; esac
t roundlog-migration-preserves-authored-prose kept "$r1"

# Legal GFM permits omitting the row's trailing pipe. Marker insertion must
# still key that row so a retry is empty.
RL_NO_TRAIL="${RL_AUTHORED%|}"
RL_NO_TRAIL_OUT="$(mk_rl "$RL_NO_TRAIL" "$RL_REVS1" "$RL_COMS" | rl)"
case "$RL_NO_TRAIL_OUT" in *"done prose exactly "*"round:$RL_O1"*) r1=marked ;; *) r1=MISSING ;; esac
t roundlog-no-trailing-pipe-row-is-marked marked "$r1"
t roundlog-no-trailing-pipe-row-retry-is-empty "" \
  "$(mk_rl "$RL_NO_TRAIL_OUT" "$RL_REVS1" "$RL_COMS" | rl)"

# The ordinary completed-round ordering ends with the signal. Select the
# preceding whole reply, never pickup/signal/CI administrative comments.
RL_MARKER_COMS="$(printf '[{"author":{"login":"me-bot"},"body":"🔧 addressing round on head %s","url":"https://example.test/addressing","createdAt":"2026-01-01T01:10:00Z"},{"author":{"login":"me-bot"},"body":"Round 1 whole answer at head %s","url":"https://example.test/whole-reply","createdAt":"2026-01-01T02:00:00Z"},{"author":{"login":"me-bot"},"body":"📣 round answered at head %s","url":"https://example.test/signal-only","createdAt":"2026-01-01T02:10:00Z"}]' "$RL_O1" "$RL_O1" "$RL_O1")"
RL_MARKER_OUT="$(mk_rl "Body." "$RL_REVS1" "$RL_MARKER_COMS" | rl)"
case "$RL_MARKER_OUT" in *"[reply](https://example.test/whole-reply)"*) r1=whole ;; *) r1=WRONG ;; esac
t roundlog-selects-whole-reply-before-signal whole "$r1"
case "$RL_MARKER_OUT" in *"signal-only"*|*"addressing"*) r1=WRONG ;; *) r1=clean ;; esac
t roundlog-excludes-administrative-comment-links clean "$r1"

# Inserting a fact table before a following level-two heading leaves a blank
# line so the raw Markdown remains readable as well as valid GFM.
case "$RL_OUT4" in *"round:$RL_O1 --> |"$'\n\n'"## Worklog"*) r1=spaced ;; *) r1=CRAMPED ;; esac
t roundlog-inserted-table-keeps-heading-spacing spaced "$r1"

# The issue's 9 KB adversary: changing only reply bytes cannot change body
# growth. The URL, facts and fixed-shape row are identical in both outputs.
RL_LONG_BODY="$(awk 'BEGIN { for (i=0;i<9216;i++) printf "x" }')"
RL_SHORT_COM="$(jq -nc --arg b short '[{author:{login:"me-bot"},body:$b,url:"https://example.test/reply",createdAt:"2026-01-01T02:00:00Z"}]')"
RL_LONG_COM="$(jq -nc --arg b "$RL_LONG_BODY" '[{author:{login:"me-bot"},body:$b,url:"https://example.test/reply",createdAt:"2026-01-01T02:00:00Z"}]')"
RL_SHORT_OUT="$(mk_rl "Body." "$RL_REVS1" "$RL_SHORT_COM" | rl)"
RL_LONG_OUT="$(mk_rl "Body." "$RL_REVS1" "$RL_LONG_COM" | rl)"
t roundlog-growth-independent-of-9kb-reply "${#RL_SHORT_OUT}" "${#RL_LONG_OUT}"
case "$RL_LONG_OUT" in *"$RL_LONG_BODY"*) r1=COPIED ;; *) r1=linked ;; esac
t roundlog-9kb-reply-is-linked-not-copied linked "$r1"

# MUST FAIL: an existing reply without a permalink. The live query always asks
# for `url`; if that contract regresses, jq must refuse the render rather than
# add a row whose full text the merging human cannot reach.
RL_NOLINK='[{"author":{"login":"me-bot"},"body":"reply","createdAt":"2026-01-01T02:00:00Z"}]'
if mk_rl "Body." "$RL_REVS1" "$RL_NOLINK" | rl >/dev/null 2>&1; then r1=LINKLESS; else r1=refused; fi
t roundlog-refuses-a-reply-with-no-permalink refused "$r1"

# --- Live-round deferral (per-tick, $final=false): the regression codex found
# on the mirror-every-tick change. Because the mirror now runs every tick, a
# round's FIRST verdict would otherwise stamp `<!-- round:<head> -->` with "no
# written reply" while the round is still live — and the already-recorded skip
# then locks the real reply out forever. Per-tick records only SUPERSEDED
# rounds; the live last round is deferred to a later tick or to the handoff.

# Tick 1: the live round has one verdict and no reply yet → deferred → nothing
# written. Crucially, NO `<!-- round:O1 -->` marker to lock the reply out.
RL_LIVE1="$(mk_rl "Body." "$RL_REVS1" '[]' | rl_live)"
t roundlog-live-round-no-premature-marker "" "$RL_LIVE1"

# Same live round, now WITH the whole-round reply, still the last round →
# still deferred per-tick (no next round has closed its window yet).
RL_ONECOM='[{"author":{"login":"me-bot"},"body":"the whole-round reply","url":"https://example.test/whole-reply","createdAt":"2026-01-01T02:00:00Z"}]'
RL_LIVE2="$(mk_rl "Body." "$RL_REVS1" "$RL_ONECOM" | rl_live)"
t roundlog-live-round-with-reply-still-deferred "" "$RL_LIVE2"

# Once a NEWER round supersedes it (a verdict on O2), the closed round O1 is
# recorded per-tick WITH its real reply — not "no written reply" — while the
# new live round O2 stays deferred. Proves the reply is never lost, only timed.
RL_SUP="$(mk_rl "Body." "$RL_REVS" "$RL_COMS" | rl_live)"
case "$RL_SUP" in *"round:$RL_O1"*) r1=yes ;; *) r1=no ;; esac
t roundlog-superseded-round-recorded-per-tick yes "$r1"
case "$RL_SUP" in *"[reply](https://example.test/reply-1)"*) r1=real ;; *) r1=no ;; esac
t roundlog-superseded-round-keeps-real-reply real "$r1"
case "$RL_SUP" in *"round:$RL_O2"*) r1=LEAKED ;; *) r1=deferred ;; esac
t roundlog-live-round-deferred-when-superseded deferred "$r1"
case "$RL_SUP" in *"reply-2"*) r1=PREMATURE ;; *) r1=clean ;; esac
t roundlog-superseded-no-premature-noreply clean "$r1"

# The sequential two-tick regression codex reproduced: after tick 1 defers the
# live round (writing NO marker, above), the round completes and the builder
# replies; the handoff straggler ($final=true) then records the REAL reply —
# not the premature "no written reply" the old code locked in.
RL_HANDOFF="$(mk_rl "Body." "$RL_REVS1" "$RL_ONECOM" | rl)"
case "$RL_HANDOFF" in *"[reply](https://example.test/whole-reply)"*) r1=real ;; *) r1=no ;; esac
t roundlog-handoff-finalizes-real-reply-link real "$r1"
case "$RL_HANDOFF" in *"the whole-round reply"*) r1=COPIED ;; *) r1=clean ;; esac
t roundlog-handoff-not-premature-noreply clean "$r1"

# The terminal no-comment case survives the deferral: a round that genuinely
# passed with no reply is still recorded at handoff ($final=true).
RL_TERM="$(mk_rl "Body." "$RL_REVS1" '[]' | rl)"
case "$RL_TERM" in *"| — | — "*"round:$RL_O1"*) r1=yes ;; *) r1=no ;; esac
t roundlog-terminal-no-comment-at-handoff yes "$r1"

# #249: GitHub can re-point an existing verdict to a base-merge commit made
# after the verdict. Repair only that impossible key to the newest commit that
# existed when the verdict was submitted.
RL_OLD="6bb9f61000000000000000000000000000000000"
RL_HEAD="bfb1f3a4dc313b370981f75e0034d7c0ec720324"
RL_227_COMMITS="$(printf '[{"commit":{"oid":"%s","committedDate":"2026-01-01T13:39:23Z"}},{"commit":{"oid":"%s","committedDate":"2026-01-01T14:56:52Z"}}]' "$RL_OLD" "$RL_HEAD")"
RL_227_REVS="$(printf '[{"state":"APPROVED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T14:46:20Z"},{"state":"APPROVED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T14:48:02Z"},{"state":"CHANGES_REQUESTED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T14:54:22Z"}]' "$RL_HEAD" "$RL_HEAD" "$RL_OLD")"
RL_227_FINAL="$(mk_rl "Body." "$RL_227_REVS" '[]' "$RL_227_COMMITS" "\"$RL_HEAD\"" | rl)"
case "$RL_227_FINAL" in *"round:$RL_OLD"*) r1=old ;; *) r1=WRONG ;; esac
t roundlog-repointed-verdicts-use-original-head old "$r1"
case "$RL_227_FINAL" in *"round:$RL_HEAD"*) r1=LEAKED ;; *) r1=one-round ;; esac
t roundlog-repointed-verdicts-form-one-round one-round "$r1"
RL_227_LIVE="$(mk_rl "Body." "$RL_227_REVS" '[]' "$RL_227_COMMITS" "\"$RL_HEAD\"" | rl_live)"
t roundlog-repointed-live-payload-stays-empty "" "$RL_227_LIVE"

# A possible reported key stays put even when a newer commit exists: this is
# not a blanket timestamp-based forward re-key.
RL_STALE_REVS="$(printf '[{"state":"APPROVED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T16:00:00Z"}]' "$RL_OLD")"
RL_STALE="$(mk_rl "Body." "$RL_STALE_REVS" '[]' "$RL_227_COMMITS" null | rl)"
case "$RL_STALE" in *"round:$RL_OLD"*) r1=kept ;; *) r1=MOVED ;; esac
t roundlog-possible-stale-key-is-preserved kept "$r1"

# If the verdict predates every returned commit, retain and render its reported
# key: truncated or rewritten history is not evidence for a guessed repair.
RL_PRE="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
RL_PRE_REVS="$(printf '[{"state":"APPROVED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T12:00:00Z"}]' "$RL_PRE")"
RL_PRE_OUT="$(mk_rl "Body." "$RL_PRE_REVS" '[]' "$RL_227_COMMITS" null | rl)"
case "$RL_PRE_OUT" in *"round:$RL_PRE"*) r1=rendered ;; *) r1=DROPPED ;; esac
t roundlog-prehistory-verdict-keeps-reported-key rendered "$r1"

# The current-head guard is independent of sort position: defer a current head
# even when a later round exists, but finalize it at handoff.
RL_HEAD_FIRST_REVS="$(printf '[{"state":"APPROVED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T01:00:00Z"},{"state":"APPROVED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T02:00:00Z"}]' "$RL_O1" "$RL_O2")"
RL_HEAD_FIRST_LIVE="$(mk_rl "Body." "$RL_HEAD_FIRST_REVS" '[]' '[]' "\"$RL_O1\"" | rl_live)"
case "$RL_HEAD_FIRST_LIVE" in *"round:$RL_O1"*) r1=LEAKED ;; *) r1=deferred ;; esac
t roundlog-current-head-deferred-out-of-sort-position deferred "$r1"
RL_HEAD_FIRST_FINAL="$(mk_rl "Body." "$RL_HEAD_FIRST_REVS" '[]' '[]' "\"$RL_O1\"" | rl)"
case "$RL_HEAD_FIRST_FINAL" in *"round:$RL_O1"*) r1=finalized ;; *) r1=MISSING ;; esac
t roundlog-current-head-finalized-at-handoff finalized "$r1"

# The live GraphQL query carries the repair inputs and stays at GitHub's
# connection ceiling.
if grep -q 'headRefOid' "$SHARED/lib/duty-builder.sh" \
  && grep -q 'comments(first:.*nodes{author{login} body url createdAt}' "$SHARED/lib/duty-builder.sh" \
  && grep -q 'commits(last:.*OPERATING_LIMIT_GITHUB_CONNECTION_NODES.*){totalCount nodes{commit{oid committedDate}}}' "$SHARED/lib/duty-builder.sh"; then
  r1=present
else
  r1=MISSING
fi
t roundlog-query-carries-head-and-commits present "$r1"

# B1 (#91): mirroring must be wired into the per-tick `my_open` builder sweep,
# not only into `_handoff_finalize` — else the Round log fills only at
# convergence and a never-converging PR never mirrors. The sweep call is
# `_mirror_rounds "$R" "$N"` (the handoff call uses the function's own
# repo/num locals), so its presence pins the timing fix against a regression to
# handoff-only. shellcheck-disable: matching the literal call, not expanding it.
# shellcheck disable=SC2016
if grep -q '_mirror_rounds "\$R" "\$N"' "$SHARED/lib/duty-builder.sh"; then r1=per-tick; else r1=handoff-only; fi
t roundlog-mirrored-in-per-tick-sweep per-tick "$r1"

# --- _handoff_finalize under a gh shim: one comment, one request, one label,
# ZERO sessions/clones (#91). The stateful shim answers the two GraphQL reads
# (round-log payload and handoff-comment payload), records the REST writes, and
# a post-once.sh stub records the comment. run_session / ensure_main_clone are
# overridden to tripwire the log — if the handoff ever spends a session or a
# clone the test goes red. This is the issue's must-fail floor: the session/
# clone controls, and the label-not-gated-on-a-failing-request control below.
# post-once.sh lives at $DUTY_DIR/bin — common.sh derives BIN_DIR from DUTY_DIR
# at source time, so an env BIN_DIR would be clobbered; place the stub where the
# engine will look.
HFSHIM="$TMP/hf-shim"; HFDUTY="$TMP/hf-duty"
mkdir -p "$HFSHIM" "$HFDUTY/bin" "$HFDUTY/lib/jq"
cp "$SHARED/lib/jq/round-log.jq" "$HFDUTY/lib/jq/"
HF_CALLS="$TMP/hf-calls.log"
HFP_RL="$TMP/hf-rl-payload.json"; HFP_HC="$TMP/hf-hc-payload.json"
# Round-log payload: a body with no marker and one answered round → non-empty
# newbody → the body PATCH fires (exercises _mirror_rounds end to end).
printf '{"data":{"repository":{"pullRequest":{"body":"Body.","reviews":{"nodes":[{"author":{"login":"rev-a"},"state":"CHANGES_REQUESTED","commit":{"oid":"%s"},"submittedAt":"2026-01-01T01:00:00Z"}]},"comments":{"nodes":[{"author":{"login":"me-bot"},"url":"https://example.test/reply","createdAt":"2026-01-01T02:00:00Z"}]}}}}}' "$RL_O1" >"$HFP_RL"
# Handoff-comment payload: both panelists approve the current head.
printf '{"data":{"repository":{"pullRequest":{"headRefOid":"%s","latestOpinionatedReviews":{"nodes":[{"author":{"login":"rev-a"},"state":"APPROVED","commit":{"oid":"%s"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"%s"}}]}}}}}' "$RL_O2" "$RL_O2" "$RL_O2" >"$HFP_HC"
cat >"$HFSHIM/gh" <<'HFGH'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = api ] && [ "${2:-}" = graphql ]; then
  case "$*" in
    *latestOpinionatedReviews*) cat "$HF_HCPAYLOAD" ;;
    *) cat "$HF_RLPAYLOAD" ;;
  esac
  exit 0
fi
is_patch=0 is_reqrev=0 is_label=0
for a in "$@"; do
  [ "$a" = PATCH ] && is_patch=1
  [ "$a" = --add-label ] && is_label=1
  case "$a" in */requested_reviewers) is_reqrev=1 ;; esac
done
if [ "$is_patch" = 1 ]; then cat >/dev/null; printf 'PATCH\n' >>"$HF_CALLS"; exit 0; fi
if [ "$is_reqrev" = 1 ]; then printf 'REQUEST\n' >>"$HF_CALLS"; [ "${HF_REQ_FAIL:-0}" = 1 ] && exit 1; exit 0; fi
if [ "$is_label" = 1 ]; then printf 'LABEL\n' >>"$HF_CALLS"; exit 0; fi
exit 0
HFGH
cat >"$HFDUTY/bin/post-once.sh" <<'HFPO'
#!/usr/bin/env bash
printf 'COMMENT\n' >>"$HF_CALLS"
exit 0
HFPO
cat >"$TMP/hf-run.sh" <<'HFRUN'
#!/usr/bin/env bash
set -uo pipefail
# shellcheck disable=SC1091
. "$SHARED_DIR/lib/common.sh"
# shellcheck disable=SC1091
. "$SHARED_DIR/lib/duty-builder.sh"
run_session(){ printf 'SESSION\n' >>"$HF_CALLS"; }
ensure_main_clone(){ printf 'CLONE\n' >>"$HF_CALLS"; }
_handoff_finalize "$1" "$2"
HFRUN
chmod +x "$HFSHIM/gh" "$HFDUTY/bin/post-once.sh"
hf_run() {  # <req-fail 0|1>
  : >"$HF_CALLS"
  SHARED_DIR="$SHARED" HF_CALLS="$HF_CALLS" HF_RLPAYLOAD="$HFP_RL" HF_HCPAYLOAD="$HFP_HC" \
  HF_REQ_FAIL="$1" DUTY_DIR="$HFDUTY" ME=me-bot FLEET_HUMAN=the-human \
  LABEL_NEEDS_HUMAN=state:needs-human \
  MARK_ANSWERED='📣 round answered at head' \
  MARK_ADDRESSING='🔧 addressing round on head' \
  MARK_RESUME='⟲ resuming from' MARK_HANDOFF='🤝 handed off at head' \
  PATH="$HFSHIM:$PATH" bash "$TMP/hf-run.sh" the/repo 7 >/dev/null 2>&1
}
hfc() { grep -c "^$1\$" "$HF_CALLS"; }

hf_run 0
t handoff-posts-one-comment 1 "$(hfc COMMENT)"
t handoff-requests-human-once 1 "$(hfc REQUEST)"
t handoff-sets-label-once 1 "$(hfc LABEL)"
t handoff-writes-body-once 1 "$(hfc PATCH)"
t handoff-spends-no-session 0 "$(hfc SESSION)"
t handoff-spends-no-clone 0 "$(hfc CLONE)"

# The label is notify.sh's poll signal, so it must NOT be gated on a review
# request that can fail — a failed request with the label set still pings the
# human. Must-fail: gate the label on the request and this goes red.
hf_run 1
t handoff-request-attempted-on-fail 1 "$(hfc REQUEST)"
t handoff-label-set-even-if-request-fails 1 "$(hfc LABEL)"


# Build ready lines are committed only when the post-session board proves the
# whole enumerated set was declined. IDs compare as whole keys (#264).
READY3='heavy-duty/crew#2 T2
heavy-duty/crew#25 T25
heavy-duty/crew#30 T30'
t ready-commit-whole-decline "$READY3" \
  "$(_ready_lines_to_commit "$READY3" $'heavy-duty/crew#2\nheavy-duty/crew#25\nheavy-duty/crew#30')"
t ready-commit-one-claimed "" \
  "$(_ready_lines_to_commit "$READY3" $'heavy-duty/crew#2\nheavy-duty/crew#30')"
t ready-commit-none-left "" "$(_ready_lines_to_commit "$READY3" '')"
t ready-commit-empty "" "$(_ready_lines_to_commit '' 'heavy-duty/crew#2')"
t ready-commit-whole-id "" \
  "$(_ready_lines_to_commit 'heavy-duty/crew#2 T2' 'heavy-duty/crew#25')"

# #447's third row drove `_warn_unscoped_authored` with a producer that paused
# mid-registry and asserted no false out-of-scope warning. #728 deleted that
# function — the out-of-scope warning it asserted about no longer exists in any
# state, true or false — so the row went with its subject rather than being
# repointed at a call site whose consumer reads to EOF and cannot exhibit the
# hazard. The spelling class stays guarded by the two rows below, which drive a
# real early-exiting predicate over a fixture larger than PIPE_BUF.

# The orphan scan consumes head listings larger than PIPE_BUF. A merged branch
# and an open branch must never become orphans; only the absent branch is due.
P447_PIPE_BUF="$(getconf PIPE_BUF /)"
P447_MERGED_HEADS="$(awk 'BEGIN {
  print "build/900-merged"
  for (i=1; i<=10000; i++) print "build/filler-" i
}')"
if [ "${#P447_MERGED_HEADS}" -gt "$P447_PIPE_BUF" ]; then r1=large; else r1=TOO-SMALL; fi
t p447-merged-heads-exceeds-pipe-buf large "$r1"
P447_OPEN_HEADS=build/901-open
# shellcheck disable=SC2317  # invoked indirectly by _orphan_claim_nums
gh() {
  case "$*" in
    *build/900-*) printf '%s\n' build/900-merged ;;
    *build/901-*) printf '%s\n' build/901-open ;;
    *build/902-*) printf '%s\n' build/902-orphan ;;
    *) return 1 ;;
  esac
}
ME=andriujoseba p447_orphan_failures=0
for _p447_i in $(seq 1 400); do
  p447_orphans="$(_orphan_claim_nums crew '900 901 902' "$P447_MERGED_HEADS" "$P447_OPEN_HEADS")"
  [ "$p447_orphans" = " 902" ] || p447_orphan_failures=$((p447_orphan_failures+1))
done
t p447-orphan-scan-400-runs 0 "$p447_orphan_failures"
unset -f gh

# Against the pre-conversion spelling, the same large fixture makes the early
# match close the pipe while printf still has output: the predicate answers
# with SIGPIPE instead of the match. Keep the spelling assembled for the guard.
eval 'printf '\''%s\\n'\'' "$P447_MERGED_HEADS" | gr'"ep -qx build/900-merged" >/dev/null 2>&1
p447_old_orphan_rc=$?
case "$p447_old_orphan_rc" in 0) r1=MATCHED ;; *) r1=nonzero ;; esac
t p447-orphan-old-shape-races nonzero "$r1"


# --- `no build duty` names its cause (#345) --------------------------------
# One spelling for three causes cost the operator an hour on 2026-08-03: the
# line was indistinguishable from #264's burial bug and the answer was the
# boring one (the slot was held). These drive the module's own variables in the
# module's own order — enumerate, ledger-filter, gate, name the cause — because
# the gate WIPES ready_items, so a reason read off anything but the pre-gate
# snapshot collapses every scenario below onto `board empty`.
# Two ledgers, chosen per scenario rather than mutated in place: the ONLY
# difference between the slot-held and the seen-ledger cause is whether the
# board survived the filter, so a single ledger would make the scenarios
# order-dependent and the mutation count below would silently drop.
NBD_LG_COLD="$TMP/ledger-nbd-cold"
NBD_LG_HOT="$TMP/ledger-nbd-hot"
NBD_LG="$NBD_LG_COLD"
nbd() {  # nbd READY_LINES CR_LINES MINE_JSON [BOARD_READ]
  local R=heavy-duty/crew
  local ready_items="$1" cr_items="$2" mine_json="$3" board_read="${4:-1}"
  local ready_board ledgered_rounds ready_count cr_count open_pr_count
  local slot_prs="" open_pr_ids=""
  ready_board="$(printf '%s\n' "$ready_items" | awk 'NF{c++} END{print c+0}')"
  ready_count="$(printf '%s\n' "$ready_items" \
    | ledger_filter "$NBD_LG" | awk 'NF{c++} END{print c+0}')"
  ledgered_rounds="$(printf '%s\n' "$cr_items" | awk 'NF{c++} END{print c+0}')"
  cr_count="$(printf '%s\n' "$cr_items" \
    | ledger_filter "$NBD_LG" | awk 'NF{c++} END{print c+0}')"
  # shellcheck disable=SC2034  # read by _gate_ready_for_open_pr through bash's
  # dynamic scoping, exactly as _builder_repo hands them over.
  open_pr_count="$(printf '%s' "$mine_json" | jq 'length')"
  # shellcheck disable=SC2034  # same: the gate reads this, then writes slot_prs.
  open_pr_ids="$(printf '%s' "$mine_json" \
    | jq -r --arg repo "$R" '[.[].number] | sort | map("\($repo)#\(.)") | join(", ")')"
  _gate_ready_for_open_pr >/dev/null || true
  if [ "$ready_count" -gt 0 ] || [ "$cr_count" -gt 0 ]; then
    printf 'BUILD_DUTY'
    return 0
  fi
  _no_build_duty_reason "$ready_board" "$ledgered_rounds" "$slot_prs" "$board_read"
}
NBD_READY="$(printf 'heavy-duty/crew#2 T2\nheavy-duty/crew#25 T25\nheavy-duty/crew#30 T30')"
NBD_CR="$(printf 'heavy-duty/crew#40 T40')"

# (a) BOARD EMPTY — nothing enumerated on either side.
t nbd-board-empty 'board empty' "$(nbd '' '' '[]')"

# (c) SLOT HELD — a non-empty, unledgered board and an open authored PR. The
# board count is the pre-gate one: the gate has emptied ready_items by the time
# the line is written, and 3 is what the operator sees on the queue.
t nbd-slot-held 'slot held by heavy-duty/crew#231; board holds 3 ready' \
  "$(nbd "$NBD_READY" '' '[{"number":231}]')"
# The count is READ, never hardcoded: a different board gives a different N,
# which is the number #264's discriminating read depends on.
t nbd-slot-count-is-live 'slot held by heavy-duty/crew#231; board holds 1 ready' \
  "$(nbd 'heavy-duty/crew#2 T2' '' '[{"number":231}]')"
# Every PR occupying the slot is named, in numeric order, whatever order the
# listing returned — the line has to be stable across ticks.
t nbd-slot-names-all-prs \
  'slot held by heavy-duty/crew#9, heavy-duty/crew#40; board holds 3 ready' \
  "$(nbd "$NBD_READY" '' '[{"number":40},{"number":9}]')"
# (b) SEEN-LEDGER — enumerated, then hidden whole. N is the pre-filter count.
printf '%s\n%s\n' "$NBD_READY" "$NBD_CR" | ledger_commit "$NBD_LG_HOT"
NBD_LG="$NBD_LG_HOT"
t nbd-seen-ledger-ready '3 ready held by seen-ledger' "$(nbd "$NBD_READY" '' '[]')"
# An open PR does NOT claim the tick when the gate never fired: with the board
# ledgered to zero the ledger is what zeroed it, and the slot is not the news.
t nbd-slot-not-claimed-when-gate-idle '3 ready held by seen-ledger' \
  "$(nbd "$NBD_READY" '' '[{"number":231}]')"
# cr_count runs the SAME filter over a different set, so the noun follows the
# count it came from. An empty board with a ledgered round is not `board empty`.
t nbd-seen-ledger-rounds '1 round(s) held by seen-ledger' "$(nbd '' "$NBD_CR" '[{"number":40}]')"
t nbd-seen-ledger-both '3 ready, 1 round(s) held by seen-ledger' \
  "$(nbd "$NBD_READY" "$NBD_CR" '[{"number":40}]')"
# Fresh work on either side is duty, not a cause — the no-duty branch is never
# reached, so no spelling may claim it.
t nbd-fresh-ready-is-duty BUILD_DUTY "$(nbd 'heavy-duty/crew#77 T77' '' '[]')"
t nbd-fresh-round-is-duty BUILD_DUTY "$(nbd '' 'heavy-duty/crew#78 T78' '[{"number":78}]')"

# (d) BOARD UNREAD — the issue listing failed, so neither of the two above may
# be asserted. Narrower than both; it claims only that nobody read the board.
t nbd-board-unread 'board unread' "$(nbd '' '' '[]' 0)"

# MUTATION — the property that makes this issue worth building. Merge any two
# causes back into one spelling and this count drops below 4. Each scenario
# picks its own ledger, because the ledger IS the discriminator between two of
# them.
NBD_LG="$NBD_LG_COLD"; nbd_slot="$(nbd "$NBD_READY" '' '[{"number":231}]')"
NBD_LG="$NBD_LG_HOT"
NBD_ALL="$(printf '%s\n%s\n%s\n%s\n' \
  "$(nbd '' '' '[]')" \
  "$(nbd "$NBD_READY" '' '[]')" \
  "$nbd_slot" \
  "$(nbd '' '' '[]' 0)" | sort -u | awk 'NF{c++} END{print c+0}')"
t nbd-causes-are-distinct 4 "$NBD_ALL"

# CONSUMERS — the prefix is the contract. `crew status` renders the newest duty
# line as its NOTE through `cut -c1-60`, and the floor's RE_BUILD_DUTY matches
# the POSITIVE line only; a parenthetical must reach neither.
NBD_LINE="$(log "heavy-duty/crew: no build duty ($nbd_slot)")"
case "$NBD_LINE" in
  *'heavy-duty/crew: no build duty (slot held by'*) r1=prefixed ;;
  *) r1="$NBD_LINE" ;;
esac
t nbd-grep-prefix-unchanged prefixed "$r1"
case "$(printf '%s' "$NBD_LINE" | cut -c1-60)" in
  *'no build duty'*) r1=survives ;;
  *) r1=TRUNCATED_AWAY ;;
esac
t nbd-note-column-keeps-prefix survives "$r1"
if grep -qE ' (\S+): build duty \(ready unclaimed=([0-9]+), whole rounds owed=([0-9]+)\)' <<<"$NBD_LINE"; then
  r1=MATCHED_POSITIVE
else
  r1=distinct
fi
t nbd-not-mistaken-for-positive-line distinct "$r1"

# WIRING — the fixtures above prove the spellings; these pin them to the module.
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
nbd_board_assign="$(grep -F 'ready_board="$(' "$BUILDER_MOD")"
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
case "$nbd_board_assign" in
  *ledger_filter*)  r1=LEDGERED ;;
  *'"$ready_items"'*) r1=pre-filter ;;
  *)                r1=MISSING ;;
esac
t nbd-board-count-is-pre-ledger pre-filter "$r1"
# ...and taken before the gate empties the set it counts.
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
nbd_board_ln="$(grep -nF 'ready_board="$(' "$BUILDER_MOD" | head -n1 | cut -d: -f1)"
nbd_gate_ln="$(grep -nF '_gate_ready_for_open_pr || true' "$BUILDER_MOD" | head -n1 | cut -d: -f1)"
if [ -n "$nbd_board_ln" ] && [ -n "$nbd_gate_ln" ] && [ "$nbd_board_ln" -lt "$nbd_gate_ln" ]; then
  r1=before
else
  r1=AFTER_GATE
fi
t nbd-board-count-taken-before-gate before "$r1"
# Why that order is load-bearing, stated as behaviour rather than left to the
# line numbers: fed the post-gate set, the same scenario reports an empty board
# it does not have — the stale count #264's read cannot survive.
t nbd-post-gate-count-would-lie 'slot held by heavy-duty/crew#231; board holds 0 ready' \
  "$(_no_build_duty_reason 0 0 'heavy-duty/crew#231' 1)"
# The line names the cause, and names it from the board facts rather than from
# the survivors, every one of which is zero by then.
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
nbd_call="$(sed -n '/log "\$R: no build duty (\$(_no_build_duty_reason/,+1p' "$BUILDER_MOD")"
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
if grep -Fq '"$ready_board" "$ledgered_rounds" "$slot_prs" "$board_read"' <<<"$nbd_call"; then
  r1=named
else
  r1=BARE
fi
t nbd-call-site-passes-board-facts named "$r1"
# The gate is what knows the slot fired; nothing downstream can re-derive it.
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
nbd_gate_body="$(sed -n '/^_gate_ready_for_open_pr() {/,/^}/p' "$BUILDER_MOD")"
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
if grep -Fq 'slot_prs="${open_pr_ids' <<<"$nbd_gate_body"; then r1=recorded; else r1=SILENT; fi
t nbd-gate-records-that-it-fired recorded "$r1"
# And records it UNCONDITIONALLY: the fallback makes the record independent of
# the id render, so an empty open_pr_ids cannot make the line blame the ledger
# for what the slot did. Text here, behaviour in claim.test.sh, which drives the
# production gate with an empty render (gate-record-survives-empty-ids).
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
if grep -Fq 'slot_prs="${open_pr_ids:-' <<<"$nbd_gate_body"; then r1=always; else r1=CONDITIONAL; fi
t nbd-gate-record-is-unconditional always "$r1"
# One listing, several derived facts (the comment at the top of the block). A
# second ready listing would let the board count disagree with the set it
# describes. Two are expected and neither is new: the pre-session enumeration
# and #264's post-session re-query.
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
nbd_ready_listings="$(grep -Fc 'gh issue list -R "$R" --state open --label "$LABEL_READY"' "$BUILDER_MOD")"
t nbd-no-second-ready-listing 2 "$nbd_ready_listings"
# Spec decision 3: a single-cause line stays exactly as it was, and no new log
# lines are added. Only the build kind has three causes to tell apart.
for nbd_kind in resume ci-red handoff rebase; do
  # shellcheck disable=SC2016  # Match literal shell source, not test variables.
  if grep -Fq "log \"\$R: no $nbd_kind duty\"" "$BUILDER_MOD"; then r1=plain; else r1=CHANGED; fi
  t "nbd-other-kind-untouched-$nbd_kind" plain "$r1"
done
# Must-not-change: the positive line and the board-anomaly NOTE.
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
if grep -Fq 'log "$R: build duty (ready unclaimed=$ready_count, whole rounds owed=$cr_count)"' \
     "$BUILDER_MOD"; then r1=intact; else r1=CHANGED; fi
t nbd-positive-line-intact intact "$r1"
# shellcheck disable=SC2016  # Match literal shell source, not test variables.
if grep -Fq 'ready issue(s) WITH an assignee (board anomaly; hygiene'"'"'s to fix)' \
     "$BUILDER_MOD"; then r1=intact; else r1=CHANGED; fi
t nbd-anomaly-note-intact intact "$r1"

# --- the registry bounds EVERY module, attention included (#52, #66) ------
# drill/rehearsal.sh narrows repos.txt to a single sandbox repo and REFUSES to
# tick if it cannot. That is containment only for modules which actually
# consult the file, so it is asserted rather than believed.
#
# The list was review, builder, triage, hygiene. The reviewer was the exception
# until 2026-07-25 (an org-wide requested_reviewers sweep no registry could
# bound) — which is what #52 was filed doubting — and the attention wake was
# the exception until 2026-07-27, when danmt ruled on #66 that the registry
# bounds it too. `examples/repos.txt` asserted the universal for two days longer
# than the engine honoured it, and that header is what an operator reads when
# deciding whether narrowing the file contains a box.
for mod in review builder triage hygiene attention; do
  if grep -q 'REPOS_FILE' "$SHARED/lib/duty-$mod.sh"; then r1=scoped; else r1=UNSCOPED; fi
  t "registry-scoped-$mod" scoped "$r1"
done

# ...and scoped BEHAVIOURALLY, not just by mentioning the file. The partition
# is the ruling, so it is exercised directly: a grep for REPOS_FILE would pass
# against a module that read the registry and then ignored it.
# Definition-only at the top level, so sourcing costs nothing and runs nothing.
# shellcheck disable=SC1091
source "$SHARED/lib/duty-attention.sh"
ATT_MOD="$SHARED/lib/duty-attention.sh"
ATT_REG="$(printf 'heavy-duty/ceremony\nheavy-duty/rig\n')"
ATT_ROWS="$(printf 'heavy-duty/ceremony 12 T1\nouter/thing 7 T2\nheavy-duty/rig 3 T3\n')"
ATT_OUT="$(printf '%s\n' "$ATT_ROWS" | _attention_partition "$ATT_REG")"
t attention-in-registry-acted "IN heavy-duty/ceremony 12 T1
IN heavy-duty/rig 3 T3" "$(printf '%s\n' "$ATT_OUT" | grep '^IN ')"
t attention-outside-registry-not-acted "OUT outer/thing 7 T2" \
  "$(printf '%s\n' "$ATT_OUT" | grep '^OUT ')"
# A prefix must not count as membership: `heavy-duty/rig` in the registry must
# not authorize `heavy-duty/rig-fork`. grep -qxF, never a substring match.
t attention-prefix-is-not-membership "OUT heavy-duty/rig-fork 9 T4" \
  "$(printf 'heavy-duty/rig-fork 9 T4\n' | _attention_partition "$ATT_REG" | grep '^OUT ')"
# An empty registry authorizes nothing — it must not read as "no filter".
t attention-empty-registry-acts-on-nothing "" \
  "$(printf '%s\n' "$ATT_ROWS" | _attention_partition "" | grep '^IN ' || true)"

# --- the attention wake is ledgered too (#59's last site) --------------------
# It looked exempt: the pickup session acks by REMOVING the label, so the
# signal self-clears, and the module documents a deliberate crash-only retry.
# Both true, and neither covers a session that COMPLETES and correctly declines
# to ack — needs a ruling, not this box's to answer, already handled. Nothing
# removes the label and the wake re-fires every tick.
#
# It is the worst place in the engine for that: TIMEOUT_ATTENTION is 1800s,
# duty_attention runs FIRST, and it runs for EVERY role on EVERY box, where
# every other signal site is confined to one role.
ALG="$TMP/attention-ledger"
ATT_IN="$(printf 'o/r#4 T1\no/r#9 T1\n')"
t attention-first-tick-both-fire 2 "$(printf '%s\n' "$ATT_IN" | ledger_filter "$ALG" | n)"
# #4's session completed and acked (the row is gone from the query next tick);
# #9's completed and declined, so only #9's id was committed.
printf 'o/r#9 T1\n' | ledger_commit "$ALG"
t attention-declined-does-not-refire 0 "$(printf 'o/r#9 T1\n' | ledger_filter "$ALG" | n)"
# ...but it is still SAID, once per change to the set.
t attention-declined-is-reported "o/r#9" \
  "$(printf 'o/r#9 T1\n' | ledger_suppressed "$ALG" | cut -d' ' -f1)"
# A comment, an edit or a re-label advances updated_at — look again, which is
# exactly when the box should.
t attention-touched-demand-rewakes 1 "$(printf 'o/r#9 T2\n' | ledger_filter "$ALG" | n)"
# A CRASHED session commits nothing, so the same id is still fresh next tick:
# the module's documented crash-only retry has to survive the ledger.
t attention-crashed-session-retries 1 "$(printf 'o/r#4 T1\n' | ledger_filter "$ALG" | n)"
# The commit is gated on the session's own rc, per demand — a sibling that
# succeeded must not settle one that died.
if grep -q 'RUN_SESSION_RC:-1}" -eq 0' "$SHARED/lib/duty-attention.sh"; then r1=gated; else r1=UNGATED; fi
t attention-ledger-commit-gated gated "$r1"
# ...and the WAKE PATH must be the filtered set, which everything above this
# line fails to prove: the assertions exercise ledger_filter, and the module
# would still mention .seen-attention (in the suppression report) with the
# filter deleted from the wake. Ripping `ledger_filter` out of the assignment
# left all of them green. So the structure is pinned too — the same shape
# duty-review.sh's `review-partitions-before-prompt` pins, and for the same
# reason.
ATT_MOD="$SHARED/lib/duty-attention.sh"
# The SAME hole, one level up, and this one shipped to review: the behavioural
# assertions call _attention_partition directly, so they cannot see a wake path
# that computes the partition and then ignores it. kimi ran exactly that
# mutation against d849f16 —
#
#   inside="$(printf '%s\n' "$rows" | awk '{ print $1 "#" $2, $3 }')"
#
# keeping the registry read and the partition function intact, and the suite
# stayed 185 ok / 0 failed. So the wiring is pinned too: the acted set and the
# reported set must both come from $partitioned, and $outside must be what
# feeds the suppression report the operator alert keys on — through the fleet
# split (#794): $outside is divided into carried and uncarried, and the
# uncarried half is what the outside report and the alert read.
# shellcheck disable=SC2016  # the literals the module contains, not expansions
if grep -q 'inside=.*\$partitioned' "$ATT_MOD" &&
   grep -q 'outside=.*\$partitioned' "$ATT_MOD" &&
   grep -q 'uncarried=.*"\$outside" | _attention_carried .* OUT' "$ATT_MOD" &&
   grep -q 'printf .* "\$uncarried" *\\*$' "$ATT_MOD"; then
  r1=wired
else
  r1=UNWIRED
fi
t attention-acted-set-comes-from-the-partition wired "$r1"

# The two withheld sets are different events and must not read alike in
# duty.log: a ledger suppression is an item a session SAW and declined; an
# out-of-scope demand was never actionable by this box and no session ever saw
# it. The default phrase stays for the three ledger callers.
RSW="$TMP/rsw-state"
report_suppressed_out="$(printf 'x#1 T1\n' | report_suppressed "$RSW" "lbl" 2>&1)"
t report-suppressed-default-phrase reported \
  "$(grep -q 'unactioned since a previous session' <<<"$report_suppressed_out" && echo reported || echo MISSING)"
rm -f "$RSW"
report_suppressed_out="$(printf 'x#1 T1\n' | report_suppressed "$RSW" "lbl" "never actionable here" 2>&1)"
t report-suppressed-custom-phrase reported \
  "$(grep -q 'never actionable here' <<<"$report_suppressed_out" && echo reported || echo MISSING)"
rm -f "$RSW"
if grep -q 'report_suppressed .*suppressed-attention-scope.*\\$' "$ATT_MOD" &&
   grep -q 'this box does not carry' "$ATT_MOD"; then r1=distinct; else r1=BORROWED; fi
t attention-scope-report-has-its-own-phrase distinct "$r1"
# shellcheck disable=SC2016  # the literal the module contains, not an expansion
if grep -q 'fresh=.*ledger_filter.*\.seen-attention' "$ATT_MOD" &&
   grep -q 'rows="\$fresh"' "$ATT_MOD"; then
  r1=filtered
else
  r1=UNFILTERED
fi
t attention-wake-set-is-the-filtered-set filtered "$r1"

# The bound must not be silent, and for THIS module not only in duty.log: an
# attention demand is somebody deliberately handing this box work, so a bound
# that only logged would read to them as the box ignoring them.
if grep -q 'report_suppressed' "$SHARED/lib/duty-attention.sh"; then r1=reported; else r1=SILENT; fi
t attention-out-of-scope-reported reported "$r1"
if grep -q 'alert ' "$SHARED/lib/duty-attention.sh"; then r1=pinged; else r1=LOG-ONLY; fi
t attention-out-of-scope-pings-operator pinged "$r1"

# --- an idle tick is not a silent one (#53) -------------------------------
# The floor's SILENT rule is "no duty.log line for two tick boundaries", which
# is sound only if a tick that finds no work still writes. duty.sh logs
# `duty run start` before any role dispatch and `duty run end` on every exit
# path, and tick.sh covers the rest (skipped, FAILED) — so a duty.log with
# nothing new means no tick RAN, which is a cron problem, never a healthy idle
# box. That is the diagnosis #53 needed, and this keeps it true: an early
# `exit` added between the two lines would turn an idle box into an offline one
# on the console, and a silent box into an ambiguous one.
t duty-start-unconditional 1 "$(grep -c '^log "duty run start"' "$SHARED/bin/duty.sh")"
# Every exit path after the start line must have logged the end line first.
# A linear scan, deliberately: it is an approximation of control flow, but it
# catches the shape that actually regresses — a new early `exit` on a branch
# that forgot the evidence line.
t duty-end-on-every-exit "" "$(awk '
  /^log "duty run start"/ { started = 1; next }
  !started { next }
  /log "duty run end"/    { ended = 1 }
  /^[[:space:]]*exit / && !ended { print "line " NR; exit }
' "$SHARED/bin/duty.sh")"
# `crontab armed` must not be the last word: the crontab holding a line says
# nothing about a cron daemon existing to run it, and that gap is why three
# boxes reported armed and one ticked.
if grep -q 'cron_daemon_running' "$SHARED/install.sh"; then r1=checked; else r1=ASSUMED; fi
t install-verifies-cron-daemon checked "$r1"


# Every agent profile must define bot_cli_present, or its box silently never
# reports vendor credential state at all.
missing=""
for agent in claude codex grok kimi; do
  grep -q 'bot_cli_present()' "$SHARED/conf/agents/$agent.conf" || missing="$missing $agent"
done
t agent-profiles-define-present "" "$missing"

# ...and every profile must launch its CLI NON-INTERACTIVELY. run_session runs
# each CLI with </dev/null, deliberately, so a tool-approval prompt has no
# stdin to read and no human to answer it: the session blocks until the role
# budget kills it and writes rc=124 outcome=TIMEOUT — no verdict, no comment,
# 45 minutes spent. kimi shipped with no flag at all and did exactly that on
# every session, which kept every PR in this repo one panel verdict short
# (#240). Nothing here read BOT_CLI_CMD before, so the only detector was a
# 45-minute silence on one box. The flag's SPELLING is the vendor's; that one
# is present is crew's, and this is where crew says so.
for pair in \
  "claude:--dangerously-skip-permissions" \
  "codex:--dangerously-bypass-approvals-and-sandbox" \
  "grok:--permission-mode bypassPermissions" \
  "kimi:--afk"; do
  agent="${pair%%:*}"; want="${pair#*:}"
  # The array is joined and matched with surrounding spaces so a multi-token
  # flag is pinned whole and a longer flag that merely starts the same cannot
  # pass for it.
  # shellcheck disable=SC1090
  got="$( source "$SHARED/conf/agents/$agent.conf"; printf '%s' "${BOT_CLI_CMD[*]}" )"
  case " $got " in *" $want "*) r1=present ;; *) r1=MISSING ;; esac
  t "agent-conf-$agent-non-interactive" present "$r1"
done

# The boot gate must exercise the same Kimi command shape as a real session.
# `kimi doctor` looked plausible but bypassed both --afk and the resolved
# credential home, so the upgraded Kimi box warned on every tick while real
# review sessions succeeded at the same minutes (#240). This fixture accepts
# only the command/environment pair that makes sessions work on that box.
KIMI_PROBE_HOME="$TMP/kimi-probe-home"
mkdir -p "$KIMI_PROBE_HOME/.kimi/bin" "$KIMI_PROBE_HOME/.kimi/credentials"
printf '%s\n' '{"refresh_token":"fixture"}' \
  >"$KIMI_PROBE_HOME/.kimi/credentials/kimi-code.json"
cat >"$KIMI_PROBE_HOME/.kimi/bin/kimi" <<'EOF'
#!/usr/bin/env bash
[ "${KIMI_CODE_HOME:-}" = "$HOME/.kimi" ] || exit 21
[ "${KIMI_PROBE_AUTH:-accept}" != reject ] || exit 23
[ "${KIMI_PROBE_EXPECT_GUARDS:-0}" != 1 ] || {
  [ -z "${DUTY_LOCKED+x}${NOTIFY_LOCKED+x}${DUTY_SNAPSHOT+x}" ] || exit 24
}
[ "${KIMI_PROBE_READ_STDIN:-0}" != 1 ] || cat >/dev/null
[ "${KIMI_PROBE_HANG:-0}" != 1 ] || while :; do sleep 10; done
case " $* " in
  *" --afk -p "*) exit 0 ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$KIMI_PROBE_HOME/.kimi/bin/kimi"

KIMI_TIMEOUT_BIN="$TMP/kimi-timeout-bin"
KIMI_TIMEOUT_CAPTURE="$TMP/kimi-timeout-args"
mkdir -p "$KIMI_TIMEOUT_BIN"
cat >"$KIMI_TIMEOUT_BIN/timeout" <<'EOF'
#!/usr/bin/env bash
printf '%s %s %s\n' "${1:-}" "${2:-}" "${3:-}" >"$KIMI_TIMEOUT_CAPTURE"
shift 3
exec /usr/bin/timeout -k 1 1 "$@"
EOF
chmod +x "$KIMI_TIMEOUT_BIN/timeout"

kimi_probe_rc() {  # kimi_probe_rc [working|interactive|logged-out|stdin|guards|bound]
  local shape="${1:-working}" auth=accept read_stdin=0 expect_guards=0 hang=0 rc=0
  [ "$shape" != logged-out ] || auth=reject
  [ "$shape" != stdin ] || read_stdin=1
  [ "$shape" != guards ] || expect_guards=1
  [ "$shape" != bound ] || hang=1
  # shellcheck disable=SC2016  # expansion belongs to the fixture shell
  /usr/bin/timeout -k 1 3 \
    env HOME="$KIMI_PROBE_HOME" SHARED="$SHARED" KIMI_PROBE_SHAPE="$shape" \
    KIMI_PROBE_AUTH="$auth" KIMI_PROBE_READ_STDIN="$read_stdin" \
    KIMI_PROBE_EXPECT_GUARDS="$expect_guards" KIMI_PROBE_HANG="$hang" \
    KIMI_TIMEOUT_BIN="$KIMI_TIMEOUT_BIN" \
    KIMI_TIMEOUT_CAPTURE="$KIMI_TIMEOUT_CAPTURE" \
    DUTY_LOCKED=1 NOTIFY_LOCKED=1 DUTY_SNAPSHOT=fixture \
    bash -c '
      unset KIMI_CODE_HOME
      source "$SHARED/conf/agents/kimi.conf"
      export PATH="$BOT_PATH_PREPEND:$KIMI_TIMEOUT_BIN:/usr/bin:/bin"
      [ "$KIMI_PROBE_SHAPE" != interactive ] || \
        BOT_CLI_CMD=(env "KIMI_CODE_HOME=$(_kimi_home)" kimi -p)
      bot_cli_probe
    ' >/dev/null 2>&1 || rc=$?
  printf '%s' "$rc"
}
t kimi-boot-probe-matches-working-session 0 "$(kimi_probe_rc working)"
if [ "$(kimi_probe_rc interactive)" -eq 0 ]; then r1=PASSED; else r1=failed; fi
t kimi-boot-probe-rejects-interactive-session failed "$r1"
if [ "$(kimi_probe_rc logged-out)" -eq 0 ]; then r1=PASSED; else r1=failed; fi
t kimi-boot-probe-rejects-logged-out-session failed "$r1"
KIMI_STDIN_FIFO="$TMP/kimi-probe-stdin"
mkfifo "$KIMI_STDIN_FIFO"
( sleep 5 >"$KIMI_STDIN_FIFO" ) & kimi_stdin_writer=$!
t kimi-boot-probe-closes-inherited-stdin 0 "$(kimi_probe_rc stdin <"$KIMI_STDIN_FIFO")"
kill "$kimi_stdin_writer" 2>/dev/null || true
wait "$kimi_stdin_writer" 2>/dev/null || true
t kimi-boot-probe-clears-lock-environment 0 "$(kimi_probe_rc guards)"
rm -f "$KIMI_TIMEOUT_CAPTURE"
if [ "$(kimi_probe_rc bound)" -eq 0 ]; then r1=PASSED; else r1=failed; fi
t kimi-boot-probe-bounds-hung-cli failed "$r1"
t kimi-boot-probe-timeout-arguments "-k 10 60" \
  "$(cat "$KIMI_TIMEOUT_CAPTURE" 2>/dev/null)"

# --- the two-boundary rule must exist once, not once per reader -----------
# floor.py derives it (2 * TICK_S), cli/crew names it, and probe.sh must not
# hold it at all: the box ships ::tickage and the HOST decides. A third copy
# inside the box, in a second language, meant changing TICK_S would leave the
# floor calling a box SILENT while both credential readers still said flowing
# — and rehearsal-app.sh asserts those two readers agree, so the drill would
# fail for a reason nobody would trace to a constant.
CREW_CLI="$(cd "$(dirname "$SHARED")" && pwd)/cli/crew"
# Every collector source, not just the entry point: #508 split floor.py into
# a package, so a rule pinned by a `sed` over one file would silently stop
# being pinned the moment its owning section moved into a module.
FLOOR_SRV="$(cd "$(dirname "$SHARED")" && pwd)/fleet-floor/server"
FLOOR_PY=("$FLOOR_SRV/floor.py" "$FLOOR_SRV"/floor/*.py)
# ...and CODE, not the prose describing it. Every floor pin below is a literal
# match, and a literal match against a whole source file is satisfied by a
# sentence quoting the rule just as happily as by the rule. #610 is how that
# was found: it replaced the collector's `held > STUCK_AFTER_S` with a
# two-clause verdict and — correctly — explained the old expression in a
# comment and a docstring, at which point `stuck-rule-floor-boundary` was
# green on two sentences and could never red again. A pin whose subject has
# been deleted must fail, and it can only do that if it reads what runs.
#
# Comments and bare string statements (docstrings) go; string literals inside
# expressions STAY, because `lock["bound"]` and `u[svc] = "waiting"` are code
# and these pins name them.
FLOOR_CODE="$(python3 - "${FLOOR_PY[@]}" <<'PY'
import ast, io, sys, tokenize

for path in sys.argv[1:]:
    src = open(path, encoding="utf-8").read()
    drop = set()
    for node in ast.walk(ast.parse(src)):
        # A string that is a whole statement: module, class and function
        # docstrings, and the block-comment-in-quotes idiom.
        if (isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant)
                and isinstance(node.value.value, str)):
            drop.update(range(node.lineno, node.end_lineno + 1))
    cut = {}
    for tok in tokenize.generate_tokens(io.StringIO(src).readline):
        if tok.type == tokenize.COMMENT:
            row, col = tok.start
            cut[row] = min(cut.get(row, col), col)
    for n, line in enumerate(src.splitlines(), 1):
        if n in drop:
            continue
        print(line[:cut[n]] if n in cut else line)
PY
)"

FL_TICK="$(sed -n 's/^TICK_S = \([0-9]*\).*/\1/p' <<<"$FLOOR_CODE" | head -1)"
FL_SILENT=$(( ${FL_TICK:-0} * 2 ))
# shellcheck disable=SC2016  # matching crew's literal ${CREW_SILENT_AFTER:-600}
CL_SILENT="$(sed -n 's/^SILENT_AFTER_S="${CREW_SILENT_AFTER:-\([0-9]*\)}".*/\1/p' "$CREW_CLI" | head -1)"
t silent-rule-floor-derived 600 "$FL_SILENT"
t silent-rule-cli-matches-floor "$FL_SILENT" "$CL_SILENT"

# STUCK is another shared verdict, and since #624 it is shared WHOLE again.
# The block spent one release stating only a part of the rule, because #610
# landed the two-clause verdict on the floor alone and `crew status` still
# fired at a fleet-wide constant; that gap was deliberately left unpinned so a
# guard would not defend the drift it exists to detect. Both readers now carry
# both clauses, so all of it is pinned:
#
#   · the override — same environment variable, same default, both readers;
#   · the strictness — stuck at one second PAST the bound, never AT it, and
#     both sides now compare against a BOUND rather than against a constant;
#   · the bound WHERE NOTHING DECLARES A CEILING — `STUCK_AFTER_S` in both,
#     which is the no-session clause and every pre-#538 `SESSION START`;
#   · the bound WHERE ONE IS DECLARED — that ceiling plus the kill grace, and
#     the grace is the same 60 in both (`kill-grace-cli-matches-floor` below);
#   · the CANONICALISATION — the record carries digits and each reader turns
#     them into a base-10 number itself, `10#` in one and `int()` in the
#     other, so a leading zero on the wire grades the same on both sides
#     rather than aborting one of them (`stuck-ceiling-*-canonical` below).
#
# What these greps cannot see is whether the two then GRADE a box alike, which
# is a question about behaviour and is answered where behaviour runs: the
# collector's quartet in fleet-floor/test/floor/units.sh and the CLI's, box for
# box and string for string, in fleet-floor/test/cli.sh.
# shellcheck disable=SC2016  # matching crew's literal parameter expansion
if grep -q '^STUCK_AFTER_S="${CREW_FLOOR_STUCK_AFTER:-$SILENT_AFTER_S}"' "$CREW_CLI"; then
  r1=shared
else
  r1=DRIFTED
fi
t stuck-rule-cli-uses-floor-override shared "$r1"
if grep -q 'STUCK_AFTER_S = int(os.environ.get("CREW_FLOOR_STUCK_AFTER", str(SILENT_AFTER_S)))' <<<"$FLOOR_CODE"; then
  r1=shared
else
  r1=DRIFTED
fi
t stuck-rule-floor-uses-shared-override shared "$r1"
# Both halves of one strictness claim, and both now read a BOUND. The CLI's
# `-gt` is the stuck side; the collector's `held <= bound` is the NOT-stuck
# return, the same boundary stated from the other side. `lock_age -gt
# STUCK_AFTER_S` is what stood here until #624 and is exactly what must never
# come back: it is a constant, so it cannot express the clause the floor has
# had since #610 and the two consoles disagreed about a live box.
# shellcheck disable=SC2016  # matching crew's literal comparison
if grep -q '\[ "$lock_age" -gt "$lock_bound" \]' "$CREW_CLI"; then r1=strict; else r1=DRIFTED; fi
t stuck-rule-cli-boundary strict "$r1"
if grep -q 'if held <= lock\["bound"\]:' <<<"$FLOOR_CODE"; then r1=strict; else r1=DRIFTED; fi
t stuck-rule-floor-boundary strict "$r1"
# ...and the bound is `STUCK_AFTER_S` in the clause neither reader can get a
# ceiling for: no session in flight, or one whose `SESSION START` declared
# none. Delete this fallback on either side and that reader stops grading
# un-upgraded boxes the way the other still does — a drift no end-to-end
# fixture on either side would name, because every fixture it moves is one
# nobody writes for an engine two releases old.
if grep -q 'lock\["bound"\] = STUCK_AFTER_S' <<<"$FLOOR_CODE"; then r1=shared; else r1=DRIFTED; fi
t stuck-rule-floor-fallback-bound shared "$r1"
# shellcheck disable=SC2016  # matching crew's literal fallback assignment
if grep -q '^    lock_bound="\$STUCK_AFTER_S"$' "$CREW_CLI"; then r1=shared; else r1=DRIFTED; fi
t stuck-rule-cli-fallback-bound shared "$r1"
# The other clause, and the number that makes it: a declared ceiling plus the
# engine's kill grace. Spelled in both readers because they are Python and
# shell and share no file either can source — `operating-limits.sh`'s own
# header says nothing sources it directly — so the established mechanism is
# the cross-reader pin, exactly as `session-active-cli-matches-floor` holds
# the six-hour bound. EXTRACTED rather than grepped for, so moving the number
# in one reader fails HERE rather than silently (#624 D4).
FL_KILL_GRACE="$(sed -n 's/^SESSION_KILL_GRACE_S = \([0-9]*\).*/\1/p' <<<"$FLOOR_CODE" | head -1)"
CL_KILL_GRACE="$(sed -n 's/^SESSION_KILL_GRACE_S=\([0-9]*\).*/\1/p' "$CREW_CLI" | head -1)"
t kill-grace-floor-boundary 60 "$FL_KILL_GRACE"
t kill-grace-cli-matches-floor "$FL_KILL_GRACE" "$CL_KILL_GRACE"
# ...and it must be the number each reader actually ADDS, not one parked in a
# constant beside a hard-coded 60. Both sites are pinned because a stale
# constant is precisely what an extraction pin cannot see.
if grep -q 'lock\["bound"\] = ceiling + SESSION_KILL_GRACE_S' <<<"$FLOOR_CODE"; then
  r1=consumed
else
  r1=DRIFTED
fi
t kill-grace-floor-consumed consumed "$r1"
# shellcheck disable=SC2016  # matching crew's literal arithmetic expansion
if grep -q 'lock_bound=\$(( lock_ceiling + SESSION_KILL_GRACE_S ))' "$CREW_CLI"; then
  r1=consumed
else
  r1=DRIFTED
fi
t kill-grace-cli-consumed consumed "$r1"
# ...and the ceiling it is added to comes off the WIRE (#624 D1). This one has
# to be pinned at the source rather than left to a fixture, and the reason is
# worth stating because it is counter-intuitive: NO end-to-end case can catch a
# host-side conf read. `crew status` already has `$ROLES_DIR` open, every lane
# fixture in this tree declares the very number that lane's conf gives it —
# `TIMEOUT_BUILD=3600` and `timeout=3600s` are the same 3600 on purpose, so the
# fixture looks like a real box — and a CLI reading the table instead of the
# record therefore agrees with every one of them. It would ship green and drift
# on the first role edit, which is exactly what D1 refuses and what #610's own
# test plan carries as a must-fail. So: the clause assigns from the field
# auth_from_flow carried out, and the whole region names no conf at all.
#
# The subject is the WHOLE of `cmd_status` with its comments stripped, not the
# clause alone, and driving the mutation is what proved it has to be. A conf
# read placed INSIDE the clause reds a clause-scoped grep — but the likelier
# patch is the well-meaning one that fills the gap a line ABOVE it, leaving the
# clause verbatim and assigning `session_ceiling` itself from the host's table,
# and that shipped GREEN against the clause-scoped grep. The stripped view is
# for the two prose mentions of `conf/roles` in this function, which are
# comments about the box loading its OWN conf inside the exec `cmd_status`
# already makes — a different thing from the host reading its copy, and the
# distinction this pin exists to keep.
cli_status_code="$(sed -n '/^cmd_status()/,/^}$/p' "$CREW_CLI" | grep -v '^[[:space:]]*#')"
stuck_clause="$(sed -n '/^    lock_ceiling=-1$/,/^    fi$/p' "$CREW_CLI")"
# shellcheck disable=SC2016  # matching crew's literal assignment
if grep -q 'lock_ceiling=\$(( 10#\$session_ceiling ))' <<<"$stuck_clause" \
   && ! grep -qE 'ROLES_DIR|conf/roles' <<<"$stuck_clause" \
   && ! grep -qE 'ROLES_DIR|conf/roles' <<<"$cli_status_code"; then
  r1=wire
else
  r1=DRIFTED
fi
t stuck-ceiling-cli-off-the-wire wire "$r1"
# ...and the same claim from the side no pattern list can be out-spelled on:
# the ceiling is not RE-DERIVED anywhere in this function. `session_ceiling`
# reaches `cmd_status` through the `read` and is assigned exactly once after
# it — the `:--1` default that makes an un-upgraded box's row bit-identical to
# today's. Any second assignment is a host-side source of truth whatever file
# it came out of, including ones spelled without `ROLES_DIR` at all.
#
# OCCURRENCES, not lines, and the distinction is not academic here: `grep -c`
# counts matching LINES, and the very assignment this counts shares its line
# with another — `session_kind="${session_kind:--}"; session_ceiling=…`. So a
# second assignment appended to an existing line would have walked straight
# past a line count, in a file that demonstrably writes that shape (round 1,
# claude-bot).
t stuck-ceiling-cli-not-rederived 1 \
  "$(grep -o 'session_ceiling=' <<<"$cli_status_code" | wc -l | tr -d ' ')"
# ...and the digits it carries become a NUMBER in the reader, not in the log.
# Both readers canonicalise to base 10 at the point they grade — `10#` here,
# `int()` there — and neither rewrites the box's record, which is D1 again:
# `timeout=0900s` is what a role conf saying `TIMEOUT_BUILD=0900` puts on the
# wire, nothing between the two canonicalises, and GNU `timeout 0900` runs it.
# Python reads those digits as 900. Bash reads a leading zero as OCTAL, so
# without `10#` the CLI's `$(( ))` takes an invalid octal literal and dies —
# fatally, under this file's own `set -euo pipefail`, out of the middle of the
# roster loop. Pinned in the source as well as in the behaviour cases because
# it is one token, and a token is what gets tidied away.
# shellcheck disable=SC2016  # matching crew's literal arithmetic expansion
if grep -q 'lock_ceiling=\$(( 10#\$session_ceiling ))' "$CREW_CLI"; then
  r1=base10
else
  r1=DRIFTED
fi
t stuck-ceiling-cli-canonical base10 "$r1"
if grep -q '"timeout": int(m.group(' <<<"$FLOOR_CODE"; then r1=base10; else r1=DRIFTED; fi
t stuck-ceiling-floor-canonical base10 "$r1"
# ...and the canonicalisation must survive a record BASH CANNOT HOLD, which is
# the one place the two readers are not symmetrical and therefore the one that
# needs pinning rather than mirroring. Python's int is unbounded; bash's is a
# fixed-width signed 64, and BOTH of bash's ways of touching a wider value are
# wrong — `test` exits 2 with `integer expression expected` on the operator's
# stderr, and `$(( ))` wraps silently. The wire can carry it: a role conf is
# operator-editable, nothing between it and `timeout=${tmo}s` range-checks, and
# GNU `timeout 999999999999999999999999 true` exits 0. With a `test` in front
# of the arithmetic the clause was SKIPPED on such a box and a 700s lock read
# STUCK against STUCK_AFTER_S while the floor read it healthy — #624's own
# defect inside #624's own fix (round 2, codex-bot).
#
# So: the clause validates with a REGEX, which has no width, and puts
# `session_ceiling` through no `test` at all. The negative half is the pin that
# matters — `[ "$session_ceiling" -gt 0 ]` is the exact expression that stood
# here, it looks harmless, and it is the one thing that must never come back.
# shellcheck disable=SC2016  # matching crew's literal regex and comparisons
if grep -q '=~ \^0\*(\[1-9\]\[0-9\]\*)\$' <<<"$stuck_clause" \
   && ! grep -qE '\$session_ceiling"? +-(gt|ge|lt|le|eq|ne)' <<<"$stuck_clause"; then
  r1=unbounded
else
  r1=DRIFTED
fi
t stuck-ceiling-cli-range-safe unbounded "$r1"
# ...and past the width it can hold, the CLI SATURATES rather than computing.
# Wrapping would fabricate a ceiling that is nobody's record — the second
# source of truth D1 refuses, arrived at by arithmetic instead of by a conf
# read. Saturating grades identically to the floor's unbounded `int()` for
# every lock age that can exist, because 10^18 seconds is 31.7 billion years.
# The gate is taken on the capture's LENGTH against the CONSTANT'S OWN length,
# so a raised constant cannot leave a stale `18` behind it.
# shellcheck disable=SC2016  # matching crew's literal length comparison
if grep -q '\[ "${#BASH_REMATCH\[1\]}" -gt "${#SESSION_CEILING_MAX_S}" \]' <<<"$stuck_clause" \
   && grep -q 'lock_ceiling=\$SESSION_CEILING_MAX_S' <<<"$stuck_clause"; then
  r1=saturated
else
  r1=DRIFTED
fi
t stuck-ceiling-cli-saturates saturated "$r1"
# ...and the saturation must not itself be the thing that wraps. COMPUTED, not
# grepped: the bound the clause reaches for a saturated ceiling is that
# constant plus the kill grace, and if a later edit raises the constant past
# what bash can add 60 to, this reds here rather than in a fixture nobody
# writes at 10^19.
CL_CEILING_MAX="$(sed -n 's/^SESSION_CEILING_MAX_S=\([0-9]*\).*/\1/p' "$CREW_CLI" | head -1)"
if [ -n "$CL_CEILING_MAX" ] \
   && [ "$(( CL_CEILING_MAX + CL_KILL_GRACE ))" -gt "$CL_CEILING_MAX" ]; then
  r1=positive
else
  r1=WRAPPED
fi
t stuck-ceiling-cli-bound-in-range positive "$r1"
# D1's other half, and it is invisible to every fixture here for the same
# reason: the stub answers a second round trip as readily as the first. The
# datum comes out of the tail auth_from_flow already takes, so its body stays
# the ONE `bxn` its own comment claims — no `box exec` was added beside it, and
# none inside it.
cli_flow_source="$(sed -n '/^auth_from_flow()/,/^}/p' "$CREW_CLI")"
t stuck-ceiling-cli-one-exec 1 \
  "$(grep -cE '^ *(bxn|box exec) ' <<<"$cli_flow_source")"

# Session activity is derived from the same bounded evidence and crash rule.
# The floor receives probe.sh's 600-line tail; auth_from_flow must not scan a
# different history or keep an orphan alive past the floor's six-hour bound.
FL_SESSION_ACTIVE="$(sed -n 's/^_SESSION_ACTIVE_AFTER_S = \([0-9]*\).*/\1/p' <<<"$FLOOR_CODE" | head -1)"
# shellcheck disable=SC2016  # matching crew's literal session-age expression
CL_SESSION_ACTIVE="$(sed -n 's/^ *\*) \[ \$(( \$(date -u +%s) - session_epoch )) -lt \([0-9]*\) \] .*/\1/p' "$CREW_CLI" | head -1)"
t session-active-floor-boundary 21600 "$FL_SESSION_ACTIVE"
t session-active-cli-matches-floor "$FL_SESSION_ACTIVE" "$CL_SESSION_ACTIVE"
PROBE_SH="$(cd "$(dirname "$SHARED")" && pwd)/fleet-floor/server/probe.sh"
# shellcheck disable=SC2016  # matching crew's literal log-tail command
CL_LOG_LINES="$(sed -n 's/^ *log_tail="$(tail -n \([0-9]*\) .*/\1/p' "$CREW_CLI" | head -1)"
FL_LOG_LINES="$(sed -n 's/^tail -n \([0-9]*\) .*/\1/p' "$PROBE_SH" | head -1)"
t session-window-floor-lines 600 "$FL_LOG_LINES"
t session-window-cli-matches-floor "$FL_LOG_LINES" "$CL_LOG_LINES"
auth_source="$(sed -n '/^auth_from_flow()/,/^}/p' "$CREW_CLI")"
if grep -q '/ SESSION END / { if (depth > 0) depth--' <<<"$auth_source" \
   && grep -q '/ SESSION START / { depth++; started\[depth\]=' <<<"$auth_source"; then
  r1=stack
else
  r1=DRIFTED
fi
t session-pairing-cli-uses-stack stack "$r1"

# The never-ticked boundary is the same kind of shared rule and pinned the same
# way (#265). SILENT_AFTER_S was never the only number the two readers had to
# agree on — it was only the only one that EXISTED. `waiting` adds a second
# boundary, and a verdict living in one reader alone is precisely the
# disagreement auth_from_flow was written to remove: `crew status` would say a
# fresh hire is waiting while the floor called it stale, in front of the same
# operator, about the same box. Extracted rather than grepped for, so that
# moving the boundary in one reader fails HERE rather than silently.
# shellcheck disable=SC2016  # a literal fragment of cli/crew, not to expand
CL_NEVER="$(sed -n 's/^.*\[ "$tickage" -lt \(-*[0-9][0-9]*\) \].*/\1/p' "$CREW_CLI" | head -1)"
FL_NEVER="$(sed -n 's/^ *never_ticked = tick_age < \(-*[0-9][0-9]*\).*/\1/p' <<<"$FLOOR_CODE" | head -1)"
t nevertick-rule-floor-boundary 0 "$FL_NEVER"
t nevertick-rule-cli-matches-floor "$FL_NEVER" "$CL_NEVER"
# ...and it must be a verdict BOTH readers can actually produce. The boundary
# matching proves they agree on WHEN; these prove they agree on what to CALL it,
# which is the half a numeric compare cannot see: two readers could share the
# boundary exactly and still print different words at it.
# shellcheck disable=SC2016  # a literal fragment of cli/crew, not to expand
if grep -q 'printf -v "$_v" waiting' "$CREW_CLI"; then r1=emitted; else r1=MISSING; fi
t nevertick-cli-emits-waiting emitted "$r1"
if grep -q 'u\[svc\] = "waiting"' <<<"$FLOOR_CODE"; then r1=emitted; else r1=MISSING; fi
t nevertick-floor-emits-waiting emitted "$r1"

# ...and the box must hold no threshold of its own. Comments and the log-tail
# line count are stripped before looking, so only real code counts.
PROBE_SH="$(cd "$(dirname "$SHARED")" && pwd)/fleet-floor/server/probe.sh"
probe_code="$(sed -e 's/#.*//' -e '/tail -n/d' "$PROBE_SH")"
if grep -qE '\b(600|SILENT_AFTER)\b' <<<"$probe_code"; then
  r1=BAKED
else
  r1=clean
fi
t probe-holds-no-threshold clean "$r1"
# The datum it ships instead:
if grep -q 'emit tickage' "$PROBE_SH"; then r1=emitted; else r1=MISSING; fi
t probe-emits-tickage emitted "$r1"
# --- #452: the HUMAN is round_owed's second clause ---------------------------
# Until it existed, a maintainer's CHANGES_REQUESTED reached no wake in this
# engine at all: the panel clause above requires the change-requester to be in
# $panel and the maintainer is off-panel by construction, ci-red wants a failing
# check, rebase wants CONFLICTING, and every resume path wants the latest signal
# NOT to name the current head — which, after a completed handoff, it does.
HC_HUMAN_ROUND='[
  {"state":"APPROVED","author":{"login":"p1"},"commit":{"oid":"abc1234"}},
  {"state":"CHANGES_REQUESTED","author":{"login":"'$CJ_HUMAN'"},"commit":{"oid":"abc1234"}}
]'
HC_HUMAN_STALE='[
  {"state":"APPROVED","author":{"login":"p1"},"commit":{"oid":"abc1234"}},
  {"state":"CHANGES_REQUESTED","author":{"login":"'$CJ_HUMAN'"},"commit":{"oid":"oldhead"}}
]'
# The headline: the panel approves this head, the human blocks it, and the human
# is not on the request list — the ball is the builder's.
t head-round-human-block-owed owed \
  "$(hc '["p1"]' "$(mk_prc "$CHK_OK" "$HC_HUMAN_ROUND")" | cut -f5)"
# ...and the SPEND. The handoff re-requests the human, and the clause goes false
# — the exact mirror of the panel clause's outstanding-request guard. Without it
# the wake would be permanent and the builder would be re-dispatched every tick
# for a round it has already answered.
t head-round-human-block-requested-is-spent - \
  "$(hc '["p1"]' "$(mk_prc "$CHK_OK" "$HC_HUMAN_ROUND" '[{"login":"'"$CJ_HUMAN"'"}]')" | cut -f5)"
# Head-scoped like every verdict in this file: a block on a tree the builder has
# already moved past is not a wake.
t head-round-human-block-superseded - \
  "$(hc '["p1"]' "$(mk_prc "$CHK_OK" "$HC_HUMAN_STALE")" | cut -f5)"
# MUST-FAIL, D3: $human ALONE, never "not in $panel". An implementation keying on
# panel membership passes every other case in this block and wakes the builder
# for every advisory or triage verdict on the board.
HC_ADVISORY='[
  {"state":"APPROVED","author":{"login":"p1"},"commit":{"oid":"abc1234"}},
  {"state":"CHANGES_REQUESTED","author":{"login":"dan-claude-bot"},"commit":{"oid":"abc1234"}}
]'
t head-round-advisory-block-not-owed - \
  "$(hc '["p1"]' "$(mk_prc "$CHK_OK" "$HC_ADVISORY")" | cut -f5)"
# An empty $human matches nobody — what the two callers that read only the check
# column pass, beside the empty $panel that neuters the other clause.
t head-round-empty-human-arg-not-owed - \
  "$(hc '["p1"]' "$(mk_prc "$CHK_OK" "$HC_HUMAN_ROUND")" '' | cut -f5)"
# The two clauses are independent: an outstanding PANEL request does not hold
# back a human round, and vice versa. p2 still owes a first verdict, yet the
# human's block at the head is the builder's to answer.
t head-round-human-block-with-panel-request-owed owed \
  "$(hc '["p1","p2"]' "$(mk_prc "$CHK_OK" "$HC_HUMAN_ROUND" '[{"login":"p2"}]')" | cut -f5)"

# ceremony#207: two current-head blockers and one approval, with the whole
# requested panel returned, produces one owed row (and therefore one wake).
CEREMONY_207='[
  {"state":"CHANGES_REQUESTED","author":{"login":"p1"},"commit":{"oid":"abc1234"}},
  {"state":"CHANGES_REQUESTED","author":{"login":"p2"},"commit":{"oid":"abc1234"}},
  {"state":"APPROVED","author":{"login":"p3"},"commit":{"oid":"abc1234"}}
]'
t head-round-ceremony-207-one-wake 1 \
  "$(hc '["p1","p2","p3"]' "$(mk_prc "$CHK_OK" "$CEREMONY_207")" \
    | awk -F'\t' '$5 == "owed" {n++} END {print n+0}')"
# The row's existing number+updatedAt identity remains ledger-compatible: once
# a completed session acknowledges this exact round, the next tick is quiet.
ACK_ROUND="$TMP/head-round-ack"
ACK_ITEM="$(hc '["p1"]' "$(mk_prc "$CHK_OK" "$CR_REQ")" \
  | awk -F'\t' '$5 == "owed" {print $1, $2}')"
printf '%s\n' "$ACK_ITEM" | ledger_commit "$ACK_ROUND"
t head-round-already-acknowledged 0 \
  "$(printf '%s\n' "$ACK_ITEM" | ledger_filter "$ACK_ROUND" | n)"

# The three round-close siblings agree on the same closed, non-approved round.
# addressing=true, round_owed=owed, converged=false.
CROSS_PR="$(jq -cn --argjson reviews "$CEREMONY_207" '{
  data:{repository:{pullRequest:{
    headRefOid:"abc1234",mergeable:"MERGEABLE",
    labels:{nodes:[]},reviewRequests:{nodes:[]},
    latestOpinionatedReviews:{nodes:$reviews}
  }}}
}')"
t round-siblings-addressing true \
  "$(printf '%s' "$CROSS_PR" | jq -r --argjson panel '["p1","p2","p3"]' --argjson roster '["p1","p2","p3"]' \
    --arg addressing state:addressing -f "$SHARED/lib/jq/addressing.jq")"
t round-siblings-round-owed owed \
  "$(hc '["p1","p2","p3"]' "$(mk_prc "$CHK_OK" "$CEREMONY_207")" | cut -f5)"
t round-siblings-converged false \
  "$(printf '%s' "$CROSS_PR" | cj '' '["p1","p2","p3"]')"

# #286: the same agreement extended to the REQUEST side, on the #281 snapshot as
# it reads once the signal is spent — every verdict in, no request outstanding,
# and the only signal older than the blocking verdicts it supposedly answered.
# The bug was never that one of these predicates was wrong. round_owed and
# addressing.jq were both right and both held false by the engine's own request,
# so the ball landed nowhere: request-panel.jq has to agree with its siblings on
# the same payload or the round has no owner at all. Asserting the four together
# is what makes "the ball provably lands somewhere" a test rather than a claim.
PR281_PANEL='["p1","p2","p3"]'
PR281_REVIEWS='[
  {"state":"CHANGES_REQUESTED","author":{"login":"p1"},"commit":{"oid":"abc1234"},"submittedAt":"2026-08-02T10:32:33Z"},
  {"state":"CHANGES_REQUESTED","author":{"login":"p2"},"commit":{"oid":"abc1234"},"submittedAt":"2026-08-02T10:35:14Z"},
  {"state":"APPROVED","author":{"login":"p3"},"commit":{"oid":"abc1234"},"submittedAt":"2026-08-02T10:29:40Z"}]'
# The signal that opened round 1 at 10:08:12Z — older than every verdict above,
# and the only one #281 ever carried.
PR281_SIG="$(sig abc1234 2026-08-02T10:08:12Z)"
PR281_GQL="$(jq -cn --argjson reviews "$PR281_REVIEWS" '{
  data:{repository:{pullRequest:{
    headRefOid:"abc1234",mergeable:"MERGEABLE",
    labels:{nodes:[]},reviewRequests:{nodes:[]},
    latestOpinionatedReviews:{nodes:$reviews}
  }}}
}')"
t round-siblings-281-requests-none "" \
  "$(mk_rp abc1234 '[]' "$PR281_REVIEWS" '[]' | rp "$PR281_SIG" "$PR281_PANEL")"
t round-siblings-281-round-owed owed \
  "$(hc "$PR281_PANEL" "$(mk_prc "$CHK_OK" "$PR281_REVIEWS")" | cut -f5)"
t round-siblings-281-addressing true \
  "$(printf '%s' "$PR281_GQL" | jq -r --argjson panel "$PR281_PANEL" --argjson roster "$PR281_PANEL" \
    --arg addressing state:addressing -f "$SHARED/lib/jq/addressing.jq")"
t round-siblings-281-converged false \
  "$(printf '%s' "$PR281_GQL" | cj "$PR281_SIG" "$PR281_PANEL")"
# The live-round half of the same agreement, and the reason state:bots-reviewing
# is true only while a request awaits a verdict: with p2 still requested, the
# round is the panel's — addressing.jq holds off, and request-panel.jq's
# coherence gate holds p1 rather than opening a second round at one head.
PR281_MID="$(printf '%s' "$PR281_GQL" \
  | jq -c '.data.repository.pullRequest.reviewRequests.nodes
             = [{requestedReviewer:{login:"p2"}}]')"
t round-siblings-281-mid-round-addressing false \
  "$(printf '%s' "$PR281_MID" | jq -r --argjson panel "$PR281_PANEL" --argjson roster "$PR281_PANEL" \
    --arg addressing state:addressing -f "$SHARED/lib/jq/addressing.jq")"
t round-siblings-281-mid-round-requests-none "" \
  "$(mk_rp abc1234 '["p2"]' "$PR281_REVIEWS" '[]' \
    | rp "$(sig abc1234 2026-08-02T11:12:27Z)" "$PR281_PANEL")"

# --- the ceremony#163 regression case (#17's last acceptance criterion) ------
# The incident this issue was filed from, modelled end to end: a PR with
# current-head approvals from the full panel, mergeable, no changes requested,
# no conflict, no outstanding review request — and `release-exercise /
# fixture-chain` failed during job SETUP on an HTTP 429 fetching
# actions/checkout, so none of the PR's code ever ran. Every wake condition the
# builder had looked past it, and the PR sat.
C163_REVIEWS='[
  {"state":"APPROVED","author":{"login":"p1"},"commit":{"oid":"deadbee"}},
  {"state":"APPROVED","author":{"login":"p2"},"commit":{"oid":"deadbee"}}
]'
C163="$(jq -cn --argjson lr "$C163_REVIEWS" --argjson c "$CHK_BAD" \
  '[{number:163, isDraft:false, updatedAt:"T9", headRefOid:"deadbee",
     statusCheckRollup:$c, latestOpinionatedReviews:$lr, reviewRequests:[]}]')"
C163_ROW="$(hc '["p1","p2"]' "$C163")"
# It owes no round — which is precisely why nothing woke for it before.
t c163-no-round-owed - "$(cut -f5 <<<"$C163_ROW")"
# It is red, so it wakes now.
t c163-head-is-red red "$(cut -f4 <<<"$C163_ROW")"
t c163-wakes-the-author "o/r#163@deadbee" \
  "$(awk -F'\t' "$AWK_RED" <<<"$C163_ROW" | cut -f1)"
t c163-names-the-failing-job "release-exercise / fixture-chain (FAILURE)" \
  "$(cut -f6 <<<"$C163_ROW")"
# ...and it must NOT become a build wake: claiming a new issue is the thing
# that was wrong to do while this PR sat red.
t c163-not-a-build-wake "" "$(awk -F'\t' "$AWK_ROUNDS" <<<"$C163_ROW")"
# One session per head, then quiet. A second tick on the same red head must not
# buy a second rerun — the "no blind-rerun loop" criterion, as data.
C163_LG="$TMP/c163"
C163_ITEM="$(awk -F'\t' "$AWK_RED" <<<"$C163_ROW")"
t c163-first-tick-fires 1 "$(printf '%s\n' "$C163_ITEM" | ledger_filter "$C163_LG" | n)"
printf '%s\n' "$C163_ITEM" | ledger_commit "$C163_LG"
t c163-second-tick-quiet 0 "$(printf '%s\n' "$C163_ITEM" | ledger_filter "$C163_LG" | n)"
# A corrective push is a new head, and wakes regardless of how the oid sorts.
t c163-corrective-push-wakes 1 \
  "$(printf 'o/r#163@0000001\thead\n' | ledger_filter "$C163_LG" | n)"

# --- re-request by head, not by verdict (danmt, #64 round) -------------------
# BUILDER.md and build.txt both said to re-request "exactly the non-approvers",
# while converged.jq counts an approval ONLY at the current head:
#
#   map(select(.state == "APPROVED" and .commit.oid == $pr.headRefOid) | ...)
#     as $head_approvers
#   | (($panel - $head_approvers) | length == 0) as $panel_approves
#
# So the moment a fix round pushes a commit, an earlier approver goes stale, is
# not re-requested, never re-approves, and $panel - $head_approvers is never
# empty — the handoff wake cannot fire and the PR stalls looking finished. The
# same silent-stall shape as the reviewDecision bug (ceremony#26/#39). This PR
# was itself a live instance: grok approved at e13b0dd, the rebase onto #57
# moved the head, and re-requesting only the two change-requesters would have
# left it unconvergeable.
#
# rebase.txt already had the principle right — it is the one prompt where a
# push is guaranteed. Asserting the invariant rather than the prose: the
# predicate keys on the head, so the prompts that tell a builder whom to
# re-request must say head.
# shellcheck disable=SC2016,SC2100  # jq literal; r1 is a string result here
if grep -q 'commit.oid == \$pr.headRefOid' "$SHARED/lib/jq/converged.jq"; then
  r1=head-keyed
else
  r1=CHANGED
fi
t converged-counts-approvals-at-head head-keyed "$r1"
# The invariant is unchanged; #133 MOVED the actor. "Re-request by head, not by
# verdict" now lives in request-panel.jq, which returns every panelist not
# approving the CURRENT head (approvers included after a push) — so the
# head-keying that used to have to survive in prompt prose survives as code.
# shellcheck disable=SC2016,SC2100  # jq literal; r1 is a string result here
if grep -q 'commit.oid == \$pr.headRefOid' "$SHARED/lib/jq/request-panel.jq"; then r1=head-keyed; else r1=CHANGED; fi
t requestpanel-keys-on-head head-keyed "$r1"
# The prompts must tell the builder the ENGINE requests — a builder still told to
# re-request would race the engine and the reconciler.
for p in build.txt fragment-round-rules.txt; do
  if grep -qi 'engine' "$SHARED/prompts/$p" && grep -qiE 'do not request|engine requests|engine (does|then requests)' "$SHARED/prompts/$p"; then
    r1=stated
  else
    r1=SILENT
  fi
  t "rerequest-moved-to-engine-$p" stated "$r1"
done
if grep -q 'AUTO_APPROVE_REREQUEST' "$SHARED/conf/fleet.defaults.conf"; then r1=present; else r1=GONE; fi
t auto-approve-rerequest-still-backs-the-carveout present "$r1"

# --- #114: submit-verdict admits the queued round's verdict, still refuses a
# bare re-post. The compounding half of the bug: once duty-review routes a
# post-CHANGES_REQUESTED re-request to a real review session, that session's
# considered verdict is at the SAME head my old verdict already covers, so the
# (me, PR, head) coverage gate refused it — a WRONG approval became a SILENTLY
# dropped verdict. The gate is now keyed (me, PR, head, round). A stateful gh
# shim exercises the real gate end-to-end: GET reviews cats a JSON array, POST
# appends to it so mine_at_head's post-count rises, graphql returns the round's
# "<mine_at> <req_at>", the head is fixed. This block is ALSO the regression
# guard the issue names as "must fail": revert submit-verdict's re-key and
# Scenario 1 refuses the verdict (count stays 1) and goes red.
SV="$SHARED/bin/submit-verdict.sh"
SVSHIM="$TMP/sv-shim"; mkdir -p "$SVSHIM"
cat >"$SVSHIM/gh" <<'SHIM'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >>"$SVSHIM_CALLS"
[ "$1" = api ] || exit 3
sub="$2"
case "$sub" in
  user)
    if [ -n "${SVSHIM_USER_BLOCK:-}" ]; then
      : >"$SVSHIM_USER_BLOCK.ready"
      while [ ! -e "$SVSHIM_USER_BLOCK.release" ]; do sleep 0.02; done
    fi
    printf '%s\n' "$SVSHIM_ME"; exit 0 ;;
  graphql) printf '%s\n' "$SVSHIM_ROUND"; exit 0 ;;
esac
is_post=0; cid=""; event=""; body=""
for a in "$@"; do
  [ "$a" = POST ] && is_post=1
  case "$a" in
    commit_id=*) cid="${a#commit_id=}" ;;
    event=*) event="${a#event=}" ;;
    body=@*) body="${a#body=@}" ;;
  esac
done
case "$sub" in
  */reviews)
    if [ "$is_post" = 1 ]; then
      post_n="$(($(cat "$SVSHIM_POST_COUNT" 2>/dev/null || echo 0) + 1))"
      printf '%s\n' "$post_n" >"$SVSHIM_POST_COUNT"
      sha256sum "$body" | awk '{print $1}' >>"$SVSHIM_POST_BODIES"
      case "${SVSHIM_POST_MODE:-land}" in
        drop-first) [ "$post_n" -eq 1 ] && { printf '{}\n'; exit 0; } ;;
        always-drop) printf '{}\n'; exit 0 ;;
      esac
      case "$event" in APPROVE) st=APPROVED ;; REQUEST_CHANGES) st=CHANGES_REQUESTED ;; *) st="$event" ;; esac
      tmp="$(mktemp "$SVSHIM_WORK/reviews.XXXXXX")"
      jq --arg me "$SVSHIM_ME" --arg st "$st" --arg cid "$cid" \
        '. + [{user:{login:$me},state:$st,commit_id:$cid}]' "$SVSHIM_REVIEWS" >"$tmp"
      mv "$tmp" "$SVSHIM_REVIEWS"
      printf '{}\n'; exit 0
    fi
    cat "$SVSHIM_REVIEWS"; exit 0 ;;
  repos/*/pulls/*) printf '%s\n' "$SVSHIM_HEAD"; exit 0 ;;
esac
exit 3
SHIM
chmod +x "$SVSHIM/gh"
cat >"$SVSHIM/cp" <<'SHIM'
#!/usr/bin/env bash
set -eu
printf 'copy\n' >>"$SVSHIM_CP_CALLS"
exec /bin/cp "$@"
SHIM
chmod +x "$SVSHIM/cp"
SV_H="cccccccccccccccccccccccccccccccccccccccc"
SV_BODY="$TMP/sv-body.txt"; printf 'considered verdict\n' >"$SV_BODY"
sv_reviews() { printf '%s' "$1" >"$TMP/sv-reviews.json"; }
sv_count()   { jq 'length' "$TMP/sv-reviews.json"; }
sv_run() {  # <round-ts "mine req"> <verdict> [--supersede-own]
  local round="$1" verdict="$2"; shift 2
  SVSHIM_ME=kimi-bot SVSHIM_HEAD="${SVSHIM_HEAD:-$SV_H}" SVSHIM_ROUND="$round" \
  SVSHIM_REVIEWS="$TMP/sv-reviews.json" SVSHIM_WORK="$TMP" \
  SVSHIM_CALLS="${SVSHIM_CALLS:-$TMP/sv-calls}" \
  SVSHIM_CP_CALLS="${SVSHIM_CP_CALLS:-$TMP/sv-cp-calls}" \
  SVSHIM_POST_COUNT="${SVSHIM_POST_COUNT:-$TMP/sv-post-count}" \
  SVSHIM_POST_BODIES="${SVSHIM_POST_BODIES:-$TMP/sv-post-bodies}" \
  SVSHIM_POST_MODE="${SVSHIM_POST_MODE:-land}" \
  SVSHIM_USER_BLOCK="${SVSHIM_USER_BLOCK:-}" \
  PATH="$SVSHIM:$PATH" DUTY_DIR="${SV_DUTY_DIR:-$TMP}" \
    bash "$SV" o/r 1 "$SV_H" "$verdict" "$SV_BODY" "$@" \
      >"${SV_STDOUT:-/dev/null}" 2>"${SV_STDERR:-/dev/null}"
}
SV_CR="[{\"user\":{\"login\":\"kimi-bot\"},\"state\":\"CHANGES_REQUESTED\",\"commit_id\":\"$SV_H\"}]"
SV_AP="[{\"user\":{\"login\":\"kimi-bot\"},\"state\":\"APPROVED\",\"commit_id\":\"$SV_H\"}]"

# Scenario 1 (AC3): a standing CR at head + a re-request NEWER than it → the
# queued round's verdict is ADMITTED and lands (count 1 → 2), exit 0.
sv_reviews "$SV_CR"
if sv_run "2026-07-28T10:00:00Z 2026-07-28T11:00:00Z" request-changes; then r1=0; else r1=$?; fi
t submit-newround-admitted-rc 0 "$r1"
t submit-newround-verdict-landed 2 "$(sv_count)"

# Scenario 2 (AC4): a standing CR at head + NO newer re-request (my review is
# newer than the last request) → refused as already-present, no post (count 1).
sv_reviews "$SV_CR"
if sv_run "2026-07-28T11:00:00Z 2026-07-28T10:00:00Z" request-changes; then r1=0; else r1=$?; fi
t submit-bare-repost-rc 0 "$r1"
t submit-bare-repost-no-verdict 1 "$(sv_count)"

# Scenario 3: --supersede-own (the auto-approve path) never reaches the new
# gate — it still supersedes and lands regardless of round state (count 1 → 2).
sv_reviews "$SV_AP"
if sv_run "2026-07-28T11:00:00Z 2026-07-28T10:00:00Z" approve --supersede-own; then r1=0; else r1=$?; fi
t submit-supersede-still-lands-rc 0 "$r1"
t submit-supersede-still-lands 2 "$(sv_count)"

# #672: the frozen verdict belongs on the duty volume, never TMPDIR. Keep the
# existing stateful shim and add only the storage behaviours around it.
sv_reset() {
  rm -f "$TMP"/sv-{calls,cp-calls,post-count,post-bodies,stderr}
  sv_reviews '[]'
}
sv_store_files() {
  [ -d "$1/.submit-verdict" ] || { echo 0; return; }
  find "$1/.submit-verdict" -type f | wc -l | tr -d ' '
}
SV_BODY_HASH="$(sha256sum "$SV_BODY" | awk '{print $1}')"

# /tmp (represented by TMPDIR) can be unusable while the duty-volume store
# still submits and cleans up successfully.
sv_reset
SV_BAD_TMP="$TMP/not-a-directory"; printf 'regular file\n' >"$SV_BAD_TMP"
if TMPDIR="$SV_BAD_TMP" sv_run "- -" approve; then r1=0; else r1=$?; fi
t submit-freeze-ignores-tmpdir-rc 0 "$r1"
t submit-freeze-ignores-tmpdir-landed 1 "$(sv_count)"
t submit-freeze-success-clean 0 "$(sv_store_files "$TMP")"
t submit-freeze-success-preserves-caller "$SV_BODY_HASH" "$(sha256sum "$SV_BODY" | awk '{print $1}')"

# A real store-creation failure is diagnosed before even the identity lookup.
SV_BAD_DUTY="$TMP/sv-bad-duty"; mkdir -p "$SV_BAD_DUTY"
printf 'regular file\n' >"$SV_BAD_DUTY/.submit-verdict"
sv_reset
if SV_DUTY_DIR="$SV_BAD_DUTY" SV_STDERR="$TMP/sv-stderr" sv_run "- -" approve; then r1=0; else r1=$?; fi
t submit-freeze-bad-store-rc 1 "$r1"
if [ -e "$TMP/sv-calls" ]; then r1="$(wc -l <"$TMP/sv-calls")"; else r1=0; fi
t submit-freeze-bad-store-no-gh-calls 0 "$r1"
if grep -Fq "store '$SV_BAD_DUTY/.submit-verdict'" "$TMP/sv-stderr" &&
   grep -Fq 'filesystem:' "$TMP/sv-stderr"; then r1=named; else r1=MISSING; fi
t submit-freeze-bad-store-names-path-and-filesystem named "$r1"
if grep -Fq "caller body '$SV_BODY'" "$TMP/sv-stderr"; then r1=named; else r1=MISSING; fi
t submit-freeze-bad-store-names-caller named "$r1"
t submit-freeze-bad-store-preserves-caller "$SV_BODY_HASH" "$(sha256sum "$SV_BODY" | awk '{print $1}')"

# The retry reads the caller once, posts the exact frozen bytes twice, and
# removes the internal duplicate after the second attempt lands.
sv_reset
if SVSHIM_POST_MODE=drop-first sv_run "- -" approve; then r1=0; else r1=$?; fi
t submit-freeze-retry-rc 0 "$r1"
t submit-freeze-retry-two-posts 2 "$(wc -l <"$TMP/sv-post-bodies")"
t submit-freeze-retry-identical-bodies "$SV_BODY_HASH $SV_BODY_HASH" "$(paste -sd' ' "$TMP/sv-post-bodies")"
t submit-freeze-retry-reads-caller-once 1 "$(wc -l <"$TMP/sv-cp-calls")"
t submit-freeze-retry-clean 0 "$(sv_store_files "$TMP")"
t submit-freeze-retry-preserves-caller "$SV_BODY_HASH" "$(sha256sum "$SV_BODY" | awk '{print $1}')"

# Head movement and a hard submit failure both leave only the caller's durable
# file. The hard failure is after two intentionally dropped POSTs.
sv_reset
if SVSHIM_HEAD="dddddddddddddddddddddddddddddddddddddddd" sv_run "- -" approve; then r1=0; else r1=$?; fi
t submit-freeze-moved-head-rc 2 "$r1"
t submit-freeze-moved-head-clean 0 "$(sv_store_files "$TMP")"
t submit-freeze-moved-head-preserves-caller "$SV_BODY_HASH" "$(sha256sum "$SV_BODY" | awk '{print $1}')"
sv_reset
if SVSHIM_POST_MODE=always-drop SV_STDERR="$TMP/sv-stderr" sv_run "- -" approve; then r1=0; else r1=$?; fi
t submit-freeze-hard-failure-rc 1 "$r1"
t submit-freeze-hard-failure-two-posts 2 "$(cat "$TMP/sv-post-count")"
t submit-freeze-hard-failure-clean 0 "$(sv_store_files "$TMP")"
t submit-freeze-hard-failure-preserves-caller "$SV_BODY_HASH" "$(sha256sum "$SV_BODY" | awk '{print $1}')"
if grep -Fq "$SV_BODY" "$TMP/sv-stderr"; then r1=named; else r1=MISSING; fi
t submit-freeze-hard-failure-names-caller named "$r1"

# TERM arrives after the freeze (the shim has entered `gh api user`) and before
# any submit. Releasing the shim lets bash service its pending trap.
sv_reset
SV_BLOCK="$TMP/sv-block"
SVSHIM_ME=kimi-bot SVSHIM_HEAD="$SV_H" SVSHIM_ROUND="- -" \
SVSHIM_REVIEWS="$TMP/sv-reviews.json" SVSHIM_WORK="$TMP" \
SVSHIM_CALLS="$TMP/sv-calls" SVSHIM_CP_CALLS="$TMP/sv-cp-calls" \
SVSHIM_POST_COUNT="$TMP/sv-post-count" SVSHIM_POST_BODIES="$TMP/sv-post-bodies" \
SVSHIM_POST_MODE=land SVSHIM_USER_BLOCK="$SV_BLOCK" \
PATH="$SVSHIM:$PATH" DUTY_DIR="$TMP" \
  bash "$SV" o/r 1 "$SV_H" approve "$SV_BODY" >/dev/null 2>&1 &
sv_pid=$!
for _ in $(seq 1 100); do [ -e "$SV_BLOCK.ready" ] && break; sleep 0.02; done
kill -TERM "$sv_pid"
: >"$SV_BLOCK.release"
if wait "$sv_pid"; then r1=0; else r1=$?; fi
t submit-freeze-term-rc 143 "$r1"
t submit-freeze-term-no-posts 0 "$(cat "$TMP/sv-post-count" 2>/dev/null || echo 0)"
t submit-freeze-term-clean 0 "$(sv_store_files "$TMP")"
t submit-freeze-term-preserves-caller "$SV_BODY_HASH" "$(sha256sum "$SV_BODY" | awk '{print $1}')"


suite_finish
