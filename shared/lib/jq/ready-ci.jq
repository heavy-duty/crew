# ready-ci.jq — has CI actually run at this head, and passed (#981)?
#
# head-checks.jq grades the rollup GitHub keeps at a head, and the rollup can
# read green before CI has said anything: right after a PR is marked ready it
# holds the draft run's SKIPPED jobs beside the guards' SUCCESS; a queued run
# has no startedAt and loses the newest-per-check collapse to those SKIPPED
# entries; a later `needs:` wave is not in it yet. So the gates grade the head
# commit's check suites instead, one per workflow:
#
#   - Every suite is CI except those of the workflow files in $skip
#     (ready-ci.sh: housekeeping, by its category line or file name, and any
#     workflow whose `on:` runs on neither pull_request nor push). A workflow
#     is known by its FILE PATH, never its display name, so a suite this list
#     does not know — a workflow the PR adds, one with no name — counts. A
#     third-party app's suite counts once it has runs; an empty one does not
#     (GitHub leaves one per app, queued forever). An Actions suite counts
#     even with no runs yet: a run just queued has not created its jobs.
#   - A workflow's NEWEST suite at the head is its word: a run at this exact
#     head before ready tested the same content and counts; a newer run of
#     the same workflow supersedes it. Two suites created at the same instant
#     are both its word, the worse winning. Within a suite, the latest attempt
#     of each check run (the query asks checkType LATEST).
#   - A suite grades by its own conclusion first: FAILURE, STARTUP_FAILURE (a
#     broken workflow file, no runs at all), TIMED_OUT, CANCELLED or STALE is
#     red; ACTION_REQUIRED (a fork run awaiting approval) holds, as pending.
#     Unfinished, it is pending (a workflow between `needs:` waves has no
#     runs for the next wave yet, but its suite is still in progress).
#     Otherwise by its runs: any unfinished is pending; any ended other than
#     SUCCESS, SKIPPED or NEUTRAL is red (ACTION_REQUIRED pending); all
#     SKIPPED or NEUTRAL, or none, is NOTRUN — crew's ci.yml on a draft: the
#     run happened and nothing in it ran; green otherwise.
#   - A status context grades pending on PENDING or EXPECTED, green on
#     SUCCESS, red on anything else.
#
# The head's word: draft (the PR is a draft) | moved (the payload's head is
# not $head) | then, worst first, red | pending | notrun (some CI has not run
# yet, or nothing reported) | green (a CI run passed and nothing else is
# worse). notrun is not a pass: ready-ci.sh holds it for a grace and only
# then reads the head as having no CI.
#
# Input: the GraphQL payload of shared/lib/ready-ci.sh.
# Args: $head (the head the caller acts on), $skip (JSON array of workflow
# file paths that are not CI).

def worst: if index("red") != null then "red" elif index("pending") != null then "pending"
  elif index("notrun") != null then "notrun" elif index("green") != null then "green" else "notrun" end;

def run_grade:
  if .status != "COMPLETED" then "pending"
  elif .conclusion == "SUCCESS" then "green"
  elif .conclusion == "SKIPPED" or .conclusion == "NEUTRAL" then "notrun"
  elif .conclusion == "ACTION_REQUIRED" then "pending"
  else "red" end;

def suite_grade:
  (.conclusion // "") as $sc
  | if ["FAILURE", "STARTUP_FAILURE", "TIMED_OUT", "CANCELLED", "STALE"] | index($sc) then "red"
    elif $sc == "ACTION_REQUIRED" then "pending"
    elif .status != "COMPLETED" then "pending"
    else [.runs[] | run_grade] as $g   # no runs at all: notrun
      | if ($g | index("red")) then "red" elif ($g | index("pending")) then "pending"
        elif ($g | index("green")) then "green" else "notrun" end
    end;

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
      | (.workflowRun // null) as $run
      | select($run != null or (.checkRuns.totalCount // 0) > 0)
      | ($run.file.path // null) as $path
      | select($path == null or ($skip | index([$path])) == null)
      | {key: ($path // (if $run != null then "workflow:" + ($run.workflow.name // "?") else "app:" + (.app.slug // "?") end)),
         at: (.createdAt // ""), status: (.status // ""), conclusion: (.conclusion // ""),
         runs: [.checkRuns.nodes[]? | {status: (.status // ""), conclusion: (.conclusion // "")}]} ]
    | group_by(.key)
    | map((map(.at) | max) as $newest | [.[] | select(.at == $newest) | suite_grade] | worst) as $suites
    | ([$c.status.contexts[]? | status_grade]) as $statuses
    | ($suites + $statuses) | worst
  end
