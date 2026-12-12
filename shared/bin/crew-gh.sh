#!/usr/bin/env bash
# crew-gh.sh — `gh`, for a member whose fleet reads through the host (#1024).
#
# With HOST_MIRROR=1 in the staged fleet.conf, load_conf puts this script
# first on PATH under the name `gh` ($DUTY_DIR/.gh-shim/gh), so the duty
# scripts and the agent keep typing `gh …`. This script is the CONVENIENCE
# layer: it turns a `gh …` it understands into one of the host's typed read
# operations (floor/ghread.py, which is the boundary and validates every
# field again) and posts it on the bus as `gh-read`:
#
#   pr list|view|checks|diff   issue list|view   run list|view   repo view
#   api user
#   api [-X GET] [--paginate] repos/<owner>/<name>/…[?k=v&…] [-f k=v]…
#   api graphql -f query=<the engine's pull request query> -f owner=… -f name=… -F num=…
#
# with the flags ghread_parse below knows. The ENGINE runs gh on the host as
# this member's own GitHub entry, scoped to its repositories, and writes the
# answer back into this box (`crew-gh.sh --deliver`, into $DUTY_DIR/ghread/<id>/).
# A --jq program runs HERE, on the host's raw JSON, never on the host.
#
# ANYTHING ELSE — a write, auth, --web, --watch, --template, a search, an
# unknown flag, any other graphql — runs the box's own gh, unchanged, until
# #1024's PR 3 takes the box's token away and refuses it.
#
# What gh would have read from the working directory, the shim reads: the
# checkout's repository, and for `pr view|checks|diff` with no pull request
# named, the current branch as <fork-owner>:<branch>.
#
#   crew-gh.sh --parse ARGS…    prints the request it would post (and `jq: <prog>`), or fails
#   crew-gh.sh --deliver ID     the host's half: stdin is
#                                 CREW-GH 1 <rc> <stdout bytes> <stderr bytes>
#                                 <stdout><stderr>
#
# Waits CREW_GH_WAIT_S (120) for the engine; a bus rejection is said at once.
set -uo pipefail
export LC_ALL=C
DUTY_DIR="${DUTY_DIR:-$HOME/duty}"
ANSWERS="$DUTY_DIR/ghread"
WAIT_S="${CREW_GH_WAIT_S:-120}"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
BIN="$(dirname "$SELF")"

id_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,120}$ ]]; }

# What gh would have read from the working directory.
ghread_cwd() {
  local u
  CWD_REPO="$(git config --get crew.fork-upstream 2>/dev/null || git config --get crew.mirror-repo 2>/dev/null || true)"
  if [ -z "$CWD_REPO" ]; then
    u="$(git config --get remote.origin.url 2>/dev/null || true)"; u="${u%.git}"
    case "$u" in https://github.com/*/*) CWD_REPO="${u#https://github.com/}" ;; git@github.com:*/*) CWD_REPO="${u#git@github.com:}" ;; esac
  fi
  CWD_BRANCH="$(git symbolic-ref --short -q HEAD 2>/dev/null || true)"
  u="$(git config --get crew.fork-repository 2>/dev/null || true)"
  [ -z "$CWD_BRANCH" ] || [ -z "$u" ] || CWD_BRANCH="${u%%/*}:$CWD_BRANCH"
}

_set()  { REQ="$(jq -c --arg k "$1" --arg v "$2" '. + {($k): $v}' <<<"$REQ")"; }
_true() { REQ="$(jq -c --arg k "$1" '. + {($k): true}' <<<"$REQ")"; }
_add()  { REQ="$(jq -c --arg k "$1" --arg v "$2" '.[$k] += [$v]' <<<"$REQ")"; }
_json() { REQ="$(jq -c --arg v "$1" '. + {fields: ($v | split(","))}' <<<"$REQ")"; }
_qset() { REQ="$(jq -c --arg k "$1" --arg v "$2" '.query += {($k): $v}' <<<"$REQ")"; }

# ghread_parse ARGS… — sets REQ (the typed request) and JQ (a --jq program,
# run here); returns 1 for anything it does not map, which the real gh runs.
ghread_parse() {
  local cmd="${1:-}" sub="${2:-}" op="" a v flag pos=() repo="" method="" endpoint="" k
  local -A takes=()
  REQ='{}'; JQ=""
  case "$cmd $sub" in
    "pr list") op=pr_list
      takes=([-s]=state [--state]=state [-A]=author [--author]=author [-H]=head [--head]=head
             [-B]=base [--base]=base [-l]=+labels [--label]=+labels [-L]=limit [--limit]=limit) ;;
    "issue list") op=issue_list
      takes=([-s]=state [--state]=state [-A]=author [--author]=author [-a]=assignee [--assignee]=assignee
             [-l]=+labels [--label]=+labels [-L]=limit [--limit]=limit) ;;
    "pr view") op=pr_view; takes=([-c]=!comments [--comments]=!comments) ;;
    "pr checks") op=pr_checks ;;
    "pr diff") op=pr_diff; takes=([--name-only]=!name_only [--patch]=!patch [--color]=-) ;;
    "issue view") op=issue_view; takes=([-c]=!comments [--comments]=!comments) ;;
    "run list") op=run_list
      takes=([-b]=branch [--branch]=branch [-w]=workflow [--workflow]=workflow [-s]=status [--status]=status
             [-c]=commit [--commit]=commit [-L]=limit [--limit]=limit) ;;
    "run view") op=run_view; takes=([-j]=job [--job]=job [--log]='!log' [--log-failed]='!log_failed') ;;
    "repo view") op=repo_view ;;
    api*) ghread_parse_api "${@:2}"; return ;;
    *) return 1 ;;
  esac
  shift 2
  takes+=([-R]=repo [--repo]=repo [--json]=json [-q]=jq [--jq]=jq)
  while [ $# -gt 0 ]; do
    a="$1"; shift
    case "$a" in
      --) pos+=("$@"); break ;;
      --*=*) flag="${a%%=*}"; v="${a#*=}"; [ -n "${takes[$flag]:-}" ] && [ "${takes[$flag]:0:1}" != '!' ] || return 1 ;;
      -*) flag="$a"; [ -n "${takes[$flag]:-}" ] || return 1
          if [ "${takes[$flag]:0:1}" != '!' ]; then [ $# -gt 0 ] || return 1; v="$1"; shift; fi ;;
      *) pos+=("$a"); continue ;;
    esac
    k="${takes[$flag]}"
    case "$k" in
      repo) repo="$v" ;;
      json) _json "$v" ;;
      jq) JQ="$v" ;;
      -) ;;
      '!log') _set mode log ;;
      '!log_failed') _set mode log_failed ;;
      '!'*) _true "${k#!}" ;;
      +*) _add "${k#+}" "$v" ;;
      *) _set "$k" "$v" ;;
    esac
  done
  [ ${#pos[@]} -le 1 ] || return 1
  case "$op" in
    pr_view|pr_checks|pr_diff)
      v="${pos[0]:-$CWD_BRANCH}"; v="${v#\#}"; [ -n "$v" ] || return 1
      case "$v" in *://*) return 1 ;; esac
      _set pr "$v" ;;
    issue_view) v="${pos[0]:-}"; v="${v#\#}"; [[ "$v" =~ ^[0-9]+$ ]] || return 1; _set number "$v" ;;
    run_view) [[ "${pos[0]:-}" =~ ^[0-9]+$ ]] || return 1; _set run "${pos[0]}" ;;
    repo_view) [ -z "$repo" ] || return 1; repo="${pos[0]:-}" ;;
    *) [ ${#pos[@]} -eq 0 ] || return 1 ;;
  esac
  repo="${repo:-$CWD_REPO}"
  [ -z "$repo" ] || _set repo "$repo"
  _set op "$op"
}

# api: GET of user or repos/…, or the engine's pull request graphql query.
ghread_parse_api() {
  local a v flag method="" endpoint="" paginate=0 fields=() q kv qs=()
  while [ $# -gt 0 ]; do
    a="$1"; shift
    case "$a" in
      -X|--method) [ $# -gt 0 ] || return 1; method="${1^^}"; shift ;;
      -X?*) method="${a#-X}"; method="${method^^}" ;;
      --method=*) method="${a#--method=}"; method="${method^^}" ;;
      -f|-F|--field|--raw-field) [ $# -gt 0 ] || return 1; fields+=("$a" "$1"); shift ;;
      --field=*|--raw-field=*) fields+=("${a%%=*}" "${a#*=}") ;;
      -q|--jq) [ $# -gt 0 ] || return 1; JQ="$1"; shift ;;
      --jq=*) JQ="${a#--jq=}" ;;
      --paginate) paginate=1 ;;
      -*) return 1 ;;
      *) [ -z "$endpoint" ] || return 1; endpoint="$a" ;;
    esac
  done
  endpoint="${endpoint#/}"
  [ -z "$method" ] || [ "$method" = GET ] || return 1
  if [ "$endpoint" = graphql ]; then
    [ -z "$method" ] && [ "$paginate" -eq 0 ] || return 1
    local query="" owner="" name="" num="" i
    for ((i = 0; i < ${#fields[@]}; i += 2)); do
      kv="${fields[i+1]}"
      case "${fields[i]}:$kv" in
        *:*=@*) return 1 ;;
        -f:query=*|--raw-field:query=*) query="${kv#query=}" ;;
        -f:owner=*|--raw-field:owner=*|-F:owner=*|--field:owner=*) owner="${kv#owner=}" ;;
        -f:name=*|--raw-field:name=*|-F:name=*|--field:name=*) name="${kv#name=}" ;;
        -F:num=*|--field:num=*) num="${kv#num=}" ;;
        *) return 1 ;;
      esac
    done
    [ -n "$query" ] && [ -n "$owner" ] && [ -n "$name" ] && [[ "$num" =~ ^[0-9]+$ ]] || return 1
    _set op graphql_pr; _set repo "$owner/$name"; _set number "$num"; _set query "$query"
    return 0
  fi
  # Fields without a method make gh POST: not a read.
  [ ${#fields[@]} -eq 0 ] || [ "$method" = GET ] || return 1
  if [ "$endpoint" = user ]; then
    [ ${#fields[@]} -eq 0 ] && [ "$paginate" -eq 0 ] || return 1
    _set op user; return 0
  fi
  [ -z "$CWD_REPO" ] || { endpoint="${endpoint//\{owner\}/${CWD_REPO%%/*}}"; endpoint="${endpoint//\{repo\}/${CWD_REPO#*/}}"; }
  case "$endpoint" in repos/?*/?*) ;; *) return 1 ;; esac
  REQ='{"query":{}}'
  q=""; [[ "$endpoint" != *\?* ]] || { q="${endpoint#*\?}"; endpoint="${endpoint%%\?*}"; }
  [[ "$q" != *[%+]* ]] || return 1
  if [ -n "$q" ]; then
    IFS='&' read -ra qs <<<"$q"
    for a in "${qs[@]}"; do [ -z "$a" ] || _qset "${a%%=*}" "${a#*=}"; done
  fi
  local i
  for ((i = 0; i < ${#fields[@]}; i += 2)); do
    kv="${fields[i+1]}"; [[ "$kv" == *=* && "${kv#*=}" != @* ]] || return 1
    _qset "${kv%%=*}" "${kv#*=}"
  done
  _set op api_get; _set path "$endpoint"
  [ "$paginate" -eq 0 ] || REQ="$(jq -c '. + {paginate: true}' <<<"$REQ")"
}

real_gh() { # the box's own gh: the first on PATH that is not this script
  local d g
  if [ -n "${CREW_GH_REAL:-}" ]; then printf '%s\n' "$CREW_GH_REAL"; return 0; fi
  IFS=: read -ra dirs <<<"$PATH"
  for d in "${dirs[@]}"; do
    g="$d/gh"
    if [ -x "$g" ] && [ ! -d "$g" ] && [ "$(readlink -f "$g")" != "$SELF" ]; then
      printf '%s\n' "$g"; return 0
    fi
  done
  return 1
}

deliver() { # ID — stdin: the framed answer
  local id="$1" magic ver rc nout nerr tmp
  id_ok "$id" || { echo "crew-gh: '$id' is not a message id" >&2; exit 2; }
  IFS=' ' read -r magic ver rc nout nerr || { echo "crew-gh: no header" >&2; exit 2; }
  [ "$magic $ver" = "CREW-GH 1" ] || { echo "crew-gh: not an answer this version reads" >&2; exit 2; }
  [[ "$rc" =~ ^[0-9]{1,3}$ && "$nout" =~ ^[0-9]{1,12}$ && "$nerr" =~ ^[0-9]{1,12}$ ]] \
    || { echo "crew-gh: a malformed header" >&2; exit 2; }
  mkdir -p "$ANSWERS" || exit 1
  tmp="$(mktemp -d "$ANSWERS/.in.XXXXXX")" || exit 1
  if head -c "$nout" >"$tmp/out" && head -c "$nerr" >"$tmp/err" \
     && [ "$(stat -c %s "$tmp/out")" = "$nout" ] && [ "$(stat -c %s "$tmp/err")" = "$nerr" ] \
     && printf '%s\n' "$rc" >"$tmp/rc" && mv -T "$tmp" "$ANSWERS/$id"; then
    exit 0
  fi
  rm -rf "$tmp"
  echo "crew-gh: the answer to $id could not be written whole" >&2
  exit 1
}

case "${1:-}" in
  --deliver) deliver "${2:-}" ;;
  --parse)
    shift; command -v jq >/dev/null || exit 1
    ghread_cwd
    ghread_parse "$@" || exit 1
    printf '%s\n' "$REQ"; [ -z "$JQ" ] || printf 'jq: %s\n' "$JQ"
    exit 0 ;;
esac

passthrough() {
  local g
  g="$(real_gh)" || { echo "crew-gh: no gh on PATH for '$*'" >&2; exit 127; }
  exec "$g" "$@"
}

command -v jq >/dev/null || passthrough "$@"
ghread_cwd
ghread_parse "$@" || passthrough "$@"

# Answers nobody read (a shim that gave up) go after an hour.
find "$ANSWERS" -mindepth 1 -maxdepth 1 -mmin +60 -exec rm -rf {} + 2>/dev/null || true
id="$("$BIN/crew-post.sh" gh-read --body "$REQ")" \
  || { echo "crew-gh: the read could not be posted to the host" >&2; exit 1; }
deadline=$(( $(date +%s) + WAIT_S ))
reply="$DUTY_DIR/inbox/new/$id.reply"
while :; do
  if [ -f "$ANSWERS/$id/rc" ]; then
    rc="$(cat -- "$ANSWERS/$id/rc")"
    if [ -n "$JQ" ] && [ "${rc:-1}" = 0 ]; then
      jq -r " $JQ" <"$ANSWERS/$id/out"; rc=$?  # the space: a program is never read as a flag
      [ "$rc" -eq 0 ] || rc=1
    else
      cat -- "$ANSWERS/$id/out"
    fi
    cat -- "$ANSWERS/$id/err" >&2
    rm -rf -- "${ANSWERS:?}/$id"
    [ ! -f "$reply" ] || mv -f -- "$reply" "$DUTY_DIR/inbox/cur/" 2>/dev/null || true
    exit "${rc:-1}"
  fi
  if [ -f "$reply" ] && [ "$(jq -r '.outcome // empty' "$reply" 2>/dev/null)" = rejected ]; then
    echo "crew-gh: the host refused this read: $(jq -r '.reason // "no reason given"' "$reply")" >&2
    mkdir -p "$DUTY_DIR/inbox/cur" && mv -f -- "$reply" "$DUTY_DIR/inbox/cur/" 2>/dev/null
    exit 1
  fi
  [ "$(date +%s)" -lt "$deadline" ] || { echo "crew-gh: the host did not answer within ${WAIT_S}s (is the floor running?)" >&2; exit 1; }
  sleep 0.2
done
