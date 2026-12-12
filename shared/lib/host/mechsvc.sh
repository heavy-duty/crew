# shellcheck shell=bash
# shared/lib/host/mechsvc.sh — the mechanic as a service, from the host (#994
# part 2, PR B). Sourced by cli/crew. Host-side only.
#
# THE SWITCH, per host and explicit: the mechanic chair fleet's fleet.conf
#
#     MECHANIC_SERVICE_BOX=crew-host
#
# names the box the service runs in. Unset (the default), nothing here runs
# and the mechanic box answers diagnoses as it always has. Set:
#
#   - the tick never wakes the mechanic box, and never makes it a candidate
#     (tick_run): one mechanic answers, not two. A mechanic box found running
#     (started by hand) is staged the switch, then drained and stopped once
#     idle (mechsvc_standdown); its own duty_mechanic stands down while its
#     staged fleet.conf names a service box (shared/lib/duty-chairs.sh);
#   - each host pass (mechsvc_pass) reads the mechanic's home for open
#     diagnoses (needs-action, not remedied), stages them into the service's
#     folder in that box, writes the host's own copy beside it (what the
#     floor checks every remedy against: floor/remedy.py), and wakes the
#     mechanic once, as its own user, from a clean environment;
#   - the floor of the mechanic fleet collects its outbox and posts each
#     remedy as the engine's App (PR A); remedy_pass runs it as before.
#
# Unset the switch (`crew mechanic service off`) and the box path resumes on
# the next tick: the mechanic box is a chair candidate again, started on the
# next diagnosis — a retired box included, since retiring only stopped it.
#
# THE WAKE, run directly, never through a shell, as root in the box:
#
#     box exec BOX -- /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 \
#       /usr/sbin/runuser -u crew-svc-mechanic-host -- \
#       /opt/crew/shared/bin/crew-service-wake.sh mechanic host --autonomy <propose|ring1>
#
# `env -i` is the MUST of shared/docs/role-services.md: runuser without -l
# passes root's environment through, and until the wake's first line runs a
# process of the role's uid could read it. The PATH given is the wake's own
# allow-list. The wake runs in the background (it may take minutes); one at a
# time, by its own lock in the box and by the host's pid file here. Only a
# wake that ends 0 marks its diagnoses handed (woken.digest, written by the
# background watcher): a wake that failed is woken again on the next pass.
# The tick's unit is KillMode=process (shared/lib/host/service.sh) so the
# wake outlives the tick that started it.
#
# THE TREE, /opt/crew in the box: crew's files the service runs from, root's
# and not group- or other-writable, with every folder above them root's too —
# what the wake's own checks and the floor's check_tree (floor/services.py)
# require. `crew mechanic init --service` installs it, and the agent's CLI on
# the system PATH (/usr/local/bin, root's, 0755), and provisions the service
# user and folder (shared/lib/services.sh). Upgrades are manual while upgrade
# convergence is off (#1001): re-run `crew mechanic init --service` after an
# upgrade, and it installs the tree again, whole: built beside the old one,
# then swapped in by two renames (the old tree moved aside, the new one into
# its place). The CLI is read from the box tenant's ~/.local/bin AS THE
# TENANT (runuser), and only when it is a file of the tenant's own inside its
# home: root reads nothing on the tenant's behalf.
#
# THE BOX is one crew minted for the service (`init --service` records it in
# service/minted): never a box on any fleet's roster, never one crew did not
# make for this.
#
# THE LOGIN the service runs on is the mechanic member's own `agent:` pool
# entry (shared/lib/host/pool.sh), sent into the folder's `credential` over
# stdin when the box does not hold its current value — never on a command
# line, never read back. Its kind must be the one the wake exports (the
# agent's first env kind: claude's oauth-token).
#
# The host's own files, under the mechanic fleet's definition, service/ (0700):
#   mechanic-staged.json   what it last staged (floor/services.py staged_path)
#   woken.digest           the diagnoses (number, updatedAt) of the last wake
#                          that ended 0
#   minted                 the boxes crew minted for the service, one a line
#   credential.<box>.digest  the login's digest that box holds (forgotten at
#                          each install: a new folder holds none)
#   wake.pid, last-wake.log, last-wake.rc  the wake's watcher in flight, the
#                          wake's output, and how it ended

MECHSVC_ROLE=mechanic
MECHSVC_FLEET=host
MECHSVC_USER=crew-svc-mechanic-host
MECHSVC_TREE=/opt/crew
MECHSVC_BOX_RE='^[a-z0-9][a-z0-9-]{0,62}$'
# What the service runs from, and nothing else of crew's: the wake, the
# role's MCP server, the floor's outbox watcher, the root helper, the
# services library, the agent profiles and the role's prompt.
MECHSVC_FILES="VERSION shared/bin/crew-service-wake.sh shared/bin/crew-service-root.sh shared/bin/crew-mcp-mechanic.py
shared/bin/crew-service-outbox-watch.py shared/lib/services.sh shared/conf/agents shared/prompts/mechanic-service.txt"
# The wake's own PATH allow-list (crew-service-wake.sh WAKE_PATH).
MECHSVC_WAKE_PATH=/usr/local/bin:/usr/bin:/bin

mechsvc_mdir() { printf '%s/mechanic\n' "$(fleets_dir)"; }
mechsvc_gh() { remedy_gh "$@"; }   # the board, as the engine's App (the suite's seam)

# mechsvc_box [MDIR] — the switch's box, or nothing: unset, or not a box name
# (read as floor/services.py reads it: the last assignment, `export` and
# quotes off).
mechsvc_box() {
  local mdir="${1:-$(mechsvc_mdir)}" v
  v="$(sed -n -E 's/^[[:space:]]*(export[[:space:]]+)?MECHANIC_SERVICE_BOX=//p' "$mdir/fleet.conf" 2>/dev/null | tail -1 | tr -d '\r')"
  v="${v%"${v##*[![:space:]]}"}"
  case "$v" in \"*\"|\'*\') v="${v:1:${#v}-2}" ;; esac
  [[ "$v" =~ $MECHSVC_BOX_RE ]] && printf '%s\n' "$v"
  return 0
}

# mechsvc_switch_write MDIR [BOX] — fleet.conf without any MECHANIC_SERVICE_BOX
# line, then BOX's (none: unset). Written whole, in one rename.
mechsvc_switch_write() {
  # Under the fleet's .config.lock, above crew config's managed block, onto
  # the file a link names (#1015).
  fleetconf_with_lock "$1" mechsvc_switch_write_locked "$@"
}
mechsvc_switch_write_locked() {
  local conf="$1/fleet.conf" tmp
  tmp="$(fleetconf_temp "$conf")" || return 1
  if ! { grep -vE '^[[:space:]]*(export[[:space:]]+)?MECHANIC_SERVICE_BOX=|^# The mechanic runs as a service' "$conf" 2>/dev/null || true; } \
       | awk -v m="$FLEETCONF_MARK" -v box="${2:-}" '
           function put() { if (box != "" && !done) { print "# The mechanic runs as a service in this box (#994): crew mechanic service off returns it to its box."; print "MECHANIC_SERVICE_BOX=" box }; done = 1 }
           $0 == m { put() } { print } END { put() }' >"$tmp"; then
    rm -f "$tmp"; return 1
  fi
  fleetconf_install "$tmp" "$conf"
}

# mechsvc_killmode_why — nothing when a wake can outlive the tick that starts
# it; else why not, with what to run. The tick's systemd unit
# (<prefix>-tick.service, written by `crew service setup`) must be
# KillMode=process: under a oneshot's default every process the tick left is
# killed when it ends, the wake among them — every wake would die, and be
# retried, while the mechanic box stands down. A host with no such unit (no
# systemd, or ticks from cron) kills nothing. CREW_SYSTEMCTL: the suite's.
mechsvc_killmode_why() {
  local unit out load km
  unit="$(service_conf_value CREW_UNIT_PREFIX 2>/dev/null)"; unit="${unit:-crew}-tick.service"
  out="$("${CREW_SYSTEMCTL:-systemctl}" show -p LoadState -p KillMode "$unit" 2>/dev/null)" || return 0
  load="$(sed -n 's/^LoadState=//p' <<<"$out")"; km="$(sed -n 's/^KillMode=//p' <<<"$out")"
  [ "$load" = loaded ] || return 0
  [ "$km" = process ] && return 0
  echo "$unit is KillMode=${km:-unknown}, which kills the wake when the tick ends — run: sudo crew service setup (it rewrites the unit with KillMode=process and reloads systemd)"
}

mechsvc_state_dir() { # MDIR
  ( umask 077; mkdir -p "$1/service" ) && printf '%s/service\n' "$1"
}

# mechsvc_root BOX ARGS... — crew-service-root.sh in BOX, AS ROOT on purpose
# (provisioning and staging are root's), run directly from a clean
# environment: never a shell, never the host's environment. stdin passes.
mechsvc_root() {
  local box="$1"; shift
  box exec "$box" -- /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin "$MECHSVC_TREE/shared/bin/crew-service-root.sh" "$@"
}

# mechsvc_wake_argv BOX AUTONOMY — sets MECHSVC_WAKE_ARGV: the wake, as root
# in the box (root is box's default door), into the role's user by runuser,
# from env -i. No shell anywhere in it.
mechsvc_wake_argv() {
  MECHSVC_WAKE_ARGV=(box exec "$1" -- /usr/bin/env -i "PATH=$MECHSVC_WAKE_PATH" LANG=C.UTF-8
    /usr/sbin/runuser -u "$MECHSVC_USER" -- "$MECHSVC_TREE/shared/bin/crew-service-wake.sh"
    "$MECHSVC_ROLE" "$MECHSVC_FLEET" --autonomy "$2")
}

# mechsvc_payload — the tree's files, as base64 of a gzipped tar.
mechsvc_payload() {
  # shellcheck disable=SC2086  # the list is words, on purpose
  tar -C "$CREW_ROOT" -cz $MECHSVC_FILES | base64 -w0
}

# mechsvc_install_script AGENT PAYLOAD — the box's half of the install, as
# text, run as root through the root door (`box root BOX`, stdin). Written to
# be read, like box_mint_converge_script: a fixture pins each step.
mechsvc_install_script() {
  local agent="$1" payload="$2"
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
[ ! -L $MECHSVC_TREE ] || { echo "crew-install: $MECHSVC_TREE is a link — nothing installed" >&2; exit 1; }
rm -rf $MECHSVC_TREE.new $MECHSVC_TREE.old
install -d -m 0755 -o root -g root $MECHSVC_TREE.new
printf '%s' '$payload' | base64 -d | tar --no-same-owner --no-same-permissions -C $MECHSVC_TREE.new -xz
chown -R root:root $MECHSVC_TREE.new
chmod -R go-w $MECHSVC_TREE.new
if [ -d $MECHSVC_TREE ]; then mv $MECHSVC_TREE $MECHSVC_TREE.old; fi
mv $MECHSVC_TREE.new $MECHSVC_TREE
rm -rf $MECHSVC_TREE.old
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
$MECHSVC_TREE/shared/bin/crew-service-root.sh provision $MECHSVC_ROLE $MECHSVC_FLEET
printf '%s\n' $agent | $MECHSVC_TREE/shared/bin/crew-service-root.sh stage $MECHSVC_ROLE $MECHSVC_FLEET agent
echo "crew-install: ok \$(cat $MECHSVC_TREE/VERSION) — $MECHSVC_TREE, /usr/local/bin/$agent, $MECHSVC_USER"
EOF
}

# mechsvc_cred_kind AGENT — the env kind the wake exports the login as: the
# profile's first `kind:env:VAR`.
mechsvc_cred_kind() {
  local spec s
  spec="$(sed -n 's/^AGENT_CRED_KINDS="\(.*\)"$/\1/p' "$CREW_ROOT/shared/conf/agents/$1.conf" 2>/dev/null | tail -1)"
  for s in $spec; do
    case "$s" in *:env:*) printf '%s\n' "${s%%:*}"; return 0 ;; esac
  done
  return 1
}

# mechsvc_member MDIR — "name agent" of the mechanic chair's member.
mechsvc_member() {
  awk '!/^[[:space:]]*(#|$)/ {print $1, $2; exit}' "$1/fleet.roster" 2>/dev/null
}

# mechsvc_credential MDIR BOX — the member's agent login into the service's
# folder when the box does not hold its current value. Says why on stdout and
# returns 1 when there is none to send, or it was refused.
mechsvc_credential() (
  local mdir="$1" box="$2" name agent entry kind want have sd
  read -r name agent <<<"$(mechsvc_member "$mdir")"
  # Read by pool.sh's roster_creds_of and pool_dir, in this subshell only.
  # shellcheck disable=SC2034
  CONFIG_DIR="$mdir"
  # shellcheck disable=SC2034
  ROSTER="$mdir/fleet.roster"
  entry="$(roster_creds_of "$name" | grep '^agent:' | head -1)"
  if [ -z "$entry" ] || ! pool_entry_exists "$entry"; then
    echo "no agent login is assigned to $name (crew --fleet mechanic creds assign $name agent:<entry>)"; exit 1
  fi
  kind="$(pool_meta "$entry" kind)"
  if [ "$kind" != "$(mechsvc_cred_kind "$agent")" ]; then
    echo "$entry is a '$kind' login; the service runs on its agent's '$(mechsvc_cred_kind "$agent")' ($agent setup-token)"; exit 1
  fi
  sd="$(mechsvc_state_dir "$mdir")" || exit 1
  want="$(pool_want_digest "$entry")"
  have="$(cat "$sd/credential.$box.digest" 2>/dev/null)"
  [ "$want" != "$have" ] || exit 0
  if ! mechsvc_root "$box" stage "$MECHSVC_ROLE" "$MECHSVC_FLEET" credential <"$(pool_entry_path "$entry")/secret" >/dev/null 2>&1; then
    echo "$entry could not be staged into $box"; exit 1
  fi
  printf '%s\n' "$want" >"$sd/credential.$box.digest"
  echo "sent $entry"
)

# mechsvc_awake SD — the wake in flight: its host-side watcher still alive.
mechsvc_awake() {
  local pid
  pid="$(cat "$1/wake.pid" 2>/dev/null)"
  local cmd
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)" || return 1
  [[ "$cmd" == *crew-service-wake* ]]
}

# The watcher the wake runs under (bash -c's program; its $0 names it so
# mechsvc_awake knows it): the wake's output in last-wake.log, how it ended
# in last-wake.rc, and the diagnoses it was handed marked as handed
# (woken.digest) ONLY when it ended 0 — a wake that failed is woken again.
# shellcheck disable=SC2016  # expanded by the watcher's own bash
MECHSVC_WATCH='sd=$1; digest=$2; shift 2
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
# failure IN A ROW, in seconds, whatever diagnoses each wake was handed (the
# sentinel updates its diagnoses in place: a count per set would buy every
# update a fresh run of sessions). Past the last wait the host gives up —
# said in the tick, `crew mechanic service` and Needs you — until a person
# clears it (`crew mechanic service retry`, `init --service`, `service off`).
# Only a wake that ends 0 clears it on its own. A wake that times out costs
# a whole session on the subscription: never every tick, never forever.
# CREW_MECHANIC_WAKE_BACKOFF overrides (the suite).
MECHSVC_BACKOFF_DEFAULT="300 900 3600 14400"

# mechsvc_failures SD — "<count> <epoch of the last>" of the failed wakes in
# a row, or "0 0".
mechsvc_failures() {
  local c at
  if read -r c at <"$1/wake.failures" 2>/dev/null && [[ "$c" =~ ^[0-9]+$ ]] && [[ "$at" =~ ^[0-9]+$ ]]; then
    echo "$c $at"
  else
    echo "0 0"
  fi
}

# mechsvc_clear_failures SD — a person's word: the count and the give-up gone.
# Under service/.failures.lock, as every write of them is: a retry landing
# while a tick decides is never undone by that tick.
# Fails (1), said on stderr naming the lock, when the lock cannot be taken.
mechsvc_clear_failures() {
  if ! { flock -w 30 9 && rm -f "$1/wake.failures" "$1/gave-up"; } 9>>"$1/.failures.lock" 2>/dev/null; then
    echo "mechanic service: could not take $1/.failures.lock (not writable, or held over 30s) — the failed wakes are NOT cleared; run it again" >&2
    return 1
  fi
}

# mechsvc_backoff SD — nothing when a wake may run now; else why not:
# `wait <epoch it may>` or `gave-up <count>`.
mechsvc_backoff() {
  local c at waits w
  read -r c at <<<"$(mechsvc_failures "$1")"
  [ "$c" -gt 0 ] || return 0
  read -r -a waits <<<"${CREW_MECHANIC_WAKE_BACKOFF:-$MECHSVC_BACKOFF_DEFAULT}"
  if [ "$c" -gt "${#waits[@]}" ]; then echo "gave-up $c"; return 0; fi
  w="${waits[$((c - 1))]}"
  [ "$(date +%s)" -ge $((at + w)) ] || echo "wait $((at + w))"
}

# mechsvc_diagnoses HOME — the open diagnoses on HOME that wait for a remedy
# (needs-action, not remedied), as a JSON array; 1 when unreadable.
mechsvc_diagnoses() {
  mechsvc_gh issue list -R "$1" --state open --label needs-action --limit 50 \
    --json number,title,body,labels,updatedAt \
    --jq '[.[] | select([.labels[].name] | index("remedied") | not) | {number, title, body, updatedAt}]' 2>/dev/null
}

# mechsvc_boxes — every project fleet's member, as a JSON array: the boxes a
# remedy may name (chairs never).
mechsvc_boxes() {
  local id dir
  while IFS=$'\t' read -r id dir; do
    [ -n "$id" ] || continue
    sched_is_chair "$id" && continue
    awk '!/^[[:space:]]*(#|$)/ {print $1}' "$dir/fleet.roster" 2>/dev/null
  done < <(sched_fleets) | sort -u | jq -R . | jq -cs .
}

# mechsvc_pass DRY — one host pass of the service (see the header). Silent
# while the switch is unset.
mechsvc_pass() {
  local dry="${1:-0}" mdir box home sd diags n digest boxes staged state why auto nums
  mdir="$(mechsvc_mdir)"
  box="$(mechsvc_box "$mdir")"
  [ -n "$box" ] || return 0
  home="$(registry_entries "$mdir/repos.txt" | head -1)"
  [ -n "$home" ] || { echo "  mechanic service: no home repository (the mechanic fleet's repos.txt) — not woken"; return 0; }
  sd="$(mechsvc_state_dir "$mdir")" || { echo "  mechanic service: cannot write $mdir/service — not woken"; return 0; }
  local km
  km="$(mechsvc_killmode_why)"
  [ -z "$km" ] || { echo "  mechanic service: NOT WOKEN — $km; the mechanic box answers meanwhile"; return 0; }
  if mechsvc_awake "$sd"; then echo "  mechanic service: awake in $box — nothing staged while its wake runs"; return 0; fi
  engine_prime "$home" >/dev/null 2>&1 || true
  if ! diags="$(mechsvc_diagnoses "$home")" || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$diags"; then
    echo "  mechanic service: $home could not be read — nothing staged"; return 0
  fi
  n="$(jq length <<<"$diags")"
  [ "$n" -gt 0 ] || { echo "  mechanic service: no diagnosis waits ($home)"; return 0; }
  nums="$(jq -r '[.[].number | "#\(.)"] | join(" ")' <<<"$diags")"
  digest="$(jq -c '[.[] | [.number, .updatedAt]] | sort' <<<"$diags" | sha256sum | cut -c1-16)"
  if [ "$digest" = "$(cat "$sd/woken.digest" 2>/dev/null)" ]; then
    echo "  mechanic service: $nums already handed to its last wake — not woken again until one moves"; return 0
  fi
  local backoff
  backoff="$(mechsvc_backoff "$sd")"
  case "$backoff" in
    gave-up*)
      # Said where a person looks: Needs you lists this file (floor/queue.py).
      # Written under the lock, and only if it still holds there: a retry
      # (Needs you's Dismiss) that cleared the count meanwhile wins.
      local lrc=0
      ( flock -w 30 9 || exit 3
        case "$(mechsvc_backoff "$sd")" in
          gave-up*) [ -e "$sd/gave-up" ] || printf '%s %s\n' "${backoff#gave-up }" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$sd/gave-up" ;;
          *) exit 4 ;;
        esac ) 9>>"$sd/.failures.lock" 2>/dev/null || lrc=$?
      case "$lrc" in
        0) ;;
        4) echo "  mechanic service: its failed wakes were cleared meanwhile (crew mechanic service retry) — woken on the next tick"; return 0 ;;
        *) echo "  mechanic service: could not take $sd/.failures.lock (not writable, or held over 30s) — the give-up is not recorded for Needs you this tick" ;;
      esac
      echo "  mechanic service: GAVE UP after ${backoff#gave-up } failed wakes in a row — NO MECHANIC ANSWERS $nums until a person clears it: crew mechanic service retry (its output: $sd/last-wake.log)"; return 0 ;;
    wait*) echo "  mechanic service: its last wake failed ($(mechsvc_failures "$sd" | cut -d' ' -f1) in a row) — $nums wait; backing off until $(date -u -d "@${backoff#wait }" +%H:%MZ)"; return 0 ;;
  esac
  if [ "$dry" -eq 1 ]; then echo "  mechanic service: would stage $nums and wake it in $box"; return 0; fi
  # The box is the service's: started like any member when it is down, so a
  # box that died is up again on the next pass.
  state="$(box_state "$box")"
  if [ "$state" = stopped ]; then
    if ! box start "$box" </dev/null >/dev/null 2>&1 || ! tick_box_ready "$box" "${HOST_TICK_READY_S:-120}"; then
      echo "  mechanic service: $box is stopped and did not start — not woken"; return 0
    fi
    state=running
  fi
  [ "$state" = running ] || { echo "  mechanic service: $box is $state — not woken"; return 0; }
  why="$(mechsvc_credential "$mdir" "$box")" || { echo "  mechanic service: $why — not woken"; return 0; }
  boxes="$(mechsvc_boxes)"
  staged="$(jq -c --arg home "$home" --argjson boxes "${boxes:-[]}" \
    '{home: $home, boxes: $boxes, diagnoses: [.[] | {number, title, body}]}' <<<"$diags")"
  # The host's own copy first: a remedy from this wake is checked against it.
  ( umask 077; printf '%s\n' "$staged" >"$sd/mechanic-staged.json.tmp" && mv -f "$sd/mechanic-staged.json.tmp" "$sd/mechanic-staged.json" ) \
    || { echo "  mechanic service: cannot write the host's copy of the staging — not woken"; return 0; }
  if ! printf '%s\n' "$staged" | mechsvc_root "$box" stage "$MECHSVC_ROLE" "$MECHSVC_FLEET" diagnoses.json >/dev/null 2>&1; then
    echo "  mechanic service: staging into $box failed (crew mechanic init --service installs its tree) — not woken"; return 0
  fi
  auto="$(policy_value MECHANIC_AUTONOMY)"
  [ "$auto" = ring1 ] || auto=propose
  mechsvc_wake_argv "$box" "$auto"
  # In the background, holding nothing of the tick's: every descriptor above
  # stderr is closed first — the host maintenance lock among them, which a
  # wake of minutes would otherwise hold past the tick and skip the next one.
  # The watcher's pid is written here, before the tick goes on: the next pass
  # sees the wake in flight however soon it runs.
  (
    for fd in /proc/"$BASHPID"/fd/*; do
      fd="${fd##*/}"; [[ "$fd" =~ ^[0-9]+$ ]] && [ "$fd" -gt 2 ] && eval "exec $fd>&-" 2>/dev/null
    done
    exec setsid -w bash -c "$MECHSVC_WATCH" crew-service-wake-watch "$sd" "$digest" "${MECHSVC_WAKE_ARGV[@]}" </dev/null >/dev/null 2>&1
  ) &
  printf '%s\n' "$!" >"$sd/wake.pid"
  echo "  mechanic service: staged $nums and woke it in $box as $MECHSVC_USER ($auto)${why:+; $why}"
}

# mechsvc_standdown NAME DRY — a mechanic box while the switch is set: never
# woken, and stopped. Run as the mechanic fleet (CONFIG_DIR is its
# definition). A running box is first staged its fleet definition — the
# switch in it, so its own duty_mechanic stands down should anything start it
# again — then drained to the store and stopped once no duty holds its lock.
# Says what it did; 0 when the box is down (or absent), 2 while it finishes a
# run, 1 when it could not be stopped.
mechsvc_standdown() {
  local name="$1" dry="${2:-0}" st pstate
  st="$(box_state "$name")"
  case "$st" in
    running) ;;
    stopped) echo "$name: the mechanic runs as a service — its box is stopped"; return 0 ;;
    "?") echo "$name: the mechanic runs as a service — it has no box"; return 0 ;;
    *) echo "$name: the mechanic runs as a service — its box is $st, left alone"; return 1 ;;
  esac
  if [ "$dry" -eq 1 ]; then echo "$name: the mechanic runs as a service — its box is up, and would be drained and stopped"; return 0; fi
  stage_fleet_definition "$name" >/dev/null 2>&1 \
    || echo "$name: its fleet definition (the switch) could not be staged — stopping it all the same"
  read -r pstate _ <<<"$(drain_probe "$name")"
  if [ "$pstate" != idle ]; then
    echo "$name: the mechanic runs as a service — its box is finishing a run ($pstate); stopped once it is idle"; return 2
  fi
  if ! ( CREW_DRAIN_HOLD=1 cmd_drain "$name" ) >/dev/null 2>&1; then
    echo "$name: the mechanic runs as a service — drain failed; not stopping a box whose evidence the store does not hold"; return 1
  fi
  if ! box down "$name" </dev/null >/dev/null 2>&1; then
    drain_hold_release "$name"; echo "$name: the mechanic runs as a service — stop FAILED"; return 1
  fi
  sleep_note_stop "$name" 1
  sched_awake_drop "$name"
  echo "$name: the mechanic runs as a service — its box was drained to the store and stopped"
}

# mechsvc_fleet_box BOX — the fleet whose roster lists BOX, any fleet's (a
# chair's included), or nothing.
mechsvc_fleet_box() {
  local r
  for r in "$(fleets_dir)"/*/fleet.roster; do
    [ -f "$r" ] || continue
    if awk -v b="$1" '!/^[[:space:]]*(#|$)/ && $1 == b {f=1} END {exit !f}' "$r"; then basename "$(dirname "$r")"; return 0; fi
  done
  return 1
}

# --- the operator's steps -------------------------------------------------------

# mechsvc_init MDIR BOX — `crew mechanic init --service`: the box (minted when
# absent), the tree and the CLI in it, the user and folder, the login, and
# only then the switch.
mechsvc_init() {
  local mdir="$1" box="$2" name agent state out why
  read -r name agent <<<"$(mechsvc_member "$mdir")"
  [ -n "$name" ] || die "the mechanic has no member (crew mechanic init first)"
  [[ "$box" =~ $MECHSVC_BOX_RE ]] || usage_error "--box takes a box name, not '$box'"
  local of sd
  if of="$(mechsvc_fleet_box "$box")"; then
    [ "$of" != mechanic ] || die "$box is the mechanic's own box; the service runs in another (the host box), and this one is retired"
    die "$box is a member of fleet $of; the service runs in a box of its own, minted by crew for it"
  fi
  sd="$(mechsvc_state_dir "$mdir")" || die "cannot write $mdir/service"
  # shellcheck disable=SC1090
  ( . "$CREW_ROOT/shared/conf/agents/$agent.conf" 2>/dev/null; declare -F bot_cli_service_cmd >/dev/null && bot_cli_service_cmd /dev/null x "" >/dev/null 2>&1 ) \
    || die "the mechanic runs on $agent, and $agent has no verified way to run with only an MCP server's tools — only claude does today"
  mechsvc_cred_kind "$agent" >/dev/null || die "the $agent profile names no login that travels in the environment"
  [ "$(box_entry_mode)" = user ] || die "a service needs box 0.11.0 or later (box exec --user) — upgrade box first"
  local km
  km="$(mechsvc_killmode_why)"
  [ -z "$km" ] || die "the service's wake would not survive the tick: $km; then re-run crew mechanic init --service"
  state="$(box_state "$box")"
  if [ "$state" = "?" ]; then
    if ! out="$(box list --json </dev/null 2>/dev/null)" || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$out"; then
      die "cannot tell whether $box exists (box list --json failed) — nothing made"
    fi
    jq -e --arg b "$box" 'any(.[]; .name == $b)' >/dev/null <<<"$out" && die "$box exists but its state cannot be read — nothing changed"
    echo "mechanic: minting $box for the service ($agent tenant, 2 CPU, 4GiB memory, 20GiB disk)"
    box_mint_fresh "$box" "$agent" 2 4GiB 20GiB || die "could not mint $box"
    grep -qx -- "$box" "$sd/minted" 2>/dev/null || printf '%s\n' "$box" >>"$sd/minted"
    state="$(box_state "$box")"
  elif ! grep -qx -- "$box" "$sd/minted" 2>/dev/null; then
    # Root runs crew's install in it, and the service's login lives there:
    # only a box crew made for this, never one somebody else holds.
    die "$box was not minted by crew for the service — name a box that does not exist yet (crew mints it), or crew mechanic init --service --box <new-name>"
  fi
  if [ "$state" = stopped ]; then box start "$box" </dev/null >/dev/null || die "could not start $box"; state=running; fi
  [ "$state" = running ] || die "$box is $state — start it, then re-run"
  echo "mechanic: installing crew's files at $MECHSVC_TREE in $box, root's (and $agent at /usr/local/bin)"
  out="$(mechsvc_install_script "$agent" "$(mechsvc_payload)" | box root "$box" 2>&1)" || true
  grep -q '^crew-install: ok ' <<<"$out" || die "the install in $box failed: $(grep '^crew-install:' <<<"$out" | tail -1 | cut -c1-300)"
  grep '^crew-install: ' <<<"$out" | sed 's/^crew-install: /mechanic: /'
  # The folder may be new (a box minted again): the login is sent, not assumed.
  rm -f "$sd/credential.$box.digest"
  # A person set it up again: what failed before is tried afresh.
  mechsvc_clear_failures "$sd"
  if why="$(mechsvc_credential "$mdir" "$box")"; then
    echo "mechanic: the service's login: ${why:-already current}"
  elif [ "$(box_state "$name")" != "?" ] && [ -z "$(mechsvc_box "$mdir")" ]; then
    # The mechanic box answers today: the switch would turn it off for a
    # service that cannot run. Nothing is switched until the service can.
    die "the service has no usable login — $why. The mechanic box keeps answering; assign an oauth-token login ($agent setup-token, then crew --fleet mechanic creds add agent <entry> $agent and crew --fleet mechanic creds assign $name agent:<entry>), then re-run crew mechanic init --service"
  else
    echo "mechanic: the service has no login yet — $why; the tick sends it once assigned"
  fi
  mechsvc_switch_write "$mdir" "$box" || die "could not set MECHANIC_SERVICE_BOX in $mdir/fleet.conf"
  echo "mechanic: MECHANIC_SERVICE_BOX=$box — the mechanic now runs as a service in $box; its box is no longer woken"
  # One mechanic answers: the box's own is staged the switch and stopped.
  local m _r
  while read -r m _r; do
    [ -n "$m" ] || continue
    mechsvc_standdown "$m" 0 | sed 's/^/mechanic: /' || true   # said; the tick finishes a box still in a run
  done < <(grep -vE '^[[:space:]]*(#|$)' "$mdir/fleet.roster" 2>/dev/null)
  echo "next: restart the floor (systemctl restart crew-floor.service) — the mechanic fleet's floor reads the switch at its start, and only then collects the service's remedies; crew mechanic retire records the mechanic box retired"
}

# mechsvc_retire MDIR — `crew mechanic retire`, run as the mechanic fleet
# (CONFIG_DIR is MDIR): drain each mechanic box to the
# store and stop it. Refused unless the switch is set. Nothing is removed: the
# roster, the store and the box stay, and `crew mechanic service off` brings
# the box path back on the next tick.
mechsvc_retire() {
  local mdir="$1" box name _rest rc=0
  box="$(mechsvc_box "$mdir")"
  [ -n "$box" ] || die "the mechanic does not run as a service (MECHANIC_SERVICE_BOX is unset) — retiring its box would leave no mechanic; crew mechanic init --service first"
  local km
  km="$(mechsvc_killmode_why)"
  [ -z "$km" ] || die "the service cannot be woken, so retiring its box would leave no mechanic: $km"
  while read -r name _rest; do
    [ -n "$name" ] || continue
    # The caller runs as the mechanic fleet (cli/crew re-executes so):
    # cmd_drain drains into its store.
    mechsvc_standdown "$name" 0 | sed 's/^/mechanic: /' || rc=1
  done < <(grep -vE '^[[:space:]]*(#|$)' "$mdir/fleet.roster" 2>/dev/null)
  if [ "$rc" -ne 0 ]; then
    echo "mechanic: NOT retired — a mechanic box is still up (above); the service in $box answers meanwhile, and the tick stops the box once it can. Re-run crew mechanic retire"
    return 1
  fi
  ( umask 077; date -u +%Y-%m-%dT%H:%M:%SZ >"$(mechsvc_state_dir "$mdir")/box-retired" ) || true
  echo "mechanic: retired — the service in $box answers diagnoses. The way back: crew mechanic service off (the box is started on the next diagnosis)"
}

# mechsvc_status MDIR — `crew mechanic service`.
mechsvc_status() {
  local mdir="$1" box sd
  box="$(mechsvc_box "$mdir")"
  if [ -z "$box" ]; then echo "mechanic service: off — the mechanic box answers diagnoses (crew mechanic init --service turns it on)"; return 0; fi
  sd="$(mechsvc_state_dir "$mdir")"
  echo "mechanic service: on, in $box (MECHANIC_SERVICE_BOX)"
  echo "  user: $MECHSVC_USER · tree: $MECHSVC_TREE · staged: $(jq -r '[.diagnoses[].number | "#\(.)"] | join(" ")' "$sd/mechanic-staged.json" 2>/dev/null || echo nothing)"
  if mechsvc_awake "$sd"; then echo "  awake now"; else echo "  asleep; last wake: $(tail -1 "$sd/last-wake.log" 2>/dev/null || echo none)$([ ! -s "$sd/last-wake.rc" ] || echo " (rc $(cat "$sd/last-wake.rc"))")"; fi
  [ ! -f "$sd/box-retired" ] || echo "  the mechanic box was retired $(cat "$sd/box-retired")"
  # Failed wakes in a row (only a wake that ends 0, or a person, clears them).
  local c at n waits
  read -r c at <<<"$(mechsvc_failures "$sd")"
  if [ "$c" -gt 0 ]; then
    read -r -a waits <<<"${CREW_MECHANIC_WAKE_BACKOFF:-$MECHSVC_BACKOFF_DEFAULT}"
    n="${#waits[@]}"
    if [ "$c" -gt "$n" ]; then
      echo "  WAKES FAILING: $c in a row — GAVE UP; no mechanic answers until crew mechanic service retry (the wake's output: $sd/last-wake.log)"
    else
      echo "  wakes failing: $c in a row — next try after $(date -u -d "@$((at + waits[c - 1]))" +%Y-%m-%dT%H:%MZ); gives up after $n (crew mechanic service retry tries at once)"
    fi
  fi
  [ -z "$(mechsvc_killmode_why)" ] || echo "  NOT WOKEN: $(mechsvc_killmode_why)"
}

# mechsvc_retry MDIR — `crew mechanic service retry`: the failed wakes and a
# give-up cleared, so the next pass wakes the service at once.
mechsvc_retry() {
  local sd
  sd="$(mechsvc_state_dir "$1")" || die "cannot write $1/service"
  mechsvc_clear_failures "$sd"
  [ -n "$(mechsvc_box "$1")" ] || { echo "mechanic service: off — nothing to retry (crew mechanic init --service turns it on)"; return 0; }
  echo "mechanic service: failed wakes cleared — the next tick wakes it on the diagnoses that wait"
}

# mechsvc_off MDIR — `crew mechanic service off`: the switch unset.
mechsvc_off() {
  local mdir="$1"
  [ -n "$(mechsvc_box "$mdir")" ] || { echo "mechanic service: already off"; return 0; }
  mechsvc_switch_write "$mdir" || die "could not unset MECHANIC_SERVICE_BOX in $mdir/fleet.conf"
  rm -f "$(mechsvc_state_dir "$mdir")/box-retired"
  mechsvc_clear_failures "$(mechsvc_state_dir "$mdir")"
  echo "mechanic service: off — the mechanic box answers diagnoses again from the next tick (started on the next one if it is stopped)"
  echo "  the service's box, its tree and its user stay; crew mechanic init --service turns it back on"
  echo "  restart the floor (systemctl restart crew-floor.service) so the mechanic fleet's floor stops collecting the service"
}
