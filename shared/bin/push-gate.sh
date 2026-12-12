#!/usr/bin/env bash
# shared/bin/push-gate.sh — the git hooks every session's git runs (#1006).
#
# run_session points a session's git at a directory of links to this script
# (GIT_CONFIG_* core.hooksPath, which outranks every config file), so a
# session's `git push` — to any remote, by any name, alias or URL, through
# /usr/bin/git or any other git binary that reads the environment — runs the
# pre-push hook below before git sends anything. It reads everything the push
# would publish with the builder's secrets gate (_wt_push_gate_hits in
# duty-builder.sh) and, on a hit, refuses the push: nothing leaves the box,
# the tree and the commits stay exactly as they were, the session is told
# what to fix (the path, never the secret), and a `PUSH REFUSED` line lands in
# duty.log, which the store ingests and the sentinel raises as a
# `push-refused` finding.
#
# Every other hook name, and pre-push after a pass, CHAINS to the
# repository's own hook: the core.hooksPath its config files set (husky's,
# say), or $GIT_COMMON_DIR/hooks. A session's repository keeps its hooks.
#
# WHAT THIS DOES NOT STOP — the session has a shell, and its own credential:
#   git push --no-verify, git -c core.hooksPath=…, env -u GIT_CONFIG_COUNT,
#   gh api (the git data and contents endpoints), or any other way of moving
#   bytes. It stops the accident and the plain `git push`; the host-side
#   enforcement is the push credential kept out of the box (crew#1006).
#
# Usage: push-gate.sh --install DIR    make DIR's hook links (idempotent)
#        <hook name> ARGS…             run as git runs a hook (via a link)
set -uo pipefail

# The client-side hooks git runs from core.hooksPath. reference-transaction is
# left out on purpose: it fires on every ref update, and a repository that
# ships one is rare.
PUSH_GATE_HOOKS=(applypatch-msg pre-applypatch post-applypatch pre-commit
  pre-merge-commit prepare-commit-msg commit-msg post-commit pre-rebase
  post-checkout post-merge pre-push post-rewrite pre-auto-gc
  push-to-checkout sendemail-validate post-index-change)

SELF="$(readlink -f "${BASH_SOURCE[0]}")"

if [ "${1:-}" = --install ]; then
  dir="${2:?push-gate.sh --install DIR}"
  mkdir -p "$dir" || exit 1
  for h in "${PUSH_GATE_HOOKS[@]}"; do
    [ "$(readlink "$dir/$h" 2>/dev/null)" = "$SELF" ] || ln -sfn "$SELF" "$dir/$h" || exit 1
  done
  exit 0
fi

HOOK="${0##*/}"
GATE_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd -P)"

# own_hooks_dir — where this repository's own hooks live: the last
# core.hooksPath a config FILE sets (never the command scope, which is ours),
# else the common git dir's hooks/. Relative paths read from here, the
# directory git runs hooks in.
own_hooks_dir() {
  local scope val dir=""
  while IFS=$'\t' read -r scope val; do
    [ "$scope" = command ] || dir="$val"
  done < <(git config --show-scope --get-all core.hooksPath 2>/dev/null)
  case "$dir" in
    "") dir="$(git rev-parse --git-common-dir 2>/dev/null)/hooks" ;;
    \~/*) dir="$HOME/${dir#\~/}" ;;
  esac
  printf '%s\n' "$dir"
}

# chain ARGS… — run the repository's own hook of this name, if it has one.
chain() {
  local dir real
  dir="$(own_hooks_dir)"
  real="$(cd "$dir" 2>/dev/null && pwd -P)" || return 0
  [ "$real" != "$GATE_DIR" ] || return 0
  [ -x "$dir/$HOOK" ] || return 0
  "$dir/$HOOK" "$@"
}

[ "$HOOK" = pre-push ] || { chain "$@"; exit $?; }

# --- pre-push ------------------------------------------------------------------
REMOTE="${1:-}" URL="${2:-${1:-}}"
# What the record says of the URL: never a credential written into it.
SHOWN_URL="$(sed -E 's#^([a-z+]+://)[^/@]*@#\1#' <<<"$URL")"
SHOWN_REMOTE="$(sed -E 's#^([a-z+]+://)[^/@]*@#\1#' <<<"$REMOTE")"
LIB="$(dirname "$(dirname "$SELF")")/lib"
DUTY_DIR="${DUTY_DIR:-$HOME/duty}"
IN="$(mktemp "${TMPDIR:-/tmp}/push-gate.XXXXXX")" || { echo "crew push gate: no scratch file — push refused" >&2; exit 1; }
trap 'rm -f "$IN"' EXIT
cat >"$IN"

# refuse WHY [ADVICE] — the one way a check stops a push: recorded in duty.log
# (a `PUSH REFUSED` line, which the sentinel raises as `push-refused`), told
# to the session on stderr, and the hook fails, so git sends nothing.
refuse() {
  local refs
  refs="$(awk '{ printf "%s%s", (NR > 1 ? "," : ""), $3 }' "$IN")"
  printf '%s PUSH REFUSED remote=%s url=%s refs=%s: %s\n' \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "${SHOWN_REMOTE:-?}" "${SHOWN_URL:-?}" "${refs:-?}" "$1" \
    >>"$DUTY_DIR/duty.log" 2>/dev/null || true
  {
    echo "crew push gate: push REFUSED — $1"
    echo "  Nothing was sent; your tree and commits are as they were.${2:+ $2} The refusal is recorded for the operator."
  } >&2
  exit 1
}

# shellcheck source=shared/lib/common.sh disable=SC1091
source "$LIB/common.sh" >/dev/null 2>&1 || refuse "the engine's common.sh could not be read"
# shellcheck source=shared/lib/duty-builder.sh disable=SC1091
source "$LIB/duty-builder.sh" >/dev/null 2>&1 || true

# --- the checks ------------------------------------------------------------------
# Each is a function given the hook's arguments, with the pushed refs (git's
# pre-push lines) on stdin. It returns to pass and calls `refuse` to stop the
# push. PRE_PUSH_CHECKS runs them in order; a new check is a function here and
# one more name in the list.

# check_secrets — nothing secret-shaped in anything the push would publish (#1006).
check_secrets() {
  local hits
  declare -F _wt_push_gate_hits >/dev/null || refuse "this engine has no push gate"
  hits="$(_wt_push_gate_hits . "$URL")" || return 0
  refuse "$(paste -sd';' - <<<"$hits" | sed 's/;/; /g')" \
    "What a push publishes is every commit the remote does not have, not only the last: take the secret out of each of them (rewrite the unpushed history; a secret file belongs in .gitignore), then push again."
}

PRE_PUSH_CHECKS=(check_secrets)

for check in "${PRE_PUSH_CHECKS[@]}"; do
  "$check" "$@" <"$IN"
done
chain "$@" <"$IN"
