# shellcheck shell=bash
# shared/lib/host/rolesvc.sh — a host chair's judgment role run as a service,
# from the host (#994). Role-agnostic: the mechanic (mechsvc.sh) and the
# roles after it plug in by a descriptor and a few hooks. Sourced by cli/crew.
# Host-side only.
#
# THE SWITCH, per host, per role and explicit: the role's chair fleet's
# fleet.conf
#
#     <ROLE>_SERVICE_BOX=crew-host          (MECHANIC_SERVICE_BOX, …)
#
# names the box the role's service runs in. Unset (the default), nothing here
# runs for that role and its chair box works as it always has. Set:
#
#   - the tick never wakes the role's box, and never makes it a candidate
#     (tick_run): one answers, not two. A box found running (started by hand)
#     is staged the switch, then drained and stopped once idle
#     (svc_standdown); its own duty stands down while its staged fleet.conf
#     names a service box (shared/lib/duty-chairs.sh);
#   - each host pass (svc_pass ROLE) reads what the role answers (the role's
#     hook), stages it into the service's folder in that box, writes the
#     host's own copy beside it (what the floor checks every message
#     against), and wakes the role once, as its own user, from a clean
#     environment;
#   - the floor of the role's chair fleet collects its outbox and the engine
#     acts on each message as its App.
#
# Unset the switch (`crew <role> service off`) and the box path resumes on
# the next tick: the role's box is a chair candidate again — a retired box
# included, since retiring only stopped it.
#
# THE WAKE, run directly, never through a shell, as root in the box:
#
#     box exec BOX -- /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 \
#       /usr/sbin/runuser -u crew-svc-<role>-host -- \
#       /opt/crew/shared/bin/crew-service-wake.sh <role> host [the role's own args]
#
# `env -i` is the MUST of shared/docs/role-services.md: runuser without -l
# passes root's environment through, and until the wake's first line runs a
# process of the role's uid could read it. The PATH given is the wake's own
# allow-list. The wake runs in the background (it may take minutes); one at a
# time, by its own lock in the box and by the host's pid file here — and one
# per BOX across the roles that share it (svc_box_busy): the host box is 2 CPU
# and 4GiB. Only a wake that ends 0 marks what it was handed (woken.digest,
# written by the background watcher): a wake that failed is woken again on
# the next pass. The tick's unit is KillMode=process
# (shared/lib/host/service.sh) so the wake outlives the tick that started it.
#
# THE LEDGER, for a role that keeps one (SVC_LEDGER=1): an exit 0 says only
# that the CLI ended well, never which items it answered — it may answer 3 of
# 8 (its turn budget, a refused call). So no item is marked from the wake's
# rc. The FLOOR marks an item handed when it accepts that item's answer
# (floor/services.py mark_handed: the authoritative point, its key appended
# to service/handed). Each pass then, under service/.failures.lock:
#   - prunes `handed` to the keys still open (written whole, by a rename);
#   - settles the last wake: one that ended 0 yet left an item it was handed
#     open and unanswered counts as a failed wake (the backoff below) — the
#     item stays eligible and is staged again, never dropped unsaid;
#   - stages only the open items not handed, at most SVC_MAX of them.
# `crew <role> service off|retry` and `init --service` clear the ledger.
#
# THE TREE, /opt/crew in the box: crew's files every service runs from
# (SVC_FILES: all roles', since one box may host several), root's and not
# group- or other-writable, with every folder above them root's too — what
# the wake's own checks and the floor's check_tree (floor/services.py)
# require. `crew <role> init --service` installs it, and the agent's CLI on
# the system PATH (/usr/local/bin, root's, 0755), and provisions the role's
# user and folder (shared/lib/services.sh). Upgrades are manual while upgrade
# convergence is off (#1001): re-run `crew <role> init --service` after an
# upgrade, and it installs the tree again, whole: built beside the old one,
# then swapped in by two renames. The CLI is read from the box tenant's
# ~/.local/bin AS THE TENANT (runuser), and only when it is a file of the
# tenant's own inside its home: root reads nothing on the tenant's behalf.
#
# THE BOX is one crew minted for a service (`init --service` records it in
# <chair fleet>/service/minted, with the box's identity — its creation time,
# from `box info` — in minted.<box>.id): never a box on any fleet's roster,
# never one crew did not make for this. THE ROLES SHARE THAT TRUST: one
# role's record lets another role's init install into the same box (it
# copies the record into its own). A record whose box is gone, or whose box
# now has another identity (removed and made again by hand under the name),
# is pruned and refused. A record from before identities were kept (no .id)
# is trusted once, and takes the identity the box has then.
#
# THE LOGIN the service runs on is the chair member's own `agent:` pool entry
# (shared/lib/host/pool.sh), sent into the folder's `credential` over stdin
# when the box does not hold its current value — never on a command line,
# never read back. Its kind must be the one the wake exports (the agent's
# first env kind: claude's oauth-token).
#
# The host's own files, under the role's chair fleet's definition, service/
# (0700):
#   <role>-staged.json     what it last staged (floor/services.py staged_path)
#   woken.digest           the items (the role's keys) of the last wake that
#                          ended 0
#   handing, handed        the role's per-item ledger, when it keeps one
#                          (SVC_LEDGER): the keys handed to the last wake, and
#                          the keys whose answer the floor accepted
#   minted, minted.<box>.id  the boxes crew minted for the service, one a
#                          line, and each one's identity
#   credential.<box>.digest  the login's digest that box holds (forgotten at
#                          each install: a new folder holds none)
#   wake.pid, last-wake.log, last-wake.rc  the wake's watcher in flight, the
#                          wake's output, and how it ended
#   wake.failures, gave-up, .failures.lock  the backoff (below)
#
# A ROLE plugs in with (see mechsvc.sh):
#   svc_role_<role>                 sets the descriptor: SVC_IN (what it
#                                   answers, plural), SVC_OUT (what it writes,
#                                   plural), SVC_STAGE (the file staged),
#                                   SVC_ONE (one of SVC_IN), SVC_LIST_JQ
#                                   (status: the staged items, by jq), and
#                                   optionally SVC_LEDGER=1 (keep the ledger
#                                   above), SVC_MAX (items a wake, 0: all) and
#                                   SVC_HISTORY (the host keeps that many
#                                   wakes' copies, service/staged.d/<wake>.json:
#                                   a message names its wake, and is checked
#                                   against what that wake was handed)
#   <role>svc_prime HOME (optional) run first, in the tick's own shell
#   <role>svc_items HOME SD         the items waiting, as a JSON array of
#                                   {key, label, …}; 1 when unreadable. With a
#                                   ledger: every OPEN item, handed or not —
#                                   the layer prunes and filters
#   <role>svc_unreadable HOME       said when they could not be read
#   <role>svc_none HOME             said when nothing waits
#   <role>svc_staged HOME BOXES     stdin the items: the staged JSON (SVC_WAKE_ID
#                                   names this wake, for a role that keeps
#                                   a history)
#   <role>svc_wake_extra            sets SVC_WAKE_EXTRA (the wake's own args)
#                                   and SVC_WAKE_NOTE (said in parentheses)

SVC_FLEET=host
SVC_TREE=/opt/crew
SVC_BOX_RE='^[a-z0-9][a-z0-9-]{0,62}$'
# The roles that run as services from the host, in the order the host
# section passes them: the sentinel first (its diagnoses are what the
# mechanic answers). Each one's descriptor and hooks: sentsvc.sh, mechsvc.sh.
SVC_ROLES="sentinel mechanic"
# What the services run from, and nothing else of crew's: the wake, each
# role's MCP server and prompt, the floor's outbox watcher, the root helper,
# the services library and the agent profiles.
SVC_FILES="VERSION shared/bin/crew-service-wake.sh shared/bin/crew-service-root.sh shared/bin/crew-mcp-mechanic.py
shared/bin/crew-mcp-sentinel.py shared/bin/crew-service-outbox-watch.py shared/lib/services.sh shared/conf/agents
shared/prompts/mechanic-service.txt shared/prompts/sentinel-service.txt"
# The wake's own PATH allow-list (crew-service-wake.sh WAKE_PATH).
SVC_WAKE_PATH=/usr/local/bin:/usr/bin:/bin

# A role is one word of lowercase letters: its user (crew-svc-<role>-host)
# and its switch (<ROLE>_SERVICE_BOX) must read back one way, so a name with
# a hyphen (or anything else) is never a role, even when listed.
svc_is_role() {
  [[ "${1:-}" =~ ^[a-z]{1,16}$ ]] || return 1
  case " $SVC_ROLES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# svc_role ROLE — the descriptor: SVC_USER, SVC_KEY (the switch), SVC_UPPER,
# then the role's own (svc_role_<role>: SVC_IN, SVC_ONE, SVC_OUT, SVC_STAGE,
# SVC_LIST_JQ).
svc_role() {
  svc_is_role "$1" || return 1
  SVC_UPPER="${1^^}"; SVC_USER="crew-svc-$1-$SVC_FLEET"; SVC_KEY="${SVC_UPPER}_SERVICE_BOX"
  SVC_LEDGER=0; SVC_MAX=0; SVC_HISTORY=0
  "svc_role_$1"
}

svc_dir_of() { printf '%s/%s\n' "$(fleets_dir)" "$1"; }   # ROLE — its chair fleet's definition

# svc_box ROLE [DIR] — the switch's box, or nothing: unset, or not a box name
# (read as floor/services.py reads it: the last assignment, `export` and
# quotes off).
svc_box() {
  local role="$1" dir="${2:-}" key v
  [ -n "$dir" ] || dir="$(svc_dir_of "$role")"
  key="${role^^}_SERVICE_BOX"
  v="$(sed -n -E "s/^[[:space:]]*(export[[:space:]]+)?$key=//p" "$dir/fleet.conf" 2>/dev/null | tail -1 | tr -d '\r')"
  v="${v%"${v##*[![:space:]]}"}"
  case "$v" in \"*\"|\'*\') v="${v:1:${#v}-2}" ;; esac
  [[ "$v" =~ $SVC_BOX_RE ]] && printf '%s\n' "$v"
  return 0
}

# svc_switch_write ROLE DIR [BOX] — fleet.conf without any <ROLE>_SERVICE_BOX
# line, then BOX's (none: unset). Under the fleet definition's .config.lock
# (every fleet.conf and roster writer takes it, #1022), held from the read to
# the rename: a `crew config set` racing it never loses its change, nor this
# one. Written whole, in one rename — of the file a symlinked fleet.conf
# leads to, so the link stays a link.
svc_switch_write() {
  local role="$1" conf="$2/fleet.conf" tmp key="${1^^}_SERVICE_BOX" lk rc=0
  exec {lk}>>"$2/.config.lock" || return 1
  if ! flock -w 30 "$lk"; then exec {lk}>&-; return 1; fi
  [ ! -L "$conf" ] || conf="$(readlink -f "$conf")"
  if ! tmp="$(mktemp "$conf.XXXXXX")"; then exec {lk}>&-; return 1; fi
  if ! { grep -vE "^[[:space:]]*(export[[:space:]]+)?$key=|^# The $role runs as a service" "$conf" 2>/dev/null || true; } >"$tmp"; then
    rm -f "$tmp"; exec {lk}>&-; return 1
  fi
  [ -z "${3:-}" ] || printf '# The %s runs as a service in this box (#994): crew %s service off returns it to its box.\n%s=%s\n' "$role" "$role" "$key" "$3" >>"$tmp"
  chmod --reference="$conf" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
  mv -f "$tmp" "$conf" || { rm -f "$tmp"; rc=1; }
  exec {lk}>&-
  return "$rc"
}

# svc_killmode_why — nothing when a wake can outlive the tick that starts it;
# else why not, with what to run. The tick's systemd unit
# (<prefix>-tick.service, written by `crew service setup`) must be
# KillMode=process: under a oneshot's default every process the tick left is
# killed when it ends, the wake among them — every wake would die, and be
# retried, while the role's box stands down. A host with no such unit (no
# systemd, or ticks from cron) kills nothing. CREW_SYSTEMCTL: the suite's.
svc_killmode_why() {
  local unit out load km
  unit="$(service_conf_value CREW_UNIT_PREFIX 2>/dev/null)"; unit="${unit:-crew}-tick.service"
  out="$("${CREW_SYSTEMCTL:-systemctl}" show -p LoadState -p KillMode "$unit" 2>/dev/null)" || return 0
  load="$(sed -n 's/^LoadState=//p' <<<"$out")"; km="$(sed -n 's/^KillMode=//p' <<<"$out")"
  [ "$load" = loaded ] || return 0
  [ "$km" = process ] && return 0
  echo "$unit is KillMode=${km:-unknown}, which kills the wake when the tick ends — run: sudo crew service setup (it rewrites the unit with KillMode=process and reloads systemd)"
}

svc_state_dir() { # DIR
  ( umask 077; mkdir -p "$1/service" ) && printf '%s/service\n' "$1"
}

# svc_root BOX ARGS... — crew-service-root.sh in BOX, AS ROOT on purpose
# (provisioning and staging are root's), run directly from a clean
# environment: never a shell, never the host's environment. stdin passes.
svc_root() {
  local box="$1"; shift
  box exec "$box" -- /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin "$SVC_TREE/shared/bin/crew-service-root.sh" "$@"
}

# svc_wake_argv ROLE BOX [ARGS...] — sets SVC_WAKE_ARGV: the wake, as root in
# the box (root is box's default door), into the role's user by runuser, from
# env -i. No shell anywhere in it.
svc_wake_argv() {
  local role="$1" box="$2"; shift 2
  SVC_WAKE_ARGV=(box exec "$box" -- /usr/bin/env -i "PATH=$SVC_WAKE_PATH" LANG=C.UTF-8
    /usr/sbin/runuser -u "crew-svc-$role-$SVC_FLEET" -- "$SVC_TREE/shared/bin/crew-service-wake.sh"
    "$role" "$SVC_FLEET" "$@")
}

# svc_payload — the tree's files, as base64 of a gzipped tar.
svc_payload() {
  # shellcheck disable=SC2086  # the list is words, on purpose
  tar -C "$CREW_ROOT" -cz $SVC_FILES | base64 -w0
}

# svc_install_script ROLE AGENT PAYLOAD — the box's half of the install, as
# text, run as root through the root door (`box root BOX`, stdin). Written to
# be read, like box_mint_converge_script: a fixture pins each step.
svc_install_script() {
  local role="$1" agent="$2" payload="$3" user="crew-svc-$1-$SVC_FLEET"
  cat <<EOF
set -eu
umask 022
export DEBIAN_FRONTEND=noninteractive
command -v python3 >/dev/null && command -v jq >/dev/null && command -v flock >/dev/null && command -v runuser >/dev/null \\
  || { apt-get update -qq && apt-get install -y -qq python3 jq util-linux >/dev/null; }
# Every folder above the tree is root's and nobody else may write it: the wake
# and the floor refuse a tree any other user could swap.
for d in / /usr /usr/local /usr/local/bin; do
  [ -d "\$d" ] && [ ! -L "\$d" ] && [ "\$(stat -c %u "\$d")" = 0 ] && [ \$(( 0\$(stat -c %a "\$d") & 022 )) -eq 0 ] \\
    || { echo "crew-install: \$d is not root's alone (a link, another owner, or group/other-writable) — nothing installed" >&2; exit 1; }
done
[ ! -L /opt ] || { echo "crew-install: /opt is a link — nothing installed" >&2; exit 1; }
install -d -m 0755 -o root -g root /opt
[ ! -L $SVC_TREE ] || { echo "crew-install: $SVC_TREE is a link — nothing installed" >&2; exit 1; }
rm -rf $SVC_TREE.new $SVC_TREE.old
install -d -m 0755 -o root -g root $SVC_TREE.new
printf '%s' '$payload' | base64 -d | tar --no-same-owner --no-same-permissions -C $SVC_TREE.new -xz
chown -R root:root $SVC_TREE.new
chmod -R go-w $SVC_TREE.new
if [ -d $SVC_TREE ]; then mv $SVC_TREE $SVC_TREE.old; fi
mv $SVC_TREE.new $SVC_TREE
rm -rf $SVC_TREE.old
# The agent's CLI on the system PATH, root's: the wake runs nothing the role
# (or the box's tenant) could change. The tenant's own copy is where rig put it
# (~/.local/bin/$agent, a link into ~/.local/share): only a file of the
# tenant's own, inside its home, with no other name, and READ AS THE TENANT —
# a link swapped in after these checks reads only what the tenant may.
home="\$(getent passwd $agent | cut -d: -f6)"
uid="\$(getent passwd $agent | cut -d: -f3)"
if [ -n "\$home" ] && [ -n "\$uid" ] && { [ -e "\$home/.local/bin/$agent" ] || [ -L "\$home/.local/bin/$agent" ]; }; then
  cli="\$(readlink -f "\$home/.local/bin/$agent" 2>/dev/null || true)"
  case "\$cli" in "\${home%/}"/*) ;; *) echo "crew-install: the tenant's ~/.local/bin/$agent leads outside its home (\${cli:-nowhere}) — nothing installed" >&2; exit 1 ;; esac
  [ -f "\$cli" ] && [ ! -L "\$cli" ] || { echo "crew-install: \$cli is not a regular file — nothing installed" >&2; exit 1; }
  [ "\$(stat -c %u "\$cli")" = "\$uid" ] || { echo "crew-install: \$cli is not the tenant's own (owner uid \$(stat -c %u "\$cli"), the tenant's \$uid) — nothing installed" >&2; exit 1; }
  [ "\$(stat -c %h "\$cli")" = 1 ] || { echo "crew-install: \$cli has another name (a hard link) — nothing installed" >&2; exit 1; }
  rm -f /usr/local/bin/$agent.new
  ( umask 077; /usr/bin/env -i /usr/sbin/runuser -u $agent -- /usr/bin/cat -- "\$cli" >/usr/local/bin/$agent.new ) \\
    || { rm -f /usr/local/bin/$agent.new; echo "crew-install: \$cli could not be read as $agent — nothing installed" >&2; exit 1; }
  chown root:root /usr/local/bin/$agent.new
  chmod 0755 /usr/local/bin/$agent.new
  mv -f /usr/local/bin/$agent.new /usr/local/bin/$agent
elif [ -x /usr/local/bin/$agent ] && [ "\$(stat -c %u /usr/local/bin/$agent)" = 0 ]; then
  echo "crew-install: no $agent in the tenant's ~/.local/bin — keeping /usr/local/bin/$agent"
else
  echo "crew-install: no $agent CLI to install (the tenant's ~/.local/bin/$agent is missing) — converge the box (rig bootstrap $agent-box)" >&2; exit 1
fi
$SVC_TREE/shared/bin/crew-service-root.sh provision $role $SVC_FLEET
printf '%s\n' $agent | $SVC_TREE/shared/bin/crew-service-root.sh stage $role $SVC_FLEET agent
echo "crew-install: ok \$(cat $SVC_TREE/VERSION) — $SVC_TREE, /usr/local/bin/$agent, $user"
EOF
}

# svc_cred_kind AGENT — the env kind the wake exports the login as: the
# profile's first `kind:env:VAR`.
svc_cred_kind() {
  local spec s
  spec="$(sed -n 's/^AGENT_CRED_KINDS="\(.*\)"$/\1/p' "$CREW_ROOT/shared/conf/agents/$1.conf" 2>/dev/null | tail -1)"
  for s in $spec; do
    case "$s" in *:env:*) printf '%s\n' "${s%%:*}"; return 0 ;; esac
  done
  return 1
}

# svc_member DIR — "name agent" of the chair's member.
svc_member() {
  awk '!/^[[:space:]]*(#|$)/ {print $1, $2; exit}' "$1/fleet.roster" 2>/dev/null
}

# svc_credential ROLE DIR BOX — the member's agent login into the service's
# folder when the box does not hold its current value. Says why on stdout and
# returns 1 when there is none to send, or it was refused.
svc_credential() (
  local role="$1" dir="$2" box="$3" name agent entry kind want have sd
  read -r name agent <<<"$(svc_member "$dir")"
  # Read by pool.sh's roster_creds_of and pool_dir, in this subshell only.
  # shellcheck disable=SC2034
  CONFIG_DIR="$dir"
  # shellcheck disable=SC2034
  ROSTER="$dir/fleet.roster"
  entry="$(roster_creds_of "$name" | grep '^agent:' | head -1)"
  if [ -z "$entry" ] || ! pool_entry_exists "$entry"; then
    echo "no agent login is assigned to $name (crew --fleet $role creds assign $name agent:<entry>)"; exit 1
  fi
  kind="$(pool_meta "$entry" kind)"
  if [ "$kind" != "$(svc_cred_kind "$agent")" ]; then
    echo "$entry is a '$kind' login; the service runs on its agent's '$(svc_cred_kind "$agent")' ($agent setup-token)"; exit 1
  fi
  sd="$(svc_state_dir "$dir")" || exit 1
  want="$(pool_want_digest "$entry")"
  have="$(cat "$sd/credential.$box.digest" 2>/dev/null)"
  [ "$want" != "$have" ] || exit 0
  if ! svc_root "$box" stage "$role" "$SVC_FLEET" credential <"$(pool_entry_path "$entry")/secret" >/dev/null 2>&1; then
    echo "$entry could not be staged into $box"; exit 1
  fi
  printf '%s\n' "$want" >"$sd/credential.$box.digest"
  echo "sent $entry"
)

# svc_awake SD — the wake in flight: its host-side watcher still alive.
svc_awake() {
  local pid
  pid="$(cat "$1/wake.pid" 2>/dev/null)"
  local cmd
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)" || return 1
  [[ "$cmd" == *crew-service-wake* ]]
}

# The watcher the wake runs under (bash -c's program; its $0 names it so
# svc_awake knows it): the wake's output in last-wake.log, how it ended in
# last-wake.rc, and what it was handed marked as handed (woken.digest) ONLY
# when it ended 0 — a wake that failed is woken again. A role's ledger is
# never written here (THE LEDGER, above).
# shellcheck disable=SC2016  # expanded by the watcher's own bash
SVC_WATCH='sd=$1; digest=$2; shift 2
"$@" >"$sd/last-wake.log" 2>&1 </dev/null
rc=$?
printf "%s\n" "$rc" >"$sd/last-wake.rc"
{
  flock -w 30 9
  if [ "$rc" -eq 0 ]; then
    printf "%s\n" "$digest" >"$sd/woken.digest"; rm -f "$sd/wake.failures" "$sd/gave-up"
  else
    n=0; read -r c _ <"$sd/wake.failures" 2>/dev/null && [[ "$c" =~ ^[0-9]+$ ]] && n=$c
    printf "%s %s\n" "$((n + 1))" "$(date +%s)" >"$sd/wake.failures"
  fi
} 9>>"$sd/.failures.lock"
exit "$rc"'

# The backoff after failed wakes: the waits after the 1st, 2nd, 3rd...
# failure IN A ROW, in seconds, whatever items each wake was handed (the
# sentinel updates its diagnoses in place: a count per set would buy every
# update a fresh run of sessions). Past the last wait the host gives up —
# said in the tick, `crew <role> service` and Needs you — until a person
# clears it (`crew <role> service retry`, `init --service`, `service off`).
# Only a wake that ends 0 clears it on its own. A wake that times out costs
# a whole session on the subscription: never every tick, never forever.
# CREW_<ROLE>_WAKE_BACKOFF overrides (the suite).
SVC_BACKOFF_DEFAULT="300 900 3600 14400"

svc_backoff_waits() { # ROLE — the waits, as words
  local v="CREW_${1^^}_WAKE_BACKOFF"
  printf '%s\n' "${!v:-$SVC_BACKOFF_DEFAULT}"
}

# svc_failures SD — "<count> <epoch of the last>" of the failed wakes in a
# row, or "0 0".
svc_failures() {
  local c at
  if read -r c at <"$1/wake.failures" 2>/dev/null && [[ "$c" =~ ^[0-9]+$ ]] && [[ "$at" =~ ^[0-9]+$ ]]; then
    echo "$c $at"
  else
    echo "0 0"
  fi
}

# svc_clear_failures ROLE SD — a person's word: the count, the give-up and
# the ledger gone. Under service/.failures.lock, as every write of them is: a retry
# landing while a tick decides is never undone by that tick.
# Fails (1), said on stderr naming the lock, when the lock cannot be taken.
svc_clear_failures() {
  # The ledger too: a person asked for a fresh start, so every open item is
  # staged again.
  if ! { flock -w 30 9 && rm -f "$2/wake.failures" "$2/gave-up" "$2/handed" "$2/handing"; } 9>>"$2/.failures.lock" 2>/dev/null; then
    echo "$1 service: could not take $2/.failures.lock (not writable, or held over 30s) — the failed wakes are NOT cleared; run it again" >&2
    return 1
  fi
}

# svc_backoff ROLE SD — nothing when a wake may run now; else why not:
# `wait <epoch it may>` or `gave-up <count>`.
svc_backoff() {
  local c at waits w
  read -r c at <<<"$(svc_failures "$2")"
  [ "$c" -gt 0 ] || return 0
  read -r -a waits <<<"$(svc_backoff_waits "$1")"
  if [ "$c" -gt "${#waits[@]}" ]; then echo "gave-up $c"; return 0; fi
  w="${waits[$((c - 1))]}"
  [ "$(date +%s)" -ge $((at + w)) ] || echo "wait $((at + w))"
}

# svc_boxes — every project fleet's member, as a JSON array: the boxes a
# service's answer may name (chairs never).
svc_boxes() {
  local id dir
  while IFS=$'\t' read -r id dir; do
    [ -n "$id" ] || continue
    sched_is_chair "$id" && continue
    awk '!/^[[:space:]]*(#|$)/ {print $1}' "$dir/fleet.roster" 2>/dev/null
  done < <(sched_fleets) | sort -u | jq -R . | jq -cs .
}

# svc_box_busy BOX [ROLE] — the role (other than ROLE) whose wake is in flight
# in BOX, or nothing: one wake at a time per box, across the roles sharing it.
svc_box_busy() {
  local r d
  for r in $SVC_ROLES; do
    [ "$r" != "${2:-}" ] || continue
    d="$(svc_dir_of "$r")"
    [ "$(svc_box "$r" "$d")" = "$1" ] || continue
    if svc_awake "$d/service"; then printf '%s\n' "$r"; return 0; fi
  done
  return 1
}

# svc_write_lines FILE — stdin's lines into FILE, whole: a temp file beside it
# (the role's own, 0600), then one rename. Never appended in place.
svc_write_lines() {
  local tmp
  tmp="$(umask 077; mktemp "$1.XXXXXX")" || return 1
  if ! { cat >"$tmp" && mv -fT "$tmp" "$1"; }; then rm -f "$tmp"; return 1; fi
}

# svc_ledger ROLE SD OPEN DRY — THE LEDGER's pass (see the header), under
# service/.failures.lock. OPEN: the open items' keys, a JSON array. Prints
# `handed <JSON array>` (the keys to leave out of this wake) on its last line;
# says before it what it settled. 1 when the lock cannot be had.
svc_ledger() {
  local role="$1" sd="$2" open="$3" dry="$4"
  ( flock -w 30 9 || exit 3
    local handed pruned rc missing n
    handed="[]"
    if [ -f "$sd/handed" ]; then
      handed="$(jq -cR -s 'split("\n") | map(select(length > 0))' "$sd/handed")" || exit 1
    fi
    pruned="$(jq -c --argjson open "$open" '[.[] | select(. as $k | $open | index([$k]))] | unique' <<<"$handed")" || exit 1
    if [ "$dry" -eq 0 ] && [ "$pruned" != "$(jq -c unique <<<"$handed")" ]; then
      jq -r '.[]' <<<"$pruned" | svc_write_lines "$sd/handed" || exit 1
    fi
    # The last wake, settled once it has ended: what it was handed that is
    # still open and was never answered.
    if [ -f "$sd/handing" ] && [ "$dry" -eq 0 ]; then
      rc="$(cat "$sd/last-wake.rc" 2>/dev/null)"
      if [ "$rc" = 0 ]; then
        missing="$(jq -R -s --argjson open "$open" --argjson h "$pruned" '
          split("\n") | map(select(length > 0)) | map(select(. as $k | ($open | index([$k])) and ($h | index([$k]) | not)))' "$sd/handing")" || exit 1
        n="$(jq length <<<"$missing")"
        if [ "$n" -gt 0 ]; then
          local c=0 c0
          read -r c0 _ <"$sd/wake.failures" 2>/dev/null && [[ "$c0" =~ ^[0-9]+$ ]] && c=$c0
          printf '%s %s\n' "$((c + 1))" "$(date +%s)" >"$sd/wake.failures"
          echo "  $role service: its last wake ended 0 but left $n of what it was handed unanswered — counted as a failed wake; they stay open and are staged again"
        fi
      elif [ -z "$rc" ]; then
        # The watcher never said how the wake ended (killed): a failed wake.
        local c=0 c0
        read -r c0 _ <"$sd/wake.failures" 2>/dev/null && [[ "$c0" =~ ^[0-9]+$ ]] && c=$c0
        printf '%s %s\n' "$((c + 1))" "$(date +%s)" >"$sd/wake.failures"
      fi
      rm -f "$sd/handing"
    fi
    echo "handed $pruned"
  ) 9>>"$sd/.failures.lock" 2>/dev/null
}

# svc_pass ROLE DRY — one host pass of the role's service (see the header).
# Silent while the switch is unset.
svc_pass() {
  local role="$1" dry="${2:-0}" dir box home sd items n digest boxes staged state why nums handing
  svc_role "$role" || return 0
  dir="$(svc_dir_of "$role")"
  box="$(svc_box "$role" "$dir")"
  [ -n "$box" ] || return 0
  home="$(registry_entries "$dir/repos.txt" | head -1)"
  [ -n "$home" ] || { echo "  $role service: no home repository (the $role fleet's repos.txt) — not woken"; return 0; }
  sd="$(svc_state_dir "$dir")" || { echo "  $role service: cannot write $dir/service — not woken"; return 0; }
  local km
  km="$(svc_killmode_why)"
  [ -z "$km" ] || { echo "  $role service: NOT WOKEN — $km; the $role box answers meanwhile"; return 0; }
  if svc_awake "$sd"; then echo "  $role service: awake in $box — nothing staged while its wake runs"; return 0; fi
  local other
  if other="$(svc_box_busy "$box" "$role")"; then
    echo "  $role service: the $other service's wake is running in $box (one wake a box) — woken once it ends"; return 0
  fi
  ! declare -F "${role}svc_prime" >/dev/null || "${role}svc_prime" "$home"
  if ! items="$("${role}svc_items" "$home" "$sd")" || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$items"; then
    echo "  $role service: $("${role}svc_unreadable" "$home") — nothing staged"; return 0
  fi
  if [ "$SVC_LEDGER" = 1 ]; then
    local led handedk
    if ! led="$(svc_ledger "$role" "$sd" "$(jq -c '[.[].key]' <<<"$items")" "$dry")"; then
      echo "  $role service: could not read its ledger under $sd/.failures.lock — nothing staged"; return 0
    fi
    grep -v '^handed ' <<<"$led" || true
    handedk="$(sed -n 's/^handed //p' <<<"$led" | tail -1)"
    items="$(jq -c --argjson h "${handedk:-[]}" --argjson max "${SVC_MAX:-0}" \
      '[.[] | select(.key as $k | $h | index([$k]) | not)] | if $max > 0 then .[:$max] else . end' <<<"$items")"
  fi
  n="$(jq length <<<"$items")"
  [ "$n" -gt 0 ] || { echo "  $role service: $("${role}svc_none" "$home")"; return 0; }
  nums="$(jq -r '[.[].label] | join(" ")' <<<"$items")"
  digest="$(jq -c '[.[].key] | sort' <<<"$items" | sha256sum | cut -c1-16)"
  if [ "$digest" = "$(cat "$sd/woken.digest" 2>/dev/null)" ]; then
    echo "  $role service: $nums already handed to its last wake — not woken again until one moves"; return 0
  fi
  local backoff
  backoff="$(svc_backoff "$role" "$sd")"
  case "$backoff" in
    gave-up*)
      # Said where a person looks: Needs you lists this file (floor/queue.py).
      # Written under the lock, and only if it still holds there: a retry
      # (Needs you's Dismiss) that cleared the count meanwhile wins.
      local lrc=0
      ( flock -w 30 9 || exit 3
        case "$(svc_backoff "$role" "$sd")" in
          gave-up*) [ -e "$sd/gave-up" ] || printf '%s %s\n' "${backoff#gave-up }" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$sd/gave-up" ;;
          *) exit 4 ;;
        esac ) 9>>"$sd/.failures.lock" 2>/dev/null || lrc=$?
      case "$lrc" in
        0) ;;
        4) echo "  $role service: its failed wakes were cleared meanwhile (crew $role service retry) — woken on the next tick"; return 0 ;;
        *) echo "  $role service: could not take $sd/.failures.lock (not writable, or held over 30s) — the give-up is not recorded for Needs you this tick" ;;
      esac
      echo "  $role service: GAVE UP after ${backoff#gave-up } failed wakes in a row — NO $SVC_UPPER ANSWERS $nums until a person clears it: crew $role service retry (its output: $sd/last-wake.log)"; return 0 ;;
    wait*) echo "  $role service: its last wake failed ($(svc_failures "$sd" | cut -d' ' -f1) in a row) — $nums wait; backing off until $(date -u -d "@${backoff#wait }" +%H:%MZ)"; return 0 ;;
  esac
  if [ "$dry" -eq 1 ]; then echo "  $role service: would stage $nums and wake it in $box"; return 0; fi
  # The box is the service's: started like any member when it is down, so a
  # box that died is up again on the next pass.
  state="$(box_state "$box")"
  if [ "$state" = stopped ]; then
    if ! box start "$box" </dev/null >/dev/null 2>&1 || ! tick_box_ready "$box" "${HOST_TICK_READY_S:-120}"; then
      echo "  $role service: $box is stopped and did not start — not woken"; return 0
    fi
    state=running
  fi
  [ "$state" = running ] || { echo "  $role service: $box is $state — not woken"; return 0; }
  why="$(svc_credential "$role" "$dir" "$box")" || { echo "  $role service: $why — not woken"; return 0; }
  boxes="$(svc_boxes)"
  SVC_WAKE_ID="$(date -u +%Y%m%dT%H%M%SZ)-$RANDOM$RANDOM"
  staged="$("${role}svc_staged" "$home" "${boxes:-[]}" <<<"$items")"
  # The host's own copy first: a message from this wake is checked against it.
  ( umask 077; printf '%s\n' "$staged" >"$sd/$role-staged.json.tmp" && mv -f "$sd/$role-staged.json.tmp" "$sd/$role-staged.json" ) \
    || { echo "  $role service: cannot write the host's copy of the staging — not woken"; return 0; }
  if [ "${SVC_HISTORY:-0}" -gt 0 ]; then
    # This wake's copy, kept beside the last SVC_HISTORY: a message that lands
    # (or is retried, or recovered at a floor restart) after the next wake
    # is still checked against what its own wake was handed.
    if ! ( umask 077; mkdir -p "$sd/staged.d" && printf '%s\n' "$staged" | svc_write_lines "$sd/staged.d/$SVC_WAKE_ID.json" ); then
      echo "  $role service: cannot keep this wake's copy of the staging — not woken"; return 0
    fi
    find "$sd/staged.d" -maxdepth 1 -name '*.json' -printf '%f\n' | sort | head -n "-$SVC_HISTORY" \
      | while read -r f; do rm -f "$sd/staged.d/$f"; done
  fi
  if ! printf '%s\n' "$staged" | svc_root "$box" stage "$role" "$SVC_FLEET" "$SVC_STAGE" >/dev/null 2>&1; then
    echo "  $role service: staging into $box failed (crew $role init --service installs its tree) — not woken"; return 0
  fi
  # The ledger: what this wake is handed, settled by the next pass against
  # what the floor accepted. Written whole, and checked: a wake whose handing
  # is not on record is not woken. last-wake.rc goes first, so the settling
  # never reads an earlier wake's.
  if [ "$SVC_LEDGER" = 1 ]; then
    handing="$(jq -r '.[].key' <<<"$items")"
    if ! { rm -f "$sd/last-wake.rc" && printf '%s\n' "$handing" | svc_write_lines "$sd/handing"; }; then
      echo "  $role service: cannot write $sd/handing — not woken"; return 0
    fi
  fi
  SVC_WAKE_EXTRA=(); SVC_WAKE_NOTE=""
  "${role}svc_wake_extra"
  svc_wake_argv "$role" "$box" ${SVC_WAKE_EXTRA[@]+"${SVC_WAKE_EXTRA[@]}"}
  # In the background, holding nothing of the tick's: every descriptor above
  # stderr is closed first — the host maintenance lock among them, which a
  # wake of minutes would otherwise hold past the tick and skip the next one.
  # The watcher's pid is written here, before the tick goes on: the next pass
  # sees the wake in flight however soon it runs.
  (
    for fd in /proc/"$BASHPID"/fd/*; do
      fd="${fd##*/}"; [[ "$fd" =~ ^[0-9]+$ ]] && [ "$fd" -gt 2 ] && eval "exec $fd>&-" 2>/dev/null
    done
    exec setsid -w bash -c "$SVC_WATCH" crew-service-wake-watch "$sd" "$digest" "${SVC_WAKE_ARGV[@]}" </dev/null >/dev/null 2>&1
  ) &
  printf '%s\n' "$!" >"$sd/wake.pid"
  echo "  $role service: staged $nums and woke it in $box as $SVC_USER${SVC_WAKE_NOTE:+ ($SVC_WAKE_NOTE)}${why:+; $why}"
}

# svc_standdown ROLE NAME DRY — the role's box while the switch is set:
# never woken, and stopped. Run as the role's chair fleet (CONFIG_DIR is its
# definition). A running box is first staged its fleet definition — the
# switch in it, so its own duty stands down should anything start it again —
# then drained to the store and stopped once no duty holds its lock. Says
# what it did; 0 when the box is down (or absent), 2 while it finishes a run,
# 1 when it could not be stopped.
svc_standdown() {
  local role="$1" name="$2" dry="${3:-0}" st pstate
  st="$(box_state "$name")"
  case "$st" in
    running) ;;
    stopped) echo "$name: the $role runs as a service — its box is stopped"; return 0 ;;
    "?") echo "$name: the $role runs as a service — it has no box"; return 0 ;;
    *) echo "$name: the $role runs as a service — its box is $st, left alone"; return 1 ;;
  esac
  if [ "$dry" -eq 1 ]; then echo "$name: the $role runs as a service — its box is up, and would be drained and stopped"; return 0; fi
  stage_fleet_definition "$name" >/dev/null 2>&1 \
    || echo "$name: its fleet definition (the switch) could not be staged — stopping it all the same"
  read -r pstate _ <<<"$(drain_probe "$name")"
  if [ "$pstate" != idle ]; then
    echo "$name: the $role runs as a service — its box is finishing a run ($pstate); stopped once it is idle"; return 2
  fi
  if ! ( CREW_DRAIN_HOLD=1 cmd_drain "$name" ) >/dev/null 2>&1; then
    echo "$name: the $role runs as a service — drain failed; not stopping a box whose evidence the store does not hold"; return 1
  fi
  if ! box down "$name" </dev/null >/dev/null 2>&1; then
    drain_hold_release "$name"; echo "$name: the $role runs as a service — stop FAILED"; return 1
  fi
  sleep_note_stop "$name" 1
  sched_awake_drop "$name"
  echo "$name: the $role runs as a service — its box was drained to the store and stopped"
}

# svc_fleet_box BOX — the fleet whose roster lists BOX, any fleet's (a
# chair's included), or nothing.
svc_fleet_box() {
  local r
  for r in "$(fleets_dir)"/*/fleet.roster; do
    [ -f "$r" ] || continue
    if awk -v b="$1" '!/^[[:space:]]*(#|$)/ && $1 == b {f=1} END {exit !f}' "$r"; then basename "$(dirname "$r")"; return 0; fi
  done
  return 1
}

# svc_box_identity BOX — the box's identity, its creation time (`box info
# --json`'s created_at), or nothing when it cannot be read.
svc_box_identity() {
  box info "$1" --json 2>/dev/null </dev/null \
    | jq -r '(if type == "array" then .[0] else . end) | .created_at // empty | strings' 2>/dev/null | head -1
}

# svc_mint_record SD BOX ID — BOX recorded as minted for this role, with ID.
svc_mint_record() {
  grep -qx -- "$2" "$1/minted" 2>/dev/null || printf '%s\n' "$2" >>"$1/minted"
  printf '%s\n' "$3" | svc_write_lines "$1/minted.$2.id"
}

# svc_mint_forget SD BOX — BOX's record gone from this role's.
svc_mint_forget() {
  [ -f "$1/minted" ] || return 0
  grep -vx -- "$2" "$1/minted" | svc_write_lines "$1/minted"
  rm -f "$1/minted.$2.id"
}

# svc_minted BOX — crew minted BOX for a service: any role's record (one host
# box serves the host's chairs, so the roles share this trust), and only while
# the box is the one recorded (its identity). A record of another identity is
# pruned: its box is gone, whatever now holds the name. A record with no
# identity (made before they were kept) is trusted once and takes the box's.
svc_minted() {
  local r sd id want
  id="$(svc_box_identity "$1")"
  [ -n "$id" ] || return 1
  for r in $SVC_ROLES; do
    sd="$(svc_dir_of "$r")/service"
    grep -qx -- "$1" "$sd/minted" 2>/dev/null || continue
    if [ ! -f "$sd/minted.$1.id" ]; then
      printf '%s\n' "$id" | svc_write_lines "$sd/minted.$1.id" && return 0
      continue
    fi
    want="$(cat "$sd/minted.$1.id" 2>/dev/null)"
    [ "$want" = "$id" ] && return 0
    svc_mint_forget "$sd" "$1"
  done
  return 1
}

# svc_minted_prune — every role's records of boxes that are gone, by a box
# list that could be read (none read: nothing pruned).
svc_minted_prune() {
  local list r sd b
  list="$(box list --json </dev/null 2>/dev/null)" && jq -e 'type == "array"' >/dev/null 2>&1 <<<"$list" || return 0
  for r in $SVC_ROLES; do
    sd="$(svc_dir_of "$r")/service"
    [ -f "$sd/minted" ] || continue
    while read -r b; do
      [ -n "$b" ] || continue
      jq -e --arg b "$b" 'any(.[]; .name == $b)' >/dev/null <<<"$list" || svc_mint_forget "$sd" "$b"
    done < <(cat "$sd/minted")
  done
}

# --- the operator's steps -------------------------------------------------------

# svc_init ROLE DIR BOX — `crew <role> init --service`: the box (minted when
# absent), the tree and the CLI in it, the user and folder, the login, and
# only then the switch.
svc_init() {
  local role="$1" dir="$2" box="$3" name agent state out why
  svc_role "$role" || die "the $role does not run as a service"
  read -r name agent <<<"$(svc_member "$dir")"
  [ -n "$name" ] || die "the $role has no member (crew $role init first)"
  [[ "$box" =~ $SVC_BOX_RE ]] || usage_error "--box takes a box name, not '$box'"
  local of sd
  if of="$(svc_fleet_box "$box")"; then
    [ "$of" != "$role" ] || die "$box is the $role's own box; the service runs in another (the host box), and this one is retired"
    die "$box is a member of fleet $of; the service runs in a box of its own, minted by crew for it"
  fi
  sd="$(svc_state_dir "$dir")" || die "cannot write $dir/service"
  svc_minted_prune
  # shellcheck disable=SC1090
  ( . "$CREW_ROOT/shared/conf/agents/$agent.conf" 2>/dev/null; declare -F bot_cli_service_cmd >/dev/null && bot_cli_service_cmd /dev/null x "" >/dev/null 2>&1 ) \
    || die "the $role runs on $agent, and $agent has no verified way to run with only an MCP server's tools — only claude does today"
  svc_cred_kind "$agent" >/dev/null || die "the $agent profile names no login that travels in the environment"
  [ "$(box_entry_mode)" = user ] || die "a service needs box 0.11.0 or later (box exec --user) — upgrade box first"
  local km
  km="$(svc_killmode_why)"
  [ -z "$km" ] || die "the service's wake would not survive the tick: $km; then re-run crew $role init --service"
  state="$(box_state "$box")"
  if [ "$state" = "?" ]; then
    if ! out="$(box list --json </dev/null 2>/dev/null)" || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$out"; then
      die "cannot tell whether $box exists (box list --json failed) — nothing made"
    fi
    jq -e --arg b "$box" 'any(.[]; .name == $b)' >/dev/null <<<"$out" && die "$box exists but its state cannot be read — nothing changed"
    echo "$role: minting $box for the service ($agent tenant, 2 CPU, 4GiB memory, 20GiB disk)"
    box_mint_fresh "$box" "$agent" 2 4GiB 20GiB || die "could not mint $box"
    local mid
    mid="$(svc_box_identity "$box")"
    [ -n "$mid" ] || die "$box was minted, but its identity (box info's created_at) cannot be read — re-run crew $role init --service"
    svc_mint_record "$sd" "$box" "$mid" || die "could not record $box as minted in $sd"
    state="$(box_state "$box")"
  elif ! svc_minted "$box"; then
    # Root runs crew's install in it, and the service's login lives there:
    # only a box crew made for this, never one somebody else holds.
    die "$box was not minted by crew for the service — name a box that does not exist yet (crew mints it), or crew $role init --service --box <new-name>"
  elif ! grep -qx -- "$box" "$sd/minted" 2>/dev/null || [ ! -f "$sd/minted.$box.id" ]; then
    # Minted for another of the host's services: this one shares it, and
    # keeps the identity it was checked against.
    svc_mint_record "$sd" "$box" "$(svc_box_identity "$box")" || die "could not record $box as minted in $sd"
  fi
  if [ "$state" = stopped ]; then box start "$box" </dev/null >/dev/null || die "could not start $box"; state=running; fi
  [ "$state" = running ] || die "$box is $state — start it, then re-run"
  # The tree is every role's: never swapped while a wake of any role runs
  # from it. Under the host maintenance lock (the tick that starts wakes
  # takes it), so none starts during the install either.
  local lk busy
  mkdir -p "$HOST_STATE_DIR" 2>/dev/null
  exec {lk}>>"$HOST_JOB_LOCK" || die "cannot open the host maintenance lock at $HOST_JOB_LOCK"
  flock -w "${CREW_SVC_INIT_LOCK_WAIT_S:-120}" "$lk" || die "the host maintenance lock is held (a tick or another job) — nothing installed; re-run crew $role init --service"
  if busy="$(svc_box_busy "$box")"; then
    die "the $busy service's wake is running in $box, from the tree this would replace — nothing installed; re-run once it ends (crew $busy service says)"
  fi
  echo "$role: installing crew's files at $SVC_TREE in $box, root's (and $agent at /usr/local/bin)"
  out="$(svc_install_script "$role" "$agent" "$(svc_payload)" | box root "$box" 2>&1)" || true
  exec {lk}>&-
  grep -q '^crew-install: ok ' <<<"$out" || die "the install in $box failed: $(grep '^crew-install:' <<<"$out" | tail -1 | cut -c1-300)"
  grep '^crew-install: ' <<<"$out" | sed "s/^crew-install: /$role: /"
  # The folder may be new (a box minted again): the login is sent, not assumed.
  rm -f "$sd/credential.$box.digest"
  # A person set it up again: what failed before is tried afresh.
  svc_clear_failures "$role" "$sd"
  if why="$(svc_credential "$role" "$dir" "$box")"; then
    echo "$role: the service's login: ${why:-already current}"
  elif [ "$(box_state "$name")" != "?" ] && [ -z "$(svc_box "$role" "$dir")" ]; then
    # The role's box answers today: the switch would turn it off for a
    # service that cannot run. Nothing is switched until the service can.
    die "the service has no usable login — $why. The $role box keeps answering; assign an oauth-token login ($agent setup-token, then crew --fleet $role creds add agent <entry> $agent and crew --fleet $role creds assign $name agent:<entry>), then re-run crew $role init --service"
  else
    echo "$role: the service has no login yet — $why; the tick sends it once assigned"
  fi
  svc_switch_write "$role" "$dir" "$box" || die "could not set $SVC_KEY in $dir/fleet.conf"
  echo "$role: $SVC_KEY=$box — the $role now runs as a service in $box; its box is no longer woken"
  # One answers: the role's own box is staged the switch and stopped.
  local m _r
  while read -r m _r; do
    [ -n "$m" ] || continue
    svc_standdown "$role" "$m" 0 | sed "s/^/$role: /" || true   # said; the tick finishes a box still in a run
  done < <(grep -vE '^[[:space:]]*(#|$)' "$dir/fleet.roster" 2>/dev/null)
  echo "next: restart the floor (systemctl restart crew-floor.service) — the $role fleet's floor reads the switch at its start, and only then collects the service's $SVC_OUT; crew $role retire records the $role box retired"
}

# svc_retire ROLE DIR — `crew <role> retire`, run as the role's chair fleet
# (CONFIG_DIR is DIR): drain each of its boxes to the store and stop it.
# Refused unless the switch is set. Nothing is removed: the roster, the store
# and the box stay, and `crew <role> service off` brings the box path back on
# the next tick.
svc_retire() {
  local role="$1" dir="$2" box name _rest rc=0
  svc_role "$role" || die "the $role does not run as a service"
  box="$(svc_box "$role" "$dir")"
  [ -n "$box" ] || die "the $role does not run as a service ($SVC_KEY is unset) — retiring its box would leave no $role; crew $role init --service first"
  local km
  km="$(svc_killmode_why)"
  [ -z "$km" ] || die "the service cannot be woken, so retiring its box would leave no $role: $km"
  while read -r name _rest; do
    [ -n "$name" ] || continue
    # The caller runs as the role's chair fleet (cli/crew re-executes so):
    # cmd_drain drains into its store.
    svc_standdown "$role" "$name" 0 | sed "s/^/$role: /" || rc=1
  done < <(grep -vE '^[[:space:]]*(#|$)' "$dir/fleet.roster" 2>/dev/null)
  if [ "$rc" -ne 0 ]; then
    echo "$role: NOT retired — a $role box is still up (above); the service in $box answers meanwhile, and the tick stops the box once it can. Re-run crew $role retire"
    return 1
  fi
  ( umask 077; date -u +%Y-%m-%dT%H:%M:%SZ >"$(svc_state_dir "$dir")/box-retired" ) || true
  # shellcheck disable=SC2153  # SVC_ONE is the role's descriptor's
  echo "$role: retired — the service in $box answers $SVC_IN. The way back: crew $role service off (the box is started on the next $SVC_ONE)"
}

# svc_status ROLE DIR — `crew <role> service`.
svc_status() {
  local role="$1" dir="$2" box sd
  svc_role "$role" || return 0
  box="$(svc_box "$role" "$dir")"
  if [ -z "$box" ]; then echo "$role service: off — the $role box answers $SVC_IN (crew $role init --service turns it on)"; return 0; fi
  sd="$(svc_state_dir "$dir")"
  echo "$role service: on, in $box ($SVC_KEY)"
  echo "  user: $SVC_USER · tree: $SVC_TREE · staged: $(jq -r "$SVC_LIST_JQ" "$sd/$role-staged.json" 2>/dev/null || echo nothing)"
  if svc_awake "$sd"; then echo "  awake now"; else echo "  asleep; last wake: $(tail -1 "$sd/last-wake.log" 2>/dev/null || echo none)$([ ! -s "$sd/last-wake.rc" ] || echo " (rc $(cat "$sd/last-wake.rc"))")"; fi
  [ ! -f "$sd/box-retired" ] || echo "  the $role box was retired $(cat "$sd/box-retired")"
  # Failed wakes in a row (only a wake that ends 0, or a person, clears them).
  local c at n waits
  read -r c at <<<"$(svc_failures "$sd")"
  if [ "$c" -gt 0 ]; then
    read -r -a waits <<<"$(svc_backoff_waits "$role")"
    n="${#waits[@]}"
    if [ "$c" -gt "$n" ]; then
      echo "  WAKES FAILING: $c in a row — GAVE UP; no $role answers until crew $role service retry (the wake's output: $sd/last-wake.log)"
    else
      echo "  wakes failing: $c in a row — next try after $(date -u -d "@$((at + waits[c - 1]))" +%Y-%m-%dT%H:%MZ); gives up after $n (crew $role service retry tries at once)"
    fi
  fi
  [ -z "$(svc_killmode_why)" ] || echo "  NOT WOKEN: $(svc_killmode_why)"
}

# svc_retry ROLE DIR — `crew <role> service retry`: the failed wakes and a
# give-up cleared, so the next pass wakes the service at once.
svc_retry() {
  local role="$1" sd
  svc_role "$role" || die "the $role does not run as a service"
  sd="$(svc_state_dir "$2")" || die "cannot write $2/service"
  svc_clear_failures "$role" "$sd"
  [ -n "$(svc_box "$role" "$2")" ] || { echo "$role service: off — nothing to retry (crew $role init --service turns it on)"; return 0; }
  echo "$role service: failed wakes cleared — the next tick wakes it on the $SVC_IN that wait"
}

# svc_off ROLE DIR — `crew <role> service off`: the switch unset.
svc_off() {
  local role="$1" dir="$2"
  svc_role "$role" || return 0
  [ -n "$(svc_box "$role" "$dir")" ] || { echo "$role service: already off"; return 0; }
  svc_switch_write "$role" "$dir" || die "could not unset $SVC_KEY in $dir/fleet.conf"
  rm -f "$(svc_state_dir "$dir")/box-retired"
  svc_clear_failures "$role" "$(svc_state_dir "$dir")"
  echo "$role service: off — the $role box answers $SVC_IN again from the next tick (started on the next one if it is stopped)"
  echo "  the service's box, its tree and its user stay; crew $role init --service turns it back on"
  echo "  restart the floor (systemctl restart crew-floor.service) so the $role fleet's floor stops collecting the service"
}
