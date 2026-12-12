#!/usr/bin/env bash
# shared/test/host-tick.sh — the host's wake decision (#759), offline: the
# board and the store are fixtures behind wake_gh and wake_store, so every
# rule — reasons by role, the three vetoes, the why token, the digest — is
# driven with no network, no box and no host.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# shellcheck source=shared/lib/host/wake.sh
source "$ROOT/shared/lib/host/wake.sh"

# --- the board as rows, through a gh that answers fixtures -----------------
HT_GH_LOG="$TMP/gh.log"
wake_gh() {
  printf '%s\n' "$*" | tr '\n' ' ' >>"$HT_GH_LOG"; echo >>"$HT_GH_LOG"
  [ "${HT_GH_FAIL:-}" != "$1" ] || return 1
  case "$1" in
    issue) printf 'I 12 2026-10-23T10:00:00Z ready -\nI 13 2026-10-23T09:00:00Z attention,ready dan-claude-bot\nI 14 2026-10-23T08:00:00Z needs-triage -\n' ;;
    pr)    printf 'P 20 2026-10-23T11:00:00Z dan-claude-bot 0 codex-bot\nP 21 2026-10-23T07:00:00Z someone 1 dan-claude-bot\n' ;;
    api)   printf 'D 5 2026-10-23T06:00:00Z\n' ;;
  esac
}
rows="$(wake_board_rows o/r)"; rows_rc=$?
t board-rows-join-the-three-reads 6 "$(printf '%s\n' "$rows" | grep -c .)"
t board-rows-read-rc 0 "$rows_rc"
t board-reads-issues-prs-and-discussions-once-each "1 1 1" \
  "$(printf '%s %s %s' "$(grep -c '^issue list' "$HT_GH_LOG")" "$(grep -c '^pr list' "$HT_GH_LOG")" "$(grep -c '^api graphql' "$HT_GH_LOG")")"
HT_GH_FAIL='pr'; failed_rows="$(wake_board_rows o/r 2>"$TMP/read.err")"; failed_rc=$?; unset HT_GH_FAIL
t board-an-unreadable-read-names-which 1 "$(grep -c '^the pull requests read failed: gh gave no reason$' "$TMP/read.err")"
t board-an-unreadable-read-yields-nothing "" "$failed_rows"
t board-an-unreadable-read-is-1 1 "$failed_rc"
d1="$(printf '%s\n' "$rows" | wake_digest)"; d2="$(printf '%s\n' "$rows" | wake_digest)"
d3="$(printf '%s\nI 99 2026-10-23T12:00:00Z ready -\n' "$rows" | wake_digest)"
t digest-is-stable "$d1" "$d2"
t digest-moves-with-the-board 0 "$([ "$d1" = "$d3" ] && echo 1 || echo 0)"

# --- reasons by role --------------------------------------------------------
reasons_of() { wake_reasons "$1" "$2" o/r "$rows" | sort | paste -sd'|' -; }
t reasons-builder-sees-the-unassigned-ready-issue-and-its-own-pr \
  "attention#o/r#13 2026-10-23T09:00:00Z|pr#o/r#20 2026-10-23T11:00:00Z|ready#o/r#12 2026-10-23T10:00:00Z" \
  "$(reasons_of builder dan-claude-bot)"
# PR 21 requests dan-claude-bot but is a DRAFT: no review is owed on a draft
# (#981), so the reviewer wakes for the attention item alone.
t reasons-reviewer-sees-the-attention-not-the-draft-request "attention#o/r#13 2026-10-23T09:00:00Z" \
  "$(reasons_of reviewer dan-claude-bot)"
# #981: a draft is never reviewed, so it wakes no reviewer. The coarse check
# column is left to the box's pickup gate: a superseded cancelled run reads
# `red` here while the head is green.
t reasons-981-ready-request-wakes-the-reviewer "review#o/r#40 2026-10-23T07:00:00Z" \
  "$(wake_reasons reviewer rv o/r 'P 40 2026-10-23T07:00:00Z au 0 rv ok ok - -')"
t reasons-981-draft-request-wakes-no-reviewer "" \
  "$(wake_reasons reviewer rv o/r 'P 41 2026-10-23T07:00:00Z au 1 rv ok ok - -')"
t reasons-981-coarse-red-is-the-boxs-call "review#o/r#42 2026-10-23T07:00:00Z" \
  "$(wake_reasons reviewer rv o/r 'P 42 2026-10-23T07:00:00Z au 0 rv ok red - -')"
t reasons-981-the-author-still-wakes-on-a-red-draft "pr#o/r#43 2026-10-23T07:00:00Z" \
  "$(wake_reasons builder au o/r 'P 43 2026-10-23T07:00:00Z au 1 rv ok red - -')"
t reasons-triage-sees-the-whole-board-and-the-untriaged-issue "board#o/r -|triage#o/r#14 2026-10-23T08:00:00Z" "$(reasons_of triage nobody)"
# The precise reason (#763 round 3): an untriaged issue — needs-triage, or a
# stray with no queue label that is not an epic — is triage's own item, read
# by the ledger veto and the idle set-aside as one; a labelled issue is not.
t reasons-a-stray-with-no-queue-label-is-triage-work 1 "$(wake_reasons triage nobody o/r 'I 30 2026-10-23T08:00:00Z - -' | grep -c '^triage#o/r#30 2026-10-23T08:00:00Z$')"
t reasons-a-stray-with-only-a-flag-is-triage-work 1 "$(wake_reasons triage nobody o/r 'I 31 2026-10-23T08:00:00Z attention,operator -' | grep -c '^triage#o/r#31 ')"
t reasons-a-queue-labelled-issue-is-not-triage-work 0 "$(wake_reasons triage nobody o/r $'I 32 2026-10-23T08:00:00Z claimed -\nI 33 2026-10-23T08:00:00Z blocked,operator -' | grep -c '^triage#')"
t reasons-an-epic-is-not-triage-work 0 "$(wake_reasons triage nobody o/r 'I 34 2026-10-23T08:00:00Z epic -' | grep -c '^triage#')"
t reasons-the-label-names-are-the-confs "triage#o/r#35 2026-10-23T08:00:00Z" "$(LABEL_NEEDS_TRIAGE=por-clasificar LABEL_READY=lista wake_reasons triage nobody o/r $'I 35 2026-10-23T08:00:00Z por-clasificar -\nI 36 2026-10-23T08:00:00Z lista -' | grep '^triage#' | paste -sd'|' -)"
t reasons-an-assigned-ready-issue-is-not-ready-work 0 "$(reasons_of builder other | grep -c 'ready#o/r#13')"
t reasons-no-login-no-personal-work "ready#o/r#12 2026-10-23T10:00:00Z" "$(reasons_of builder "")"
t reasons-a-draft-of-someone-else-is-nobodys-review 0 "$(reasons_of reviewer codex-bot | grep -c 'review#o/r#21')"
t reasons-a-review-request-on-an-open-pr-counts 1 "$(reasons_of reviewer codex-bot | grep -c 'review#o/r#20')"
t reasons-an-empty-board-wakes-nobody "" "$(wake_reasons 'triage builder' dan-claude-bot o/r "")"

# --- the vetoes, from a store that answers fixtures --------------------------
HT_LEDGER=""; HT_BREAKER=""; HT_COUNT=0
wake_store() {
  case "$1" in
    ledger) [ -n "$HT_LEDGER" ] && printf '%s\n' "$HT_LEDGER" ;;
    state) case "$*" in *".session-terminal.$HT_BREAKER"*) [ -n "$HT_BREAKER" ] && printf '3\ttripped\t9\tno\t0\t0\n' ;; *) return 1 ;; esac ;;
    sessions-count) printf '%s\n' "$HT_COUNT" ;;
  esac
}
R="$(wake_reasons builder dan-claude-bot o/r "$rows")"
t veto-nothing-vetoes-a-fresh-board 0 "$(wake_veto alpha "$R" | grep -c '^veto:')"
HT_LEDGER=$'o/r#12 2026-10-23T10:00:00Z\no/r#20 2026-10-23T10:00:00Z'
t veto-a-seen-item-at-its-timestamp-is-dropped 1 "$(wake_veto alpha "$R" | grep -c '^veto:ready#o/r#12:seen$')"
t veto-an-item-seen-before-it-moved-still-wakes 0 "$(wake_veto alpha "$R" | grep -c '^veto:pr#o/r#20:')"
HT_LEDGER=""
HT_BREAKER=build
t veto-a-tripped-lane-drops-its-reasons "veto:pr#o/r#20:breaker-build|veto:ready#o/r#12:breaker-build" \
  "$(wake_veto alpha "$R" | grep '^veto:' | sort | paste -sd'|' -)"
t veto-a-tripped-lane-leaves-the-others 1 "$(wake_veto alpha "$R" | grep -c '^attention#o/r#13 ')"
HT_BREAKER=""
# shellcheck disable=SC2034  # read through ${!var} by wake_budget_exhausted
export BUDGET_SESSIONS_BUILD=12 BUDGET_WINDOW=86400; HT_COUNT=12
t veto-an-exhausted-budget-drops-the-lane 2 "$(wake_veto alpha "$R" | grep -c ':budget-build$')"
HT_COUNT=11
t veto-a-budget-with-room-wakes 0 "$(wake_veto alpha "$R" | grep -c ':budget-')"
export BUDGET_SESSIONS_BUILD=0; HT_COUNT=999
t veto-no-ceiling-no-veto 0 "$(wake_veto alpha "$R" | grep -c ':budget-')"
# A due wait is answered by the RESUME session, so the resume lane's spent
# budget vetoes it — otherwise a refused resume woke the box every tick.
export BUDGET_SESSIONS_RESUME=1; HT_COUNT=1
t veto-a-due-wait-is-vetoed-by-the-resume-lanes-budget 'veto:wait#o/r#5:budget-resume' "$(wake_veto alpha 'wait#o/r#5 -')"
unset BUDGET_SESSIONS_BUILD BUDGET_SESSIONS_RESUME BUDGET_WINDOW HT_COUNT
t veto-triage-board-reason-is-never-ledger-vetoed 1 "$(HT_LEDGER='o/r#12 2099-01-01T00:00:00Z' wake_veto alpha "board#o/r -" | grep -c '^board#o/r -$')"
# ...while the precise triage item is: the box's `.seen-triage-board` ledger
# names the issue at its updatedAt once a session has looked at it.
t veto-a-triage-item-the-ledger-holds-is-dropped 'veto:triage#o/r#14:seen' "$(HT_LEDGER='o/r#14 2026-10-23T08:00:00Z' wake_veto gamma 'triage#o/r#14 2026-10-23T08:00:00Z')"
t veto-a-triage-item-that-moved-since-still-wakes 'triage#o/r#14 2026-10-23T09:00:00Z' "$(HT_LEDGER='o/r#14 2026-10-23T08:00:00Z' wake_veto gamma 'triage#o/r#14 2026-10-23T09:00:00Z')"

# --- the why token -----------------------------------------------------------
t why-joins-the-surviving-reasons "attention#o/r#13,pr#o/r#20,ready#o/r#12" "$(wake_why "$(wake_veto alpha "$R" | sort)")"
HT_BREAKER=build
t why-drops-the-vetoed-ones "attention#o/r#13" "$(wake_why "$(wake_veto alpha "$R")")"
HT_BREAKER=""
t why-is-empty-when-nothing-survives "" "$(wake_why "veto:ready#o/r#12:seen")"

# ── #760 — a parked wait wakes the member when its checks conclude ─────────
HT_STATES=""; HT_PENDING=0; HT_HEAD=h1
wake_store() {
  case "$1" in
    states) [ -n "$HT_STATES" ] && printf '%s\n' "$HT_STATES" ;;
    *) return 1 ;;
  esac
}
wake_gh() { printf '{"headRefOid":"%s","statusCheckRollup":[%s]}\n' "$HT_HEAD" "$([ "$HT_PENDING" -gt 0 ] && printf '{"status":"IN_PROGRESS","conclusion":null}')"; }
t wait-no-parks-no-reasons "" "$(wake_wait_reasons alpha)"
HT_STATES=$'.wait-o_r-7\to/r 7 h1 2026-10-23T10:00:00Z'
HT_PENDING=1
t wait-a-pending-park-is-not-a-reason "" "$(wake_wait_reasons alpha)"
HT_PENDING=0
t wait-a-concluded-park-is-a-reason "wait#o/r#7 -" "$(wake_wait_reasons alpha)"
HT_PENDING=1; HT_HEAD=h2
t wait-a-moved-head-is-a-reason "wait#o/r#7 -" "$(wake_wait_reasons alpha)"
HT_STATES=$'.seen-build\to/r#1 2026-10-23T00:00:00Z'
t wait-other-state-files-are-not-parks "" "$(wake_wait_reasons alpha)"

# ── #762 — a deferred cut wakes the member when main's quiet window is due ──
t release-no-deferral-no-reasons "" "$(wake_release_reasons alpha)"
HT_STATES=".release-due-o_r	o/r $(( $(date +%s) + 600 ))"
t release-a-cut-not-yet-due-is-not-a-reason "" "$(wake_release_reasons alpha)"
HT_STATES=".release-due-o_r	o/r $(( $(date +%s) - 1 ))"
t release-a-due-cut-is-a-reason "release#o/r -" "$(wake_release_reasons alpha)"
HT_STATES=$'.release-due-o_r\to/r soon'
t release-an-unreadable-due-time-is-not-a-reason "" "$(wake_release_reasons alpha)"
HT_STATES=$'.release-cut-o_r\t91 release/x 0123abc'
t release-the-cut-record-is-not-a-deferral "" "$(wake_release_reasons alpha)"
# A RUNNING box's waits and due cuts are its own files, read live (#763
# round 5): the store's past-due copy of a cut the box already made, or a wait
# it already resumed, woke it every tick and never let it idle-stop.
HT_STATES=".release-due-o_r	o/r $(( $(date +%s) - 1 ))"$'\n.wait-o_r-7\to/r 7 h1 2026-10-23T10:00:00Z'
HT_PENDING=0; HT_HEAD=h1
t live-an-empty-live-read-is-no-due-cut "" "$(WAKE_STATES_LIVE_READ=1 WAKE_STATES_LIVE="" wake_release_reasons alpha)"
t live-an-empty-live-read-is-no-wait "" "$(WAKE_STATES_LIVE_READ=1 WAKE_STATES_LIVE="" wake_wait_reasons alpha)"
t live-the-boxs-own-due-cut-is-a-reason "release#o/r -" "$(WAKE_STATES_LIVE_READ=1 WAKE_STATES_LIVE=".release-due-o_r	o/r 1" wake_release_reasons alpha)"
t live-the-prefix-picks-only-its-files "" "$(WAKE_STATES_LIVE_READ=1 WAKE_STATES_LIVE=".release-due-o_r	o/r 1" wake_wait_reasons alpha)"
t live-no-live-read-falls-back-to-the-store "release#o/r -" "$(WAKE_STATES_LIVE="" wake_release_reasons alpha)"
# What a passed reason rests on (#763 round 6).
HT_CTX_ROWS=$'I 5 2026-10-23T10:00:00Z ready -\nP 7 2026-10-23T10:00:00Z me 0 - conflict red\nP 8 2026-10-23T10:00:00Z me 0 -\nP 9 2026-10-23T10:00:00Z other 0 - ok green'
t ctx-a-pr-rests-on-its-merge-state-and-checks "conflict/red" "$(wake_reason_ctx me "$HT_CTX_ROWS" 'pr#o/r#7')"
t ctx-a-short-row-reads-as-unknown "-/-" "$(wake_reason_ctx me "$HT_CTX_ROWS" 'pr#o/r#8')"
t ctx-a-ready-issue-rests-on-the-members-own-prs "7,8" "$(wake_reason_ctx me "$HT_CTX_ROWS" 'ready#o/r#5')"
t ctx-no-pr-of-mine-is-nothing "-" "$(wake_reason_ctx nobody "$HT_CTX_ROWS" 'ready#o/r#5')"
# #981: a review# rests on the reviewer's own grade, the last column — not
# the coarse check column, which counts housekeeping's cancelled runs.
HT_CTX_RV=$'P 10 2026-10-23T10:00:00Z me 0 rv ok red - - pending\nP 11 2026-10-23T10:00:00Z me 0 rv ok ok'
t ctx-981-a-review-rests-on-the-reviewers-grade "pending" "$(wake_reason_ctx rv "$HT_CTX_RV" 'review#o/r#10')"
t ctx-981-a-short-row-review-rests-on-nothing "-" "$(wake_reason_ctx rv "$HT_CTX_RV" 'review#o/r#11')"
# A pr# rests on the gate's grade too: the builder's gate holds the panel
# request on it, so a stopped builder is woken when CI settles.
t ctx-981-a-pr-rests-on-the-gates-grade-too "ok/red/pending" "$(wake_reason_ctx me "$HT_CTX_RV" 'pr#o/r#10')"
t ctx-981-a-pr-with-no-grade-is-as-before "ok/ok" "$(wake_reason_ctx me "$HT_CTX_RV" 'pr#o/r#11')"
t ctx-other-reasons-rest-on-nothing "-" "$(wake_reason_ctx me "$HT_CTX_ROWS" 'attention#o/r#5')"
# The board read carries both, from gh's own fields.
# #981: the reviewer's column, through wake_board_rows' own --jq program:
# graded only on a ready PR waiting on a review request.
# shellcheck disable=SC2317  # the stub is reached only through the library
ht981_col() { # column pr-json -> that column of its row
  ( HT981_PR="$2"
    wake_gh() { local a prev="" q=""; for a in "$@"; do [ "$prev" = --jq ] && q="$a"; prev="$a"; done
      [ "$1" != pr ] || jq -r "$q" <<<"[$HT981_PR]"; }
    wake_board_rows o/r | awk -v c="$1" '$1 == "P" { print $c }' )
}
ht981_pr() { # draft requests-json rollup-json [updatedAt]
  jq -cn --argjson d "$1" --argjson q "$2" --argjson r "$3" --arg u "${4:-T}" '{number:40,updatedAt:$u,author:{login:"au"},isDraft:$d,
    reviewRequests:$q,mergeable:"MERGEABLE",statusCheckRollup:$r,labels:[],body:""}'
}
ht981_run() { # workflow name status conclusion [startedAt]
  jq -cn --arg w "$1" --arg n "$2" --arg s "$3" --arg c "$4" --arg t "${5:-}" \
    '{__typename:"CheckRun",workflowName:$w,name:$n,status:$s,conclusion:(if $c == "" then null else $c end),startedAt:(if $t == "" then null else $t end)}'
}
HT981_Q='[{"login":"rv"}]'
HT981_SKIP="$(ht981_run ci ci-shell COMPLETED SKIPPED 2026-12-01T09:00:00Z)"
HT981_GUARD="$(ht981_run checks guards COMPLETED SUCCESS 2026-12-01T09:00:00Z)"
HT981_QUEUED="$(ht981_run ci ci-shell QUEUED '')"
HT981_PASS="$(ht981_run ci ci-shell COMPLETED SUCCESS 2026-12-01T10:00:00Z)"
HT981_FAIL="$(ht981_run ci ci-shell COMPLETED FAILURE 2026-12-01T10:00:00Z)"
HT981_HKX="$(ht981_run housekeeping labels COMPLETED CANCELLED 2026-12-01T10:00:00Z)"
HT981_HKRUN="$(ht981_run housekeeping labels IN_PROGRESS '' 2026-12-01T10:00:00Z)"
ht981_rv() { ht981_col 11 "$(ht981_pr "${2:-false}" "${3:-$HT981_Q}" "$1")"; }
t board-981-queued-run-is-pending pending "$(ht981_rv "[$HT981_SKIP,$HT981_GUARD,$HT981_QUEUED]")"
t board-981-passed-run-is-green green "$(ht981_rv "[$HT981_SKIP,$HT981_GUARD,$HT981_PASS]")"
t board-981-failed-run-is-red red "$(ht981_rv "[$HT981_GUARD,$HT981_FAIL]")"
t board-981-a-superseded-cancel-is-not-red green \
  "$(ht981_rv "[$(ht981_run ci ci-shell COMPLETED CANCELLED 2026-12-01T09:59:00Z),$HT981_PASS]")"
t board-981-status-pending pending "$(ht981_rv '[{"__typename":"StatusContext","context":"ext","state":"PENDING"}]')"
t board-981-status-expected pending "$(ht981_rv '[{"__typename":"StatusContext","context":"ext","state":"EXPECTED"}]')"
t board-981-skipped-only-is-not-run notrun "$(ht981_rv "[$HT981_SKIP]")"
t board-981-housekeeping-is-not-ci "notrun notrun" "$(ht981_rv "[$HT981_HKRUN]") $(ht981_rv "[$HT981_HKX]")"
# The coarse column reads housekeeping's cancelled run red; the reviewer's
# grade does not (the LOW the reviewer's context once read).
t board-981-coarse-red-is-not-the-reviewers "red green" \
  "$(ht981_col 8 "$(ht981_pr false "$HT981_Q" "[$HT981_GUARD,$HT981_HKX]")") $(ht981_rv "[$HT981_GUARD,$HT981_HKX]")"
# Every ready PR is graded: the builder's own gate holds its panel request
# on the same grade before any review is requested.
t board-981-a-ready-pr-without-requests-is-graded pending "$(ht981_rv "[$HT981_QUEUED]" false '[]')"
# Red first: a failed check beside a running one is the builder's work.
t board-981-red-before-pending red "$(ht981_rv "[$HT981_GUARD,$HT981_FAIL,$(ht981_run checks lint QUEUED '')]")"
# A head where nothing ran reads `none` once it is older than the gate's
# grace (the box has stopped waiting), so the context moves and a stopped
# box is woken for it; a fresh one still reads notrun.
t board-981-not-run-past-the-grace-is-none "none notrun" \
  "$(ht981_col 11 "$(ht981_pr false "$HT981_Q" "[$HT981_SKIP]" 2020-01-01T00:00:00Z)") $(ht981_col 11 "$(ht981_pr false "$HT981_Q" "[$HT981_SKIP]" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")")"
t board-981-the-grace-is-the-gates "notrun" \
  "$(READY_CI_GRACE_SECONDS=999999999 ht981_col 11 "$(ht981_pr false "$HT981_Q" "[$HT981_SKIP]" 2020-01-01T00:00:00Z)")"
t board-981-a-draft-no-grade - "$(ht981_rv "[$HT981_QUEUED]" true)"
t board-981-the-check-column-is-red-or-ok ok "$(ht981_col 8 "$(ht981_pr false "$HT981_Q" "[$HT981_QUEUED]")")"
t board-read-asks-for-merge-state-and-checks 1 "$(grep -c 'json number,updatedAt,author,isDraft,reviewRequests,mergeable,statusCheckRollup' "$ROOT/shared/lib/host/wake.sh")"
# The attention label is the conf's too.
t attention-a-renamed-label-is-read 1 "$(LABEL_ATTENTION=atencion wake_reasons builder me o/r 'I 9 2026-10-23T10:00:00Z atencion me' | grep -c '^attention#o/r#9 ')"
t attention-the-default-name-is-not-read-when-renamed 0 "$(LABEL_ATTENTION=atencion wake_reasons builder me o/r 'I 9 2026-10-23T10:00:00Z attention me' | grep -c '^attention#')"

# ── crew tick, end to end: shims for box and gh, a real store ─────────────
# shellcheck source=shared/lib/platform.sh
source "$ROOT/shared/lib/platform.sh"
export CREW_PLATFORM_BOX_MIN
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
CLI="$ROOT/cli/crew"
CONF="$TMP/conf"; SHIM="$TMP/shim"; STATE="$TMP/state"; HT_STATE="$STATE"; export HT_STATE
mkdir -p "$CONF" "$SHIM" "$STATE"
cp "$ROOT/examples/fleet.conf" "$ROOT/examples/notify-repos.txt" "$ROOT/examples/doctrine.conf" "$CONF/"
printf 'o/r\n' >"$CONF/repos.txt"
cat >"$CONF/fleet.roster" <<'EOF'
alpha claude builder
beta  codex  reviewer
gamma claude triage
EOF
# The box shim: states in files, every call recorded, exec answers the three
# reads the tick makes (the full probe for a drain, .idle-ticks, the wake)
# and records what the wake wrote.
cat >"$SHIM/box" <<'EOF'
#!/usr/bin/env bash
set -u
cmd="${1:-}"; shift || true
state_of() { cat "$HT_STATE/$1.state" 2>/dev/null || echo stopped; }
case "$cmd" in
  --version|-V) printf 'box %s (/opt/box/versions/%s)\n' "$CREW_PLATFORM_BOX_MIN" "$CREW_PLATFORM_BOX_MIN" ;;
  list)
    if [ "${1:-}" = --json ]; then
      printf '['; sep=""
      for n in alpha beta gamma; do printf '%s{"name":"%s","state":"%s"}' "$sep" "$n" "$(state_of "$n")"; sep=,; done
      printf ']\n'
    else printf 'NAME\nalpha\nbeta\ngamma\n'; fi ;;
  info) printf '[{"name":"%s","status":"%s"}]\n' "$1" "$(state_of "$1")" ;;
  start) echo "start $1" >>"$HT_STATE/calls"; echo running >"$HT_STATE/$1.state" ;;
  down)  echo "down $1" >>"$HT_STATE/calls"; [ "${HT_DOWN_FAIL:-}" != "$1" ] || exit 1; echo stopped >"$HT_STATE/$1.state" ;;
  # box's incus passthrough (#898): a member's freeze, thaw and kill.
  incus)
    n="$1"; shift 2; echo "incus $n $*" >>"$HT_STATE/calls"
    case "$*" in
      pause) [ "$(state_of "$n")" = running ] || exit 1; echo frozen >"$HT_STATE/$n.state" ;;
      start) echo running >"$HT_STATE/$n.state" ;;
      "stop --force") echo stopped >"$HT_STATE/$n.state" ;;
    esac ;;
  exec)
    name="$1"; script="${*: -1}"
    case "$script" in *'---CREDENTIALS_SH---'*|*'---CREDENTIALS_REMOVE_SH---'*|*'---RELEASE_CLAIMS_SH---'*) ;; *) cat >/dev/null ;; esac
    [ "$(state_of "$name")" = running ] || { echo "Error: instance is not running" >&2; exit 1; }
    case "$script" in
      true) exit 0 ;;
      # A login removed (#898): the service arrives as stdin.
      *'---CREDENTIALS_REMOVE_SH---'*)
        IFS= read -r svc; echo "logout $name $svc" >>"$HT_STATE/calls"; echo "$svc: removed — the box has no login" ;;
      # An unhire's claims (#898): the repositories and labels arrive as stdin.
      *'---RELEASE_CLAIMS_SH---'*)
        cat >"$HT_STATE/$name.release-input"; echo "release $name" >>"$HT_STATE/calls"
        echo "  o/r#12: released — back to ready"; echo "released 1 kept 0" ;;
      # The credentials shell (#765): the header is logged, the secret kept
      # apart — it must arrive as stdin and nowhere else.
      *'---CREDENTIALS_EXPORT_SH---'*)
        if [ -f "$HT_STATE/$name.creds-export" ]; then cat "$HT_STATE/$name.creds-export"; else echo "CREDS1 - -"; fi; exit 0 ;;
      *'---CREDENTIALS_SH---'*)
        IFS= read -r header; cat >"$HT_STATE/$name.secret"
        echo "login $name $header" >>"$HT_STATE/calls"
        case "$header" in
          "gh token") echo "gh: set — logged in as dan-claude-bot" ;;
          "agent oauth-token") echo "agent: oauth-token set (claude) — it cannot be checked locally; the next session is the test" ;;
          *) echo "credentials: nothing set" >&2; exit 2 ;;
        esac ;;
      # Is it hired (the agent half of crew login asks first)?
      *'test -r ~/duty/conf/instance.conf'*)
        [ ! -e "$HT_STATE/$name.mute" ] || exit 1
        if [ -e "$HT_STATE/$name.unhired" ]; then echo unhired; else echo hired; fi ;;
      # The probe first: its file list names .idle-ticks and .wake-reason too.
      *'echo "::logstart"'*) echo "drain $name" >>"$HT_STATE/calls"; cat "$HT_STATE/$name.record" ;;
      *'.wake-reason'*) echo "wake $name $(printf '%s' "$script" | sed -n "s/.*printf '%s\\\\n' '\([^']*\)'.*/\1/p")" >>"$HT_STATE/calls" ;;
      # The live waits and due cuts a running box answers (#763 round 5).
      *'.release-due-*'*) echo "states $name" >>"$HT_STATE/calls"; cat "$HT_STATE/$name.live" 2>/dev/null; exit 0 ;;
      *'.idle-ticks'*) cat "$HT_STATE/$name.idle" 2>/dev/null || echo 0 ;;
      # The live ledger read a running box answers (#763 round 4).
      *'.seen-'*) echo "ledger $name" >>"$HT_STATE/calls"; cat "$HT_STATE/$name.ledger" 2>/dev/null ;;
      # The busy probe the stop path makes: `<box>.lock` names a held lock.
      *'flock -n "$lock" true'*) echo "probe $name" >>"$HT_STATE/calls"; if [ -s "$HT_STATE/$name.lock" ]; then echo "busy $(cat "$HT_STATE/$name.lock")"; else echo "idle 0"; fi ;;
      *'CREW-FLOOR-PAUSED'*) echo "crontab $name" >>"$HT_STATE/calls"; echo "paused 1" ;;
      # The wake's re-stage (#886): bxput's writes, the seed sweep, then the
      # in-box convergence, which says a diverged copy when told to.
      *'.crew-stage.XXXXXX'*) cat >/dev/null; exit 0 ;;
      *'rm -rf ~/duty/.crew-seed-agents'*) exit 0 ;;
      *'registry-sync.sh'*) echo "restage $name" >>"$HT_STATE/calls"
        [ ! -e "$HT_STATE/$name.diverged" ] || echo "crew: $name: repos.txt diverged from its last transported value — LEFT UNCHANGED" ;;
      *) exit 1 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$SHIM/box"
# The gh shim: the board, per fixture file; a missing fixture is an API failure.
cat >"$SHIM/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "auth status") [ -z "${HT_GH_DEAD:-}" ] || exit 1; exit 0 ;;
  "issue list") cat "$HT_STATE/board.issues" 2>/dev/null || exit 1 ;;
  "pr list")    cat "$HT_STATE/board.prs" 2>/dev/null || { echo "GraphQL: Resource not accessible by integration (repository.pullRequests.nodes.0.statusCheckRollup.nodes.0)" >&2; exit 1; } ;;
  "api graphql") cat "$HT_STATE/board.discs" 2>/dev/null || exit 1 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$SHIM/gh"
ht_board() {  # ht_board <issues> <prs> <discs>
  printf '%s\n' "$1" >"$HT_STATE/board.issues"; printf '%s\n' "$2" >"$HT_STATE/board.prs"; printf '%s\n' "$3" >"$HT_STATE/board.discs"
}
# The host the scheduler weighs (#935): fixed, so the suite reads the same on
# any machine — 64 GiB, all of it available, 16 CPUs — and its own state dir.
export CREW_HOST_MEM_BYTES=$((64 * 1024 ** 3)) CREW_HOST_MEM_AVAILABLE_BYTES=$((64 * 1024 ** 3)) CREW_HOST_CPUS=16
export CREW_HOST_STATE_DIR="$TMP/hoststate"
run_crew() { env CREW_CONFIG_DIR="$CONF" HT_STATE="$STATE" PATH="$SHIM:$PATH" bash "$CLI" "$@"; }
capture() { OUT="$(run_crew "$@" 2>&1)"; RC=$?; [ -z "${HT_DEBUG:-}" ] || printf "### crew %s (rc %s)\n%s\n" "$*" "$RC" "$OUT" >>"$HT_DEBUG"; }
calls() { grep -c "^$1" "$STATE/calls" 2>/dev/null || true; }
# A record that lands alpha's identity and an empty ledger in the store.
ht_record() {  # ht_record <box> <login> [ledger-line] [idle-ticks]
  {
    printf '::engine 9.9.9\n::integrity current\n::agent claude\n::uptime 1\n::now 2026-10-23T12:00:00Z\n'
    printf '::tickhealthstart\n::tickhealthend\n::tickage 30\n::gh nofail\n::vendor nofail\n::suppression \n::limitdropped 0\n::limitstart\n::limitend\n::cron 1\n::paused 0\n::vitals \n'
    printf '::logstart\n2026-10-23T11:00:00Z duty run start\n%s::logend\n' "${HT_LOG_LINE:+2026-10-23T11:00:01Z $HT_LOG_LINE
}"
    printf '::statefiles .identity .seen-build%s%s\n::filestart .identity\n%s\n::fileend\n' "${4:+ .idle-ticks}" "${HT_EXTRA_FILE:+ $HT_EXTRA_FILE}" "$2"
    printf '::filestart .seen-build\n%s\n::fileend\n' "${3:-}"
    [ -z "${4:-}" ] || printf '::filestart .idle-ticks\n%s\n::fileend\n' "$4"
    [ -z "${HT_EXTRA_FILE:-}" ] || printf '::filestart %s\n%s\n::fileend\n' "$HT_EXTRA_FILE" "$HT_EXTRA_BODY"
    if [ -n "${HT_LOG_LINE:-}" ]; then
      printf '::logfrom 1\n::logtotal 2\n::filestart duty.log\n2026-10-23T11:00:00Z duty run start\n2026-10-23T11:00:01Z %s\n::fileend\n' "$HT_LOG_LINE"
    else
      printf '::logfrom 1\n::logtotal 1\n::filestart duty.log\n2026-10-23T11:00:00Z duty run start\n::fileend\n'
    fi
  } >"$STATE/$1.record"
  CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" ingest --box "$1" <"$STATE/$1.record" >/dev/null
}
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" init >/dev/null
ht_record alpha dan-claude-bot
ht_record beta codex-bot
ht_record gamma triage-bot
ht_board 'I 12 2026-10-23T10:00:00Z ready -' 'P 20 2026-10-23T11:00:00Z someone 0 codex-bot' 'D 5 2026-10-23T06:00:00Z'
printf 'FLEET_MAX_RUNNING=2\nIDLE_TICKS_BEFORE_STOP=2\nHOST_TICK_READY_S=10\n' >>"$CONF/fleet.conf"

# (1) a first tick: the builder has a ready issue, the reviewer a request, triage the board
: >"$STATE/calls"
capture tick
t tick-exits-0 0 "$RC"
t tick-starts-the-builder-for-the-ready-issue 1 "$(grep -c 'alpha: starting why=ready#o/r#12' <<<"$OUT")"
t tick-starts-the-reviewer-for-its-request 1 "$(grep -c 'beta: starting why=review#o/r#20' <<<"$OUT")"
t tick-holds-triage-at-the-cap 1 "$(grep -c 'gamma: held — 2 of 2 boxes running; why=board#o/r' <<<"$OUT")"
t tick-started-two-boxes 2 "$(calls 'start ')"
t tick-hands-each-box-its-why "wake alpha ready#o/r#12|wake beta review#o/r#20" "$(grep '^wake ' "$STATE/calls" | sort | paste -sd'|' -)"
t tick-records-the-digest-for-the-woken 2 "$(find "$CONF/store/wake" -name 'alpha.o_r.digest' -o -name 'beta.o_r.digest' | wc -l | tr -d ' ')"
t tick-does-not-record-the-held-members-digest 0 "$(find "$CONF/store/wake" -name 'gamma.*' | wc -l | tr -d ' ')"
t tick-summary-line 1 "$(grep -c '^tick: started 2, woke 0, held 1, stopped 0, vetoed 0, nothing-for 0; running 2 of 2$' <<<"$OUT")"

# (2) the board did not move: nothing starts, nothing wakes; idle boxes stop
: >"$STATE/calls"
printf '2\n' >"$STATE/alpha.idle"; printf '1\n' >"$STATE/beta.idle"
capture tick
t tick-an-unchanged-board-restarts-nobody-who-saw-it 0 "$(( $(calls 'start alpha') + $(calls 'start beta') ))"
t tick-an-idle-box-is-drained-then-stopped "drain alpha|down alpha" "$(grep -E '^(drain|down) ' "$STATE/calls" | paste -sd'|' -)"
t tick-a-box-under-the-threshold-stays "1" "$(grep -c 'beta: idle 1/2' <<<"$OUT")"
t tick-the-held-member-starts-once-there-is-room 1 "$(grep -c 'gamma: starting why=board#o/r' <<<"$OUT")"

# (3) the store's memory vetoes: alpha has seen #12 at its timestamp
ht_board 'I 12 2026-10-23T10:00:00Z ready -' '' ''
ht_record alpha dan-claude-bot 'o/r#12 2026-10-23T10:00:00Z'
rm -f "$CONF/store/wake"/alpha.*; echo stopped >"$STATE/alpha.state"
: >"$STATE/calls"
capture tick
t tick-a-seen-item-is-vetoed-and-named 1 "$(grep -c 'alpha: veto ready#o/r#12:seen' <<<"$OUT")"
t tick-a-vetoed-member-is-not-started 0 "$(calls 'start alpha')"

# (4) a member's intent (#898): the tick obeys it and nothing else.
ht_board 'I 13 2026-10-23T13:00:00Z ready -' '' ''
rm -f "$CONF/store/wake"/alpha.*
echo stopped >"$STATE/alpha.state"
capture stop alpha
t stop-exits-0 0 "$RC"
t stop-writes-the-intent stopped "$(cut -d' ' -f1 "$CONF/store/intent/alpha" 2>/dev/null)"
t stop-on-a-stopped-box-says-held 1 "$(grep -c 'alpha: held (stopped) — the host tick will not start it' <<<"$OUT")"
: >"$STATE/calls"
capture tick
t tick-never-starts-a-stopped-member 1 "$(grep -c 'alpha: stopped by the operator — left alone' <<<"$OUT")"
t tick-stopped-member-start-count 0 "$(calls 'start alpha')"
t tick-stopped-member-board-is-not-marked-seen 0 "$(find "$CONF/store/wake" -name 'alpha.*' | wc -l | tr -d ' ')"
capture status
t status-leads-with-the-hold 1 "$(grep -c 'alpha .*stopped by operator — Start lifts it' <<<"$OUT")"
: >"$STATE/calls"
capture start alpha
t start-exits-0 0 "$RC"
t start-lifts-the-intent no "$([ -e "$CONF/store/intent/alpha" ] && echo yes || echo no)"
t start-brings-the-box-up 1 "$(calls 'start alpha')"
t start-restores-its-crontab 1 "$(calls 'crontab alpha')"
t start-starts-no-session 0 "$(calls 'wake alpha')"
# A legacy pause marker (pre-#898) holds as a stop, and resume lifts it.
echo stopped >"$STATE/alpha.state"; mkdir -p "$CONF/store/paused"; date -u '+%Y-%m-%dT%H:%M:%SZ' >"$CONF/store/paused/alpha"
: >"$STATE/calls"
capture tick
t tick-a-legacy-pause-marker-holds-as-stopped 1 "$(grep -c 'alpha: stopped by the operator — left alone' <<<"$OUT")"
capture resume alpha
t resume-on-a-legacy-stop-is-start 1 "$(grep -c 'alpha: it is stopped, not paused — resuming it is Start' <<<"$OUT")"
t resume-on-a-legacy-stop-removes-the-marker no "$([ -e "$CONF/store/paused/alpha" ] && echo yes || echo no)"
# A graceful stop on a member mid-run: it finishes, then the tick stops it.
echo running >"$STATE/alpha.state"; printf 'held 40\n' >"$STATE/alpha.lock"; : >"$STATE/calls"
capture stop alpha
t stop-mid-run-is-stopping 1 "$(grep -c 'alpha: stopping — it finishes the run it is in' <<<"$OUT")"
t stop-mid-run-records-stopping stopping "$(cut -d' ' -f4 "$CONF/store/intent/alpha")"
t stop-mid-run-comments-its-crontab 1 "$(calls 'crontab alpha')"
t stop-mid-run-does-not-stop-the-box 0 "$(calls 'down alpha')"
: >"$STATE/calls"
capture tick
t tick-a-stopping-member-finishes-its-run 1 "$(grep -c 'alpha: stopped — finishing the run it is in' <<<"$OUT")"
t tick-a-stopping-member-is-not-stopped-mid-run 0 "$(calls 'down alpha')"
: >"$STATE/alpha.lock"; : >"$STATE/calls"
capture tick
t tick-a-stopping-member-is-drained-and-stopped-once-idle "drain alpha|down alpha" "$(grep -E '^(drain|down) alpha' "$STATE/calls" | paste -sd'|' -)"
t tick-the-stopping-flag-is-cleared stopped "$(cut -d' ' -f1,4 "$CONF/store/intent/alpha" | tr -d ' ')"
t tick-a-stopped-member-stays-held-after 1 "$([ -e "$CONF/store/intent/alpha" ] && echo 1 || echo 0)"
# --force ends the run now.
rm -f "$CONF/store/intent/alpha"; echo running >"$STATE/alpha.state"; printf 'held 40\n' >"$STATE/alpha.lock"; : >"$STATE/calls"
capture stop alpha --force
t stop-force-ends-the-run-now-with-incus-stop-force 1 "$(calls 'incus alpha stop --force')"
t stop-force-execs-nothing-into-the-box-first 0 "$(( $(calls 'crontab alpha') + $(calls 'drain alpha') + $(calls 'probe alpha') ))"
t stop-force-says-so 1 "$(grep -c 'alpha: stopped (force) — its session ended where it stood' <<<"$OUT")"
t stop-force-leaves-it-held stopped "$(cut -d' ' -f1,4 "$CONF/store/intent/alpha" | tr -d ' ')"
# A graceful stop that does not take never becomes a kill (#486 D1).
rm -f "$CONF/store/intent/alpha"; echo running >"$STATE/alpha.state"; : >"$STATE/alpha.lock"; : >"$STATE/calls"
HT_DOWN_FAIL=alpha capture stop alpha
t stop-a-graceful-stop-that-fails-is-said 1 "$(grep -c "alpha: stop FAILED — it did not stop gracefully; 'crew stop alpha --force' ends it" <<<"$OUT")"
t stop-a-graceful-stop-that-fails-never-forces 0 "$(calls 'incus alpha')"
t stop-a-graceful-stop-that-fails-still-holds stopped "$(cut -d' ' -f1 "$CONF/store/intent/alpha")"
# A paused member is thawed, then stopped gracefully.
rm -f "$CONF/store/intent/alpha"; echo frozen >"$STATE/alpha.state"; : >"$STATE/calls"
capture stop alpha
t stop-a-paused-member-is-thawed-then-stopped-gracefully "incus alpha start|down alpha" "$(grep -E '^(incus alpha|down alpha)' "$STATE/calls" | paste -sd'|' -)"
: >"$STATE/alpha.lock"
# Pause freezes a running member; resume thaws the same session.
rm -f "$CONF/store/intent/alpha"; echo running >"$STATE/alpha.state"; : >"$STATE/calls"
capture pause alpha
t pause-exits-0 0 "$RC"
t pause-freezes-the-box 1 "$(calls 'incus alpha pause')"
t pause-writes-the-intent paused "$(cut -d' ' -f1 "$CONF/store/intent/alpha")"
echo stopped >"$STATE/beta.state"
capture pause beta
t pause-refuses-a-stopped-member 1 "$RC"
t pause-on-a-stopped-member-says-why 1 "$(grep -c 'only a running member can be paused' <<<"$OUT")"
: >"$STATE/calls"
capture tick
t tick-leaves-a-paused-member-frozen 1 "$(grep -c 'alpha: paused since .* — left frozen' <<<"$OUT")"
t tick-a-frozen-member-is-not-thawed-or-stopped 0 "$(( $(calls 'incus alpha start') + $(calls 'down alpha') ))"
capture status
t status-a-frozen-member-reads-paused 1 "$(grep -c 'alpha *paused .*paused by operator since' <<<"$OUT")"
capture resume alpha
t resume-thaws-the-box 1 "$(calls 'incus alpha start')"
t resume-lifts-the-intent no "$([ -e "$CONF/store/intent/alpha" ] && echo yes || echo no)"
t resume-says-the-session-continues 1 "$(grep -c 'alpha: resumed — its session continues where it was' <<<"$OUT")"
# A freeze lost to a host restart: the box is stopped, the member held as stopped.
capture pause alpha
echo stopped >"$STATE/alpha.state"; : >"$STATE/calls"
capture tick
t tick-a-lost-freeze-is-said 1 "$(grep -c 'alpha: paused, but the box is stopped — its frozen state did not survive' <<<"$OUT")"
t tick-a-lost-freeze-holds-as-stopped stopped "$(cut -d' ' -f1 "$CONF/store/intent/alpha")"
t tick-a-lost-freeze-is-not-started 0 "$(calls 'start alpha')"
rm -f "$CONF/store/intent/alpha"
# A frozen box counts toward the cap: it keeps its memory.
printf 'FLEET_MAX_RUNNING=1\n' >>"$CONF/fleet.conf"
echo frozen >"$STATE/alpha.state"; printf 'paused 2026-10-23T12:00:00Z op\n' >"$CONF/store/intent/alpha"
echo stopped >"$STATE/beta.state"; echo stopped >"$STATE/gamma.state"
ht_board 'P 22 2026-10-23T16:30:00Z someone 0 codex-bot' '' ''
rm -f "$CONF/store/wake"/beta.*; : >"$STATE/calls"
capture tick
t tick-a-frozen-member-holds-its-place-on-the-cap 1 "$(grep -c 'beta: held — 1 of 1 boxes running' <<<"$OUT")"
printf 'FLEET_MAX_RUNNING=2\n' >>"$CONF/fleet.conf"
rm -f "$CONF/store/intent/alpha"; echo stopped >"$STATE/alpha.state"
# Unhire: claims back as the member, disarmed, stopped, kept; hire brings it back.
echo running >"$STATE/alpha.state"; : >"$STATE/calls"
capture unhire alpha
t unhire-exits-0 0 "$RC"
t unhire-hands-the-claims-back 1 "$(calls 'release alpha')"
t unhire-reads-the-fleets-repositories-and-labels "o/r|--|claimed ready" "$(paste -sd'|' "$STATE/alpha.release-input")"
t unhire-says-each-release 1 "$(grep -c 'alpha: o/r#12: released — back to ready' <<<"$OUT")"
t unhire-disarms-and-stops "crontab alpha|drain alpha|down alpha" "$(grep -E '^(crontab|drain|down) alpha' "$STATE/calls" | paste -sd'|' -)"
t unhire-writes-off-duty off-duty "$(cut -d' ' -f1,4 "$CONF/store/intent/alpha" | tr -d ' ')"
: >"$STATE/calls"
capture tick
t tick-never-starts-an-off-duty-member 1 "$(grep -c 'alpha: off-duty by the operator — left alone' <<<"$OUT")"
capture start alpha
t start-refuses-an-off-duty-member 1 "$RC"
t start-on-off-duty-names-hire 1 "$(grep -c "crew hire alpha" <<<"$OUT")"
: >"$STATE/calls"
capture unhire alpha
t unhire-an-off-duty-member-is-a-no-op 1 "$(grep -c 'alpha: off duty already' <<<"$OUT")"
t unhire-again-starts-nothing 0 "$(( $(calls 'start alpha') + $(calls 'release alpha') ))"
capture up
t up-leaves-an-off-duty-member-alone 1 "$(grep -c 'alpha: off-duty by the operator — left alone' <<<"$OUT")"
# A stopped member unhired is started once, to hand its claims back as itself.
rm -f "$CONF/store/intent/alpha"; echo stopped >"$STATE/alpha.state"; : >"$STATE/calls"
capture unhire alpha --logout
t unhire-a-stopped-member-starts-it-once "start alpha|crontab alpha|release alpha" "$(grep -E '^(start|crontab|release) alpha' "$STATE/calls" | paste -sd'|' -)"
t unhire-logout-removes-every-login "logout alpha agent|logout alpha gh|logout alpha tg" "$(grep '^logout alpha' "$STATE/calls" | sort | paste -sd'|' -)"
t unhire-ends-stopped stopped "$(cat "$STATE/alpha.state")"
rm -f "$CONF/store/intent/alpha" "$CONF/store/logout"/alpha.*
# Logout: the login removed from a running box; the tick does not wake it.
echo running >"$STATE/alpha.state"; : >"$STATE/calls"
capture logout alpha agent
t logout-exits-0 0 "$RC"
t logout-removes-the-login-from-the-box 1 "$(calls 'logout alpha agent')"
t logout-records-it applied "$(cut -d' ' -f2 "$CONF/store/logout/alpha.agent")"
ht_board 'I 17 2026-10-23T17:00:00Z ready -' '' ''
rm -f "$CONF/store/wake"/alpha.*; printf '0\n' >"$STATE/alpha.idle"; : >"$STATE/calls"
capture tick
t tick-a-member-with-no-agent-login-is-not-woken 1 "$(grep -c 'alpha: no agent login (removed by the operator) — not woken' <<<"$OUT")"
t tick-no-wake-without-a-login 0 "$(calls 'wake alpha')"
t tick-its-board-stays-unread 0 "$(find "$CONF/store/wake" -name 'alpha.*' | wc -l | tr -d ' ')"
# A login on a stopped box is owed, and applied at its next start.
rm -f "$CONF/store/logout"/alpha.*; echo stopped >"$STATE/alpha.state"; : >"$STATE/calls"
capture logout alpha gh
t logout-on-a-stopped-box-is-owed owed "$(cut -d' ' -f2 "$CONF/store/logout/alpha.gh")"
t logout-on-a-stopped-box-touches-nothing 0 "$(calls 'logout alpha')"
capture start alpha
t start-applies-an-owed-logout-first 1 "$(calls 'logout alpha gh')"
t start-marks-the-owed-logout-applied applied "$(cut -d' ' -f2 "$CONF/store/logout/alpha.gh")"
rm -f "$CONF/store/logout"/alpha.* "$CONF/store/intent"/*
echo stopped >"$STATE/alpha.state"
ht_board 'I 13 2026-10-23T13:00:00Z ready -' '' ''

# (5) dry run acts on nothing
echo stopped >"$STATE/alpha.state"; echo stopped >"$STATE/gamma.state"; rm -f "$CONF/store/wake"/alpha.*; : >"$STATE/calls"
capture tick --dry-run
t tick-dry-run-says-what-it-would-start 1 "$(grep -c 'alpha: starting why=ready#o/r#13' <<<"$OUT")"
t tick-dry-run-starts-nothing 0 "$(calls 'start ')"
t tick-dry-run-records-no-digest 0 "$(find "$CONF/store/wake" -name 'alpha.*' 2>/dev/null | wc -l | tr -d ' ')"

# (6) an unreadable board is no change, said once
rm -f "$STATE/board.prs"; : >"$STATE/calls"
capture tick
t tick-an-unreadable-board-is-no-change 1 "$(grep -c 'o/r: board unreadable this tick — no change assumed, and no box is stopped on a tick that could not see the board' <<<"$OUT")"
t tick-an-unreadable-board-names-the-read-and-githubs-reason 1 "$(grep -c '  o/r: the pull requests read failed: GraphQL: Resource not accessible by integration' <<<"$OUT")"
t tick-an-unreadable-board-starts-nothing 0 "$(calls 'start ')"
# ...and stops nothing: a blind tick must not read a dead board as a quiet fleet.
echo running >"$STATE/beta.state"; printf '5\n' >"$STATE/beta.idle"; : >"$STATE/calls"
capture tick
t tick-an-unreadable-board-stops-nobody 0 "$(calls 'down ')"
t tick-an-unreadable-board-says-why-it-did-not-stop 1 "$(grep -c 'beta: idle 5 ticks, but a board was unreadable this tick — not stopped on a blind tick' <<<"$OUT")"
# A host whose gh is not logged in is blind the same way, and says so.
: >"$STATE/calls"
HT_GH_DEAD=1 capture tick
t tick-a-logged-out-host-says-so 1 "$(grep -c 'gh is not logged in on this host' <<<"$OUT")"
t tick-a-logged-out-host-stops-nobody 0 "$(calls 'down ')"
t tick-a-logged-out-host-starts-nobody 0 "$(calls 'start ')"
# A board unreadable for TICK_BLIND_TICKS running ticks is a repository the
# host cannot read, not a hiccup: said, set aside, and the idle box is stopped
# (two blind ticks above, this is the third; the logged-out tick read no
# board). A readable board clears the count.
echo running >"$STATE/beta.state"; printf '5\n' >"$STATE/beta.idle"; : >"$STATE/calls"
capture tick
t tick-a-board-unreadable-for-three-ticks-is-set-aside 1 "$(grep -c 'o/r: board unreadable for 3 ticks — not holding the fleet for it' <<<"$OUT")"
t tick-a-set-aside-board-no-longer-holds-the-idle-stop 1 "$(calls 'down beta')"
t tick-the-blind-count-is-kept 3 "$(cat "$CONF/store/wake/o_r.unreadable")"
ht_board 'P 12 2026-10-23T12:00:00Z codex-bot 0 dan-claude-bot' '' ''
capture tick
t tick-a-readable-board-clears-the-blind-count no "$([ -e "$CONF/store/wake/o_r.unreadable" ] && echo yes || echo no)"
echo stopped >"$STATE/beta.state"; rm -f "$STATE/beta.idle"

# (7) a parked wait in the store wakes a stopped member when its checks conclude
ht_board 'I 99 2026-10-23T10:00:00Z needs-triage -' '' ''
{ printf '::engine 9.9.9\n::integrity current\n::agent claude\n::uptime 1\n::now 2026-10-23T12:00:00Z\n'
  printf '::tickhealthstart\n::tickhealthend\n::tickage 30\n::gh nofail\n::vendor nofail\n::suppression \n::limitdropped 0\n::limitstart\n::limitend\n::cron 1\n::paused 0\n::vitals \n'
  printf '::logstart\n2026-10-23T11:00:00Z duty run start\n::logend\n'
  printf '::statefiles .identity .wait-o_r-7\n::filestart .identity\ndan-claude-bot\n::fileend\n'
  printf '::filestart .wait-o_r-7\no/r 7 h1 2026-10-23T10:00:00Z\n::fileend\n'
  printf '::logfrom 1\n::logtotal 1\n::filestart duty.log\n2026-10-23T11:00:00Z duty run start\n::fileend\n'
} >"$STATE/alpha.record"
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" ingest --box alpha <"$STATE/alpha.record" >/dev/null
t store-states-lists-the-park ".wait-o_r-7	o/r 7 h1 2026-10-23T10:00:00Z" "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" states --box alpha --prefix .wait-)"
cat >"$SHIM/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "auth status") [ -z "${HT_GH_DEAD:-}" ] || exit 1; exit 0 ;;
  "issue list") cat "$HT_STATE/board.issues" 2>/dev/null || exit 1 ;;
  "pr list")    cat "$HT_STATE/board.prs" 2>/dev/null || exit 1 ;;
  "api graphql") cat "$HT_STATE/board.discs" 2>/dev/null || exit 1 ;;
  "pr view")    printf '{"headRefOid":"h1","statusCheckRollup":[%s]}\n' "${HT_PR_VIEW:-}" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$SHIM/gh"
echo stopped >"$STATE/alpha.state"; echo stopped >"$STATE/beta.state"; echo stopped >"$STATE/gamma.state"
rm -f "$CONF/store/wake"/alpha.*; : >"$STATE/calls"
HT_PR_VIEW='' capture tick
t tick-a-concluded-park-starts-the-member 1 "$(grep -c 'alpha: starting why=wait#o/r#7' <<<"$OUT")"
t tick-the-wake-names-the-park "wake alpha wait#o/r#7" "$(grep '^wake alpha' "$STATE/calls" | head -1)"

# (8) the store gives a member's memory back as files, and names the peaks
HT_EXPORT="$TMP/export"; rm -rf "$HT_EXPORT"
t store-export-writes-the-members-files 1 "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" export --box alpha --dir "$HT_EXPORT" >/dev/null; [ -f "$HT_EXPORT/.identity" ] && [ -f "$HT_EXPORT/.wait-o_r-7" ] && echo 1 || echo 0)"
t store-export-identity-round-trips dan-claude-bot "$(cat "$HT_EXPORT/.identity")"
# A box restored from its checkpoint and not yet given its memory back says
# so in its file list (`.memory-pending`): a full pull of it lands the log and
# holds every stored state file and ledger as it was — no week-old ledger
# written over the store's, no park pruned (#763 round 5).
{ printf '::engine 9.9.9\n::integrity current\n::agent claude\n::uptime 1\n::now 2026-10-23T12:00:00Z\n'
  printf '::tickhealthstart\n::tickhealthend\n::tickage 30\n::gh nofail\n::vendor nofail\n::suppression \n::limitdropped 0\n::limitstart\n::limitend\n::cron 1\n::paused 0\n::vitals \n'
  printf '::logstart\n2026-10-23T11:00:00Z duty run start\n::logend\n'
  printf '::statefiles .identity .memory-pending\n::filestart .identity\nold-login\n::fileend\n::filestart .memory-pending\n::fileend\n'
  printf '::logfrom 1\n::logtotal 2\n::filestart duty.log\n2026-10-23T11:00:00Z duty run start\n2026-10-23T12:30:00Z duty run start\n::fileend\n'
} >"$STATE/alpha.pending.record"
HT_PENDING_OUT="$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" ingest --box alpha <"$STATE/alpha.pending.record")"
t store-a-pending-pull-says-so 1 "$(grep -c 'memory pending' <<<"$HT_PENDING_OUT")"
t store-a-pending-pull-prunes-no-park ".wait-o_r-7	o/r 7 h1 2026-10-23T10:00:00Z" "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" states --box alpha --prefix .wait-)"
t store-a-pending-pull-writes-no-state-file dan-claude-bot "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" state --box alpha --name .identity)"
t store-the-marker-itself-is-never-stored 1 "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" state --box alpha --name .memory-pending >/dev/null 2>&1; echo $?)"
# The host's own hold does the same with no marker on the box (#763 round
# 6: the box's marker expires after its grace; a retried reset's hold does not).
sed 's/^::statefiles .identity .memory-pending$/::statefiles .identity/; /^::filestart .memory-pending$/{N;d}' "$STATE/alpha.pending.record" >"$STATE/alpha.held.record"
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box alpha
HT_HELD_OUT="$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" ingest --box alpha <"$STATE/alpha.held.record")"
t store-a-held-pull-says-so 1 "$(grep -c 'memory pending' <<<"$HT_HELD_OUT")"
t store-a-held-pull-prunes-no-park 1 "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" states --box alpha --prefix .wait- | grep -c .)"
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-release --box alpha
HT_HELD_OUT="$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" ingest --box alpha <"$STATE/alpha.held.record")"
t store-a-released-pull-lands-again 0 "$(grep -c 'memory pending' <<<"$HT_HELD_OUT")"
t store-a-released-pull-is-the-truth-again old-login "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" state --box alpha --name .identity)"
t store-a-hold-without-a-store-is-3 3 "$(CREW_CONFIG_DIR="$CONF" CREW_FLOOR_STORE="$TMP/no-store/fleet.sqlite" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box alpha 2>/dev/null; echo $?)"
t store-a-hold-never-creates-a-store 0 "$([ -e "$TMP/no-store/fleet.sqlite" ] && echo 1 || echo 0)"
# shellcheck disable=SC2016  # the literal text of probe.sh's list
t probe-ships-the-marker 1 "$(grep -cF '"$DUTY_DIR"/.memory-pending "$DUTY_DIR"/.mentions-since' "$ROOT/fleet-floor/server/probe.sh")"
t store-peaks-without-sessions-is-1 1 "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" peaks --box alpha >/dev/null 2>&1; echo $?)"

# ── #765 — crew login: a credential set from stdin, never read back ──────────
echo running >"$STATE/alpha.state"; echo stopped >"$STATE/beta.state"; : >"$STATE/calls"
OUT="$(printf 'ghp_SECRETTOKEN\n' | run_crew login alpha gh 2>&1)"; RC=$?
t login-gh-sets-and-says-the-login 0 "$RC"
t login-the-verdict-is-the-boxs "  alpha: gh: set — logged in as dan-claude-bot" "$OUT"
t login-the-header-names-service-and-kind 1 "$(grep -c '^login alpha gh token$' "$STATE/calls")"
t login-the-secret-arrives-as-stdin ghp_SECRETTOKEN "$(cat "$STATE/alpha.secret")"
t login-the-secret-is-in-no-argv 0 "$(grep -c SECRETTOKEN "$STATE/calls")"
t login-the-journal-names-who-and-what 1 "$(grep -c ' actor=cli:.* box=alpha service=gh kind=token ok=yes verdict=gh: set — logged in as dan-claude-bot$' "$CONF/.credentials-journal.log")"
t login-the-journal-never-holds-the-secret 0 "$(grep -c SECRETTOKEN "$CONF/.credentials-journal.log")"
OUT="$(printf 'sk-ant-oat01-SECRETAGENT\n' | run_crew login alpha agent 2>&1)"; RC=$?
t login-an-agent-defaults-to-its-first-kind 1 "$(grep -c '^login alpha agent oauth-token$' "$STATE/calls")"
t login-an-agent-verdict-is-said 0 "$RC"
touch "$STATE/alpha.unhired"
OUT="$(printf 'sk-x\n' | run_crew login alpha agent 2>&1)"; RC=$?
t login-an-unhired-box-is-told-the-order 1 "$(grep -c 'alpha is not hired yet — its agent credential is set against the profile hire installs: crew hire alpha, then crew login alpha agent' <<<"$OUT")"
t login-an-unhired-box-sets-nothing 1 "$RC"
rm -f "$STATE/alpha.unhired"
touch "$STATE/alpha.mute"
OUT="$(printf 'sk-x\n' | run_crew login alpha agent 2>&1)"; RC=$?
t login-a-box-that-does-not-answer-is-not-called-unhired 1 "$(grep -c 'alpha did not answer — nothing set' <<<"$OUT")"
rm -f "$STATE/alpha.mute"
OUT="$(printf 'x\n' | run_crew login alpha agent cookie 2>&1)"; RC=$?
t login-a-kind-the-agent-does-not-take-is-a-usage-error 2 "$RC"
t login-the-refusal-lists-the-kinds 1 "$(grep -c 'agent on alpha takes: oauth-token api-key credentials-json' <<<"$OUT")"
OUT="$(printf 'x\n' | run_crew login beta gh 2>&1)"; RC=$?
t login-a-stopped-box-is-refused 1 "$RC"
t login-a-stopped-box-is-said 1 "$(grep -c 'beta is not running — start it first' <<<"$OUT")"
OUT="$(printf '\n' | run_crew login alpha gh 2>&1)"; RC=$?
t login-nothing-read-sets-nothing 1 "$RC"
# A gold is cut credential-free: an agent login refuses it as gh's does
# (round 10) — the carry's export is the list of where credentials live.
echo running >"$STATE/alpha.state"; printf 'a banner\nCREDS1 Q1JFRFM= -\n' >"$STATE/alpha.creds-export"
OUT="$(run_crew gold alpha 2>&1)"; RC=$?
t gold-an-agent-credential-refuses-the-cut 1 "$RC"
t gold-the-refusal-names-it 1 "$(grep -c 'alpha holds credentials (an agent login or ~/.config/crew/credentials.env) — golds are cut PRE-login' <<<"$OUT")"
# A box whose export answered nothing (a login shell that died first), or
# said it could not read, is not a gold's to judge either (round 14).
: >"$STATE/alpha.creds-export"
OUT="$(run_crew gold alpha 2>&1)"; RC=$?
t gold-a-box-that-answers-nothing-refuses-the-cut 1 "$RC"
t gold-...-said-as-could-not-tell 1 "$(grep -c 'alpha: could not tell whether it holds credentials' <<<"$OUT")"
printf 'CREDS-FAIL credentials.env did not read\n' >"$STATE/alpha.creds-export"
OUT="$(run_crew gold alpha 2>&1)"; RC=$?
t gold-an-unreadable-env-refuses-the-cut 1 "$RC"
rm -f "$STATE/alpha.creds-export"
echo stopped >"$STATE/alpha.state"
OUT="$(run_crew gold alpha 2>&1)"; RC=$?
t gold-a-stopped-box-is-told-to-start 1 "$(grep -c 'alpha is not running — start it first (box start alpha)' <<<"$OUT")"
echo running >"$STATE/alpha.state"
t help-names-login 1 "$(run_crew help 2>&1 | grep -c "^  login  *Set a member's GitHub or agent credential")"

# --- wiring pins ----------------------------------------------------------------
t crontab-example-runs-the-host-tick 1 "$(grep -c 'crew tick' "$ROOT/shared/host-crontab.example")"
t the-floor-reads-the-one-pause-shell 1 "$(grep -c '_host_shell_block("PAUSE_SH")' "$ROOT/fleet-floor/server/floor/actions.py")"
t exactly-one-copy-of-the-pause-shell 1 "$(grep -rl "sed -E 's|^(\[^#\].\*tick" "$ROOT/shared" "$ROOT/cli" "$ROOT/fleet-floor/server" | wc -l | tr -d ' ')"
t help-names-the-tick 1 "$(run_crew help 2>&1 | grep -c '^  tick ')"


# ── the adversarial review's gaps (#763): a busy box, a frozen breaker, a pause that holds, triage's idle rule ──
ht_board 'I 12 2026-10-23T10:00:00Z ready -' '' ''
# alpha's ledger already holds #12 (a full pull is the truth, so the row is
# shipped again here): the board gives it no reason, which is what makes
# its idle counter the thing on trial.
ht_record alpha dan-claude-bot 'o/r#12 2026-10-23T10:00:00Z'; ht_record beta codex-bot; ht_record gamma triage-bot
rm -f "$CONF/store/wake"/* "$CONF/store/paused"/* "$CONF/store/intent"/* "$CONF/store/logout"/* "$STATE"/*.lock "$STATE"/*.idle
# (1) a running box past the idle threshold whose duty lock is HELD is never stopped
echo running >"$STATE/alpha.state"; echo stopped >"$STATE/beta.state"; echo stopped >"$STATE/gamma.state"
printf '4\n' >"$STATE/alpha.idle"; printf '90\n' >"$STATE/alpha.lock"
for n in alpha beta gamma; do printf 'x\n' >"$CONF/store/wake/$n.o_r.digest"; done
: >"$STATE/calls"
capture tick
t busy-an-idle-counter-past-the-threshold-is-probed 1 "$(calls 'probe alpha')"
t busy-a-held-lock-is-not-stopped 0 "$(calls 'down alpha')"
t busy-the-refusal-is-named 1 "$(grep -c 'alpha: idle 4 ticks, but a duty holds its lock (busy) — not stopped mid-session' <<<"$OUT")"
rm -f "$STATE/alpha.lock"; : >"$STATE/calls"
capture tick
t busy-once-idle-it-is-stopped "drain alpha|down alpha" "$(grep -E '^(drain|down) ' "$STATE/calls" | paste -sd'|' -)"
# (2) a breaker tripped in the store's copy vetoes only a RUNNING box: a
# stopped one is started for the work, and its own gate decides.
{ printf '::engine 9.9.9\n::integrity current\n::agent claude\n::uptime 1\n::now 2026-10-23T12:00:00Z\n'
  printf '::tickhealthstart\n::tickhealthend\n::tickage 30\n::gh nofail\n::vendor nofail\n::suppression \n::limitdropped 0\n::limitstart\n::limitend\n::cron 1\n::paused 0\n::vitals \n'
  printf '::logstart\n2026-10-23T11:00:00Z duty run start\n::logend\n'
  printf '::statefiles .identity .session-terminal.build\n::filestart .identity\ndan-claude-bot\n::fileend\n'
  printf '::filestart .session-terminal.build\n3\ttripped\t9\tno\t0\t0\n::fileend\n'
  printf '::logfrom 1\n::logtotal 1\n::filestart duty.log\n2026-10-23T11:00:00Z duty run start\n::fileend\n'
} >"$STATE/alpha.record"
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" ingest --box alpha <"$STATE/alpha.record" >/dev/null
ht_board 'I 14 2026-10-23T14:00:00Z ready -' '' ''
echo stopped >"$STATE/alpha.state"; rm -f "$CONF/store/wake"/alpha.* "$STATE/alpha.idle"; : >"$STATE/calls"
capture tick
t breaker-a-stopped-box-is-not-vetoed-by-the-stores-copy 0 "$(grep -c 'alpha: veto ready#o/r#14:breaker-build' <<<"$OUT")"
t breaker-a-stopped-box-is-started-for-the-work 1 "$(calls 'start alpha')"
ht_board 'I 15 2026-10-23T15:00:00Z ready -' '' ''
rm -f "$CONF/store/wake"/alpha.*; : >"$STATE/calls"
capture tick
t breaker-a-running-box-is-vetoed-while-its-gate-holds 1 "$(grep -c 'alpha: veto ready#o/r#15:breaker-build' <<<"$OUT")"
# (3) a pause holds: a paused box that is running is drained and stopped, and
# never counts toward the cap.
echo running >"$STATE/alpha.state"; printf '0\n' >"$STATE/alpha.idle"
: >"$STATE/calls"
capture stop alpha
t stop-an-idle-running-member-is-drained-and-stopped-at-once "drain alpha|down alpha" "$(grep -E '^(drain|down) alpha' "$STATE/calls" | paste -sd'|' -)"
t stop-the-hold-is-said 1 "$(grep -c 'alpha: held — the host tick will not start it' <<<"$OUT")"
# ...and off the cap: with room for ONE, a held member that is stopped does
# not hold a member with work; the member starts.
printf 'FLEET_MAX_RUNNING=1\n' >>"$CONF/fleet.conf"
echo stopped >"$STATE/alpha.state"; echo stopped >"$STATE/beta.state"; echo stopped >"$STATE/gamma.state"
ht_board 'P 21 2026-10-23T16:00:00Z someone 0 codex-bot' '' ''
rm -f "$CONF/store/wake"/beta.*; : >"$STATE/calls"
capture tick
t stop-a-held-stopped-member-is-off-the-cap 0 "$(grep -c 'beta: held' <<<"$OUT")"
t stop-the-member-with-work-starts-beside-a-held-one 1 "$(calls 'start beta')"
printf 'FLEET_MAX_RUNNING=2\n' >>"$CONF/fleet.conf"
echo stopped >"$STATE/beta.state"
capture start alpha
# (4) triage's coarse board reason: a running triage box the movement bought
# nothing for, IDLE_TICKS_BEFORE_STOP times, is not woken for it again and
# is stopped; a precise reason is never set aside this way. The movement here
# is a discussion and a labelled issue — nothing untriaged, so only `board#`.
ht_board 'I 16 2026-10-23T16:00:00Z ready -' '' 'D 6 2026-10-23T16:00:00Z'
echo stopped >"$STATE/alpha.state"; echo running >"$STATE/gamma.state"; printf '2\n' >"$STATE/gamma.idle"
# The record the drain lands carries the count too, as the real probe's does.
ht_record gamma triage-bot '' 2
rm -f "$CONF/store/wake"/gamma.* "$STATE/gamma.lock"; : >"$STATE/calls"
capture tick
t triage-a-board-move-that-bought-nothing-is-not-a-wake 1 "$(grep -c 'gamma: the board moved, but 2 idle ticks bought nothing for triage — not woken for it again' <<<"$OUT")"
t triage-the-box-is-then-stopped "drain gamma|down gamma" "$(grep -E '^(drain|down) gamma' "$STATE/calls" | paste -sd'|' -)"
t triage-no-wake-was-written 0 "$(calls 'wake gamma')"
# ...and STAYS stopped on the next coarse move: the count the drain landed in
# the store is read for a stopped box too, so the board moving again does not
# boot it to be stopped two ticks later (#763 re-review: start/stop churn).
echo stopped >"$STATE/gamma.state"
ht_board 'I 16 2026-10-23T16:00:00Z ready -' '' 'D 7 2026-10-23T17:00:00Z'
: >"$STATE/calls"
capture tick
t triage-a-stopped-box-is-not-started-for-the-same-coarse-reason 0 "$(calls 'start gamma')"
t triage-the-stored-idle-count-is-what-says-so 1 "$(grep -c 'gamma: the board moved, but 2 idle ticks bought nothing for triage — not woken for it again' <<<"$OUT")"
# ...but a NEW needs-triage issue is triage's own item, precise, and starts
# the box whatever the stored count says (#763 round 3: with only the coarse
# reason, an idle-stopped triage box was never woken for new issues again).
ht_board $'I 16 2026-10-23T16:00:00Z ready -\nI 17 2026-10-23T17:30:00Z needs-triage -' '' 'D 7 2026-10-23T17:00:00Z'
: >"$STATE/calls"
capture tick
t triage-a-new-untriaged-issue-starts-the-stopped-box 1 "$(calls 'start gamma')"
t triage-the-start-names-the-issue 1 "$(grep -c 'gamma: starting why=triage#o/r#17,board#o/r' <<<"$OUT")"
t triage-the-stored-count-is-not-the-last-word 0 "$(grep -c 'gamma: the board moved, but 2 idle ticks bought nothing for triage' <<<"$OUT")"
# ...and once triage's ledger names that issue at its timestamp (a session
# looked at it and left it for a person), the same board does not boot it.
echo stopped >"$STATE/gamma.state"
ht_record gamma triage-bot 'o/r#17 2026-10-23T17:30:00Z' 2
rm -f "$CONF/store/wake"/gamma.*; : >"$STATE/calls"
capture tick
t triage-an-issue-its-ledger-holds-does-not-boot-it 0 "$(calls 'start gamma')"
t triage-the-ledger-veto-is-said 1 "$(grep -c 'gamma: veto triage#o/r#17:seen' <<<"$OUT")"
# A RUNNING box's ledgers are read live off the box: the store's copy is as
# old as its last drain or poll, so with the store's copy alone a running
# triage box on a busy board kept an unvetoed triage# for an issue its session
# had already left for a person — woken every tick, never idle-stopped (#763
# round 4). First the store's stale copy alone (the box answers no ledger)...
echo running >"$STATE/gamma.state"; printf '2\n' >"$STATE/gamma.idle"
ht_record gamma triage-bot '' 2
rm -f "$STATE/gamma.ledger" "$CONF/store/wake"/gamma.* "$STATE/gamma.lock"; : >"$STATE/calls"
ht_board $'I 16 2026-10-23T16:00:00Z ready -\nI 17 2026-10-23T17:30:00Z needs-triage -' '' 'D 8 2026-10-23T18:00:00Z'
capture tick
t triage-with-no-live-ledger-the-running-box-is-woken 1 "$(grep -c 'gamma: woke (running) why=triage#o/r#17,board#o/r' <<<"$OUT")"
t triage-the-ledger-was-asked-of-the-box 1 "$(calls 'ledger gamma')"
# ...then the box's own ledger names the issue: vetoed, the coarse reason set
# aside on the idle count, and the box stopped as idle.
printf 'o/r#17 2026-10-23T17:30:00Z\n' >"$STATE/gamma.ledger"
ht_board $'I 16 2026-10-23T16:00:00Z ready -\nI 17 2026-10-23T17:30:00Z needs-triage -' '' 'D 9 2026-10-23T18:30:00Z'
rm -f "$CONF/store/wake"/gamma.*; : >"$STATE/calls"
capture tick
t triage-a-running-boxs-live-ledger-vetoes-the-item 1 "$(grep -c 'gamma: veto triage#o/r#17:seen' <<<"$OUT")"
t triage-the-stale-store-copy-does-not-keep-it-awake 0 "$(calls 'wake gamma')"
t triage-the-box-is-then-stopped-as-idle "drain gamma|down gamma" "$(grep -E '^(drain|down) gamma' "$STATE/calls" | paste -sd'|' -)"
# The label names are the conf's, loaded by the tick (#763 round 4: the tick
# read five numeric knobs and wake_untriaged fell back to the defaults, so a
# fleet that renamed `ready` saw every ready issue as a stray for triage and
# woke the triage box on every tick). A renamed `ready` is the builder's
# queue and nobody's stray.
printf 'LABEL_READY=lista\n' >>"$CONF/fleet.conf"
echo stopped >"$STATE/gamma.state"; echo stopped >"$STATE/alpha.state"
ht_board 'I 18 2026-10-23T19:00:00Z lista -' '' ''
rm -f "$CONF/store/wake"/gamma.* "$CONF/store/wake"/alpha.*; : >"$STATE/calls"
capture tick
t labels-a-renamed-ready-is-not-a-stray-for-triage 0 "$(grep -c 'triage#o/r#18' <<<"$OUT")"
t labels-the-triage-box-is-not-started-for-it 0 "$(calls 'start gamma')"
t labels-a-renamed-ready-is-the-builders-queue 1 "$(grep -c 'alpha: starting why=ready#o/r#18' <<<"$OUT")"

# (4b) #981: a review request rests on the head's CI. The reviewer's box
# holds a request until CI at the head has run and passed, and CI finishing
# moves no updatedAt: a reviewer set aside as `passed` on a red head (a red
# hold is idle; a CI wait is not) must be woken when it goes green, by the
# context, as a pr# is.
echo stopped >"$STATE/alpha.state"; echo running >"$STATE/beta.state"; echo stopped >"$STATE/gamma.state"
printf '0\n' >"$STATE/beta.idle"; ht_record beta codex-bot '' 0
rm -f "$CONF/store/wake"/beta.*; : >"$STATE/calls"
ht_board '' 'P 40 2026-10-23T18:00:00Z someone 0 codex-bot ok red - - red' ''
capture tick
t review-981-the-request-wakes-the-reviewer 1 "$(grep -c 'beta: woke (running) why=review#o/r#40' <<<"$OUT")"
t review-981-the-wake-rests-on-the-reviewers-grade 1 "$(grep -c '^review#o/r#40 2026-10-23T18:00:00Z 0 red$' "$CONF/store/wake/beta.woken")"
# Its ticks buy nothing (the box holds the red head); an unrelated move.
printf '2\n' >"$STATE/beta.idle"; ht_record beta codex-bot '' 2
ht_board 'I 41 2026-10-23T18:05:00Z blocked -' 'P 40 2026-10-23T18:00:00Z someone 0 codex-bot ok red - - red' ''
: >"$STATE/calls"
capture tick
t review-981-the-held-request-is-set-aside 1 "$(grep -c 'beta: veto review#o/r#40:passed' <<<"$OUT")"
# CI goes green at the same updatedAt: a changed context, so a new reason.
ht_board 'I 41 2026-10-23T18:05:00Z blocked -' 'P 40 2026-10-23T18:00:00Z someone 0 codex-bot ok ok - - green' ''
: >"$STATE/calls"
capture tick
t review-981-green-re-wakes-the-reviewer 1 "$(grep -cE 'beta: (woke \(running\)|starting) why=review#o/r#40' <<<"$OUT")"
t review-981-green-is-not-passed 0 "$(grep -c 'beta: veto review#o/r#40:passed' <<<"$OUT")"
echo stopped >"$STATE/beta.state"; rm -f "$CONF/store/wake"/beta.*

# (5) the builder's coarse reasons (#763 round 5): an open PR of its own with
# no round owed, and a ready issue it cannot take while that PR holds its
# slot, are answered by no ledger. A member the host woke for exactly that
# (reason, timestamp) and that idled past the threshold since has looked:
# set aside as `passed`, the box idle-stopped, and not restarted on an
# unrelated move — until the PR itself moves.
echo running >"$STATE/alpha.state"; echo stopped >"$STATE/gamma.state"; printf '0\n' >"$STATE/alpha.idle"
ht_record alpha dan-claude-bot '' 0
rm -f "$CONF/store/wake"/alpha.* "$STATE/alpha.lock" "$STATE/alpha.ledger"; : >"$STATE/calls"
ht_board 'I 18 2026-10-23T19:00:00Z lista -' 'P 30 2026-10-23T19:10:00Z dan-claude-bot 0 -' ''
capture tick
t passed-the-first-wake-is-for-the-pr 1 "$(grep -c 'alpha: woke (running) why=ready#o/r#18,pr#o/r#30' <<<"$OUT")"
t passed-the-wake-is-remembered-with-its-idle-count 1 "$(grep -c '^pr#o/r#30 2026-10-23T19:10:00Z 0 -/-$' "$CONF/store/wake/alpha.woken")"
t passed-the-running-boxs-states-are-read-live 1 "$(calls 'states alpha')"
# The box's ticks buy nothing; an unrelated issue moves.
printf '2\n' >"$STATE/alpha.idle"; ht_record alpha dan-claude-bot '' 2
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:20:00Z blocked -' 'P 30 2026-10-23T19:10:00Z dan-claude-bot 0 -' ''
: >"$STATE/calls"
capture tick
t passed-the-pr-is-set-aside 1 "$(grep -c 'alpha: veto pr#o/r#30:passed' <<<"$OUT")"
t passed-the-ready-issue-too 1 "$(grep -c 'alpha: veto ready#o/r#18:passed' <<<"$OUT")"
t passed-no-wake 0 "$(calls 'wake alpha')"
t passed-the-builder-is-idle-stopped "drain alpha|down alpha" "$(grep -E '^(drain|down) alpha' "$STATE/calls" | paste -sd'|' -)"
# Stopped, its stored count says idle; another unrelated move does not boot it.
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:40:00Z blocked -' 'P 30 2026-10-23T19:10:00Z dan-claude-bot 0 -' ''
: >"$STATE/calls"
capture tick
t passed-a-stopped-builder-is-not-restarted-on-an-unrelated-move 0 "$(calls 'start alpha')"
# The PR moves (a review landed): a new timestamp is a new reason.
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:40:00Z blocked -' 'P 30 2026-10-23T20:00:00Z dan-claude-bot 0 -' ''
: >"$STATE/calls"
capture tick
t passed-the-pr-moving-starts-it 1 "$(grep -c 'alpha: starting why=pr#o/r#30' <<<"$OUT")"
# The PR MERGES with the ready issue set aside (#763 round 6): the issue's
# timestamp never moved, but the slot the builder passed on it for is free —
# the context it was passed in changed, so it starts the box.
printf '3\n' >"$STATE/alpha.idle"; ht_record alpha dan-claude-bot '' 3
: >"$STATE/calls"
capture tick
t passed-idle-again-the-builder-stops "drain alpha|down alpha" "$(grep -E '^(drain|down) alpha' "$STATE/calls" | paste -sd'|' -)"
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:40:00Z blocked -' '' ''
: >"$STATE/calls"
capture tick
t passed-a-merged-pr-frees-the-ready-issue 1 "$(grep -c 'alpha: starting why=ready#o/r#18$' <<<"$OUT")"
# A PR that turns CONFLICTING (main moved: a rebase owed) at the same
# updatedAt is new work too: its row carries the merge state and checks.
printf '0\n' >"$STATE/alpha.idle"; ht_record alpha dan-claude-bot '' 0
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:40:00Z blocked -' 'P 32 2026-10-23T21:00:00Z dan-claude-bot 0 - ok ok' ''
: >"$STATE/calls"
capture tick
t passed-a-new-pr-wakes-the-builder 1 "$(grep -c 'alpha: woke (running) why=ready#o/r#18,pr#o/r#32' <<<"$OUT")"
t passed-the-ctx-is-remembered 1 "$(grep -c '^pr#o/r#32 2026-10-23T21:00:00Z 0 ok/ok$' "$CONF/store/wake/alpha.woken")"
printf '3\n' >"$STATE/alpha.idle"; ht_record alpha dan-claude-bot '' 3
: >"$STATE/calls"
capture tick
t passed-idle-the-builder-stops-once-more 1 "$(calls 'down alpha')"
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:40:00Z blocked -' 'P 32 2026-10-23T21:00:00Z dan-claude-bot 0 - conflict ok' ''
: >"$STATE/calls"
capture tick
t passed-a-conflicting-pr-starts-the-builder 1 "$(grep -c 'alpha: starting why=pr#o/r#32$' <<<"$OUT")"
t passed-the-ready-issue-stays-passed-while-the-pr-holds-the-slot 1 "$(grep -c 'alpha: veto ready#o/r#18:passed' <<<"$OUT")"
# GitHub recomputing after main moves answers UNKNOWN: read as the PR's last
# definite state, so it flaps nothing (#763 round 7) — the box just started
# for the conflict idles, is stopped, and an UNKNOWN does not boot it again.
printf '3\n' >"$STATE/alpha.idle"; ht_record alpha dan-claude-bot '' 3
: >"$STATE/calls"
capture tick
t settle-the-builder-stops-after-the-conflict 1 "$(calls 'down alpha')"
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:40:00Z blocked -' 'P 32 2026-10-23T21:00:00Z dan-claude-bot 0 - unknown ok' ''
: >"$STATE/calls"
capture tick
t settle-an-unknown-merge-state-is-the-last-known 0 "$(calls 'start alpha')"
t settle-the-cache-remembers-the-conflict 1 "$(grep -c '^32 conflict$' "$CONF/store/wake/o_r.merge")"
# A member whose memory the store holds is said on the tick, and a stopped
# one's frozen waits are not read (#763 round 7).
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box alpha
: >"$STATE/calls"
capture tick
t held-the-tick-says-the-hold 1 "$(grep -c 'alpha: memory HELD since .* — a reset.s write-back is owed (re-run: crew reset alpha)' <<<"$OUT")"
t held-status-says-the-hold 1 "$(run_crew status alpha 2>&1 | grep -c 'memory HELD since')"
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-release --box alpha
# A held member at the cap, with members after it (#763 round 8: the hold's
# timestamp was read into the tick's `held` counter — the cap's arithmetic
# then killed the tick before the rest of the roster and the summary).
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box alpha
echo stopped >"$STATE/alpha.state"; echo running >"$STATE/beta.state"; echo running >"$STATE/gamma.state"
printf '0\n' >"$STATE/beta.idle"; printf '0\n' >"$STATE/gamma.idle"
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:40:00Z blocked -\nI 50 2026-10-23T22:00:00Z lista -' 'P 32 2026-10-23T21:00:00Z dan-claude-bot 0 - conflict ok' ''
rm -f "$CONF/store/wake"/alpha.*; : >"$STATE/calls"
capture tick
t cap-a-held-member-at-the-cap-does-not-end-the-tick 0 "$RC"
t cap-the-held-member-is-held-at-the-cap 1 "$(grep -c 'alpha: held — 2 of 2 boxes running' <<<"$OUT")"
t cap-the-members-after-it-are-evaluated 1 "$(grep -c '^  gamma: ' <<<"$OUT")"
t cap-the-summary-counts-the-held-member 1 "$(grep -c '^tick: started 0, woke [0-9]*, held 1, ' <<<"$OUT")"
# ...and a held, STOPPED member's frozen past-due cut does not boot it once
# there is room (its stored files are the checkpoint's).
echo stopped >"$STATE/beta.state"; echo stopped >"$STATE/gamma.state"
ht_board 'I 18 2026-10-23T19:00:00Z lista -' '' ''
# The due cut lands with the hold LIFTED (a held pull lands only the log —
# round 9: with the hold standing here the row tested nothing), then the
# hold stands again.
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-release --box alpha
HT_EXTRA_FILE=.release-due-o_r HT_EXTRA_BODY="o/r 1" ht_record alpha dan-claude-bot '' 0
t held-the-due-cut-is-in-the-store 1 "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" states --box alpha --prefix .release-due- | grep -c .)"
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-hold --box alpha
rm -f "$CONF/store/wake"/*; : >"$STATE/calls"
capture tick
t held-a-frozen-due-cut-does-not-boot-it 0 "$(grep -c 'release#o/r' <<<"$OUT")"
# ...and an item it was woken for once, it is not booted for again while the
# hold stands: its frozen idle count cannot grow past the wake's (round 9).
t held-the-item-starts-it-once 1 "$(calls 'start alpha')"
echo stopped >"$STATE/alpha.state"
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T23:00:00Z blocked -' '' ''
: >"$STATE/calls"
capture tick
t held-the-same-item-does-not-boot-it-again 0 "$(calls 'start alpha')"
t held-the-same-item-is-passed 1 "$(grep -c 'alpha: veto ready#o/r#18:passed' <<<"$OUT")"
echo running >"$STATE/alpha.state"
t held-a-running-held-box-says-it-on-its-row 1 "$(run_crew status 2>&1 | grep -c '^alpha .*memory HELD since')"
t held-the-summary-says-held-0 1 "$(grep -c '^tick: .* held 0, ' <<<"$OUT")"
t held-status-is-one-line-in-the-table 0 "$(run_crew status 2>&1 | grep -c '^stored:')"
CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" memory-release --box alpha

# (6) a breaker veto leaves the board unread-as-seen (#763 round 5): the
# reason is read again on a quiet board once the breaker clears, instead of
# waiting for the board to move.
echo running >"$STATE/alpha.state"; printf '0\n' >"$STATE/alpha.idle"
HT_EXTRA_FILE=.session-terminal.build HT_EXTRA_BODY=$'1\ttripped' ht_record alpha dan-claude-bot '' 0
rm -f "$CONF/store/wake"/alpha.*; : >"$STATE/calls"
ht_board 'I 40 2026-10-23T21:00:00Z lista -' '' ''
capture tick
t held-the-breaker-vetoes-the-ready-issue 1 "$(grep -c 'alpha: veto ready#o/r#40:breaker-build' <<<"$OUT")"
t held-the-digest-is-not-recorded 0 "$(find "$CONF/store/wake" -name 'alpha.o_r.digest' | wc -l | tr -d ' ')"
ht_record alpha dan-claude-bot '' 0
: >"$STATE/calls"
capture tick
t held-the-quiet-board-is-read-again-once-it-clears 1 "$(grep -c 'alpha: woke (running) why=ready#o/r#40' <<<"$OUT")"
t held-then-the-digest-is-recorded 1 "$(find "$CONF/store/wake" -name 'alpha.o_r.digest' | wc -l | tr -d ' ')"


# (#880) A member whose last run could not log in looked at nothing: the host
# does not set its work aside as `passed`, and says why.
echo running >"$STATE/alpha.state"; echo stopped >"$STATE/gamma.state"; printf '0\n' >"$STATE/alpha.idle"
ht_record alpha dan-claude-bot '' 0
rm -f "$CONF/store/wake"/alpha.* "$STATE/alpha.lock" "$STATE/alpha.ledger"; : >"$STATE/calls"
ht_board 'I 18 2026-10-23T19:00:00Z lista -' 'P 30 2026-10-23T19:10:00Z dan-claude-bot 0 -' ''
capture tick
printf '2\n' >"$STATE/alpha.idle"
HT_LOG_LINE='WARN: cannot resolve own login (gh auth dead?) — nothing to do this tick' ht_record alpha dan-claude-bot '' 2
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:20:00Z blocked -' 'P 30 2026-10-23T19:10:00Z dan-claude-bot 0 -' ''
: >"$STATE/calls"
capture tick
t auth-dead-sets-nothing-aside 0 "$(grep -c 'alpha: veto .*:passed' <<<"$OUT")"
t auth-dead-says-why 1 "$(grep -c 'alpha: its last run had no working login (gh rejected) — its work is not set aside' <<<"$OUT")"
t auth-dead-its-work-still-wakes-it 1 "$(grep -c 'alpha: woke (running) why=.*pr#o/r#30' <<<"$OUT")"
t store-last-run-is-the-latest-run 2 "$(CREW_CONFIG_DIR="$CONF" python3 "$ROOT/fleet-floor/server/floor/store.py" last-run --box alpha | grep -c .)"


# (#886) A wake re-stages the member's fleet definition, and the tick sets
# nothing aside for a repository the member's box was never staged with.
echo stopped >"$STATE/alpha.state"; echo stopped >"$STATE/gamma.state"; printf '0\n' >"$STATE/alpha.idle"
ht_record alpha dan-claude-bot '' 0
rm -f "$CONF/store/wake"/alpha.* "$STATE/alpha.lock" "$STATE/alpha.ledger" "$CONF/store/staged/alpha.repos"; : >"$STATE/calls"
ht_board 'I 18 2026-10-23T19:00:00Z lista -' 'P 30 2026-10-23T19:10:00Z dan-claude-bot 0 -' ''
capture tick
t restage-a-started-member-is-re-staged 1 "$(calls 'restage alpha')"
t restage-it-records-what-it-staged 1 "$([ -f "$CONF/store/staged/alpha.repos" ] && grep -cx 'o/r' "$CONF/store/staged/alpha.repos" || echo 0)"
t restage-before-the-wake "restage alpha|wake alpha" "$(grep -E '^(restage|wake) alpha' "$STATE/calls" | cut -d' ' -f1,2 | paste -sd'|' -)"
# A running member woken again is re-staged too; a diverged copy is said.
: >"$STATE/alpha.diverged"; : >"$STATE/calls"
ht_board 'I 18 2026-10-23T19:00:00Z lista -' 'P 30 2026-10-23T19:30:00Z dan-claude-bot 0 -' ''
capture tick
t restage-a-running-member-is-re-staged 1 "$(calls 'restage alpha')"
t restage-a-diverged-copy-is-said 1 "$(grep -c 'alpha: re-staged — crew: alpha: repos.txt diverged' <<<"$OUT")"
rm -f "$STATE/alpha.diverged"
# A box staged without the repository: its idle ticks are no verdict there.
printf 'other/repo\n' >"$CONF/store/staged/alpha.repos"
printf '2\n' >"$STATE/alpha.idle"; ht_record alpha dan-claude-bot '' 2
ht_board $'I 18 2026-10-23T19:00:00Z lista -\nI 31 2026-10-23T19:50:00Z blocked -' 'P 30 2026-10-23T19:30:00Z dan-claude-bot 0 -' ''
: >"$STATE/calls"
capture tick
t unstaged-sets-nothing-aside 0 "$(grep -c 'alpha: veto .*:passed' <<<"$OUT")"
t unstaged-says-why 1 "$(grep -c 'alpha: its box was staged without o/r — its work there is not set aside; a wake re-stages it' <<<"$OUT")"

# ── #985: the maintain step is its own unit, never the tick's ───────────────
# A stub runner records each call and probes the host maintenance lock. An
# App on file makes the engine "configured" (its key does not sign; that is
# not what this asks).
ENG="$TMP/engine-app"
mkdir -p "$ENG"
printf '{"id": 1, "slug": "x"}\n' >"$ENG/app.json"
: >"$ENG/app.pem"
cat >"$TMP/maintain-stub.py" <<'PY'
import fcntl, os, sys
fd = os.open(os.path.join(os.environ["CREW_HOST_STATE_DIR"], ".host-maintenance.lock"), os.O_RDWR | os.O_CREAT)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    r = "free"
except OSError:
    r = "HELD"
with open(os.environ["MAINT_PROBE"], "a") as f:
    f.write("%s %s\n" % (r, " ".join(sys.argv[1:])))
PY
mt() { MAINT_PROBE="$TMP/maint-probe" CREW_ENGINE_DIR="$ENG" CREW_MAINTAIN_PY="$TMP/maintain-stub.py" "$@"; }
: >"$TMP/maint-probe"
mt capture tick
t tick-runs-no-maintain-step "" "$(cat "$TMP/maint-probe")"
: >"$TMP/maint-probe"
mt capture maintain
# The one fleet is named to the runner (#985: each fleet's step is its own);
# for a CREW_CONFIG_DIR outside the fleet index, its id is the directory.
t maintain-one-fleet-runs-its-repositories 1 "$(grep -cE '^free tick --fleet [^ ]+ o/r$' "$TMP/maint-probe")"
t maintain-is-in-the-job-log 1 "$(grep -c 'maintain run start$' "$CREW_HOST_STATE_DIR/host-maintenance.log")"
: >"$TMP/maint-probe"
mt capture maintain --dry-run
t maintain-dry-run-is-passed-on 1 "$(grep -cE '^free tick --dry-run --fleet [^ ]+ o/r$' "$TMP/maint-probe")"
# Over every fleet on the host, as its timer runs it: each scheduled fleet's
# repositories once, a fleet off the schedule not at all.
FL="$TMP/maint-fleets"
for f in one two off; do
  mkdir -p "$FL/$f"
  cp "$CONF/fleet.conf" "$CONF/notify-repos.txt" "$CONF/doctrine.conf" "$CONF/fleet.roster" "$FL/$f/"
done
printf 'a/one\nshared/x\n' >"$FL/one/repos.txt"
printf 'shared/x\nb/two\n' >"$FL/two/repos.txt"
printf 'c/off\n' >"$FL/off/repos.txt"
echo 'HOST_SCHEDULE=off' >>"$FL/off/fleet.conf"
: >"$TMP/maint-probe"
OUT="$(mt env -u CREW_CONFIG_DIR CREW_FLEETS_DIR="$FL" HT_STATE="$STATE" PATH="$SHIM:$PATH" bash "$CLI" maintain 2>&1)"; RC=$?
t maintain-over-every-fleet-exits-0 0 "$RC"
# Each scheduled fleet with what it was given; the runner passes a repository
# two fleets share once (fleet-floor/test/maintain.py cli-tick-reads-each-fleet).
t maintain-over-every-fleet-names-each-scheduled-fleet-and-its-repositories "free tick --fleet one a/one shared/x --fleet two shared/x b/two" "$(cat "$TMP/maint-probe")"

suite_finish
