#!/bin/bash -p
# crew-service-wake.sh — one wake of a judgment role run as a service (#994).
#
#   crew-service-wake.sh <role> <fleet> [--timeout S] [--model M] [--autonomy propose|ring1]
#
# (--autonomy is the mechanic's alone: the sentinel never acts.)
#
# Run AS THE ROLE'S OWN USER (shared/lib/services.sh: crew-svc-<role>-<fleet>),
# e.g. by root in the box: env -i runuser -u crew-svc-mechanic-host -- crew-service-wake.sh mechanic host
#
# It is the same headless CLI call every member makes, with these things
# different (rulings D1, D2):
#
#   ONLY THE ROLE'S MCP SERVER. The agent profile's bot_cli_service_cmd builds
#   the call: no built-in tool (no shell, no file read or edit, no web), only
#   the role's own server, with nothing to approve by hand. A profile that has
#   no verified way to say that declines the hook, and the wake is refused
#   (exit 3) rather than run with more tools than the role's.
#   NO CREDENTIAL BUT THE MODEL'S. THE CALLER MUST START IT CLEAN: as root,
#   `env -i runuser -u <user> -- crew-service-wake.sh …` (or setpriv
#   --reset-env). Until the wake's first line runs, it is a process of the
#   role's uid holding whatever environment it was given, and another process
#   of that uid can read it in /proc/<pid>/environ — nothing in this script
#   can close that window, only the caller can. What the script does is a
#   backstop: it runs as `bash -p` (so BASH_ENV, ENV and exported functions
#   are never read), refuses a BASH_ENV it finds without -p, and re-executes
#   itself under `env -i` unless its environment is already the allow-list
#   below, so it does not KEEP a caller's secrets for the wake's length. The
#   CLI is exec'd through `env -i`
#   too: HOME, PATH, LANG, TMPDIR, the profile's BOT_CLI_SERVICE_ENV switches,
#   and the agent's own login, read from <dir>/credential by a fixed `bash -c`
#   just before the exec, never on a command line. The MCP server starts under
#   `env -i` and re-executes itself empty.
#   NOTHING THE ROLE COULD HAVE CHANGED RUNS. PATH is /usr/local/bin:/usr/bin:/bin
#   and nothing else (never the profile's BOT_PATH_PREPEND, which is the role's
#   own home); the CLI, timeout, env, bash, python3 and every crew file the
#   wake reads must be root's and not writable by this user, nor their folders.
#   THE PROMPT ON STDIN, from a 0600 file: the staged text is in no process's
#   argv, where every user of the box could read it in /proc/<pid>/cmdline.
#   ITS OWN USER AND FOLDER. It refuses to run as root; the folder must be
#   root's with this user's group (0750) and its leaves this user's (0700),
#   with no symlink anywhere root or the wake writes.
#
# The environment it keeps (the allow-list): CREW_SERVICES_DIR (the services
# root), CREW_SERVICES_OWNER_UID (who must own it: root, 0, unless set) and
# CREW_SERVICE_CLI (an absolute path to the agent's CLI, which the same checks
# hold to). Anything else is dropped.
#
# What the role decides lands in <dir>/outbox/new as bus messages its server
# wrote; the engine, which holds the tokens, acts on them. The wake writes, in
# <dir>/run/: last-wake.out (the CLI's own output), last-wake.err, and
# last-wake.json: start, end, rc, how many messages the wake wrote, and the
# seconds from the start to the first one (the drill's time to first action).
#
# Exit: the CLI's rc; 2 usage; 3 the agent cannot run a role as a service;
# 1 any other refusal (nothing was run).
set -uo pipefail

# --- 0. a clean environment, before anything else --------------------------------
WAKE_PATH=/usr/local/bin:/usr/bin:/bin
_wake_env_clean() {
  local kv
  while IFS= read -r -d '' kv; do
    case "${kv%%=*}" in
      PWD|OLDPWD|SHLVL|_|CREW_SERVICES_DIR|CREW_SERVICES_OWNER_UID|CREW_SERVICE_CLI|CREW_SERVICE_WAKE_CLEAN) ;;
      PATH) [ "$kv" = "PATH=$WAKE_PATH" ] || return 1 ;;
      LANG) [ "$kv" = LANG=C.UTF-8 ] || return 1 ;;
      *) return 1 ;;
    esac
  done < <(/usr/bin/env -0)
}
# Started as `bash wake` rather than through its #!/bin/bash -p line, bash has
# already sourced any BASH_ENV, as this user: say so, never go on.
if [ -n "${BASH_ENV:-}${ENV:-}" ] && ! shopt -oq privileged; then
  echo "crew-service-wake: started with BASH_ENV/ENV and without bash -p; run it directly, from a clean environment (env -i runuser …)" >&2; exit 1
fi
if ! _wake_env_clean; then
  if [ -n "${CREW_SERVICE_WAKE_CLEAN:-}" ]; then
    echo "crew-service-wake: the environment is still not clean after env -i; refusing" >&2; exit 1
  fi
  _keep=()
  for _k in CREW_SERVICES_DIR CREW_SERVICES_OWNER_UID CREW_SERVICE_CLI; do
    [ -z "${!_k:-}" ] || _keep+=("$_k=${!_k}")
  done
  exec /usr/bin/env -i PATH="$WAKE_PATH" LANG=C.UTF-8 CREW_SERVICE_WAKE_CLEAN=1 ${_keep[@]+"${_keep[@]}"} \
    /bin/bash -p "$(/usr/bin/readlink -f -- "${BASH_SOURCE[0]}")" "$@"
fi
unset CREW_SERVICE_WAKE_CLEAN

SELF="$(readlink -f -- "${BASH_SOURCE[0]}")"
SHARED="$(dirname "$(dirname "$SELF")")"
# shellcheck source=shared/lib/services.sh
. "$SHARED/lib/services.sh"

die() { echo "crew-service-wake: $1" >&2; exit "${2:-1}"; }
usage() { die "usage: crew-service-wake.sh <role> <fleet> [--timeout S] [--model M] [--autonomy propose|ring1]" 2; }

[ "$#" -ge 2 ] || usage
ROLE="$1" FLEET="$2"; shift 2
TIMEOUT=900 MODEL="" AUTONOMY=propose
while [ "$#" -gt 0 ]; do
  case "$1" in
    --timeout) [[ "${2:-}" =~ ^[1-9][0-9]{0,4}$ ]] || usage; TIMEOUT="$2"; shift 2 ;;
    --model) [[ "${2:-}" =~ ^[A-Za-z0-9._:-]{1,64}$ ]] || usage; MODEL="$2"; shift 2 ;;
    --autonomy) [ "$ROLE" = mechanic ] || usage
                case "${2:-}" in propose|ring1) AUTONOMY="$2" ;; *) usage ;; esac; shift 2 ;;
    *) usage ;;
  esac
done
USER_NAME="$(service_user "$ROLE" "$FLEET")" || exit 2
DIR="$(service_dir "$ROLE" "$FLEET")" || exit 2
read -r SERVER SERVER_SCRIPT <<<"$(service_server "$ROLE")"
[ -n "${SERVER_SCRIPT:-}" ] || die "$ROLE has no MCP server" 2
OWNER_UID="${CREW_SERVICES_OWNER_UID:-0}"
[[ "$OWNER_UID" =~ ^[0-9]{1,10}$ ]] || die "CREW_SERVICES_OWNER_UID is not a uid" 2

# --- who, and where -----------------------------------------------------------
[ "$EUID" -ne 0 ] || die "refusing to run the $ROLE as root: run it as $USER_NAME (env -i runuser -u $USER_NAME -- $SELF $ROLE $FLEET)"
MY_GID="$(id -g)"
want() { local why; why="$(service_want_dir "$@")" || die "$why"; }
[ -d "$DIR" ] || die "$DIR does not exist (service_provision $ROLE $FLEET, as root)"
want "$DIR" "$OWNER_UID" 750 "$MY_GID"
want "$DIR/outbox" "$OWNER_UID" 750 "$MY_GID"
for d in $SERVICE_ROLE_DIRS; do want "$DIR/$d" "$EUID" 700; done
for f in home/.config/gh/hosts.yml home/.git-credentials home/.netrc; do
  [ ! -e "$DIR/$f" ] || die "$DIR/$f is a GitHub credential in the $ROLE's reach; the engine holds those (remove it)"
done
# One wake of a role at a time: a second one while the first runs is refused.
exec 9>"$DIR/run/.wake.lock" || die "cannot open $DIR/run/.wake.lock"
flock -n 9 || die "the $ROLE ($FLEET) is already awake"

# safe FILE — service_safe_file, or the wake ends saying why.
safe() { local out; out="$(service_safe_file "$1" "$OWNER_UID")" || die "$out"; printf '%s\n' "$out"; }

# --- the agent, and its restricted call ----------------------------------------
AGENT="$(tr -d '[:space:]' <"$DIR/agent" 2>/dev/null)"
if ! [[ "$AGENT" =~ ^[a-z]{1,16}$ ]] || [ ! -f "$SHARED/conf/agents/$AGENT.conf" ]; then
  die "$DIR/agent names no agent profile ('$AGENT')"
fi
for f in "$SELF" "$SHARED/lib/services.sh" "$SHARED/conf/agents/$AGENT.conf" \
         "$SHARED/bin/$SERVER_SCRIPT" "$SHARED/prompts/$ROLE-service.txt"; do
  safe "$f" >/dev/null
done
export HOME="$DIR/home"
# shellcheck disable=SC1090
. "$SHARED/conf/agents/$AGENT.conf"
PATH="$WAKE_PATH"   # whatever the profile prepended (the role's own ~/.local/bin) is not looked in
declare -F bot_cli_service_cmd >/dev/null \
  || die "the $AGENT profile has no verified way to run with only an MCP server's tools; the $ROLE cannot run as a service on it" 3
CRED_ENV=""
for kind in ${AGENT_CRED_KINDS:-}; do
  IFS=: read -r _ how name <<<"$kind"
  if [ "$how" = env ] && [[ "$name" =~ ^[A-Z][A-Z0-9_]*$ ]]; then CRED_ENV="$name"; break; fi
done
[ -n "$CRED_ENV" ] || die "the $AGENT profile names no login that travels in the environment" 3
[ -s "$DIR/credential" ] || die "$DIR/credential is empty: the engine stages the $AGENT login there"

# --- what the engine staged, as the prompt ---------------------------------------
case "$ROLE" in
  mechanic)
    STAGED="$DIR/diagnoses.json"
    jq -e '(.home | type == "string") and (.diagnoses | type == "array" and length > 0)' "$STAGED" >/dev/null 2>&1 \
      || die "$STAGED holds no diagnosis; nothing to wake for"
    jq -e '.boxes | type == "array" and length > 0 and all(.[]; type == "string" and test("^[a-z0-9][a-z0-9-]{0,62}$"))' \
      "$STAGED" >/dev/null 2>&1 || die "$STAGED holds no valid list of boxes; no remedy could be checked"
    HOME_REPO="$(jq -r .home "$STAGED")"
    BLOCK="$(jq -r '.diagnoses[] | "--- #\(.number) \(.title // "")\n\(.body // "")\n"' "$STAGED")"
    # The service's own words for the policy: it labels nothing — the host
    # does, from its message (duty-chairs.sh's _mechanic_rules tells a boxed
    # mechanic that labels the issue itself).
    if [ "$AUTONOMY" = ring1 ]; then
      RULES="under ring1 it runs hold, restart, restage and drain as soon as it has commented and labelled the issue; anything else waits for a person."
    else
      # shellcheck disable=SC2016  # the backticks are the prompt's literal prose
      RULES='every action waits for a person to label the issue `approved`; it then runs once and the host comments what happened.'
    fi
    PROMPT="$(cat "$SHARED/prompts/mechanic-service.txt")"
    PROMPT="${PROMPT//"{{HOME}}"/"$HOME_REPO"}"
    PROMPT="${PROMPT//"{{AUTONOMY_RULES}}"/"$RULES"}"
    PROMPT="${PROMPT//"{{DIAGNOSES}}"/"$BLOCK"}"
    ;;
  sentinel)
    STAGED="$DIR/findings.json"
    jq -e '(.home | type == "string") and (.findings | type == "array" and length > 0)
           and all(.findings[]; (.id | type == "string") and (.id | test("^[a-z][a-z-]{0,31}:[A-Za-z0-9][A-Za-z0-9._@/+:-]{0,159}$")))' \
      "$STAGED" >/dev/null 2>&1 || die "$STAGED holds no finding; nothing to wake for"
    # An empty list is a host with no project fleet: no target can be named.
    jq -e '.boxes | type == "array" and all(.[]; type == "string" and test("^[a-z0-9][a-z0-9-]{0,62}$"))' \
      "$STAGED" >/dev/null 2>&1 || die "$STAGED holds no valid list of boxes; no target could be checked"
    jq -e '.wake | type == "string" and test("^[0-9]{8}T[0-9]{6}Z-[0-9]{1,12}$")' \
      "$STAGED" >/dev/null 2>&1 || die "$STAGED names no wake; no diagnosis could be checked against it"
    HOME_REPO="$(jq -r .home "$STAGED")"
    ITEMS="$(jq -r '.findings[] | "- \(.id): \(.what // "" | gsub("[\n\r]"; " "))"' "$STAGED")"
    EVIDENCE="$(jq '.findings' "$STAGED")"
    PROMPT="$(cat "$SHARED/prompts/sentinel-service.txt")"
    PROMPT="${PROMPT//"{{HOME}}"/"$HOME_REPO"}"
    PROMPT="${PROMPT//"{{ITEMS}}"/"$ITEMS"}"
    PROMPT="${PROMPT//"{{EVIDENCE}}"/"$EVIDENCE"}"
    ;;
  *) die "$ROLE has no staged input the wake knows" 2 ;;
esac
umask 077
RUN="$DIR/run"
rm -f "$RUN/prompt" "$RUN/server-state.json" "$RUN/server-state.json.tmp"
printf '%s\n' "$PROMPT" >"$RUN/prompt" || die "could not write $RUN/prompt"

PY="$(safe "$(command -v python3 || echo /usr/bin/python3)")" || exit 1
ENV_BIN="$(safe /usr/bin/env)" || exit 1
BASH_BIN="$(safe /bin/bash)" || exit 1
TIMEOUT_BIN="$(safe "$(command -v timeout || echo /usr/bin/timeout)")" || exit 1
SERVER_PATH="$(safe "$SHARED/bin/$SERVER_SCRIPT")" || exit 1
# The server starts under env -i: whatever the CLI's environment holds, the
# server holds nothing (and re-executes itself empty if it ever does).
jq -n --arg name "$SERVER" --arg env "$ENV_BIN" --arg py "$PY" \
  --arg script "$SERVER_PATH" --arg dir "$DIR" \
  '{mcpServers: {($name): {type: "stdio", command: $env,
     args: ["-i", "PATH=/usr/bin:/bin", $py, "-I", $script, "--dir", $dir]}}}' \
  >"$RUN/mcp.json" || die "could not write $RUN/mcp.json"
bot_cli_service_cmd "$RUN/mcp.json" "$SERVER" "$MODEL" \
  || die "the $AGENT profile declined to build a restricted call" 3
CLI="${CREW_SERVICE_CLI:-${BOT_CLI_SERVICE_CMD[0]}}"
[[ "$CLI" == /* ]] || CLI="$(command -v -- "$CLI")" || die "no ${BOT_CLI_SERVICE_CMD[0]} in $WAKE_PATH"
BOT_CLI_SERVICE_CMD[0]="$(safe "$CLI")" || exit 1
SWITCHES=()
for kv in ${BOT_CLI_SERVICE_ENV[@]+"${BOT_CLI_SERVICE_ENV[@]}"}; do
  [[ "$kv" =~ ^[A-Z][A-Z0-9_]*=[A-Za-z0-9._-]*$ ]] && SWITCHES+=("$kv")
done

# --- the wake ----------------------------------------------------------------------
START="$(date +%s.%N)"
# fd 9, the wake's lock, stays open in timeout, the CLI and the server they
# start: a lock on an open file is held while ANY descriptor of it is open, so
# while any process of this wake lives — the wake killed -9 included — a
# second wake is refused. And the wake does not leave them behind when it can
# help it: TERM, INT or HUP to the wake ends the CLI's process group (timeout
# makes one of its own, with timeout's pid) before the wake exits. timeout
# itself passes a TERM on to that group, so the wake's own group kill counts
# once timeout is gone and its group is not: the CLI exited and left a child
# behind (a server it did not stop). That is ended too, by the trap or after
# the CLI returns, so nothing of the wake outlives it holding the lock.
(
  cd "$DIR/work" || exit 1
  # shellcheck disable=SC2016  # the inner script's expansions are its own
  exec "$ENV_BIN" -i HOME="$DIR/home" PATH="$WAKE_PATH" LANG=C.UTF-8 TMPDIR="$DIR/tmp" ${SWITCHES[@]+"${SWITCHES[@]}"} \
    "$BASH_BIN" -c 'IFS= read -r c <"$1" || [ -n "$c" ] || exit 1; export "$2=$c"; unset c; shift 2; exec "$@"' \
    crew-service-cli "$DIR/credential" "$CRED_ENV" "$TIMEOUT_BIN" -k 10 "$TIMEOUT" "${BOT_CLI_SERVICE_CMD[@]}"
) <"$RUN/prompt" >"$RUN/last-wake.out" 2>"$RUN/last-wake.err" &
CLI_PID=$!
trap 'kill -TERM -- "-$CLI_PID" "$CLI_PID" 2>/dev/null; wait "$CLI_PID"; kill -TERM -- "-$CLI_PID" 2>/dev/null; exit 143' TERM INT HUP
wait "$CLI_PID"; RC=$?
trap - TERM INT HUP
kill -TERM -- "-$CLI_PID" 2>/dev/null
END="$(date +%s.%N)"
FIRST="$(find "$DIR/outbox/new" "$DIR/outbox/cur" -type f -newermt "@$START" -printf '%T@\n' 2>/dev/null | sort -n | head -1)"
COUNT="$(find "$DIR/outbox/new" "$DIR/outbox/cur" -type f -newermt "@$START" 2>/dev/null | wc -l | tr -d ' ')"
jq -n --arg role "$ROLE" --arg fleet "$FLEET" --arg agent "$AGENT" --argjson start "$START" --argjson finish "$END" \
  --argjson rc "$RC" --argjson count "$COUNT" --arg first "$FIRST" \
  '{role: $role, fleet: $fleet, agent: $agent, start: $start, "end": $finish, rc: $rc, messages: $count,
    first_action_s: (if $first == "" then null else (($first | tonumber) - $start) end)}' \
  >"$RUN/last-wake.json" 2>/dev/null || true
echo "crew-service-wake: $ROLE ($FLEET) on $AGENT — rc $RC, $COUNT message(s) for the engine"
exit "$RC"
