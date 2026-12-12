#!/usr/bin/env bash
# shared/bin/push-gate.sh — the git hooks every session's git runs (#1006).
#
# run_session points a session's git at a directory of small hook files that
# call this script (GIT_CONFIG_* core.hooksPath, which outranks every config
# file), so a session's `git push` — to any remote, by any name, alias or
# URL, through /usr/bin/git or any other git binary that reads the
# environment — runs the pre-push checks below before git sends anything.
# The first is the builder's secrets gate (_wt_push_gate_hits in
# duty-builder.sh): it reads everything the push would publish and, on a hit,
# refuses the push. Nothing leaves the box, the tree and the commits stay
# exactly as they were, the session is told what to fix (never the secret),
# and a `PUSH REFUSED` line lands in duty.log, which the store ingests and the
# sentinel raises as a `push-refused` finding until an operator dismisses it.
#
# Every other hook name, and pre-push after the checks pass, CHAINS to the
# repository's own hook: the core.hooksPath its config files set (husky's,
# say), or $GIT_COMMON_DIR/hooks. A session's repository keeps its hooks.
#
# THE DIRECTORY AND ITS HOOKS ARE READ-ONLY (#1006 r1). A hook installer run
# inside a session (lefthook, `git lfs install`, simple-git-hooks from an npm
# postinstall) writes through `git rev-parse --git-path hooks`, which is this
# directory. So it is 0555 and holds plain 0555 files, never links: writing
# "into" a link would write through it, into this script. `--install`
# verifies it — exactly these files, with exactly this content and mode,
# nothing else — before every session and every duty tick. Anything else
# found there is moved aside to ../displaced/<time>/ (never deleted: it may be
# a repository's own hook), reported, and the hooks laid down again; rc 2.
#
# WHAT THIS DOES NOT STOP — the session has a shell, runs as the user that
# owns this directory and this script, and holds its own credential: git
# push --no-verify, git -c core.hooksPath=…, env -u GIT_CONFIG_COUNT, chmod,
# an edit to this script, gh api (the git data and contents endpoints), or
# any other way of moving bytes. It stops the accident, the hook installer
# and the plain `git push`. Moving every push to the host (crew#1024) is the
# enforcement.
#
# A LOCAL BARE REMOTE loses its receive-side hooks: git runs a push's
# pre-receive/update/post-receive with this environment too, from this
# directory, which has none. Only a session pushing to a repository on its own
# disk sees that; GitHub runs its own.
#
# Usage: push-gate.sh --install DIR          lay DIR's hooks down, or verify
#                                            them (rc 0 sound · 2 repaired,
#                                            said · 1 failed)
#        push-gate.sh --hook NAME DIR ARGS…  run as git runs hook NAME (what
#                                            each of DIR's files does)
set -uo pipefail

# The client-side hooks git runs from core.hooksPath. Left out on purpose:
# reference-transaction (every ref update) and post-index-change (every
# `git status`) — spawning this script there costs every session, and a
# repository that ships one is rare.
PUSH_GATE_HOOKS=(applypatch-msg pre-applypatch post-applypatch pre-commit
  pre-merge-commit prepare-commit-msg commit-msg post-commit pre-rebase
  post-checkout post-merge pre-push post-rewrite pre-auto-gc
  push-to-checkout sendemail-validate)

SELF="$(readlink -f "${BASH_SOURCE[0]}")"

# hook_body NAME DIR — the exact content of DIR's file for hook NAME.
hook_body() {
  printf '#!/bin/sh\n# crew push gate (#1006): laid down and verified by push-gate.sh --install.\nexec bash %q --hook %q %q "$@"\n' "$SELF" "$1" "$2"
}

# gate_install DIR — see the header. Prints what it found and moved.
gate_install() {
  local dir="$1" h e bad=0 moved="" aside=""
  if [ ! -e "$dir" ]; then
    mkdir -p "$dir" || return 1
    dir="$(cd "$dir" && pwd -P)" || return 1
    for h in "${PUSH_GATE_HOOKS[@]}"; do
      hook_body "$h" "$dir" >"$dir/$h" && chmod 0555 "$dir/$h" || return 1
    done
    chmod 0555 "$dir" || return 1
    return 0
  fi
  if [ ! -d "$dir" ] || [ -L "$dir" ]; then echo "push gate: $dir is not a directory"; return 1; fi
  dir="$(cd "$dir" && pwd -P)" || return 1
  [ "$(stat -c %a "$dir")" = 555 ] || bad=1
  # hook_sound NAME — DIR's file for NAME is exactly the gate's.
  hook_sound() {
    [ -f "$dir/$1" ] && [ ! -L "$dir/$1" ] && [ "$(stat -c %a "$dir/$1")" = 555 ] \
      && [ "$(cat "$dir/$1")" = "$(hook_body "$1" "$dir")" ]
  }
  for h in "${PUSH_GATE_HOOKS[@]}"; do hook_sound "$h" || bad=1; done
  while IFS= read -r -d '' e; do
    e="${e##*/}"
    case " ${PUSH_GATE_HOOKS[*]} " in *" $e "*) hook_sound "$e" && continue ;; esac
    bad=1; moved="$moved $e"
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
  [ "$bad" -eq 1 ] || return 0
  chmod u+w "$dir" || return 1
  if [ -n "$moved" ]; then
    aside="$(dirname "$dir")/displaced/$(date -u +%Y%m%dT%H%M%SZ)-$$"
    mkdir -p "$aside" || return 1
    for e in $moved; do mv -f "$dir/$e" "$aside/$e" || return 1; done
  fi
  for h in "${PUSH_GATE_HOOKS[@]}"; do
    hook_sound "$h" && continue
    rm -f "$dir/$h" && hook_body "$h" "$dir" >"$dir/$h" && chmod 0555 "$dir/$h" || return 1
  done
  chmod 0555 "$dir" || return 1
  echo "push gate: $dir had been changed —${moved:+ moved aside to $aside:$moved;} hooks and modes restored"
  return 2
}

case "${1:-}" in
  --install) gate_install "${2:?push-gate.sh --install DIR}"; exit $? ;;
  --hook) HOOK="${2:?}" GATE_DIR="${3:?}"; shift 3 ;;
  *) echo "usage: push-gate.sh --install DIR | --hook NAME DIR ARGS…" >&2; exit 2 ;;
esac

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
LIB="$(dirname "$(dirname "$SELF")")/lib"
DUTY_DIR="${DUTY_DIR:-$HOME/duty}"
IN="$(mktemp "${TMPDIR:-/tmp}/push-gate.XXXXXX")" || { echo "crew push gate: no scratch file — push refused" >&2; exit 1; }
trap 'rm -f "$IN"' EXIT
cat >"$IN"

# shellcheck source=shared/lib/common.sh disable=SC1091
source "$LIB/common.sh" >/dev/null 2>&1 || LIB_BROKEN=1
# shellcheck source=shared/lib/duty-builder.sh disable=SC1091
source "$LIB/duty-builder.sh" >/dev/null 2>&1 || true

# shown TEXT — a URL without a credential written into it.
shown() { sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@#\1#' <<<"$1"; }
# shown_refs — the refs pushed, for the record; a token-shaped one redacted.
shown_refs() {
  local r out=""
  while read -r _ _ r _; do
    [ -n "$r" ] || continue
    if ! declare -F _wt_line_secret >/dev/null || _wt_line_secret "$r"; then r="(redacted)"; fi
    out="${out:+$out,}$r"
  done <"$IN"
  printf '%s\n' "${out:-?}"
}

# stop TAG CHECK WHY ADVICE… — the one way a push is stopped: one line in
# duty.log, the session told on stderr, the hook fails, git sends nothing.
# TAG is `PUSH REFUSED` for a secret (the sentinel's push-refused finding) or
# `PUSH BLOCKED` for any other check's refusal (logged, no secrets finding).
stop() {
  local tag="$1" check="$2" why="$3"; shift 3
  printf '%s %s check=%s remote=%s url=%s refs=%s: %s\n' \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$tag" "$check" "$(shown "${REMOTE:-?}")" "$(shown "${URL:-?}")" \
    "$(shown_refs)" "$why" >>"$DUTY_DIR/duty.log" 2>/dev/null || true
  {
    echo "crew push gate: push REFUSED by $check — $why"
    echo "  Nothing was sent; your tree and commits are as they were. The refusal is recorded for the operator."
    [ "$#" -eq 0 ] || printf '  %s\n' "$@"
  } >&2
  exit 1
}

[ -z "${LIB_BROKEN:-}" ] || stop "PUSH BLOCKED" gate "the engine's common.sh could not be read" "Tell the operator."

# --- the checks ------------------------------------------------------------------
# THE CONTRACT. A check is a function given the hook's arguments, with git's
# pre-push lines on stdin, run in a subshell of its own (an `exit` in it ends
# only that check). rc 0 passes. Any other rc refuses the push: rc 3 refuses
# it as a SECRET (`PUSH REFUSED`, the push-refused finding), every other
# non-zero as `PUSH BLOCKED`. Its stdout's first line is why, every further
# line advice for the session; a check that refuses saying nothing is still
# a refusal. PRE_PUSH_CHECKS runs them in order, and the first refusal stops
# the push: a new check is a function here and one more name in the list.

# check_secrets — nothing secret-shaped in what the push would publish.
check_secrets() {
  local hits secret
  declare -F _wt_push_gate_hits >/dev/null || { echo "this engine has no push gate"; echo "Tell the operator."; return 1; }
  hits="$(_wt_push_gate_hits . "$URL")" || return 0
  secret="$(grep -vE '^(unknown|unscanned|lfs):' <<<"$hits")"
  if [ -n "$secret" ]; then
    paste -sd';' - <<<"$hits" | sed 's/;/; /g'
    echo "What a push publishes is every commit the remote does not have, not only the last, with its author, message and names:"
    echo "take the secret out of each of those commits (rewrite the unpushed history; a secret file belongs in .gitignore), then push again."
    return 3
  fi
  paste -sd';' - <<<"$hits" | sed 's/;/; /g'
  if grep -q '^lfs:' <<<"$hits"; then
    echo "Git LFS content is uploaded by git-lfs, outside this gate: commit the file without LFS, or ask the operator."
  else
    echo "This is not a secret and nothing needs rewriting: the gate could not tell what the remote already has. Fix what it names, then push again."
  fi
  return 1
}

PRE_PUSH_CHECKS=(check_secrets)

for check in "${PRE_PUSH_CHECKS[@]}"; do
  out="$( ("$check" "$@") <"$IN" )"; rc=$?
  [ "$rc" -ne 0 ] || continue
  [ -n "$out" ] || out="refused (rc $rc) without a reason"
  why="$(head -1 <<<"$out")"
  mapfile -t advice < <(tail -n +2 <<<"$out")
  if [ "$rc" -eq 3 ]; then tag="PUSH REFUSED"; else tag="PUSH BLOCKED"; fi
  stop "$tag" "$check" "$why" ${advice[@]+"${advice[@]}"}
done
chain "$@" <"$IN"
