# ready-ci.jq — has CI actually run at this head, and passed (#981)?
#
# head-checks.jq grades the rollup GitHub keeps at a head, and the rollup can
# read green before CI has said anything: right after a PR is marked ready it
# holds the draft run's SKIPPED jobs beside the guards' SUCCESS; a queued run
# has no startedAt and loses the newest-per-check collapse to those SKIPPED
# entries; a later `needs:` wave is not in it yet. So the gates grade the head
# commit's check suites instead, one suite per workflow:
#
#   - Only CI counts: suites of the workflows named in $ci (those whose `on:`
#     runs on a pull request or a push — ready-ci.sh reads them), any other
#     app's suites (third-party CI), and commit statuses. housekeeping, a
#     pull_request_target workflow, is never CI. A suite with no check runs is
#     no evidence (GitHub leaves an empty, forever-queued suite per app).
#   - A workflow's NEWEST suite at the head is its word: a run at this exact
#     head before ready tested the same content and counts; a newer run of the
#     same workflow supersedes it. Within a suite, the latest attempt of each
#     check run (the query asks checkType LATEST).
#   - A suite grades pending if it, or any run in it, has not completed (a
#     workflow between `needs:` waves has no runs queued for the next wave
#     yet, but its suite is still in progress); red if any run
#     ended other than SUCCESS, SKIPPED or NEUTRAL; NOTRUN if every run was
#     SKIPPED or NEUTRAL (crew's ci.yml on a draft: the run happened, nothing
#     in it ran); green otherwise. A status context grades pending on PENDING
#     or EXPECTED, green on SUCCESS, red on anything else.
#
# The head's word, in that order: draft (the PR is a draft) | moved (the
# payload's head is not $head) | pending | red | notrun (some CI has not run
# yet, or nothing reported at all) | green (at least one CI run passed, and
# everything else did too).
#
# notrun is not a pass. ready-ci.sh holds it for a grace counted from when
# crew first saw this head ready, and only then reads it as "no CI" — a repo
# with no PR CI, or a head every workflow's paths filter skipped.
#
# Input: the GraphQL payload of shared/lib/ready-ci.sh.
# Args: $head (the head the caller acts on), $ci (JSON array of CI workflow
# names).

def suite_grade:
  if any(.[]; .status != "COMPLETED") then "pending"
  elif any(.[]; (.conclusion // "") as $k | (["SUCCESS", "SKIPPED", "NEUTRAL"] | index($k)) == null) then "red"
  elif all(.[]; .conclusion == "SKIPPED" or .conclusion == "NEUTRAL") then "notrun"
  else "green" end;

def status_grade:
  (.state // "") as $st
  | if $st == "PENDING" or $st == "EXPECTED" then "pending"
    elif $st == "SUCCESS" then "green"
    else "red" end;

.data.repository.pullRequest as $pr
| ($pr.commits.nodes[0].commit // {}) as $c
| if $pr.isDraft == true then "draft"
  elif ($c.oid // "") != $head then "moved"
  else
    [ $c.checkSuites.nodes[]?
      | select((.checkRuns.totalCount // 0) > 0)
      | (.workflowRun.workflow.name // null) as $wf
      | select($wf == null or ($wf != "housekeeping" and ($ci | index($wf)) != null))
      | {key: ($wf // ("app:" + (.app.slug // "?"))), at: (.createdAt // ""), done: (.status == "COMPLETED"),
         runs: [.checkRuns.nodes[]? | {status: (.status // ""), conclusion: (.conclusion // "")}]} ]
    | group_by(.key) | map(max_by(.at) | if .done then (.runs | suite_grade) else "pending" end) as $suites
    | ([$c.status.contexts[]? | status_grade]) as $statuses
    | ($suites + $statuses) as $g
    | if ($g | index("pending")) != null then "pending"
      elif ($g | index("red")) != null then "red"
      elif ($g | index("notrun")) != null then "notrun"
      elif ($g | index("green")) != null then "green"
      else "notrun" end
  end
