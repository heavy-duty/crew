# shellcheck shell=bash
# shared/lib/host/policy.sh — the host's policy (#935, #936, #938): one file
# for the whole host, whatever fleets it carries.
#
# Sourced by cli/crew. Host-side only: nothing here runs inside a box.
#
# WHERE. `host.conf` in the service's data dir ($CREW_DATA_DIR/host.conf), the
# directory the account owns, so the floor can write it as well as the CLI.
# Without the service (the suites, a fixture) it sits beside the host state.
# CREW_HOST_CONF names it outright: the suites' knob.
#
# READ, NEVER SOURCED. Every value is validated where it is read: a file
# someone edited by hand with a typo reads as the default for that key and is
# said, never executed. Unknown keys are kept on a set and refused on input.
#
# WHAT IT HOLDS. The resources a host gives its boxes, and how its scheduler
# shares them out:
#
#   HOST_MEMORY_RESERVE       2GiB   the host's own, never given to a box
#   HOST_MEMORY_RESERVE_PCT   10     plus this share of the host's memory
#   HOST_CPU_RATIO_PCT        200    CPUs may be shared in time up to this
#   HOST_DISK_RESERVE         20GiB  kept free on the storage pool
#   HOST_MAX_RUNNING          (none) an optional ceiling on awake boxes
#   HOST_SHARES               (none) "<fleet>=<weight> …", 1 each by default
#   HOST_AGING_TICKS          6      held ticks per priority step gained
#   HOST_MIN_STAY_TICKS       2      a started box is not stopped for room sooner
#   HOST_LIMITED_RETRY_S      3600   a LIMITED login with no known reset is tried this often
#   PLANNER_AUTONOMY             propose  the planner proposes (propose) or acts (direct)
#   PLANNER_PLAN_HOUR            06     the planner's daily planning pass, host time
#   TRUSTED_MINTERS           (none) logins every fleet's triage treats as its own
#   MECHANIC_AUTONOMY         propose  the mechanic's remedies wait for approval (propose)
#                                     or the host runs ring-1 actions at once (ring1)
#   FLEET_DAILY_TOKENS        (none) "<fleet>=<tokens> …": a fleet past it in 24 h has
#                                     its candidates held, but attention (off by default)
#   DISK_WARN_PCT             75     the storage pool's warn mark: snapshots past
#                                     each member's `armed` are pruned (#993 D9)
#   DISK_CRITICAL_PCT         90     its critical mark: nothing admitted, no
#                                     snapshot cut, the operator told (#993 D9)
#   DISK_TRIM_HOURS           24     running guests are trimmed this often; 0 is off
#   DEEP_SLEEP_AFTER          7d     a member idle this long is deep-slept: drained,
#                                     its disk back to `armed` (#993 D8); 0 is off,
#                                     warn-ahead sleeps included. A roster line's
#                                     sleep=<n>d|<n>h|0|never overrides
#   DEEP_SLEEP_WARN_AFTER     24h    past the warn mark, members idle this long are
#                                     deep-slept ahead of their own threshold, the
#                                     longest idle first (never one it is off for);
#                                     0 turns warn-ahead sleeps off
#   DEEP_SLEEP_PER_PASS       2      at most this many members deep-slept per host pass
#   DEEP_SLEEP_WAKES_PER_PASS 1      at most this many sleepers woken per host pass,
#                                     so a fleet waking at once is spread out
#   DEEP_SLEEP_RETRY_AFTER    24h    a member whose deep sleep failed (its trees
#                                     could not be preserved, its drain failed) is
#                                     not tried again for this long; 0 is every pass
#   ALERT_WEBHOOK_HOSTS       (none) the hosts a webhook alert may post to, comma-
#                                     separated: the host admin's list, never a
#                                     fleet's (#1015); none means no webhook
#   HOST_ALERT_NOTIFIER       off    the host's own alerts (findings no fleet owns,
#                                     and a fleet's with none of its own): off,
#                                     ntfy or webhook (alert-notify.sh)
#   HOST_ALERT_DEST           (none) its ntfy topic, or an https URL on a host in
#                                     ALERT_WEBHOOK_HOSTS (checked at every read:
#                                     a host taken off the list gets nothing);
#                                     shown and logged redacted

# The keys the floor may not set (#1015): the alert allow-list and the host's
# own alert destination are the host admin's, on the host — `crew policy set`
# refuses them when the floor runs it (CREW_POLICY_ORIGIN=floor).
POLICY_HOST_ONLY="ALERT_WEBHOOK_HOSTS HOST_ALERT_NOTIFIER HOST_ALERT_DEST"
# Only policy_set names the host list it is writing; never the environment.
unset POLICY_PENDING_HOSTS
POLICY_KEYS="HOST_MEMORY_RESERVE HOST_MEMORY_RESERVE_PCT HOST_CPU_RATIO_PCT HOST_DISK_RESERVE HOST_MAX_RUNNING HOST_SHARES HOST_AGING_TICKS HOST_MIN_STAY_TICKS HOST_LIMITED_RETRY_S PLANNER_AUTONOMY PLANNER_PLAN_HOUR TRUSTED_MINTERS MECHANIC_AUTONOMY FLEET_DAILY_TOKENS DISK_WARN_PCT DISK_CRITICAL_PCT DISK_TRIM_HOURS DEEP_SLEEP_AFTER DEEP_SLEEP_WARN_AFTER DEEP_SLEEP_PER_PASS DEEP_SLEEP_WAKES_PER_PASS DEEP_SLEEP_RETRY_AFTER ALERT_WEBHOOK_HOSTS HOST_ALERT_NOTIFIER HOST_ALERT_DEST"

policy_file() {
  if [ -n "${CREW_HOST_CONF:-}" ]; then printf '%s\n' "$CREW_HOST_CONF"
  elif [ "${SERVICE_ON:-0}" -eq 1 ]; then printf '%s/host.conf\n' "$CREW_DATA_DIR"
  else printf '%s/host.conf\n' "$HOST_STATE_DIR"; fi
}

policy_default() {
  case "$1" in
    HOST_MEMORY_RESERVE) echo 2GiB ;;
    HOST_MEMORY_RESERVE_PCT) echo 10 ;;
    HOST_CPU_RATIO_PCT) echo 200 ;;
    HOST_DISK_RESERVE) echo 20GiB ;;
    HOST_AGING_TICKS) echo 6 ;;
    HOST_MIN_STAY_TICKS) echo 2 ;;
    HOST_LIMITED_RETRY_S) echo 3600 ;;
    PLANNER_AUTONOMY) echo propose ;;
    MECHANIC_AUTONOMY) echo propose ;;
    PLANNER_PLAN_HOUR) echo 06 ;;
    DISK_WARN_PCT) echo 75 ;;
    DISK_CRITICAL_PCT) echo 90 ;;
    DISK_TRIM_HOURS) echo 24 ;;
    DEEP_SLEEP_AFTER) echo 7d ;;
    DEEP_SLEEP_WARN_AFTER) echo 24h ;;
    DEEP_SLEEP_PER_PASS) echo 2 ;;
    DEEP_SLEEP_WAKES_PER_PASS) echo 1 ;;
    DEEP_SLEEP_RETRY_AFTER) echo 24h ;;
    HOST_ALERT_NOTIFIER) echo off ;;
    *) echo "" ;;
  esac
}

policy_known() { case " $POLICY_KEYS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# policy_valid KEY VALUE — 0 when VALUE is one KEY takes. Empty is valid for
# the keys whose default is none (and means "none").
policy_valid() {
  local k="$1" v="$2" pair
  case "$k" in
    HOST_MEMORY_RESERVE|HOST_DISK_RESERVE) [[ "$v" =~ ^[0-9]{1,7}(MiB|GiB|TiB)$ ]] ;;
    HOST_MEMORY_RESERVE_PCT) [[ "$v" =~ ^[0-9]{1,2}$ ]] ;;
    HOST_CPU_RATIO_PCT) [[ "$v" =~ ^[1-9][0-9]{1,3}$ ]] && [ "$v" -ge 50 ] && [ "$v" -le 1000 ] ;;
    HOST_MAX_RUNNING) [ -z "$v" ] || [[ "$v" =~ ^[1-9][0-9]{0,3}$ ]] ;;
    HOST_AGING_TICKS|HOST_MIN_STAY_TICKS) [[ "$v" =~ ^[0-9]{1,4}$ ]] ;;
    HOST_LIMITED_RETRY_S) [[ "$v" =~ ^[1-9][0-9]{2,6}$ ]] ;;
    PLANNER_AUTONOMY) [ "$v" = propose ] || [ "$v" = direct ] ;;
    MECHANIC_AUTONOMY) [ "$v" = propose ] || [ "$v" = ring1 ] ;;
    FLEET_DAILY_TOKENS)
      [ -n "$v" ] || return 0
      for pair in $v; do
        [[ "$pair" =~ ^[a-z0-9][a-z0-9-]{0,39}=[1-9][0-9]{0,11}$ ]] || return 1
      done ;;
    PLANNER_PLAN_HOUR) [[ "$v" =~ ^([01][0-9]|2[0-3])$ ]] ;;
    DISK_WARN_PCT|DISK_CRITICAL_PCT) [[ "$v" =~ ^[1-9][0-9]?$ ]] ;;
    DISK_TRIM_HOURS) [[ "$v" =~ ^[0-9]{1,4}$ ]] ;;
    DEEP_SLEEP_AFTER|DEEP_SLEEP_WARN_AFTER|DEEP_SLEEP_RETRY_AFTER) [[ "$v" =~ ^(0|[1-9][0-9]{0,3}[dh])$ ]] ;;
    DEEP_SLEEP_PER_PASS) [[ "$v" =~ ^[0-9]{1,2}$ ]] ;;
    DEEP_SLEEP_WAKES_PER_PASS) [[ "$v" =~ ^[1-9][0-9]?$ ]] ;;
    TRUSTED_MINTERS) [ -z "$v" ] || [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}(\[bot\])?(,[A-Za-z0-9][A-Za-z0-9-]{0,38}(\[bot\])?)*$ ]] ;;
    HOST_SHARES)
      [ -n "$v" ] || return 0
      for pair in $v; do
        [[ "$pair" =~ ^[a-z0-9][a-z0-9-]{0,39}=[1-9][0-9]{0,2}$ ]] || return 1
      done ;;
    ALERT_WEBHOOK_HOSTS) [ -z "$v" ] || [[ "$v" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}(,([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63})*$ ]] ;;
    HOST_ALERT_NOTIFIER) [ "$v" = off ] || [ "$v" = ntfy ] || [ "$v" = webhook ] ;;
    HOST_ALERT_DEST)
      [ -z "$v" ] || alert_dest_valid ntfy "$v" ||
        { alert_dest_valid webhook "$v" && policy_webhook_listed "$(alert_dest_host "$v")"; } ;;
    *) return 1 ;;
  esac
}

# policy_webhook_listed HOST — 0 when HOST is on ALERT_WEBHOOK_HOSTS: the one
# a `crew policy set` is writing in the same call (POLICY_PENDING_HOSTS), else
# the file's.
policy_webhook_listed() {
  local list
  if [ "${POLICY_PENDING_HOSTS+x}" = x ]; then list="$POLICY_PENDING_HOSTS"; else list="$(policy_value ALERT_WEBHOOK_HOSTS)"; fi
  case ",$list," in *",$1,"*) return 0 ;; *) return 1 ;; esac
}

# policy_redact KEY VALUE — VALUE as it may be shown or logged: the host's
# alert destination is a secret (an ntfy topic is read by whoever knows it, a
# webhook's path is its token), so a topic shows its first three characters;
# every URL, in any key, its scheme and host alone (alert_redact_urls, the
# one crew config uses: no user, port, path, query or fragment).
policy_redact() {
  case "$1:$2" in
    HOST_ALERT_DEST:) printf '\n' ;;
    *://*) alert_redact_urls "$2" ;;
    HOST_ALERT_DEST:*) printf '%s***\n' "${2:0:3}" ;;
    *) printf '%s\n' "$2" ;;
  esac
}

# policy_redact_pairs KEY=VALUE… — the pairs as one line, each redacted.
policy_redact_pairs() {
  local pair out=""
  for pair in "$@"; do
    case "$pair" in *=*) out="$out${out:+ }${pair%%=*}=$(policy_redact "${pair%%=*}" "${pair#*=}")" ;; *) out="$out${out:+ }$pair" ;; esac
  done
  printf '%s\n' "$out"
}

# policy_raw KEY — the file's value for KEY (the last line wins), or nothing,
# and 1 when the file does not set it.
policy_raw() {
  local f
  f="$(policy_file)"
  [ -f "$f" ] || return 1
  grep -qE "^[[:space:]]*$1=" "$f" 2>/dev/null || return 1
  sed -n "s/^[[:space:]]*$1=//p" "$f" | tail -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

# policy_value KEY — what the host runs on: the file's value when it is a
# valid one, else the default.
policy_value() {
  local v
  if v="$(policy_raw "$1")" && policy_valid "$1" "$v"; then printf '%s\n' "$v"; return 0; fi
  policy_default "$1"
}

# policy_source KEY — file | default | invalid (a value the file sets that is
# not one the key takes: read as the default, and said).
policy_source() {
  local v
  if v="$(policy_raw "$1")"; then
    if policy_valid "$1" "$v"; then echo file; else echo invalid; fi
  else echo default; fi
}

# policy_set KEY=VALUE… — validate every pair first, then write them all;
# comments and other lines are kept, a key already set is rewritten in place.
policy_set() {
  local pair k v f tmp
  [ "$#" -gt 0 ] || { echo "policy: nothing to set (KEY=VALUE …)" >&2; return 2; }
  # A webhook destination is checked against the host list this same call
  # writes, when it writes one.
  local POLICY_PENDING_HOSTS
  unset POLICY_PENDING_HOSTS
  for pair in "$@"; do
    case "$pair" in ALERT_WEBHOOK_HOSTS=*) POLICY_PENDING_HOSTS="${pair#*=}" ;; esac
  done
  for pair in "$@"; do
    case "$pair" in *=*) ;; *) echo "policy: '$pair' is not KEY=VALUE" >&2; return 2 ;; esac
    k="${pair%%=*}"; v="${pair#*=}"
    policy_known "$k" || { echo "policy: unknown key '$k' (known: $POLICY_KEYS)" >&2; return 2; }
    if [ "${CREW_POLICY_ORIGIN:-}" = floor ] && [[ " $POLICY_HOST_ONLY " == *" $k "* ]]; then
      echo "policy: $k is set on the host only (crew policy set $k=… there), never from the floor" >&2; return 2
    fi
    policy_valid "$k" "$v" || { echo "policy: '$(policy_redact "$k" "$v")' is not a value $k takes ($(policy_hint "$k"))" >&2; return 2; }
  done
  f="$(policy_file)"
  mkdir -p "$(dirname "$f")" || return 1
  [ -f "$f" ] || printf '# crew host policy (#935): crew policy set KEY=VALUE, or the floor'"'"'s Host → Policy.\n' >"$f" || return 1
  for pair in "$@"; do
    k="${pair%%=*}"; v="${pair#*=}"
    tmp="$(mktemp "$(dirname "$f")/.host.conf.XXXXXX")" || return 1
    awk -v k="$k" -v v="$v" '
      BEGIN { line = k "=\"" v "\"" }
      $0 ~ "^[[:space:]]*" k "=" { if (!done) { print line; done = 1 }; next }
      { print }
      END { if (!done) print line }' "$f" >"$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
  done
  return 0
}

policy_hint() {
  case "$1" in
    HOST_MEMORY_RESERVE|HOST_DISK_RESERVE) echo "an amount like 2GiB" ;;
    HOST_MEMORY_RESERVE_PCT) echo "0 to 99" ;;
    HOST_CPU_RATIO_PCT) echo "50 to 1000, percent of the host's CPUs" ;;
    HOST_MAX_RUNNING) echo "empty, or a whole number" ;;
    HOST_AGING_TICKS|HOST_MIN_STAY_TICKS) echo "a whole number of ticks" ;;
    HOST_LIMITED_RETRY_S) echo "seconds, 100 or more" ;;
    PLANNER_AUTONOMY) echo "propose or direct" ;;
    MECHANIC_AUTONOMY) echo "propose or ring1" ;;
    FLEET_DAILY_TOKENS) echo "'<fleet>=<tokens> …', empty for none" ;;
    PLANNER_PLAN_HOUR) echo "00 to 23" ;;
    DISK_WARN_PCT|DISK_CRITICAL_PCT) echo "1 to 99, percent of the storage pool used" ;;
    DISK_TRIM_HOURS) echo "a whole number of hours, 0 for off" ;;
    DEEP_SLEEP_AFTER|DEEP_SLEEP_WARN_AFTER) echo "days or hours like 7d or 36h, 0 for off" ;;
    DEEP_SLEEP_RETRY_AFTER) echo "days or hours like 24h or 2d, 0 for every pass" ;;
    DEEP_SLEEP_PER_PASS) echo "0 to 99 members a pass, 0 for none" ;;
    DEEP_SLEEP_WAKES_PER_PASS) echo "1 to 99 sleepers a pass" ;;
    TRUSTED_MINTERS) echo "GitHub logins, comma-separated" ;;
    HOST_SHARES) echo "'<fleet>=<weight> …', weights 1 to 999" ;;
    ALERT_WEBHOOK_HOSTS) echo "host names, comma-separated (a webhook alert may post only to these)" ;;
    HOST_ALERT_NOTIFIER) echo "off, ntfy or webhook" ;;
    HOST_ALERT_DEST) echo "an ntfy topic, or an https URL on a host in ALERT_WEBHOOK_HOSTS" ;;
  esac
}

# --- what the policy yields --------------------------------------------------

# policy_memory_budget — bytes the host gives its awake boxes: its memory less
# the reserve and the reserve's share.
policy_memory_budget() {
  local total reserve pct r
  total="$(host_mem_bytes total)"; case "$total" in ''|*[!0-9]*) total=0 ;; esac
  reserve="$(size_bytes "$(policy_value HOST_MEMORY_RESERVE)" 2>/dev/null || echo 0)"
  pct="$(policy_value HOST_MEMORY_RESERVE_PCT)"
  r=$((total - reserve - total * pct / 100))
  [ "$r" -gt 0 ] || r=0
  echo "$r"
}

# policy_cpu_budget — CPUs the host shares out in time: its CPUs × the ratio.
policy_cpu_budget() {
  local cpus
  cpus="$(host_cpus)"; case "$cpus" in ''|*[!0-9]*) cpus=0 ;; esac
  echo $((cpus * $(policy_value HOST_CPU_RATIO_PCT) / 100))
}

# policy_share FLEET — the fleet's weight (1 when HOST_SHARES does not name it).
policy_share() {
  local pair
  for pair in $(policy_value HOST_SHARES); do
    [ "${pair%%=*}" != "$1" ] || { echo "${pair#*=}"; return 0; }
  done
  echo 1
}

# policy_show [--json] — every key, its value, where it came from, and what
# the host's budget comes to.
policy_show() {
  local k v src json=0 mb cb
  [ "${1:-}" != --json ] || json=1
  mb="$(policy_memory_budget)"; cb="$(policy_cpu_budget)"
  if [ "$json" -eq 1 ]; then
    local rows=""
    for k in $POLICY_KEYS; do
      v="$(policy_redact "$k" "$(policy_value "$k")")"; src="$(policy_source "$k")"
      rows="$rows$(jq -cn --arg k "$k" --arg v "$v" --arg s "$src" --arg raw "$(policy_redact "$k" "$(policy_raw "$k" 2>/dev/null)")" --arg h "$(policy_hint "$k")" \
        '{key:$k, value:$v, source:$s, hint:$h} + (if $s == "invalid" then {written:$raw} else {} end)')"$'\n'
    done
    # The last host pass's decisions ride along (#936): the floor's Host tab
    # reads policy and queue in one call. null before the first tick.
    local last
    last="$(sched_dir 2>/dev/null)/last.json"
    jq -s --arg f "$(policy_file)" --argjson mb "$mb" --argjson cb "$cb" \
      --argjson mt "$(host_mem_bytes total || echo 0)" --argjson cpus "$(host_cpus || echo 0)" \
      --slurpfile q <(cat "$last" 2>/dev/null) \
      --arg sd "$(sched_dir 2>/dev/null)" \
      '{file:$f, keys:., budget:{memory_bytes:$mb, cpus:$cb, host_memory_bytes:$mt, host_cpus:$cpus}, sched_dir:$sd, sched:($q[0] // null)}' <<<"$rows"
    return 0
  fi
  echo "host policy: $(policy_file)$([ -f "$(policy_file)" ] || echo ' (not written yet: every value is its default)')"
  for k in $POLICY_KEYS; do
    v="$(policy_redact "$k" "$(policy_value "$k")")"; src="$(policy_source "$k")"
    case "$src" in
      invalid) printf '  %-24s %-14s INVALID in the file (%s) — read as the default; %s\n' "$k" "${v:-—}" "$(policy_redact "$k" "$(policy_raw "$k")")" "$(policy_hint "$k")" ;;
      *) printf '  %-24s %-14s %s\n' "$k" "${v:-—}" "$src" ;;
    esac
  done
  echo "budget: memory $(size_human "$mb") for awake boxes (of $(size_human "$(host_mem_bytes total)")) · cpu $cb (of $(host_cpus))"
}

# policy_daily_tokens FLEET — the fleet's daily token ceiling, or nothing.
policy_daily_tokens() {
  local pair
  for pair in $(policy_value FLEET_DAILY_TOKENS); do
    [ "${pair%%=*}" != "$1" ] || { echo "${pair#*=}"; return 0; }
  done
}
