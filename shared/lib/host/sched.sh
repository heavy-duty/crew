# shellcheck shell=bash
# shared/lib/host/sched.sh — the host's scheduler (#935, #936): who is awake.
#
# Sourced by cli/crew. Host-side only.
#
# THE TICK IN TWO PASSES. Each fleet's pass (tick_run) reads its boards and
# decides every member as before — wakes a running box, stops an idle one,
# holds what the operator holds — but a STOPPED member with a reason is no
# longer started there: it is written down as a CANDIDATE. Then one HOST pass
# (sched_host_pass) ranks every fleet's candidates together and admits them in
# that order while the host's budget holds. A fleet that sorts first no longer
# fills the host before a later one is read (#934).
#
# THE BUDGET is memory first (policy.sh): the memory limits of every awake box
# — running or frozen, every fleet — plus the candidate's must fit what the
# policy gives boxes. A box counts at the larger of what it carries and what
# its line asks, so a pending resize is counted before it lands. CPUs are
# shared in time up to the policy's ratio. FLEET_MAX_RUNNING stays a per-fleet
# ceiling and HOST_MAX_RUNNING an optional host one.
#
# THE RANKING (#936), in order: the CLASS of the reason (0 a person waits —
# attention; 1 finishing started work — wait, pr, review, release, and the
# planner's reasons; 2 new work — ready, triage; 3 the coarse board sweep), the
# PRIORITY of the item behind it (`priority:p0`…`p3`, p2 when unlabelled,
# lifted one step per HOST_AGING_TICKS held), the fleet's SHARE (the fleet
# furthest under its weight of the budget first), how long it has WAITED,
# then roster and fleet order.
#
# MAKING ROOM (#936). When the best candidate does not fit, idle awake boxes
# ranked clearly below it — a class lower, or two priority steps — are
# drained and stopped, lowest first, until it does. Never one in a session,
# never the planner's, never one started in the last HOST_MIN_STAY_TICKS ticks,
# never one the operator started by hand. The same, without a candidate, when
# the host is over its budget (an operator's Start past it, #935 D4).
#
# THE DISK (#993) comes before all of it: the host pass opens with the disk
# guard (disk.sh), and a pool past its critical mark holds every candidate,
# chairs too, and makes no room for any.
#
# THE PLANNER (#938) is the reserved fleet `planner`: admitted first, never stopped
# for room, its memory taken off the budget before the fleets'.
#
# Everything the host pass decided lands in $HOST_STATE_DIR/sched/last.json,
# which the floor's Host tab reads as the queue.

# shellcheck disable=SC2034  # read by cli/crew (is_planner_fleet, tick_run)
SCHED_PLANNER_FLEET=planner
# The host's chairs (#938, #941, #942): reserved, host-level fleets of one
# member each — the planner, the sentinel, the mechanic. Not project fleets:
# no share, no fleet cap, admitted first, never stopped for room or idleness.
SCHED_CHAIRS="planner sentinel mechanic"
sched_is_chair() { case " $SCHED_CHAIRS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

sched_dir() { printf '%s/sched\n' "$HOST_STATE_DIR"; }

# sched_reason_class KIND — the class of one reason kind.
sched_reason_class() {
  case "$1" in
    attention) echo 0 ;;
    wait|pr|review|release|escalation|log|plan|finding|remedy) echo 1 ;;
    ready|triage) echo 2 ;;
    board) echo 3 ;;
    *) echo 2 ;;
  esac
}

# sched_why_class WHY — the best (lowest) class among a why token's reasons.
sched_why_class() {
  local r c best=3 IFS=,
  for r in $1; do
    c="$(sched_reason_class "${r%%#*}")"
    [ "$c" -ge "$best" ] || best="$c"
  done
  echo "$best"
}

# sched_prio_of_labels CSV — 0..3 from the best `priority:pN` label, or nothing.
sched_prio_of_labels() {
  local l best="" n IFS=, pre="${LABEL_PRIORITY_PREFIX:-priority:}"
  for l in $1; do
    case "$l" in "${pre}p"[0-3]) n="${l#"${pre}p"}"; { [ -z "$best" ] || [ "$n" -lt "$best" ]; } && best="$n" ;; esac
  done
  printf '%s' "$best"
}

# sched_item_prio ROWS KIND NUM — the priority of the item a reason names, from
# the board rows of its repository: an issue's own label; a PR's own label,
# else the label of the issue it closes; nothing known reads 2.
sched_item_prio() {
  local rows="$1" kind="$2" num="$3" labels closing p
  case "$kind" in
    ready|triage|attention|escalation)
      labels="$(awk -v n="$num" '$1 == "I" && $2 == n { print $4; exit }' <<<"$rows")"
      p="$(sched_prio_of_labels "$labels")" ;;
    pr|review|wait)
      read -r labels closing < <(awk -v n="$num" '$1 == "P" && $2 == n { print ($9 == "" ? "-" : $9), ($10 == "" ? "-" : $10); exit }' <<<"$rows")
      p="$(sched_prio_of_labels "${labels:--}")"
      if [ -z "$p" ] && [ -n "${closing:-}" ] && [ "$closing" != - ]; then
        p="$(sched_prio_of_labels "$(awk -v n="$closing" '$1 == "I" && $2 == n { print $4; exit }' <<<"$rows")")"
      fi ;;
  esac
  printf '%s\n' "${p:-2}"
}

# --- the awake set ----------------------------------------------------------

# sched_fleets — "id<TAB>dir" for every fleet this host pass weighs: the index's
# fleets, or the one configured when there is no index (a fixture).
sched_fleets() {
  local out
  out="$(fleet_dirs)"
  if [ -n "$out" ]; then printf '%s\n' "$out"
  else printf '%s\t%s\n' "${FLEET_ID:-default}" "$CONFIG_DIR"; fi
}

# sched_want_in DIR BOX — "cpu mem_bytes" BOX's line asks in fleet DIR (its
# size= token, else its roles' defaults), or nothing.
sched_want_in() {
  local dir="$1" box="$2" role token spec c m _d
  role="$(awk -v b="$box" '!/^[[:space:]]*(#|$)/ && $1 == b { print $3; exit }' "$dir/fleet.roster" 2>/dev/null)"
  [ -n "$role" ] || return 1
  token="$(roster_size_of "$dir/fleet.roster" "$box")"
  if [ -n "$token" ]; then spec="$(size_resolve "$token" 2>/dev/null)"
  else spec="$(size_role_default "$ROLES_DIR" "$role" 2>/dev/null)"; fi
  read -r c m _d <<<"$spec"
  [ -n "${c:-}" ] && [ -n "${m:-}" ] || return 1
  printf '%s %s\n' "$c" "$(size_bytes "$m" 2>/dev/null || echo 0)"
}

# sched_weight DIR BOX STATE — "cpu mem_bytes" a box counts at: the larger of
# what it carries (read only for an awake box) and what its line asks.
sched_weight() {
  local dir="$1" box="$2" st="$3" wc=0 wm=0 cc cm _cd
  read -r wc wm <<<"$(sched_want_in "$dir" "$box" || echo "0 0")"
  if [ "$st" = running ] || [ "$st" = frozen ]; then
    IFS=$'\t' read -r cc cm _cd <<<"$(box_size_fields "$box")"
    [[ "${cc:-}" =~ ^[0-9]+$ ]] && [ "$cc" -gt "${wc:-0}" ] && wc="$cc"
    cm="$(size_bytes "${cm:-?}" 2>/dev/null || echo 0)"
    [ "$cm" -gt "${wm:-0}" ] && wm="$cm"
  fi
  printf '%s %s\n' "${wc:-0}" "${wm:-0}"
}

# sched_awake_note BOX FLEET CLASS PRIO WHY — what keeps BOX awake, for the
# rank it is weighed at when room is made. Written when the tick starts or
# wakes it; a box with no note (started by hand) is never stopped for room.
sched_awake_note() {
  mkdir -p "$(sched_dir)/awake" 2>/dev/null || return 0
  local f started
  f="$(sched_dir)/awake/$1"
  started="$(awk '{print $1; exit}' "$f" 2>/dev/null)"
  [ "${6:-}" = restart ] || [ -z "$started" ] && started="$(date +%s)"
  printf '%s %s %s %s %s\n' "$started" "$2" "$3" "$4" "$5" >"$f"
}
sched_awake_drop() { rm -f "$(sched_dir)/awake/$1" 2>/dev/null || true; }

# sched_awake — one line per awake box on the host:
#   box fleet dir cpu mem_bytes class prio started noted(0|1)
sched_awake() {
  local id dir name st cpu mem note started class prio
  while IFS=$'\t' read -r id dir; do
    [ -n "$dir" ] || continue
    while read -r name; do
      [ -n "$name" ] || continue
      st="$(box_state "$name")"
      case "$st" in running|frozen) ;; *) continue ;; esac
      read -r cpu mem <<<"$(sched_weight "$dir" "$name" "$st")"
      note="$(sched_dir)/awake/$name"
      if [ -f "$note" ] && read -r started _fl class prio _ <"$note"; then
        printf '%s %s %s %s %s %s %s %s 1\n' "$name" "$id" "$dir" "$cpu" "$mem" "$class" "$prio" "$started"
      else
        printf '%s %s %s %s %s 0 0 0 0\n' "$name" "$id" "$dir" "$cpu" "$mem"
      fi
    done <<<"$(roster_names_in "$dir")"
  done < <(sched_fleets)
}

# --- candidates -------------------------------------------------------------
#
# A run directory holds one host pass's candidates: `candidates`, one TSV line
# each, and `payload/<box>`, what the admission needs to finish the wake the
# fleet pass decided (the board digests to record, the woken lines).
#
#   fleet dir box class prio order cpu mem fleet_cap fleet_running why

sched_run_new() {
  local d
  mkdir -p "$(sched_dir)" || return 1
  d="$(mktemp -d "$(sched_dir)/run.XXXXXX")" || return 1
  mkdir -p "$d/payload"
  printf '%s\n' "$d"
}

# sched_held_count BOX [bump|clear] — how many host passes BOX has waited.
sched_held_count() {
  local f n
  f="$(sched_dir)/held/$1"
  case "${2:-}" in
    clear) rm -f "$f"; echo 0; return 0 ;;
    bump) mkdir -p "$(sched_dir)/held"; n="$(cat "$f" 2>/dev/null || echo 0)"; case "$n" in ''|*[!0-9]*) n=0 ;; esac
          n=$((n + 1)); echo "$n" >"$f"; echo "$n"; return 0 ;;
  esac
  n="$(cat "$f" 2>/dev/null || echo 0)"; case "$n" in ''|*[!0-9]*) n=0 ;; esac; echo "$n"
}

# --- the host pass ------------------------------------------------------------

# sched_host_pass RUN DRY — rank RUN's candidates across the host and admit
# them while the budget holds; make room where it pays. Prints one line per
# decision and, last, `host: …` with the counts. Sets SCHED_STARTED and
# SCHED_HELD for a caller that folds them into its own summary.
sched_host_pass() {
  local run="$1" dry="$2" budget cpub cap aging stay retry total_share=0
  local -a C=() A=()
  local line i best key bkey f
  SCHED_STARTED=0; SCHED_HELD=0; SCHED_EVICTED=0; SCHED_RUN_DIR="$run"
  budget="$(policy_memory_budget)"; cpub="$(policy_cpu_budget)"
  cap="$(policy_value HOST_MAX_RUNNING)"
  aging="$(policy_value HOST_AGING_TICKS)"; stay="$(policy_value HOST_MIN_STAY_TICKS)"
  retry="$(policy_value HOST_LIMITED_RETRY_S)"
  [ -n "$cap" ] || cap="$(sched_legacy_host_cap "$run")"
  [ -f "$run/candidates" ] && mapfile -t C <"$run/candidates"
  mapfile -t A < <(sched_awake)
  # Totals, per fleet and for the host, of what is awake.
  local -A FMEM=() FRUN=() FSHARE=()
  local amem=0 acpu=0 arun=0 lmem=0 b fl d cpu mem cls pr st nt
  for line in "${A[@]}"; do
    read -r b fl d cpu mem cls pr st nt <<<"$line"
    amem=$((amem + mem)); acpu=$((acpu + cpu)); arun=$((arun + 1))
    FMEM[$fl]=$(( ${FMEM[$fl]:-0} + mem )); FRUN[$fl]=$(( ${FRUN[$fl]:-0} + 1 ))
    ! sched_is_chair "$fl" || lmem=$((lmem + mem))
  done
  while IFS=$'\t' read -r fl _d; do
    [ -n "$fl" ] || continue
    FSHARE[$fl]="$(policy_share "$fl")"; total_share=$((total_share + FSHARE[$fl]))
  done < <(sched_fleets)
  [ "$total_share" -gt 0 ] || total_share=1
  # The fleets' daily token ceilings (#944), off unless host.conf names one:
  # each fleet's last 24 h, read once for the pass.
  local -A FTOK=()
  if [ -n "$(policy_value FLEET_DAILY_TOKENS)" ]; then
    while IFS=$'\t' read -r fl line; do [ -n "$fl" ] && FTOK[$fl]="$line"; done < <(sched_fleet_tokens_24h)
  fi
  local decisions="$run/decisions"; : >"$decisions"
  # The disk guard (#993) first: the trims and prunes it owes, and the level
  # this pass admits under.
  # A member that is a candidate this pass has work: the deep sleep inside
  # the guard leaves it be (#993 r1).
  SLEEP_SKIP_BOXES="$(cut -f3 "$run/candidates" 2>/dev/null || true)"
  disk_guard_pass "$dry"
  echo "host: memory $(size_human "$amem") of $(size_human "$budget") awake ($arun boxes) · cpu $acpu of $cpub${cap:+ · at most $cap boxes}"

  # Over the budget with nothing asked for (an operator's Start past it):
  # make room until back under.
  if [ "$amem" -gt "$budget" ]; then
    echo "  the host is over its memory budget by $(size_human $((amem - budget))) — idle boxes ranked lowest are stopped until it is back under"
    sched_make_room "$((amem - budget))" 0 0 "" "$stay" "$dry" "${A[@]}"
    amem=$((amem - SCHED_FREED_MEM)); acpu=$((acpu - SCHED_FREED_CPU)); arun=$((arun - SCHED_FREED_N))
    for line in $SCHED_FREED_FLEETS; do FMEM[${line%%:*}]=$(( ${FMEM[${line%%:*}]:-0} - ${line#*:} )); FRUN[${line%%:*}]=$(( ${FRUN[${line%%:*}]:-0} - 1 )); done
    [ "$amem" -le "$budget" ] || echo "  still over by $(size_human $((amem - budget))) — nothing idle ranked low enough to stop; said every tick until it is"
  fi

  # Greedy: the best remaining candidate, admitted or held, then the next.
  local -a LEFT=("${!C[@]}")
  local pos=0 sleepers_woken=0
  while [ "${#LEFT[@]}" -gt 0 ]; do
    best=""; bkey=""
    for i in "${LEFT[@]}"; do
      key="$(sched_rank_key "${C[$i]}" "$aging" "$budget" "$total_share" FMEM FSHARE)"
      if [ -z "$bkey" ] || [[ "$key" < "$bkey" ]]; then best="$i"; bkey="$key"; fi
    done
    local -a NEXT=()
    for i in "${LEFT[@]}"; do [ "$i" = "$best" ] || NEXT+=("$i"); done
    LEFT=("${NEXT[@]}")
    pos=$((pos + 1))
    local cf cd cb ccls cpr cord ccpu cmem ccap crun cwhy eff waited why_held=""
    IFS=$'\t' read -r cf cd cb ccls cpr cord ccpu cmem ccap crun cwhy <<<"${C[$best]}"
    waited="$(sched_held_count "$cb")"
    eff="$(sched_effective_prio "$cpr" "$waited" "$aging")"
    local frun=$(( ${FRUN[$cf]:-0} ))
    [ "$frun" -ge "$crun" ] || frun="$crun"
    if [ -n "$(disk_admission_hold)" ]; then
      why_held="$(disk_admission_hold)"   # past the critical mark: every candidate, chairs too
    elif sleep_is_asleep "$cb" && sleep_diverged "$cb"; then
      why_held="deep sleep: its last wake found it had run without its memory — held until the operator runs crew disk restore-superseded $cb"
    elif sleep_is_asleep "$cb" && [ -n "$(sleep_wakes_held "$sleepers_woken")" ]; then
      why_held="$(sleep_wakes_held "$sleepers_woken")"   # a fleet of sleepers waking at once (#993)
    elif sched_is_chair "$cf"; then
      why_held=""   # a chair's slot is reserved
    elif [ "$frun" -ge "$ccap" ]; then
      why_held="$frun of $ccap boxes running"
    elif [ -n "$cap" ] && [ "$arun" -ge "$cap" ]; then
      why_held="host cap: $arun of $cap boxes running across the host's fleets"
    elif [ $((amem + cmem)) -gt "$budget" ]; then
      why_held="memory: $(size_human "$amem") of $(size_human "$budget") awake, it needs $(size_human "$cmem")"
    elif [ $((acpu + ccpu)) -gt "$cpub" ]; then
      why_held="cpu: $acpu of $cpub awake, it needs $ccpu"
    elif [ "$ccls" -gt 0 ] && [ -n "$(policy_daily_tokens "$cf")" ] && [ "${FTOK[$cf]:-0}" -ge "$(policy_daily_tokens "$cf")" ]; then
      why_held="spend: fleet $cf used ${FTOK[$cf]} of its $(policy_daily_tokens "$cf") daily tokens"
    elif ! sched_host_has "$cmem"; then
      why_held="the host has $(size_human "$(host_mem_bytes available)") available, short of $(size_human "$cmem") and its reserve"
    fi
    # Not enough room on resources: stop idle boxes ranked clearly below.
    if [ -n "$why_held" ] && [ "$DISK_LEVEL" != critical ] && [ "${why_held#deep sleep:}" = "$why_held" ] && ! sched_is_chair "$cf" && [ "$frun" -lt "$ccap" ]; then
      local need=0
      [ $((amem + cmem)) -le "$budget" ] || need=$((amem + cmem - budget))
      if [ "$need" -gt 0 ] || { [ -n "$cap" ] && [ "$arun" -ge "$cap" ]; }; then
        sched_make_room "$need" "$ccls" "$eff" "$cb" "$stay" "$dry" "${A[@]}"
        if [ "$SCHED_FREED_N" -gt 0 ]; then
          amem=$((amem - SCHED_FREED_MEM)); acpu=$((acpu - SCHED_FREED_CPU)); arun=$((arun - SCHED_FREED_N))
          for line in $SCHED_FREED_FLEETS; do FMEM[${line%%:*}]=$(( ${FMEM[${line%%:*}]:-0} - ${line#*:} )); FRUN[${line%%:*}]=$(( ${FRUN[${line%%:*}]:-0} - 1 )); done
          why_held=""
          if [ -n "$cap" ] && [ "$arun" -ge "$cap" ]; then why_held="host cap: $arun of $cap boxes running across the host's fleets"
          elif [ $((amem + cmem)) -gt "$budget" ]; then why_held="memory: $(size_human "$amem") of $(size_human "$budget") awake, it needs $(size_human "$cmem")"
          elif [ $((acpu + ccpu)) -gt "$cpub" ]; then why_held="cpu: $acpu of $cpub awake, it needs $ccpu"; fi
        fi
      fi
    fi
    if [ -z "$why_held" ] && sched_limited_wait "$cb" "$cd" "$retry"; then
      why_held="$SCHED_LIMITED_WHY"
    fi
    if [ -n "$why_held" ]; then
      echo "  $cb: held — $why_held; why=$cwhy"
      [ "$dry" -eq 1 ] || waited="$(sched_held_count "$cb" bump)"
      SCHED_HELD=$((SCHED_HELD + 1))
      sched_decision "$decisions" "$cb" "$cf" "$cwhy" "$ccls" "$cpr" "$eff" "$waited" held "$why_held" "$pos" "$cmem"
      continue
    fi
    # Admitted: counted the moment it is decided, so a later candidate never
    # starts past the budget on a box whose guest is slow to answer.
    amem=$((amem + cmem)); acpu=$((acpu + ccpu)); arun=$((arun + 1))
    FMEM[$cf]=$(( ${FMEM[$cf]:-0} + cmem )); FRUN[$cf]=$(( frun + 1 ))
    SCHED_STARTED=$((SCHED_STARTED + 1))
    ! sleep_is_asleep "$cb" || sleepers_woken=$((sleepers_woken + 1))
    sched_decision "$decisions" "$cb" "$cf" "$cwhy" "$ccls" "$cpr" "$eff" "$waited" admitted "" "$pos" "$cmem"
    if [ "$dry" -eq 1 ]; then
      echo "  $cb: starting why=$cwhy"
      continue
    fi
    sched_held_count "$cb" clear >/dev/null
    sched_awake_note "$cb" "$cf" "$ccls" "$eff" "$cwhy" restart
    sched_admit "$run" "$cd" "$cb" || true
  done
  [ "$dry" -eq 1 ] || sched_forget_absent "$run"
  # Memory held by awake boxes that bought nothing this pass (#946).
  SCHED_IDLE_BYTES=0
  for line in "${A[@]}"; do
    read -r b _fl _d _cpu mem _r <<<"$line"
    ! grep -qxF -- "$b" "$run/idle" 2>/dev/null || SCHED_IDLE_BYTES=$((SCHED_IDLE_BYTES + mem))
  done
  sched_last_write "$run" "$amem" "$budget" "$acpu" "$cpub" "$dry"
  # Every pass is history (#945, #946): the Pressure panel reads it.
  [ "$dry" -eq 1 ] || python3 "$CREW_ROOT/fleet-floor/server/floor/pressure.py" record --state "$HOST_STATE_DIR" >/dev/null 2>&1 || true
  echo "host: started $SCHED_STARTED, held $SCHED_HELD, stopped for room $SCHED_EVICTED; memory $(size_human "$amem") of $(size_human "$budget") awake"
}

# sched_legacy_host_cap RUN — the cap the fleets' own fleet.conf set before
# host.conf existed: the smallest one any candidate's fleet carries, said.
sched_legacy_host_cap() {
  local f cap="" v src=""
  [ -f "$1/legacy-caps" ] || return 0
  while read -r f v; do
    [ -n "$v" ] || continue
    if [ -z "$cap" ] || [ "$v" -lt "$cap" ]; then cap="$v"; src="$f"; fi
  done <"$1/legacy-caps"
  [ -z "$cap" ] || echo "  HOST_MAX_RUNNING=$cap is fleet $src's own setting standing in for the host's: set it in host.conf (crew policy set HOST_MAX_RUNNING=$cap)" >&2
  printf '%s' "$cap"
}

# sched_effective_prio PRIO WAITED AGING — the priority after aging: one step
# up per AGING host passes held, never past p0. AGING 0 is off.
sched_effective_prio() {
  local p="$1" w="$2" a="$3"
  [ "$a" -gt 0 ] 2>/dev/null || { echo "$p"; return; }
  p=$((p - w / a)); [ "$p" -ge 0 ] || p=0
  echo "$p"
}

# sched_rank_key LINE AGING BUDGET TOTAL_SHARE FMEM FSHARE — a sortable key.
sched_rank_key() {
  local line="$1" aging="$2" budget="$3" tsh="$4"
  local -n _fmem="$5" _fsh="$6"
  local cf cd cb ccls cpr cord _a _b _c _d _e eff waited reserved=1 usage share
  IFS=$'\t' read -r cf cd cb ccls cpr cord _a _b _c _d _e <<<"$line"
  ! sched_is_chair "$cf" || reserved=0
  waited="$(sched_held_count "$cb")"
  eff="$(sched_effective_prio "$cpr" "$waited" "$aging")"
  share="${_fsh[$cf]:-1}"
  # The fleet's awake memory against its weight of the budget, in permille.
  usage=0
  [ "$budget" -le 0 ] || usage=$(( ${_fmem[$cf]:-0} * 1000 * tsh / (budget * share) ))
  [ "$usage" -le 999999 ] || usage=999999
  printf '%d%d%d%06d%06d%09d\n' "$reserved" "$ccls" "$eff" "$usage" "$((999999 - waited))" "$cord"
}

# sched_host_has MEM — the host has MEM available beyond its reserve right now
# (another workload, a drill, the floor itself may hold what the budget gives).
sched_host_has() {
  local avail reserve
  avail="$(host_mem_bytes available)"; case "$avail" in ''|*[!0-9]*) return 0 ;; esac
  [ "$avail" -gt 0 ] || return 0
  reserve="$(size_bytes "$(policy_value HOST_MEMORY_RESERVE)" 2>/dev/null || echo 0)"
  [ "$avail" -ge $(( $1 + reserve )) ]
}

# sched_start_fits BOX DIR — rc 0 when starting BOX outside the admission
# (a deep sleep's start to drain it, #993 r2) keeps the host inside what the
# admission holds every candidate to: the memory budget, the host cap, and
# memory the host has available beyond its reserve. Otherwise prints why.
sched_start_fits() {
  local box="$1" dir="$2" amem=0 arun=0 line mem need budget cap
  budget="$(policy_memory_budget)"
  cap="$(policy_value HOST_MAX_RUNNING)"
  while read -r line; do
    [ -n "$line" ] || continue
    read -r _ _ _ _ mem _ <<<"$line"
    amem=$((amem + ${mem:-0})); arun=$((arun + 1))
  done < <(sched_awake </dev/null)
  read -r _ need <<<"$(sched_weight "$dir" "$box" stopped </dev/null)"
  case "${need:-}" in ''|*[!0-9]*) need=0 ;; esac
  if [ -n "$cap" ] && [ "$arun" -ge "$cap" ]; then
    echo "host cap: $arun of $cap boxes running across the host's fleets"; return 1
  fi
  if [ $((amem + need)) -gt "$budget" ]; then
    echo "memory: $(size_human "$amem") of $(size_human "$budget") awake, it needs $(size_human "$need")"; return 1
  fi
  if ! sched_host_has "$need"; then
    echo "the host has $(size_human "$(host_mem_bytes available)") available, short of $(size_human "$need") and its reserve"; return 1
  fi
  return 0
}

# sched_make_room NEED CLASS PRIO FOR STAY DRY AWAKE… — stop idle awake boxes
# ranked clearly below (CLASS, PRIO), lowest first, until NEED bytes are free
# (NEED 0 with a host cap: one box). FOR names the candidate (empty: the host
# is over its budget, and any noted box past its stay qualifies). Sets
# SCHED_FREED_MEM/CPU/N and SCHED_FREED_FLEETS ("fleet:mem …").
sched_make_room() {
  local need="$1" ccls="$2" cpr="$3" for="$4" stay="$5" dry="$6"; shift 6
  local now line b fl d cpu mem cls pr st nt rc
  local -a V=()
  SCHED_FREED_MEM=0; SCHED_FREED_CPU=0; SCHED_FREED_N=0; SCHED_FREED_FLEETS=""
  now="$(date +%s)"
  for line in "$@"; do
    read -r b fl d cpu mem cls pr st nt <<<"$line"
    [ "$nt" = 1 ] || continue                       # started by hand
    ! sched_is_chair "$fl" || continue    # a chair's slot
    [ "$b" != "$for" ] || continue
    [ $((now - st)) -ge $((stay * 300)) ] || continue
    # Woken by its own fleet's pass this very tick: its session may be about
    # to take the lock, and stopping it now would race that.
    ! grep -qxF -- "$b" "${SCHED_RUN_DIR:-/nonexistent}/woke" 2>/dev/null || continue
    if [ -n "$for" ]; then
      # Clearly below: a class lower, or two priority steps in the same class.
      { [ "$cls" -gt "$ccls" ] || { [ "$cls" -eq "$ccls" ] && [ $((pr - cpr)) -ge 2 ]; }; } || continue
    fi
    V+=("$(printf '%d%d%09d' "$((9 - cls))" "$((9 - pr))" "$((999999999 - mem / 1048576))") $line")
  done
  [ "${#V[@]}" -gt 0 ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    read -r _ b fl d cpu mem cls pr st nt <<<"$line"
    if [ "$dry" -eq 1 ]; then
      echo "  $b: would be stopped to make room${for:+ for $for} (idle, class $cls, p$pr)"
      rc=0
    else
      CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$d" "$CREW_ROOT/cli/crew" tick --evict "$b" </dev/null
      rc=$?
    fi
    [ "$rc" -eq 0 ] || continue
    SCHED_FREED_MEM=$((SCHED_FREED_MEM + mem)); SCHED_FREED_CPU=$((SCHED_FREED_CPU + cpu)); SCHED_FREED_N=$((SCHED_FREED_N + 1))
    SCHED_FREED_FLEETS="$SCHED_FREED_FLEETS $fl:$mem"; SCHED_EVICTED=$((SCHED_EVICTED + 1))
    [ "$dry" -eq 1 ] || sched_awake_drop "$b"
    [ "$SCHED_FREED_MEM" -lt "$need" ] || break
  done < <(printf '%s\n' "${V[@]}" | sort -r)
  return 0
}

# sched_limited_wait BOX DIR RETRY — 0 (wait) when BOX's login is LIMITED: until
# the reset its last limit named, or, with none named, at most one try every
# RETRY seconds (only a run can clear a limit the box itself holds). Sets
# SCHED_LIMITED_WHY.
sched_limited_wait() {
  local box="$1" dir="$2" retry="$3" rec lane reset now last f
  rec="$(CONFIG_DIR="$dir" store_py limited --box "$box" 2>/dev/null | head -1)"
  [ -n "$rec" ] || return 1
  IFS=$'\t' read -r lane reset _why <<<"$rec"
  now="$(date +%s)"
  if [[ "${reset:-}" =~ ^[0-9]+$ ]] && [ "$reset" -gt "$now" ]; then
    SCHED_LIMITED_WHY="its login is LIMITED on the $lane lane until $(date -u -d "@$reset" +%Y-%m-%dT%H:%MZ 2>/dev/null || echo "$reset")"
    return 0
  fi
  f="$(sched_dir)/limited/$box"
  last="$(cat "$f" 2>/dev/null || echo 0)"; case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $((now - last)) -lt "$retry" ]; then
    SCHED_LIMITED_WHY="its login is LIMITED on the $lane lane with no reset named — tried $(( (now - last) / 60 )) min ago, again in $(( (retry - now + last) / 60 + 1 )) min"
    return 0
  fi
  mkdir -p "$(sched_dir)/limited" && echo "$now" >"$f"
  return 1
}

# sched_admit RUN DIR BOX — finish the wake the fleet pass decided, in the
# member's own fleet: start, wait for its guest, re-stage, hand it its reason.
sched_admit() {
  CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_SCHED_RUN="$1" CREW_CONFIG_DIR="$2" "$CREW_ROOT/cli/crew" tick --admit "$3" </dev/null
}

sched_decision() { # FILE BOX FLEET WHY CLASS PRIO EFF WAITED DECISION REASON POS MEM
  # The oldest reason's time and the login, off the candidate's payload in
  # the same run directory (#945, #947): the Pressure panel's wake and account
  # rows.
  local pay since login
  pay="$(dirname "$1")/payload/$2"
  since="$(sed -n 's/^since //p' "$pay" 2>/dev/null | head -1)"
  login="$(sed -n 's/^login //p' "$pay" 2>/dev/null | head -1)"
  jq -cn --arg b "$2" --arg f "$3" --arg w "$4" --argjson c "$5" --argjson p "$6" --argjson e "$7" \
    --argjson n "$8" --arg d "$9" --arg r "${10}" --argjson pos "${11}" --argjson m "${12:-0}" \
    --arg s "$since" --arg l "${login:--}" \
    '{box:$b, fleet:$f, why:$w, class:$c, priority:$p, effective:$e, waited:$n, decision:$d, reason:$r, position:$pos, memory_bytes:$m, since:$s, login:$l}' >>"$1"
}

# sched_forget_absent RUN — a box no longer a candidate stops counting its wait.
sched_forget_absent() {
  local f b
  for f in "$(sched_dir)"/held/*; do
    [ -e "$f" ] || continue
    b="$(basename "$f")"
    grep -qxF -- "$b" <<<"$(cut -f3 "$1/candidates" 2>/dev/null)" || rm -f "$f"
  done
}

sched_last_write() { # RUN AMEM BUDGET ACPU CPUB DRY
  local out
  [ "$6" -eq 1 ] && out="$(sched_dir)/last.dry.json" || out="$(sched_dir)/last.json"
  sched_awake | while read -r b fl _d cpu mem cls pr st nt; do
    jq -cn --arg b "$b" --arg f "$fl" --argjson cpu "$cpu" --argjson m "$mem" --argjson c "$cls" --argjson p "$pr" \
      --argjson s "$st" --argjson n "$nt" '{box:$b, fleet:$f, cpu:$cpu, memory_bytes:$m, class:$c, priority:$p, since:$s, by_tick:($n == 1)}'
  done | jq -s --slurpfile d <(cat "$1/decisions" 2>/dev/null) \
      --argjson am "$2" --argjson bm "$3" --argjson ac "$4" --argjson bc "$5" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson idle "${SCHED_IDLE_BYTES:-0}" --argjson ev "${SCHED_EVICTED:-0}" \
      --argjson boots "$(awk 'NF == 2 {printf "%s{\"box\":\"%s\",\"seconds\":%d}", (n++ ? "," : "["), $1, $2} END {print (n ? "]" : "[]")}' "$1/boots" 2>/dev/null || echo '[]')" \
      '{at:$at, memory:{awake_bytes:$am, budget_bytes:$bm, idle_bytes:$idle}, cpu:{awake:$ac, budget:$bc}, evicted:$ev, boots:$boots, awake:., queue:$d}' >"$out.tmp" 2>/dev/null
  if [ -s "$out.tmp" ]; then mv -f "$out.tmp" "$out"; else rm -f "$out.tmp"; fi
}

# sched_start_note BOX — said before a start the operator asked for (`crew
# start`, the floor's Start, `up`, a restart that applies a larger size):
# where the host stands with BOX awake. Past the budget the start goes ahead
# (#935 D4) and the next host tick makes room. Never refuses.
sched_start_note() {
  local box="$1" amem=0 b _fl _d _cpu mem _r want budget
  while read -r b _fl _d _cpu mem _r; do
    if [ -z "$b" ] || [ "$b" = "$box" ]; then continue; fi
    amem=$((amem + mem))
  done < <(sched_awake)
  read -r _cpu want <<<"$(sched_want_in "$CONFIG_DIR" "$box" || echo "0 0")"
  budget="$(policy_memory_budget)"
  if [ $((amem + want)) -gt "$budget" ]; then
    echo "  $box: past the host's memory budget — $(size_human $((amem + want))) of $(size_human "$budget") awake with it; started anyway, and the next host tick stops idle boxes ranked lowest to get back under (crew policy)"
  else
    echo "  $box: the host's memory budget holds — $(size_human $((amem + want))) of $(size_human "$budget") awake with it"
  fi
}

# --- the sentinel (#941): flags, never acts ----------------------------------
#
# Run after every host pass. fleet-floor/server/floor/sentinel.py holds the
# detectors; this hands it the fleets and the state, prints what opened and
# what cleared, and sends each transition — never a tick's worth of repeats —
# through the alert of the finding's fleet (its notifier or raw
# FLEET_FLOOR_ALERT_CHANNEL, the floor's own), else the host's (#1015).
sentinel_py() { python3 "$CREW_ROOT/fleet-floor/server/floor/sentinel.py" "$@"; }
sentinel_args() {
  local id dir
  printf '%s\n' --state "$HOST_STATE_DIR" --policy "TICK_BLIND_TICKS=${TICK_BLIND_TICKS:-3}"
  while IFS=$'\t' read -r id dir; do
    [ -n "$dir" ] && printf '%s\n' --store "$id=$dir"
  done < <(sched_fleets)
}
# The finding's fleet's own alert (its notifier, or its raw
# FLEET_FLOOR_ALERT_CHANNEL), else the HOST's (host.conf HOST_ALERT_NOTIFIER):
# one fleet's setting never receives another fleet's findings, nor the
# host's (#1015). A finding no fleet owns goes to the host's alone.
sentinel_alert_argv() { # FLEET — NUL-separated, the command, or rc 1
  local id dir
  if [ -n "$1" ]; then
    while IFS=$'\t' read -r id dir; do
      if [ -z "$dir" ] || [ "$id" != "$1" ]; then continue; fi
      fleetconf_alert_argv "$dir" && return 0
      break
    done < <(sched_fleets)
  fi
  fleetconf_alert_argv ""
}
sentinel_alert() { # FLEET MESSAGE
  local -a cmd
  mapfile -d '' -t cmd < <(sentinel_alert_argv "$1")
  [ "${#cmd[@]}" -gt 0 ] || return 0
  printf '%s\n' "$2" | timeout 15 "${cmd[@]}" >/dev/null 2>&1 || true
}
sentinel_pass() { # DRY
  local -a args
  local ev sev id fleet what out
  command -v python3 >/dev/null 2>&1 || return 0
  mapfile -t args < <(sentinel_args)
  [ "${1:-0}" -eq 0 ] || { echo "sentinel: dry run — detectors not run"; return 0; }
  out="$(sentinel_py run "${args[@]}" 2>&1)" || { echo "sentinel: the pass failed — $(tail -1 <<<"$out")"; return 0; }
  while IFS=$'\t' read -r ev sev id fleet what; do
    case "$ev" in
      opened)
        echo "  sentinel: OPENED $sev $id — $what"
        sentinel_alert "$fleet" "🛰️ $(hostname): $sev — $what [$id]" ;;
      cleared)
        echo "  sentinel: cleared $id — $what"
        sentinel_alert "$fleet" "✅ $(hostname): cleared — $what [$id]" ;;
      open) echo "sentinel: $sev open" ;;
    esac
  done <<<"$out"
}

# ask_pass DRY — the bus's open asks past their `expires` (#1016): one that
# names a `default` is answered with it; one with none stays open. Every
# fleet's store, through floor/ask.py, which answers each at most once.
ask_pass() {
  local -a stores=(); local id dir out
  command -v python3 >/dev/null 2>&1 || return 0
  while IFS=$'\t' read -r id dir; do
    [ -n "$dir" ] && [ -f "$dir/store/fleet.sqlite" ] && stores+=(--store "$id=$dir/store/fleet.sqlite")
  done < <(sched_fleets)
  [ "${#stores[@]}" -gt 0 ] || return 0
  [ "${1:-0}" -eq 0 ] || stores+=(--dry)
  out="$(python3 "$CREW_ROOT/fleet-floor/server/floor/ask.py" expire "${stores[@]}" 2>&1)" \
    || { echo "ask: the expiry pass failed — $(tail -1 <<<"$out")"; return 0; }
  local line
  while IFS= read -r line; do [ -z "$line" ] || printf '  %s\n' "$line"; done <<<"$out"
}

# sched_fleet_tokens_24h — "fleet<TAB>tokens" for every fleet's last 24 h, the
# same reading `crew usage --json` gives (#944).
sched_fleet_tokens_24h() {
  local -a stores=(); local id dir
  while IFS=$'\t' read -r id dir; do
    [ -n "$dir" ] && [ -f "$dir/store/fleet.sqlite" ] && stores+=(--store "$id=$dir/store/fleet.sqlite")
  done < <(sched_fleets)
  [ "${#stores[@]}" -gt 0 ] || return 0
  CONFIG_DIR="${CONFIG_DIR:-}" store_py spend "${stores[@]}" 2>/dev/null \
    | jq -r '.by_fleet[] | "\(.fleet)\t\(.["24h"].tokens)"' 2>/dev/null
}

# --- the host runs the mechanic's remedies (#942) ------------------------------
#
# The mechanic only writes a `crew-action:` line on a diagnosis it labels
# `remedied`; the HOST runs it — once the issue is also labelled `approved`
# (MECHANIC_AUTONOMY=propose, the default), or at once under ring1. The action
# is checked against the vocabulary and its box against the project fleets'
# rosters (never a chair); the outcome is commented, the issue labelled `done`
# and closed. Reads and writes go through the engine's App, or the host's gh.
remedy_gh() { engine_gh "$@" 2>/dev/null || gh "$@"; }
remedy_fleet_of() { # BOX — the project fleet's dir that lists it, or nothing
  local id dir
  while IFS=$'\t' read -r id dir; do
    sched_is_chair "$id" && continue
    awk -v b="$1" '!/^[[:space:]]*(#|$)/ && $1 == b {f=1} END {exit !f}' "$dir/fleet.roster" 2>/dev/null && { echo "$dir"; return 0; }
  done < <(sched_fleets)
  return 1
}
# remedy_authors MDIR — whose `crew-action:` line the host runs, one a line, as
# `app <login>` or `box <login>`: the engine's App (its bot login: the mechanic
# service's remedies, floor/remedy.py) and each mechanic box's own login as the
# store holds it (the engine's word for a box's login, as the tick reads it).
# Nobody else's: anyone who can comment could otherwise name the action.
remedy_authors() {
  local slug box login
  slug="$(engine_py status 2>/dev/null | jq -r 'select(.configured == true) | .slug // empty' 2>/dev/null)"
  [ -z "$slug" ] || printf 'app %s[bot]\n' "$slug"
  while read -r box _; do
    login="$(CONFIG_DIR="$1" store_py state --box "$box" --name .identity 2>/dev/null | head -1 | tr -d '\r')"
    [ -z "$login" ] || printf 'box %s\n' "$login"
  done < <(grep -vE '^[[:space:]]*(#|$)' "$1/fleet.roster" 2>/dev/null)
}
# remedy_line HOME N AUTHORS — the last `crew-action:` line of the thread, read
# from every page. From the App (a Bot with its exact login), only the line
# that ends an engine remedy comment, right after its `<!-- crew-remedy … -->`
# marker (floor/remedy.py's TAIL_RE): a line the App quotes anywhere else (a
# log in a finding) is never an action. From a mechanic box's own login, any
# such line, as before. Fails (1) when the thread could not be read whole: a
# partial read could hold only an older action.
# Each side's line is its last in the thread (comment order: editing an older
# comment never makes its line the action). The time compared with an
# approval is the newest creation or edit of any of that side's answer
# comments: a line edited after an approval makes the approval stale. A line
# holding a control character (a tab would forge the record's fields) is
# never an action.
# One side only: `one<TAB><app|box><TAB><its line><TAB><when last written>`.
# Both stand (the service and a mechanic box answered the same diagnosis, the
# switch flipped mid-thread): `both<TAB><app|box: whose is the
# newest><TAB><the App's line><TAB><the box's line><TAB><when the
# newest was written>`, and remedy_pass decides. Neither: nothing.
remedy_line() (
  set -o pipefail
  local pages who type at b64 body
  pages="$(remedy_gh api --paginate "repos/$1/issues/$2/comments" \
    --jq '.[] | "\(.user.login)\t\(.user.type)\t\([.created_at, .updated_at] | max)\t\(.body | @base64)"' 2>/dev/null)" || exit 1
  while IFS=$'\t' read -r who type at b64; do
    [ -n "$who" ] || continue
    body="$(printf '%s' "$b64" | base64 -d 2>/dev/null | tr -d '\r')" || exit 1
    if [ "$type" = Bot ] && grep -qixF -- "app $who" <<<"$3"; then
      printf '%s\n' "$body" | awk -v at="$at" '{ a[NR] = $0 } END { n = NR; while (n > 0 && a[n] == "") n--
        if (n >= 2 && a[n-1] ~ /^<!-- crew-remedy [A-Za-z0-9][A-Za-z0-9._-]* -->$/ && a[n] ~ /^crew-action: / && a[n] !~ /[[:cntrl:]]/) print "app\t" a[n] "\t" at }'
    elif grep -qixF -- "box $who" <<<"$3"; then
      { printf '%s\n' "$body" | grep -E '^crew-action: [^[:cntrl:]]*$' || true; } | sed "s/\$/\t$at/; s/^/box\t/"
    fi
  done <<<"$pages" | awk -F'\t' '$1 == "app" { a = $2; last = "app"; if ($3 > ta) ta = $3; if ($3 > t) t = $3 }
    $1 == "box" { b = $2; last = "box"; if ($3 > tb) tb = $3; if ($3 > t) t = $3 }
    END { if (a != "" && b != "") print "both\t" last "\t" a "\t" b "\t" t; else if (a != "") print "one\tapp\t" a "\t" ta; else if (b != "") print "one\tbox\t" b "\t" tb }'
)
# remedy_approved_at HOME N — when the issue was last labelled `approved`
# (its label events, every page), or nothing when it never was. Fails (1)
# when the events could not be read: never read as "not approved", which
# would take a person's approval off.
remedy_approved_at() (
  set -o pipefail
  remedy_gh api --paginate "repos/$1/issues/$2/events" \
    --jq '.[] | select(.event == "labeled" and .label.name == "approved") | .created_at' 2>/dev/null | sort | tail -1
)
# remedy_ambiguous HOME N APP-LINE BOX-LINE NEWEST(app|box) — both mechanics answered and the
# host will not choose: said once on the issue, labelled `ambiguous`, and
# `approved` taken off, so Needs you lists it (floor/queue.py) under propose
# and ring1 alike. Approving it there runs the newest line: the approval is
# then newer than every answer.
remedy_ambiguous() {
  remedy_gh api -X POST "repos/$1/issues/$2/comments" -f body="Two mechanics answered this diagnosis: the service (the engine's App) with \`${3#crew-action: }\` and a mechanic box with \`${4#crew-action: }\`. The newest is the $([ "$5" = app ] && echo "service's" || echo "box's"), \`$([ "$5" = app ] && echo "${3#crew-action: }" || echo "${4#crew-action: }")\`: approving it again runs that one. The host runs neither on its own; reject it to run nothing." >/dev/null 2>&1 || true
  remedy_gh api -X POST "repos/$1/issues/$2/labels" -f "labels[]=ambiguous" >/dev/null 2>&1 || true
  remedy_gh api -X DELETE "repos/$1/issues/$2/labels/approved" >/dev/null 2>&1 || true
}
remedy_pass() { # DRY
  local mdir home auto rows n labels line act box lane when epoch dir out rc authors also newest aline bline newest_at approved_at
  mdir="$(fleets_dir)/mechanic"
  [ -f "$mdir/repos.txt" ] || return 0
  home="$(registry_entries "$mdir/repos.txt" | head -1)"
  [ -n "$home" ] || return 0
  auto="$(policy_value MECHANIC_AUTONOMY)"
  engine_prime "$home" >/dev/null 2>&1 || true
  authors="$(remedy_authors "$mdir")"
  rows="$(remedy_gh issue list -R "$home" --state open --label remedied --limit 20 --json number,labels \
    --jq '.[] | select([.labels[].name] | index("done") | not) | "\(.number) \([.labels[].name] | join(","))"' 2>/dev/null)" || return 0
  while read -r n labels; do
    [ -n "$n" ] || continue
    case ",$labels," in *",approved,"*) ;; *) [ "$auto" = ring1 ] || { echo "  mechanic: #$n waits for approval ($home)"; continue; } ;; esac
    [ -n "$authors" ] || { echo "  mechanic: #$n — the host knows no author whose crew-action it runs (no App, no mechanic login) — left for a person"; continue; }
    if ! line="$(remedy_line "$home" "$n" "$authors")"; then
      echo "  mechanic: #$n — its thread could not be read whole — left for a person"; continue
    fi
    # Both mechanics answered (#994). The App's line is the action only while
    # the switch names the service AND it is the newest; a box's newer line,
    # or any App line once the service is off, is a person's call — never the
    # host's guess: an App remedy a person rejected must not run later because
    # the box answered after the switch went off.
    # A person who approved after the newest answer chose it: it runs.
    # Only the `approved` label still on the issue, set after the newest
    # answer, chooses; once labelled `ambiguous` nothing but that releases it
    # — not the switch coming on later, nor one of the two answers no longer
    # read (an App unconfigured, a login unread, a comment deleted).
    also=""; newest=""; aline=""; bline=""; newest_at=""; approved_at=""
    case "$line" in
      both$'\t'*) IFS=$'\t' read -r _ newest aline bline newest_at <<<"$line" ;;
      one$'\t'*) IFS=$'\t' read -r _ newest line newest_at <<<"$line" ;;
    esac
    if [ -n "$aline" ] && ! approved_at="$(remedy_approved_at "$home" "$n")"; then
      echo "  mechanic: #$n — its label events could not be read — left as it is this tick"; continue
    fi
    if [ -n "$aline" ] && [[ ",$labels," == *",approved,"* ]] && [ -n "$approved_at" ] && [ -n "$newest_at" ] && [[ "$approved_at" > "$newest_at" ]]; then
      echo "  mechanic: #$n — both mechanics answered; approved at $approved_at, after the newest answer ($newest_at): it runs"
      if [ "$newest" = app ]; then line="$aline"; also="$bline"; else line="$bline"; fi
    elif [[ ",$labels," == *",ambiguous,"* ]]; then
      # Ambiguous with one answer no longer read: what the person was asked
      # to approve (the newest of two) cannot be told — waits, whatever the
      # approval. A person who removes `ambiguous` has the usual rules apply.
      if [ -z "$aline" ]; then
        echo "  mechanic: #$n — still ambiguous, and only one of the two answers is read now — waits for a person (Needs you; removing the ambiguous label lets the usual rules run it)"
      else
        echo "  mechanic: #$n — still ambiguous (two mechanics answered) — waits for a person (Needs you)"
      fi
      # `approved` still on it from before (its removal failed, or an answer
      # came or was edited after it): taken off again, or Needs you would not
      # list it.
      if [[ ",$labels," == *",approved,"* ]] && [ "${1:-0}" -eq 0 ]; then
        remedy_gh api -X DELETE "repos/$home/issues/$n/labels/approved" >/dev/null 2>&1 || true
      fi
      continue
    elif [ -n "$aline" ]; then
      if [ "$newest" = app ] && declare -F mechsvc_box >/dev/null && [ -n "$(mechsvc_box "$mdir")" ]; then
        echo "  mechanic: #$n — the service (the engine's App) and a mechanic box both answered; the service is on and its line is the newest: the App's line is the action, the box's ($bline) is set aside"
        line="$aline"; also="$bline"
      else
        echo "  mechanic: #$n — the service (the engine's App) and a mechanic box both answered ($([ "$newest" = box ] && echo "the box's line is the newest" || echo "the service is off")) — ambiguous, left for a person (Needs you)"
        [ "${1:-0}" -eq 1 ] || remedy_ambiguous "$home" "$n" "$aline" "$bline" "$newest"
        continue
      fi
    fi
    read -r _ act box lane _until when <<<"$line"
    case "$act" in
      none|"") echo "  mechanic: #$n names no action — left for a person"; continue ;;
      hold) if ! [[ "${lane:-}" =~ ^[a-z][a-z-]{0,19}$ ]] || [ "${_until:-}" != until ]; then
              remedy_refuse "$home" "$n" "a hold reads: hold <box> <lane> until <YYYY-MM-DDTHH:MMZ>"; continue
            fi
            epoch="$(date -u -d "${when%Z}" +%s 2>/dev/null)" || epoch="" # Decision-path empty fallback: an unreadable time is refused just below
            { [ -n "$epoch" ] && [ "$epoch" -gt "$(date +%s)" ] && [ "$epoch" -lt $(( $(date +%s) + 8 * 86400 )) ]; } \
              || { remedy_refuse "$home" "$n" "the hold's time must be within the next 8 days"; continue; } ;;
      restart|restage|drain) ;;
      *) remedy_refuse "$home" "$n" "'$act' is not an action the host runs (hold, restart, restage, drain)"; continue ;;
    esac
    dir="$(remedy_fleet_of "$box")" || { remedy_refuse "$home" "$n" "'$box' is no project fleet's member"; continue; }
    if [ "${1:-0}" -eq 1 ]; then echo "  mechanic: would run '$act $box' for #$n"; continue; fi
    rc=0
    case "$act" in
      restart) out="$(CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$dir" "$CREW_ROOT/cli/crew" restart "$box" 2>&1)" || rc=$? ;;
      drain)   out="$(CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$dir" "$CREW_ROOT/cli/crew" drain "$box" 2>&1)" || rc=$? ;;
      restage) out="$(CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$dir" "$CREW_ROOT/cli/crew" tick --restage "$box" 2>&1)" || rc=$? ;;
      hold)    out="$(CREW_SCHED_INTERNAL=1 CREW_FLEET_WALK=1 CREW_CONFIG_DIR="$dir" "$CREW_ROOT/cli/crew" tick --hold "$box" "$lane" "$epoch" 2>&1)" || rc=$? ;;
    esac
    echo "  mechanic: ran '$act $box' for #$n — $([ "$rc" -eq 0 ] && echo ok || echo "FAILED (rc $rc)")"
    remedy_gh api -X POST "repos/$home/issues/$n/comments" -f body="The host ran \`$act $box\` ($([ "$rc" -eq 0 ] && echo ok || echo "failed, rc $rc"))${also:+; the line of the engine App ran, and a mechanic box line (\`$also\`) was set aside}:

\`\`\`
$(tail -n 12 <<<"$out")
\`\`\`" >/dev/null 2>&1 || true
    remedy_gh api -X POST "repos/$home/issues/$n/labels" -f "labels[]=done" >/dev/null 2>&1 || true
    [ "$rc" -ne 0 ] || remedy_gh api -X PATCH "repos/$home/issues/$n" -f state=closed >/dev/null 2>&1 || true
  done <<<"$rows"
}
remedy_refuse() { # HOME N WHY
  echo "  mechanic: #$2 refused — $3"
  remedy_gh api -X POST "repos/$1/issues/$2/comments" -f body="The host did not run this remedy: $3." >/dev/null 2>&1 || true
  remedy_gh api -X POST "repos/$1/issues/$2/labels" -f "labels[]=done" >/dev/null 2>&1 || true
}
