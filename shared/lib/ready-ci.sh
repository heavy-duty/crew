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
# This is an ENGINE WAIT, not a definition of green: the doctrine's green
# (BUILDER.md) is unchanged, and the engine only waits longer than it.
#
# Sourced by duty-review.sh, and lazily by _request_panel, so a harness that
# loads either module alone has it. The box's token needs only read access
# to the repository's contents (the workflow files are read through GraphQL),
# not Actions.
#
# State, in the duty dir (READY_CI_STATE_DIR overrides it, for tests), both
# carried by the box's record (fleet-floor/server/probe.sh):
#   .ready-ci-seen  one line per PR: `<repo>#<num> <head> <first-seen> <word>
#                   <word-since> <last-seen>` — when crew first saw this head
#                   READY (a draft drops the line: draft time is no grace),
#                   and since when CI has read the same word there.
#   .ci-alerts      what the host's sentinel lists in Needs you:
#                   `no-ci <repo> <last-seen>` — a repository with no PR CI
#                   workflow at all (ceremony's workflows missing?), one line
#                   per repository however many PRs;
#                   `stuck <repo>#<num> <head> <word> <since> <last-seen>` —
#                   a hold past READY_CI_HOLD_HOURS.

READY_CI_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Seconds a ready head in a repository with no PR CI waits before it reads as
# "no CI": a third-party check or a status may still report.
READY_CI_GRACE_SECONDS="${READY_CI_GRACE_SECONDS:-900}"
# Seconds of clock skew allowed between a ready moment and the suite it
# started (ceremony's READY_CI_SKEW_SECONDS).
READY_CI_SKEW_SECONDS="${READY_CI_SKEW_SECONDS:-60}"
# Per repository, for this process (one tick): `<has-pr-ci> <workflows-json>`,
# or `!` when the read failed — a failure is cached too; and the logins of
# its labels.conf `maintainer=` line, read in the same call.
declare -gA _READY_CI_WF=()
declare -gA _READY_CI_MAINT=()
# The label a maintainer puts on a PR to waive a covered workflow that never
# reports at its head (ceremony's READY_CI_WAIVER_LABEL).
READY_CI_WAIVER_LABEL="ci:waived"
# First-seen lines this tick could not write, kept for the tick.
declare -gA _READY_CI_MEM=()
_READY_CI_WRITE_WARNED=""
# The answers, as globals: the engine's log is stdout, so a function that
# logs cannot also answer through $(...).
READY_CI_WORD=""
READY_CI_WFS=""
READY_CI_HAS_PR_CI=""
READY_CI_MAINTAINERS=""

_ready_ci_dir() { printf '%s' "${READY_CI_STATE_DIR:-$DUTY_DIR}"; }
_ready_ci_now() { printf '%s' "${READY_CI_NOW:-$(date +%s)}"; }

# ready_ci_maintainers — a labels.conf on stdin → its `maintainer=` logins,
# space-separated, lowercased; empty when there is no line. Read as
# ceremony's merge gate reads it (lib/conf-setting.sh, ready_ci_waivers):
# a line starting `maintainer=`, its value split on whitespace; a second
# such line, or a login that is not [A-Za-z0-9-], is refused (rc 2) rather
# than guessed — and then nobody can waive.
ready_ci_maintainers() {
  local line value="" seen=false login
  local -a row=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      maintainer=*)
        [ "$seen" = false ] || return 2
        seen=true value="${line#maintainer=}" ;;
    esac
  done
  read -r -a row <<<"$value"
  for login in ${row[@]+"${row[@]}"}; do
    case "$login" in *[!A-Za-z0-9-]*) return 2 ;; esac
  done
  printf '%s\n' "${row[*]-}" | tr '[:upper:]' '[:lower:]'
}

# ready_ci_workflows REPO — read REPO's default-branch workflow files: set
# READY_CI_WFS to ready-ci-workflows.jq's array (each file's path, category,
# whether it is covered CI and whether it runs on ready_for_review) and
# READY_CI_HAS_PR_CI to true when any file is covered; and
# READY_CI_MAINTAINERS to its labels.conf's maintainers (ready_ci_maintainers;
# empty when unreadable, so nobody waives). One GraphQL call, cached per
# tick, a failed read included. Nonzero when the workflows cannot be read.
ready_ci_workflows() {
  local repo="$1" payload wfs
  if [ -n "${_READY_CI_WF[$repo]:-}" ]; then
    [ "${_READY_CI_WF[$repo]}" != '!' ] || { READY_CI_WFS='!'; READY_CI_MAINTAINERS=""; return 1; }
    READY_CI_HAS_PR_CI="${_READY_CI_WF[$repo]%% *}"; READY_CI_WFS="${_READY_CI_WF[$repo]#* }"
    READY_CI_MAINTAINERS="${_READY_CI_MAINT[$repo]:-}"
    return 0
  fi
  _READY_CI_WF[$repo]='!'; READY_CI_WFS='!'; READY_CI_MAINTAINERS=""
  payload="$(gh api graphql -f owner="${repo%%/*}" -f name="${repo##*/}" -f query='
    query($owner:String!,$name:String!){ repository(owner:$owner,name:$name){
      object(expression:"HEAD:.github/workflows"){ ... on Tree { entries { name object { ... on Blob { text } } } } }
      conf: object(expression:"HEAD:.github/labels.conf"){ ... on Blob { text } }
    } }' 2>/dev/null </dev/null)" || return 1
  jq -e '.data.repository' >/dev/null 2>&1 <<<"$payload" || return 1
  wfs="$(jq -c -f "$READY_CI_LIB_DIR/jq/ready-ci-workflows.jq" 2>/dev/null <<<"$payload")" || return 1
  [ -n "$wfs" ] || return 1
  READY_CI_HAS_PR_CI="$(jq -r 'any(.[]; .covered)' <<<"$wfs")"
  _READY_CI_WF[$repo]="$READY_CI_HAS_PR_CI $wfs"; READY_CI_WFS="$wfs"
  READY_CI_MAINTAINERS="$(jq -r '.data.repository.conf.text // ""' <<<"$payload" | ready_ci_maintainers)" || READY_CI_MAINTAINERS=""
  _READY_CI_MAINT[$repo]="$READY_CI_MAINTAINERS"
}

# _ready_ci_put FILE KEY-AWK-FILTER [LINE] — rewrite FILE without the lines
# the awk filter drops, plus LINE. Nonzero when it cannot be written.
_ready_ci_put() {
  local f="$1" drop="$2" line="${3:-}"
  { { awk "!($drop)" "$f" 2>/dev/null; [ -z "$line" ] || printf '%s\n' "$line"; } >"$f.tmp" \
    && mv "$f.tmp" "$f"; } 2>/dev/null
}

# _ready_ci_track REPO NUM HEAD WORD — record what CI read at a ready head:
# sets READY_CI_FIRST (when crew first saw this head ready) and
# READY_CI_SINCE (since when it has read WORD). A new head, or a new word,
# re-arms; a word change also lifts this PR's stuck alert. A line that cannot
# be written is said once a tick (the sentinel lists it) and kept for the tick.
_ready_ci_track() {
  local repo="$1" num="$2" head="$3" word="$4" key now f line h first w since
  key="$repo#$num"; now="$(_ready_ci_now)"; f="$(_ready_ci_dir)/.ready-ci-seen"
  line="$(awk -v k="$key" '$1 == k { print; exit }' "$f" 2>/dev/null)"
  [ -n "$line" ] || line="${_READY_CI_MEM[$key]:-}"
  read -r _ h first w since _ <<<"$line"
  if [ "$h" != "$head" ] || [ -z "$first" ]; then first="$now" w="" since=""; fi
  if [ "$w" != "$word" ]; then
    since="$now"
    _ready_ci_put "$(_ready_ci_dir)/.ci-alerts" "\$1 == \"stuck\" && \$2 == \"$key\"" || :
  fi
  READY_CI_FIRST="$first"; READY_CI_SINCE="$since"
  line="$key $head $first $word $since $now"
  if _ready_ci_put "$f" "\$1 == \"$key\"" "$line"; then
    unset "_READY_CI_MEM[$key]"
  else
    _READY_CI_MEM[$key]="$line"
    if [ -z "$_READY_CI_WRITE_WARNED" ]; then
      _READY_CI_WRITE_WARNED=1
      log "ready-ci: could not record CI state in $f — the grace and the hold cap restart every tick until it is writable (#981)"
    fi
  fi
}

# _ready_ci_forget REPO NUM — the PR is a draft (or gone): its clock stops,
# and its stuck alert is lifted. Draft time is never grace.
_ready_ci_forget() {
  local key="$1#$2"
  unset "_READY_CI_MEM[$key]"
  _ready_ci_put "$(_ready_ci_dir)/.ready-ci-seen" "\$1 == \"$key\"" || :
  _ready_ci_put "$(_ready_ci_dir)/.ci-alerts" "\$1 == \"stuck\" && \$2 == \"$key\"" || :
}

# _ready_ci_alert_no_ci REPO — one line per repository with no PR CI.
_ready_ci_alert_no_ci() {
  local now; now="$(_ready_ci_now)"
  _ready_ci_put "$(_ready_ci_dir)/.ci-alerts" "\$1 == \"no-ci\" && \$2 == \"$1\"" "no-ci $1 $now" || :
}

# _ready_ci_prune — on every signal: an alert lifts itself once nothing
# refreshes it for a day (its PR merged, closed or moved on; its repository
# gained PR CI, which also lifts it at once below), and a first-seen line
# nothing has touched for a week goes.
_ready_ci_prune() {
  local now; now="$(_ready_ci_now)"
  _ready_ci_put "$(_ready_ci_dir)/.ci-alerts" \
    "(\$1 == \"no-ci\" && $now - \$3 >= 86400) || (\$1 == \"stuck\" && $now - \$6 >= 86400)" || :
  _ready_ci_put "$(_ready_ci_dir)/.ready-ci-seen" "$now - \$6 >= 604800" || :
}

# ready_ci_signal REPO NUM HEAD [review] — set READY_CI_WORD for HEAD
# (ready-ci.jq grades it, with ceremony's semantics):
#   green    CI ran at this ready head and passed
#   red      CI at this head failed
#   pending  CI at this head is queued, running, awaiting approval, or a read
#            of it was incomplete
#   missing  a PR CI workflow of the default branch reported nothing since
#            ready (a paths filter, a run not created yet) — never expires
#   notrun   CI ran and every job was skipped — never expires
#   waived   missing, but a maintainer's ci:waived label (after the head
#            arrived) waives it, and everything that did report passed —
#            proceeds like green (ready-ci.jq names the rules)
#   awaiting the repository has no PR CI and nothing reported, within the
#            grace
#   expired  …and the grace is over: read as "no CI", logged, and the
#            repository raised for a person
#   draft    the PR is a draft
#   moved    the PR's head is no longer HEAD
#   unknown  a read failed
# The grace runs from when this box first saw the head ready; for the
# reviewer (`review`), from the later of that and the latest review request.
# One GraphQL read per call, plus the per-tick workflow read.
ready_ci_signal() {
  local repo="$1" num="$2" head="$3" mode="${4:-}" payload word now anchor requested
  READY_CI_WORD=unknown
  _ready_ci_prune
  ready_ci_workflows "$repo" || return 0
  now="$(_ready_ci_now)"
  [ "$READY_CI_HAS_PR_CI" != true ] \
    || _ready_ci_put "$(_ready_ci_dir)/.ci-alerts" "\$1 == \"no-ci\" && \$2 == \"$repo\"" || :
  payload="$(gh api graphql -f query='query($owner:String!,$name:String!,$num:Int!){
    repository(owner:$owner,name:$name){ pullRequest(number:$num){
      isDraft createdAt
      labels(first:100){nodes{name}}
      waivers: timelineItems(last:100, itemTypes:[LABELED_EVENT]){
        nodes{ ... on LabeledEvent{createdAt actor{__typename login} label{name}} }}
      pushes: timelineItems(last:20, itemTypes:[HEAD_REF_FORCE_PUSHED_EVENT]){
        nodes{ ... on HeadRefForcePushedEvent{createdAt afterCommit{oid}} }}
      ready: timelineItems(last:20, itemTypes:[READY_FOR_REVIEW_EVENT, REOPENED_EVENT]){
        nodes{ ... on ReadyForReviewEvent{createdAt} ... on ReopenedEvent{createdAt} }}
      requested: timelineItems(last:1, itemTypes:[REVIEW_REQUESTED_EVENT]){nodes{... on ReviewRequestedEvent{createdAt}}}
      commits(last:1){nodes{commit{
        oid committedDate
        checkSuites(last:100){totalCount nodes{
          status conclusion createdAt app{slug} workflowRun{event file{path} workflow{name}}
          checkRuns(first:100, filterBy:{checkType:LATEST}){totalCount nodes{status conclusion}}
        }}
        status{contexts{state}}
      }}}
    } } }' -f owner="${repo%%/*}" -f name="${repo##*/}" -F num="$num" 2>/dev/null </dev/null)" || return 0
  word="$(jq -r --arg head "$head" --argjson wfs "$READY_CI_WFS" --argjson skew "$READY_CI_SKEW_SECONDS" \
    --arg maintainers "$READY_CI_MAINTAINERS" --arg wlabel "$READY_CI_WAIVER_LABEL" \
    -f "$READY_CI_LIB_DIR/jq/ready-ci.jq" 2>/dev/null <<<"$payload")" || word=""
  case "$word" in
    draft) READY_CI_WORD=draft; _ready_ci_forget "$repo" "$num"; return 0 ;;
    moved) READY_CI_WORD=moved; return 0 ;;
    green|red|pending|missing|notrun|none) _ready_ci_track "$repo" "$num" "$head" "$word" ;;
    waived)
      _ready_ci_track "$repo" "$num" "$head" waived
      log "$repo#$num: a PR CI workflow did not report at head ${head:0:12}, and a maintainer's $READY_CI_WAIVER_LABEL label waives it; every other check passed (#981)"
      READY_CI_WORD=waived; return 0 ;;
    *) return 0 ;;
  esac
  [ "$word" = none ] || { READY_CI_WORD="$word"; return 0; }
  anchor="$READY_CI_FIRST"
  if [ "$mode" = review ]; then
    requested="$(jq -r '[.data.repository.pullRequest.requested.nodes[]?.createdAt // empty] | last // ""
      | if . == "" then "" else sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 end' 2>/dev/null <<<"$payload")" || requested=""
    [ -z "$requested" ] || [ "$requested" -le "$anchor" ] || anchor="$requested"
  fi
  if [ $((now - anchor)) -ge "$READY_CI_GRACE_SECONDS" ]; then
    # A head with no CI must be visible, not silent.
    log "$repo#$num: no CI ran for head ${head:0:12} after ${READY_CI_GRACE_SECONDS}s; treating it as no CI (#981)"
    log "$repo: has no PR CI workflow at all (ceremony workflows missing?) — raised for a person (#981)"
    _ready_ci_alert_no_ci "$repo"
    READY_CI_WORD=expired
  else
    READY_CI_WORD=awaiting
  fi
  return 0
}

# ready_ci_note_hold REPO NUM HEAD — the gate held a request to wait for CI
# (READY_CI_WORD pending or awaiting). Marks the tick busy, so the host does
# not stop a box that owes a request the moment CI settles
# (idle_ticks_account, shared/lib/common/session.sh) — for at most
# READY_CI_HOLD_HOURS on the same PR, head and word. Past that the wait is a
# person's: raised once (a stuck line the sentinel lists in Needs you), the
# box may idle-stop, and the request itself stays held. A new head, or CI's
# word changing, re-arms it. duty.sh clears the mark every tick.
ready_ci_note_hold() {
  local repo="$1" num="$2" head="$3" key now f cap held
  case "$READY_CI_WORD" in pending|awaiting|missing|notrun) ;; *) return 0 ;; esac
  key="$repo#$num"; now="$(_ready_ci_now)"; f="$(_ready_ci_dir)/.ci-alerts"
  # The clock is this PR's own (READY_CI_SINCE may be another PR's): a
  # repeat of the signal's own record changes nothing.
  if [ "$READY_CI_WORD" = awaiting ]; then _ready_ci_track "$repo" "$num" "$head" none
  else _ready_ci_track "$repo" "$num" "$head" "$READY_CI_WORD"; fi
  cap=$(( ${READY_CI_HOLD_HOURS:-4} * 3600 )); held=$((now - READY_CI_SINCE))
  if [ "$held" -lt "$cap" ]; then
    { : >"$(_ready_ci_dir)/.tick-held-ci"; } 2>/dev/null || true
    return 0
  fi
  if ! awk -v k="$key" -v h="$head" '$1 == "stuck" && $2 == k && $3 == h { f = 1 } END { exit !f }' "$f" 2>/dev/null; then
    log "$key: CI at ${head:0:12} has been $READY_CI_WORD for $((held / 3600))h — raised for a person; the request stays held, the box may stop (#981)"
  fi
  _ready_ci_put "$f" "\$1 == \"stuck\" && \$2 == \"$key\"" "stuck $key $head $READY_CI_WORD $READY_CI_SINCE $now" || :
}
