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

# owner_repo URL — `owner/repo` from a GitHub remote URL: https (with or
# without credentials), ssh:// (with or without a port) or scp-style
# git@host:owner/repo.
owner_repo() {
  local u="${1%/}"
  u="${u%.git}"
  case "$u" in
    *://*)
      u="${u#*://}"       # scheme
      u="${u#*@}"         # credentials or user@
      u="${u#*/}" ;;      # host[:port]/
    *@*:*|*:*)
      u="${u#*@}"
      u="${u#*:}" ;;      # scp-style host:
    *) return 1 ;;
  esac
  case "$u" in */*/*|'') return 1 ;; ?*/?*) printf '%s\n' "$u" ;; *) return 1 ;; esac
}

say() { printf 'ready-push-check: %s\n' "$*" >&2; }

repo="${READY_PUSH_REPO:-}"
if [ -z "$repo" ]; then
  repo="$(owner_repo "$(git remote get-url origin 2>/dev/null)")" || repo=""
fi
head_repo="$(owner_repo "$remote_url")" || head_repo=""
if [ -z "$repo" ] || [ -z "$head_repo" ]; then
  say "could not tell which repository or fork this push is for; not checking (fail open)"
  exit 0
fi

# ready_prs BRANCH — the open, READY pull requests whose head is BRANCH on the
# pushed-to repository; nonzero when the lookup failed. stdin is git's ref
# list, so gh is kept off it.
# open_prs BRANCH — the open PRs whose head is this branch of this
# repository, one `<number> <ready|draft>` line each.
open_prs() {
  gh pr list -R "$repo" --state open --head "$1" \
      --json number,isDraft,headRepository,headRepositoryOwner </dev/null 2>/dev/null \
    | jq -r --arg r "$head_repo" '.[]
        | select(((.headRepositoryOwner.login // "") + "/" + (.headRepository.name // "")
                  | ascii_downcase) == ($r | ascii_downcase))
        | "\(.number) \(if .isDraft then "draft" else "ready" end)"'
}
ready_of() { awk '$2 == "ready" { print $1 }' <<<"$1"; }

refused=0
while read -r _local_ref local_sha remote_ref _remote_sha; do
  [ -n "${remote_ref:-}" ] || continue
  [ "$local_sha" != "$ZERO" ] || continue          # a branch deletion
  case "$remote_ref" in refs/heads/*) ;; *) continue ;; esac
  branch="${remote_ref#refs/heads/}"
  if ! prs="$(open_prs "$branch")"; then
    say "could not look up the pull request for $head_repo:$branch in $repo; not checking (fail open)"
    continue
  fi
  if [ -z "$prs" ]; then
    say "warning: no open pull request for $head_repo:$branch in $repo; not checked"
    continue
  fi
  ready="$(ready_of "$prs")"
  # GitHub's isDraft can lag a `gh pr ready --undo` by a moment: ask once more
  # before refusing a builder that did exactly the right thing.
  if [ -n "$ready" ]; then
    sleep "${READY_PUSH_RECHECK_SECONDS:-3}"
    prs="$(open_prs "$branch")" || prs=""
    ready="$(ready_of "$prs")"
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
