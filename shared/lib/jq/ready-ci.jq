# ready-ci.jq — has CI run on this head since it was submitted (#981)?
#
# head-checks.jq grades the rollup GitHub keeps at a head. That rollup is not
# evidence that CI ran on the READY head: right after a PR is marked ready it
# still holds the draft run's SKIPPED jobs beside the guards' SUCCESS and reads
# green; a queued run has no startedAt and loses the newest-per-check collapse
# to those stale entries; a workflow's later `needs:` jobs are not in the
# rollup until their wave starts; and a rollup of housekeeping alone reads
# none. Each of those requested a panel, or started a review, before CI had
# said anything. So a head passes only on a POSITIVE signal, graded here from
# the head commit's check suites and commit statuses:
#
#   inflight  a check suite or a commit status at this head has not finished
#   fresh     everything finished, and something finished was created at or
#             after the anchor: the later of the PR's latest
#             ReadyForReviewEvent and the head commit's committedDate
#   awaiting  nothing since the anchor yet, the repository has PR CI, and the
#             grace has not run out (runs are created queued as soon as the
#             event fires, so a run due is a matter of seconds)
#   expired   the same, past the grace: every PR workflow was filtered out
#             (paths) for this head. The caller reads it as no CI, and says so
#   none      the repository has no PR CI at all and nothing reported
#
# Check suites with no check runs are not evidence (GitHub leaves an empty
# suite for an app that ran nothing), and housekeeping's own suites are not
# CI (the label machine, as head-checks.jq's head_evidence reads it). Every
# other app counts: a third-party CI's suite or commit status is CI too.
#
# Input: the GraphQL payload of shared/lib/ready-ci.sh (data.repository.
# pullRequest with timelineItems and commits(last:1)).
# Args: $head (the head the caller would act on), $has_ci (true|false),
# $now and $grace (epoch seconds).
# Output: one word, or `moved` when the payload's head commit is not $head.

def iso2epoch: if . == null or . == "" then 0 else (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) end;

.data.repository.pullRequest as $pr
| ($pr.commits.nodes[0].commit // {}) as $c
| if ($c.oid // "") != $head then "moved" else
  ([$pr.timelineItems.nodes[]? | .createdAt // empty] | max // "") as $ready
  | ([$ready, ($c.committedDate // "")] | max) as $anchor
  | [$c.checkSuites.nodes[]?
      | select(((.workflowRun.workflow.name // "") != "housekeeping")
               and ((.checkRuns.totalCount // 0) > 0))
      | {done: (.status == "COMPLETED"), at: (.createdAt // "")}] as $suites
  | [$c.status.contexts[]?
      | (.state // "") as $st
      | {done: ((["PENDING", "EXPECTED"] | index($st)) == null), at: (.createdAt // "")}] as $statuses
  | ($suites + $statuses) as $ci
  | if ($ci | map(.done | not) | any) then "inflight"
    elif ($ci | map(.at >= $anchor) | any) then "fresh"
    elif $has_ci | not then "none"
    elif ($now - ($anchor | iso2epoch)) >= $grace then "expired"
    else "awaiting" end
  end
