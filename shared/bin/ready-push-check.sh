#!/usr/bin/env bash
# shared/bin/ready-push-check.sh — never push to a ready pull request (#981).
#
# A builder works its PR in DRAFT and marks it ready to submit it; CI runs on
# the ready head and the panel reviews what CI passed. A push to a READY PR
# would put an untested head in front of reviewers, so a builder that must
# push to one first returns it to draft itself (`gh pr ready --undo`). Once
# heavy-duty/ceremony#645 ships, ceremony converts a pushed-to ready PR back
# to draft on its own; this check stops the push before it lands either way.
#
# Shaped as a git pre-push hook body: argv is <remote-name> <remote-url> and
# stdin carries git's `<local ref> <local sha> <remote ref> <remote sha>`
# lines. For every branch the push updates, it looks up the open pull request
# whose head is that branch on that remote's owner, in the repository named by
# the `origin` remote (READY_PUSH_REPO overrides it). Exit 1, with what to do
# on stderr, when one of them is ready; exit 0 otherwise.
#
# FAILS OPEN ON PURPOSE. This is workflow hygiene, not a security gate: a gh
# outage or an unparseable remote must not stop a builder pushing to its own
# draft, so a failed lookup says so on stderr and allows the push. (The
# secrets gate, crew#1006, is the one that fails closed.) It is not wired
# into a hook yet: whichever of #981 and #1006 merges second adds its call to
# push-gate.sh's pre-push. Until then the rule lives in the builder prompts.
#
# Usage: ready-push-check.sh <remote-name> <remote-url> < pre-push-lines
set -uo pipefail

remote_name="${1:-}"
remote_url="${2:-}"
ZERO=0000000000000000000000000000000000000000

# owner_repo URL — `owner/repo` from an https, ssh or scp-style GitHub URL.
owner_repo() {
  local u="${1%/}"
  u="${u%.git}"
  u="${u#*://}"           # scheme
  u="${u#*@}"             # credentials or git@
  u="${u#*[:/]}"          # host, then : or /
  case "$u" in */*/*|'') return 1 ;; */*) printf '%s\n' "$u" ;; *) return 1 ;; esac
}

say() { printf 'ready-push-check: %s\n' "$*" >&2; }

repo="${READY_PUSH_REPO:-}"
if [ -z "$repo" ]; then
  repo="$(owner_repo "$(git remote get-url origin 2>/dev/null)")" || repo=""
fi
head_owner="$(owner_repo "$remote_url")" || head_owner=""
head_owner="${head_owner%%/*}"
if [ -z "$repo" ] || [ -z "$head_owner" ]; then
  say "could not tell which repository or fork this push is for; not checking (fail open)"
  exit 0
fi

refused=0
while read -r _local_ref local_sha remote_ref _remote_sha; do
  [ -n "${remote_ref:-}" ] || continue
  [ "$local_sha" != "$ZERO" ] || continue          # a branch deletion
  case "$remote_ref" in refs/heads/*) ;; *) continue ;; esac
  branch="${remote_ref#refs/heads/}"
  if ! ready="$(gh pr list -R "$repo" --state open --head "$branch" \
      --json number,isDraft,headRepositoryOwner 2>/dev/null \
      | jq -r --arg o "$head_owner" \
          '.[] | select((.headRepositoryOwner.login // "" | ascii_downcase) == ($o | ascii_downcase))
               | select(.isDraft | not) | .number')"; then
    say "could not look up the pull request for $head_owner:$branch in $repo; not checking (fail open)"
    continue
  fi
  for num in $ready; do
    say "REFUSED: $repo#$num is READY for review; a ready PR is never pushed to (#981)."
    say "Return it to draft first, then push, finish, and mark it ready again:"
    say "  gh pr ready $num -R $repo --undo"
    refused=1
  done
done

[ "$refused" -eq 0 ] || say "nothing was pushed${remote_name:+ to $remote_name}"
exit "$refused"
