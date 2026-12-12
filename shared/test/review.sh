#!/usr/bin/env bash
# shared/test/review.sh — standalone reviewer subject suite.
set -uo pipefail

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
# shellcheck source=shared/lib/duty-review.sh
source "$SHARED/lib/duty-review.sh"

H="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
PANEL='["rev-a","rev-b"]'
REVS_OK='[{"author":{"login":"rev-a"},"state":"APPROVED","commit":{"oid":"'$H'"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"'$H'"}}]'
mk_pr() {  # head mergeable labels requests reviews
  jq -n --arg head "$1" --arg m "$2" --argjson labels "$3" --argjson reqs "$4" --argjson revs "$5" \
    '{data:{repository:{pullRequest:{
      headRefOid:$head, mergeable:$m,
      labels:{nodes:($labels|map({name:.}))},
      reviewRequests:{nodes:($reqs|map({requestedReviewer:{login:.}}))},
      latestOpinionatedReviews:{nodes:$revs}}}}}'
}
RR_H="$H"
RR_OLD="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
RR_T1="2026-07-28T10:00:00Z"
RR_T2="2026-07-28T11:00:00Z"

# --- #114: the auto-approve must read the verdict's STATE, not just its head -
# The re-request rule (ceremony#94) existed to stop a STALE verdict blocking a
# tree that has not changed. It never consulted the verdict's state, so a
# re-request over a standing CHANGES_REQUESTED at an unchanged head was answered
# with a boilerplate approval — 3 of its 4 recorded fires rubber-stamped a live
# block. rereq_decision is that policy as a pure function; pin every transition.
# A live block (CHANGES_REQUESTED / DISMISSED) queues a real review; only a
# standing APPROVED still auto-approves.

# --- #151: AUTO_APPROVE_REREQUEST gates the APPROVE, never the re-request -----
# The flag sat in front of the whole timestamp comparison, so auto=0 collapsed
# both branches to skip: a standing block plus a newer re-request at an
# unchanged head was answered `skip` every tick, forever, and the round could
# not converge (ceremony#207, 37 minutes, cleared by hand). The suite had the
# hole too — five transitions pinned at auto=1 and exactly one at auto=0, and
# that one was the APPROVED case, so nothing asked what a live block did with
# the flag off. The flag now decides one thing only: approve, or queue a real
# review. Whether a newer re-request is consulted at all is not its business.
t rereq-auto-off-block-queues-not-skips  queue        "$(rereq_decision "$RR_H" "$RR_H" CHANGES_REQUESTED "$RR_T1" "$RR_T2" 0)"
t rereq-auto-off-dismissed-queues        queue        "$(rereq_decision "$RR_H" "$RR_H" DISMISSED "$RR_T1" "$RR_T2" 0)"
t rereq-auto-off-never-approves          queue        "$(rereq_decision "$RR_H" "$RR_H" APPROVED "$RR_T1" "$RR_T2" 0)"
# Double-submit protection is untouched at BOTH flag values (#26/#29/#39): a
# request no newer than my verdict is the genuine mid-clear/stale-index case.
t rereq-auto-off-no-newer-request-skips  skip         "$(rereq_decision "$RR_H" "$RR_H" CHANGES_REQUESTED "$RR_T2" "$RR_T1" 0)"
t rereq-auto-off-no-request-at-all-skips skip         "$(rereq_decision "$RR_H" "$RR_H" CHANGES_REQUESTED "$RR_T1" - 0)"
t rereq-auto-off-moved-head-queues       queue        "$(rereq_decision "$RR_OLD" "$RR_H" CHANGES_REQUESTED "$RR_T1" "$RR_T2" 0)"
# The no-push half survives, now engine-side: request-panel.jq re-requests a
# change-requester still AT the current head once the round is signalled answered
# (proved by rp-no-push-cr-at-head-requests-cr-er above), and the prompt names
# that case so the builder knows an argument-only answer still reaches the panel.
REREQUEST_RULES="$(PROMPTS_DIR="$SHARED/prompts" render_prompt fragment-round-rules.txt \
  MARK_ADDRESSING=addressing MARK_ANSWERED=answered DOCTRINE_BUILDER=BUILDER.md \
  BENCH='rev-a rev-b' TRIAGE=triage-bot ROUND_CAP=-)"
if grep -qi 'pushed nothing' <<<"$REREQUEST_RULES"; then r1=carved; else r1=MISSING; fi
t rerequest-no-push-half-engine-side carved "$r1"
# --- addressing.jq: round-close predicate, the MIRROR of converged.jq (#130) --
# Same payload builder (mk_pr), same panel, same head-scoping — the point is
# that the two predicates agree on every input and differ only in the
# conclusion. Reuses H / REVS_OK from the converged block above.
AJQ="$SHARED/lib/jq/addressing.jq"
OLDH="cccccccccccccccccccccccccccccccccccccccc"
# A closed round without full approval: rev-a requests changes AT the head,
# rev-b approves AT the head. Every panelist opinionated, one is not an approval.
REVS_ADDR='[{"author":{"login":"rev-a"},"state":"CHANGES_REQUESTED","commit":{"oid":"'$H'"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"'$H'"}}]'
# The ceremony#136 mixed round: one approval staled by a push (rev-a at an OLD
# head), the other panelist yet to review at all. NOT closed — still awaiting.
REVS_MIXED_OPEN='[{"author":{"login":"rev-a"},"state":"APPROVED","commit":{"oid":"'$OLDH'"}}]'
addr() { jq -r --argjson panel "${1:-$PANEL}" --argjson roster "${2:-${1:-$PANEL}}" --arg addressing state:addressing -f "$AJQ"; }

# The core: a landed non-approving verdict with the whole panel opinionated at
# the head → state:addressing. This is the exact inverse of converged-true.
t addressing-closed-without-approval true "$(mk_pr "$H" MERGEABLE '[]' '[]' "$REVS_ADDR" | addr)"
# All approved at head → converged, NOT addressing (the two never both fire).
t addressing-all-approved-is-false false "$(mk_pr "$H" MERGEABLE '[]' '[]' "$REVS_OK" | addr)"
# The #136 mixed round: a stale approval + an unreviewed panelist is a round
# still OPEN (bots-reviewing), not a closed one — addressing must not fire.
t addressing-mixed-open-round-false false "$(mk_pr "$H" MERGEABLE '[]' '[]' "$REVS_MIXED_OPEN" | addr)"
# A stale approval + a head change-request (rev-a CR@head, rev-b approved OLD
# head) is not all-reviewed-at-head → not closed yet.
REVS_ADDR_STALE='[{"author":{"login":"rev-a"},"state":"CHANGES_REQUESTED","commit":{"oid":"'$H'"}},{"author":{"login":"rev-b"},"state":"APPROVED","commit":{"oid":"'$OLDH'"}}]'
t addressing-not-all-at-head-false false "$(mk_pr "$H" MERGEABLE '[]' '[]' "$REVS_ADDR_STALE" | addr)"
# Idempotent: the label already stands → writes nothing (re-tick no-op).
t addressing-already-set-false false "$(mk_pr "$H" MERGEABLE '["state:addressing"]' '[]' "$REVS_ADDR" | addr)"
# A live panel request means the round is still open — do not stamp addressing
# over a head that was just (re-)requested; the reconciler would flip it back.
t addressing-live-request-false false "$(mk_pr "$H" MERGEABLE '[]' '["rev-a"]' "$REVS_ADDR" | addr)"
# The panel sized for the head is rev-b alone; a request still open to rev-a
# — the roster's, outside the subset — is a round still open (#763 review).
REVS_ONE_B='[{"author":{"login":"rev-b"},"state":"CHANGES_REQUESTED","commit":{"oid":"'$H'"}}]'
t addressing-a-sized-panel-closes-on-its-own-verdicts true "$(mk_pr "$H" MERGEABLE '[]' '[]' "$REVS_ONE_B" | addr '["rev-b"]' '["rev-a","rev-b"]')"
t addressing-a-request-open-outside-the-sized-panel-is-still-open false "$(mk_pr "$H" MERGEABLE '[]' '["rev-a"]' "$REVS_ONE_B" | addr '["rev-b"]' '["rev-a","rev-b"]')"
# An empty panel never closes a round vacuously (mirror of converged-empty-panel).
t addressing-empty-panel-false false \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' '[]' | jq -r --argjson panel '[]' --argjson roster '[]' --arg addressing state:addressing -f "$AJQ")"
# Mergeability is irrelevant to addressing: a conflicting PR can still owe a fix.
t addressing-conflicting-still-addresses true "$(mk_pr "$H" CONFLICTING '[]' '[]' "$REVS_ADDR" | addr)"
# The predicate keys approvals/reviews on the head, same as converged.jq — a
# stale approval at an old head keeps the round open.
t addressing-keys-on-head false \
  "$(mk_pr "$H" MERGEABLE '[]' '[]' "$REVS_ADDR_STALE" | addr)"

# Drive the real entrypoint through a completed review session. The addressing
# payload represents the verdict that session just submitted; the label write
# deliberately fails so this one drive proves ordering, exact arguments,
# best-effort failure, and the absence of any state:building write.
D601="$TMP/entrypoint"
mkdir -p "$D601/lib/jq" "$D601/work" "$D601/trees" "$D601/prompts"
cp "$SHARED/lib/jq/addressing.jq" "$D601/lib/jq/"
printf 'fx/repo\n' >"$D601/repos.txt"
D601_CALLS="$D601/calls"
D601_WARN="$D601/warn"
D601_PROMPT="$D601/prompt"
D601_HEAD="dddddddddddddddddddddddddddddddddddddddd"

d601_drive() (
  # shellcheck disable=SC2030  # fixture globals are intentionally isolated
  local DUTY_DIR="$D601" WORK_DIR="$D601/work" TREES_DIR="$D601/trees"
  local LOG_DIR="$D601/logs" CONF_DIR="$D601/conf" PROMPTS_DIR="$SHARED/prompts"
  local BIN_DIR="$D601/bin" REPOS_FILE="$D601/repos.txt"
  local ME=fixture-reviewer MARK_REVIEWING='reviewing head'
  local TIMEOUT_REVIEW=30 AUTO_APPROVE_REREQUEST=1 LABEL_ADDRESSING=state:addressing
  : >"$D601_CALLS"
  : >"$D601_WARN"
  : >"$D601_PROMPT"
  gh() {
    printf '%s\n' "$*" >>"$D601_CALLS"
    if [ "$1" = api ] && [[ "$2" == repos/fx/repo/pulls\?* ]]; then
      jq -cn --arg me "$ME" \
        '[{draft:false, requested_reviewers:[{login:$me}],
           created_at:"2026-08-30T06:00:00Z", updated_at:"2026-08-30T07:00:00Z",
           number:7, user:{login:"author"}}]'
      return 0
    fi
    if [ "$1" = search ]; then return 0; fi
    if [ "$1" = api ] && [ "$2" = graphql ]; then
      if [[ "$*" == *'timelineItems(itemTypes:'* ]]; then
        printf '%s - - - 2026-08-30T06:30:00Z\n' "$D601_HEAD"
      elif [[ "$*" == *'reviews(author:'* ]]; then
        jq -cn --arg head "$D601_HEAD" '{data:{repository:{pullRequest:{reviews:{nodes:[
          {commit:{oid:$head},submittedAt:"2026-08-30T07:01:00Z",state:"APPROVED"}
        ]}}}}}'
      else
        jq -cn --arg head "$D601_HEAD" '{data:{repository:{pullRequest:{
          headRefOid:$head, author:{login:"author"}, labels:{nodes:[]},
          reviewRequests:{nodes:[]}, latestOpinionatedReviews:{nodes:[
            {author:{login:"rev-a"},state:"CHANGES_REQUESTED",commit:{oid:$head}},
            {author:{login:"rev-b"},state:"APPROVED",commit:{oid:$head}}
          ]}}}}}'
      fi
      return 0
    fi
    if [ "$1" = issue ] && [ "$2" = edit ]; then return 1; fi
    if [ "$1 $2" = "pr view" ]; then  # a ready head with green CI (#981)
      jq -cn --arg h "$D601_HEAD" '{number:7,isDraft:false,reviewRequests:[],updatedAt:"T",headRefOid:$h,statusCheckRollup:[]}'
      return 0
    fi
    return 3
  }
  ensure_checkout() { mkdir -p "$2/.git"; }
  _review_check_evidence_list() { printf -- '- %s#%s: fixture evidence.\n' "$1" "$2"; }
  panel_for_repo() { printf '["rev-a","rev-b"]\n'; }
  # #981's CI gate is pinned in its own block; CI ran and passed here.
  ready_ci_signal() { READY_CI_WORD=green; }
  run_session() {
    printf 'SESSION %s %s\n' "$1" "$2" >>"$D601_CALLS"
    printf '%s' "$5" >"$D601_PROMPT"
    mkdir -p "$TREES_DIR/fx__repo/mutation-7"
    touch "$TREES_DIR/fx__repo/mutation-7/broken-copy"
    RUN_SESSION_RC=0
    RUN_SESSION_LOG=""
  }
  log() { :; }
  warn() { printf '%s\n' "$*" >>"$D601_WARN"; }
  duty_review
)

if d601_drive; then D601_RC=0; else D601_RC=$?; fi
D601_SESSION_LINE="$(grep -n '^SESSION review fx/repo$' "$D601_CALLS" | cut -d: -f1)"
D601_EDIT_LINE="$(grep -n '^issue edit 7 -R fx/repo --add-label state:addressing$' "$D601_CALLS" | cut -d: -f1)"
if [ -n "$D601_SESSION_LINE" ] && [ -n "$D601_EDIT_LINE" ] \
    && [ "$D601_SESSION_LINE" -lt "$D601_EDIT_LINE" ]; then
  r1=after-verdict
else
  r1=MISSING-OR-MISORDERED
fi
t addressing-wired-after-verdict after-verdict "$r1"
if [ "$D601_RC" -eq 0 ] \
    && grep -q 'could not set state:addressing (reconciler will)' "$D601_WARN"; then
  r1='best-effort'
else
  r1=GATING
fi
t addressing-write-is-best-effort best-effort "$r1"
if grep -q -- '--add-label state:building' "$D601_CALLS"; then r1=WRITES-IT; else r1=absent; fi
t addressing-never-writes-state-building absent "$r1"
t review-session-removes-its-mutation-copy gone \
  "$([ ! -e "$D601/trees/fx__repo/mutation-7" ] && printf gone || printf PRESENT)"
t completed-session-exact-head-verdict-settles \
  'fx/repo#7 2026-08-30T07:00:00Z' "$(cat "$D601/.seen-review")"

# --- #981: a review starts only once CI has RUN and PASSED on the ready head -
# The builder marks a PR ready to submit it; CI runs on that ready head, and
# the panel reads what CI passed. The rollup alone cannot say CI ran (it keeps
# the draft run's SKIPPED jobs, a queued run has no startedAt, a later
# `needs:` wave is absent), so ready-ci.jq grades the head commit's check
# suites per workflow FILE, with ceremony's semantics (ceremony#659's
# lib/ready-ci.sh): the engine's request gate and ceremony's merge gate must
# agree, or a panel is spent on a PR the merge gate then holds forever.
D981="$TMP/review-981"
D981_HEAD="9898989898989898989898989898989898989898"
D981_OLD="8787878787878787878787878787878787878787"
D981_T0="$(date -u -d 2026-12-01T10:00:00Z +%s)"   # the ready moment
RCJQ="$SHARED/lib/jq/ready-ci.jq"
export READY_CI_STATE_DIR="$TMP/review-981-state"; mkdir -p "$READY_CI_STATE_DIR"
D981_REAL="$SHARED/test/data/981-workflows"
d981_wf_payload() { # name:path... -> the tree payload
  local spec out=""
  for spec in "$@"; do
    out="$out$(jq -cn --arg n "${spec%%:*}" --rawfile t "${spec#*:}" '{name:$n, object:{text:$t}}'),"
  done
  printf '{"data":{"repository":{"object":{"entries":[%s]}}}}' "${out%,}"
}
D981_WFP_CREW="$(d981_wf_payload "checks.yml:$D981_REAL/checks.yml" "ci.yml:$D981_REAL/ci.yml" "housekeeping.yml:$D981_REAL/housekeeping.yml" \
  | jq -c '.data.repository.conf = {text: "# labels\npanel=a,b\nmaintainer=Alice\n"}')"
D981_WFP_NOCI="$(d981_wf_payload "housekeeping.yml:$D981_REAL/housekeeping.yml")"
# crew's own: checks.yml (covered, not run on ready_for_review), ci.yml
# (covered, run on ready_for_review), housekeeping.
D981_WFS="$(_ready_ci_files <<<"$D981_WFP_CREW")"
d981_runs() { # conclusion... (QUEUED/IN_PROGRESS for an unfinished run) -> runs json
  local c out=""
  for c in "$@"; do
    case "$c" in
      QUEUED|IN_PROGRESS|WAITING) out="$out,{\"status\":\"$c\",\"conclusion\":null}" ;;
      *) out="$out,{\"status\":\"COMPLETED\",\"conclusion\":\"$c\"}" ;;
    esac
  done
  printf '[%s]' "${out#,}"
}
d981_suite() { # workflow-file-stem|app:slug createdAt runs-json [suite-status] [suite-conclusion|-] [display-name] [run-total]
  jq -cn --arg w "$1" --arg at "$2" --argjson r "$3" --arg st "${4:-}" --arg sc "${5:-}" --arg nm "${6-$1}" --arg tc "${7:-}" \
    '($st | if . != "" then . elif any($r[]; .status != "COMPLETED") then "IN_PROGRESS" else "COMPLETED" end) as $status
     | {status:$status, conclusion:(if $sc == "-" then null elif $sc != "" then $sc elif $status == "COMPLETED" then "SUCCESS" else null end),
      createdAt:$at, checkRuns:{totalCount:(if $tc != "" then ($tc|tonumber) else ($r|length) end), nodes:$r},
      app:{slug:(if ($w|startswith("app:")) then $w[4:] else "github-actions" end)},
      workflowRun:(if ($w|startswith("app:")) then null
        else {event:"pull_request", file:{path:(".github/workflows/" + $w + ".yml")}, workflow:{name:(if $nm == "" then null else $nm end)}} end)}'
}
D981_READY_EVENTS='["2026-12-01T10:00:00Z"]'
# The waiver's facts, from the environment: the PR's labels, its ci:waived
# label events, force-pushes, and the head commit's date.
D981_LABELS='[]' D981_WAIVERS='[]' D981_PUSHES='[]' D981_COMMITTED=2026-12-01T09:00:00Z
d981_ci() { # suites-json [contexts-json] [head] [draft] [review-requested-at] [ready-events-json] [created-at|null] [suite-total]
  jq -cn --argjson s "$1" --argjson c "${2:-null}" --arg h "${3:-$D981_HEAD}" --argjson d "${4:-false}" --arg rq "${5:-}" \
    --argjson ev "${6:-$D981_READY_EVENTS}" --arg op "${7:-2026-12-01T08:00:00Z}" --arg tc "${8:-}" \
    --argjson lb "$D981_LABELS" --argjson wv "$D981_WAIVERS" --argjson pu "$D981_PUSHES" --arg cd "$D981_COMMITTED" \
    '{data:{repository:{pullRequest:{isDraft:$d, createdAt:(if $op == "null" then null else $op end),
      labels:{nodes:[$lb[] | {name:.}]}, waivers:{nodes:$wv}, pushes:{nodes:$pu},
      ready:{nodes:[$ev[] | {createdAt:.}]},
      requested:{nodes:(if $rq == "" then [] else [{createdAt:$rq}] end)},
      commits:{nodes:[{commit:{oid:$h, committedDate:$cd, checkSuites:{totalCount:(if $tc != "" then ($tc|tonumber) else ($s|length) end), nodes:$s},
        status:(if $c == null then null else {contexts:$c} end)}}]}}}}}'
}
D981_MAINT="alice bob"   # the repo's maintainer= logins, lowercased
d981_rci() { # payload [workflows-json]
  jq -r --arg head "$D981_HEAD" --argjson wfs "${2:-$D981_WFS}" --argjson skew 60 \
    --arg maintainers "$D981_MAINT" --arg wlabel ci:waived -f "$RCJQ" <<<"$1"
}
# crew's own shapes: the draft run of ci.yml (every job SKIPPED by its draft
# gate), the guards of checks.yml (which run on drafts and not again on
# ready), housekeeping; then the ready run of ci.yml.
D981_DRAFT_CI="$(d981_suite ci 2026-12-01T09:01:00Z "$(d981_runs SKIPPED SKIPPED SKIPPED)")"
D981_GUARDS="$(d981_suite checks 2026-12-01T09:01:00Z "$(d981_runs SUCCESS SUCCESS)")"
D981_HK="$(d981_suite housekeeping 2026-12-01T10:00:02Z "$(d981_runs SUCCESS CANCELLED)" COMPLETED CANCELLED)"
D981_READY_OK="$(d981_suite ci 2026-12-01T10:00:05Z "$(d981_runs SUCCESS SUCCESS SKIPPED)")"
D981_READY_Q="$(d981_suite ci 2026-12-01T10:00:05Z "$(d981_runs QUEUED)")"
D981_READY_RED="$(d981_suite ci 2026-12-01T10:00:05Z "$(d981_runs SUCCESS FAILURE)" COMPLETED FAILURE)"
D981_READY_CXL="$(d981_suite ci 2026-12-01T10:00:05Z "$(d981_runs CANCELLED)" COMPLETED CANCELLED)"
D981_READY_SKIP="$(d981_suite ci 2026-12-01T10:00:05Z "$(d981_runs SKIPPED SKIPPED)")"
# The wave: plan passed, the suite is still in progress, the next wave's runs
# are not created yet.
D981_WAVE="$(d981_suite ci 2026-12-01T10:00:05Z "$(d981_runs SUCCESS)" IN_PROGRESS)"
d981_g() { d981_rci "$(d981_ci "$@")"; }   # grade suites [contexts] ... under crew's workflows
# The draft run is not the ready run: until ci.yml reports since ready, it is
# missing — never the draft run's skips, never the guards' green.
t ready-ci-the-draft-run-is-not-the-ready-run missing "$(d981_g "[$D981_DRAFT_CI,$D981_GUARDS,$D981_HK]")"
t ready-ci-ready-run-passed green "$(d981_g "[$D981_DRAFT_CI,$D981_GUARDS,$D981_HK,$D981_READY_OK]")"
t ready-ci-queued-ready-run-holds pending "$(d981_g "[$D981_DRAFT_CI,$D981_GUARDS,$D981_READY_Q]")"
t ready-ci-needs-wave-holds pending "$(d981_g "[$D981_GUARDS,$D981_WAVE]")"
t ready-ci-ready-run-failed red "$(d981_g "[$D981_DRAFT_CI,$D981_GUARDS,$D981_READY_RED]")"
t ready-ci-ready-run-cancelled-is-not-green red "$(d981_g "[$D981_GUARDS,$D981_READY_CXL]")"
t ready-ci-ready-run-all-skipped-is-not-run notrun "$(d981_g "[$D981_GUARDS,$D981_READY_SKIP]")"
# H1: a CI suite just queued has created no jobs yet — no runs at all — and
# must hold, not vanish.
D981_Q0="$(d981_suite ci 2026-12-01T10:00:05Z '[]' QUEUED)"
t ready-ci-a-queued-suite-with-no-runs-holds pending "$(d981_g "[$D981_GUARDS,$D981_Q0]")"
t ready-ci-it-supersedes-the-draft-run pending "$(d981_g "[$D981_DRAFT_CI,$D981_GUARDS,$D981_Q0]")"
# H2 and ceremony's suite grades: the suite's own conclusion first.
d981_one() { d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T10:00:05Z "$@")]"; }   # guards + one ready ci.yml suite
t ready-ci-startup-failure-is-red red "$(d981_one '[]' COMPLETED STARTUP_FAILURE '')"
t ready-ci-a-failed-suite-is-red red "$(d981_one '[]' COMPLETED FAILURE)"
t ready-ci-a-timed-out-suite-is-red red "$(d981_one '[]' COMPLETED TIMED_OUT)"
t ready-ci-a-cancelled-suite-alone-is-red red "$(d981_one '[]' COMPLETED CANCELLED)"
t ready-ci-action-required-holds pending "$(d981_one '[]' COMPLETED ACTION_REQUIRED)"
t ready-ci-a-run-awaiting-approval-holds pending "$(d981_one "$(d981_runs ACTION_REQUIRED)")"
t ready-ci-a-suite-awaiting-approval-holds-over-its-runs pending "$(d981_one "$(d981_runs SUCCESS)" COMPLETED ACTION_REQUIRED)"
t ready-ci-a-completed-run-with-no-conclusion-holds pending "$(d981_one '[{"status":"COMPLETED","conclusion":null}]' COMPLETED -)"
t ready-ci-a-stale-suite-holds pending "$(d981_one '[]' COMPLETED STALE)"
t ready-ci-a-stale-run-holds pending "$(d981_one "$(d981_runs SUCCESS STALE)")"
t ready-ci-a-timed-out-run-is-red red "$(d981_one "$(d981_runs SUCCESS TIMED_OUT)" COMPLETED -)"
t ready-ci-completed-no-runs-no-conclusion-holds pending "$(d981_one '[]' COMPLETED -)"
t ready-ci-completed-no-runs-passing-is-not-run notrun "$(d981_one '[]' COMPLETED SUCCESS)"
t ready-ci-more-runs-than-a-page-holds pending "$(d981_one "$(d981_runs SUCCESS SUCCESS)" COMPLETED SUCCESS ci 150)"
# Worst first: red before pending, so a failure beside a running workflow is
# the builder's work now — in a covered workflow or any other.
t ready-ci-red-before-pending red "$(d981_g "[$D981_GUARDS,$D981_READY_RED,$(d981_suite lint 2026-12-01T10:00:05Z "$(d981_runs QUEUED)")]")"
t ready-ci-red-elsewhere-before-pending red "$(d981_g "[$D981_GUARDS,$D981_READY_Q,$(d981_suite lint 2026-12-01T10:00:05Z "$(d981_runs FAILURE)")]")"
t ready-ci-red-before-missing red "$(d981_g "[$D981_GUARDS,$(d981_suite lint 2026-12-01T10:00:05Z "$(d981_runs FAILURE)")]")"
t ready-ci-pending-before-missing pending "$(d981_g "[$D981_GUARDS,$(d981_suite lint 2026-12-01T10:00:05Z "$(d981_runs QUEUED)")]")"
# Another workflow's green is not CI's: a covered workflow must report.
t ready-ci-another-workflows-green-is-not-evidence missing "$(d981_g "[$D981_GUARDS,$(d981_suite lint 2026-12-01T10:00:05Z "$(d981_runs SUCCESS)")]")"
t ready-ci-not-run-before-missing notrun "$(d981_g "[$D981_READY_SKIP]")"
# More suites than a page: what is missing may be on the next one.
t ready-ci-a-truncated-page-holds-what-is-missing pending "$(d981_ci "[$D981_GUARDS]" null "$D981_HEAD" false '' "$D981_READY_EVENTS" '' 150 | d981_rci "$(cat)")"
# The newest suite of a workflow is its word: a rerun that passed clears an
# older failure, and an older pass does not cover a newer all-skipped run.
# Two at the same instant are both its word, and the worse wins — unless the
# worse was CANCELLED beside one that was not: that is a superseded run.
t ready-ci-newest-suite-supersedes green \
  "$(d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T10:00:02Z "$(d981_runs FAILURE)" COMPLETED FAILURE),$D981_READY_OK]")"
t ready-ci-newest-suite-supersedes-even-a-pass notrun \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite ci 2026-12-01T10:30:00Z "$(d981_runs SKIPPED)")]")"
t ready-ci-a-tie-takes-the-worse "red red" \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$D981_READY_RED]") $(d981_g "[$D981_GUARDS,$D981_READY_RED,$D981_READY_OK]")"
# Ceremony's file_grade (M2): the newest pull-request suite is the file's
# word; a push suite speaks too only when at least as new, the worse
# winning. An older red push suite is cleared by a newer PR pass; a newer or
# same-instant push red, or push pending, is not; a newer push pass never
# clears a PR red.
d981_push() { d981_suite ci "$@" | jq -c '.workflowRun.event = "push"'; }
t ready-ci-an-older-push-red-is-cleared-by-a-pr-pass green \
  "$(d981_g "[$D981_GUARDS,$(d981_push 2026-12-01T10:00:02Z "$(d981_runs FAILURE)" COMPLETED FAILURE),$D981_READY_OK]")"
t ready-ci-an-older-push-pending-is-cleared-by-a-pr-pass green \
  "$(d981_g "[$D981_GUARDS,$(d981_push 2026-12-01T10:00:02Z "$(d981_runs QUEUED)"),$D981_READY_OK]")"
t ready-ci-a-newer-push-red-is-red red \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_push 2026-12-01T10:00:09Z "$(d981_runs FAILURE)" COMPLETED FAILURE)]")"
t ready-ci-a-same-instant-push-red-is-red "red red" \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_push 2026-12-01T10:00:05Z "$(d981_runs FAILURE)" COMPLETED FAILURE)]") $(d981_g "[$D981_GUARDS,$(d981_push 2026-12-01T10:00:05Z "$(d981_runs FAILURE)" COMPLETED FAILURE),$D981_READY_OK]")"
t ready-ci-a-newer-push-pending-holds pending \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_push 2026-12-01T10:00:09Z "$(d981_runs QUEUED)")]")"
t ready-ci-a-newer-push-pass-never-clears-a-pr-red red \
  "$(d981_g "[$D981_GUARDS,$D981_READY_RED,$(d981_push 2026-12-01T10:00:09Z "$(d981_runs SUCCESS)")]")"
t ready-ci-a-push-suite-alone-is-the-word "green red" \
  "$(d981_g "[$D981_GUARDS,$(d981_push 2026-12-01T10:00:09Z "$(d981_runs SUCCESS)")]") $(d981_g "[$D981_GUARDS,$(d981_push 2026-12-01T10:00:09Z "$(d981_runs FAILURE)" COMPLETED FAILURE)]")"
# A pull_request_target suite is a pull-request suite: a newer push pass
# does not clear its red.
t ready-ci-pull-request-target-is-a-pr-event red \
  "$(d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T10:00:05Z "$(d981_runs FAILURE)" COMPLETED FAILURE | jq -c '.workflowRun.event = "pull_request_target"'),$(d981_push 2026-12-01T10:00:09Z "$(d981_runs SUCCESS)")]")"
t ready-ci-else-the-newest-event-is-the-word notrun \
  "$(d981_g "[$D981_GUARDS,$(d981_push 2026-12-01T10:00:02Z "$(d981_runs SUCCESS)"),$D981_READY_SKIP]")"
t ready-ci-a-tie-takes-the-worse-at-every-rank "pending pending notrun notrun" \
  "$(d981_g "[$D981_GUARDS,$D981_READY_Q,$D981_READY_SKIP]") $(d981_g "[$D981_GUARDS,$D981_READY_SKIP,$D981_READY_Q]") $(d981_g "[$D981_GUARDS,$D981_READY_OK,$D981_READY_SKIP]") $(d981_g "[$D981_GUARDS,$D981_READY_SKIP,$D981_READY_OK]")"
t ready-ci-a-cancelled-tie-is-superseded "green green" \
  "$(d981_g "[$D981_GUARDS,$D981_READY_CXL,$D981_READY_OK]") $(d981_g "[$D981_GUARDS,$D981_READY_OK,$D981_READY_CXL]")"
t ready-ci-a-cancelled-run-a-newer-one-replaced green \
  "$(d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T10:00:02Z "$(d981_runs CANCELLED)" COMPLETED CANCELLED),$D981_READY_OK]")"
t ready-ci-a-cancel-after-a-pass-is-red red \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite ci 2026-12-01T10:30:00Z "$(d981_runs CANCELLED)" COMPLETED CANCELLED)]")"
# The supersede rule, exactly: same file, same event family
# (pull_request with pull_request_target; any other event alone), created at
# the same instant or later, conclusion not CANCELLED (a run still going
# counts); another file's or another family's run supersedes nothing.
t ready-ci-a-cancel-superseded-by-a-running-suite pending \
  "$(d981_g "[$D981_GUARDS,$D981_READY_CXL,$(d981_suite ci 2026-12-01T10:00:05Z "$(d981_runs QUEUED)")]")"
t ready-ci-a-push-suite-does-not-supersede-a-pr-cancel red \
  "$(d981_g "[$D981_GUARDS,$D981_READY_CXL,$(d981_push 2026-12-01T10:00:05Z "$(d981_runs SUCCESS)")]")"
t ready-ci-a-pull-request-target-suite-supersedes-a-pr-cancel green \
  "$(d981_g "[$D981_GUARDS,$D981_READY_CXL,$(d981_suite ci 2026-12-01T10:00:05Z "$(d981_runs SUCCESS)" | jq -c '.workflowRun.event = "pull_request_target"')]")"
t ready-ci-a-push-cancel-is-superseded-by-a-push-run green \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_push 2026-12-01T10:00:09Z "$(d981_runs CANCELLED)" COMPLETED CANCELLED),$(d981_push 2026-12-01T10:00:09Z "$(d981_runs SUCCESS)")]")"
t ready-ci-a-pr-pass-does-not-supersede-a-push-cancel red \
  "$(d981_g "[$D981_GUARDS,$(d981_push 2026-12-01T10:00:05Z "$(d981_runs CANCELLED)" COMPLETED CANCELLED),$D981_READY_OK]")"
t ready-ci-every-other-event-is-its-own-family "red red" \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_push 2026-12-01T10:00:09Z "$(d981_runs CANCELLED)" COMPLETED CANCELLED | jq -c '.workflowRun.event = "workflow_dispatch"'),$(d981_push 2026-12-01T10:00:09Z "$(d981_runs SUCCESS)")]") $(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_push 2026-12-01T10:00:09Z "$(d981_runs CANCELLED)" COMPLETED CANCELLED | jq -c '.workflowRun.event = null'),$(d981_push 2026-12-01T10:00:09Z "$(d981_runs SUCCESS)")]")"
t ready-ci-another-files-run-supersedes-nothing red \
  "$(d981_g "[$D981_GUARDS,$D981_READY_CXL,$(d981_suite lint 2026-12-01T10:00:09Z "$(d981_runs SUCCESS)")]")"
t ready-ci-an-older-cancel-does-not-supersede-a-cancel red \
  "$(d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T10:00:02Z "$(d981_runs CANCELLED)" COMPLETED CANCELLED),$D981_READY_CXL]")"
# Same-instant ties: across events the worse wins (either order), and within
# an app the worse wins (either order).
t ready-ci-a-same-instant-push-pass-beside-a-pr-red "red red" \
  "$(d981_g "[$D981_GUARDS,$D981_READY_RED,$(d981_push 2026-12-01T10:00:05Z "$(d981_runs SUCCESS)")]") $(d981_g "[$D981_GUARDS,$(d981_push 2026-12-01T10:00:05Z "$(d981_runs SUCCESS)"),$D981_READY_RED]")"
t ready-ci-a-same-instant-app-tie-takes-the-worse "red red" \
  "$(d981_rci "$(d981_ci "[$(d981_suite app:circleci 2026-12-01T10:02:00Z "$(d981_runs FAILURE)"),$(d981_suite app:circleci 2026-12-01T10:02:00Z "$(d981_runs SUCCESS)")]")" '[]') $(d981_rci "$(d981_ci "[$(d981_suite app:circleci 2026-12-01T10:02:00Z "$(d981_runs SUCCESS)"),$(d981_suite app:circleci 2026-12-01T10:02:00Z "$(d981_runs FAILURE)")]")" '[]')"
# Another workflow's notrun or green beside a covered green is no word.
t ready-ci-another-workflows-notrun-or-green-is-no-word "green green" \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite lint 2026-12-01T10:00:05Z "$(d981_runs SKIPPED)")]") $(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite lint 2026-12-01T10:00:05Z "$(d981_runs SUCCESS)")]")"
# The time bound is lifted only for a file that runs on pull requests and not
# on ready_for_review (L5): a push-only workflow's run before the ready moment
# is another moment's word.
D981_WFS_PUSH="$(jq -c '. + [{path:".github/workflows/nightly.yml",category:"",cover:"no",bounded:false,covered:false}]' <<<"$D981_WFS")"
t ready-ci-a-push-only-runs-before-ready-are-not-counted green \
  "$(d981_rci "$(d981_ci "[$D981_GUARDS,$D981_READY_OK,$(d981_suite nightly 2026-12-01T09:01:00Z "$(d981_runs FAILURE)" COMPLETED FAILURE)]")" "$D981_WFS_PUSH")"
# A suite whose run names no file path takes it from the workflow's
# resourcePath (ceremony's fallback).
d981_rp() { jq -c '.workflowRun.file = null | .workflowRun.workflow.resourcePath = "/o/r/actions/workflows/ci.yml"'; }
t ready-ci-the-file-from-the-resource-path "green red" \
  "$(d981_g "[$D981_GUARDS,$(d981_rp <<<"$D981_READY_OK")]") $(d981_g "[$D981_GUARDS,$(d981_rp <<<"$D981_READY_RED")]")"
t ready-ci-no-path-and-no-resource-path-is-no-file missing \
  "$(d981_g "[$D981_GUARDS,$(jq -c '.workflowRun.file = null' <<<"$D981_READY_OK")]")"
# The ready moment (F5): a workflow that runs on ready_for_review counts only
# its suites since the newest ready or reopened event (60 s of skew), or the
# opening of a PR opened ready; one that does not — crew's checks.yml —
# counts its run at this exact head, which tested the same content.
t ready-ci-a-ready-run-before-ready-is-not-counted missing \
  "$(d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T09:01:00Z "$(d981_runs SUCCESS)")]")"
t ready-ci-the-skew-is-sixty-seconds "green missing" \
  "$(d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T09:59:00Z "$(d981_runs SUCCESS)")]") $(d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T09:58:59Z "$(d981_runs SUCCESS)")]")"
t ready-ci-the-newest-ready-moment missing \
  "$(d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T09:01:00Z "$(d981_runs SUCCESS)")]" null "$D981_HEAD" false '' '["2026-12-01T08:00:00Z","2026-12-01T10:00:00Z"]')"
t ready-ci-opened-ready-counts-from-the-opening green \
  "$(d981_g "[$(d981_suite checks 2026-12-01T08:00:30Z "$(d981_runs SUCCESS)"),$(d981_suite ci 2026-12-01T08:00:30Z "$(d981_runs SUCCESS)")]" null "$D981_HEAD" false '' '[]')"
t ready-ci-no-ready-moment-holds pending "$(d981_g "[$D981_GUARDS,$D981_READY_OK]" null "$D981_HEAD" false '' '[]' null)"
t ready-ci-an-unknown-workflow-before-ready-is-not-counted green \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite added 2026-12-01T09:01:00Z "$(d981_runs FAILURE)")]")"
t ready-ci-a-third-party-suite-is-not-time-bounded red \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite app:circleci 2026-12-01T08:00:00Z "$(d981_runs FAILURE)")]")"
t ready-ci-neutral-beside-a-pass-is-green green "$(d981_one "$(d981_runs NEUTRAL SUCCESS)")"
t ready-ci-all-neutral-is-not-run notrun "$(d981_one "$(d981_runs NEUTRAL SKIPPED)")"
# Not CI: housekeeping, known by its category line, whatever its display
# name. A display name proves nothing; a workflow the default branch does
# not know (one the PR adds) still counts its red and pending.
t ready-ci-housekeeping-red-is-not-ci green \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite housekeeping 2026-12-01T10:00:02Z "$(d981_runs FAILURE)" COMPLETED FAILURE)]")"
t ready-ci-housekeeping-is-known-by-its-file green \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite housekeeping 2026-12-01T10:00:02Z "$(d981_runs QUEUED)" '' '' 'renamed labels')]")"
t ready-ci-a-display-name-proves-nothing pending \
  "$(d981_g "[$D981_GUARDS,$(d981_suite ci 2026-12-01T10:00:02Z "$(d981_runs QUEUED)" '' '' housekeeping)]")"
t ready-ci-an-unknown-workflow-counts pending \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite added-by-the-pr 2026-12-01T10:00:02Z "$(d981_runs QUEUED)" '' '' '')]")"
# Two files sharing a display name are two workflows.
t ready-ci-workflows-are-their-files red \
  "$(d981_g "[$D981_GUARDS,$D981_READY_RED,$(d981_suite other 2026-12-01T10:30:00Z "$(d981_runs SUCCESS)" '' '' ci)]")"
t ready-ci-an-unread-workflow-holds pending \
  "$(d981_rci "$(d981_ci "[$D981_GUARDS,$D981_READY_OK]")" "$(jq -c '. + [{path:".github/workflows/x.yml",category:"",cover:"unknown",bounded:true,covered:false}]' <<<"$D981_WFS")")"
# Third-party CI is CI: its suites and the commit statuses. An app's empty
# suite is a placeholder, no evidence; an app's newest suite is its word.
t ready-ci-an-empty-third-party-suite-is-not-evidence none \
  "$(d981_rci "$(d981_ci "[$(jq -cn '{status:"QUEUED",conclusion:null,createdAt:"2026-12-01T10:00:02Z",checkRuns:{totalCount:0,nodes:[]},app:{slug:"circleci"},workflowRun:null}')]")" '[]')"
t ready-ci-third-party-suite-counts green "$(d981_rci "$(d981_ci "[$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs SUCCESS)")]")" '[]')"
t ready-ci-third-party-suite-pending-holds pending \
  "$(d981_g "[$D981_GUARDS,$D981_READY_OK,$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs IN_PROGRESS)")]")"
t ready-ci-an-apps-older-red-is-cleared green \
  "$(d981_rci "$(d981_ci "[$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs FAILURE)"),$(d981_suite app:circleci 2026-12-01T10:02:00Z "$(d981_runs SUCCESS)")]")" '[]')"
# Per app, its newest suite is its word; two apps are two words.
t ready-ci-an-apps-newest-suite-is-its-word green \
  "$(d981_rci "$(d981_ci "[$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs SKIPPED)"),$(d981_suite app:circleci 2026-12-01T10:02:00Z "$(d981_runs SUCCESS)")]")" '[]')"
t ready-ci-two-apps-are-two-words notrun \
  "$(d981_rci "$(d981_ci "[$(d981_suite app:travis 2026-12-01T10:01:00Z "$(d981_runs SKIPPED)"),$(d981_suite app:circleci 2026-12-01T10:02:00Z "$(d981_runs SUCCESS)")]")" '[]')"
t ready-ci-status-pending-holds pending "$(d981_g "[$D981_GUARDS,$D981_READY_OK]" '[{"state":"PENDING"}]')"
t ready-ci-status-expected-holds pending "$(d981_g "[$D981_GUARDS,$D981_READY_OK]" '[{"state":"EXPECTED"}]')"
t ready-ci-status-success-alone-is-green green "$(d981_rci "$(d981_ci '[]' '[{"state":"SUCCESS"}]')" '[]')"
t ready-ci-status-failure-is-red red "$(d981_g "[$D981_GUARDS,$D981_READY_OK]" '[{"state":"FAILURE"}]')"
t ready-ci-nothing-at-all "none missing" "$(d981_rci "$(d981_ci '[]')" '[]') $(d981_g '[]')"
t ready-ci-draft draft "$(d981_g "[$D981_GUARDS]" null "$D981_HEAD" true)"
t ready-ci-moved-head moved "$(d981_g "[$D981_GUARDS]" null "$D981_OLD")"
# The waiver (ceremony's ci:waived): a covered workflow that never reports
# — here ci.yml, paths-filtered — beside guards that passed.
d981_waiver() { # createdAt actor-type login -> one ci:waived LabeledEvent
  jq -cn --arg at "$1" --arg ty "$2" --arg lg "$3" '{createdAt:$at, actor:{__typename:$ty, login:$lg}, label:{name:"ci:waived"}}'
}
d981_w() { # waivers-json suites-json [labels-json] -> the grade
  D981_WAIVERS="$1" D981_LABELS="${3:-[\"ci:waived\"]}" d981_g "$2"
}
D981_W_OK="[$(d981_waiver 2026-12-01T10:05:00Z User Alice)]"
t ready-ci-a-maintainers-waiver-passes-a-missing-workflow waived "$(d981_w "$D981_W_OK" "[$D981_GUARDS]")"
t ready-ci-no-waiver-is-missing missing "$(d981_w '[]' "[$D981_GUARDS]" '[]')"
t ready-ci-a-non-maintainers-waiver-is-not-one missing "$(d981_w "[$(d981_waiver 2026-12-01T10:05:00Z User mallory)]" "[$D981_GUARDS]")"
t ready-ci-a-bots-waiver-is-not-one missing "$(d981_w "[$(d981_waiver 2026-12-01T10:05:00Z Bot alice)]" "[$D981_GUARDS]")"
t ready-ci-an-apps-waiver-is-not-one missing "$(d981_w "[$(d981_waiver 2026-12-01T10:05:00Z App alice)]" "[$D981_GUARDS]")"
t ready-ci-the-newest-application-decides missing \
  "$(d981_w "[$(d981_waiver 2026-12-01T10:05:00Z User alice),$(d981_waiver 2026-12-01T10:06:00Z User mallory)]" "[$D981_GUARDS]")"
t ready-ci-a-removed-label-waives-nothing missing "$(d981_w "$D981_W_OK" "[$D981_GUARDS]" '[]')"
t ready-ci-no-maintainers-no-waiver missing "$(D981_MAINT='' d981_w "$D981_W_OK" "[$D981_GUARDS]")"
# Newer than the head's arrival: a waiver from before a force-push to this
# head, before its commit, or before the ready moment is a waiver of
# another head — and a new head lapses it.
t ready-ci-a-label-older-than-a-force-push missing \
  "$(D981_PUSHES='[{"createdAt":"2026-12-01T10:10:00Z","afterCommit":{"oid":"'"$D981_HEAD"'"}}]' d981_w "$D981_W_OK" "[$D981_GUARDS]")"
t ready-ci-a-force-push-to-another-head-is-not-this-ones waived \
  "$(D981_PUSHES='[{"createdAt":"2026-12-01T10:10:00Z","afterCommit":{"oid":"'"$D981_OLD"'"}}]' d981_w "$D981_W_OK" "[$D981_GUARDS]")"
t ready-ci-a-new-head-lapses-the-waiver missing \
  "$(D981_COMMITTED=2026-12-01T10:20:00Z d981_w "$D981_W_OK" "[$(d981_suite checks 2026-12-01T10:20:30Z "$(d981_runs SUCCESS)")]")"
t ready-ci-a-label-before-ready missing "$(d981_w "[$(d981_waiver 2026-12-01T09:30:00Z User alice)]" "[$D981_GUARDS]")"
t ready-ci-a-label-at-the-instant-is-not-after missing "$(d981_w "[$(d981_waiver 2026-12-01T10:00:00Z User alice)]" "[$D981_GUARDS]")"
# The head's first suite bounds the waiver: one applied before any suite at
# this head is a waiver of nothing that ran; the FIRST suite is the bound,
# not a later one.
t ready-ci-a-label-before-the-first-suite missing \
  "$(d981_w "$D981_W_OK" "[$(d981_suite checks 2026-12-01T10:06:00Z "$(d981_runs SUCCESS)")]")"
t ready-ci-the-first-suite-not-the-last waived \
  "$(d981_w "$D981_W_OK" "[$(d981_suite checks 2026-12-01T10:01:00Z "$(d981_runs SUCCESS)"),$(d981_suite app:circleci 2026-12-01T10:06:00Z "$(d981_runs SUCCESS)")]")"
# It waives only missing, over an otherwise green head: never red, pending
# or notrun, and never a head where nothing ran.
t ready-ci-a-waiver-over-all-skipped notrun "$(d981_w "$D981_W_OK" "[$D981_GUARDS,$D981_READY_SKIP]")"
t ready-ci-a-waiver-over-red red "$(d981_w "$D981_W_OK" "[$D981_GUARDS,$(d981_suite lint 2026-12-01T10:00:05Z "$(d981_runs FAILURE)")]")"
t ready-ci-a-waiver-over-pending pending "$(d981_w "$D981_W_OK" "[$D981_GUARDS,$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs IN_PROGRESS)")]")"
t ready-ci-a-waiver-over-an-apps-skip notrun "$(d981_w "$D981_W_OK" "[$D981_GUARDS,$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs SKIPPED)")]")"
t ready-ci-a-waiver-with-nothing-run missing "$(d981_w "$D981_W_OK" '[]')"
t ready-ci-a-waiver-over-only-a-draft-run missing "$(d981_w "$D981_W_OK" "[$D981_DRAFT_CI]")"
t ready-ci-a-waiver-over-only-an-app missing "$(d981_w "$D981_W_OK" "[$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs SUCCESS)")]")"
t ready-ci-a-waiver-over-a-truncated-page pending "$(D981_WAIVERS="$D981_W_OK" D981_LABELS='["ci:waived"]' d981_ci "[$D981_GUARDS]" null "$D981_HEAD" false '' "$D981_READY_EVENTS" '' 150 | d981_rci "$(cat)")"
# The maintainer= line, read as ceremony's merge gate reads it.
d981_maint() { local o rc; o="$(printf '%b' "$1" | ready_ci_maintainers)"; rc=$?; printf '%s/%s' "$o" "$rc"; }
t ready-ci-maintainers-are-the-line "alice bob/0" "$(d981_maint 'panel=x\nmaintainer=Alice  bob\n')"
t ready-ci-no-maintainer-line "/0" "$(d981_maint 'panel=x\n')"
t ready-ci-a-doubled-maintainer-line-is-refused "/2" "$(d981_maint 'maintainer=alice\nmaintainer=bob\n')"
t ready-ci-a-malformed-maintainer-is-refused "/2" "$(d981_maint 'maintainer=alice b_b\n')"
t ready-ci-a-maintainer-line-must-start-the-line "/0" "$(d981_maint '# maintainer=alice\n')"
# Pinned against what the rollup alone says: head-checks.jq reads both of the
# first two shapes green — the hole the suite grading closes.
D981_SKIP_RUN='{"__typename":"CheckRun","name":"ci-shell","workflowName":"ci","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-12-01T09:01:00Z"}'
D981_GUARD_RUN='{"__typename":"CheckRun","name":"guards","workflowName":"checks","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-01T09:01:00Z"}'
D981_QUEUED_RUN='{"__typename":"CheckRun","name":"ci-shell","workflowName":"ci","status":"QUEUED","conclusion":null,"startedAt":null}'
d981_grade() { jq -cn --argjson r "$1" '[{number:9,isDraft:false,updatedAt:"T",headRefOid:"h",statusCheckRollup:$r}]' \
  | jq -r --argjson panel '[]' --arg repo o/r --arg human '' -f "$SHARED/lib/jq/head-checks.jq" | cut -f4; }
t ready-ci-the-rollup-alone-reads-green-too-early "green green" \
  "$(d981_grade "[$D981_SKIP_RUN,$D981_GUARD_RUN]") $(d981_grade "[$D981_SKIP_RUN,$D981_QUEUED_RUN,$D981_GUARD_RUN]")"
# The query pages from the newest suite and says when there are more, and
# takes each run's latest attempt, each suite's own conclusion, file and
# event, and the PR's ready moments.
t ready-ci-query-reads-the-newest-suites 1 "$(grep -c 'checkSuites(last:100){totalCount nodes{' "$SHARED/lib/ready-ci.sh")"
t ready-ci-query-reads-what-it-grades 1 "$(grep -c 'status conclusion createdAt app{slug} workflowRun{event file{path} workflow{name resourcePath}}' "$SHARED/lib/ready-ci.sh")"
t ready-ci-query-reads-the-ready-moments 1 "$(grep -c 'itemTypes:\[READY_FOR_REVIEW_EVENT, REOPENED_EVENT\]' "$SHARED/lib/ready-ci.sh")"

# Which workflows are CI, from each default-branch file's first-line category
# and `on:` key, in one GraphQL read of .github/workflows per repo per tick.
D981_WF_CALLS="$TMP/review-981-wf-calls"
# shellcheck disable=SC2317  # the stub is reached only through the library
d981_workflows() ( # payload|ERR -> has-pr-ci, the covered files, both reads' rc, the call count
  local wfx="$1"; : >"$D981_WF_CALLS"
  gh() { printf '%s\n' "$*" >>"$D981_WF_CALLS"; [ "$wfx" != ERR ] || return 1; printf '%s\n' "$wfx"; }
  local a b cov=!
  ready_ci_workflows o/r; a=$?
  ready_ci_workflows o/r; b=$?
  [ "$READY_CI_WFS" = '!' ] || cov="$(jq -c 'map(select(.covered) | .path)' <<<"$READY_CI_WFS")"
  printf '%s %s %s/%s %s' "${READY_CI_HAS_PR_CI:--}" "$cov" "$a" "$b" "$(grep -c 'HEAD:.github/workflows' "$D981_WF_CALLS")"
)
t ready-ci-crews-real-workflows 'true [".github/workflows/checks.yml",".github/workflows/ci.yml"] 0/0 1' "$(d981_workflows "$D981_WFP_CREW")"
t ready-ci-crews-ci-runs-on-ready '[".github/workflows/ci.yml",".github/workflows/housekeeping.yml"]' "$(jq -c 'map(select(.bounded) | .path)' <<<"$D981_WFS")"
# The copies above are crew's own; the live files must still read the same.
t ready-ci-the-copies-match-the-live-workflows "$D981_WFS" \
  "$(d981_wf_payload "checks.yml:$ROOT/.github/workflows/checks.yml" "ci.yml:$ROOT/.github/workflows/ci.yml" "housekeeping.yml:$ROOT/.github/workflows/housekeeping.yml" | _ready_ci_files)"
t ready-ci-housekeeping-alone-is-no-pr-ci 'false [] 0/0 1' "$(d981_workflows "$D981_WFP_NOCI")"
# shellcheck disable=SC2317  # the stub is reached only through the library
t ready-ci-the-same-read-names-the-maintainers "alice|alice" "$(
  gh() { printf '%s\n' "$D981_WFP_CREW"; }
  ready_ci_workflows m/one; a="$READY_CI_MAINTAINERS"; READY_CI_MAINTAINERS=x; ready_ci_workflows m/one; printf '%s|%s' "$a" "$READY_CI_MAINTAINERS")"
d981_wf_text() { printf '%s' "$1" >"$TMP/review-981-wf-$2.yml"; printf '%s:%s' "w$2.yml" "$TMP/review-981-wf-$2.yml"; }
d981_wf1() { d981_workflows "$(d981_wf_payload "$(d981_wf_text "$1" "$2")")"; }
t ready-ci-on-list-form "true [\".github/workflows/w1.yml\"] 0/0 1" "$(d981_wf1 $'on: [push, pull_request]\n' 1)"
t ready-ci-on-block-list-form "true [\".github/workflows/w2.yml\"] 0/0 1" "$(d981_wf1 $'on:\n- pull_request\n- issues\n' 2)"
t ready-ci-on-map-form "true [\".github/workflows/w3.yml\"] 0/0 1" "$(d981_wf1 $'name: "a # b"\n\'on\':\n  pull_request:\n    types: [opened]\n' 3)"
t ready-ci-on-flow-map-form "true [\".github/workflows/w4.yml\"] 0/0 1" "$(d981_wf1 $'name: >-\n  folded\n  name\non: {pull_request: {branches: [main]}}\n' 4)"
t ready-ci-on-scalar-form "true [\".github/workflows/w5.yml\"] 0/0 1" "$(d981_wf1 $'name: |\n  block\non: pull_request\n' 5)"
# Only pull-request triggers make PR CI (F7): a push-only workflow is not.
t ready-ci-push-only-is-not-pr-ci 'false [] 0/0 1' "$(d981_wf1 $'on:\n  push:\n    branches: [main]\n' 6)"
# Only the `on:` key: a step reading the PR's number, a commented-out trigger
# and a job named pull_request name no trigger.
t ready-ci-a-step-is-not-a-trigger 'false [] 0/0 1' "$(d981_wf1 $'on:\n  issues:\n  # pull_request:\njobs:\n  pull_request:\n    if: github.event.pull_request.number\n    steps:\n      - run: echo ${{ github.event.pull_request.number }}\n' 7)"
# pull_request_target covers unless its types reach no PR head (L5): a
# labeler on `opened` alone never runs on a ready moment.
t ready-ci-pull-request-target-is-pr-ci "true [\".github/workflows/w8.yml\"] 0/0 1" "$(d981_wf1 $'on:\n  pull_request_target:\n    types: [opened, synchronize]\n' 8)"
t ready-ci-a-labeler-on-opened-is-not-pr-ci 'false [] 0/0 1' "$(d981_wf1 $'on:\n  pull_request_target:\n    types: [opened]\n' 81)"
t ready-ci-pull-request-target-types-as-a-list "true [\".github/workflows/w82.yml\"] 0/0 1" "$(d981_wf1 $'on:\n  pull_request_target:\n    types:\n      - labeled\n      - reopened\n' 82)"
t ready-ci-pull-request-target-untyped-covers "true [\".github/workflows/w83.yml\"] 0/0 1" "$(d981_wf1 $'on: [pull_request_target]\n' 83)"
# The category is the first line's: housekeeping, release, build and deploy
# are never CI; a category line further down is no category.
t ready-ci-housekeeping-by-its-category-line 'false [] 0/0 1' "$(d981_wf1 $'# category: housekeeping\nname: bookkeeping\non: [pull_request]\n' 9)"
t ready-ci-release-build-deploy-are-not-ci 'false [] 0/0 1' "$(d981_workflows "$(d981_wf_payload \
  "$(d981_wf_text $'# category: release\non: [pull_request]\n' 10)" "$(d981_wf_text $'\n# category: build\non: [pull_request]\n' 11)" \
  "$(d981_wf_text $'# category: deploy\non: [pull_request]\n' 12)")")"
t ready-ci-the-category-is-the-first-line "true [\".github/workflows/w13.yml\"] 0/0 1" "$(d981_wf1 $'# hello\n# category: housekeeping\non: [pull_request]\n' 13)"
t ready-ci-no-workflows-dir-is-no-pr-ci 'false [] 0/0 1' "$(d981_workflows '{"data":{"repository":{"object":null}}}')"
# A failed read is cached too: one read per tick, and every PR of that repo
# holds on it.
t ready-ci-a-failed-read-is-cached '- ! 1/1 1' "$(d981_workflows ERR)"
# The `on:` key read as ceremony's merge gate reads it (L4): each file's
# cover (yes | no | unknown) and whether a ready moment starts a run of it.
d981_cover() { d981_wf_payload "$(d981_wf_text "$1" "$2")" | _ready_ci_files | jq -r '.[0] | "\(.cover)/\(.bounded)"'; }
t ready-ci-a-block-scalar-on-is-unknown unknown/false "$(d981_cover $'on: >-\n  pull_request\n' 20)"
t ready-ci-an-alias-on-is-unknown unknown/false "$(d981_cover $'x: &t [push]\non: *t\n' 21)"
t ready-ci-an-unbalanced-flow-is-unknown unknown/false "$(d981_cover $'on: [push, pull_request\n' 22)"
t ready-ci-a-flow-map-reads-as-the-block-form "yes/true no/false" \
  "$(d981_cover $'on: {pull_request: {types: [opened]}, push: {}}\n' 23) $(d981_cover $'on: {push: {branches: [pull_request]}}\n' 24)"
t ready-ci-a-block-map-with-ready-types "yes/true yes/false" \
  "$(d981_cover $'on:\n  pull_request:\n    types: [opened, ready_for_review]\n' 25) $(d981_cover $'on:\n  pull_request:\n    types: [opened]\n' 26)"
# Trigger names only as keys under `on:`: a branch, path or tag named
# pull_request is not one; `#` inside a value is not a comment.
t ready-ci-a-branch-named-pull-request-is-not-a-trigger no/false \
  "$(d981_cover $'on:\n  push:\n    branches:\n      - pull_request\n    paths: [\'pull_request/**\']\n' 27)"
t ready-ci-a-hash-inside-a-value-is-not-a-comment "yes/false no/false" \
  "$(d981_cover $'on:\n  pull_request:\n    branches: [a#b]\n' 28) $(d981_cover $'on:\n  push:\n#  pull_request:\n' 29)"
t ready-ci-a-quoted-hash-is-not-a-comment no/false "$(d981_cover $'on:\n  push:\n    branches: ["x #"]\n  issues:\n' 30)"
# An unknown workflow holds the head however green the rest is.
t ready-ci-an-unknown-on-holds-the-head pending \
  "$(d981_rci "$(d981_ci "[$D981_GUARDS,$D981_READY_OK]")" "$(d981_wf_payload "checks.yml:$D981_REAL/checks.yml" "ci.yml:$D981_REAL/ci.yml" "$(d981_wf_text $'on: *t\n' 31)" | _ready_ci_files)")"
# The directory's entries: .yml and .yaml files are workflows; anything else
# is not read at all (a README naming pull_request covers nothing); a file
# whose text did not come back is unknown.
t ready-ci-a-yaml-file-is-a-workflow 'true [".github/workflows/w32.yaml"] 0/0 1' \
  "$(d981_workflows "$(d981_wf_payload "w32.yaml:$(d981_wf_text $'on: [pull_request]\n' 32 | cut -d: -f2)")")"
t ready-ci-other-entries-are-not-workflows 'false [] 0/0 1 0' \
  "$(d981_workflows "$(d981_wf_payload "README.md:$(d981_wf_text $'on: [pull_request]\n' 33 | cut -d: -f2)" "lib:$(d981_wf_text '' 34 | cut -d: -f2)")") $(d981_wf_payload "README.md:$(d981_wf_text $'on: [pull_request]\n' 33 | cut -d: -f2)" | _ready_ci_files | jq length)"
t ready-ci-an-unread-file-is-unknown unknown/true \
  "$(jq -c '.data.repository.object.entries[0].object = null' <<<"$(d981_wf_payload "$(d981_wf_text $'on: [pull_request]\n' 35)")" | _ready_ci_files | jq -r '.[0] | "\(.cover)/\(.bounded)"')"
# Ceremony's settled reading: a byte-order mark is dropped, `true:` is
# `on:` (YAML 1.1), a trailing comment after a trigger is no part of it, an
# `on:` that is not top-level is no trigger, and a merge key is unknown.
t ready-ci-a-bom-is-dropped yes/false "$(d981_cover $'\xef\xbb\xbfon: [pull_request]\n' 40)"
t ready-ci-true-reads-as-on yes/false "$(d981_cover $'true:\n  pull_request:\n' 41)"
t ready-ci-a-trailing-comment-after-a-trigger "yes/false yes/false" \
  "$(d981_cover $'on: pull_request # ready_for_review\n' 42) $(d981_cover $'on:\n  pull_request: # types: [ready_for_review]\n' 49)"
t ready-ci-a-nested-on-is-no-trigger no/false "$(d981_cover $'jobs:\n  a:\n    on: [pull_request]\non: [push]\n' 43)"
t ready-ci-a-merge-key-is-unknown unknown/false "$(d981_cover $'on:\n  <<: *x\n' 44)"
# pull_request_target types: same-indent `- items` are read; a multi-line
# flow or an alias is unread, and unread types cover.
t ready-ci-target-types-at-the-same-indent "no yes" \
  "$(d981_cover $'on:\n  pull_request_target:\n    types:\n    - opened\n' 45 | cut -d/ -f1) $(d981_cover $'on:\n  pull_request_target:\n    types:\n    - synchronize\n' 46 | cut -d/ -f1)"
t ready-ci-unread-target-types-cover "yes yes" \
  "$(d981_cover $'on:\n  pull_request_target:\n    types: [opened,\n      labeled]\n' 47 | cut -d/ -f1) $(d981_cover $'on:\n  pull_request_target:\n    types: *t\n' 48 | cut -d/ -f1)"
# Ceremony#659 round 5's types reading: same-indent items with a comment
# between, a quoted `types` key and a one-line {types: ...} value are read;
# `types: []` is the default; an alias is unread (pull_request: bounded
# unknown, graded as bounded; pull_request_target: covered).
t ready-ci-types-read-as-ceremony-reads-them "no/false no/false no/false yes/false yes/false yes/true" \
  "$(d981_cover $'on:\n  pull_request_target:\n    types:\n    - opened\n    # note\n    - labeled\n' 50) $(d981_cover $'on:\n  pull_request_target:\n    "types": [opened]\n' 51) $(d981_cover $'on:\n  pull_request_target: {types: [opened]}\n' 52) $(d981_cover $'on:\n  pull_request:\n    types: []\n' 53) $(d981_cover $'on:\n  pull_request_target:\n    types: []\n' 54) $(d981_cover $'on:\n  pull_request:\n    types: *t\n' 55)"
t ready-ci-an-explicit-key-is-unknown unknown/false "$(d981_cover $'? on\n: [pull_request]\n' 56)"
t ready-ci-a-bom-before-the-category deploy "$(d981_wf_payload "$(d981_wf_text $'\xef\xbb\xbf# category: deploy\non: [pull_request]\n' 57)" | _ready_ci_files | jq -r '.[0].category')"
# A labeler on opened is not covered, but its red still turns the head red.
t ready-ci-an-uncovered-labelers-red-is-red red \
  "$(d981_rci "$(d981_ci "[$D981_GUARDS,$D981_READY_OK,$(d981_suite labeler 2026-12-01T10:00:05Z "$(d981_runs FAILURE)" COMPLETED FAILURE)]")" "$(jq -c '. + [{path:".github/workflows/labeler.yml",category:"",cover:"no",bounded:false,covered:false}]' <<<"$D981_WFS")")"
# A tree that cannot be read holds (a failed read); no directory is no PR CI.
t ready-ci-an-unreadable-tree-holds '- ! 1/1 1' "$(d981_workflows '{"data":{"repository":{"object":{}}}}')"

# The gate over its reads: the pickup snapshot (D981_SNAP), the workflows
# (D981_WFP) and the head's suites (D981_CIP); ERR fails that read.
d981_snap() { # draft head — the rollup is the evidence handed to the session
  jq -cn --argjson d "$1" --arg h "$2" \
    '{number:9,isDraft:$d,reviewRequests:[],updatedAt:"T",headRefOid:$h,statusCheckRollup:[
      {__typename:"CheckRun",name:"ci-shell",workflowName:"ci",status:"COMPLETED",conclusion:"SUCCESS",startedAt:"2026-12-01T10:00:10Z"}]}'
}
D981_CI_GREEN="$(d981_ci "[$D981_DRAFT_CI,$D981_GUARDS,$D981_HK,$D981_READY_OK]")"
D981_CI_JUST="$(d981_ci "[$D981_DRAFT_CI,$D981_GUARDS,$D981_HK]")"
D981_CI_QUEUED="$(d981_ci "[$D981_DRAFT_CI,$D981_GUARDS,$D981_READY_Q]")"
D981_CI_RED="$(d981_ci "[$D981_DRAFT_CI,$D981_GUARDS,$D981_READY_RED]")"
D981_CI_NOTRUN="$(d981_ci "[$D981_DRAFT_CI,$D981_GUARDS,$D981_READY_SKIP]")"
D981_CI_NONE="$(d981_ci "[$D981_HK]")"
# shellcheck disable=SC2317  # the stub is reached only through the library
d981_gh() { # the gate's reads; the duty_review fixture adds its own first
  case "$1 $2" in
    "pr view") [ "$D981_SNAP" != ERR ] || return 1; printf '%s\n' "$D981_SNAP" ;;
    "api graphql")
      if [[ "$*" == *'HEAD:.github/workflows'* ]]; then
        [ "${D981_WFP:-}" != ERR ] || return 1; printf '%s\n' "${D981_WFP:-$D981_WFP_CREW}"
      else
        [ "$D981_CIP" != ERR ] || return 1; printf '%s\n' "$D981_CIP"
      fi ;;
    *) return 3 ;;
  esac
}
# shellcheck disable=SC2317  # the stubs are reached only through the library
d981_pickup() ( # snapshot|ERR ci-payload|ERR [workflows-payload|ERR] [now-offset] [head] [pr] -> state
  D981_SNAP="$1" D981_CIP="$2" D981_WFP="${3:-}"
  READY_CI_NOW=$((D981_T0 + ${4:-0}))
  gh() { d981_gh "$@"; }
  log() { printf 'LOG %s\n' "$*" >>"$TMP/review-981-log"; }
  _review_pickup_state fx/repo "${6:-9}" "${5:-$D981_HEAD}"
  printf '%s' "$REVIEW_PICKUP_STATE"
)
d981_fresh() { rm -f "$READY_CI_STATE_DIR/.ready-ci-seen" "$READY_CI_STATE_DIR/.tick-held-ci" "$READY_CI_STATE_DIR/.ci-alerts"; : >"$TMP/review-981-log"; }
d981_busy() { [ -e "$READY_CI_STATE_DIR/.tick-held-ci" ] && echo busy || echo idle; }
d981_alerts() { grep -c "^$1" "$READY_CI_STATE_DIR/.ci-alerts" 2>/dev/null; }
D981_SN="$(d981_snap false "$D981_HEAD")"
d981_fresh
t review-981-pickup-green green "$(d981_pickup "$D981_SN" "$D981_CI_GREEN")"
t review-981-pickup-just-readied-is-missing missing "$(d981_pickup "$D981_SN" "$D981_CI_JUST")"
t review-981-pickup-queued-run-holds pending "$(d981_pickup "$D981_SN" "$D981_CI_QUEUED")"
t review-981-pickup-red red "$(d981_pickup "$D981_SN" "$D981_CI_RED")"
t review-981-pickup-not-run notrun "$(d981_pickup "$D981_SN" "$D981_CI_NOTRUN")"
t review-981-pickup-draft draft "$(d981_pickup "$(d981_snap true "$D981_HEAD")" "$D981_CI_GREEN")"
t review-981-pickup-draft-by-the-signal draft "$(d981_pickup "$D981_SN" "$(d981_ci "[$D981_READY_OK]" null "$D981_HEAD" true)")"
t review-981-pickup-moved moved "$(d981_pickup "$(d981_snap false "$D981_OLD")" "$D981_CI_GREEN")"
t review-981-pickup-moved-by-the-signal moved "$(d981_pickup "$D981_SN" "$(d981_ci "[$D981_READY_OK]" null "$D981_OLD")")"
t review-981-pickup-snapshot-failed unknown "$(d981_pickup ERR "$D981_CI_GREEN")"
t review-981-pickup-ci-read-failed unknown "$(d981_pickup "$D981_SN" ERR)"
t review-981-pickup-workflow-read-failed unknown "$(d981_pickup "$D981_SN" "$D981_CI_GREEN" ERR)"
# A waiver passes the pickup, holds nothing, and is said.
d981_fresh
t review-981-pickup-waived "waived idle 1" \
  "$(D981_WAIVERS="[$(d981_waiver 2026-12-01T10:05:00Z User alice)]" D981_LABELS='["ci:waived"]' d981_pickup "$D981_SN" "$(D981_WAIVERS="[$(d981_waiver 2026-12-01T10:05:00Z User alice)]" D981_LABELS='["ci:waived"]' d981_ci "[$D981_GUARDS]")") $(d981_busy) $(grep -c "a maintainer's ci:waived label waives it" "$TMP/review-981-log")"
# A hold that waits on CI marks the tick busy; a red one does not.
d981_held() { d981_fresh; d981_pickup "$D981_SN" "$1" >/dev/null; d981_busy; }
t review-981-a-ci-wait-is-a-busy-tick "busy busy busy idle" \
  "$(d981_held "$D981_CI_QUEUED") $(d981_held "$D981_CI_JUST") $(d981_held "$D981_CI_NOTRUN") $(d981_held "$D981_CI_RED")"
# F2: in a repository WITH PR CI, notrun and missing never expire: no grace
# turns them into "no CI". They hold, and the hold cap raises them.
d981_fresh
d981_pickup "$D981_SN" "$D981_CI_NOTRUN" >/dev/null
t review-981-not-run-never-expires "notrun notrun" "$(d981_pickup "$D981_SN" "$D981_CI_NOTRUN" '' 900) $(d981_pickup "$D981_SN" "$D981_CI_NOTRUN" '' 7200)"
rm -f "$READY_CI_STATE_DIR/.tick-held-ci"
t review-981-not-run-is-capped notrun:idle "$(d981_pickup "$D981_SN" "$D981_CI_NOTRUN" '' 14400):$(d981_busy)"
t review-981-not-run-is-raised 1 "$(grep -c "^stuck fx/repo#9 $D981_HEAD notrun " "$READY_CI_STATE_DIR/.ci-alerts")"
d981_fresh
d981_pickup "$D981_SN" "$D981_CI_JUST" >/dev/null
t review-981-missing-never-expires missing "$(d981_pickup "$D981_SN" "$D981_CI_JUST" '' 900)"
rm -f "$READY_CI_STATE_DIR/.tick-held-ci"
t review-981-missing-is-capped missing:idle:1 \
  "$(d981_pickup "$D981_SN" "$D981_CI_JUST" '' 14400):$(d981_busy):$(grep -c "^stuck fx/repo#9 $D981_HEAD missing " "$READY_CI_STATE_DIR/.ci-alerts")"
t review-981-neither-says-no-ci "0 0" "$(grep -c 'no CI ran' "$TMP/review-981-log") $(d981_alerts no-ci)"
# A repository with no PR CI at all: "no CI" only after the grace, from when
# the box first saw the head ready — at the boundary exactly, not a second
# before — and it is logged. Never the rollup's word: none, not green.
d981_fresh
t review-981-no-ci-first-seen-awaits awaiting "$(d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI")"
t review-981-no-ci-a-second-before-the-grace awaiting "$(d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI" 899)"
t review-981-no-ci-at-the-grace none "$(d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI" 900)"
t review-981-no-ci-is-said 1 \
  "$(grep -c "no CI ran for head ${D981_HEAD:0:12} after 900s; treating it as no CI" "$TMP/review-981-log")"
t review-981-first-seen-is-per-pr-and-head 1 \
  "$(grep -c "^fx/repo#9 $D981_HEAD $D981_T0 none $D981_T0 $((D981_T0 + 900))\$" "$READY_CI_STATE_DIR/.ready-ci-seen")"
t review-981-a-new-head-starts-over awaiting \
  "$(d981_pickup "$(d981_snap false "$D981_OLD")" "$(d981_ci "[$D981_HK]" null "$D981_OLD")" "$D981_WFP_NOCI" 1000 "$D981_OLD")"
# F3: the reviewer's grace runs from the later of its first sight of the
# head ready and the review request.
D981_RQ_OLD=2026-12-01T09:40:00Z   # 1200 s before T0
D981_RQ_NEW=2026-12-01T10:10:00Z   # 600 s after T0
d981_rq() { d981_pickup "$D981_SN" "$(d981_ci "[$D981_HK]" null "$D981_HEAD" false "$1")" "$D981_WFP_NOCI" "$2"; }
d981_fresh
t review-981-an-old-request-does-not-end-the-grace "awaiting none" "$(d981_rq "$D981_RQ_OLD" 0) $(d981_rq "$D981_RQ_OLD" 900)"
d981_fresh
t review-981-a-later-request-restarts-it "awaiting awaiting none" \
  "$(d981_rq "$D981_RQ_NEW" 0) $(d981_rq "$D981_RQ_NEW" 900) $(d981_rq "$D981_RQ_NEW" 1500)"
# The operator's warning: a repository with no PR CI is raised for a person,
# once per repository however many PRs, and lifted once it has PR CI.
d981_fresh
d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI" >/dev/null
d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI" 900 >/dev/null
t review-981-no-pr-ci-is-raised 1 "$(d981_alerts 'no-ci fx/repo ')"
t review-981-no-pr-ci-is-said 1 "$(grep -c 'fx/repo: has no PR CI workflow at all (ceremony workflows missing?)' "$TMP/review-981-log")"
d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI" 5 "$D981_HEAD" 10 >/dev/null
d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI" 905 "$D981_HEAD" 10 >/dev/null
t review-981-no-pr-ci-deduplicated 1 "$(d981_alerts 'no-ci fx/repo ')"
d981_pickup "$D981_SN" "$D981_CI_GREEN" >/dev/null
t review-981-pr-ci-lifts-the-warning 0 "$(d981_alerts 'no-ci fx/repo ')"
# F7: third-party CI in a repository with no PR CI workflow is CI: its run
# is graded, and the repository is not raised.
d981_fresh
d981_pickup "$D981_SN" "$(d981_ci "[$D981_HK,$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs IN_PROGRESS)")]")" "$D981_WFP_NOCI" >/dev/null
t review-981-third-party-only-is-graded "pending green 0" \
  "$(d981_pickup "$D981_SN" "$(d981_ci "[$D981_HK,$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs IN_PROGRESS)")]")" "$D981_WFP_NOCI" 900) $(d981_pickup "$D981_SN" "$(d981_ci "[$D981_HK,$(d981_suite app:circleci 2026-12-01T10:01:00Z "$(d981_runs SUCCESS)")]")" "$D981_WFP_NOCI" 1000) $(d981_alerts no-ci)"
# Draft time is never grace: the line goes when the head is seen as a draft,
# and the ready head waits its own grace.
d981_fresh
d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI" >/dev/null
d981_pickup "$D981_SN" "$(d981_ci "[$D981_HK]" null "$D981_HEAD" true)" "$D981_WFP_NOCI" 3600 >/dev/null
t review-981-draft-forgets-the-head 0 "$(grep -c '^fx/repo#9 ' "$READY_CI_STATE_DIR/.ready-ci-seen")"
t review-981-draft-time-is-not-grace awaiting "$(d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI" 7200)"
t review-981-the-ready-head-then-waits-its-own-grace none "$(d981_pickup "$D981_SN" "$D981_CI_NONE" "$D981_WFP_NOCI" 8100)"
# The hold cap (operator, READY_CI_HOLD_HOURS, 4 by default): CI pending on
# one PR+head for that long stops keeping the box awake, is raised once, and
# the request stays held. A changed word or head re-arms it.
d981_fresh
d981_cap() { rm -f "$READY_CI_STATE_DIR/.tick-held-ci"; printf '%s:%s' "$(d981_pickup "$(d981_snap false "${3:-$D981_HEAD}")" "$1" '' "$2" "${3:-$D981_HEAD}")" "$(d981_busy)"; }
t review-981-cap-holds-and-keeps-awake pending:busy "$(d981_cap "$D981_CI_QUEUED" 0)"
t review-981-cap-a-second-before pending:busy "$(d981_cap "$D981_CI_QUEUED" 14399)"
t review-981-cap-at-four-hours-lets-it-stop pending:idle "$(d981_cap "$D981_CI_QUEUED" 14400)"
t review-981-cap-raised-for-a-person 1 "$(grep -c "^stuck fx/repo#9 $D981_HEAD pending $D981_T0 " "$READY_CI_STATE_DIR/.ci-alerts")"
t review-981-cap-said-once 1 "$(d981_cap "$D981_CI_QUEUED" 18000 >/dev/null; grep -c 'fx/repo#9: CI at .* has been pending for 4h' "$TMP/review-981-log")"
t review-981-cap-raised-once 1 "$(d981_alerts 'stuck fx/repo#9 ')"
# CI's word changes (it went red, then ran again): re-armed, and lifted.
d981_cap "$D981_CI_RED" 18100 >/dev/null
t review-981-cap-a-new-word-lifts-the-alert 0 "$(d981_alerts stuck)"
t review-981-cap-and-re-arms pending:busy "$(d981_cap "$D981_CI_QUEUED" 18200)"
# A new head re-arms it.
d981_cap "$D981_CI_QUEUED" $((18200 + 14400)) >/dev/null
t review-981-cap-a-new-head-re-arms pending:busy "$(d981_cap "$(d981_ci "[$D981_READY_Q]" null "$D981_OLD")" $((18200 + 14401)) "$D981_OLD")"
# It is configurable.
d981_fresh
t review-981-cap-configurable pending:idle "$(READY_CI_HOLD_HOURS=1 d981_cap "$D981_CI_QUEUED" 0 >/dev/null; READY_CI_HOLD_HOURS=1 d981_cap "$D981_CI_QUEUED" 3600)"
# F1: two PRs capped at once, over three ticks: both stay raised, each said
# once — a signal's own pruning must not drop a live stuck line.
d981_fresh
for d981_at in 0 14400 14460 14520; do
  d981_pickup "$D981_SN" "$D981_CI_QUEUED" '' "$d981_at" >/dev/null
  d981_pickup "$D981_SN" "$D981_CI_QUEUED" '' "$d981_at" "$D981_HEAD" 10 >/dev/null
done
t review-981-two-capped-prs-stay-raised "1 1" "$(d981_alerts 'stuck fx/repo#9 ') $(d981_alerts 'stuck fx/repo#10 ')"
t review-981-two-capped-prs-said-once-each "1 1" \
  "$(grep -c 'fx/repo#9: CI at .* has been pending' "$TMP/review-981-log") $(grep -c 'fx/repo#10: CI at .* has been pending' "$TMP/review-981-log")"
# F8: every signal ages the lines — an alert no tick has refreshed for a
# day, a first-seen line untouched for a week — whatever it reads.
d981_fresh
printf 'no-ci gone/repo %s\nno-ci live/repo %s\nstuck gone/repo#1 %s pending 1 %s\n' \
  "$((D981_T0 - 86400))" "$((D981_T0 - 60))" "$D981_OLD" "$((D981_T0 - 86400))" >"$READY_CI_STATE_DIR/.ci-alerts"
printf 'gone/repo#1 %s 1 green 1 %s\nlive/repo#1 %s 1 green 1 %s\n' \
  "$D981_OLD" "$((D981_T0 - 604800))" "$D981_OLD" "$((D981_T0 - 600000))" >"$READY_CI_STATE_DIR/.ready-ci-seen"
d981_pickup "$D981_SN" "$D981_CI_GREEN" >/dev/null
t review-981-every-signal-ages-the-lines "no-ci live/repo stuck=0 live/repo#1,fx/repo#9" \
  "$(awk '{print $1, $2}' "$READY_CI_STATE_DIR/.ci-alerts" | tr '\n' ' ' | sed 's/ $//') stuck=$(grep -c '^stuck' "$READY_CI_STATE_DIR/.ci-alerts") $(awk '{print $1}' "$READY_CI_STATE_DIR/.ready-ci-seen" | paste -sd,)"
# The state cannot be written: said once, and kept in memory for the tick,
# so the grace still runs within it.
# shellcheck disable=SC2317  # the stubs are reached only through the library
d981_ro() (
  # shellcheck disable=SC2030  # this tick's state dir is the subshell's own
  local READY_CI_STATE_DIR="$TMP/review-981-nowhere/x"
  D981_SNAP="$D981_SN" D981_CIP="$D981_CI_NONE" D981_WFP="$D981_WFP_NOCI"
  gh() { d981_gh "$@"; }; log() { printf 'LOG %s\n' "$*" >>"$TMP/review-981-log"; }
  READY_CI_NOW="$D981_T0"; _review_pickup_state fx/repo 9 "$D981_HEAD"; local a="$REVIEW_PICKUP_STATE"
  READY_CI_NOW=$((D981_T0 + 900)); _review_pickup_state fx/repo 9 "$D981_HEAD"
  printf '%s %s' "$a" "$REVIEW_PICKUP_STATE"
)
: >"$TMP/review-981-log"
t review-981-unwritable-state-keeps-the-tick "awaiting none" "$(d981_ro 2>"$TMP/review-981-err")"
t review-981-unwritable-state-is-said-once 1 "$(grep -c 'ready-ci: could not record CI state' "$TMP/review-981-log")"
t review-981-unwritable-state-is-quiet 0 "$(wc -c <"$TMP/review-981-err")"

# shellcheck disable=SC2317  # the stubs are reached only through the library
d981_drive() ( # snapshot|ERR ci-payload|ERR [my-standing-verdict] — one duty_review tick over PR 9
  D981_SNAP="$1" D981_CIP="$2"
  local mine="${3:--}"
  # shellcheck disable=SC2030  # fixture globals are intentionally isolated
  local DUTY_DIR="$D981" WORK_DIR="$D981/work" TREES_DIR="$D981/trees"
  local LOG_DIR="$D981/logs" CONF_DIR="$D981/conf" PROMPTS_DIR="$SHARED/prompts"
  local BIN_DIR="$D981/bin" REPOS_FILE="$D981/repos.txt"
  local ME=fixture-reviewer MARK_REVIEWING='reviewing head'
  local TIMEOUT_REVIEW=30 AUTO_APPROVE_REREQUEST=1 LABEL_ADDRESSING=state:addressing
  READY_CI_NOW="$D981_T0"
  # shellcheck disable=SC2031  # the suite's own state dir, not d981_ro's
  rm -f "$READY_CI_STATE_DIR/.ready-ci-seen"
  rm -rf "$D981"; mkdir -p "$D981/bin" "$D981/work" "$D981/trees"
  printf 'fx/repo\n' >"$REPOS_FILE"
  : >"$D981/calls"
  # A stale suppression report: a complete sweep clears it, a partial one keeps it.
  printf 'fx/repo#1 T\n' >"$D981/.suppressed-review"
  # submit-verdict.sh is how an auto-approve lands; this one only records.
  printf '#!/usr/bin/env bash\nprintf "SUBMIT %%s\\n" "$*" >>"%s/calls"\n' "$D981" >"$D981/bin/submit-verdict.sh"
  chmod +x "$D981/bin/submit-verdict.sh"
  gh() {
    printf '%s\n' "$*" >>"$D981/calls"
    if [ "$1" = api ] && [[ "$2" == repos/fx/repo/pulls\?* ]]; then
      jq -cn --arg me "$ME" '[{draft:false, requested_reviewers:[{login:$me}],
        created_at:"2026-12-01T06:00:00Z", updated_at:"2026-12-01T07:00:00Z",
        number:9, user:{login:"author"}}]'
      return 0
    fi
    if [ "$1" = api ] && [ "$2" = repos/fx/repo/pulls/9 ]; then printf '%s\n' "$D981_HEAD"; return 0; fi
    if [ "$1" = search ]; then return 0; fi
    if [ "$1" = api ] && [ "$2" = graphql ] && [[ "$*" == *'reviews(author:'* ]]; then
      if [ "$mine" = APPROVED ]; then
        printf '%s %s 2026-12-01T06:10:00Z APPROVED 2026-12-01T06:30:00Z\n' "$D981_HEAD" "$D981_HEAD"
      else
        printf '%s - - - 2026-12-01T06:30:00Z\n' "$D981_HEAD"
      fi
      return 0
    fi
    d981_gh "$@"
  }
  ensure_checkout() { mkdir -p "$2/.git"; }
  _review_detached_run_blocks_dispatch() { return 1; }
  review_park_prune_inactive() { :; }
  review_park_inspect() { REVIEW_PARK_STATE=none REVIEW_PARK_RESULTS="" REVIEW_PARK_REASON="" REVIEW_PARK_DIGESTS=""; }
  review_park_capture() { REVIEW_PARK_CAPTURE_INVALID=0; REVIEW_PARK_CAPTURED=""; }
  review_cleanup_mutation_copies() { :; }
  review_reclaim_done_checkouts() { :; }
  _mark_addressing() { :; }
  run_session() { printf 'SESSION %s %s\n' "$1" "$2" >>"$D981/calls"; printf '%s' "$5" >"$D981/prompt"; RUN_SESSION_RC=0; RUN_SESSION_LOG=""; }
  log() { :; }
  warn() { :; }
  duty_review
)
d981_outcome() { # what one tick did (session | approve | held), and whether the sweep stayed complete
  local did=held
  if grep -q '^SESSION review fx/repo$' "$D981/calls"; then did=session
  elif grep -q '^SUBMIT ' "$D981/calls"; then did=approve; fi
  printf '%s/%s' "$did" "$([ -s "$D981/.seen-review" ] && echo ledgered || echo owed)"
}
d981_sweep() { [ -e "$D981/.suppressed-review" ] && echo partial || echo complete; }
d981_drive "$(d981_snap false "$D981_HEAD")" "$D981_CI_GREEN"
# The fixture lands no verdict, so #671's bound leaves the green session owed.
t review-981-green-ready-head-is-reviewed session/owed "$(d981_outcome)"
t review-981-evidence-reuses-the-gate-snapshot 1 "$(grep -c '^pr view 9 ' "$D981/calls")"
t review-981-evidence-reaches-the-prompt 1 "$(grep -c 'fx/repo#9: checks at ' "$D981/prompt")"
d981_drive "$(d981_snap false "$D981_HEAD")" "$D981_CI_RED"
t review-981-red-head-is-held held/owed "$(d981_outcome)"
t review-981-held-sweep-is-complete complete "$(d981_sweep)"
d981_drive "$(d981_snap false "$D981_HEAD")" "$D981_CI_QUEUED"
t review-981-pending-head-is-held held/owed "$(d981_outcome)"
d981_drive "$(d981_snap false "$D981_HEAD")" "$D981_CI_JUST"
t review-981-just-readied-head-is-held held/owed "$(d981_outcome)"
# A maintainer's waiver over the workflow that never reported: reviewed.
d981_drive "$(d981_snap false "$D981_HEAD")" "$(D981_WAIVERS="[$(d981_waiver 2026-12-01T10:05:00Z User alice)]" D981_LABELS='["ci:waived"]' d981_ci "[$D981_GUARDS]")"
t review-981-a-waived-head-is-reviewed session/owed "$(d981_outcome)"
d981_drive "$(d981_snap true "$D981_HEAD")" "$D981_CI_GREEN"
t review-981-draft-is-held held/owed "$(d981_outcome)"
d981_drive "$(d981_snap false "$D981_OLD")" "$D981_CI_GREEN"
t review-981-moved-head-is-held held/owed "$(d981_outcome)"
d981_drive ERR "$D981_CI_GREEN"
t review-981-lookup-failure-is-held held/owed "$(d981_outcome)"
t review-981-lookup-failure-marks-the-sweep-partial partial "$(d981_sweep)"
# The auto-approve is a review too: a re-request over my standing approval at
# an unchanged head is answered only once CI has run and passed there.
d981_drive "$(d981_snap false "$D981_HEAD")" "$D981_CI_QUEUED" APPROVED
t review-981-no-auto-approve-while-ci-runs held/owed "$(d981_outcome)"
d981_drive "$(d981_snap false "$D981_HEAD")" "$D981_CI_GREEN" APPROVED
t review-981-auto-approve-on-green approve/owed "$(d981_outcome)"
# The reviewer is told the same rule the gate enforces, and to stay silent on
# a PR that went back to draft or red under it.
D981_PROMPT="$(PROMPTS_DIR="$SHARED/prompts" render_prompt review.txt ME=r REPO=o/r PRS=9)"
t review-981-prompt-ready-green-only 1 "$(grep -c 'A review is owed only on a READY PR whose CI has run at the current head and passed (#981)' <<<"$D981_PROMPT")"
t review-981-prompt-silent-on-draft-or-red 1 "$(grep -c 'review nothing on it: do not announce, do not submit, and do not comment' <<<"$D981_PROMPT")"
t review-981-prompt-changes-requested-goes-to-draft 1 "$(grep -c 'A changes-requested verdict returns the PR to draft for its author to fix' <<<"$D981_PROMPT")"

# #671: a successful model process is not a durable terminal action. The
# postcondition is an exact-head opinionated review by this identity or a
# recognized park; everything else remains owed, with local spending bounded
# to three attempts per PR/head.
D671_HEAD_A="eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
D671_HEAD_B="ffffffffffffffffffffffffffffffffffffffff"

d671_verdict_result() ( # payload-kind expected-head
  local kind="$1" expected="$2" ME=fixture-reviewer
  gh() {
    case "$kind" in
      approve) jq -cn --arg h "$D671_HEAD_A" '{data:{repository:{pullRequest:{reviews:{nodes:[{commit:{oid:$h},state:"APPROVED"}]}}}}}' ;;
      changes) jq -cn --arg h "$D671_HEAD_A" '{data:{repository:{pullRequest:{reviews:{nodes:[{commit:{oid:$h},state:"CHANGES_REQUESTED"}]}}}}}' ;;
      dismissed) jq -cn --arg h "$D671_HEAD_A" '{data:{repository:{pullRequest:{reviews:{nodes:[{commit:{oid:$h},state:"DISMISSED"}]}}}}}' ;;
      latest-dismissed)
        # Model GitHub's server-side states filter before last:1: excluding
        # DISMISSED exposes the older approval; including it returns the newer
        # dismissal, which the positive postcondition must reject.
        if [[ "$*" == *'states:[APPROVED,CHANGES_REQUESTED,DISMISSED]'* ]]; then
          jq -cn --arg h "$D671_HEAD_A" '{data:{repository:{pullRequest:{reviews:{nodes:[{commit:{oid:$h},state:"DISMISSED"}]}}}}}'
        else
          jq -cn --arg h "$D671_HEAD_A" '{data:{repository:{pullRequest:{reviews:{nodes:[{commit:{oid:$h},state:"APPROVED"}]}}}}}'
        fi
        ;;
      none) jq -cn '{data:{repository:{pullRequest:{reviews:{nodes:[]}}}}}' ;;
      malformed) printf 'not-json\n' ;;
      error) return 1 ;;
    esac
  }
  if _review_verdict_at_head fx/repo 7 "$expected"; then
    printf 'yes:%s\n' "$REVIEW_VERDICT_POSTCONDITION"
  else
    printf 'no:%s\n' "$REVIEW_VERDICT_POSTCONDITION"
  fi
)

t review-postcondition-accepts-approval "yes:APPROVED" \
  "$(d671_verdict_result approve "$D671_HEAD_A")"
t review-postcondition-accepts-changes "yes:CHANGES_REQUESTED" \
  "$(d671_verdict_result changes "$D671_HEAD_A")"
t review-postcondition-rejects-dismissed "no:none" \
  "$(d671_verdict_result dismissed "$D671_HEAD_A")"
t review-postcondition-rejects-newer-dismissal-over-older-approval "no:none" \
  "$(d671_verdict_result latest-dismissed "$D671_HEAD_A")"
t review-postcondition-rejects-other-head "no:none" \
  "$(d671_verdict_result approve "$D671_HEAD_B")"
t review-postcondition-empty-reviews-is-no-verdict "no:none" \
  "$(d671_verdict_result none "$D671_HEAD_A")"
t review-postcondition-malformed-is-lookup-error "no:lookup-error" \
  "$(d671_verdict_result malformed "$D671_HEAD_A")"
t review-postcondition-api-error-is-lookup-error "no:lookup-error" \
  "$(d671_verdict_result error "$D671_HEAD_A")"

D671_COUNT="$TMP/review-owed-counter"
mkdir -p "$D671_COUNT"
(
  DUTY_DIR="$D671_COUNT"
  _review_owed_attempt fx/repo 7 "$D671_HEAD_A"
  _review_owed_attempt fx/repo 7 "$D671_HEAD_A"
  _review_owed_attempt fx/repo 7 "$D671_HEAD_B"
) >"$D671_COUNT/results"
t review-owed-same-head-increments $'1\n2\n1' "$(cat "$D671_COUNT/results")"
t review-owed-moved-head-discards-old-counter "fx/repo#7@$D671_HEAD_B 1" \
  "$(cat "$D671_COUNT/.review-owed")"
DUTY_DIR="$D671_COUNT" _review_owed_clear fx/repo 7
t review-owed-settle-clears-all-heads empty \
  "$([ ! -s "$D671_COUNT/.review-owed" ] && printf empty || printf PRESENT)"

printf 'fx/repo#7@%s 2\nfx/repo#8@%s 1\n' "$D671_HEAD_A" "$D671_HEAD_B" \
  >"$D671_COUNT/.review-owed"
DUTY_DIR="$D671_COUNT" _review_owed_prune_inactive 'fx/repo#8'
t review-owed-complete-sweep-prunes-ended-request "fx/repo#8@$D671_HEAD_B 1" \
  "$(cat "$D671_COUNT/.review-owed")"

# The retry ledger is replaced only after every producer and the rename
# succeeds. A partial producer must leave the original multi-PR state intact,
# and a failed rename must remove only its unpublished temporary file.
D671_TXN="$TMP/review-owed-transactional-writes"
mkdir -p "$D671_TXN"
D671_TXN_ORIGINAL="fx/repo#7@$D671_HEAD_A 2
fx/repo#8@$D671_HEAD_B 1"

printf '%s\n' "$D671_TXN_ORIGINAL" >"$D671_TXN/.review-owed"
(
  DUTY_DIR="$D671_TXN"
  awk() { printf 'partial-row\n'; return 1; }
  if _review_owed_clear fx/repo 7; then printf success; else printf failed; fi
) >"$D671_TXN/clear-result"
t review-owed-clear-writer-failure-returns-nonzero failed \
  "$(cat "$D671_TXN/clear-result")"
t review-owed-clear-writer-failure-preserves-ledger "$D671_TXN_ORIGINAL" \
  "$(cat "$D671_TXN/.review-owed")"
t review-owed-clear-writer-failure-removes-temp empty \
  "$([ -z "$(find "$D671_TXN" -maxdepth 1 -name '.review-owed.*' -print -quit)" ] && printf empty || printf PRESENT)"

printf '%s\n' "$D671_TXN_ORIGINAL" >"$D671_TXN/.review-owed"
(
  DUTY_DIR="$D671_TXN"
  awk() { printf 'partial-row\n'; return 1; }
  if _review_owed_prune_inactive 'fx/repo#8'; then printf success; else printf failed; fi
) >"$D671_TXN/prune-result"
t review-owed-prune-writer-failure-returns-nonzero failed \
  "$(cat "$D671_TXN/prune-result")"
t review-owed-prune-writer-failure-preserves-ledger "$D671_TXN_ORIGINAL" \
  "$(cat "$D671_TXN/.review-owed")"
t review-owed-prune-writer-failure-removes-temp empty \
  "$([ -z "$(find "$D671_TXN" -maxdepth 1 -name '.review-owed.*' -print -quit)" ] && printf empty || printf PRESENT)"

printf '%s\n' "$D671_TXN_ORIGINAL" >"$D671_TXN/.review-owed"
(
  DUTY_DIR="$D671_TXN"
  awk() {
    if [[ "$*" == *'-v p='* ]]; then printf 'partial-row\n'; return 1; fi
    command awk "$@"
  }
  if _review_owed_attempt fx/repo 7 "$D671_HEAD_A"; then printf success; else printf failed; fi
) >"$D671_TXN/attempt-write-result"
t review-owed-attempt-writer-failure-returns-nonzero failed \
  "$(cat "$D671_TXN/attempt-write-result")"
t review-owed-attempt-writer-failure-preserves-ledger "$D671_TXN_ORIGINAL" \
  "$(cat "$D671_TXN/.review-owed")"
t review-owed-attempt-writer-failure-removes-temp empty \
  "$([ -z "$(find "$D671_TXN" -maxdepth 1 -name '.review-owed.*' -print -quit)" ] && printf empty || printf PRESENT)"

printf '%s\n' "$D671_TXN_ORIGINAL" >"$D671_TXN/.review-owed"
(
  DUTY_DIR="$D671_TXN"
  awk() {
    if [[ "$*" == *'-v k='* ]]; then return 1; fi
    command awk "$@"
  }
  if _review_owed_attempt fx/repo 7 "$D671_HEAD_A"; then printf success; else printf failed; fi
) >"$D671_TXN/attempt-read-result"
t review-owed-attempt-count-failure-returns-nonzero failed \
  "$(cat "$D671_TXN/attempt-read-result")"
t review-owed-attempt-count-failure-preserves-ledger "$D671_TXN_ORIGINAL" \
  "$(cat "$D671_TXN/.review-owed")"

printf '%s\n' "$D671_TXN_ORIGINAL" >"$D671_TXN/.review-owed"
(
  DUTY_DIR="$D671_TXN"
  mv() { return 1; }
  if _review_owed_clear fx/repo 7; then printf success; else printf failed; fi
) >"$D671_TXN/mv-result"
t review-owed-rename-failure-returns-nonzero failed \
  "$(cat "$D671_TXN/mv-result")"
t review-owed-rename-failure-preserves-ledger "$D671_TXN_ORIGINAL" \
  "$(cat "$D671_TXN/.review-owed")"
t review-owed-rename-failure-removes-temp empty \
  "$([ -z "$(find "$D671_TXN" -maxdepth 1 -name '.review-owed.*' -print -quit)" ] && printf empty || printf PRESENT)"

d671_drive() ( # root post-mode ticks [capture] [invalid] [multi] [mutation] [ready] [lifecycle] [rerequest] [clear-failure] [writer-failure]
  local root="$1" post_mode="$2" ticks="$3" capture="${4:-}" invalid="${5:-0}" multi="${6:-0}"
  local mutation="${7:-none}" ready="${8:-0}" lifecycle="${9:-0}"
  local rerequest="${10:-0}"
  local clear_failure="${11:-0}"
  local writer_failure="${12:-0}"
  # shellcheck disable=SC2030  # fixture globals are intentionally isolated
  local DUTY_DIR="$root" WORK_DIR="$root/work" TREES_DIR="$root/trees"
  local LOG_DIR="$root/logs" CONF_DIR="$root/conf" PROMPTS_DIR="$SHARED/prompts"
  local BIN_DIR="$root/bin" REPOS_FILE="$root/repos.txt"
  local ME=fixture-reviewer MARK_REVIEWING='reviewing head'
  local TIMEOUT_REVIEW=30 AUTO_APPROVE_REREQUEST=1 LABEL_ADDRESSING=state:addressing
  local tick
  mkdir -p "$WORK_DIR" "$TREES_DIR" "$LOG_DIR"
  printf 'fx/repo\n' >"$REPOS_FILE"
  : >"$root/calls"; : >"$root/warn"; : >"$root/session-log"
  if [ "$ready" -eq 1 ]; then : >"$root/park-ready"; fi
  if [ "$post_mode" = skip ]; then
    printf 'fx/repo#7@%s 2\n' "$D671_HEAD_A" >"$root/.review-owed"
  fi
  gh() {
    printf '%s\n' "$*" >>"$root/calls"
    if [ "$1" = api ] && [[ "$2" == repos/fx/repo/pulls\?* ]]; then
      if [ "$lifecycle" -eq 1 ] && [ "$tick" -eq 2 ]; then
        printf '[]\n'
      elif [ "$multi" -eq 1 ]; then
        jq -cn --arg me "$ME" '[7,8] | map({draft:false,requested_reviewers:[{login:$me}],
          created_at:"2026-09-04T10:00:00Z",updated_at:"2026-09-04T11:00:00Z",
          number:.,user:{login:"author"}})'
      else
        jq -cn --arg me "$ME" '[{draft:false,requested_reviewers:[{login:$me}],
          created_at:"2026-09-04T10:00:00Z",updated_at:"2026-09-04T11:00:00Z",
          number:7,user:{login:"author"}}]'
      fi
      return 0
    fi
    if [ "$1" = search ]; then return 0; fi
    if [ "$1" = api ] && [ "$2" = graphql ]; then
      if [[ "$*" == *'timelineItems(itemTypes:'* ]]; then
        if [ "$post_mode" = skip ]; then
          printf '%s %s 2026-09-04T10:31:00Z APPROVED 2026-09-04T10:30:00Z\n' \
            "$D671_HEAD_A" "$D671_HEAD_A"
        elif [ "$lifecycle" -eq 1 ] && [ "$tick" -ge 3 ]; then
          printf '%s %s 2026-09-04T10:31:00Z DISMISSED 2026-09-04T10:32:00Z\n' \
            "$D671_HEAD_A" "$D671_HEAD_A"
        elif [ "$rerequest" -eq 1 ]; then
          printf '%s %s 2026-09-04T10:31:00Z CHANGES_REQUESTED 2026-09-04T10:32:00Z\n' \
            "$D671_HEAD_A" "$D671_HEAD_A"
        else
          printf '%s - - - 2026-09-04T10:30:00Z\n' "$D671_HEAD_A"
        fi
      elif [[ "$*" == *'reviews(author:'* ]]; then
        [[ "$*" == *'-f me=fixture-reviewer'* ]] && printf 'POST-SCOPED-TO-ME\n' >>"$root/calls"
        case "$post_mode" in
          lifecycle)
            if [ "$tick" -eq 1 ]; then return 1; else jq -cn '{data:{repository:{pullRequest:{reviews:{nodes:[]}}}}}'; fi
            ;;
          verdict) jq -cn --arg h "$D671_HEAD_A" '{data:{repository:{pullRequest:{reviews:{nodes:[{commit:{oid:$h},state:"APPROVED"}]}}}}}' ;;
          mixed)
            if [[ "$*" == *'num=7'* ]]; then
              jq -cn --arg h "$D671_HEAD_A" '{data:{repository:{pullRequest:{reviews:{nodes:[{commit:{oid:$h},state:"APPROVED"}]}}}}}'
            else
              jq -cn '{data:{repository:{pullRequest:{reviews:{nodes:[]}}}}}'
            fi
            ;;
          dismissed) jq -cn --arg h "$D671_HEAD_A" '{data:{repository:{pullRequest:{reviews:{nodes:[{commit:{oid:$h},state:"DISMISSED"}]}}}}}' ;;
          wrong-head) jq -cn --arg h "$D671_HEAD_B" '{data:{repository:{pullRequest:{reviews:{nodes:[{commit:{oid:$h},state:"APPROVED"}]}}}}}' ;;
          none) jq -cn '{data:{repository:{pullRequest:{reviews:{nodes:[]}}}}}' ;;
          error) return 1 ;;
        esac
      else
        return 1
      fi
      return 0
    fi
    if [ "$1 $2" = "pr view" ]; then  # a ready head with green CI (#981)
      jq -cn --arg h "$D671_HEAD_A" '{number:7,isDraft:false,reviewRequests:[],updatedAt:"T",headRefOid:$h,statusCheckRollup:[]}'
      return 0
    fi
    return 3
  }
  ensure_checkout() { mkdir -p "$2/.git"; }
  _review_check_evidence_list() { :; }
  # #981's CI gate is pinned in its own block; CI ran and passed here.
  ready_ci_signal() { READY_CI_WORD=green; }
  _review_detached_run_blocks_dispatch() { return 1; }
  review_park_prune_inactive() { :; }
  review_park_inspect() {
    if [ -e "$root/park-ready" ]; then
      REVIEW_PARK_STATE=ready
      REVIEW_PARK_RESULTS='detached review completed'
      REVIEW_PARK_REASON='consuming completed detached review'
      REVIEW_PARK_DIGESTS=fixture-digest
    else
      REVIEW_PARK_STATE=none REVIEW_PARK_RESULTS="" REVIEW_PARK_REASON="" REVIEW_PARK_DIGESTS=""
    fi
  }
  review_park_capture() {
    REVIEW_PARK_CAPTURE_INVALID="$invalid"
    REVIEW_PARK_CAPTURED="$capture"
  }
  review_park_clear() { rm -f "$root/park-ready"; }
  _review_park_cleanup_runs() { :; }
  review_cleanup_mutation_copies() { :; }
  _mark_addressing() { :; }
  run_session() {
    printf 'SESSION %s %s\n%s\n%s\n' "$1" "$2" "$5" \
      'acted=yes; submit-verdict exited 1; final answer: verdict submitted successfully' \
      >>"$root/session-log"
    RUN_SESSION_RC=0
    RUN_SESSION_LOG='acted=yes; submit-verdict exited 1; final answer: verdict submitted successfully'
  }
  log() { :; }
  warn() { printf '%s\n' "$*" >>"$root/warn"; }
  case "$mutation" in
    accept-nonverdict) _review_verdict_at_head() { REVIEW_VERDICT_POSTCONDITION=mutated; return 0; } ;;
    unbounded) _review_owed_exhausted() { return 1; } ;;
    no-prune) _review_owed_prune_inactive() { :; } ;;
  esac
  if [ "$clear_failure" -eq 1 ]; then
    _review_owed_clear() { return 1; }
  fi
  if [ "$writer_failure" -eq 1 ]; then
    awk() {
      if [[ "$*" == *'-v p=fx/repo#7@'* ]]; then
        printf 'partial-row\n'
        return 1
      fi
      command awk "$@"
    }
  fi
  for ((tick=1; tick<=ticks; tick++)); do
    duty_review
    if [ -s "$root/.review-owed" ]; then
      cp "$root/.review-owed" "$root/owed-after-$tick"
    else
      : >"$root/owed-after-$tick"
    fi
  done
)

D671_NONE="$TMP/review-post-none"
d671_drive "$D671_NONE" none 4
t review-no-verdict-bounds-dispatch-at-three 3 \
  "$(grep -c '^SESSION ' "$D671_NONE/session-log")"
t review-no-verdict-third-attempt-settles 'fx/repo#7 2026-09-04T11:00:00Z' \
  "$(cat "$D671_NONE/.seen-review")"
t review-no-verdict-warns-once 1 \
  "$(grep -c "fx/repo#7 at $D671_HEAD_A still has no exact-head verdict after 3 attempts" "$D671_NONE/warn")"
t review-no-verdict-leaves-live-request-untouched 0 \
  "$(grep -Ec 'requested-reviewer|issue comment' "$D671_NONE/calls" || true)"
if grep -Fq 'acted=yes; submit-verdict exited 1; final answer: verdict submitted successfully' \
    "$D671_NONE/session-log"; then r1=covered; else r1=MISSING; fi
t review-false-submission-prose-does-not-settle-early covered "$r1"

D671_ERROR="$TMP/review-post-error"
d671_drive "$D671_ERROR" error 1
t review-post-lookup-error-leaves-seen-empty empty \
  "$([ ! -s "$D671_ERROR/.seen-review" ] && printf empty || printf PRESENT)"
t review-post-lookup-error-remains-owed "fx/repo#7@$D671_HEAD_A 1" \
  "$(cat "$D671_ERROR/.review-owed")"
t review-post-lookup-error-warns 1 \
  "$(grep -c 'post-session verdict lookup failed; request remains owed' "$D671_ERROR/warn")"

D671_SKIP="$TMP/review-covered-request-skip"
d671_drive "$D671_SKIP" skip 1
t review-pre-dispatch-covered-request-clears-spent-attempt empty \
  "$([ ! -s "$D671_SKIP/owed-after-1" ] && printf empty || printf PRESENT)"
t review-pre-dispatch-covered-request-dispatches-no-session 0 \
  "$(grep -c '^SESSION ' "$D671_SKIP/session-log" || true)"

# A verdict can really land while its post-session lookup fails. Once GitHub
# self-clears that request, a complete sweep removes its spent attempt. A later
# unchanged-head re-request over the now-dismissed verdict gets a fresh three.
D671_LIFECYCLE="$TMP/review-settle-gap-rerequest"
d671_drive "$D671_LIFECYCLE" lifecycle 6 '' 0 0 none 0 1
t review-landed-verdict-lookup-failure-spends-first-request-attempt \
  "fx/repo#7@$D671_HEAD_A 1" "$(cat "$D671_LIFECYCLE/owed-after-1")"
t review-disappeared-request-clears-spent-attempt empty \
  "$([ ! -s "$D671_LIFECYCLE/owed-after-2" ] && printf empty || printf PRESENT)"
t review-unchanged-head-rerequest-starts-fresh-attempt-budget \
  "fx/repo#7@$D671_HEAD_A 1" "$(cat "$D671_LIFECYCLE/owed-after-3")"
t review-unchanged-head-rerequest-receives-three-attempts 4 \
  "$(grep -c '^SESSION ' "$D671_LIFECYCLE/session-log")"
t review-unchanged-head-rerequest-warns-on-its-third-attempt 1 \
  "$(grep -c "fx/repo#7 at $D671_HEAD_A still has no exact-head verdict after 3 attempts" "$D671_LIFECYCLE/warn")"

D671_LIFECYCLE_MUT="$TMP/review-settle-gap-rerequest-no-prune"
d671_drive "$D671_LIFECYCLE_MUT" lifecycle 2 '' 0 0 no-prune 0 1
t review-disappeared-request-prune-mutation-reds red \
  "$([ -s "$D671_LIFECYCLE_MUT/owed-after-2" ] && printf red || printf FALSE-PASS)"

# A newer unchanged-head request over a standing CHANGES_REQUESTED is live and
# owed. Its existing attempts must survive each pre-dispatch queue decision;
# otherwise a persistent post-session lookup failure spends forever at one.
D671_LIVE_REREQUEST="$TMP/review-live-unchanged-head-rerequest"
d671_drive "$D671_LIVE_REREQUEST" error 4 '' 0 0 none 0 0 1
t review-live-unchanged-head-rerequest-bounds-dispatch-at-three 3 \
  "$(grep -c '^SESSION ' "$D671_LIVE_REREQUEST/session-log")"
t review-live-unchanged-head-rerequest-third-attempt-settles \
  'fx/repo#7 2026-09-04T11:00:00Z' "$(cat "$D671_LIVE_REREQUEST/.seen-review")"
t review-live-unchanged-head-rerequest-warns-once 1 \
  "$(grep -c "fx/repo#7 at $D671_HEAD_A still has no exact-head verdict after 3 attempts" "$D671_LIVE_REREQUEST/warn")"
t review-live-unchanged-head-rerequest-leaves-request-untouched 0 \
  "$(grep -Ec 'requested-reviewer|issue comment' "$D671_LIVE_REREQUEST/calls" || true)"

D671_READY_ONCE="$TMP/review-post-ready-once"
d671_drive "$D671_READY_ONCE" none 1 '' 0 0 none 1
t review-consumed-ready-park-without-verdict-leaves-seen-empty empty \
  "$([ ! -s "$D671_READY_ONCE/.seen-review" ] && printf empty || printf PRESENT)"
t review-consumed-ready-park-without-verdict-spends-one-attempt \
  "fx/repo#7@$D671_HEAD_A 1" "$(cat "$D671_READY_ONCE/.review-owed")"

D671_READY="$TMP/review-post-ready"
d671_drive "$D671_READY" none 4 '' 0 0 none 1
t review-consumed-ready-park-bounds-dispatch-at-three 3 \
  "$(grep -c '^SESSION ' "$D671_READY/session-log")"
t review-consumed-ready-park-third-attempt-settles 'fx/repo#7 2026-09-04T11:00:00Z' \
  "$(cat "$D671_READY/.seen-review")"
t review-consumed-ready-park-warns-once 1 \
  "$(grep -c "fx/repo#7 at $D671_HEAD_A still has no exact-head verdict after 3 attempts" "$D671_READY/warn")"

D671_VERDICT="$TMP/review-post-verdict"
d671_drive "$D671_VERDICT" verdict 2
t review-exact-head-verdict-settles-once 1 \
  "$(grep -c '^SESSION ' "$D671_VERDICT/session-log")"
t review-exact-head-verdict-clears-counter empty \
  "$([ ! -s "$D671_VERDICT/.review-owed" ] && printf empty || printf PRESENT)"

D671_PARK="$TMP/review-post-park"
d671_drive "$D671_PARK" none 1 7 0
t review-valid-park-withholds-seen-ledger empty \
  "$([ ! -s "$D671_PARK/.seen-review" ] && printf empty || printf PRESENT)"
t review-valid-park-clears-counter empty \
  "$([ ! -s "$D671_PARK/.review-owed" ] && printf empty || printf PRESENT)"

D671_INVALID="$TMP/review-post-invalid-park"
d671_drive "$D671_INVALID" verdict 1 '' 1
t review-invalid-park-withholds-seen empty \
  "$([ ! -s "$D671_INVALID/.seen-review" ] && printf empty || printf PRESENT)"
t review-invalid-park-does-not-spend-budget empty \
  "$([ ! -s "$D671_INVALID/.review-owed" ] && printf empty || printf PRESENT)"

D671_MIXED="$TMP/review-post-mixed"
d671_drive "$D671_MIXED" mixed 2 '' 0 1
t review-mixed-session-settles-only-verdict-pr 'fx/repo#7 2026-09-04T11:00:00Z' \
  "$(cat "$D671_MIXED/.seen-review")"
t review-mixed-session-keeps-failed-pr-owed "fx/repo#8@$D671_HEAD_A 2" \
  "$(cat "$D671_MIXED/.review-owed")"
t review-mixed-session-first-dispatch-covers-both 1 \
  "$(grep -c 'oldest first: 7 8\.' "$D671_MIXED/session-log")"
t review-mixed-session-retry-excludes-settled-sibling 1 \
  "$(grep -c 'oldest first: 8\.' "$D671_MIXED/session-log")"
t review-postcondition-query-is-scoped-to-me 3 \
  "$(grep -c '^POST-SCOPED-TO-ME$' "$D671_MIXED/calls")"

# The production caller runs duty_review under set -e. Retry-ledger cleanup is
# best-effort after a durable outcome: its failure must warn without aborting
# the tick, losing completed siblings, or skipping retry accounting for others.
D671_CLEAR_FAILURE="$TMP/review-owed-clear-failure"
( set -e; d671_drive "$D671_CLEAR_FAILURE" mixed 1 '' 0 1 none 0 0 0 1 )
D671_CLEAR_FAILURE_RC=$?
t review-owed-clear-failure-is-best-effort 0 "$D671_CLEAR_FAILURE_RC"
t review-owed-clear-failure-keeps-verdict-sibling-settled \
  'fx/repo#7 2026-09-04T11:00:00Z' "$(cat "$D671_CLEAR_FAILURE/.seen-review")"
t review-owed-clear-failure-keeps-missing-sibling-owed \
  "fx/repo#8@$D671_HEAD_A 1" "$(cat "$D671_CLEAR_FAILURE/.review-owed")"
t review-owed-clear-failure-warns 1 \
  "$(grep -c 'fx/repo#7 could not clear settled missing-verdict attempts' \
      "$D671_CLEAR_FAILURE/warn")"

# Exercise the same warning path through the real helper: its underlying
# writer fails after producing partial output, while the sibling attempt still
# updates from the intact ledger under the production set-e calling context.
D671_WRITER_FAILURE="$TMP/review-owed-writer-failure"
mkdir -p "$D671_WRITER_FAILURE"
printf 'fx/repo#7@%s 2\nfx/repo#8@%s 1\n' "$D671_HEAD_A" "$D671_HEAD_A" \
  >"$D671_WRITER_FAILURE/.review-owed"
( set -e; d671_drive "$D671_WRITER_FAILURE" mixed 1 '' 0 1 none 0 0 0 0 1 )
D671_WRITER_FAILURE_RC=$?
t review-owed-real-writer-failure-is-best-effort 0 "$D671_WRITER_FAILURE_RC"
t review-owed-real-writer-failure-preserves-settled-pr-attempt \
  "fx/repo#7@$D671_HEAD_A 2" \
  "$(grep '^fx/repo#7@' "$D671_WRITER_FAILURE/.review-owed")"
t review-owed-real-writer-failure-updates-missing-sibling \
  "fx/repo#8@$D671_HEAD_A 2" \
  "$(grep '^fx/repo#8@' "$D671_WRITER_FAILURE/.review-owed")"
t review-owed-real-writer-failure-warns 1 \
  "$(grep -c 'fx/repo#7 could not clear settled missing-verdict attempts' \
      "$D671_WRITER_FAILURE/warn")"

# Required mutations: each deliberately weakens one failure direction. The
# fixture reports `red` only when that weakening violates its safety property.
for D671_MUT_KIND in none dismissed wrong-head error; do
  D671_MUT="$TMP/review-mutant-$D671_MUT_KIND"
  d671_drive "$D671_MUT" "$D671_MUT_KIND" 1 '' 0 0 accept-nonverdict
  t "review-$D671_MUT_KIND-settlement-mutation-reds" red \
    "$([ -s "$D671_MUT/.seen-review" ] && printf red || printf FALSE-PASS)"
done
D671_MUT="$TMP/review-mutant-unbounded"
d671_drive "$D671_MUT" none 4 '' 0 0 unbounded
t review-unbounded-retry-mutation-reds red \
  "$([ "$(grep -c '^SESSION ' "$D671_MUT/session-log")" -eq 4 ] \
      && [ ! -s "$D671_MUT/.seen-review" ] && printf red || printf FALSE-PASS)"

# #605: repo commands run in the detached checkout, never its worktree parent.
# Drive the real prompt render above so the engine-to-prompt contract is pinned,
# then exercise box's repo-wide `bin/* **/*.sh` shape with a mutation sibling.
D605_PARENT="$D601/trees/fx__repo"
D605_CHECKOUT="$D605_PARENT/review-7"
# shellcheck disable=SC2016  # prompt shell variables are matched literally
if grep -Fq "review_checkout=\"$D605_PARENT/review-<N>\"" "$D601_PROMPT" \
    && grep -Fq 'Run the whole review from the checkout (`cd "$review_checkout"`)' "$D601_PROMPT" \
    && grep -Fq "\`$D605_PARENT\` is only the parent" "$D601_PROMPT" \
    && grep -Fq 'it is not a checkout, and no repository command runs there' "$D601_PROMPT"; then
  r1=checkout
else
  r1=CONTAINER
fi
t review-prompt-runs-repo-commands-in-checkout checkout "$r1"

D605="$TMP/repo-command-checkout"
mkdir -p "$D605/repo/bin" "$D605/repo/scripts" "$D605_PARENT"
git -C "$D605/repo" init -q -b main
git -C "$D605/repo" config user.email fixture@example.com
git -C "$D605/repo" config user.name fixture
printf '#!/usr/bin/env bash\n' >"$D605/repo/bin/box"
printf '#!/usr/bin/env bash\n' >"$D605/repo/scripts/check.sh"
git -C "$D605/repo" add bin/box scripts/check.sh
git -C "$D605/repo" commit -qm seed
git -C "$D605/repo" worktree add --detach "$D605_CHECKOUT" HEAD >/dev/null 2>&1
mkdir -p "$D605_PARENT/mutation-6/bin" "$D605_PARENT/mutation-6/scripts"
printf '#!/usr/bin/env bash\nexit 99\n' >"$D605_PARENT/mutation-6/bin/box"
printf '#!/usr/bin/env bash\nexit 99\n' >"$D605_PARENT/mutation-6/scripts/broken.sh"
D605_GLOB="$({
  cd "$D605_CHECKOUT" || exit
  shopt -s globstar dotglob
  files=(bin/* **/*.sh)
  printf '%s\n' "${files[@]}" | sort -u
})"
D605_CI_SET="$({
  cd "$D605_CHECKOUT" || exit
  printf '%s\n' bin/*
  git ls-files '*.sh'
} | sort -u)"
t review-checkout-glob-matches-ci "$D605_CI_SET" "$D605_GLOB"
if git -C "$D605_CHECKOUT" ls-files >/dev/null 2>&1; then r1=worktree; else r1=NOT-A-REPO; fi
t review-checkout-git-ls-files-succeeds worktree "$r1"
if grep -Fq mutation- <<<"$D605_GLOB"; then r1=LEAKED; else r1=excluded; fi
t review-checkout-glob-excludes-mutation-sibling excluded "$r1"

# #606: mutation copies are throwaway probe scaffolding. They are removed by
# the engine once no detached command for that review remains live; review
# worktrees and verdict files beside them are records with separate lifecycles.
mkdir -p "$D605_PARENT/mutation-7/nested" "$D605_PARENT/review-8"
touch "$D605_PARENT/mutation-7/nested/broken" \
  "$D605_PARENT/review-8/keep" "$D605_PARENT/verdict-8-deadbeef.md"
review_cleanup_mutation_copies "$D605_PARENT" fixture/repo >/dev/null
t review-mutation-copy-removed-at-session-end gone \
  "$([ ! -e "$D605_PARENT/mutation-6" ] && [ ! -e "$D605_PARENT/mutation-7" ] && printf gone || printf PRESENT)"
t review-mutation-cleanup-preserves-review-worktree present \
  "$([ -e "$D605_PARENT/review-8/keep" ] && printf present || printf MISSING)"
t review-mutation-cleanup-preserves-verdict-file present \
  "$([ -e "$D605_PARENT/verdict-8-deadbeef.md" ] && printf present || printf MISSING)"

# A detached fixture command stays `running` for exactly as long as its
# liveness assertions need: it blocks on a release file the test creates right
# before the completion loop, never on a `sleep 1` a loaded runner outlasts
# (#647). The bound — 600 polls of 0.1 s, so 60 s — is the fixture's own, two
# orders above the window the assertions need and two below the engine's
# DETACHED_RUN_TIMEOUT_SECONDS: a broken fixture fails in a minute, not an
# hour. `$0` is the release file; the command's own arguments follow it.
# shellcheck disable=SC2016  # expanded by the detached bash, not here
RV_HOLD='i=0; while [ ! -e "$0" ]; do i=$((i + 1)); [ "$i" -le 600 ] || exit 1; sleep 0.1; done'
RV_RELEASE="$TMP/review-detached-release"
mkdir -p "$RV_RELEASE"

# A parked mutation probe still owns its copy after the launching session
# returns. The same helper removes it on the first tick after the run completes.
D606_LIVE_HEAD="eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
mkdir -p "$D605_PARENT/mutation-9"
touch "$D605_PARENT/mutation-9/broken-copy"
(
  cd "$D605_PARENT/mutation-9" || exit
  run_detached fixture/repo 9 "$D606_LIVE_HEAD" -- \
    bash -c "$RV_HOLD; test -f broken-copy" "$RV_RELEASE/mutation-9"
) >"$D605_PARENT/mutation-9.digest"
D606_LIVE_DIGEST="$(cat "$D605_PARENT/mutation-9.digest")"
D606_LIVE_OUT="$(review_cleanup_mutation_copies "$D605_PARENT" fixture/repo)"
t review-mutation-live-run-preserves-copy present \
  "$([ -e "$D605_PARENT/mutation-9/broken-copy" ] && printf present || printf MISSING)"
t review-mutation-live-run-logs-protector 1 \
  "$(grep -cF "protected by active detached run fixture/repo#9@$D606_LIVE_HEAD" <<<"$D606_LIVE_OUT")"
: >"$RV_RELEASE/mutation-9"
for _ in 1 2 3 4 5; do
  detached_run_read fixture/repo 9 "$D606_LIVE_HEAD" "$D606_LIVE_DIGEST" >/dev/null
  [ "$DETACHED_RUN_STATE" = complete ] && break
  sleep 1
done
t review-mutation-live-run-completes complete "$DETACHED_RUN_STATE"
review_cleanup_mutation_copies "$D605_PARENT" fixture/repo >/dev/null
t review-mutation-completed-run-removes-copy gone \
  "$([ ! -e "$D605_PARENT/mutation-9" ] && printf gone || printf PRESENT)"

# #597: a killed review never reaches its prompt-owned cleanup, so the next
# tick reclaims detached worktrees before dispatch. A deliberately misleading
# base-* name proves detached HEAD — not naming convention — is the boundary;
# the branch-holding sibling is builder state and must survive.
RW="$TMP/reclaim-worktrees"
mkdir -p "$RW/work/repo" "$RW/trees/repo"
git -C "$RW/work/repo" init -q -b main
git -C "$RW/work/repo" config user.email fixture@example.com
git -C "$RW/work/repo" config user.name fixture
git -C "$RW/work/repo" remote add origin https://github.com/fixture/repo.git
touch "$RW/work/repo/seed"
git -C "$RW/work/repo" add seed
git -C "$RW/work/repo" commit -qm seed
RW_HEAD="$(git -C "$RW/work/repo" rev-parse HEAD)"
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/base-1" HEAD >/dev/null 2>&1
touch "$RW/trees/repo/base-1/uncommitted"
# Reproduce the incident's retry collision before the reclaim resolves it.
if git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/base-1" HEAD \
    >"$RW/collision.out" 2>&1; then
  RW_COLLISION_RC=0
else
  RW_COLLISION_RC=$?
fi
t review-reclaim-fixture-reproduces-collision nonzero \
  "$([ "$RW_COLLISION_RC" -ne 0 ] && printf nonzero || printf ZERO)"
case "$(cat "$RW/collision.out")" in
  *"already exists"*) RW_COLLISION_MSG=named ;;
  *) RW_COLLISION_MSG=MISSING ;;
esac
t review-reclaim-fixture-names-existing-path named "$RW_COLLISION_MSG"
git -C "$RW/work/repo" worktree add -b build/1 "$RW/trees/repo/build-1" HEAD >/dev/null 2>&1
# shellcheck disable=SC2031  # the entrypoint fixture's subshell cannot change this caller
RW_OLD_TREES="$TREES_DIR"
TREES_DIR="$RW/trees"
RW_OUT="$(reclaim_detached_review_worktrees)"
TREES_DIR="$RW_OLD_TREES"
# D3 amended (#606): dirty is preserved by MOVING it off the path, never by
# being left on it. The work survives; the path it was occupying does not.
RW_KEPT_BASE="$RW/trees/repo/kept-base-1-${RW_HEAD:0:7}"
t review-reclaim-dirty-auxiliary-survives present \
  "$([ -e "$RW_KEPT_BASE/uncommitted" ] && printf present || printf MISSING)"
t review-reclaim-dirty-auxiliary-warning-names-both-paths 1 \
  "$(grep -cF "dirty detached worktree $RW/trees/repo/base-1 preserved as $RW_KEPT_BASE" <<<"$RW_OUT")"
t review-reclaim-dirty-auxiliary-frees-its-path gone \
  "$([ ! -e "$RW/trees/repo/base-1" ] && printf gone || printf PRESENT)"
t review-reclaim-preserves-branch present "$([ -d "$RW/trees/repo/build-1" ] && printf present || printf MISSING)"
# A kept-* tree is an ordinary candidate on the next tick: once its dirt is
# gone the ordinary rule reclaims it, which is what bounds this instead of
# making it a second accumulation.
rm -f "$RW_KEPT_BASE/uncommitted"
TREES_DIR="$RW/trees"
RW_CLEAN_OUT="$(reclaim_detached_review_worktrees)"
TREES_DIR="$RW_OLD_TREES"
t review-reclaim-clean-kept-tree-is-removed gone \
  "$([ ! -e "$RW_KEPT_BASE" ] && printf gone || printf PRESENT)"
t review-reclaim-logs-path-and-head 1 \
  "$(grep -cF "review: reclaimed detached worktree $RW_KEPT_BASE at $RW_HEAD (0 modified, 0 untracked)" <<<"$RW_CLEAN_OUT")"
TREES_DIR="$RW/trees"
RW_QUIET="$(reclaim_detached_review_worktrees)"
TREES_DIR="$RW_OLD_TREES"
t review-reclaim-empty-is-quiet "" "$RW_QUIET"
t review-reclaim-noop-preserves-branch present \
  "$([ -d "$RW/trees/repo/build-1" ] && printf present || printf MISSING)"

# D1 amended by triage 2026-09-02 (#606): the PR's state is NO PART of the
# predicate, so a numbered review worktree is reclaimed on #597's rule alone.
# The `gh` shim below still answers the retired gate's two queries — the PR's
# head identity, then that head's PR history — so a reinstated gate has real
# answers to read. review-41, -43 and -44 share the head fork-a:build/shared,
# whose history holds an OPEN PR; review-42 alone has the head
# fork-b:build/closed, whose history the shim answers as closed and nothing
# else (#641). So a reinstated gate preserves review-41 and reds the open arm,
# and reclaims review-42 and leaves the closed arm green: the pair says "the
# predicate reads PR state again", not just "something broke". Under the
# amended rule both go, and the shim is never reached at all: an open PR on
# the review side does not mean "still in use", it means "this PR will be
# reviewed again", which is exactly when the fixed review-<N> path must be free.
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-41" "$RW_HEAD" >/dev/null 2>&1
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-42" "$RW_HEAD" >/dev/null 2>&1
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-43" "$RW_HEAD" >/dev/null 2>&1
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-44" "$RW_HEAD" >/dev/null 2>&1
# review-43 carries both kinds of dirt, and its exact bytes are recorded so the
# move can be proven lossless rather than merely survivable.
printf 'unsaved analysis\n' >"$RW/trees/repo/review-43/uncommitted"
printf 'modified seed\n' >"$RW/trees/repo/review-43/seed"
RW_D43_PORCELAIN="$(git -C "$RW/trees/repo/review-43" status --porcelain --untracked-files=all)"
RW_D43_BYTES="$(cat "$RW/trees/repo/review-43/uncommitted" "$RW/trees/repo/review-43/seed")"
# review-44 is dirty AND locked, which is how the move is made to fail for real
# rather than by stubbing: `git worktree move` refuses a locked working tree.
printf 'unsaved too\n' >"$RW/trees/repo/review-44/uncommitted"
git -C "$RW/work/repo" worktree lock "$RW/trees/repo/review-44" >/dev/null 2>&1
# D4: a verdict file sits beside the trees and is a record, not scratch.
printf 'verdict\n' >"$RW/trees/repo/verdict-41-deadbeef.md"
RW_GH_CALLS="$RW/gh-calls"
: >"$RW_GH_CALLS"
# The shim is reached only through the library under test, which shellcheck
# cannot see; under 0.10.0 that reads as dead code and SC2317 is info-level,
# which ci-shell's unfiltered `shellcheck -x` treats as a failure.
# shellcheck disable=SC2317
gh() {
  printf '%s\n' "$*" >>"$RW_GH_CALLS"
  if [ "$1" = api ] && [[ "$2" == repos/fixture/repo/pulls/* ]]; then
    case "${2##*/}" in
      41|43|44) printf 'fork-a\tbuild/shared\n' ;;
      42) printf 'fork-b\tbuild/closed\n' ;;
    esac
    return 0
  fi
  if [ "$1 $2 $3" = "api --method GET" ]; then
    case "$*" in
      *'-f head=fork-a:build/shared'*) printf 'closed\nopen\n' ;;
      *'-f head=fork-b:build/closed'*) printf 'closed\nclosed\n' ;;
    esac
    return 0
  fi
  return 1
}
TREES_DIR="$RW/trees"
RW_PR_OUT="$(reclaim_detached_review_worktrees 2>&1)"
TREES_DIR="$RW_OLD_TREES"
unset -f gh
# The retired criterion's replacement: the reclaim reads no PR history at all.
t review-reclaim-makes-no-gh-call 0 "$(wc -l <"$RW_GH_CALLS" | tr -d ' ')"
t review-clean-worktree-on-open-pr-is-removed gone \
  "$([ ! -e "$RW/trees/repo/review-41" ] && printf gone || printf PRESENT)"
t review-clean-worktree-on-closed-pr-is-removed gone \
  "$([ ! -e "$RW/trees/repo/review-42" ] && printf gone || printf PRESENT)"
# D3 amended: the dirt survives byte-identical at the sibling path, and the
# fixed path it was occupying is free.
RW_KEPT_43="$RW/trees/repo/kept-review-43-${RW_HEAD:0:7}"
t review-dirty-worktree-preserved-at-sibling present \
  "$([ -e "$RW_KEPT_43/uncommitted" ] && printf present || printf MISSING)"
t review-dirty-worktree-dirt-is-byte-identical "$RW_D43_BYTES" \
  "$(cat "$RW_KEPT_43/uncommitted" "$RW_KEPT_43/seed" 2>/dev/null)"
t review-dirty-worktree-porcelain-is-unchanged "$RW_D43_PORCELAIN" \
  "$(git -C "$RW_KEPT_43" status --porcelain --untracked-files=all 2>/dev/null)"
t review-dirty-worktree-warning-names-both-paths 1 \
  "$(grep -cF "dirty detached worktree $RW/trees/repo/review-43 preserved as $RW_KEPT_43" <<<"$RW_PR_OUT")"
t review-dirty-worktree-warns-exactly-once 1 \
  "$(grep -cF "$RW/trees/repo/review-43" <<<"$RW_PR_OUT")"
# The added criterion (D1 + D3): #597's collision does not reproduce. This is
# the real `git worktree add --detach` the prompt tells a retrying review to
# run, not a reasoned claim about the path being free.
if git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-43" "$RW_HEAD" \
    >"$RW/retry.out" 2>&1; then
  RW_RETRY=succeeded
else
  RW_RETRY="FAILED: $(cat "$RW/retry.out")"
fi
t review-killed-dirty-review-retry-succeeds succeeded "$RW_RETRY"
git -C "$RW/work/repo" worktree remove --force "$RW/trees/repo/review-43" >/dev/null 2>&1
# The failed-move path: nothing dirty is deleted there either, the tree stays
# exactly where it was, and the warning says so.
t review-dirty-worktree-failed-move-stays-put present \
  "$([ -e "$RW/trees/repo/review-44/uncommitted" ] && printf present || printf MISSING)"
t review-dirty-worktree-failed-move-creates-no-sibling absent \
  "$([ ! -e "$RW/trees/repo/kept-review-44-${RW_HEAD:0:7}" ] && printf absent || printf PRESENT)"
t review-dirty-worktree-failed-move-warning-says-so 1 \
  "$(grep -cF "dirty detached worktree $RW/trees/repo/review-44 could not be preserved as $RW/trees/repo/kept-review-44-${RW_HEAD:0:7}; left exactly where it is" <<<"$RW_PR_OUT")"
# D4 on the reclaim path specifically: verdict records are not swept.
t review-reclaim-preserves-verdict-file present \
  "$([ -e "$RW/trees/repo/verdict-41-deadbeef.md" ] && printf present || printf MISSING)"
# A kept-* tree is never moved twice: while dirty it is preserved where it
# stands, which is what stops the sibling names accreting one per tick.
TREES_DIR="$RW/trees"
RW_KEPT_OUT="$(reclaim_detached_review_worktrees 2>&1)"
TREES_DIR="$RW_OLD_TREES"
t review-kept-tree-is-not-moved-twice present \
  "$([ -e "$RW_KEPT_43/uncommitted" ] && printf present || printf MISSING)"
t review-kept-tree-no-second-generation absent \
  "$([ -z "$(find "$RW/trees/repo" -maxdepth 1 -name 'kept-kept-*' -print -quit)" ] && printf absent || printf PRESENT)"
t review-kept-tree-preserved-where-it-stands 1 \
  "$(grep -cF "dirty detached worktree $RW_KEPT_43 is preserved where it stands" <<<"$RW_KEPT_OUT")"

# Round 1 (codex-bot-andresmgsl, kimi-bot-andresmgsl): a DANGLING SYMLINK at the
# unsuffixed destination is the input that defeats a `-e`-only suffix loop. `-e`
# resolves the link and so reads the name as free; the move then fails on a name
# that is in fact taken, and the fail-safe branch leaves the dirty tree on the
# fixed review-<N> path — #597 reproduced through the one case the suffix rule
# exists to survive. Occupied is a property of the entry, not of what it
# resolves to, so the loop must take the suffix here.
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-45" "$RW_HEAD" >/dev/null 2>&1
printf 'unsaved through a symlink\n' >"$RW/trees/repo/review-45/uncommitted"
RW_D45_BYTES="$(cat "$RW/trees/repo/review-45/uncommitted")"
RW_KEPT_45="$RW/trees/repo/kept-review-45-${RW_HEAD:0:7}"
ln -s "$RW/no-such-target" "$RW_KEPT_45"
t review-dangling-symlink-fixture-is-dangling dangling \
  "$([ -L "$RW_KEPT_45" ] && [ ! -e "$RW_KEPT_45" ] && printf dangling || printf NOT-DANGLING)"
TREES_DIR="$RW/trees"
RW_LINK_OUT="$(reclaim_detached_review_worktrees 2>&1)"
TREES_DIR="$RW_OLD_TREES"
t review-dangling-symlink-target-takes-suffix present \
  "$([ -e "$RW_KEPT_45-2/uncommitted" ] && printf present || printf MISSING)"
t review-dangling-symlink-dirt-is-byte-identical "$RW_D45_BYTES" \
  "$(cat "$RW_KEPT_45-2/uncommitted" 2>/dev/null)"
t review-dangling-symlink-warning-names-both-paths 1 \
  "$(grep -cF "dirty detached worktree $RW/trees/repo/review-45 preserved as $RW_KEPT_45-2" <<<"$RW_LINK_OUT")"
# The symlink is somebody else's entry: the walk neither follows it nor removes it.
t review-dangling-symlink-is-left-untouched dangling \
  "$([ -L "$RW_KEPT_45" ] && [ ! -e "$RW_KEPT_45" ] && printf dangling || printf DISTURBED)"
t review-dangling-symlink-no-third-generation absent \
  "$([ ! -e "$RW_KEPT_45-3" ] && printf absent || printf PRESENT)"
# The point of all of it: the fixed retry path is free, proved by running the
# `git worktree add --detach` the prompt tells a retrying review to run.
if git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-45" "$RW_HEAD" \
    >"$RW/retry-link.out" 2>&1; then
  RW_LINK_RETRY=succeeded
else
  RW_LINK_RETRY="FAILED: $(cat "$RW/retry-link.out")"
fi
t review-dangling-symlink-retry-succeeds succeeded "$RW_LINK_RETRY"
# Leave the tree as this block found it: the preserved sibling is a real
# worktree and would otherwise be one more protected candidate in the counts
# the later live-run fixtures assert.
git -C "$RW/work/repo" worktree remove --force "$RW/trees/repo/review-45" >/dev/null 2>&1
git -C "$RW/work/repo" worktree remove --force "$RW_KEPT_45-2" >/dev/null 2>&1
rm -f "$RW_KEPT_45"

# Ignored build products are reproducible; tracked files, ordinary untracked
# evidence, and verdict records are not. The porcelain snapshot must therefore
# be byte-identical before and after cleanup.
RBO="$TMP/review-build-output"
RBO_WORK="$RBO/work"
RBO_CLONE="$RBO_WORK/fixture__repo-review"
mkdir -p "$RBO_CLONE"
git -C "$RBO_CLONE" init -q -b main
git -C "$RBO_CLONE" config user.email fixture@example.com
git -C "$RBO_CLONE" config user.name fixture
git -C "$RBO_CLONE" remote add origin https://github.com/fixture/output.git
mkdir -p "$RBO_CLONE/dist"
printf 'tracked\n' >"$RBO_CLONE/source.txt"
printf 'tracked manifest\n' >"$RBO_CLONE/dist/manifest.txt"
git -C "$RBO_CLONE" add source.txt dist/manifest.txt
git -C "$RBO_CLONE" commit -qm seed
printf 'node_modules/\n.next/\ntest-results/\ndist/generated/\n' >"$RBO_CLONE/.gitignore"
git -C "$RBO_CLONE" add .gitignore
git -C "$RBO_CLONE" commit -qm ignores
mkdir -p "$RBO_CLONE/node_modules/pkg" "$RBO_CLONE/.next/cache" \
  "$RBO_CLONE/test-results/run" "$RBO_CLONE/dist/generated"
touch "$RBO_CLONE/node_modules/pkg/index.js" "$RBO_CLONE/.next/cache/data" \
  "$RBO_CLONE/test-results/run/result" "$RBO_CLONE/dist/generated/app.js" \
  "$RBO_CLONE/review-188-verdict.md"
printf 'modified\n' >"$RBO_CLONE/source.txt"
RBO_BEFORE="$(git -C "$RBO_CLONE" status --porcelain)"
# shellcheck disable=SC2031  # the entrypoint fixture's subshell cannot change this caller
RBO_OLD_WORK="$WORK_DIR"
WORK_DIR="$RBO_WORK"
RBO_HEAD="$(git -C "$RBO_CLONE" rev-parse HEAD)"
RBO_DIGEST="$(run_detached fixture/output 8 "$RBO_HEAD" -- bash -c "$RV_HOLD" "$RV_RELEASE/output-8")"
RBO_LIVE_OUT="$(review_cleanup_stale_build_outputs)"
t review-build-output-live-run-preserves-ignored-products present \
  "$([ -e "$RBO_CLONE/node_modules/pkg/index.js" ] \
      && [ -e "$RBO_CLONE/test-results/run/result" ] \
      && printf present || printf MISSING)"
t review-build-output-live-run-logs-protector 1 \
  "$(grep -cF "protected by active detached run fixture/output#8@$RBO_HEAD" <<<"$RBO_LIVE_OUT")"
: >"$RV_RELEASE/output-8"
for _ in 1 2 3 4 5; do
  detached_run_read fixture/output 8 "$RBO_HEAD" "$RBO_DIGEST" >/dev/null
  [ "$DETACHED_RUN_STATE" = complete ] && break
  sleep 1
done
t review-build-output-live-run-completes complete "$DETACHED_RUN_STATE"
review_cleanup_stale_build_outputs >/dev/null
WORK_DIR="$RBO_OLD_WORK"
RBO_AFTER="$(git -C "$RBO_CLONE" status --porcelain)"
t review-build-output-cleanup-preserves-porcelain "$RBO_BEFORE" "$RBO_AFTER"
t review-build-output-cleanup-removes-ignored-products gone \
  "$([ ! -e "$RBO_CLONE/node_modules" ] && [ ! -e "$RBO_CLONE/.next" ] \
      && [ ! -e "$RBO_CLONE/test-results" ] && [ ! -e "$RBO_CLONE/dist/generated" ] \
      && printf gone || printf PRESENT)"
t review-build-output-cleanup-preserves-tracked-file present \
  "$([ -e "$RBO_CLONE/dist/manifest.txt" ] && printf present || printf MISSING)"
t review-build-output-cleanup-preserves-verdict-file present \
  "$([ -e "$RBO_CLONE/review-188-verdict.md" ] && printf present || printf MISSING)"

# A parked review command deliberately outlives its launching tick. Reclaim
# protects that command's worktree but still removes unrelated stale review
# trees, so another PR can dispatch without colliding on its path.
git -C "$RW/work/repo" commit --allow-empty -qm live-head
RW_LIVE_HEAD="$(git -C "$RW/work/repo" rev-parse HEAD)"
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-live" "$RW_LIVE_HEAD" >/dev/null 2>&1
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-stale" "$RW_LIVE_HEAD" >/dev/null 2>&1
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/base-aux" "$RW_HEAD" >/dev/null 2>&1
(
  cd "$RW/work/repo" || exit
  RW_LIVE_DIGEST="$(run_detached fixture/repo 7 "$RW_LIVE_HEAD" -- \
    bash -c "$RV_HOLD; [ -d \"\$1\" ] && [ -d \"\$2\" ] && : > \"\$1/review-finished\"" \
      "$RV_RELEASE/repo-7" "$RW/trees/repo/review-live" "$RW/trees/repo/base-aux")"
  printf '%s' "$RW_LIVE_DIGEST" >"$RW/live.digest"
)
TREES_DIR="$RW/trees"
RW_LIVE_OUT="$(reclaim_detached_review_worktrees)"
TREES_DIR="$RW_OLD_TREES"
t review-reclaim-active-run-logs-protector 5 \
  "$(grep -cF "protected by active detached run fixture/repo#7@$RW_LIVE_HEAD" <<<"$RW_LIVE_OUT")"
t review-reclaim-active-run-preserves-worktree present \
  "$([ -d "$RW/trees/repo/review-live" ] && printf present || printf MISSING)"
t review-reclaim-same-head-stale-conservatively-preserved present \
  "$([ -d "$RW/trees/repo/review-stale" ] && printf present || printf MISSING)"
t review-reclaim-active-run-preserves-auxiliary-base-head present \
  "$([ -d "$RW/trees/repo/base-aux" ] && printf present || printf MISSING)"
if _review_detached_run_blocks_dispatch fixture/repo; then
  RW_SAME_HEAD_DECISION=suppressed
else
  RW_SAME_HEAD_DECISION=DISPATCHED
fi
t review-reclaim-same-head-next-dispatch-suppressed suppressed "$RW_SAME_HEAD_DECISION"
t review-reclaim-same-head-suppression-names-protector "fixture/repo#7@$RW_LIVE_HEAD" \
  "$REVIEW_DETACHED_RUN_SUBJECT"
if _review_detached_run_blocks_dispatch fixture/repo; then
  RW_DIFFERENT_HEAD_DECISION=suppressed
else
  RW_DIFFERENT_HEAD_DECISION=DISPATCHED
fi
t review-reclaim-different-head-next-dispatch-suppressed suppressed \
  "$RW_DIFFERENT_HEAD_DECISION"
RW_LIVE_DIGEST="$(cat "$RW/live.digest")"
: >"$RV_RELEASE/repo-7"
for _ in 1 2 3 4 5; do
  detached_run_read fixture/repo 7 "$RW_LIVE_HEAD" "$RW_LIVE_DIGEST" >/dev/null
  [ "$DETACHED_RUN_STATE" = complete ] && break
  sleep 1
done
t review-reclaim-fixture-run-completes complete "$DETACHED_RUN_STATE"
TREES_DIR="$RW/trees"
reclaim_detached_review_worktrees >/dev/null
TREES_DIR="$RW_OLD_TREES"
# The killed review's own tree is dirty, so it is preserved at the sibling and
# its fixed path is freed — the whole point of D3's amendment.
RW_KEPT_LIVE="$RW/trees/repo/kept-review-live-${RW_LIVE_HEAD:0:7}"
t review-reclaim-ended-run-dirty-tree-preserved present \
  "$([ -e "$RW_KEPT_LIVE/review-finished" ] && printf present || printf MISSING)"
t review-reclaim-ended-run-dirty-tree-frees-its-path gone \
  "$([ ! -e "$RW/trees/repo/review-live" ] && printf gone || printf PRESENT)"
t review-reclaim-ended-run-stale-tree-removed gone \
  "$([ ! -e "$RW/trees/repo/review-stale" ] && printf gone || printf PRESENT)"
t review-reclaim-ended-run-auxiliary-tree-removed gone \
  "$([ ! -e "$RW/trees/repo/base-aux" ] && printf gone || printf PRESENT)"
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/base-aux" "$RW_HEAD" >/dev/null 2>&1
t review-reclaim-ended-run-clears-auxiliary-path recreated \
  "$([ -d "$RW/trees/repo/base-aux" ] && printf recreated || printf COLLISION)"
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/review-stale" "$RW_LIVE_HEAD" >/dev/null 2>&1
t review-reclaim-ended-run-clears-next-dispatch-path recreated \
  "$([ -d "$RW/trees/repo/review-stale" ] && printf recreated || printf COLLISION)"

# Logical TREES_DIR paths are normalized before comparing them with Git's
# physical toplevel. A symlinked trees root must not silently disable reclaim.
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/symlinked" "$RW_HEAD" >/dev/null 2>&1
ln -s "$RW/trees" "$RW/trees-link"
TREES_DIR="$RW/trees-link"
RW_SYMLINK_OUT="$(reclaim_detached_review_worktrees)"
TREES_DIR="$RW_OLD_TREES"
t review-reclaim-symlinked-trees-removes-detached gone \
  "$([ ! -e "$RW/trees/repo/symlinked" ] && printf gone || printf PRESENT)"
t review-reclaim-symlinked-trees-logs-physical-path 1 \
  "$(grep -cF "review: reclaimed detached worktree $RW/trees/repo/symlinked at $RW_HEAD" <<<"$RW_SYMLINK_OUT")"

# Git deliberately detaches a builder worktree during a conflicted rebase.
# Reclaim must leave both the operation and uncommitted material intact.
printf 'main\n' >"$RW/work/repo/conflict"
git -C "$RW/work/repo" add conflict
git -C "$RW/work/repo" commit -qm main-side
git -C "$RW/work/repo" worktree add -b build/9 "$RW/trees/repo/build-9" HEAD~1 >/dev/null 2>&1
printf 'branch\n' >"$RW/trees/repo/build-9/conflict"
git -C "$RW/trees/repo/build-9" add conflict
git -C "$RW/trees/repo/build-9" commit -qm branch-side
touch "$RW/trees/repo/build-9/notes.txt"
git -C "$RW/trees/repo/build-9" rebase main >/dev/null 2>&1 || true
t review-reclaim-rebase-fixture-is-detached detached \
  "$(git -C "$RW/trees/repo/build-9" symbolic-ref -q HEAD >/dev/null 2>&1 && printf BRANCH || printf detached)"
TREES_DIR="$RW/trees"
reclaim_detached_review_worktrees >/dev/null
TREES_DIR="$RW_OLD_TREES"
t review-reclaim-preserves-rebase-worktree present \
  "$([ -d "$RW/trees/repo/build-9" ] && printf present || printf MISSING)"
t review-reclaim-preserves-rebase-dirt present \
  "$([ -f "$RW/trees/repo/build-9/notes.txt" ] && printf present || printf MISSING)"
git -C "$RW/trees/repo/build-9" rebase --abort >/dev/null 2>&1

# Bisect is another detached builder operation. The operation marker itself is
# the boundary; a synthetic marker keeps this fixture independent of how many
# commits a particular Git version needs before it resolves a bisect.
git -C "$RW/work/repo" worktree add --detach "$RW/trees/repo/build-bisect" HEAD >/dev/null 2>&1
RW_BISECT_GIT_DIR="$(git -C "$RW/trees/repo/build-bisect" rev-parse --absolute-git-dir)"
touch "$RW_BISECT_GIT_DIR/BISECT_LOG"
TREES_DIR="$RW/trees"
reclaim_detached_review_worktrees >/dev/null
TREES_DIR="$RW_OLD_TREES"
t review-reclaim-preserves-bisect-worktree present \
  "$([ -d "$RW/trees/repo/build-bisect" ] && printf present || printf MISSING)"
rm -f "$RW_BISECT_GIT_DIR/BISECT_LOG"

# A main clone reports `.git` as its common dir. Resolution is rooted at the
# candidate, never at the duty process cwd.
mkdir -p "$RW/nested/repo"
git -C "$RW/nested/repo" init -q
t review-reclaim-common-dir-is-absolute "$RW/nested/repo/.git" \
  "$(_review_common_dir "$RW/nested/repo")"

# MUST FAIL: replace detached-HEAD discrimination with a review-* name check.
# The auxiliary base-* fixture then leaks, which is the incident's exact
# counterexample to a naming convention repair.
RW_MUT="$TMP/reclaim-name-mutant.sh"
# shellcheck disable=SC2016  # deliberate literal mutation expression
sed 's@if git -C "$candidate" symbolic-ref -q HEAD >/dev/null 2>&1; then@if [[ "${candidate##*/}" != review-* ]]; then@' \
  "$SHARED/lib/duty-review.sh" >"$RW_MUT"
# The module it sources rides beside it (#981).
cp "$SHARED/lib/ready-ci.sh" "$TMP/ready-ci.sh"
mkdir -p "$RW/mut-work" "$RW/mut-trees/repo"
git -C "$RW/mut-work" init -q
git -C "$RW/mut-work" config user.email fixture@example.com
git -C "$RW/mut-work" config user.name fixture
touch "$RW/mut-work/seed"
git -C "$RW/mut-work" add seed
git -C "$RW/mut-work" commit -qm seed
git -C "$RW/mut-work" worktree add --detach "$RW/mut-trees/repo/base-2" HEAD >/dev/null 2>&1
(
  # shellcheck disable=SC1090  # deliberate mutation fixture
  source "$RW_MUT"
  # shellcheck disable=SC2030  # this subshell's own TREES_DIR, on purpose
  TREES_DIR="$RW/mut-trees"
  reclaim_detached_review_worktrees >/dev/null
)
t review-reclaim-name-mutation-reds red \
  "$([ -d "$RW/mut-trees/repo/base-2" ] && printf red || printf FALSE-PASS)"

# Drive duty.sh with controlled lane stubs. Recording the executed reclaim and
# first dispatch makes a dead, missing, or moved call fail even when the same
# source text remains elsewhere in the script.
RW_TICK_DUTY="$RW/tick-duty"
RW_TICK_CALLS="$RW/tick-calls"
mkdir -p "$RW_TICK_DUTY/lib" "$RW_TICK_DUTY/work" \
  "$RW_TICK_DUTY/trees" "$RW_TICK_DUTY/logs"
cat >"$RW_TICK_DUTY/lib/common.sh" <<'RWCOMMON'
WORK_DIR="$DUTY_DIR/work"
TREES_DIR="$DUTY_DIR/trees"
LOG_DIR="$DUTY_DIR/logs"
load_conf() { :; }
log() { :; }
warn() { :; }
alert() { :; }
report_profile_classifier_gaps() { :; }
session_reconcile_orphans() { printf 'ORPHAN\n' >>"$RW_TICK_CALLS"; }
bot_cli_probe() { return 0; }
gh_identity() { printf 'fixture-bot\n'; }
check_vendor_credential() { :; }
converge_git_identity() { return 0; }
has_role() { [ "$1" = reviewer ]; }
idle_ticks_account() { :; }
RWCOMMON
cat >"$RW_TICK_DUTY/lib/duty-review.sh" <<'RWREVIEW'
reclaim_detached_review_worktrees() { printf 'RECLAIM\n' >>"$RW_TICK_CALLS"; }
duty_review() { printf 'REVIEW\n' >>"$RW_TICK_CALLS"; }
RWREVIEW
cat >"$RW_TICK_DUTY/lib/duty-attention.sh" <<'RWATTENTION'
duty_attention() { printf 'ATTENTION\n' >>"$RW_TICK_CALLS"; }
RWATTENTION
cat >"$RW_TICK_DUTY/lib/duty-builder.sh" <<'RWBUILDER'
duty_builder() { printf 'BUILDER\n' >>"$RW_TICK_CALLS"; }
RWBUILDER
cat >"$RW_TICK_DUTY/lib/duty-triage.sh" <<'RWTRIAGE'
duty_triage() { printf 'TRIAGE\n' >>"$RW_TICK_CALLS"; }
RWTRIAGE
cat >"$RW_TICK_DUTY/lib/duty-reaper.sh" <<'RWREAPER'
reaper_interval() { REAPER_INTERVAL_SECONDS=9999999999; }
duty_reaper() { printf 'REAPER\n' >>"$RW_TICK_CALLS"; }
RWREAPER
cat /proc/sys/kernel/random/boot_id >"$RW_TICK_DUTY/.boot-id"

rw_tick_reclaim_order() { # <duty-script>
  : >"$RW_TICK_CALLS"
  DUTY_LOCKED=1 DUTY_SNAPSHOT="$RW/tick-snapshot-marker" \
    DUTY_DIR="$RW_TICK_DUTY" RW_TICK_CALLS="$RW_TICK_CALLS" \
    bash "$1" >/dev/null 2>&1 || return 1
  awk '/^RECLAIM$/ { if (!rec) rec = NR }
       /^(ATTENTION|TRIAGE|REVIEW|BUILDER)$/ { if (!disp) disp = NR }
       END { print (rec && disp && rec < disp) ? "before" : "AFTER" }' \
    "$RW_TICK_CALLS"
}

t review-reclaim-runs-before-any-dispatch before \
  "$(rw_tick_reclaim_order "$SHARED/bin/duty.sh")"
RW_ORDER_MUT="$TMP/duty-reclaim-below-dispatch.sh"
sed '/^reclaim_detached_review_worktrees$/d; /^  duty_review$/a reclaim_detached_review_worktrees' \
  "$SHARED/bin/duty.sh" >"$RW_ORDER_MUT"
t review-reclaim-below-dispatch-mutation-reds AFTER \
  "$(rw_tick_reclaim_order "$RW_ORDER_MUT")"
RW_DEAD_MUT="$TMP/duty-reclaim-dead-helper.sh"
env awk '/^reclaim_detached_review_worktrees$/ {
       print "_dead_reclaim" "() {"; print "  reclaim_detached_review_worktrees"; print "}"; next
     } { print }' "$SHARED/bin/duty.sh" >"$RW_DEAD_MUT"
t review-reclaim-dead-call-mutation-reds AFTER \
  "$(rw_tick_reclaim_order "$RW_DEAD_MUT")"


# --- #993 A: done review checkouts and parked-run outputs ---------------------
# The engine enforces what review.txt asks: a checkout whose PR is closed or
# merged, whose verdict by this reviewer stands at the head, or which is older
# than REVIEW_WT_MAX_HOURS goes when it is CLEAN. A dirty one is never
# removed (D3): it is kept, and said once. An open PR owed a verdict keeps its
# checkout; a live detached run keeps every checkout of its repository, and a
# git operation in progress keeps its own (the reclaim's guards, reused).
DC="$TMP/done-checkouts"
mkdir -p "$DC/work/repo" "$DC/trees/repo"
git -C "$DC/work/repo" init -q -b main
git -C "$DC/work/repo" config user.email fixture@example.com
git -C "$DC/work/repo" config user.name fixture
git -C "$DC/work/repo" remote add origin https://github.com/fixture/repo.git
printf 'seed\n' >"$DC/work/repo/seed"
git -C "$DC/work/repo" add seed
git -C "$DC/work/repo" commit -qm seed
DC_HEAD="$(git -C "$DC/work/repo" rev-parse HEAD)"
DC_OLD="dddddddddddddddddddddddddddddddddddddddd"
for n in 50 51 52 53 54 58; do
  git -C "$DC/work/repo" worktree add --detach "$DC/trees/repo/kept-review-$n-${DC_HEAD:0:7}" HEAD >/dev/null 2>&1
done
# 50 and 52 are dirty; the rest clean.
printf 'scratch\n' >"$DC/trees/repo/kept-review-50-${DC_HEAD:0:7}/scratch.out"
printf 'changed\n' >"$DC/trees/repo/kept-review-50-${DC_HEAD:0:7}/seed"
printf 'scratch\n' >"$DC/trees/repo/kept-review-52-${DC_HEAD:0:7}/scratch.out"
git -C "$DC/work/repo" worktree add --detach "$DC/trees/repo/review-55" HEAD >/dev/null 2>&1
git -C "$DC/work/repo" worktree add --detach "$DC/trees/repo/review-57" HEAD >/dev/null 2>&1
git -C "$DC/work/repo" worktree add -b build/56 "$DC/trees/repo/review-56" HEAD >/dev/null 2>&1
# 53 is older than the cap; nobody is asked about it.
touch -d '30 hours ago' "$DC/trees/repo/kept-review-53-${DC_HEAD:0:7}/.git"
# 58 is closed and clean, but a merge is in progress in it.
DC_58_GITDIR="$(git -C "$DC/trees/repo/kept-review-58-${DC_HEAD:0:7}" rev-parse --absolute-git-dir)"
printf '%s\n' "$DC_HEAD" >"$DC_58_GITDIR/MERGE_HEAD"
DC_GH="$DC/gh-calls"; : >"$DC_GH"
# shellcheck disable=SC2317  # reached only through the library under test
gh() {
  printf '%s\n' "$*" >>"$DC_GH"
  case "$1 $2" in
    "api repos/fixture/repo/pulls/50") echo "closed true $DC_HEAD" ;;
    "api repos/fixture/repo/pulls/51") echo "open false $DC_HEAD" ;;
    "api repos/fixture/repo/pulls/52") echo "closed false $DC_HEAD" ;;
    "api repos/fixture/repo/pulls/54") echo "open false $DC_HEAD" ;;
    "api repos/fixture/repo/pulls/55") echo "open false $DC_HEAD" ;;
    "api repos/fixture/repo/pulls/58") echo "closed false $DC_HEAD" ;;
    "api repos/fixture/repo/pulls/51/reviews") echo "$DC_HEAD APPROVED" ;;
    "api repos/fixture/repo/pulls/54/reviews") echo "$DC_OLD CHANGES_REQUESTED" ;;
    "api repos/fixture/repo/pulls/55/reviews") echo "$DC_HEAD APPROVED" ;;
    "api repos/fixture/repo/pulls/57") echo "open false $DC_HEAD" ;;
    "api repos/fixture/repo/pulls/57/reviews") echo "$DC_HEAD COMMENTED" ;;
    *) return 1 ;;
  esac
}
# shellcheck disable=SC2030,SC2031  # an earlier fixture subshell cannot change this caller
DC_OLD_TREES="$TREES_DIR"; TREES_DIR="$DC/trees"
ME=rev-a
rm -f "$TMP/.trim-owed" "$TMP/.review-dirty-said"
DC_OUT="$(review_reclaim_done_checkouts 2>&1)"
DC_K() { printf '%s' "$DC/trees/repo/kept-review-$1-${DC_HEAD:0:7}"; }
t done-checkout-dirty-merged-is-kept present "$([ -e "$(DC_K 50)/scratch.out" ] && [ "$(cat "$(DC_K 50)/seed")" = changed ] && printf present || printf MISSING)"
t done-checkout-dirty-is-said 1 "$(grep -cF "$(DC_K 50) is done (its PR is merged) but DIRTY — kept, never force-removed" <<<"$DC_OUT")"
t done-checkout-dirty-closed-is-kept present "$([ -e "$(DC_K 52)/scratch.out" ] && printf present || printf MISSING)"
t done-checkout-verdict-at-head-goes gone "$([ ! -e "$(DC_K 51)" ] && printf gone || printf PRESENT)"
t done-checkout-verdict-at-head-says-why 1 "$(grep -c 'fixture/repo#51 .*its verdict stands at the head' <<<"$DC_OUT")"
t done-checkout-verdict-at-an-old-head-stays present "$([ -d "$(DC_K 54)" ] && printf present || printf MISSING)"
t done-checkout-older-than-the-cap-goes gone "$([ ! -e "$(DC_K 53)" ] && printf gone || printf PRESENT)"
t done-checkout-older-asks-nobody 0 "$(grep -c 'pulls/53' "$DC_GH")"
t done-checkout-clean-verdict-goes gone "$([ ! -e "$DC/trees/repo/review-55" ] && printf gone || printf PRESENT)"
t done-checkout-a-comment-is-no-verdict present "$([ -d "$DC/trees/repo/review-57" ] && printf present || printf MISSING)"
t done-checkout-branch-checkout-is-builder-state present "$([ -d "$DC/trees/repo/review-56" ] && printf present || printf MISSING)"
t done-checkout-git-op-in-progress-is-kept present "$([ -d "$(DC_K 58)" ] && printf present || printf MISSING)"
t done-checkout-git-op-in-progress-asks-nobody 0 "$(grep -c 'pulls/58' "$DC_GH")"
t done-checkout-says-the-host-trims 1 "$(grep -c 'the host trims this box next (.trim-owed)' <<<"$DC_OUT")"
t done-checkout-notes-the-trim-owed 1 "$(awk '$2 > 0' "$TMP/.trim-owed" 2>/dev/null | grep -c .)"
# Said once: the next tick keeps it again, quietly.
DC_OUT2="$(review_reclaim_done_checkouts 2>&1)"
t done-checkout-dirty-said-once 0 "$(grep -c 'DIRTY' <<<"$DC_OUT2")"
t done-checkout-dirty-still-kept present "$([ -e "$(DC_K 50)/scratch.out" ] && printf present || printf MISSING)"
# The force is never reached for a review checkout: no `--force` in it.
t done-checkout-never-forced 0 "$(declare -f _review_release_checkout | grep -c -- '--force')"
rm -f "$DC_58_GITDIR/MERGE_HEAD"
# A live detached run of the repository keeps a done, clean checkout.
DC_LIVE_PID=""
sleep 60 & DC_LIVE_PID=$!
DC_LD="4444444444444444444444444444444444444444444444444444444444444444"
DC_LDIR="$(_detached_run_dir fixture/repo 61 "$DC_HEAD")"; mkdir -p "$DC_LDIR"; : >"$DC_LDIR/$DC_LD.log"
printf 'version=1\nrepo=fixture/repo\npr=61\nhead=%s\ndigest=%s\nstate=running\npid=%s\npid_start=%s\nboot_id=%s\nlog_path=%s\ncommand_b64=%s\n' \
  "$DC_HEAD" "$DC_LD" "$DC_LIVE_PID" "$(_detached_pid_start "$DC_LIVE_PID")" "$(_detached_boot_id)" "$DC_LDIR/$DC_LD.log" "$(printf true | base64)" >"$DC_LDIR/$DC_LD.stamp"
review_reclaim_done_checkouts >/dev/null 2>&1
t done-checkout-detached-run-protects present "$([ -d "$(DC_K 58)" ] && printf present || printf MISSING)"
kill "$DC_LIVE_PID" 2>/dev/null; wait "$DC_LIVE_PID" 2>/dev/null
rm -f "$DC_LDIR/$DC_LD.stamp" "$DC_LDIR/$DC_LD.log"
review_reclaim_done_checkouts >/dev/null 2>&1
t done-checkout-unprotected-then-goes gone "$([ ! -e "$(DC_K 58)" ] && printf gone || printf PRESENT)"

# Parked-run outputs nothing owns: not running, no park, older than the cap.
DC_D1="1111111111111111111111111111111111111111111111111111111111111111"
DC_D2="2222222222222222222222222222222222222222222222222222222222222222"
DC_D3="3333333333333333333333333333333333333333333333333333333333333333"
# A park is per PR and head, so D2 sits at another head, the one a park holds.
for d in "$DC_D1" "$DC_D2" "$DC_D3"; do
  h="$DC_HEAD"; [ "$d" != "$DC_D2" ] || h="$DC_OLD"
  dd="$(_detached_run_dir fixture/repo 60 "$h")"; mkdir -p "$dd"
  printf 'version=1\nrepo=fixture/repo\npr=60\nhead=%s\ndigest=%s\nstate=complete\npid=999999\npid_start=1\nboot_id=x\nlog_path=%s\ncommand_b64=%s\nexit_status=0\nfinish_time=2026-12-01T00:00:00Z\n' \
    "$h" "$d" "$dd/$d.log" "$(printf true | base64)" >"$dd/$d.stamp"
  head -c 4096 /dev/zero >"$dd/$d.log"
done
dir="$(_detached_run_dir fixture/repo 60 "$DC_HEAD")"; DC_PDIR="$(_detached_run_dir fixture/repo 60 "$DC_OLD")"
touch -d '30 hours ago' "$dir/$DC_D1.stamp" "$DC_PDIR/$DC_D2.stamp"
DC_PARK="$(_review_park_path fixture/repo 60 "$DC_OLD")"; mkdir -p "${DC_PARK%/*}"; printf 'version=1\n' >"$DC_PARK"
DC_OUT3="$(review_reclaim_done_checkouts 2>&1)"
t parked-output-nothing-owns-goes gone "$([ ! -e "$dir/$DC_D1.stamp" ] && [ ! -e "$dir/$DC_D1.log" ] && printf gone || printf PRESENT)"
t parked-output-said 1 "$(grep -c "removed the parked-run output nothing owns: fixture/repo#60@${DC_HEAD:0:12} $DC_D1" <<<"$DC_OUT3")"
t parked-output-of-a-park-stays present "$([ -e "$DC_PDIR/$DC_D2.log" ] && printf present || printf MISSING)"
t parked-output-recent-stays present "$([ -e "$dir/$DC_D3.log" ] && printf present || printf MISSING)"
TREES_DIR="$DC_OLD_TREES"
unset -f gh

suite_finish
