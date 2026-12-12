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
#   - CI is the default branch's COVERED workflows ($wfs, from
#     ready-ci-workflows.jq): a pull_request or pull_request_target trigger,
#     not housekeeping, release, build or deploy. Each must report at the
#     head; one that did not is MISSING, which holds (a paths filter, a
#     dropped trigger, a run not created yet). Suites are keyed by the run's
#     workflow FILE, never its display name. Housekeeping's suites are not
#     CI; any other workflow's red or pending counts, its green does not.
#     Other apps' suites (third-party CI) count, and commit statuses.
#   - The ready moment: an Actions suite counts only if created at or after
#     the newest ReadyForReview or Reopened event, or the PR's opening if it
#     opened ready, less $skew seconds — a run from an earlier ready moment
#     is that moment's word. Except a default-branch workflow that does not
#     run on ready_for_review: marking ready starts no run of it, so its run
#     at this exact head tested the same content and counts. Third-party
#     suites are not time-bounded.
#   - A workflow's NEWEST suite is its word (per event; red or pending in any
#     event wins). A CANCELLED suite with a non-cancelled sibling at the same
#     instant or newer was superseded, not failed. Otherwise a same-instant
#     tie takes the worse.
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
# The head's word: draft | moved (the payload's head is not $head) | red |
# pending (an unread workflow file or ready moment included) | missing | notrun
# | green | none (no covered workflow, and nothing else reported). Only green
# passes; ready-ci.sh reads none as "no CI" after a grace. notrun and missing
# never expire.
#
# Input: the GraphQL payload of ready_ci_signal (shared/lib/ready-ci.sh).
# Args: $head, $wfs (ready-ci-workflows.jq's array), $skew (seconds).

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

.data.repository.pullRequest as $pr
| ($pr.commits.nodes[0].commit // {}) as $c
| if $pr.isDraft == true then "draft"
  elif ($c.oid // "") != $head then "moved"
  else
    ($wfs | map(select(.category == "housekeeping") | .path)) as $housekeeping
    | ($wfs | map(select(.covered) | .path)) as $covered
    | ($wfs | map(select(.ready | not) | .path)) as $unbounded
    | ($wfs | map(select(.unread)) | length > 0) as $unread
    | (([$pr.ready.nodes[]?.createdAt // empty] | max) // $pr.createdAt // null) as $since_iso
    | (if $since_iso == null then null else ($since_iso | epoch) end) as $since
    | ($c.checkSuites // {}) as $cs
    | [ $cs.nodes[]?
        | (.workflowRun.file.path // null) as $file
        | ((.app.slug // "") == "github-actions") as $actions
        | select($file != null or (.checkRuns.totalCount // 0) > 0)
        | select($file == null or ($housekeeping | index([$file])) == null)
        | select(($actions | not)
                 or ($file != null and ($unbounded | index([$file])) != null)
                 or ($since != null and ((.createdAt // "" | epoch) // 0) >= $since - $skew))
        | {file: $file, app: (.app.slug // "?"), event: (.workflowRun.event // ""),
           at: (.createdAt // ""), cancelled: (.conclusion == "CANCELLED"), grade: suite_grade} ] as $suites
    # Per workflow file: a cancelled suite a sibling superseded is dropped;
    # then per event its newest suite (a tie takes the worse); red or pending
    # in any event wins, else the newest word.
    | ($suites | map(select(.file != null)) | group_by(.file)
       | map(. as $all
             | [ .[] | . as $s
                 | select(($s.cancelled | not)
                          or ([$all[] | select((.cancelled | not) and .at >= $s.at)] | length) == 0) ]
             | {file: .[0].file, groups: (group_by(.event) | map(max_by([.at, (.grade | rank)])))}
             | .grade = ([.groups[].grade] as $g
                 | if has($g; "red") then "red" elif has($g; "pending") then "pending"
                   else (.groups | max_by([.at, (.grade | rank)]) | .grade) end))) as $byfile
    | ($byfile | map(select(.file as $f | $covered | index([$f]) != null))) as $coveredfiles
    | ($byfile | map(select(.file as $f | $covered | index([$f]) == null))) as $otherfiles
    | ($suites | map(select(.file == null)) | group_by(.app) | map(max_by([.at, (.grade | rank)]))) as $apps
    | ([($c.status // {}).contexts[]? | status_grade]) as $statuses
    | (($coveredfiles | map(.grade)) + ($apps | map(.grade)) + $statuses
       + ($otherfiles | map(.grade) | map(select(. == "red" or . == "pending")))) as $g
    | ($coveredfiles | map(.file)) as $reported
    | [$covered[] | . as $p | select(($reported | index([$p])) == null)] as $missing
    | (($cs.totalCount // 0) > ($cs.nodes // [] | length)) as $truncated
    | (($byfile | map(.grade) | index(["red"])) != null
       or ($suites | map(select(.file == null and .grade == "red")) | length) > 0) as $anyred
    | if $anyred or has($g; "red") then "red"
      elif $unread or $since == null then "pending"
      elif has($g; "pending") then "pending"
      elif ($missing | length) > 0 then (if $truncated then "pending" else "missing" end)
      elif has($g; "notrun") then "notrun"
      elif has($g; "green") then "green"
      else "none" end
  end
