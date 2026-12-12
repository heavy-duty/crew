# ready-ci.jq — has CI actually run at this ready head, and passed (#981)?
#
# head-checks.jq grades the rollup GitHub keeps at a head, and the rollup can
# read green before CI has said anything: right after a PR is marked ready it
# holds the draft run's SKIPPED jobs beside the guards' SUCCESS; a queued run
# has no startedAt and loses the newest-per-check collapse to those SKIPPED
# entries; a later `needs:` wave is not in it yet. So the gates grade the head
# commit's check suites, one per workflow FILE, with ceremony's semantics
# (heavy-duty/ceremony#659, lib/ready-ci.sh): the engine's panel request and
# ceremony's merge gate must agree, or a panel is spent on a PR the merge gate
# then holds.
#
#   - CI is the default branch's COVERED workflows ($wfs, from ready-ci.sh's
#     _ready_ci_files, ceremony's own reading of the `on:` key): a
#     pull_request trigger, or a pull_request_target one whose types reach a
#     PR head, not housekeeping, release, build or deploy. A file whose
#     triggers cannot be read (an alias, a block scalar) holds. Each must report at the
#     head; one that did not is MISSING, which holds (a paths filter, a
#     dropped trigger, a run not created yet). Suites are keyed by the run's
#     workflow FILE, never its display name. Housekeeping's suites are not
#     CI; any other workflow's red or pending counts, its green does not.
#     Other apps' suites (third-party CI) count, and commit statuses.
#   - The ready moment: an Actions suite counts only if created at or after
#     the newest ReadyForReview or Reopened event, or the PR's opening if it
#     opened ready, less $skew seconds — a run from an earlier ready moment
#     is that moment's word. Except a default-branch workflow that runs on
#     pull requests but not on ready_for_review: marking ready starts no run of it, so its run
#     at this exact head tested the same content and counts. Third-party
#     suites are not time-bounded.
#   - A workflow's word is ceremony's file_grade: its newest pull-request
#     suite, and a non-PR (push) suite only when at least as new, the worse
#     winning; an older red push suite is cleared by a newer PR suite. Before
#     that, a CANCELLED suite is dropped when a suite of the same file and
#     event family (pull_request with pull_request_target; any other event
#     alone), not CANCELLED, was created at the same instant or later
#     (superseded, not failed). A same-instant tie takes the worse. A
#     suite with no file path takes it from its workflow's resourcePath.
#     Another app's newest suite is its word.
#   - A suite is red on its own FAILURE, STARTUP_FAILURE (a broken workflow
#     file, no runs), TIMED_OUT or CANCELLED, or a run that ended other than
#     SUCCESS, SKIPPED or NEUTRAL; pending if it has not completed, if it or
#     a run is ACTION_REQUIRED or STALE, if a run has not completed, if it
#     completed with no runs and no conclusion, or if it has more runs than
#     the page holds; notrun if every run was SKIPPED or NEUTRAL, or it
#     completed with none and a passing conclusion; green otherwise. A suite
#     with no workflow run and no check runs is an app's empty placeholder
#     and no evidence.
#   - A status context is pending on PENDING or EXPECTED, green on SUCCESS,
#     red on anything else.
#
#   - The waiver (ceremony's ci:waived): a covered workflow that never
#     reports (a paths filter) holds as missing until a maintainer waives it.
#     It counts only when the PR carries the label $wlabel now, the label's
#     NEWEST application was by a User (never an App or bot) whose login,
#     compared case-insensitively, is in $maintainers (labels.conf's
#     `maintainer=`), and it was applied strictly after the head arrived —
#     the newest of the head commit's date and a force-push to it, the
#     newest ready moment and the head's first suite — so a new head lapses
#     it. It waives only missing, and only when at least one covered
#     workflow reported green and every other word is green: red, pending
#     and notrun are never waived, nor a head where nothing ran.
#
# The head's word: draft | moved (the payload's head is not $head) | red |
# pending (an unread workflow file or ready moment included) | notrun |
# missing, or waived | green | none (no covered workflow, and nothing else
# reported). green and waived pass; ready-ci.sh reads none as "no CI" after a
# grace. notrun and missing never expire.
#
# Input: the GraphQL payload of ready_ci_signal (shared/lib/ready-ci.sh).
# Args: $head, $wfs (_ready_ci_files's array), $skew (seconds),
# $maintainers (space-separated, lowercased logins), $wlabel (the label).

def red_conclusion: . as $k | ["FAILURE", "STARTUP_FAILURE", "TIMED_OUT", "CANCELLED"] | index([$k]) != null;
def hold_conclusion: . as $k | ["ACTION_REQUIRED", "STALE"] | index([$k]) != null;
def pass_conclusion: . as $k | ["SUCCESS", "SKIPPED", "NEUTRAL"] | index([$k]) != null;
def run_grade:
  (.conclusion // "") as $k
  | if .status != "COMPLETED" or $k == "" or ($k | hold_conclusion) then "pending"
    elif $k == "SUCCESS" then "green"
    elif ($k | pass_conclusion) then "notrun"
    else "red" end;
def suite_grade:
  (.conclusion // "") as $k
  | [.checkRuns.nodes[]? | run_grade] as $runs
  | ((.checkRuns.totalCount // 0) > ($runs | length)) as $truncated
  | if ($k | red_conclusion) or ($runs | index(["red"])) != null then "red"
    elif .status != "COMPLETED" or $truncated or ($k | hold_conclusion)
         or ($runs | index(["pending"])) != null then "pending"
    elif ($runs | length) == 0 then (if ($k | pass_conclusion) then "notrun" else "pending" end)
    elif ($runs | index(["green"])) != null then "green"
    else "notrun" end;
def rank: {"red": 4, "pending": 3, "notrun": 2, "green": 1}[.];
def status_grade:
  (.state // "") as $st
  | if $st == "PENDING" or $st == "EXPECTED" then "pending"
    elif $st == "SUCCESS" then "green"
    else "red" end;
def epoch: try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null;
def has($g; $w): ($g | index([$w])) != null;
# When the head arrived, as near as GitHub says: the newest of the PR's
# opening, the head commit's date and a force-push that set it (a push
# leaves no dated event).
def arrival($pr; $head):
  [ ($pr.createdAt // empty),
    ($pr.commits.nodes[0].commit | select((.oid // "") == $head) | .committedDate // empty),
    ($pr.pushes.nodes[]? | select((.afterCommit.oid // "") == $head) | .createdAt // empty) ]
  | map(epoch) | map(select(. != null)) | max;
def waiver_applied($pr; $after):
  ($maintainers | ascii_downcase | split(" ") | map(select(. != ""))) as $m
  | ([$pr.labels.nodes[]?.name] | any(. == $wlabel)) as $carried
  | ([$pr.waivers.nodes[]? | select((.label.name // "") == $wlabel)] | sort_by(.createdAt) | last) as $last
  | ($last.actor.login // "" | ascii_downcase) as $who
  | if ($carried | not) or $last == null or $after == null then false
    elif ($last.actor.__typename // "") != "User" then false
    elif ([$m[] | select(. == $who)] | length) == 0 then false
    else ((($last.createdAt // "") | epoch) // 0) > $after end;

def pr_event: . == "pull_request" or . == "pull_request_target";
def worse($a; $b): if ($a | rank) >= ($b | rank) then $a else $b end;
def newest: if length == 0 then null else max_by([.ep, (.grade | rank)]) end;
# One workflow file at the head (ceremony's file_grade): its newest
# pull-request suite is its word, and a non-PR suite (a push) speaks too only
# when it is at least as new, the worse of the two winning. So a green PR
# rerun clears an older red push suite, and a newer push suite never clears a
# PR red.
def file_grade:
  (map(select(.event | pr_event)) | newest) as $p
  | (map(select(.event | pr_event | not)) | newest) as $o
  | if $p == null then $o.grade
    elif $o == null then $p.grade
    elif $o.ep >= $p.ep then worse($o.grade; $p.grade)
    else $p.grade end;

.data.repository.pullRequest as $pr
| ($pr.commits.nodes[0].commit // {}) as $c
| if $pr.isDraft == true then "draft"
  elif ($c.oid // "") != $head then "moved"
  else
    ($wfs | map(select(.category == "housekeeping") | .path)) as $housekeeping
    | ($wfs | map(select(.covered) | .path)) as $covered
    # A workflow that runs on PRs but not on ready_for_review gets no run
    # after the ready moment: its suites at this head count whenever created.
    | ($wfs | map(select(.cover == "yes" and (.bounded | not)) | .path)) as $unbounded
    | ($wfs | any(.cover == "unknown")) as $unknown
    | (([$pr.ready.nodes[]?.createdAt // empty] | max) // $pr.createdAt // null) as $since_iso
    | (if $since_iso == null then null else ($since_iso | epoch) end) as $since
    | ($c.checkSuites // {}) as $cs
    | [ $cs.nodes[]?
        | (.workflowRun.file.path
           // (.workflowRun.workflow.resourcePath // "" | if . == "" then null
               else ".github/workflows/" + (split("/") | last) end)) as $file
        | ((.app.slug // "") == "github-actions") as $actions
        | ((.createdAt // "" | epoch) // 0) as $ep
        | select($file != null or (.checkRuns.totalCount // 0) > 0)
        | select($file == null or ($housekeeping | index([$file])) == null)
        | select(($actions | not)
                 or ($file != null and ($unbounded | index([$file])) != null)
                 or ($since != null and $ep >= $since - $skew))
        | {file: $file, app: (.app.slug // "?"), event: (.workflowRun.event // ""),
           ep: $ep, cancelled: (.conclusion == "CANCELLED"), grade: suite_grade}
        | .family = (if .event | pr_event then "pull_request" else .event end) ] as $suites
    # Per workflow file: a CANCELLED suite is dropped when a suite of the same
    # file and the same event family (pull_request and pull_request_target are
    # one; any other event is its own), not CANCELLED, was created at the same
    # instant or later — superseded, not failed; otherwise it stays red. Then
    # file_grade.
    | ($suites | map(select(.file != null)) | group_by(.file)
       | map(. as $all
             | [ .[] | . as $s
                 | select(($s.cancelled | not)
                          or ([$all[] | select((.cancelled | not) and .family == $s.family and .ep >= $s.ep)] | length) == 0) ]
             | {file: .[0].file, grade: file_grade})) as $byfile
    | ($byfile | map(select(.file as $f | $covered | index([$f]) != null))) as $coveredfiles
    | ($byfile | map(select(.file as $f | $covered | index([$f]) == null))) as $otherfiles
    # Another app: its newest suite at the head is its word.
    | ($suites | map(select(.file == null)) | group_by(.app) | map(newest | .grade)) as $apps
    | ([($c.status // {}).contexts[]? | status_grade]) as $statuses
    | (($coveredfiles | map(.grade)) + $apps + $statuses
       + ($otherfiles | map(.grade) | map(select(. == "red" or . == "pending")))) as $g
    | ($coveredfiles | map(.file)) as $reported
    | [$covered[] | . as $p | select(($reported | index([$p])) == null)] as $missing
    | (($cs.totalCount // 0) > ($cs.nodes // [] | length)) as $truncated
    | ([$since, arrival($pr; $head),
        ([$cs.nodes[]? | .createdAt // empty | epoch] | map(select(. != null)) | min)]
       | map(select(. != null)) | max) as $after
    | if has($g; "red") then "red"
      elif $unknown or $since == null then "pending"
      elif has($g; "pending") then "pending"
      elif has($g; "notrun") then "notrun"
      elif ($missing | length) > 0 then
        if $truncated then "pending"
        elif ($coveredfiles | any(.grade == "green")) and waiver_applied($pr; $after) then "waived"
        else "missing" end
      elif has($g; "green") then "green"
      else "none" end
  end
