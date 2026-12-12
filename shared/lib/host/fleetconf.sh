# shellcheck shell=bash
# shared/lib/host/fleetconf.sh — a fleet's settings, read and written from the
# console (#1015): `crew config get|set|unset <fleet> …`, and the floor's
# /api/config, which runs exactly that.
#
# Sourced by cli/crew. Host-side only: nothing here runs inside a box.
#
# WHERE. Writes land in the fleet's OWN fleet.conf, as overrides. The shipped
# shared/conf/fleet.defaults.conf is never edited: a key `unset` here reads as
# its default again. Deep sleep per member is the `sleep=` token on its roster
# line (#993), the one place the host's sleep pass reads it; unset, the member
# follows the host policy's DEEP_SLEEP_AFTER.
#
# WHAT. Only the keys in FLEETCONF_SCHEMA are writable (the operator's ruling
# on #1015): the human and the alert channel, running and sleep, budgets and
# limits, and deep sleep per member. Every other fleet setting — labels,
# marks, timeouts, doctrine, releases, housekeeping — is FILE-ONLY: read and
# shown, refused on write with the file to edit instead.
#
# SAFE TO SOURCE. fleet.conf is a shell file: the box sources it, and so do
# the floor's alert reader and the sentinel. A value is validated against its
# key's type and range, and then against one alphabet every type shares
# (fleetconf_safe), so no newline, quote, `$`, backtick, backslash or `;` ever
# reaches the file; strings are written single-quoted on top of that.
#
# ATOMIC. Every change is written to a temporary file beside the target and
# renamed over it, so a tick that reads fleet.conf (or the roster) mid-write
# sees the whole old file or the whole new one. Writers serialise on the
# fleet's .config.lock, and each change is journalled in .config-journal.log
# (who, what, before and after) before the command says it landed.

# The schema: KEY TYPE MIN MAX GROUP, one key per line. TYPE is
#   int      a whole number MIN..MAX
#   int?     the same, or empty (empty = the engine's shipped value)
#   login    a GitHub login
#   command? words of [A-Za-z0-9._/:@%+=,-], or empty (empty = off)
#   repo     owner/repo — kept for FLEET_REPO (#1014), which joins as one line
# A key added here is writable; nothing else is.
FLEETCONF_SCHEMA='
FLEET_HUMAN                  login     -     -        human
FLEET_FLOOR_ALERT_CHANNEL    command?  -     -        human
FLEET_MAX_RUNNING            int       1     64       running
IDLE_TICKS_BEFORE_STOP       int       1     288      running
TICK_BLIND_TICKS             int       1     288      running
BUDGET_WINDOW                int       3600  2592000  budgets
SESSION_BUDGET_ALERT_PCT     int       1     100      budgets
BUDGET_SESSIONS_ATTENTION    int       0     100000   budgets
BUDGET_MINUTES_ATTENTION     int       0     1000000  budgets
OPERATING_LIMIT_WARN_PCT     int       1     99       budgets
SESSION_MEM_MAX_PCT          int       0     100      budgets
SESSION_MEM_MAX_PCT_TRIAGE   int       0     100      budgets
SESSION_MEM_MAX_PCT_BUILDER  int       0     100      budgets
SESSION_MEM_MAX_PCT_REVIEWER int       0     100      budgets
VITALS_DISK_LOW_PCT          int?      1     100      budgets
VITALS_MEMORY_LOW_PCT        int?      1     100      budgets
'
# The prefix of a member's deep-sleep key: sleep.<box>.
FLEETCONF_SLEEP_PREFIX="sleep."
FLEETCONF_DEFAULTS="$CREW_ROOT/shared/conf/fleet.defaults.conf"

fleetconf_keys() { awk 'NF { print $1 }' <<<"$FLEETCONF_SCHEMA"; }
fleetconf_row() { awk -v k="$1" '$1 == k { print; f = 1; exit } END { exit !f }' <<<"$FLEETCONF_SCHEMA"; }
fleetconf_known() { fleetconf_row "$1" >/dev/null; }

# fleetconf_file_only KEY — 0 when KEY is a fleet setting this verb leaves to
# the file: one the shipped defaults or the example fleet.conf assign, or one
# of the families the ruling named.
fleetconf_file_only() {
  case "$1" in
    LABEL_*|MARK_*|TIMEOUT_*|DOCTRINE_*|RELEASE_*|REAPER_*|PANEL_*|AUTO_APPROVE_REREQUEST) return 0 ;;
  esac
  [[ "$1" =~ ^[A-Z][A-Z0-9_]*$ ]] || return 1
  grep -Eq "^[[:space:]]*#?[[:space:]]*$1=" "$FLEETCONF_DEFAULTS" "$CREW_ROOT/examples/fleet.conf" 2>/dev/null
}

# fleetconf_safe VALUE — the one alphabet every value is held to, whatever
# its type: nothing a shell reads as anything but text, and one line.
fleetconf_safe() {
  local re='^[A-Za-z0-9 ._/:@%+=,-]*$'
  [ "${#1}" -le 400 ] && [[ "$1" =~ $re ]]
}

# fleetconf_valid KEY VALUE — 0 when VALUE is one KEY takes.
fleetconf_valid() {
  local k="$1" v="$2" _k type min max _g word
  fleetconf_safe "$v" || return 1
  read -r _k type min max _g <<<"$(fleetconf_row "$k")" || return 1
  case "$type" in
    int|int\?)
      if [ -z "$v" ]; then [ "$type" = 'int?' ]; return; fi
      [[ "$v" =~ ^(0|[1-9][0-9]{0,8})$ ]] && [ "$v" -ge "$min" ] && [ "$v" -le "$max" ] ;;
    login) [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] ;;
    command\?)
      [ -n "$v" ] || return 0
      [[ "$v" =~ ^[A-Za-z0-9._/][A-Za-z0-9._/:@%+=,-]*( [A-Za-z0-9._/:@%+=,-]+)*$ ]] || return 1
      for word in $v; do case "$word" in ..|*/../*|../*) return 1 ;; esac; done ;;
    repo) [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$ ]] ;;
    *) return 1 ;;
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
    command\?) echo "a command and its words (letters, digits and ._/:@%+=,-), empty for no alerts" ;;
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

# fleetconf_sourced KEY... — NUL-separated, each KEY's value after sourcing
# FC_FILES (colon-separated) in order, in a clean shell: what the box reads.
fleetconf_sourced() {
  # shellcheck disable=SC2016  # expanded by the clean shell, not this one
  env -i PATH="$PATH" HOME="${HOME:-/}" FC_FILES="$FC_FILES" bash -c '
    IFS=: read -r -a fs <<<"$FC_FILES"
    for f in "${fs[@]}"; do [ ! -f "$f" ] || source "$f" >/dev/null 2>&1 </dev/null; done
    for k in "$@"; do printf "%s\0" "${!k-}"; done' fleetconf "$@"
}

# fleetconf_set_here DIR KEY — 0 when the fleet's own fleet.conf assigns KEY.
fleetconf_set_here() {
  grep -Eq "^[[:space:]]*(export[[:space:]]+)?$2=" "$1/fleet.conf" 2>/dev/null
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

# --- reading ------------------------------------------------------------------

# fleetconf_rows DIR — one record per writable key and per member's sleep,
# then the file-only keys: KEY, group, value, source (default|fleet), default,
# valid (1|0), writable (1|0) — NUL-separated, seven fields a record.
fleetconf_rows() {
  local dir="$1" roster k i box tok dflt
  local -a keys vals defs fo fovals
  mapfile -t keys < <(fleetconf_keys)
  mapfile -d '' -t defs < <(FC_FILES="$FLEETCONF_DEFAULTS" fleetconf_sourced "${keys[@]}")
  mapfile -d '' -t vals < <(FC_FILES="$FLEETCONF_DEFAULTS:$dir/fleet.conf" fleetconf_sourced "${keys[@]}")
  for i in "${!keys[@]}"; do
    k="${keys[$i]}"
    printf '%s\0%s\0%s\0%s\0%s\0%s\0%s\0' "$k" "$(fleetconf_group "$k")" "${vals[$i]}" \
      "$(fleetconf_set_here "$dir" "$k" && echo fleet || echo default)" "${defs[$i]}" \
      "$(fleetconf_valid "$k" "${vals[$i]}" && echo 1 || echo 0)" 1
  done
  roster="$(fleetconf_roster "$dir")"
  dflt="$(policy_value DEEP_SLEEP_AFTER)"
  while IFS= read -r box; do
    tok="$(sleep_token_of "$roster" "$box")"
    printf '%s\0%s\0%s\0%s\0%s\0%s\0%s\0' "$FLEETCONF_SLEEP_PREFIX$box" sleep "${tok:-$dflt}" \
      "$([ -n "$tok" ] && echo fleet || echo default)" "$dflt" \
      "$(fleetconf_sleep_valid "${tok:-$dflt}" && echo 1 || echo 0)" 1
  done < <(fleetconf_members "$roster")
  # The file-only keys: every key the defaults or this fleet.conf assign that
  # the schema does not name — shown, never written here.
  mapfile -t fo < <(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Z][A-Z0-9_]*)=.*/\2/p' \
                      "$FLEETCONF_DEFAULTS" "$dir/fleet.conf" 2>/dev/null | awk '!seen[$0]++' \
                    | while IFS= read -r k; do fleetconf_known "$k" || printf '%s\n' "$k"; done)
  [ "${#fo[@]}" -gt 0 ] || return 0
  mapfile -d '' -t defs < <(FC_FILES="$FLEETCONF_DEFAULTS" fleetconf_sourced "${fo[@]}")
  mapfile -d '' -t fovals < <(FC_FILES="$FLEETCONF_DEFAULTS:$dir/fleet.conf" fleetconf_sourced "${fo[@]}")
  for i in "${!fo[@]}"; do
    printf '%s\0%s\0%s\0%s\0%s\0%s\0%s\0' "${fo[$i]}" file-only "${fovals[$i]}" \
      "$(fleetconf_set_here "$dir" "${fo[$i]}" && echo fleet || echo default)" "${defs[$i]}" 1 0
  done
}

fleetconf_sleep_valid() { [[ "$1" =~ ^(never|0|[1-9][0-9]{0,3}d|[1-9][0-9]{0,4}h)$ ]]; }

# fleetconf_show FLEET DIR [KEY] [--json]
fleetconf_show() {
  local fleet="$1" dir="$2" want="$3" json="$4" k v s ok w i found=0
  local -a f
  mapfile -d '' -t f < <(fleetconf_rows "$dir")
  if [ "$json" -eq 1 ]; then
    local -a hints=()
    for ((i = 0; i < ${#f[@]}; i += 7)); do
      if [ "${f[i+6]}" = 1 ]; then hints+=("$(fleetconf_hint "${f[i]}")"); else hints+=(""); fi
    done
    jq -n --arg fleet "$fleet" --arg file "$dir/fleet.conf" --arg want "$want" \
      --argjson hints "$(jq -n '$ARGS.positional' --args ${hints[@]+"${hints[@]}"})" '
      [$ARGS.positional as $a | range(0; $a | length; 7) as $i | $a[$i:$i+7]]
      | to_entries | map(.value as $r | {key: $r[0], group: $r[1], value: $r[2], source: $r[3],
          default: $r[4], valid: ($r[5] == "1"), writable: ($r[6] == "1"), hint: $hints[.key]})
      | map(select($want == "" or .key == $want))
      | {fleet: $fleet, file: $file,
         keys: map(select(.writable)), file_only: map(select(.writable | not) | del(.hint, .valid, .writable))}' \
      --args ${f[@]+"${f[@]}"}
    return 0
  fi
  [ -n "$want" ] || echo "fleet $fleet: $dir/fleet.conf (default = shipped, or the host's for sleep; set here = this fleet's override)"
  local fo_names=""
  for ((i = 0; i < ${#f[@]}; i += 7)); do
    k="${f[i]}"; v="${f[i+2]}"; s="${f[i+3]}"; ok="${f[i+5]}"; w="${f[i+6]}"
    [ -z "$want" ] || [ "$k" = "$want" ] || continue
    found=1
    if [ "$w" = 0 ] && [ -z "$want" ]; then fo_names="$fo_names $k"; continue; fi
    printf '  %-30s %-24s %s%s%s\n' "$k" "${v:-—}" "$([ "$s" = fleet ] && echo 'set here' || echo default)" \
      "$([ "$w" = 0 ] && echo ' · file-only: edit the file by hand')" \
      "$([ "$ok" = 0 ] && echo " · INVALID ($(fleetconf_hint "$k"))")"
  done
  [ -z "$fo_names" ] || echo "  file-only (shown, never written here):$fo_names"
  [ "$found" -eq 1 ] || return 1
}

# --- writing ------------------------------------------------------------------

# fleetconf_rewrite FILE — FILE with every FC_SET line (formatted, one per
# key) put in place of that key's first assignment, its later ones and every
# FC_UNSET key's dropped, and the keys not there yet appended. To stdout.
fleetconf_rewrite() {
  awk '
    BEGIN {
      n = split(ENVIRON["FC_SET"], a, "\n")
      for (i = 1; i <= n; i++) if (a[i] != "") { k = substr(a[i], 1, index(a[i], "=") - 1); line[k] = a[i]; order[++no] = k }
      m = split(ENVIRON["FC_UNSET"], u, " ")
      for (i = 1; i <= m; i++) if (u[i] != "") gone[u[i]] = 1
      HDR = "# Set from the console (crew config set, #1015): overrides of fleet.defaults.conf."
    }
    $0 == HDR { hdr = 1 }
    match($0, /^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=/) {
      s = substr($0, 1, RLENGTH - 1); sub(/^[[:space:]]*(export[[:space:]]+)?/, "", s)
      if (s in gone) next
      if (s in line) { if (!(s in done)) { print line[s]; done[s] = 1 }; next }
    }
    { print }
    END {
      for (i = 1; i <= no; i++) if (!(order[i] in done)) { if (!hdr) { print ""; print HDR; hdr = 1 }; print line[order[i]] }
    }' "$1"
}

# fleetconf_replace TARGET — stdin onto TARGET (a symlink's target), by a
# rename from beside it, keeping its mode.
fleetconf_replace() {
  local target tmp
  target="$(readlink -f "$1")" || return 1
  tmp="$(mktemp "$(dirname "$target")/.$(basename "$target").XXXXXX")" || return 1
  cat >"$tmp" || { rm -f "$tmp"; return 1; }
  chmod --reference="$target" "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$target" || { rm -f "$tmp"; return 1; }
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

# fleetconf_change FLEET DIR MODE DRY JSON ARGS… — MODE set (KEY=VALUE…) or
# unset (KEY…). Every argument is checked before anything is written; a dry
# run says what would change and writes nothing. rc 2 for a refused request.
fleetconf_change() {
  local fleet="$1" dir="$2" mode="$3" dry="$4" json="$5"; shift 5
  local arg k v roster box seen=" " fc_set="" fc_unset="" fc_sleep="" members
  local -a ks=() vs=()
  [ "$#" -gt 0 ] || { echo "config: nothing to $mode ($([ "$mode" = set ] && echo 'KEY=VALUE' || echo KEY) …)" >&2; return 2; }
  roster="$(fleetconf_roster "$dir")"
  members=" $(fleetconf_members "$roster" | tr '\n' ' ')"
  for arg in "$@"; do
    if [ "$mode" = set ]; then
      case "$arg" in *=*) ;; *) echo "config: '$arg' is not KEY=VALUE" >&2; return 2 ;; esac
      k="${arg%%=*}"; v="${arg#*=}"
    else
      k="$arg"; v=""
      case "$k" in *=*) echo "config: unset takes KEY, not KEY=VALUE ('$arg')" >&2; return 2 ;; esac
    fi
    case "$seen" in *" $k "*) echo "config: $k is named twice" >&2; return 2 ;; esac
    seen="$seen$k "
    case "$k" in
      "$FLEETCONF_SLEEP_PREFIX"*)
        box="${k#"$FLEETCONF_SLEEP_PREFIX"}"
        if ! [[ "$box" =~ ^[a-z][a-z0-9-]{0,62}$ && "$members" == *" $box "* ]]; then
          echo "config: $k: '$box' is not a member of fleet $fleet (its roster: $roster)" >&2; return 2
        fi
        if [ "$mode" = set ] && ! { fleetconf_safe "$v" && fleetconf_sleep_valid "$v"; }; then
          echo "config: $k: '$v' is not a value it takes ($(fleetconf_hint "$k"))" >&2; return 2
        fi ;;
      *)
        if ! fleetconf_known "$k"; then
          if fleetconf_file_only "$k"; then
            echo "config: $k is file-only (#1015): it is shown, never written from the console — edit $dir/fleet.conf by hand" >&2
          else
            echo "config: unknown key '$k' (writable: $(fleetconf_keys | paste -sd' ' -) and ${FLEETCONF_SLEEP_PREFIX}<member>)" >&2
          fi
          return 2
        fi
        if [ "$mode" = set ] && ! fleetconf_valid "$k" "$v"; then
          echo "config: $k: '$(printf '%s' "$v" | tr -c '[:print:]' '?' | cut -c1-80)' is not a value it takes ($(fleetconf_hint "$k"))" >&2; return 2
        fi ;;
    esac
    ks+=("$k"); vs+=("$v")
  done
  # Before and after, from the same reader `get` uses.
  local -a rows; local i j
  mapfile -d '' -t rows < <(fleetconf_rows "$dir")
  local -a was=() was_src=() now=() now_src=()
  for i in "${!ks[@]}"; do
    for ((j = 0; j < ${#rows[@]}; j += 7)); do
      [ "${rows[j]}" = "${ks[$i]}" ] || continue
      was+=("${rows[j+2]}"); was_src+=("${rows[j+3]}")
      if [ "$mode" = set ]; then now+=("${vs[$i]}"); now_src+=(fleet)
      else now+=("${rows[j+4]}"); now_src+=(default); fi
      break
    done
  done
  for i in "${!ks[@]}"; do
    case "${ks[$i]}" in
      "$FLEETCONF_SLEEP_PREFIX"*) fc_sleep="$fc_sleep${ks[$i]#"$FLEETCONF_SLEEP_PREFIX"} ${vs[$i]}"$'\n' ;;
      *) if [ "$mode" = set ]; then fc_set="$fc_set$(fleetconf_line "${ks[$i]}" "${vs[$i]}")"$'\n'
         else fc_unset="$fc_unset ${ks[$i]}"; fi ;;
    esac
  done
  local journal="$dir/.config-journal.log" lockfd actor ts
  actor="${CREW_ACTOR:-${SUDO_USER:-$(id -un)}}"
  if [ "$dry" -eq 0 ]; then
    exec {lockfd}>>"$dir/.config.lock" || { echo "config: cannot open $dir/.config.lock" >&2; return 1; }
    if ! flock -w "${CREW_CONFIG_LOCK_WAIT_S:-10}" "$lockfd"; then
      exec {lockfd}>&-
      echo "config: fleet $fleet: another change to its settings holds $dir/.config.lock — nothing written; try again" >&2
      return 1
    fi
    # The record is a precondition of the write, as the roster's is.
    if ! : >>"$journal" 2>/dev/null; then
      exec {lockfd}>&-
      echo "config: refused, nothing written: the journal $journal cannot be appended to" >&2; return 1
    fi
    if [ -n "$fc_set$fc_unset" ]; then
      FC_SET="$fc_set" FC_UNSET="$fc_unset" fleetconf_rewrite "$dir/fleet.conf" | fleetconf_replace "$dir/fleet.conf" ||
        { exec {lockfd}>&-; echo "config: could not write $dir/fleet.conf — nothing changed" >&2; return 1; }
    fi
    if [ -n "$fc_sleep" ]; then
      FC_SLEEP="$fc_sleep" fleetconf_roster_sleep "$roster" | fleetconf_replace "$roster" ||
        { exec {lockfd}>&-; echo "config: could not write $roster$([ -n "$fc_set$fc_unset" ] && echo " (fleet.conf WAS written)")" >&2; return 1; }
    fi
    ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    for i in "${!ks[@]}"; do
      printf '%s config %s actor=%s fleet=%s %s before=%s(%s) after=%s(%s)\n' "$ts" "$mode" "$actor" "$fleet" "${ks[$i]}" \
        "$(printf '%s' "${was[$i]}" | tr -c '[:print:]' '?' | cut -c1-200)" "${was_src[$i]}" "${now[$i]}" "${now_src[$i]}" >>"$journal"
    done
    exec {lockfd}>&-
    { mkdir -p "$HOST_STATE_DIR" && host_job_log "config $mode fleet=$fleet ${ks[*]} by $actor"; } 2>/dev/null || true
  fi
  if [ "$json" -eq 1 ]; then
    local -a flat=()
    for i in "${!ks[@]}"; do flat+=("${ks[$i]}" "${was[$i]}" "${was_src[$i]}" "${now[$i]}" "${now_src[$i]}"); done
    jq -n --arg fleet "$fleet" --arg file "$dir/fleet.conf" --argjson dry "$([ "$dry" -eq 1 ] && echo true || echo false)" '
      {ok: true, fleet: $fleet, file: $file, dry_run: $dry,
       changes: [$ARGS.positional as $a | range(0; $a | length; 5) as $i
                 | {key: $a[$i], before: $a[$i+1], before_source: $a[$i+2], after: $a[$i+3], after_source: $a[$i+4]}]}' \
      --args "${flat[@]}"
    return 0
  fi
  echo "config $fleet:$([ "$dry" -eq 1 ] && echo ' dry run, nothing written')"
  for i in "${!ks[@]}"; do
    printf '  %s: %s (%s) -> %s (%s)\n' "${ks[$i]}" "${was[$i]:-—}" "$([ "${was_src[$i]}" = fleet ] && echo 'set here' || echo default)" \
      "${now[$i]:-—}" "$([ "${now_src[$i]}" = fleet ] && echo 'set here' || echo default)"
  done
  [ "$dry" -eq 1 ] || echo "  a member reads it at its next wake; the host tick at its next pass"
}
