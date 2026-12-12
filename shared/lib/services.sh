# shellcheck shell=bash
# services.sh — a judgment role as a service: its unix user and its state
# folder (#994, ruling D2).
#
# A role that only judges runs as a process in a box it shares (the host box
# for planner, sentinel and mechanic; one fleet box per fleet for the rest —
# the 2026-12-09 amendment), with no shell and only its own MCP server. What
# keeps one role from reading another's state is the unix boundary set up
# here: one user per role and fleet, and one folder only its group may read,
# in which it owns only the leaves it writes.
#
#   service_user ROLE FLEET      crew-svc-<role>-<fleet>, or refused
#   service_dir  ROLE FLEET      $CREW_SERVICES_DIR/<fleet>/<role>
#   service_provision ROLE FLEET as root: the user and its folder, idempotent
#
# THE USER IS A SYSTEM USER (uid below 1000), with no login shell and no
# password. That is load-bearing, not tidiness: box_in (shared/lib/box-entry.sh)
# enters a box as its ONE regular user (uid 1000-59999), and a second regular
# user would make every box door refuse "cannot tell which is the agent".
#
# THE FOLDER, root's with the role's group (0750), so the role can read in it
# but never create, rename or replace an entry, and root never writes through
# a path the role could have redirected:
#   agent, credential, and the role's input (service_input: the
#   mechanic's diagnoses.json, the sentinel's findings.json)
#               root's, 0640: what the engine staged — the agent profile, the
#               agent's own login, the role's input
#   outbox/     root's, 0750; its tmp/ new/ cur/ are the role's — the bus
#               maildir its MCP server writes (#984)
#   home/ work/ tmp/ run/
#               the role's, 0700: the CLI's HOME, an empty working directory,
#               TMPDIR, and the wake's own files (mcp.json, the prompt, the
#               server's state, last-wake.*)
#
# Root (the engine, through the box's root door) writes the staged files and
# reads the outbox; the role's user writes only its own leaves.

CREW_SERVICES_DIR="${CREW_SERVICES_DIR:-/var/lib/crew-services}"
# The roles that run as services, and the server each is given (D1). A role
# not listed here has no MCP server yet and cannot be woken as a service.
SERVICE_ROLES="mechanic sentinel"

service_server() { # ROLE — the MCP server's name and script, or refused
  case "$1" in
    mechanic) printf '%s\n' "crew-mechanic crew-mcp-mechanic.py" ;;
    sentinel) printf '%s\n' "crew-sentinel crew-mcp-sentinel.py" ;;
    *) return 1 ;;
  esac
}

service_input() { # ROLE — the one file the engine stages as the role's input
  case "$1" in
    mechanic) printf '%s\n' diagnoses.json ;;
    sentinel) printf '%s\n' findings.json ;;
    *) return 1 ;;
  esac
}

# A role name has no hyphen and a fleet id may: crew-svc-<role>-<fleet> then
# reads back one way only (the first hyphen after crew-svc- ends the role), so
# no two role/fleet pairs can name one user.
service_role_ok() { [[ "$1" =~ ^[a-z][a-z0-9]{0,15}$ ]]; }
service_fleet_ok() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,31}$ ]] && [[ "$1" != *- ]]; }

service_user() { # ROLE FLEET
  local role="$1" fleet="$2" user
  service_role_ok "$role" || { echo "services: '$role' is not a role name (lowercase letters and digits, no hyphen)" >&2; return 2; }
  service_fleet_ok "$fleet" || { echo "services: '$fleet' is not a fleet id" >&2; return 2; }
  case " $SERVICE_ROLES " in *" $role "*) ;; *) echo "services: $role does not run as a service yet" >&2; return 2 ;; esac
  user="crew-svc-$role-$fleet"
  # useradd's own limit: 32 characters.
  [ "${#user}" -le 32 ] || { echo "services: $user is past the 32 characters a unix user may have — shorten the fleet id" >&2; return 2; }
  printf '%s\n' "$user"
}

service_dir() { # ROLE FLEET
  service_user "$1" "$2" >/dev/null || return 2
  printf '%s\n' "$CREW_SERVICES_DIR/$2/$1"
}

# service_plain_dir PATH — PATH is absent, or a real directory: never a
# symlink and never anything else. install(1) and chown(1) follow symlinks, so
# root checks before it touches a path.
service_plain_dir() {
  if [ -L "$1" ]; then echo "services: $1 is a symlink; refusing to touch it as root" >&2; return 1; fi
  if [ -e "$1" ] && [ ! -d "$1" ]; then echo "services: $1 is not a directory; refusing to touch it as root" >&2; return 1; fi
}

# The folder's shape. Root owns <dir> and <dir>/outbox (0750, the role's group
# may enter and read, never create, rename or replace an entry), so every
# path root writes or chowns sits in a directory the role cannot change. The
# role owns only the leaves it writes: home, work, tmp, run and the outbox's
# tmp/new/cur, each 0700.
SERVICE_ROOT_DIRS="outbox"
SERVICE_ROLE_DIRS="home work tmp run outbox/tmp outbox/new outbox/cur"

service_provision() { # ROLE FLEET — as root; prints what it made
  local user dir d
  user="$(service_user "$1" "$2")" || return 2
  dir="$(service_dir "$1" "$2")" || return 2
  [ "$(id -u)" -eq 0 ] || { echo "services: provisioning $user needs root" >&2; return 1; }
  for d in "$CREW_SERVICES_DIR" "$CREW_SERVICES_DIR/$2" "$dir"; do service_plain_dir "$d" || return 1; done
  if ! id -u "$user" >/dev/null 2>&1; then
    useradd --system --user-group --no-create-home --home-dir "$dir/home" \
      --shell /usr/sbin/nologin --comment "crew $1 service ($2)" "$user" \
      || { echo "services: useradd $user failed" >&2; return 1; }
    echo "services: made the user $user"
  fi
  # The parents are root's and searchable, never listable: a role cannot list
  # the others' folders. (It can still learn which roles exist — /etc/passwd,
  # /proc — just not reach into their state.)
  install -d -m 0711 -o root -g root "$CREW_SERVICES_DIR" "$CREW_SERVICES_DIR/$2" || return 1
  install -d -m 0750 -o root -g "$user" "$dir" || return 1
  for d in $SERVICE_ROOT_DIRS; do
    service_plain_dir "$dir/$d" || return 1
    install -d -m 0750 -o root -g "$user" "$dir/$d" || return 1
  done
  for d in $SERVICE_ROLE_DIRS; do
    service_plain_dir "$dir/$d" || return 1
    install -d -m 0700 -o "$user" -g "$user" "$dir/$d" || return 1
  done
  echo "services: $dir is root's, the $user group's to read; its leaves are $user's, 0700"
}

# service_want_dir PATH OWNER MODE [GROUP] — PATH is a real directory (no
# symlink), owned by uid OWNER, of MODE (and of gid GROUP); else says why, 1.
service_want_dir() {
  if [ -L "$1" ] || [ ! -d "$1" ]; then echo "$1 is not a directory (or is a symlink)"; return 1; fi
  [ "$(stat -c %u "$1")" = "$2" ] || { echo "$1 is not owned by uid $2"; return 1; }
  [ "$(stat -c %a "$1")" = "$3" ] || { echo "$1 is mode $(stat -c %a "$1"), not $3"; return 1; }
  [ -z "${4:-}" ] || [ "$(stat -c %g "$1")" = "$4" ] || { echo "$1 is not group $4's"; return 1; }
}

# service_safe_file PATH OWNER — what a service may run or read its code from:
# PATH resolves to a file that is root's (or uid OWNER's, the services root's
# owner), and neither it nor its folder is writable by this user, so a role
# cannot swap what it is run with. Prints the resolved path; else says why, 1.
service_safe_file() {
  local p x
  p="$(readlink -f -- "$1")" || { echo "$1 does not resolve"; return 1; }
  [ -f "$p" ] || { echo "$1 is not a file"; return 1; }
  for x in "$p" "$(dirname "$p")"; do
    [ ! -w "$x" ] || { echo "$x is writable by this user; a service runs nothing it could have changed"; return 1; }
    case "$(stat -c %u "$x")" in 0|"$2") ;; *) echo "$x is not root's"; return 1 ;; esac
  done
  printf '%s
' "$p"
}

# service_stage_file ROLE FLEET NAME — as root: stdin becomes <dir>/NAME,
# root's, the role's group may read it (0640), written whole: a temp file in
# <dir>, which only root may write, renamed over the old one. The role reads
# what the engine staged and can neither change nor redirect it.
service_stage_file() {
  local user dir tmp
  user="$(service_user "$1" "$2")" || return 2
  dir="$(service_dir "$1" "$2")" || return 2
  # Only the role's own input: the mechanic's folder never takes findings.json.
  case "$3" in agent|credential|"$(service_input "$1")") ;; *) echo "services: '$3' is not a file the engine stages for the $1" >&2; return 2 ;; esac
  service_plain_dir "$dir" || return 1
  if [ ! -d "$dir" ] || [ ! -O "$dir" ]; then echo "services: $dir is not this user's (service_provision first)" >&2; return 1; fi
  tmp="$(mktemp "$dir/.stage.XXXXXX")" || return 1
  if ! { cat >"$tmp" && chmod 0640 "$tmp" && chown -h "root:$user" "$tmp" && mv -f "$tmp" "$dir/$3"; }; then
    rm -f "$tmp"; return 1
  fi
}
