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

# ready_ci_workflow_facts — one workflow file's text on stdin →
# "<category>\037<cover>\037<name>\037<bounded>" (a unit separator, so an
# empty field survives the read): its `# category:` (first non-blank line),
# whether it runs on pull requests (yes | no | unknown), its `name:`, and
# whether a ready moment starts a run of it: a pull-request trigger whose
# `types:` name ready_for_review (yes), none does (no), or types it cannot
# read (unknown, which the grade treats as yes: bounded by the ready moment).
# A UTF-8 byte-order mark on the first line is dropped before both readings.
# A line-oriented reading of the `on:` key, not a YAML parser: it takes the
# trigger names only where YAML puts them — the inline scalar, the items of
# an inline [list] or the keys of an inline {map}, or the keys and `- items`
# one level under a block `on:` (a column-0 sequence included) — so a branch,
# path or tag named pull_request is not a trigger. An alias (`on: *x`, an
# item `- *x`, a merge key `<<:`), an explicit `? key`, a block scalar or an
# unbalanced flow is unknown, which holds. A pull_request_target trigger
# covers unless its `types:` name none of reopened, synchronize or
# ready_for_review (a labeler on `opened` only never runs on a ready
# moment). Types are read as a one-line [list], a scalar, `- items` under
# the key (at its indent or deeper), or a one-line {types: ...} map as the
# trigger's value; an alias, a block scalar or a multi-line or unbalanced
# flow is unread, and unread types cover. Empty types are the default.
# Kept verbatim from ceremony (heavy-duty/ceremony#659, lib/ready-ci.sh), so
# the engine's panel request and ceremony's merge gate read a workflow alike.
ready_ci_workflow_facts() {
  # Bytes, not characters: the byte-order mark is three bytes in any locale
  # (gawk under a UTF-8 locale would read it as one character).
  LC_ALL=C awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    function unq(s) {
      s = trim(s)
      if (s ~ /^".*"$/ || s ~ /^\047.*\047$/) s = substr(s, 2, length(s) - 2)
      return s
    }
    function nocomment(l,    i, c, q, out) {
      q = ""; out = ""
      for (i = 1; i <= length(l); i++) {
        c = substr(l, i, 1)
        if (q == "") {
          if (c == "\"" || c == "\047") q = c
          else if (c == "#" && (i == 1 || substr(l, i - 1, 1) ~ /[ \t]/)) break
        } else if (c == q) q = ""
        out = out c
      }
      return out
    }
    function ind(l) { match(l, /^ */); return RLENGTH }
    function add(t) { t = unq(t); if (t != "") trig[t] = 1 }
    # The depth-1 items of a one-line flow v ([...] or {...}) into arr;
    # their count, or -1 when it does not balance on this line.
    function items(v, arr,    kind, cl, i, c, d, cur, n) {
      v = trim(v); kind = substr(v, 1, 1); cl = (kind == "[") ? "]" : "}"
      if (substr(v, length(v), 1) != cl) return -1
      v = substr(v, 2, length(v) - 2); d = 0; cur = ""; n = 0
      for (i = 1; i <= length(v); i++) {
        c = substr(v, i, 1)
        if (c == "[" || c == "{") d++
        else if (c == "]" || c == "}") d--
        if (d < 0) return -1
        if (c == "," && d == 0) { if (trim(cur) != "") arr[++n] = trim(cur); cur = "" } else cur = cur c
      }
      if (d != 0) return -1
      if (trim(cur) != "") arr[++n] = trim(cur)
      return n
    }
    function keyof(x,    k) { k = x; sub(/[ \t]*:.*$/, "", k); return unq(k) }
    function valof(x,    v) { if (x !~ /:/) return ""; v = x; sub(/^[^:]*:[ \t]*/, "", v); return trim(v) }
    function flow(v,    arr, n, j, k, kind) {
      kind = substr(trim(v), 1, 1)
      n = items(v, arr)
      if (n < 0) { unknown = 1; return }
      for (j = 1; j <= n; j++) {
        if (kind == "{") { k = keyof(arr[j]); add(k); if (valof(arr[j]) != "") unread[k] = 1 }
        else if (arr[j] ~ /^[*&[{]/) unknown = 1
        else add(arr[j])
      }
    }
    # A types value v for trigger k: a one-line list or a scalar; anything
    # else (alias, block scalar, map, multi-line flow) is unread.
    function typesval(k, v,    arr, n, j) {
      if (v ~ /^&[^ \t]+/) { sub(/^&[^ \t]+[ \t]*/, "", v); v = trim(v) }
      typesset[k] = 1
      if (v == "") { intypes = 1; return }
      if (v ~ /^[*|>{]/) { unread[k] = 1; return }
      if (v ~ /^\[/) {
        n = items(v, arr)
        if (n < 0) { unread[k] = 1; return }
        for (j = 1; j <= n; j++) types[k] = types[k] " " unq(arr[j])
        return
      }
      types[k] = types[k] " " unq(v)
    }
    # The value written on the trigger key line itself.
    function childval(k, v,    arr, n, j) {
      if (v == "" || v ~ /^(\{\}|null|~)$/) return
      if (k != "pull_request" && k != "pull_request_target") return
      if (v ~ /^\{/) {
        n = items(v, arr)
        if (n < 0) { unread[k] = 1; return }
        for (j = 1; j <= n; j++) if (keyof(arr[j]) == "types") typesval(k, valof(arr[j]))
        intypes = 0
        return
      }
      unread[k] = 1
    }
    function istype(k, t,    n, j, ts, list) {
      list = types[k]; gsub(/[,"\047]/, " ", list); n = split(list, ts, /[ \t]+/)
      for (j = 1; j <= n; j++) if (ts[j] == t) return 1
      return 0
    }
    function hastypes(k,    list) { list = types[k]; gsub(/[ \t,"\047]/, "", list); return typesset[k] && list != "" }
    # Does trigger k run on a ready moment (yes | no | unknown) / on a PR head at all?
    function readies(k) {
      if (unread[k]) return "unknown"
      return (hastypes(k) && istype(k, "ready_for_review")) ? "yes" : "no"
    }
    function prtruns(k) {
      if (unread[k] || !hastypes(k)) return 1
      return istype(k, "ready_for_review") || istype(k, "synchronize") || istype(k, "reopened")
    }
    { raw = $0; if (NR == 1 && substr(raw, 1, 3) == "\357\273\277") raw = substr(raw, 4); sub(/\r$/, "", raw) }
    !catdone && raw !~ /^[ \t]*$/ {
      catdone = 1
      if (raw ~ /^#[ \t]*category:[ \t]*[a-z]+[ \t]*$/) { c = raw; sub(/^#[ \t]*category:[ \t]*/, "", c); category = trim(c) }
    }
    { line = nocomment(raw); sub(/[ \t]+$/, "", line) }
    line ~ /^[ \t]*$/ { next }
    ind(line) == 0 && line ~ /^\?/ { unknown = 1; inon = 0; next }
    ind(line) == 0 && line !~ /^-/ {
      inon = 0
      if (line ~ /^name[ \t]*:/ && name == "") { name = line; sub(/^name[ \t]*:[ \t]*/, "", name); name = unq(name) }
      if (line ~ /^(on|"on"|\047on\047|true)[ \t]*:/) {
        found = 1; v = line; sub(/^[^:]*:[ \t]*/, "", v); v = trim(v)
        if (v ~ /^&[^ \t]+/) sub(/^&[^ \t]+[ \t]*/, "", v)
        if (v == "") { inon = 1; child = -1; cur = ""; next }
        if (v ~ /^[*|>]/) { unknown = 1; next }
        if (v ~ /^[[{]/) flow(v); else add(v)
      }
      next
    }
    !inon { next }
    {
      i = ind(line); body = trim(line)
      if (child < 0) child = i
      if (i < child) { unknown = 1; next }
      if (i == child) {
        intypes = 0; typesind = ""
        if (body ~ /^-/) { x = body; sub(/^-[ \t]*/, "", x); if (x ~ /^[[{*&]/) unknown = 1; else add(x); cur = ""; next }
        k = keyof(body)
        if (k == "<<") { unknown = 1; cur = ""; next }
        add(k); cur = k
        childval(k, valof(body))
        next
      }
      if ((cur != "pull_request" && cur != "pull_request_target") || unread[cur]) next
      if (intypes) {
        if (body ~ /^-/ && i >= typesind) {
          x = body; sub(/^-[ \t]*/, "", x)
          if (x ~ /^[*&[{|>]/) unread[cur] = 1; else types[cur] = types[cur] " " unq(x)
          next
        }
        if (i <= typesind) intypes = 0
        else next
      }
      if (typesind == "" && keyof(body) == "types") { typesind = i; typesval(cur, valof(body)); next }
    }
    END {
      cover = "no"; bounded = "no"
      if ("pull_request" in trig) cover = "yes"
      if (("pull_request_target" in trig) && prtruns("pull_request_target")) cover = "yes"
      for (k in trig) if (k == "pull_request" || k == "pull_request_target") {
        r = readies(k)
        if (r == "yes") bounded = "yes"
        else if (r == "unknown" && bounded != "yes") bounded = "unknown"
      }
      if (unknown) cover = "unknown"
      gsub(/\037/, " ", name)
      printf "%s\037%s\037%s\037%s\n", category, cover, name, bounded
    }'
}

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

# _ready_ci_files — the workflows payload on stdin → a JSON array, one object
# per .yml/.yaml file: path, category, cover (yes|no|unknown — a file whose
# text did not come back is unknown), bounded (a ready moment starts a run of
# it), covered (cover yes, and not housekeeping, release, build or deploy).
# No workflows directory is no files; a tree that cannot be read fails (rc 1).
_ready_ci_files() {
  local listing path text facts category cover name="" bounded out=""
  listing="$(jq -r '.data.repository.object | if . == null then empty
      elif (.entries | type) != "array" then error("unreadable tree") else .entries[] end
      | select((.name // "") | test("\\.ya?ml$"))
      | [".github/workflows/" + .name, (if (.object.text | type) == "string" then (.object.text | @base64) else "-" end)] | @tsv' 2>/dev/null)" \
    || return 1
  while IFS=$'\t' read -r path text; do
    [ -n "$path" ] || continue
    if [ "$text" = - ]; then
      category="" cover=unknown bounded=unknown
    else
      facts="$(printf '%s' "$text" | base64 -d | ready_ci_workflow_facts)" || return 1
      IFS=$'\037' read -r category cover name bounded <<<"$facts"
    fi
    out+="$(jq -cn --arg p "$path" --arg c "$category" --arg v "${cover:-unknown}" --arg b "${bounded:-unknown}" \
      '{path: $p, category: $c, cover: $v, bounded: ($b != "no"),
        covered: ($v == "yes" and ((["housekeeping", "release", "build", "deploy"] | index([$c])) == null))}'),"
  done <<<"$listing"
  : "$name"
  printf '[%s]\n' "${out%,}"
}

# ready_ci_workflows REPO — read REPO's default-branch workflow files: set
# READY_CI_WFS to _ready_ci_files's array and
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
  wfs="$(_ready_ci_files <<<"$payload")" || return 1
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
          status conclusion createdAt app{slug} workflowRun{event file{path} workflow{name resourcePath}}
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
