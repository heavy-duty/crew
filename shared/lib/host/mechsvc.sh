# shellcheck shell=bash
# shared/lib/host/mechsvc.sh — the mechanic as a service, from the host (#994
# part 2, PR B): its descriptor and hooks on the role-agnostic layer
# (shared/lib/host/rolesvc.sh, which holds the switch, the staging, the wake,
# the backoff, init, retire and the way back). Sourced by cli/crew after it.
#
# THE SWITCH: MECHANIC_SERVICE_BOX=<box> in the mechanic chair fleet's
# fleet.conf. Unset (the default), nothing here runs and the mechanic box
# answers diagnoses as it always has.
#
# WHAT IT ANSWERS: the open diagnoses on its home (needs-action, not
# remedied), read as the engine's App. They are staged as diagnoses.json
# ({home, boxes, diagnoses: [{number, title, body}]}), the host's own copy
# beside it (mechanic-staged.json, what floor/remedy.py checks every remedy
# against). It is woken once per set (their number and updatedAt), with the
# host's MECHANIC_AUTONOMY (`--autonomy propose|ring1`). The floor of the
# mechanic fleet collects its outbox and posts each remedy as the engine's
# App (PR A); remedy_pass runs it as before.
#
# THE WAKE, as rolesvc.sh runs it:
#
#     box exec BOX -- /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 \
#       /usr/sbin/runuser -u crew-svc-mechanic-host -- \
#       /opt/crew/shared/bin/crew-service-wake.sh mechanic host --autonomy <propose|ring1>

# shellcheck disable=SC2034  # the descriptor, read by rolesvc.sh
svc_role_mechanic() {
  SVC_IN=diagnoses; SVC_ONE=diagnosis; SVC_OUT=remedies; SVC_STAGE=diagnoses.json
  SVC_LIST_JQ='[.diagnoses[].number | "#\(.)"] | join(" ")'
}

mechsvc_gh() { remedy_gh "$@"; }   # the board, as the engine's App (the suite's seam)

mechanicsvc_prime() { engine_prime "$1" >/dev/null 2>&1 || true; }
mechanicsvc_unreadable() { echo "$1 could not be read"; }
mechanicsvc_none() { echo "no diagnosis waits ($1)"; }

# mechanicsvc_items HOME — the open diagnoses on HOME that wait for a remedy
# (needs-action, not remedied), as a JSON array; 1 when unreadable.
mechanicsvc_items() {
  mechsvc_gh issue list -R "$1" --state open --label needs-action --limit 50 \
    --json number,title,body,labels,updatedAt \
    --jq '[.[] | select([.labels[].name] | index("remedied") | not) | {key: [.number, .updatedAt], label: "#\(.number)", number, title, body}]' 2>/dev/null
}

# mechanicsvc_staged HOME BOXES — what the wake reads (stdin: the items).
mechanicsvc_staged() {
  jq -c --arg home "$1" --argjson boxes "$2" \
    '{home: $home, boxes: $boxes, diagnoses: [.[] | {number, title, body}]}'
}

# The host's MECHANIC_AUTONOMY, passed on (a policy that cannot be read: propose).
# shellcheck disable=SC2034  # read by svc_pass
mechanicsvc_wake_extra() {
  local auto
  auto="$(policy_value MECHANIC_AUTONOMY)"
  [ "$auto" = ring1 ] || auto=propose
  SVC_WAKE_EXTRA=(--autonomy "$auto"); SVC_WAKE_NOTE="$auto"
}

# --- the names the rest of crew calls (sched.sh, cli/crew) ----------------------
mechsvc_mdir() { svc_dir_of mechanic; }
mechsvc_box() { svc_box mechanic "$@"; }
mechsvc_killmode_why() { svc_killmode_why; }
mechsvc_pass() { svc_pass mechanic "$@"; }
mechsvc_standdown() { svc_standdown mechanic "$@"; }
mechsvc_init() { svc_init mechanic "$@"; }
mechsvc_retire() { svc_retire mechanic "$@"; }
mechsvc_status() { svc_status mechanic "$@"; }
mechsvc_retry() { svc_retry mechanic "$@"; }
mechsvc_off() { svc_off mechanic "$@"; }
