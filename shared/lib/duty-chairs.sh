# shellcheck shell=bash
# duty-chairs.sh — the sentinel and the mechanic (#941, #942).
#
# Sourced by duty.sh on a box whose roles include `sentinel` or `mechanic`.
# Both are chairs: the one member of a reserved host fleet, their repository
# first in repos.txt (the planner's by default; their records are told apart
# by label).
#
#   sentinel — the host stages its instruments' open findings with their
#              evidence as ~/duty/sentinel-evidence.json; every finding new or
#              changed since the .seen-sentinel ledger buys one session that
#              writes one diagnosis per finding. It never acts.
#   mechanic — the open issues in its repository labelled `needs-action` and
#              not yet `remedied` are its whole input: their text, nothing
#              else. One session answers each with one `crew-action:` line.
#              The host runs it (cli/crew, remedy_pass).

duty_sentinel() {
  local home dir ev="$DUTY_DIR/sentinel-evidence.json" ledger="$DUTY_DIR/.seen-sentinel" items fresh prompt items_block
  # The sentinel as a service (#994): while the host's switch names a service
  # box (staged into this box's conf/fleet.conf), the service diagnoses and
  # this box stands down — one sentinel, not two.
  if [ -n "${SENTINEL_SERVICE_BOX:-}" ]; then
    log "sentinel: the sentinel runs as a service in $SENTINEL_SERVICE_BOX — this box stands down (no session)"; return 0
  fi
  home="$(read_repo_list "$REPOS_FILE" | head -1)"
  [ -n "$home" ] || { warn "sentinel: no repository staged — its home goes first in repos.txt"; return 0; }
  [ -s "$ev" ] || { log "sentinel: no findings staged — nothing to diagnose"; return 0; }
  items="$(jq -r '.findings[]? | "\(.id) \(.since) \(.what)"' "$ev" 2>/dev/null)"
  fresh="$(printf '%s\n' "$items" | awk 'NF' | ledger_filter "$ledger")"
  if [ -z "$fresh" ]; then log "sentinel: every finding already diagnosed — no session"; return 0; fi
  dir="$WORK_DIR/${home//\//__}"
  ensure_checkout "$home" "$dir" || return 0
  items_block="$(printf '%s\n' "$fresh" | awk 'NF { id=$1; $1=$2=""; sub(/^ +/, ""); printf "- %s: %s\n", id, $0 }')"
  log "sentinel: $(printf '%s\n' "$fresh" | awk 'NF' | wc -l | tr -d ' ') finding(s) to diagnose — launching sentinel session"
  prompt="$(render_prompt sentinel.txt ME="$ME" HOME="$home" ITEMS="$items_block" EVIDENCE="$ev")"
  run_session sentinel "$home" "$dir" "${TIMEOUT_SENTINEL:-1200}" "$prompt"
  if [ "${RUN_SESSION_RC:-1}" = 0 ]; then
    printf '%s\n' "$fresh" | awk 'NF { print $1, $2 }' | ledger_commit "$ledger"
  fi
  return 0
}

_mechanic_rules() {
  if [ "${MECHANIC_AUTONOMY:-propose}" = ring1 ]; then
    printf '%s\n' "under ring1 it runs hold, restart, restage and drain as soon as you label the issue remedied; anything else waits for a person."
  else
    printf '%s\n' "every action waits for a person to label the issue \`approved\`; it then runs once and the host comments what happened."
  fi
}

duty_mechanic() {
  local home dir ledger="$DUTY_DIR/.seen-mechanic" rows fresh prompt block propose rules
  # The mechanic as a service (#994): while the host's switch names a service
  # box (staged into this box's conf/fleet.conf), the service answers and this
  # box stands down — one mechanic, not two.
  if [ -n "${MECHANIC_SERVICE_BOX:-}" ]; then
    log "mechanic: the mechanic runs as a service in $MECHANIC_SERVICE_BOX — this box stands down (no session)"; return 0
  fi
  home="$(read_repo_list "$REPOS_FILE" | head -1)"
  [ -n "$home" ] || { warn "mechanic: no repository staged — its home goes first in repos.txt"; return 0; }
  rows="$(gh issue list -R "$home" --state open --label needs-action --limit 20 \
    --json number,updatedAt,labels --jq '.[] | select([.labels[].name] | index("remedied") | not) | "\(.number) \(.updatedAt)"' 2>/dev/null)" \
    || { warn "mechanic: $home unreadable — its diagnoses wait for the next tick"; return 0; }
  fresh="$(printf '%s\n' "$rows" | awk 'NF { print "'"$home"'#" $1, $2 }' | ledger_filter "$ledger")"
  if [ -z "$fresh" ]; then log "mechanic: no diagnosis needs action — no session"; return 0; fi
  dir="$WORK_DIR/${home//\//__}"
  ensure_checkout "$home" "$dir" || return 0
  # The diagnoses' own text, and nothing else (#942).
  block=""
  while read -r id _ts; do
    [ -n "$id" ] || continue
    block="$block$(gh issue view "${id##*#}" -R "$home" --json number,title,body \
      --jq '"--- #\(.number) \(.title)\n\(.body)\n"' 2>/dev/null)"$'\n'
  done <<<"$fresh"
  propose=""
  # shellcheck disable=SC2016  # the backticks are the prompt's literal prose
  [ "${MECHANIC_AUTONOMY:-propose}" = ring1 ] || propose=' and `proposal`'
  rules="$(_mechanic_rules)"
  log "mechanic: $(printf '%s\n' "$fresh" | awk 'NF' | wc -l | tr -d ' ') diagnosis(es) need action — launching mechanic session"
  prompt="$(render_prompt mechanic.txt ME="$ME" HOME="$home" DIAGNOSES="$block" PROPOSE="$propose" AUTONOMY_RULES="$rules")"
  run_session mechanic "$home" "$dir" "${TIMEOUT_MECHANIC:-900}" "$prompt"
  if [ "${RUN_SESSION_RC:-1}" = 0 ]; then
    printf '%s\n' "$fresh" | awk 'NF { print $1, $2 }' | ledger_commit "$ledger"
  fi
  return 0
}
