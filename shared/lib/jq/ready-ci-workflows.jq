# ready-ci-workflows.jq — the default branch's workflow files, as the CI gate
# reads them (#981), with ceremony's semantics (heavy-duty/ceremony#659,
# lib/ready-ci.sh) so the engine's request gate and ceremony's merge gate
# agree on what CI is.
#
# Input: the GraphQL payload of ready_ci_workflows (shared/lib/ready-ci.sh):
# the entries of HEAD:.github/workflows. Output: one object per .yml/.yaml
# file:
#   path      .github/workflows/<name>
#   unread    its text did not come back (unknown, which holds)
#   category  the first non-blank line's `# category: <c>`, else ""
#   covered   CI that must report at a ready head: an `on:` naming
#             pull_request or pull_request_target, and a category other than
#             housekeeping, release, build or deploy
#   ready     its `on:` names ready_for_review: a run starts when the PR is
#             marked ready, so only suites since that moment are its word
# No workflows directory reads as no files.

def first_line: (split("\n") | map(select(test("^\\s*$") | not)) | first // "");
def category: first_line | (capture("^#\\s*category:\\s*(?<c>[a-z]+)\\s*$").c // "");
# The words of the `on:` key: its inline value and the lines under it, to the
# next top-level key; comments dropped. Block, list (a `- ` sequence at the
# key's own indent included) and flow forms, quoted or not, reduce to the
# same words. Only that key: a step's github.event.pull_request names none.
def triggers:
  split("\n") | map(sub("\r$"; ""))
  | (map(test("^(on|\"on\"|'on'|true)\\s*:")) | index(true)) as $i
  | if $i == null then []
    else .[$i:] as $rest
         | ([$rest[1:][] | test("^[^\\s#-]")] | index(true)) as $end
         | ($rest[0:(if $end == null then ($rest | length) else $end + 1 end)])
         | map(sub("(^|\\s)#.*$"; "") | sub("^(on|\"on\"|'on'|true)\\s*:"; ""))
         | join(" ") | [splits("[^A-Za-z0-9_]+")] | map(select(. != ""))
    end;

[ (.data.repository.object.entries // [])[]
  | select((.name // "") | test("\\.ya?ml$"))
  | (.object.text // null) as $t
  | if ($t | type) != "string" then
      {path: (".github/workflows/" + .name), unread: true, category: "", covered: false, ready: false}
    else
      ($t | category) as $k | ($t | triggers) as $on
      | {path: (".github/workflows/" + .name), unread: false, category: $k,
         covered: (($on | index("pull_request") != null or index("pull_request_target") != null)
                   and (["housekeeping", "release", "build", "deploy"] | index($k)) == null),
         ready: ($on | index("ready_for_review") != null)}
    end ]
