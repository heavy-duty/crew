#!/usr/bin/env bash
# shared/test/maintain.sh — the engine runs each driver=crew repository's
# pinned ceremony (#985), offline.
#
# The runner itself (fleet-floor/server/floor/maintain.py: the maintainer's
# App token, the pin, the cached checkout per commit, a pass and its cursor, the
# tick, an outbox ask, the bus's accept hook) is tested by
# fleet-floor/test/maintain.py against a stub GitHub and a stub
# ceremony-maintain; this suite runs it, then the tick's door to it
# (shared/lib/host/maintain.sh) with the runner stubbed.
# The grep literals below are source text, `$` and all.
# shellcheck disable=SC2016
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export XDG_CONFIG_HOME="$TMP/xdg-empty"

# --- the runner ------------------------------------------------------------------
if out="$(python3 "$ROOT/fleet-floor/test/maintain.py" 2>&1)"; then r=ok; else r=FAILED; printf '%s\n' "$out" | grep -v '^ok ' ; fi
t runner-suite ok "$r"
t runner-suite-ran-its-assertions 1 "$(grep -c '^maintain: passed [1-9][0-9]*, failed 0$' <<<"$out")"

# --- the bus type rerun (fleet-floor/server/floor/rerun.py) ------------------------
if out="$(python3 "$ROOT/fleet-floor/test/rerun.py" 2>&1)"; then r=ok; else r=FAILED; printf '%s\n' "$out" | grep -v '^ok ' ; fi
t rerun-suite ok "$r"
t rerun-suite-ran-its-assertions 1 "$(grep -c '^rerun: passed [1-9][0-9]*, failed 0$' <<<"$out")"

# --- the bus type remedy, and role-service streams (floor/remedy.py, services.py) -
if out="$(python3 "$ROOT/fleet-floor/test/remedy.py" 2>&1)"; then r=ok; else r=FAILED; printf '%s\n' "$out" | grep -v '^ok ' ; fi
t remedy-suite ok "$r"
t remedy-suite-ran-its-assertions 1 "$(grep -c '^remedy: passed [1-9][0-9]*, failed 0$' <<<"$out")"

# --- the bus type diagnosis: the sentinel as a service (floor/diagnosis.py) -------
if out="$(python3 "$ROOT/fleet-floor/test/diagnosis.py" 2>&1)"; then r=ok; else r=FAILED; printf '%s\n' "$out" | grep -v '^ok ' ; fi
t diagnosis-suite ok "$r"
t diagnosis-suite-ran-its-assertions 1 "$(grep -c '^diagnosis: passed [1-9][0-9]*, failed 0$' <<<"$out")"

# --- the bus type merge-approved (fleet-floor/server/floor/merge.py) ---------------
if out="$(python3 "$ROOT/fleet-floor/test/merge.py" 2>&1)"; then r=ok; else r=FAILED; printf '%s\n' "$out" | grep -v '^ok ' ; fi
t merge-suite ok "$r"
t merge-suite-ran-its-assertions 1 "$(grep -c '^merge: passed [1-9][0-9]*, failed 0$' <<<"$out")"

# --- the release guard between ticks (fleet-floor/server/floor/releaseguard.py) -----
if out="$(python3 "$ROOT/fleet-floor/test/releaseguard.py" 2>&1)"; then r=ok; else r=FAILED; printf '%s\n' "$out" | grep -v '^ok ' ; fi
t releaseguard-suite ok "$r"
t releaseguard-suite-ran-its-assertions 1 "$(grep -c '^releaseguard: passed [1-9][0-9]*, failed 0$' <<<"$out")"

# --- the engine is down (fleet-floor/server/floor/maintain.py findings, sentinel.py) -
if out="$(python3 "$ROOT/fleet-floor/test/enginedown.py" 2>&1)"; then r=ok; else r=FAILED; printf '%s\n' "$out" | grep -v '^ok ' ; fi
t enginedown-suite ok "$r"
t enginedown-suite-ran-its-assertions 1 "$(grep -c '^enginedown: passed [1-9][0-9]*, failed 0$' <<<"$out")"

# --- the tick's door ------------------------------------------------------------------
HOST_STATE_DIR="$TMP/state"
HOST_JOB_LOG="$TMP/host-maintenance.log"
CREW_ROOT="$ROOT"
# shellcheck source=shared/lib/host/maintain.sh
source "$ROOT/shared/lib/host/maintain.sh"
CALLS="$TMP/calls"
APP=1
engine_configured() { [ "$APP" -eq 1 ]; }
maintain_py() { echo "$*" >>"$CALLS"; [ -z "${PY_FAIL:-}" ] || return 1; echo "  acme/site: maintain ..."; }

: >"$CALLS"
t tick-no-repositories-runs-nothing "" "$(tick_maintain 0 </dev/null; cat "$CALLS")"
: >"$CALLS"; APP=0
out="$(printf 'acme/site\nacme/old\n' | tick_maintain 0)"
t tick-no-app-is-said 1 "$(grep -c 'no GitHub App — no driver=crew repository is maintained' <<<"$out")"
t tick-no-app-runs-nothing "" "$(cat "$CALLS")"
: >"$CALLS"; APP=1
printf 'acme/site\n# a comment\nacme/old  # trailing\n\nacme/site\n' | tick_maintain 0 >/dev/null
t tick-runs-every-repository-once "tick acme/site acme/old" "$(cat "$CALLS")"
: >"$CALLS"
printf '@fleet alpha\nacme/site\nacme/site\n@fleet beta\nacme/site\nbeta/web # x\n@fleet empty\n' | tick_maintain 0 >/dev/null
t tick-names-each-fleet-with-its-repositories "tick --fleet alpha acme/site --fleet beta acme/site beta/web --fleet empty" "$(cat "$CALLS")"
: >"$CALLS"
printf '@fleet alpha\n@fleet beta\n' | tick_maintain 0 >/dev/null
t tick-fleets-without-repositories-run-nothing "" "$(cat "$CALLS")"
: >"$CALLS"
printf 'acme/site\n' | tick_maintain 1 >/dev/null
t tick-dry-run-is-passed-on "tick --dry-run acme/site" "$(cat "$CALLS")"
: >"$CALLS"; PY_FAIL=1
printf 'acme/site\n' | tick_maintain 0 >/dev/null; rc=$?
t tick-a-failed-maintain-never-fails-the-tick 0 "$rc"
unset PY_FAIL
: >"$HOST_JOB_LOG"
printf 'acme/site\n' | tick_maintain_logged 0 >/dev/null
t tick-logged-into-the-host-job-log 1 "$(grep -c 'acme/site: maintain' "$HOST_JOB_LOG")"
t tick-logged-start-and-end 2 "$(grep -cE 'maintain run (start|end)$' "$HOST_JOB_LOG")"

# --- yq: the host check, never this machine's own yq -------------------------------------
mkdir -p "$TMP/yq4" "$TMP/yq3" "$TMP/pyyq"
printf '#!/bin/sh\necho "yq (https://github.com/mikefarah/yq/) version v4.44.1"\n' >"$TMP/yq4/yq"
printf '#!/bin/sh\necho "yq (https://github.com/mikefarah/yq/) version 3.4.1"\n' >"$TMP/yq3/yq"
printf '#!/bin/sh\necho "yq 3.4.1"\n' >"$TMP/pyyq/yq"
chmod +x "$TMP/yq4/yq" "$TMP/yq3/yq" "$TMP/pyyq/yq"
SYS=/usr/sbin:/usr/bin:/sbin:/bin
t yq-v4-ok "" "$(maintain_yq_ok "$TMP/yq4:$SYS")"
t yq-missing-said "no yq on the PATH" "$(maintain_yq_ok "$TMP/empty")"
maintain_yq_ok "$TMP/yq3:$SYS" >/dev/null; t yq-mikefarah-v3-refused 1 "$?"
t yq-python-yq-refused "found 'yq 3.4.1'" "$(maintain_yq_ok "$TMP/pyyq:$SYS")"
t service-setup-warns-without-yq 1 "$(grep -c 'maintain_yq_ok "\$SERVICE_UNIT_PATH"' "$ROOT/shared/lib/host/service.sh")"

# --- its own unit: neither the tick nor its walk runs it ---------------------------------
tick_run_body="$(awk '/^tick_run\(\) \{/,/^}/' "$ROOT/cli/crew")"
t tick-run-holds-no-maintain 0 "$(grep -c tick_maintain <<<"$tick_run_body")"
cmd_tick_body="$(awk '/^cmd_tick\(\) \{/,/^}/' "$ROOT/cli/crew")"
t tick-runs-no-maintain 0 "$(grep -c tick_maintain <<<"$cmd_tick_body")"
walk_body="$(awk '/^fleet_walk\(\) \{/,/^}/' "$ROOT/cli/crew")"
t walk-runs-no-maintain 0 "$(grep -c tick_maintain <<<"$walk_body")"
maintain_body="$(awk '/^cmd_maintain\(\) \{/,/^}/' "$ROOT/cli/crew")"
t maintain-takes-no-host-lock 0 "$(grep -c host_job <<<"$maintain_body")"
t maintain-walks-the-scheduled-fleets 1 "$(grep -c 'tick_maintain_logged "\$dry" < <(fleet_walk_registries)' <<<"$maintain_body")"
t maintain-names-its-one-fleet 1 "$(grep -c 'tick_maintain_logged "\$dry" < <(echo "@fleet \$(this_fleet_id)"; production_registry)' <<<"$maintain_body")"
walk_reg_body="$(awk '/^fleet_walk_registries\(\) \{/,/^}/' "$ROOT/shared/lib/host/maintain.sh")"
t walk-registries-marks-each-fleet 1 "$(grep -c 'echo "@fleet \$id"' <<<"$walk_reg_body")"
t crew-sources-the-door 1 "$(grep -c '^source "\$CREW_ROOT/shared/lib/host/maintain.sh"$' "$ROOT/cli/crew")"
t floor-hands-accepted-messages-to-the-runner 1 "$(grep -c 'bus.Bus(on_accept=\[maintain.asks().from_message,$' "$ROOT/fleet-floor/server/floor/server.py")"
t floor-hands-rerun-asks-to-their-hook 1 "$(grep -c '^ *rerun.on_message,$' "$ROOT/fleet-floor/server/floor/server.py")"
t floor-hands-merge-approvals-to-their-hook 1 "$(grep -c '^ *merge.on_message\]).start().poke)$' "$ROOT/fleet-floor/server/floor/server.py")"
t floor-registers-the-rerun-type 1 "$(grep -c '^ *rerun.register()$' "$ROOT/fleet-floor/server/floor/server.py")"
t floor-registers-the-merge-approved-type 1 "$(grep -c '^ *merge.register()$' "$ROOT/fleet-floor/server/floor/server.py")"
t floor-recovers-both-kinds-of-ask 1 "$(grep -c '^ *for kind in (rerun, merge):$' "$ROOT/fleet-floor/server/floor/server.py")"

t floor-starts-the-release-guard-watch 1 "$(grep -c '^ *releaseguard.Watch().start()$' "$ROOT/fleet-floor/server/floor/server.py")"

suite_finish
