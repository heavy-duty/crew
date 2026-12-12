# shellcheck shell=bash
# shared/lib/host/sentsvc.sh — the sentinel as a service, from the host
# (#994): its descriptor and hooks on the role-agnostic layer
# (shared/lib/host/rolesvc.sh). Sourced by cli/crew after it.
#
# THE SWITCH: SENTINEL_SERVICE_BOX=<box> in the sentinel chair fleet's
# fleet.conf, unset by default (the default flips only after the drill's
# numbers, as the mechanic's). Unset, nothing here runs and the sentinel box
# diagnoses findings as it always has.
#
# WHAT IT ANSWERS: the instruments' open findings (sentinel_pass, run just
# before in the same host section), through the layer's ledger (rolesvc.sh,
# THE LEDGER): a finding's opening (`<id> <since>`, the box's .seen-sentinel
# rule) is staged until the floor accepts a diagnosis of it
# (floor/diagnosis.py marks it handed); one a wake left unanswered is staged
# again, and that wake counts as failed. At most 8 a wake; the rest wait for
# the next. A finding whose id the service could never name (not
# kind:subject) is left out, said in the tick, never staged: one malformed id
# must not stop the service (the wake refuses a staging that holds one).
# Each is staged with its evidence, bounded, as findings.json ({home, wake,
# boxes, findings: [evidence…]}); the host keeps its own copy beside it
# (sentinel-staged.json) and each of the last 24 wakes' (staged.d/), which
# floor/diagnosis.py checks every diagnosis against, by the wake it names.
# The floor of the sentinel fleet collects its outbox and the engine opens or
# updates each diagnosis as its App.
#
# THE WAKE, as rolesvc.sh runs it (no args of its own: the sentinel has no
# autonomy, it never acts):
#
#     box exec BOX -- /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 \
#       /usr/sbin/runuser -u crew-svc-sentinel-host -- \
#       /opt/crew/shared/bin/crew-service-wake.sh sentinel host

# The service's finding ids, as crew-mcp-sentinel.py and the wake take them.
SENTSVC_ID_RE='^[a-z][a-z-]{0,31}:[A-Za-z0-9][A-Za-z0-9._@/+:-]{0,159}$'

# shellcheck disable=SC2034  # the descriptor, read by rolesvc.sh
svc_role_sentinel() {
  SVC_IN=findings; SVC_ONE=finding; SVC_OUT=diagnoses; SVC_STAGE=findings.json
  SVC_LIST_JQ='[.findings[].id] | join(" ")'
  SVC_LEDGER=1; SVC_MAX=8; SVC_HISTORY=24
}

sentinelsvc_unreadable() { echo "the instruments' open findings could not be read"; }
sentinelsvc_none() { echo "no finding waits for a diagnosis"; }

# sentinelsvc_items HOME SD — every open finding, keyed by its opening, with
# its evidence bounded (the layer leaves out the handed and caps the wake).
sentinelsvc_items() {
  local ev bad
  local -a args
  mapfile -t args < <(sentinel_args)
  ev="$(sentinel_py evidence "${args[@]}" 2>/dev/null)" || return 1
  jq -e '.findings | type == "array"' >/dev/null 2>&1 <<<"$ev" || return 1
  bad="$(jq -r --arg re "$SENTSVC_ID_RE" '[.findings[] | .id | if type == "string" and test($re) then empty else tostring end] | .[:5] | join(", ")' <<<"$ev")"
  [ -z "$bad" ] || echo "  sentinel service: finding ids it could never name left out (not kind:subject): ${bad:0:300}" >&2
  jq -c --arg re "$SENTSVC_ID_RE" '
    def cut(n): if type == "string" then .[0:n] else . end;
    [.findings[] | select(.id | type == "string" and test($re))]
    | map({key: "\(.id) \(.since // "")", label: .id,
           evidence: {id, kind, subject, fleet, severity, what, since, last, needs_human,
                      evidence: ((.evidence // {}) | tojson | .[0:2000]),
                      duty_log: ((.duty_log // [])[-40:] | map(cut(300))),
                      sessions: ((.sessions // [])[:8]),
                      queue: ((.queue // [])[:5]),
                      spend: {member: ((.spend.member // [])[:5]), accounts: ((.spend.accounts // [])[:10])}}})' \
    <<<"$ev"
}

sentinelsvc_staged() {
  jq -c --arg home "$1" --arg wake "$SVC_WAKE_ID" --argjson boxes "$2" '{home: $home, wake: $wake, boxes: $boxes, findings: [.[].evidence]}'
}

# shellcheck disable=SC2034  # read by svc_pass
sentinelsvc_wake_extra() { SVC_WAKE_EXTRA=(); SVC_WAKE_NOTE=""; }
