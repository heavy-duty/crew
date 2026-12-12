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
#                   <word-since>` — when crew first saw this head READY (a
#                   draft drops the line: draft time is no grace), and since
#                   when CI has read the same word there.
#   .ci-alerts      what the host's sentinel lists in Needs you:
#                   `no-ci <repo> <last-seen>` — a repository with no PR CI
#                   workflow at all (ceremony's workflows missing?), one line
#                   per repository however many PRs;
#                   `stuck <repo>#<num> <head> <word> <since> <last-seen>` —
#                   a hold past READY_CI_HOLD_HOURS.

READY_CI_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Seconds a ready head with no CI run waits before it reads as "no CI": a
# repo with no PR CI, or a head every workflow's paths filter skipped.
READY_CI_GRACE_SECONDS="${READY_CI_GRACE_SECONDS:-900}"
# Per repository, for this process (one tick): `<has-pr-ci> <skip-json>`, or
# `!` when the read failed — a failure is cached too.
declare -gA _READY_CI_WF=()
# First-seen lines this tick could not write, kept for the tick.
declare -gA _READY_CI_MEM=()
_READY_CI_WRITE_WARNED=""
# The answers, as globals: the engine's log is stdout, so a function that
# logs cannot also answer through $(...).
READY_CI_WORD=""
READY_CI_SKIP=""
READY_CI_HAS_PR_CI=""

_ready_ci_dir() { printf '%s' "${READY_CI_STATE_DIR:-$DUTY_DIR}"; }
_ready_ci_now() { printf '%s' "${READY_CI_NOW:-$(date +%s)}"; }

# ready_ci_workflow_triggers — one workflow file on stdin; prints the trigger
# names of its `on:` key, one per line. Only that key is read: a step's
# `github.event.pull_request.number` names no trigger. Scalar, list, flow and
# block-map forms; comments ignored.
ready_ci_workflow_triggers() {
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
    END {
      gsub(/[^A-Za-z0-9_]+/, " ", body); k = split(body, w, " ")
      for (i = 1; i <= k; i++) if (w[i] != "") print w[i]
    }'
}

# ready_ci_workflows REPO — set READY_CI_SKIP to the JSON array of REPO's
# workflow file paths that are NOT CI, and READY_CI_HAS_PR_CI to true|false.
# Not CI: housekeeping, known by its `# category: housekeeping` line or its
# file name, and any workflow whose `on:` runs on neither `pull_request` nor
# `push` (pull_request_target-only runs the base branch's code). Everything
# else is CI, a workflow this read does not know included: the list names
# what to drop, so a miss fails closed. Read from the default branch in one
# GraphQL call; cached per tick, a failed read included. Nonzero when it
# cannot be read.
ready_ci_workflows() {
  local repo="$1" payload file path body skip="[]" has=false
  if [ -n "${_READY_CI_WF[$repo]:-}" ]; then
    [ "${_READY_CI_WF[$repo]}" != '!' ] || { READY_CI_SKIP='!'; return 1; }
    READY_CI_HAS_PR_CI="${_READY_CI_WF[$repo]%% *}"; READY_CI_SKIP="${_READY_CI_WF[$repo]#* }"
    return 0
  fi
  _READY_CI_WF[$repo]='!'; READY_CI_SKIP='!'
  payload="$(gh api graphql -f owner="${repo%%/*}" -f name="${repo##*/}" -f query='
    query($owner:String!,$name:String!){ repository(owner:$owner,name:$name){
      object(expression:"HEAD:.github/workflows"){ ... on Tree { entries { name object { ... on Blob { text } } } } }
    } }' 2>/dev/null </dev/null)" || return 1
  jq -e '.data.repository' >/dev/null 2>&1 <<<"$payload" || return 1
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    path=".github/workflows/$file"
    body="$(jq -r --arg f "$file" '.data.repository.object.entries[] | select(.name == $f) | .object.text // ""' <<<"$payload")"
    if [[ "$file" =~ ^housekeeping\.ya?ml$ ]] || grep -qiE '^#[[:space:]]*category:[[:space:]]*housekeeping[[:space:]]*$' <<<"$body" \
       || ! grep -qxE 'pull_request|push' <<<"$(ready_ci_workflow_triggers <<<"$body")"; then
      skip="$(jq -c --arg p "$path" '. + [$p]' <<<"$skip")"
    else
      has=true
    fi
  done < <(jq -r '.data.repository.object.entries[]? | .name | select(test("\\.ya?ml$"))' <<<"$payload")
  _READY_CI_WF[$repo]="$has $skip"; READY_CI_HAS_PR_CI="$has"; READY_CI_SKIP="$skip"
}

# _ready_ci_put FILE KEY-AWK-FILTER [LINE] — rewrite FILE without the lines
# the awk filter drops, plus LINE. Nonzero when it cannot be written.
_ready_ci_put() {
  local f="$1" drop="$2" line="${3:-}"
  { awk "!($drop)" "$f" 2>/dev/null; [ -z "$line" ] || printf '%s\n' "$line"; } >"$f.tmp" 2>/dev/null \
    && mv "$f.tmp" "$f" 2>/dev/null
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
  read -r _ h first w since <<<"$line"
  if [ "$h" != "$head" ] || [ -z "$first" ]; then first="$now" w="" since=""; fi
  if [ "$w" != "$word" ]; then
    since="$now"
    _ready_ci_put "$(_ready_ci_dir)/.ci-alerts" "\$1 == \"stuck\" && \$2 == \"$key\"" || :
  fi
  READY_CI_FIRST="$first"; READY_CI_SINCE="$since"
  line="$key $head $first $word $since"
  [ "$line" != "$(awk -v k="$key" '$1 == k { print; exit }' "$f" 2>/dev/null)" ] || return 0
  if _ready_ci_put "$f" "\$1 == \"$key\" || $now - \$3 >= 604800" "$line"; then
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
  _ready_ci_put "$(_ready_ci_dir)/.ci-alerts" "(\$1 == \"no-ci\" && \$2 == \"$1\") || (\$1 == \"no-ci\" && $now - \$3 >= 604800)" \
    "no-ci $1 $now" || :
}

# ready_ci_signal REPO NUM HEAD [review] — set READY_CI_WORD for HEAD:
#   green    CI ran at this head and passed
#   red      CI at this head failed
#   pending  CI at this head is queued, running, or awaiting approval
#   awaiting no CI has run at this head yet, within the grace
#   expired  none ran within the grace: read as "no CI" (and logged; a repo
#            with no PR CI workflow at all is also raised for a person)
#   draft    the PR is a draft
#   moved    the PR's head is no longer HEAD
#   unknown  a read failed
# The grace runs from when this box first saw the head ready; for the
# reviewer (`review`), from the latest review request instead — the panel
# was asked for once the builder's own wait was over — and in a repository
# with no PR CI workflow at all, a request ends it: nothing is coming.
# One GraphQL read per call, plus the per-tick workflow read.
ready_ci_signal() {
  local repo="$1" num="$2" head="$3" mode="${4:-}" payload word now anchor requested grace
  READY_CI_WORD=unknown
  ready_ci_workflows "$repo" || return 0
  # Alerts lift themselves: a repository that has PR CI now, and a stuck
  # line no tick has seen for a day (its PR merged, closed or moved on).
  now="$(_ready_ci_now)"
  _ready_ci_put "$(_ready_ci_dir)/.ci-alerts" \
    "(\$1 == \"no-ci\" && \$2 == \"$repo\" && \"$READY_CI_HAS_PR_CI\" == \"true\") || (\$1 == \"stuck\" && $now - \$7 >= 86400)" || :
  payload="$(gh api graphql -f query='query($owner:String!,$name:String!,$num:Int!){
    repository(owner:$owner,name:$name){ pullRequest(number:$num){
      isDraft
      timelineItems(itemTypes:[REVIEW_REQUESTED_EVENT], last:1){nodes{... on ReviewRequestedEvent{createdAt}}}
      commits(last:1){nodes{commit{
        oid
        checkSuites(last:100){nodes{
          status conclusion createdAt app{slug} workflowRun{file{path} workflow{name}}
          checkRuns(first:100, filterBy:{checkType:LATEST}){totalCount nodes{status conclusion}}
        }}
        status{contexts{state}}
      }}}
    } } }' -f owner="${repo%%/*}" -f name="${repo##*/}" -F num="$num" 2>/dev/null </dev/null)" || return 0
  word="$(jq -r --arg head "$head" --argjson skip "$READY_CI_SKIP" \
    -f "$READY_CI_LIB_DIR/jq/ready-ci.jq" 2>/dev/null <<<"$payload")" || word=""
  case "$word" in
    draft) READY_CI_WORD=draft; _ready_ci_forget "$repo" "$num"; return 0 ;;
    moved) READY_CI_WORD=moved; return 0 ;;
    green|red|pending|notrun) _ready_ci_track "$repo" "$num" "$head" "$word" ;;
    *) return 0 ;;
  esac
  [ "$word" = notrun ] || { READY_CI_WORD="$word"; return 0; }
  anchor="$READY_CI_FIRST"; grace="$READY_CI_GRACE_SECONDS"
  if [ "$mode" = review ]; then
    requested="$(jq -r '[.data.repository.pullRequest.timelineItems.nodes[]?.createdAt // empty] | last // ""
      | if . == "" then "" else sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 end' 2>/dev/null <<<"$payload")" || requested=""
    if [ -n "$requested" ]; then
      anchor="$requested"
      [ "$READY_CI_HAS_PR_CI" = true ] || grace=0
    fi
  fi
  if [ $((now - anchor)) -ge "$grace" ]; then
    # A skipped CI must be visible, not silent.
    log "$repo#$num: no CI ran for head ${head:0:12} after ${grace}s; treating it as no CI (#981)"
    if [ "$READY_CI_HAS_PR_CI" = false ]; then
      log "$repo: has no PR CI workflow at all (ceremony workflows missing?) — raised for a person (#981)"
      _ready_ci_alert_no_ci "$repo"
    fi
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
  case "$READY_CI_WORD" in pending|awaiting) ;; *) return 0 ;; esac
  key="$repo#$num"; now="$(_ready_ci_now)"; f="$(_ready_ci_dir)/.ci-alerts"
  # The clock is this PR's own (READY_CI_SINCE may be another PR's): a
  # repeat of the signal's own record changes nothing.
  if [ "$READY_CI_WORD" = awaiting ]; then _ready_ci_track "$repo" "$num" "$head" notrun
  else _ready_ci_track "$repo" "$num" "$head" "$READY_CI_WORD"; fi
  cap=$(( ${READY_CI_HOLD_HOURS:-4} * 3600 )); held=$((now - READY_CI_SINCE))
  if [ "$held" -lt "$cap" ]; then
    : >"$(_ready_ci_dir)/.tick-held-ci" 2>/dev/null || true
    return 0
  fi
  if ! awk -v k="$key" -v h="$head" '$1 == "stuck" && $2 == k && $3 == h { f = 1 } END { exit !f }' "$f" 2>/dev/null; then
    log "$key: CI at ${head:0:12} has been $READY_CI_WORD for $((held / 3600))h — raised for a person; the request stays held, the box may stop (#981)"
  fi
  _ready_ci_put "$f" "\$1 == \"stuck\" && \$2 == \"$key\"" "stuck $key $head $READY_CI_WORD $READY_CI_SINCE $now" || :
}
