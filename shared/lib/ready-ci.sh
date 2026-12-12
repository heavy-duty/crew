# shellcheck shell=bash
# shellcheck disable=SC2016,SC2034  # GraphQL carries its own $vars; READY_CI_* are read by the gates
# shared/lib/ready-ci.sh — the positive CI signal at a ready head (#981).
#
# A review is asked for, and started, only once CI has run on the head the
# builder submitted and passed. The rollup alone cannot say that (ready-ci.jq
# names the four ways it reads green or none before CI has spoken), so both
# gates — the builder's panel request (_request_panel) and the reviewer's
# pickup (_review_pickup_state) — ask this module first, and grade the rollup
# with head-checks.jq only once it answers `fresh` or `none`.
#
# Sourced by duty-review.sh, and lazily by _request_panel, so a harness that
# loads either module alone has it.

READY_CI_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Seconds after the anchor with no run before a head with PR CI reads as
# filtered out (every workflow's paths filter skipped it).
READY_CI_GRACE_SECONDS="${READY_CI_GRACE_SECONDS:-900}"
declare -gA _READY_CI_HAS_CI=()
# The answers, as globals: the engine's log is stdout, so a function that
# logs cannot also answer through $(...).
READY_CI_WORD=""
READY_CI_HAS_CI=""

# ready_ci_repo_has_ci REPO — does any active workflow of REPO run on a pull
# request? Sets READY_CI_HAS_CI to true|false, cached for this process (one
# tick); nonzero when the workflows cannot be read. `pull_request_target` is
# not CI (it runs the base branch's code — the label machine's trigger), and a
# commented-out trigger does not count.
ready_ci_repo_has_ci() {
  local repo="$1" paths path body
  if [ -n "${_READY_CI_HAS_CI[$repo]:-}" ]; then
    READY_CI_HAS_CI="${_READY_CI_HAS_CI[$repo]}"; return 0
  fi
  paths="$(gh api "repos/$repo/actions/workflows?per_page=100" \
    --jq '.workflows[] | select(.state == "active") | .path' 2>/dev/null </dev/null)" || return 1
  READY_CI_HAS_CI=false
  while IFS= read -r path; do
    case "$path" in .github/workflows/*) ;; *) continue ;; esac
    body="$(gh api "repos/$repo/contents/$path" --jq '.content' 2>/dev/null </dev/null \
      | base64 -d 2>/dev/null)" || return 1
    body="$(awk '{ sub(/#.*/, ""); print }' <<<"$body")"
    if grep -Eq '(^|[^_[:alnum:]])pull_request($|[^_[:alnum:]])' <<<"$body"; then
      READY_CI_HAS_CI=true; break
    fi
  done <<<"$paths"
  _READY_CI_HAS_CI[$repo]="$READY_CI_HAS_CI"
}

# ready_ci_signal REPO NUM HEAD — set READY_CI_WORD to ready-ci.jq's word for
# HEAD (inflight|fresh|awaiting|expired|none|moved), or `unknown` when a read
# failed. A global, not stdout: the engine's log is stdout, and an expired
# grace is logged here. One GraphQL read per call, plus the per-tick
# workflow read.
ready_ci_signal() {
  local repo="$1" num="$2" head="$3" owner name payload word
  owner="${repo%%/*}"; name="${repo##*/}"
  READY_CI_WORD=unknown
  ready_ci_repo_has_ci "$repo" || return 0
  payload="$(gh api graphql -f query='query($owner:String!,$name:String!,$num:Int!){
    repository(owner:$owner,name:$name){ pullRequest(number:$num){
      timelineItems(itemTypes:[READY_FOR_REVIEW_EVENT], last:1){nodes{... on ReadyForReviewEvent{createdAt}}}
      commits(last:1){nodes{commit{
        oid committedDate
        checkSuites(first:50){nodes{status createdAt checkRuns(first:1){totalCount} workflowRun{workflow{name}}}}
        status{contexts{state createdAt}}
      }}}
    } } }' -f owner="$owner" -f name="$name" -F num="$num" 2>/dev/null </dev/null)" || return 0
  word="$(printf '%s' "$payload" | jq -r --arg head "$head" --argjson has_ci "$READY_CI_HAS_CI" \
    --argjson now "${READY_CI_NOW:-$(date +%s)}" --argjson grace "$READY_CI_GRACE_SECONDS" \
    -f "$READY_CI_LIB_DIR/jq/ready-ci.jq" 2>/dev/null)" || word=""
  case "$word" in
    inflight|fresh|awaiting|none|moved) READY_CI_WORD="$word" ;;
    expired)
      # A skipped CI must be visible, not silent.
      log "$repo#$num: no CI ran for head ${head:0:12} within ${READY_CI_GRACE_SECONDS}s of its submission; treating it as no CI (#981)"
      READY_CI_WORD=expired ;;
  esac
  return 0
}
