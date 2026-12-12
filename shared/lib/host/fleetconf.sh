# shellcheck shell=bash
# shared/lib/host/fleetconf.sh — a fleet's settings, read and written from the
# console (#1015): `crew config get|set|unset <fleet> …`, and the floor's
# /api/config, which runs exactly that.
#
# Sourced by cli/crew. Host-side only: nothing here runs inside a box.
#
# WHERE. Writes land in the fleet's OWN fleet.conf, as overrides, and only in
# a block crew owns at its end:
#
#   # --- managed by crew config (do not edit below) ---
#   FLEET_MAX_RUNNING=4
#
# The operator's lines above it are never rewritten, whatever their shape
# (continuations, heredocs, `A=1; B=2`, `if`, `readonly`, `export`); the block
# wins by coming last. The shipped shared/conf/fleet.defaults.conf is never
# edited: a key `unset` here leaves the block, and reads as whatever the
# operator's lines or the defaults give. Deep sleep per member is the
# `sleep=` token on its roster line (#993), the one place the host's sleep
# pass reads it; unset, the member follows the host policy's DEEP_SLEEP_AFTER.
#
# WHAT. Only the keys in FLEETCONF_SCHEMA are writable (the operator's ruling
# on #1015): the human and the alert notifier, running and sleep, budgets and
# limits, and deep sleep per member. Every other fleet setting — labels,
# marks, timeouts, doctrine, releases, housekeeping, and the raw alert
# command FLEET_FLOOR_ALERT_CHANNEL — is FILE-ONLY: shown (an operator's own
# keys by name only), refused on write with the file to edit instead. The
# alert is a wrapper crew ships (alert-notify.sh: ntfy or a webhook) and its
# one destination, never a program; a raw FLEET_FLOOR_ALERT_CHANNEL in the
# file still wins.
#
# SAFE TO SOURCE. fleet.conf is a shell file: the box sources it, and so do
# the floor's alert reader and the sentinel. A value is validated against its
# key's type and range, and then against one alphabet every type shares
# (fleetconf_safe); strings are written single-quoted on top of that. Before
# anything is renamed into place the new file must parse (`bash -n`), and
# sourced in a clean shell every key in the block must read back as written —
# a `readonly` or a conditional above it is refused and said, never papered
# over. The reply and the journal say what read back.
#
# ATOMIC AND LOCKED. Every fleet.conf and roster writer takes the fleet's
# .config.lock (fleetconf_with_lock; the floor's roster and panel writers take
# the same flock). A file is written beside its target (a link's target),
# fsynced, keeps its mode, owner and group, is renamed over it, and the
# directory fsynced: a tick reading it sees the whole old file or the whole
# new one. Each change is journalled in .config-journal.log (and a member's
# sleep in .roster-journal.log too), read before and after under the lock.

# shellcheck source=shared/lib/host/alert-notify.sh
source "$CREW_ROOT/shared/lib/host/alert-notify.sh"

# The schema: KEY TYPE MIN MAX GROUP, one key per line. TYPE is
#   int      a whole number MIN..MAX
#   int?     the same, or empty (empty = the engine's shipped value)
#   login    a GitHub login
#   enum     one of MIN's comma-separated words, or empty
#   dest     the alert notifier's destination (checked against the notifier)
#   repo     owner/repo — kept for FLEET_REPO (#1014), which joins as one line
# A key added here is writable; nothing else is.
FLEETCONF_SCHEMA='
FLEET_HUMAN                  login     -                -        human
FLEET_ALERT_NOTIFIER         enum      off,ntfy,webhook -        human
FLEET_ALERT_DEST             dest      -                -        human
FLEET_MAX_RUNNING            int       1                64       running
IDLE_TICKS_BEFORE_STOP       int       1                288      running
TICK_BLIND_TICKS             int       1                288      running
BUDGET_WINDOW                int       3600             2592000  budgets
SESSION_BUDGET_ALERT_PCT     int       1                100      budgets
BUDGET_SESSIONS_ATTENTION    int       0                100000   budgets
BUDGET_MINUTES_ATTENTION     int       0                1000000  budgets
OPERATING_LIMIT_WARN_PCT     int       1                99       budgets
SESSION_MEM_MAX_PCT          int       0                100      budgets
SESSION_MEM_MAX_PCT_TRIAGE   int       0                100      budgets
SESSION_MEM_MAX_PCT_BUILDER  int       0                100      budgets
SESSION_MEM_MAX_PCT_REVIEWER int       0                100      budgets
VITALS_DISK_LOW_PCT          int?      1                100      budgets
VITALS_MEMORY_LOW_PCT        int?      1                100      budgets
'
# The prefix of a member's deep-sleep key: sleep.<box>.
FLEETCONF_SLEEP_PREFIX="sleep."
FLEETCONF_DEFAULTS="$CREW_ROOT/shared/conf/fleet.defaults.conf"
FLEETCONF_MARK="# --- managed by crew config (do not edit below) ---"
FLEETCONF_JOURNAL_MAX="${CREW_CONFIG_JOURNAL_MAX:-1048576}"

fleetconf_keys() { awk 'NF { print $1 }' <<<"$FLEETCONF_SCHEMA"; }
fleetconf_row() { awk -v k="$1" '$1 == k { print; f = 1; exit } END { exit !f }' <<<"$FLEETCONF_SCHEMA"; }
fleetconf_known() { fleetconf_row "$1" >/dev/null; }

# fleetconf_file_only KEY — 0 when KEY is a fleet setting crew knows and this
# verb leaves to the file: one the shipped defaults or the example fleet.conf
# assign (commented or not), or one of the families the ruling named.
fleetconf_file_only() {
  local LC_ALL=C
  case "$1" in
    LABEL_*|MARK_*|TIMEOUT_*|DOCTRINE_*|RELEASE_*|REAPER_*|PANEL_*|AUTO_APPROVE_REREQUEST|FLEET_FLOOR_ALERT_CHANNEL) return 0 ;;
  esac
  [[ "$1" =~ ^[A-Z][A-Z0-9_]*$ ]] || return 1
  grep -Eq "^[[:space:]]*#?[[:space:]]*$1=" "$FLEETCONF_DEFAULTS" "$CREW_ROOT/examples/fleet.conf" 2>/dev/null
}

# fleetconf_safe VALUE — the one alphabet every value is held to, whatever
# its type: nothing a shell reads as anything but text, and one line.
fleetconf_safe() {
  local LC_ALL=C re='^[A-Za-z0-9 ._/:@%+=,-]*$'
  [ "${#1}" -le 400 ] && [[ "$1" =~ $re ]]
}

# fleetconf_type_valid KEY VALUE — VALUE against KEY's type alone (no
# alphabet; fleetconf_valid adds it). A dest is checked here for its shape
# only: fleetconf_dest_ok checks it against the notifier and the host.
fleetconf_type_valid() {
  local LC_ALL=C k="$1" v="$2" _k type min max _g
  read -r _k type min max _g <<<"$(fleetconf_row "$k")" || return 1
  case "$type" in
    int|int\?)
      if [ -z "$v" ]; then [ "$type" = 'int?' ]; return; fi
      [[ "$v" =~ ^(0|[1-9][0-9]{0,8})$ ]] && [ "$v" -ge "$min" ] && [ "$v" -le "$max" ] ;;
    login) [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] ;;
    enum) [ -z "$v" ] || [[ ",$min," == *",$v,"* && "$v" =~ ^[a-z]+$ ]] ;;
    dest) [ -z "$v" ] || alert_dest_valid ntfy "$v" || alert_dest_valid webhook "$v" ;;
    repo) [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$ ]] ;;
    *) return 1 ;;
  esac
}

# fleetconf_valid KEY VALUE — 0 when VALUE is one KEY takes.
fleetconf_valid() { fleetconf_safe "$2" && fleetconf_type_valid "$1" "$2"; }

fleetconf_sleep_valid() { local LC_ALL=C; [[ "$1" =~ ^(never|0|[1-9][0-9]{0,3}d|[1-9][0-9]{0,4}h)$ ]]; }

# fleetconf_dest_ok NOTIFIER DEST — the pair a fleet may run: ntfy a topic;
# a webhook an https URL on a host the host admin lists in host.conf
# ALERT_WEBHOOK_HOSTS. No notifier (off or empty) takes no destination, or
# one that either notifier would take — never a URL the list does not name,
# which a later `unset FLEET_ALERT_NOTIFIER` could switch on. Says why not.
fleetconf_dest_ok() {
  local n="$1" d="$2" host
  case "$n" in
    ''|off)
      [ -n "$d" ] || return 0
      alert_dest_valid ntfy "$d" && return 0
      fleetconf_dest_ok webhook "$d" >/dev/null && return 0
      echo "FLEET_ALERT_DEST must be empty, an ntfy topic, or an https URL on a host in host.conf ALERT_WEBHOOK_HOSTS, even with no notifier — to turn the alert off, unset FLEET_ALERT_NOTIFIER FLEET_ALERT_DEST together"; return 1 ;;
    ntfy) alert_dest_valid ntfy "$d" || { echo "FLEET_ALERT_DEST must be an ntfy topic (letters, digits, _ and -, not starting with -, at most 64) for the ntfy notifier"; return 1; } ;;
    webhook)
      alert_dest_valid webhook "$d" || { echo "FLEET_ALERT_DEST must be an https URL for the webhook notifier"; return 1; }
      host="$(alert_dest_host "$d")"
      case ",$(policy_value ALERT_WEBHOOK_HOSTS)," in
        *",$host,"*) ;;
        *) echo "$host is not on the host's webhook list (host.conf ALERT_WEBHOOK_HOSTS, the host admin's: crew policy set ALERT_WEBHOOK_HOSTS=…)"; return 1 ;;
      esac ;;
    *) echo "'$n' is not a notifier"; return 1 ;;
  esac
}

fleetconf_hint() {
  local _k type min max _g
  case "$1" in "$FLEETCONF_SLEEP_PREFIX"*) echo "days or hours like 7d or 36h, 0 or never for never; unset for the host's DEEP_SLEEP_AFTER"; return ;; esac
  read -r _k type min max _g <<<"$(fleetconf_row "$1")"
  case "$type" in
    int) echo "a whole number, $min to $max" ;;
    int\?) echo "a whole number, $min to $max; empty for the engine's shipped value" ;;
    login) echo "a GitHub login" ;;
    enum) echo "one of ${min//,/, }" ;;
    dest) echo "an ntfy topic, or an https URL on a host in host.conf ALERT_WEBHOOK_HOSTS; a raw FLEET_FLOOR_ALERT_CHANNEL in fleet.conf wins" ;;
    repo) echo "owner/repo" ;;
  esac
}

fleetconf_type() { local _k t _r; read -r _k t _r <<<"$(fleetconf_row "$1")"; echo "$t"; }
fleetconf_group() { local _k _t _a _b g; read -r _k _t _a _b g <<<"$(fleetconf_row "$1")"; echo "$g"; }

# fleetconf_line KEY VALUE — the line written for it: numbers bare (the host
# tick's budget reader takes only `KEY=<digits>`), everything else
# single-quoted, which no shell expands.
fleetconf_line() {
  case "$(fleetconf_type "$1")" in
    int|int\?) if [ -n "$2" ]; then printf '%s=%s\n' "$1" "$2"; else printf '%s=""\n' "$1"; fi ;;
    *) printf "%s='%s'\n" "$1" "$2" ;;
  esac
}

# fleetconf_redact KEY VALUE — VALUE as it may be shown or journalled: a
# secret-named key's value withheld, every URL cut to its scheme and host
# (a webhook's path or a URL's user or query is where its token lives), and
# an ntfy topic — anyone who knows it can read the alerts — cut to its first
# three characters.
fleetconf_redact() {
  local LC_ALL=C
  case "$1" in
    *_TOKEN|*_TOKENS|*_KEY|*_SECRET|*_SECRETS|*PASSWORD*|*_PASS|*_PAT)
      if [ -n "$2" ]; then printf '(redacted)\n'; else printf '\n'; fi; return ;;
  esac
  case "$1:$2" in
    *_ALERT_DEST:*://*) ;;
    *_ALERT_DEST:?*) printf '%s***\n' "${2:0:3}"; return ;;
  esac
  case "$2" in
    *://*) alert_redact_urls "$2" ;;
    *) printf '%s\n' "$2" ;;
  esac
}

# fleetconf_withheld KEY VALUE — a file-only VALUE as get shows it. The raw
# alert command is never shown (its arguments may carry a bearer token): only
# that it is set, and the program it runs when that is a plain name.
fleetconf_withheld() {
  local LC_ALL=C w
  if [ "$1" = FLEET_FLOOR_ALERT_CHANNEL ]; then
    [ -n "$2" ] || { printf '\n'; return; }
    read -r w _ <<<"$2"
    if [[ "$w" =~ ^[A-Za-z0-9._/-]{1,64}$ ]]; then printf '(set: runs %s …; its arguments are not shown)\n' "${w##*/}"
    else printf '(set; not shown)\n'; fi
    return
  fi
  fleetconf_redact "$1" "$2"
}

# fleetconf_sourced KEY... — NUL-separated, each KEY's value after sourcing
# FC_FILES (colon-separated) in order, in a clean shell: what the box reads.
# The fleet's lock fd (FLEETCONF_LOCK_FD, when one is held) is closed for it:
# a job the file starts in the background must not hold the lock after. It
# has CREW_CONFIG_SOURCE_TIMEOUT_S (10) to answer: timeout(1) runs it in its
# own process group and kills the group, and a file that hangs reads back
# short — broken, said by every caller, never waited on.
fleetconf_sourced() {
  local lfd="${FLEETCONF_LOCK_FD:-}" to="${CREW_CONFIG_SOURCE_TIMEOUT_S:-10}"
  [[ "$to" =~ ^[1-9][0-9]{0,3}$ ]] || to=10
  # shellcheck disable=SC2016  # expanded by the clean shell, not this one
  local script='
    IFS=: read -r -a fs <<<"$FC_FILES"
    for f in "${fs[@]}"; do [ ! -f "$f" ] || source "$f" >/dev/null 2>&1 </dev/null; done
    for k in "$@"; do printf "%s\0" "${!k-}"; done'
  if [[ "$lfd" =~ ^[0-9]+$ ]]; then
    timeout -k 2 "$to" env -i PATH="$PATH" HOME="${HOME:-/}" FC_FILES="$FC_FILES" bash -c "$script" fleetconf "$@" {lfd}>&-
  else
    timeout -k 2 "$to" env -i PATH="$PATH" HOME="${HOME:-/}" FC_FILES="$FC_FILES" bash -c "$script" fleetconf "$@"
  fi
}

# --- the managed block ----------------------------------------------------------

# fleetconf_split CONF OP BLOCK — CONF's operator part (everything above the
# marker) into OP, the block's lines (below it) into BLOCK.
fleetconf_split() {
  awk -v m="$FLEETCONF_MARK" -v op="$2" -v blk="$3" '
    $0 == m && !seen { seen = 1; next }
    { if (seen) print > blk; else print > op }
    END { printf "" > op; printf "" > blk }' "$1"
}

# fleetconf_block_read BLOCK — FC_BLOCK[KEY]=VALUE from the block's lines, in
# FC_BLOCK_ORDER. rc 2, said, when a line is not one crew writes, or its value
# is not one its key takes (a quoted `'3600;touch x'` is text here, and would
# be code once rewritten bare): the block is crew's, and a hand edit there is
# fixed or moved above the marker by a person.
declare -gA FC_BLOCK=()
FC_BLOCK_ORDER=()
fleetconf_block_read() {
  local LC_ALL=C line n=0 k v
  FC_BLOCK=(); FC_BLOCK_ORDER=()
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    [ -n "$line" ] || continue
    if [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=([0-9]*|\"\"|\'[^\']*\')$ ]] && fleetconf_known "${BASH_REMATCH[1]}"; then
      k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
      case "$v" in \"\") v="" ;; \'*) v="${v#\'}"; v="${v%\'}" ;; esac
      if ! fleetconf_valid "$k" "$v"; then
        echo "the managed block of fleet.conf was edited by hand (line $n below the marker: $k holds a value it does not take) — fix or remove that line, or move it above '$FLEETCONF_MARK'"
        return 2
      fi
      [ -n "${FC_BLOCK[$k]+x}" ] || FC_BLOCK_ORDER+=("$k")
      FC_BLOCK[$k]="$v"
    else
      echo "the managed block of fleet.conf was edited by hand (line $n below the marker is not one crew writes) — move it above '$FLEETCONF_MARK'"
      return 2
    fi
  done <"$1"
}

# fleetconf_assigns OP KEY — 0 when the operator part assigns KEY anywhere
# (export, readonly, declare, after a `;` — any shape), comments aside.
fleetconf_assigns() {
  local LC_ALL=C body
  body="$(grep -v '^[[:space:]]*#' "$1" 2>/dev/null)" || return 1
  grep -Eq "(^|[;&|[:space:]])$2(\[[^]]*\])?\+?=" <<<"$body"
}

fleetconf_roster() { # DIR — the roster file of the fleet at DIR
  if [ "$1" = "${CONFIG_DIR:-}" ] && [ -n "${ROSTER:-}" ]; then printf '%s\n' "$ROSTER"; else printf '%s\n' "$1/fleet.roster"; fi
}
fleetconf_members() { # ROSTER — the member names, in roster order
  awk '/^[[:space:]]*(#|$)/ { next } NF >= 3 { print $1 }' "$1" 2>/dev/null
}

# fleetconf_dir_of FLEET — the definition directory FLEET names: a fleet in
# the host's index, or `default` for the one fixture/single fleet this run
# was pointed at (the floor's id for a fleet outside the index).
fleetconf_dir_of() {
  if valid_fleet_id "$1" && [ "$1" != default ] && [ -f "$(fleets_dir)/$1/fleet.roster" ]; then
    (cd "$(fleets_dir)/$1" && pwd); return
  fi
  if [ "$1" = default ] && [ "${CONFIG_IS_OPERATOR:-0}" -eq 1 ] && [ -n "${CONFIG_DIR:-}" ]; then
    printf '%s\n' "$CONFIG_DIR"; return
  fi
  return 1
}

# --- the lock and the write ----------------------------------------------------------

# fleetconf_with_lock DIR CMD… — CMD under the fleet's .config.lock, the one
# lock every fleet.conf and roster writer takes. rc 75, said, when another
# writer holds it past CREW_CONFIG_LOCK_WAIT_S (10).
# The lock file is opened read-only (flock needs no more), created first when
# it is missing; FLEETCONF_LOCK_FD names the fd for the children that must not
# inherit it (fleetconf_sourced).
fleetconf_with_lock() {
  local dir="$1" fd rc=0 lock="$1/.config.lock" prev="${FLEETCONF_LOCK_FD:-}"; shift
  [ -e "$lock" ] || : >>"$lock" 2>/dev/null || true
  exec {fd}<"$lock" || { echo "crew: cannot open $lock" >&2; return 1; }
  if ! flock -w "${CREW_CONFIG_LOCK_WAIT_S:-10}" "$fd"; then
    exec {fd}<&-
    echo "crew: another change to this fleet's definition holds $lock — nothing written; try again" >&2
    return 75
  fi
  FLEETCONF_LOCK_FD="$fd"
  "$@" || rc=$?
  FLEETCONF_LOCK_FD="$prev"
  exec {fd}<&-
  return "$rc"
}

# fleetconf_failed RC MESSAGE — what a writer says when fleetconf_with_lock
# failed: busy (rc 75, another writer holds the lock) is said as such.
fleetconf_failed() {
  if [ "$1" -eq 75 ]; then printf 'busy, try again: another change to this fleet'"'"'s definition holds its lock — nothing written\n'
  else printf '%s\n' "$2"; fi
}

# fleetconf_temp TARGET — a new temporary file beside TARGET's resolved path.
fleetconf_temp() {
  local target
  target="$(readlink -f "$1")" || return 1
  mktemp "$(dirname "$target")/.$(basename "$target").XXXXXX"
}

# fleetconf_install TMP TARGET — TMP renamed over TARGET's resolved path (a
# link stays a link), with TARGET's mode, owner and group, fsynced before and
# the directory after. rc 3, said, when the owner or group would change.
fleetconf_install() {
  local tmp="$1" target
  target="$(readlink -f "$2")" || { rm -f "$tmp"; return 1; }
  chmod --reference="$target" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
  chown --reference="$target" "$tmp" 2>/dev/null || true
  if [ "$(stat -c %u:%g "$tmp")" != "$(stat -c %u:%g "$target")" ]; then
    echo "crew: $target belongs to $(stat -c %U:%G "$target"), and a write as $(id -un) would hand it to $(stat -c %U:%G "$tmp") — nothing written; run it as the file's owner" >&2
    rm -f "$tmp"; return 3
  fi
  sync "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$target" || { rm -f "$tmp"; return 1; }
  sync "$(dirname "$target")" 2>/dev/null || true
}

# fleetconf_journal FILE LINE — append LINE, the file rotated to FILE.1 once
# it passes FLEETCONF_JOURNAL_MAX. Under the lock.
fleetconf_journal() {
  if [ -f "$1" ] && [ "$(stat -c %s "$1" 2>/dev/null || echo 0)" -gt "$FLEETCONF_JOURNAL_MAX" ]; then
    mv -f "$1" "$1.1" 2>/dev/null || true
  fi
  printf '%s\n' "$2" >>"$1"
}

# fleetconf_q VALUE — a value for a journal line: redacted by the caller,
# then JSON-quoted, so no newline, space or quote can forge a field.
fleetconf_q() { printf '%s' "$1" | jq -Rs . 2>/dev/null || printf '"?"'; }

fleetconf_actor() { # who, for every journal: the floor's login when the floor asked, and the unix user always
  local LC_ALL=C who="${CREW_ACTOR:-}"
  [[ "$who" =~ ^[A-Za-z0-9._@-]{1,64}$ ]] || who="-"
  printf 'actor=%s user=%s' "$who" "${SUDO_USER:-$(id -un)}"
}

# --- reading ------------------------------------------------------------------

# fleetconf_rows CONF ROSTER — one record per writable key and per member's
# sleep, then the file-only keys: KEY, group, value, source
# (default|fleet|console), default, valid (1|0), writable (1|0) —
# NUL-separated, seven fields a record. An operator's own keys (assigned in
# fleet.conf, unknown to crew) are group `custom`, their values withheld.
fleetconf_rows() {
  local conf="$1" roster="$2" k i box tok dflt src op blk n d why nk
  local -a keys vals defs fo every
  op="$(mktemp)"; blk="$(mktemp)"
  fleetconf_split "$conf" "$op" "$blk"
  fleetconf_block_read "$blk" >/dev/null || { FC_BLOCK=(); FC_BLOCK_ORDER=(); }
  mapfile -t keys < <(fleetconf_keys)
  # The file-only keys: every key the defaults or this fleet.conf assign that
  # the schema does not name — shown, never written here.
  mapfile -t fo < <(sed -nE 's/^[[:space:]]*((export|readonly)[[:space:]]+)?([A-Z][A-Z0-9_]*)=.*/\3/p' \
                      "$FLEETCONF_DEFAULTS" "$op" 2>/dev/null | awk '!seen[$0]++' \
                    | while IFS= read -r k; do fleetconf_known "$k" || printf '%s\n' "$k"; done)
  every=("${keys[@]}" ${fo[@]+"${fo[@]}"}); nk="${#keys[@]}"
  # Every key in one clean shell, and every value must come back: a file
  # that exits, or redefines what the reader runs, is said and listed not
  # at all (never as a page of empty values).
  mapfile -d '' -t defs < <(FC_FILES="$FLEETCONF_DEFAULTS" fleetconf_sourced "${every[@]}")
  mapfile -d '' -t vals < <(FC_FILES="$FLEETCONF_DEFAULTS:$conf" fleetconf_sourced "${every[@]}")
  if [ "${#vals[@]}" -ne "${#every[@]}" ] || [ "${#defs[@]}" -ne "${#every[@]}" ]; then
    rm -f "$op" "$blk"
    echo "crew: config: $conf read back ${#vals[@]} of ${#every[@]} settings — does it exit, or redefine a shell builtin? Fix it by hand" >&2
    return 1
  fi
  n=""; d=""
  for ((i = 0; i < nk; i++)); do
    [ "${keys[$i]}" != FLEET_ALERT_NOTIFIER ] || n="${vals[$i]}"
    [ "${keys[$i]}" != FLEET_ALERT_DEST ] || d="${vals[$i]}"
  done
  for ((i = 0; i < nk; i++)); do
    k="${keys[$i]}"
    if [ -n "${FC_BLOCK[$k]+x}" ]; then src=console
    elif fleetconf_assigns "$op" "$k"; then src=fleet
    else src=default; fi
    # Total: an invalid pair marks the row, it never ends the listing.
    why=""
    if [ "$k" = FLEET_ALERT_DEST ]; then why="$(fleetconf_dest_ok "$n" "$d")" || true; fi
    printf '%s\0%s\0%s\0%s\0%s\0%s\0%s\0' "$k" "$(fleetconf_group "$k")" "${vals[$i]}" "$src" "${defs[$i]}" \
      "$(fleetconf_valid "$k" "${vals[$i]}" && [ -z "$why" ] && echo 1 || echo 0)" 1
  done
  dflt="$(policy_value DEEP_SLEEP_AFTER)"
  while IFS= read -r box; do
    tok="$(sleep_token_of "$roster" "$box")"
    printf '%s\0%s\0%s\0%s\0%s\0%s\0%s\0' "$FLEETCONF_SLEEP_PREFIX$box" sleep "${tok:-$dflt}" \
      "$([ -n "$tok" ] && echo fleet || echo default)" "$dflt" \
      "$(fleetconf_sleep_valid "${tok:-$dflt}" && echo 1 || echo 0)" 1
  done < <(fleetconf_members "$roster")
  rm -f "$op" "$blk"
  for ((i = nk; i < ${#every[@]}; i++)); do
    k="${every[$i]}"
    if fleetconf_file_only "$k"; then
      printf '%s\0%s\0%s\0%s\0%s\0%s\0%s\0' "$k" file-only "$(fleetconf_withheld "$k" "${vals[$i]}")" \
        "$(grep -Eq "^[[:space:]]*((export|readonly)[[:space:]]+)?$k=" "$conf" && echo fleet || echo default)" \
        "$(fleetconf_withheld "$k" "${defs[$i]}")" 1 0
    else
      printf '%s\0%s\0%s\0%s\0%s\0%s\0%s\0' "$k" custom "" fleet "" 1 0
    fi
  done
}

# fleetconf_rows_ok NAME ROSTER — 0 when the array NAME holds whole records,
# one per schema key and per member: a listing cut short is never written from.
fleetconf_rows_ok() {
  local -n fc_rows_ref="$1"
  local want j got=0
  want=$(( $(fleetconf_keys | wc -l) + $(fleetconf_members "$2" | wc -l) ))
  [ $(( ${#fc_rows_ref[@]} % 7 )) -eq 0 ] || return 1
  for ((j = 0; j < ${#fc_rows_ref[@]}; j += 7)); do [ "${fc_rows_ref[j+6]}" != 1 ] || got=$((got + 1)); done
  [ "$got" -eq "$want" ]
}

# fleetconf_show FLEET DIR [KEY] [--json]
fleetconf_show() {
  local fleet="$1" dir="$2" want="$3" json="$4" k v s ok w g i found=0
  local -a f
  mapfile -d '' -t f < <(fleetconf_rows "$dir/fleet.conf" "$(fleetconf_roster "$dir")")
  # A listing cut short is an error, never a page of empty values (rc 3).
  fleetconf_rows_ok f "$(fleetconf_roster "$dir")" || return 3
  if [ "$json" -eq 1 ]; then
    local -a shown=()
    for ((i = 0; i < ${#f[@]}; i += 7)); do
      # A writable key is shown redacted too: a webhook's path is its secret.
      if [ "${f[i+6]}" = 1 ]; then f[i+2]="$(fleetconf_redact "${f[i]}" "${f[i+2]}")"; fi
      shown+=("${f[@]:i:7}")
      if [ "${f[i+6]}" = 1 ]; then shown+=("$(fleetconf_hint "${f[i]}")"); else shown+=(""); fi
    done
    # The records through stdin, NUL-split: a value like `-x` or `--y` is
    # never read as one of jq's options (as `--args` would).
    { [ "${#shown[@]}" -eq 0 ] || printf '%s\0' "${shown[@]}"; } |
    jq -Rs --arg fleet "$fleet" --arg file "$dir/fleet.conf" --arg want "$want" '
      [(split("\u0000") | .[:-1]) as $a | range(0; $a | length; 8) as $i | $a[$i:$i+8]]
      | map(. as $r | {key: $r[0], group: $r[1], value: $r[2], source: $r[3],
          default: $r[4], valid: ($r[5] == "1"), writable: ($r[6] == "1"), hint: $r[7]})
      | map(select($want == "" or .key == $want))
      | {fleet: $fleet, file: $file,
         keys: map(select(.writable)),
         file_only: map(select(.writable | not)
                        | if .group == "custom" then {key, group, value: null, source, default: null}
                          else del(.hint, .valid, .writable) end)}'
    return 0
  fi
  [ -n "$want" ] || echo "fleet $fleet: $dir/fleet.conf (default = shipped, or the host's for sleep; set here = this fleet's own)"
  local fo_names="" own_names=""
  for ((i = 0; i < ${#f[@]}; i += 7)); do
    k="${f[i]}"; g="${f[i+1]}"; v="${f[i+2]}"; s="${f[i+3]}"; ok="${f[i+5]}"; w="${f[i+6]}"
    [ -z "$want" ] || [ "$k" = "$want" ] || continue
    found=1
    if [ "$w" = 0 ] && [ -z "$want" ]; then
      if [ "$g" = custom ]; then own_names="$own_names $k"; else fo_names="$fo_names $k"; fi
      continue
    fi
    [ "$g" != custom ] || v="(the operator's own key: its value is not shown)"
    [ "$w" = 0 ] || v="$(fleetconf_redact "$k" "$v")"
    printf '  %-30s %-24s %s%s%s\n' "$k" "${v:--}" "$([ "$s" = default ] && echo default || echo 'set here')" \
      "$([ "$w" = 0 ] && echo ' · file-only: edit the file by hand')" \
      "$([ "$ok" = 0 ] && echo " · INVALID ($(fleetconf_hint "$k"))")"
  done
  [ -z "$fo_names" ] || echo "  file-only (shown, never written here):$fo_names"
  [ -z "$own_names" ] || echo "  the operator's own keys (names only):$own_names"
  [ "$found" -eq 1 ] || return 1
}

# --- writing ------------------------------------------------------------------

# fleetconf_candidate CONF OUT — OUT: CONF's operator part, byte for byte,
# then the marker and FC_BLOCK in schema order (no marker when it is empty).
fleetconf_candidate() {
  local conf="$1" out="$2" op blk k
  op="$(mktemp)"; blk="$(mktemp)"
  fleetconf_split "$conf" "$op" "$blk"
  {
    cat "$op"
    if [ "${#FC_BLOCK[@]}" -gt 0 ]; then
      [ ! -s "$op" ] || [ "$(tail -c1 "$op" | od -An -c | tr -d ' ')" = '\n' ] || printf '\n'
      printf '%s\n' "$FLEETCONF_MARK"
      while IFS= read -r k; do
        [ -z "${FC_BLOCK[$k]+x}" ] || fleetconf_line "$k" "${FC_BLOCK[$k]}"
      done < <(fleetconf_keys)
    fi
  } >"$out"
  rm -f "$op" "$blk"
}

# fleetconf_roster_sleep ROSTER — the roster with each FC_SLEEP "box value"
# applied to its member's sleep= token (an empty value drops the token).
fleetconf_roster_sleep() {
  awk '
    BEGIN {
      n = split(ENVIRON["FC_SLEEP"], a, "\n")
      for (i = 1; i <= n; i++) if (a[i] != "") { sp = index(a[i], " "); want[substr(a[i], 1, sp - 1)] = substr(a[i], sp + 1) }
    }
    /^[[:space:]]*(#|$)/ { print; next }
    NF >= 3 && ($1 in want) {
      out = ""
      for (i = 1; i <= NF; i++) if ($i !~ /^sleep=/) out = out (out == "" ? "" : " ") $i
      if (want[$1] != "") out = out "  sleep=" want[$1]
      print out; next
    }
    { print }' "$1"
}

# fleetconf_named TEXT — a key or argument as an error may repeat it: only
# when it is a plain name; anything else (it may be a pasted secret) is not
# echoed at all.
fleetconf_named() {
  local LC_ALL=C
  if [[ "$1" =~ ^[A-Za-z0-9._-]{1,80}$ ]]; then printf "'%s'\n" "$1"; else printf '(an argument that is not a name; not repeated here)\n'; fi
}

# fleetconf_change FLEET DIR MODE DRY JSON ARGS… — MODE set (KEY=VALUE…) or
# unset (KEY…). Every argument is checked before anything is written; the new
# file must parse and read back as written; a dry run does all of that and
# writes nothing. rc 2 for a refused request.
fleetconf_change() {
  local fleet="$1" dir="$2" mode="$3" dry="$4" json="$5"; shift 5
  local arg k v roster box seen=" " members n_new d_new why
  local -a ks=() vs=()
  declare -A req=()
  [ "$#" -gt 0 ] || { echo "config: nothing to $mode ($([ "$mode" = set ] && echo 'KEY=VALUE' || echo KEY) …)" >&2; return 2; }
  roster="$(fleetconf_roster "$dir")"
  members=" $(fleetconf_members "$roster" | tr '\n' ' ')"
  for arg in "$@"; do
    if [ "$mode" = set ]; then
      case "$arg" in *=*) ;; *) echo "config: $(fleetconf_named "$arg") is not KEY=VALUE" >&2; return 2 ;; esac
      k="${arg%%=*}"; v="${arg#*=}"
    else
      k="$arg"; v=""
      case "$k" in *=*) echo "config: unset takes KEY, not KEY=VALUE ($(fleetconf_named "${k%%=*}")=…)" >&2; return 2 ;; esac
    fi
    case "$seen" in *" $k "*) echo "config: $(fleetconf_named "$k") is named twice" >&2; return 2 ;; esac
    seen="$seen$k "
    case "$k" in
      "$FLEETCONF_SLEEP_PREFIX"*)
        box="${k#"$FLEETCONF_SLEEP_PREFIX"}"
        if ! [[ "$box" =~ ^[a-z][a-z0-9-]{0,62}$ && "$members" == *" $box "* ]]; then
          echo "config: $(fleetconf_named "$k") is not a member of fleet $fleet (its roster: $roster)" >&2; return 2
        fi
        if [ "$mode" = set ] && ! { fleetconf_safe "$v" && fleetconf_sleep_valid "$v"; }; then
          echo "config: $k: not a value it takes ($(fleetconf_hint "$k")); the value is not repeated here" >&2; return 2
        fi ;;
      *)
        if ! fleetconf_known "$k"; then
          if fleetconf_file_only "$k"; then
            echo "config: $k is file-only (#1015): it is shown, never written from the console — edit $dir/fleet.conf by hand" >&2
          else
            echo "config: unknown key $(fleetconf_named "$k") (writable: $(fleetconf_keys | paste -sd' ' -) and ${FLEETCONF_SLEEP_PREFIX}<member>)" >&2
          fi
          return 2
        fi
        if [ "$mode" = set ] && ! fleetconf_valid "$k" "$v"; then
          echo "config: $k: not a value it takes ($(fleetconf_hint "$k")); the value is not repeated here" >&2; return 2
        fi ;;
    esac
    ks+=("$k"); vs+=("$v"); req[$k]=1
  done
  if [ "$dry" -eq 1 ]; then fleetconf_apply "$@"; return; fi
  fleetconf_with_lock "$dir" fleetconf_apply "$@"
}

# fleetconf_apply — the second half of fleetconf_change, under the lock (or
# not, for a dry run): read the before, build the candidates, verify them,
# install them, journal what read back. Reads fleetconf_change's locals.
fleetconf_apply() {
  local conf="$dir/fleet.conf" cand rcand=""  i j blk op why fc_sleep="" sleep_any=0 fleet_any=0
  local -a rows newrows was=() was_src=() now=() now_src=()
  [ -f "$conf" ] || { echo "config: no $conf" >&2; return 1; }
  mapfile -d '' -t rows < <(fleetconf_rows "$conf" "$roster")
  fleetconf_rows_ok rows "$roster" || { echo "config: could not read every setting of $conf — nothing written" >&2; return 1; }
  op="$(mktemp)"; blk="$(mktemp)"
  fleetconf_split "$conf" "$op" "$blk"
  if ! why="$(fleetconf_block_read "$blk")"; then rm -f "$op" "$blk"; echo "config: $why — nothing written" >&2; return 2; fi
  # fleetconf_block_read ran in a subshell for $(…): read it again here.
  fleetconf_block_read "$blk" >/dev/null
  rm -f "$op" "$blk"
  for i in "${!ks[@]}"; do
    case "${ks[$i]}" in
      "$FLEETCONF_SLEEP_PREFIX"*) fc_sleep="$fc_sleep${ks[$i]#"$FLEETCONF_SLEEP_PREFIX"} ${vs[$i]}"$'\n'; sleep_any=1 ;;
      *) fleet_any=1
         if [ "$mode" = set ]; then FC_BLOCK[${ks[$i]}]="${vs[$i]}"; else unset 'FC_BLOCK[${ks[$i]}]'; fi ;;
    esac
  done
  cand="$(fleetconf_temp "$conf")" || { echo "config: cannot write beside $conf" >&2; return 1; }
  fleetconf_candidate "$conf" "$cand"
  if ! why="$(bash -n "$cand" 2>&1)"; then
    rm -f "$cand"; echo "config: fleet.conf would not parse ($(head -1 <<<"$why")) — nothing written; fix $conf by hand" >&2; return 2
  fi
  if [ "$sleep_any" -eq 1 ]; then
    rcand="$(fleetconf_temp "$roster")" || { rm -f "$cand"; echo "config: cannot write beside $roster" >&2; return 1; }
    FC_SLEEP="$fc_sleep" fleetconf_roster_sleep "$roster" >"$rcand"
  fi
  # Read back, as the box reads it: every key in the block, and every member's
  # sleep asked for, must be what was written.
  mapfile -d '' -t newrows < <(fleetconf_rows "$cand" "${rcand:-$roster}")
  if ! fleetconf_rows_ok newrows "${rcand:-$roster}"; then
    rm -f "$cand" ${rcand:+"$rcand"}; echo "config: could not read every setting back from the new fleet.conf — nothing written" >&2; return 1
  fi
  local bad=""
  # The notifier and its destination are one pair, checked as the new file
  # reads (an unset falls through to the operator's lines or the default).
  if [ -n "${req[FLEET_ALERT_NOTIFIER]+x}${req[FLEET_ALERT_DEST]+x}" ]; then
    n_new=""; d_new=""
    for ((j = 0; j < ${#newrows[@]}; j += 7)); do
      [ "${newrows[j]}" != FLEET_ALERT_NOTIFIER ] || n_new="${newrows[j+2]}"
      [ "${newrows[j]}" != FLEET_ALERT_DEST ] || d_new="${newrows[j+2]}"
    done
    if ! why="$(fleetconf_dest_ok "$n_new" "$d_new")"; then
      case "$why" in *together*) ;; *) why="$why — to turn the alert off, unset FLEET_ALERT_NOTIFIER FLEET_ALERT_DEST together" ;; esac
      rm -f "$cand" ${rcand:+"$rcand"}; echo "config: $why — nothing written" >&2; return 2
    fi
  fi
  for ((j = 0; j < ${#newrows[@]}; j += 7)); do
    k="${newrows[j]}"
    if [ -n "${FC_BLOCK[$k]+x}" ] && [ "${newrows[j+2]}" != "${FC_BLOCK[$k]}" ]; then
      bad="$bad $k reads back as '$(fleetconf_redact "$k" "${newrows[j+2]}")', not '$(fleetconf_redact "$k" "${FC_BLOCK[$k]}")' (a readonly or conditional assignment above the managed block wins);"
    fi
  done
  for i in "${!ks[@]}"; do
    case "${ks[$i]}" in "$FLEETCONF_SLEEP_PREFIX"*)
      [ "$mode" = unset ] || [ "$(sleep_token_of "$rcand" "${ks[$i]#"$FLEETCONF_SLEEP_PREFIX"}")" = "${vs[$i]}" ] ||
        bad="$bad ${ks[$i]} does not read back from the roster;" ;;
    esac
  done
  if [ -n "$bad" ]; then
    rm -f "$cand" ${rcand:+"$rcand"}
    echo "config: refused, nothing written:$bad fix $conf by hand" >&2; return 2
  fi
  for i in "${!ks[@]}"; do
    for ((j = 0; j < ${#rows[@]}; j += 7)); do
      [ "${rows[j]}" = "${ks[$i]}" ] || continue
      was+=("${rows[j+2]}"); was_src+=("${rows[j+3]}"); break
    done
    for ((j = 0; j < ${#newrows[@]}; j += 7)); do
      [ "${newrows[j]}" = "${ks[$i]}" ] || continue
      now+=("${newrows[j+2]}"); now_src+=("${newrows[j+3]}"); break
    done
  done
  if [ "$dry" -eq 1 ]; then
    rm -f "$cand" ${rcand:+"$rcand"}
  else
    local journal="$dir/.config-journal.log" ts who rc=0
    if ! : >>"$journal" 2>/dev/null || { [ "$sleep_any" -eq 1 ] && ! : >>"$dir/.roster-journal.log" 2>/dev/null; }; then
      rm -f "$cand" ${rcand:+"$rcand"}
      echo "config: refused, nothing written: the journal in $dir cannot be appended to" >&2; return 1
    fi
    if [ "$fleet_any" -eq 1 ]; then
      fleetconf_install "$cand" "$conf" || rc=$?
    else
      rm -f "$cand"
    fi
    if [ "$rc" -ne 0 ]; then rm -f ${rcand:+"$rcand"}; echo "config: could not write $conf — nothing changed" >&2; return "$rc"; fi
    if [ -n "$rcand" ]; then
      fleetconf_install "$rcand" "$roster" ||
        { echo "config: could not write $roster$([ "$fleet_any" -eq 1 ] && echo " (fleet.conf WAS written)")" >&2; return 1; }
    fi
    ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"; who="$(fleetconf_actor)"
    for i in "${!ks[@]}"; do
      fleetconf_journal "$journal" "$ts config $mode $who fleet=$fleet key=${ks[$i]} before=$(fleetconf_q "$(fleetconf_redact "${ks[$i]}" "${was[$i]}")") before_source=${was_src[$i]} after=$(fleetconf_q "$(fleetconf_redact "${ks[$i]}" "${now[$i]}")") after_source=${now_src[$i]}"
      case "${ks[$i]}" in "$FLEETCONF_SLEEP_PREFIX"*)
        fleetconf_journal "$dir/.roster-journal.log" "$ts roster sleep $who box=${ks[$i]#"$FLEETCONF_SLEEP_PREFIX"} before=$(fleetconf_q "${was[$i]}") before_source=${was_src[$i]} after=$(fleetconf_q "${now[$i]}") after_source=${now_src[$i]}" ;;
      esac
    done
    { mkdir -p "$HOST_STATE_DIR" && host_job_log "config $mode fleet=$fleet ${ks[*]} by ${CREW_ACTOR:-$(id -un)}"; } 2>/dev/null || true
  fi
  local -a shown_was=() shown_now=()
  for i in "${!ks[@]}"; do
    shown_was+=("$(fleetconf_redact "${ks[$i]}" "${was[$i]}")"); shown_now+=("$(fleetconf_redact "${ks[$i]}" "${now[$i]}")")
  done
  if [ "$json" -eq 1 ]; then
    local -a flat=()
    for i in "${!ks[@]}"; do flat+=("${ks[$i]}" "${shown_was[$i]}" "${was_src[$i]}" "${shown_now[$i]}" "${now_src[$i]}"); done
    printf '%s\0' "${flat[@]}" |
    jq -Rs --arg fleet "$fleet" --arg file "$conf" --argjson dry "$([ "$dry" -eq 1 ] && echo true || echo false)" '
      {ok: true, fleet: $fleet, file: $file, dry_run: $dry,
       changes: [(split("\u0000") | .[:-1]) as $a | range(0; $a | length; 5) as $i
                 | {key: $a[$i], before: $a[$i+1], before_source: $a[$i+2], after: $a[$i+3], after_source: $a[$i+4]}]}'
    return 0
  fi
  echo "config $fleet:$([ "$dry" -eq 1 ] && echo ' dry run, nothing written')"
  for i in "${!ks[@]}"; do
    printf '  %s: %s (%s) -> %s (%s)\n' "${ks[$i]}" "${shown_was[$i]:--}" "$(fleetconf_src_word "${was_src[$i]}")" \
      "${shown_now[$i]:--}" "$(fleetconf_src_word "${now_src[$i]}")"
  done
  [ "$dry" -eq 1 ] || echo "  read back as shown; a member reads it at its next wake, the host tick at its next pass, the floor at its next alert"
}

fleetconf_src_word() { case "$1" in default) echo default ;; *) echo 'set here' ;; esac; }

# --- the alert ---------------------------------------------------------------------

# fleetconf_alert_argv DIR — NUL-separated, the command a fleet's alerts go
# to: its raw FLEET_FLOOR_ALERT_CHANNEL (file-only, the operator's) when set,
# else the wrapper its notifier names; with DIR empty, the HOST's notifier
# (host.conf HOST_ALERT_NOTIFIER / HOST_ALERT_DEST). rc 1 for none. A webhook
# is checked against host.conf ALERT_WEBHOOK_HOSTS here, at every alert, not
# only when written: a host the admin takes off the list gets nothing more,
# and the refusal is said on stderr (the caller falls back to the host's).
fleetconf_alert_argv() {
  local ch="" n d
  local -a v words
  if [ -n "$1" ]; then
    mapfile -d '' -t v < <(FC_FILES="$1/fleet.conf" fleetconf_sourced FLEET_FLOOR_ALERT_CHANNEL FLEET_ALERT_NOTIFIER FLEET_ALERT_DEST)
    if [ "${#v[@]}" -ne 3 ]; then
      echo "alert: the fleet at $1 has a broken fleet.conf (it does not read back: it exits, hangs, or redefines a shell builtin) — its alerts go to the host's" >&2
      return 1
    fi
    ch="${v[0]}"; n="${v[1]}"; d="${v[2]}"
    if [ -n "$ch" ]; then
      read -r -a words <<<"$ch"
      [ "${#words[@]}" -gt 0 ] || return 1
      printf '%s\0' "${words[@]}"; return 0
    fi
  else
    n="$(policy_value HOST_ALERT_NOTIFIER)"; d="$(policy_value HOST_ALERT_DEST)"
  fi
  case "$n" in
    ntfy|webhook)
      if ! fleetconf_dest_ok "$n" "$d" >/dev/null; then
        echo "alert: $([ -n "$1" ] && echo "the fleet at $1" || echo "the host")'s $n destination $(fleetconf_redact FLEET_ALERT_DEST "$d") is refused now ($(fleetconf_dest_ok "$n" "$d" || true)) — not sent there" >&2
        return 1
      fi
      printf '%s\0' bash "$CREW_ROOT/shared/lib/host/alert-notify.sh" "$n" "$d" ;;
    *) return 1 ;;
  esac
}

# fleetconf_alert FLEET DIR [--json] — where FLEET's alerts go now: its own,
# else the host's (the sentinel's and the floor's one rule). --json carries
# the command itself, for the floor, and `channel`, the raw
# FLEET_FLOOR_ALERT_CHANNEL string when that is what is used, which the floor
# splits with shlex as it always has (a quoted argument stays one word); the
# text shows it redacted.
fleetconf_alert() {
  local fleet="$1" dir="$2" json="${3:-0}" from=fleet note ch=""
  local -a acmd=() raw=()
  if [ "${FLEETCONF_ALERT_HOST_ONLY:-0}" -eq 1 ]; then
    note="the fleet's own alert was not read (host only)"
  else
    note="$( { fleetconf_alert_argv "$dir" >/dev/null; } 2>&1 || true)"
    mapfile -d '' -t acmd < <(fleetconf_alert_argv "$dir" 2>/dev/null)
  fi
  if [ "${#acmd[@]}" -eq 0 ]; then
    from=host
    mapfile -d '' -t acmd < <(fleetconf_alert_argv "" 2>/dev/null)
    [ "${#acmd[@]}" -gt 0 ] || from=none
  else
    mapfile -d '' -t raw < <(FC_FILES="$dir/fleet.conf" fleetconf_sourced FLEET_FLOOR_ALERT_CHANNEL)
    ch="${raw[0]:-}"
  fi
  if [ "$json" -eq 1 ]; then
    # The argv through stdin, NUL-split: a word like `-a` is never jq's option.
    { [ "${#acmd[@]}" -eq 0 ] || printf '%s\0' "${acmd[@]}"; } |
      jq -Rs --arg fleet "$fleet" --arg from "$from" --arg note "$note" --arg ch "$ch" \
        '{fleet: $fleet, from: $from, note: $note, argv: (split("\u0000") | .[:-1]),
          channel: (if $ch == "" then null else $ch end)}' 
    return 0
  fi
  [ -z "$note" ] || echo "$note"
  case "$from" in
    none) echo "fleet $fleet: alerts go nowhere (set FLEET_ALERT_NOTIFIER/FLEET_ALERT_DEST, or the host's HOST_ALERT_*)" ;;
    *) if [ "${acmd[1]:-}" = "$CREW_ROOT/shared/lib/host/alert-notify.sh" ]; then
         echo "fleet $fleet: alerts go to ${acmd[2]} $(fleetconf_redact FLEET_ALERT_DEST "${acmd[3]}") (the $from's)"
       else
         echo "fleet $fleet: alerts go to the raw FLEET_FLOOR_ALERT_CHANNEL $(fleetconf_withheld FLEET_FLOOR_ALERT_CHANNEL "${acmd[0]}") (the $from's)"
       fi ;;
  esac
}
