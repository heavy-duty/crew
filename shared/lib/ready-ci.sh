# shellcheck shell=bash
# shellcheck disable=SC2016,SC2034  # GraphQL carries its own $vars; READY_CI_* are read by the gates
# shared/lib/ready-ci.sh — has CI run at the ready head, and passed (#981)?
#
# A panel is asked for, and a review started, only once CI has actually run
# at the head the builder submitted and passed. The rollup alone cannot say
# that (ready-ci.jq names how it reads green before CI has spoken), so both
# gates — the builder's panel request (_request_panel) and the reviewer's
# pickup (_review_pickup_state) — ask ready_ci_signal, which grades the head
# commit's check suites per workflow.
#
# Sourced by duty-review.sh, and lazily by _request_panel, so a harness that
# loads either module alone has it. The box's token needs only read access
# to the repository's contents (the workflow files are read through GraphQL),
# not Actions.

READY_CI_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Seconds from when crew first saw a head ready with no CI run on it before
# it reads as "no CI": a repo with no PR CI, or a head every workflow's paths
# filter skipped. Counted per PR and head in the box's state, never from a
# timestamp GitHub keeps.
READY_CI_GRACE_SECONDS="${READY_CI_GRACE_SECONDS:-900}"
# The first-seen times and the tick's hold mark live in the box's duty dir,
# which idle_ticks_account reads; READY_CI_STATE_DIR overrides it (tests).
# Per repository, for this process (one tick): the CI workflow names as a
# JSON array, or `!` when the read failed — a failure is cached too, so a
# tick asks once and holds every PR of that repo.
declare -gA _READY_CI_NAMES=()
# The answers, as globals: the engine's log is stdout, so a function that
# logs cannot also answer through $(...).
READY_CI_WORD=""
READY_CI_NAMES=""

# ready_ci_workflow_facts — one workflow file on stdin; prints its name (the
# top-level `name:`, else empty) on line 1 and the trigger names of its `on:`
# key, one per line, after it. Only the `on:` key is read: a step's
# `github.event.pull_request.number` names no trigger. Scalar, list, flow and
# block-map forms; comments ignored.
ready_ci_workflow_facts() {
  awk '
    { line = $0; sub(/\r$/, "", line)
      if (line ~ /^[ \t]*#/) line = ""
      sub(/[ \t]+#.*$/, "", line) }
    inon {
      if (line ~ /^[ \t]*$/) next
      if (line ~ /^[^ \t-]/) inon = 0
      else {
        match(line, /^[ \t]*/); ind = RLENGTH
        if (base < 0) base = ind
        if (ind == base) { s = line; sub(/^[ \t]*(- *)?/, "", s); sub(/:.*$/, "", s); body = body " " s }
        next
      }
    }
    !inon && line ~ /^("on"|\047on\047|on|true)[ \t]*:/ {
      inon = 1; base = -1; s = line; sub(/^[^:]*:/, "", s); body = body " " s; next }
    !inon && line ~ /^name[ \t]*:/ {
      n = line; sub(/^name[ \t]*:[ \t]*/, "", n); sub(/[ \t]+$/, "", n)
      if (n ~ /^".*"$/ || n ~ /^\047.*\047$/) n = substr(n, 2, length(n) - 2)
      name = n }
    END {
      print name
      gsub(/[^A-Za-z0-9_]+/, " ", body); k = split(body, w, " ")
      for (i = 1; i <= k; i++) if (w[i] != "") print w[i]
    }'
}

# ready_ci_workflows REPO — set READY_CI_NAMES to the JSON array of REPO's CI
# workflows: those whose `on:` runs on `pull_request` or `push`, the events
# that run at a PR's head. A pull_request_target-only workflow (housekeeping)
# is not CI. Read from the default branch in one GraphQL call; cached per
# tick, a failed read included. Nonzero when it cannot be read.
ready_ci_workflows() {
  local repo="$1" payload file body name triggers names="[]"
  if [ -n "${_READY_CI_NAMES[$repo]:-}" ]; then
    READY_CI_NAMES="${_READY_CI_NAMES[$repo]}"
    [ "$READY_CI_NAMES" != '!' ]; return
  fi
  _READY_CI_NAMES[$repo]='!'; READY_CI_NAMES='!'
  payload="$(gh api graphql -f owner="${repo%%/*}" -f name="${repo##*/}" -f query='
    query($owner:String!,$name:String!){ repository(owner:$owner,name:$name){
      object(expression:"HEAD:.github/workflows"){ ... on Tree { entries { name object { ... on Blob { text } } } } }
    } }' 2>/dev/null </dev/null)" || return 1
  jq -e '.data.repository' >/dev/null 2>&1 <<<"$payload" || return 1
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    body="$(jq -r --arg f "$file" '.data.repository.object.entries[] | select(.name == $f) | .object.text // ""' <<<"$payload")"
    { IFS= read -r name; triggers="$(cat)"; } < <(ready_ci_workflow_facts <<<"$body")
    [ -n "$name" ] || name=".github/workflows/$file"
    if grep -qxE 'pull_request|push' <<<"$triggers"; then
      names="$(jq -c --arg n "$name" '. + [$n]' <<<"$names")"
    fi
  done < <(jq -r '.data.repository.object.entries[]? | .name | select(test("\\.ya?ml$"))' <<<"$payload")
  _READY_CI_NAMES[$repo]="$names"; READY_CI_NAMES="$names"
}

# ready_ci_first_seen REPO NUM HEAD — print the epoch crew first saw HEAD
# ready on REPO#NUM, recording now if it has not. One line per PR in
# the duty dir's .ready-ci-seen: a new head replaces the old one, and lines older
# than a week are dropped.
ready_ci_first_seen() {
  local key="$1#$2" head="$3" now="${READY_CI_NOW:-$(date +%s)}" f="${READY_CI_STATE_DIR:-$DUTY_DIR}/.ready-ci-seen" at
  at="$(awk -v k="$key" -v h="$head" '$1 == k && $2 == h { print $3; exit }' "$f" 2>/dev/null)"
  if [ -z "$at" ]; then
    at="$now"
    { awk -v k="$key" -v now="$now" '$1 != k && now - $3 < 604800' "$f" 2>/dev/null
      printf '%s %s %s\n' "$key" "$head" "$now"; } >"$f.tmp" && mv "$f.tmp" "$f"
  fi
  printf '%s\n' "$at"
}

# ready_ci_signal REPO NUM HEAD — set READY_CI_WORD for HEAD:
#   green    CI ran at this head and passed
#   red      CI at this head failed
#   pending  CI at this head is queued or running
#   awaiting no CI has run at this head yet, within the grace
#   expired  none ran within the grace: read as "no CI" (and logged)
#   draft    the PR is a draft
#   moved    the PR's head is no longer HEAD
#   unknown  a read failed
# One GraphQL read per call, plus the per-tick workflow read.
ready_ci_signal() {
  local repo="$1" num="$2" head="$3" payload word seen now
  READY_CI_WORD=unknown
  ready_ci_workflows "$repo" || return 0
  payload="$(gh api graphql -f query='query($owner:String!,$name:String!,$num:Int!){
    repository(owner:$owner,name:$name){ pullRequest(number:$num){
      isDraft
      commits(last:1){nodes{commit{
        oid
        checkSuites(last:100){nodes{
          status createdAt app{slug} workflowRun{workflow{name}}
          checkRuns(first:100, filterBy:{checkType:LATEST}){totalCount nodes{status conclusion}}
        }}
        status{contexts{state}}
      }}}
    } } }' -f owner="${repo%%/*}" -f name="${repo##*/}" -F num="$num" 2>/dev/null </dev/null)" || return 0
  word="$(jq -r --arg head "$head" --argjson ci "$READY_CI_NAMES" \
    -f "$READY_CI_LIB_DIR/jq/ready-ci.jq" 2>/dev/null <<<"$payload")" || word=""
  case "$word" in
    green|red|pending|draft|moved) READY_CI_WORD="$word"; [ "$word" = draft ] || [ "$word" = moved ] || ready_ci_first_seen "$repo" "$num" "$head" >/dev/null ;;
    notrun)
      now="${READY_CI_NOW:-$(date +%s)}"
      seen="$(ready_ci_first_seen "$repo" "$num" "$head")"
      if [ $((now - seen)) -ge "$READY_CI_GRACE_SECONDS" ]; then
        # A skipped CI must be visible, not silent.
        log "$repo#$num: no CI ran for head ${head:0:12} after ${READY_CI_GRACE_SECONDS}s; treating it as no CI (#981)"
        READY_CI_WORD=expired
      else
        READY_CI_WORD=awaiting
      fi ;;
  esac
  return 0
}

# ready_ci_note_hold — the gate holding a request only to wait for CI
# (pending or awaiting) marks the tick, so it is not counted idle: the host
# must not stop a box that is waiting on CI it will act on (idle_ticks_account,
# shared/lib/common/session.sh). duty.sh clears the mark every tick.
ready_ci_note_hold() {
  case "$READY_CI_WORD" in
    pending|awaiting) : >"${READY_CI_STATE_DIR:-$DUTY_DIR}/.tick-held-ci" 2>/dev/null || true ;;
  esac
}
