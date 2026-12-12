#!/usr/bin/env bash
# shared/test/ready-push-check.sh — never push to a ready pull request (#981).
# Drives shared/bin/ready-push-check.sh as git drives a pre-push hook: argv is
# the remote's name and URL, stdin is git's ref lines. gh is a PATH stub that
# answers per --head branch from fixture files and records what it was asked.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
export XDG_CONFIG_HOME="$TMP/xdg-empty"
CHECK="$SHARED/bin/ready-push-check.sh"

mkdir -p "$TMP/bin" "$TMP/repo" "$TMP/fx"
# The stub: the listing for branch B is $RPC_FX/<B with / as _>; when a file
# <that>.after exists, every call after the first answers from it instead (a
# draft whose isDraft lags the --undo).
cat >"$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$RPC_CALLS"
cat >/dev/null   # a gh that reads its stdin, as gh can: the hook must not hand it git's
[ "${RPC_GH_FAIL:-0}" -eq 0 ] || exit 1
head=""; prev=""
for a in "$@"; do [ "$prev" = --head ] && head="$a"; prev="$a"; done
f="$RPC_FX/${head//\//_}"
n="$(grep -c -- "--head $head " "$RPC_CALLS")"
if [ "$n" -gt 1 ] && [ -e "$f.after" ]; then cat "$f.after"; elif [ -e "$f" ]; then cat "$f"; else echo '[]'; fi
EOF
chmod +x "$TMP/bin/gh"
git -C "$TMP/repo" init -q
git -C "$TMP/repo" remote add origin https://github.com/up/repo.git
export RPC_CALLS="$TMP/calls" RPC_FX="$TMP/fx" READY_PUSH_RECHECK_SECONDS=0

SHA=1111111111111111111111111111111111111111
ZERO=0000000000000000000000000000000000000000
line() { printf 'refs/heads/%s %s refs/heads/%s %s' "$1" "$SHA" "$1" "$ZERO"; }
BRANCH_LINE="$(line build/7-x)"
FORK_URL=https://github.com/me-bot/repo.git

# rpc STDIN [URL] -> "<rc>" ; stderr lands in $TMP/err
rpc() {
  local rc
  : >"$RPC_CALLS"
  ( cd "$TMP/repo" && PATH="$TMP/bin:$PATH" \
      bash "$CHECK" fork "${2:-$FORK_URL}" <<<"$1" >/dev/null 2>"$TMP/err" )
  rc=$?
  printf '%s' "$rc"
}
pr() { # number draft owner [repo-name]
  jq -cn --argjson n "$1" --argjson d "$2" --arg o "$3" --arg r "${4:-repo}" \
    '{number:$n,isDraft:$d,headRepositoryOwner:{login:$o},headRepository:{name:$r}}'
}
fx() { # branch listing [after-listing]
  rm -f "$RPC_FX/${1//\//_}" "$RPC_FX/${1//\//_}.after"
  printf '%s\n' "$2" >"$RPC_FX/${1//\//_}"
  [ -z "${3:-}" ] || printf '%s\n' "$3" >"$RPC_FX/${1//\//_}.after"
}
READY="[$(pr 7 false me-bot)]"
DRAFT="[$(pr 7 true me-bot)]"

fx build/7-x "$READY"
t ready-pr-push-is-refused 1 "$(rpc "$BRANCH_LINE")"
t ready-pr-refusal-names-the-undo 1 "$(grep -c 'gh pr ready 7 -R up/repo --undo' "$TMP/err")"
t ready-pr-lookup-is-the-upstream-head-branch 2 \
  "$(grep -c -- '^pr list -R up/repo --state open --head build/7-x ' "$RPC_CALLS")"
fx build/7-x "$DRAFT"
t draft-pr-push-is-allowed 0 "$(rpc "$BRANCH_LINE")"
fx build/7-x '[]'
t no-pr-yet-push-is-allowed 0 "$(rpc "$BRANCH_LINE")"
# ...but not silently: a push the check could not judge says so in one line.
t no-pr-yet-is-said 1 "$(grep -c '^ready-push-check: warning: no open pull request for me-bot/repo:build/7-x in up/repo; not checked$' "$TMP/err")"
t no-pr-yet-says-one-line 1 "$(grep -c . "$TMP/err")"
fx build/7-x "$DRAFT"; rpc "$BRANCH_LINE" >/dev/null
t a-draft-pr-is-not-warned 0 "$(grep -c 'warning' "$TMP/err")"
# The head is matched by repository, owner AND name: the same branch from
# another fork, or from another repository of the same owner, is not mine.
fx build/7-x "[$(pr 8 false someone-else)]"
t same-branch-on-another-fork-is-not-mine 0 "$(rpc "$BRANCH_LINE")"
fx build/7-x "[$(pr 8 false me-bot other-repo)]"
t same-owner-other-repository-is-not-mine 0 "$(rpc "$BRANCH_LINE")"
fx build/7-x "$READY"
t ssh-scp-remote-url-is-read 1 "$(rpc "$BRANCH_LINE" git@github.com:me-bot/repo.git)"
t ssh-url-with-a-port-is-read 1 "$(rpc "$BRANCH_LINE" ssh://git@github.com:22/me-bot/repo.git)"
t https-url-with-credentials-is-read 1 "$(rpc "$BRANCH_LINE" https://x-access-token:t@github.com/me-bot/repo)"
t match-ignores-case 1 "$(rpc "$BRANCH_LINE" https://github.com/Me-Bot/Repo)"
# isDraft can lag the builder's own --undo: the second look decides.
fx build/7-x "$READY" "$DRAFT"
t lagging-draft-after-undo-is-allowed 0 "$(rpc "$BRANCH_LINE")"
t lagging-draft-was-asked-twice 2 "$(grep -c -- '--head build/7-x ' "$RPC_CALLS")"
fx build/7-x "$READY"
# A branch deletion and a tag push publish no PR head: nothing is looked up.
t deleting-a-branch-is-not-checked 0 "$(rpc "refs/heads/build/7-x $ZERO refs/heads/build/7-x $SHA")"
t tag-push-is-not-checked 0 "$(rpc "refs/tags/v1 $SHA refs/tags/v1 $ZERO")"
t nothing-looked-up-for-a-tag 0 "$(grep -c . "$RPC_CALLS")"
# Fail open: hygiene, not a security gate. Say so, and let the push go.
t lookup-failure-fails-open 0 "$(RPC_GH_FAIL=1 rpc "$BRANCH_LINE")"
t lookup-failure-is-said 1 "$(grep -c 'fail open' "$TMP/err")"
t unparseable-remote-fails-open 0 "$(rpc "$BRANCH_LINE" /srv/git/fork.git)"
# READY_PUSH_REPO names the repository when origin is not it.
t repo-override-is-used 1 "$(READY_PUSH_REPO=other/repo rpc "$BRANCH_LINE")"
t repo-override-lookup 2 "$(grep -c -- '^pr list -R other/repo ' "$RPC_CALLS")"
# Two branches in one push, each answered for itself: the ready one is found
# whichever line it is on, so both refs are checked — and gh never eats the
# ref list it is reading (a gh on that stdin loses the second line).
fx feat/a "$DRAFT"; fx feat/b "[$(pr 9 false me-bot)]"
t second-ref-ready-refuses 1 "$(rpc "$(line feat/a)"$'\n'"$(line feat/b)")"
t second-ref-is-named 1 "$(grep -c 'up/repo#9 is READY' "$TMP/err")"
t first-ref-ready-refuses 1 "$(rpc "$(line feat/b)"$'\n'"$(line feat/a)")"
fx feat/b "$DRAFT"
t two-draft-refs-pass 0 "$(rpc "$(line feat/a)"$'\n'"$(line feat/b)")"
t both-refs-looked-up "1 1" "$(grep -c -- '--head feat/a ' "$RPC_CALLS") $(grep -c -- '--head feat/b ' "$RPC_CALLS")"

suite_finish
