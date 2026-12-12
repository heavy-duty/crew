#!/usr/bin/env bash
# shared/test/ready-push-check.sh — never push to a ready pull request (#981).
# Drives shared/bin/ready-push-check.sh as git drives a pre-push hook: argv is
# the remote's name and URL, stdin is git's ref lines. gh is a PATH stub that
# answers from a fixture listing and records what it was asked.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CHECK="$SHARED/bin/ready-push-check.sh"

mkdir -p "$TMP/bin" "$TMP/repo"
cat >"$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$RPC_CALLS"
[ "${RPC_GH_FAIL:-0}" -eq 0 ] || exit 1
printf '%s\n' "$RPC_LISTING"
EOF
chmod +x "$TMP/bin/gh"
git -C "$TMP/repo" init -q
git -C "$TMP/repo" remote add origin https://github.com/up/repo.git
export RPC_CALLS="$TMP/calls"

SHA=1111111111111111111111111111111111111111
ZERO=0000000000000000000000000000000000000000
BRANCH_LINE="refs/heads/build/7-x $SHA refs/heads/build/7-x $ZERO"
FORK_URL=https://github.com/me-bot/repo.git

# rpc LISTING STDIN [URL] -> "<rc>" ; stderr lands in $TMP/err
rpc() {
  local rc
  : >"$RPC_CALLS"
  ( cd "$TMP/repo" && RPC_LISTING="$1" PATH="$TMP/bin:$PATH" \
      bash "$CHECK" fork "${3:-$FORK_URL}" <<<"$2" >/dev/null 2>"$TMP/err" )
  rc=$?
  printf '%s' "$rc"
}
pr() { # number draft owner
  jq -cn --argjson n "$1" --argjson d "$2" --arg o "$3" \
    '{number:$n,isDraft:$d,headRepositoryOwner:{login:$o}}'
}

READY="[$(pr 7 false me-bot)]"
DRAFT="[$(pr 7 true me-bot)]"
OTHER="[$(pr 8 false someone-else)]"

t ready-pr-push-is-refused 1 "$(rpc "$READY" "$BRANCH_LINE")"
t ready-pr-refusal-names-the-undo 1 "$(grep -c 'gh pr ready 7 -R up/repo --undo' "$TMP/err")"
t ready-pr-lookup-is-the-upstream-head-branch 1 \
  "$(grep -c -- '^pr list -R up/repo --state open --head build/7-x ' "$RPC_CALLS")"
t draft-pr-push-is-allowed 0 "$(rpc "$DRAFT" "$BRANCH_LINE")"
t no-pr-yet-push-is-allowed 0 "$(rpc '[]' "$BRANCH_LINE")"
t same-branch-on-another-fork-is-not-mine 0 "$(rpc "$OTHER" "$BRANCH_LINE")"
t ssh-remote-url-is-read 1 "$(rpc "$READY" "$BRANCH_LINE" git@github.com:me-bot/repo.git)"
t owner-match-ignores-case 1 "$(rpc "$READY" "$BRANCH_LINE" https://github.com/Me-Bot/repo)"
# A branch deletion and a tag push publish no PR head: nothing is looked up.
t deleting-a-branch-is-not-checked 0 "$(rpc "$READY" "refs/heads/build/7-x $ZERO refs/heads/build/7-x $SHA")"
t tag-push-is-not-checked 0 "$(rpc "$READY" "refs/tags/v1 $SHA refs/tags/v1 $ZERO")"
t nothing-looked-up-for-a-tag 0 "$(grep -c . "$RPC_CALLS")"
# Fail open: hygiene, not a security gate. Say so, and let the push go.
t lookup-failure-fails-open 0 "$(RPC_GH_FAIL=1 rpc "$READY" "$BRANCH_LINE")"
t lookup-failure-is-said 1 "$(grep -c 'fail open' "$TMP/err")"
t unparseable-remote-fails-open 0 "$(rpc "$READY" "$BRANCH_LINE" /srv/git/fork.git)"
# READY_PUSH_REPO names the repository when origin is not it.
t repo-override-is-used 1 "$(READY_PUSH_REPO=other/repo rpc "$READY" "$BRANCH_LINE")"
t repo-override-lookup 1 "$(grep -c -- '^pr list -R other/repo ' "$RPC_CALLS")"
# Two branches in one push: one ready PR is enough to refuse the whole push.
t one-ready-branch-refuses-the-push 1 \
  "$(rpc "$READY" "$BRANCH_LINE"$'\n'"refs/heads/other $SHA refs/heads/other $ZERO")"

suite_finish
