#!/usr/bin/env bash
# shared/test/cli-world.sh — the CLI half of Fleet World (#932), offline:
# `crew box rm` (discharge), `crew fleet rm` (demolish), `crew queue` and
# `crew queue reject`, `crew init --fleet <id> --repo`, and the two rules the
# world rests on — one repository per fleet, one role per member — refused
# for new lines and reported for legacy ones.
#
# The host is fleet-floor's stub box (it deletes, and logs every call), under
# a fixture data dir with its own fleet index. Nothing real is touched.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
CLI="$ROOT/cli/crew"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
unset CREW_FLEET CREW_FLEETS_DIR CREW_ROSTER CREW_FLOOR_STORE CREW_FLEET_WALK CREW_FLOOR_JOB_ID
export XDG_CONFIG_HOME="$TMP/xdg-empty"
export CREW_HOST_STATE_DIR="$TMP/hoststate"
export CREW_DATA_DIR="$TMP/data" CREW_ETC_DIR="$TMP/etc"
SHIM="$TMP/shim"
mkdir -p "$XDG_CONFIG_HOME" "$SHIM" "$TMP/etc" "$CREW_HOST_STATE_DIR"
ln -s "$ROOT/fleet-floor/test/stub-box" "$SHIM/box"
export FLOOR_FIXTURE="$TMP/boxes.txt" FLOOR_CALLS="$TMP/calls.log" FLOOR_STATE="$TMP/boxstate"
printf 'cw-build running healthy\ncw-rev stopped healthy\ncw-other running healthy\nstray running healthy\n' >"$FLOOR_FIXTURE"
: >"$FLOOR_CALLS"
export PATH="$SHIM:$PATH"
crew() { bash "$CLI" "$@"; }
capture() { OUT="$(crew "$@" 2>&1 </dev/null)"; RC=$?; }
FLEETS="$TMP/data/fleets"
rm_calls() { grep -E '^rm ' "$FLOOR_CALLS" | paste -sd'|' -; }

# --- init --fleet --repo: one fleet, one repository ---------------------------------
capture init --fleet cw --repo acme/site
t init-repo-exits-0 0 "$RC"
t init-repo-is-the-fleet-repo "FLEET_REPO=acme/site" "$(grep '^FLEET_REPO=' "$FLEETS/cw/fleet.conf")"
t init-repo-says-so 1 "$(grep -c "fleet 'cw' works acme/site" <<<"$OUT")"
capture init --fleet cw2 --repo 'not a repo'
t init-repo-must-be-owner-repo 2 "$RC"
capture init "$TMP/plain" --repo acme/site
t init-repo-goes-with-fleet 2 "$RC"
printf 'cw-build claude builder\ncw-rev codex reviewer\n' >>"$FLEETS/cw/fleet.roster"
crew init --fleet other --repo acme/other >/dev/null 2>&1
printf 'cw-other claude triage\n' >>"$FLEETS/other/fleet.roster"

# --- one role per member: refused new, reported old ------------------------------------
capture --fleet cw new --role builder,reviewer --agent claude --name cw-two
t new-two-roles-refused-in-a-project-fleet 2 "$RC"
t new-two-roles-named 1 "$(grep -c 'one role per member (--role builder,reviewer)' <<<"$OUT")"
capture --fleet cw hire cw-build --role builder,reviewer --agent claude
t hire-two-roles-refused-in-a-project-fleet 2 "$RC"
printf 'cw-legacy claude builder,reviewer\n' >>"$FLEETS/cw/fleet.roster"
capture --fleet cw up --dry-run
t up-reports-a-legacy-two-role-line 1 "$(grep -c '^warning: cw-legacy names several roles (builder,reviewer)' <<<"$OUT")"
t up-still-plans-the-fleet 1 "$(grep -c '^cw-build: ' <<<"$OUT")"
sed -i '/^cw-legacy /d' "$FLEETS/cw/fleet.roster"
capture --fleet cw up --dry-run
t up-quiet-when-the-rules-hold 0 "$(grep -c '^warning: ' <<<"$OUT")"
# A fixture definition outside the index keeps the older rules (not drawn by the world).
mkdir -p "$TMP/fixture"; cp "$FLEETS/cw/fleet.conf" "$TMP/fixture/"
printf 'fx claude builder,reviewer\n' >"$TMP/fixture/fleet.roster"
OUT="$(CREW_CONFIG_DIR="$TMP/fixture" bash "$CLI" up --dry-run 2>&1 </dev/null)"
t fixture-outside-the-index-is-not-reported 0 "$(grep -c '^warning: ' <<<"$OUT")"

# --- crew box rm -----------------------------------------------------------------------
capture box
t box-needs-a-subcommand 2 "$RC"
capture box rm
t box-rm-needs-a-box 2 "$RC"
capture box rm stray --yes
t box-rm-refuses-an-off-roster-box 1 "$RC"
t box-rm-says-why 1 "$(grep -c 'not on any fleet.s roster on this host' <<<"$OUT")"
t box-rm-off-roster-deleted-nothing "" "$(rm_calls)"
capture box rm cw-build
t box-rm-without-a-terminal-or-yes-is-2 2 "$RC"
t box-rm-unconfirmed-deleted-nothing "" "$(rm_calls)"
mkdir -p "$FLEETS/cw/store/logout"
: >"$FLEETS/cw/store/logout/cw-build.gh"
# Several fleets, none named: box rm finds the member's own fleet.
capture box rm cw-build --yes
t box-rm-exits-0 0 "$RC"
t box-rm-stops-then-deletes "rm --force cw-build" "$(rm_calls)"
t box-rm-stopped-it-first 1 "$(grep -c '^down cw-build' "$FLOOR_CALLS")"
t box-rm-removes-the-roster-line 0 "$(grep -c '^cw-build ' "$FLEETS/cw/fleet.roster")"
t box-rm-keeps-the-other-lines 1 "$(grep -c '^cw-rev ' "$FLEETS/cw/fleet.roster")"
t box-rm-journals-it 1 "$(grep -c 'roster box-rm actor=cli:.* removed=cw-build' "$FLEETS/cw/.roster-journal.log")"
t box-rm-clears-logouts "no" "$([ -e "$FLEETS/cw/store/logout/cw-build.gh" ] && echo yes || echo no)"
t box-rm-runs-under-the-host-lock 1 "$(grep -c 'box-rm run start' "$CREW_HOST_STATE_DIR/host-maintenance.log")"
: >"$FLOOR_CALLS"
capture --fleet cw box rm cw-rev --yes
t box-rm-a-stopped-box-is-not-stopped-again "0 rm --force cw-rev" "$(grep -c '^down ' "$FLOOR_CALLS") $(rm_calls)"
# A box whose delete fails keeps its line: nothing half-forgotten.
printf 'cw-keep claude builder\n' >>"$FLEETS/cw/fleet.roster"
printf 'cw-keep stopped healthy\n' >>"$FLOOR_FIXTURE"
: >"$FLOOR_STATE/cw-keep.rmfail"
capture --fleet cw box rm cw-keep --yes
t box-rm-a-failed-delete-is-1 1 "$RC"
t box-rm-a-failed-delete-keeps-the-line 1 "$(grep -c '^cw-keep ' "$FLEETS/cw/fleet.roster")"
rm -f "$FLOOR_STATE/cw-keep.rmfail"
# The floor's own job (its id in CREW_FLOOR_JOB_ID) is not a job in its way.
printf '{"id":"j1","state":"running","box":"cw-keep","fleet":"cw","argv":["up","cw-keep"],"floor_pid":%s}\n' "$$" \
  >"$CREW_HOST_STATE_DIR/floor-job.json"
capture --fleet cw box rm cw-keep --yes
t box-rm-refuses-while-the-floor-works-on-it 1 "$(grep -c "the floor is running 'crew up cw-keep'" <<<"$OUT")"
OUT="$(CREW_FLOOR_JOB_ID=j1 bash "$CLI" --fleet cw box rm cw-keep --yes 2>&1 </dev/null)"; RC=$?
t box-rm-the-floors-own-job-is-not-in-its-way 0 "$RC"
rm -f "$CREW_HOST_STATE_DIR/floor-job.json"
# A box already gone: crew clears what it holds, and says so.
printf 'cw-ghost claude builder\n' >>"$FLEETS/cw/fleet.roster"
capture --fleet cw box rm cw-ghost --yes
t box-rm-a-box-already-gone-clears-its-line "0 0" "$RC $(grep -c '^cw-ghost ' "$FLEETS/cw/fleet.roster")"

# --- crew fleet rm ----------------------------------------------------------------------
capture fleet
t fleet-needs-a-subcommand 2 "$RC"
capture fleet rm other --yes
t fleet-rm-refuses-while-the-roster-names-members 1 "$RC"
t fleet-rm-names-them 1 "$(grep -c 'its roster still names cw-other' <<<"$OUT")"
capture fleet rm nosuch --yes
t fleet-rm-an-unknown-fleet-is-1 1 "$RC"
capture fleet rm cw
t fleet-rm-without-a-terminal-or-yes-is-2 2 "$RC"
capture fleet rm cw --chair --yes
t fleet-rm-chair-is-for-chairs 2 "$RC"
capture fleet rm cw --yes
t fleet-rm-an-empty-fleet "0 no" "$RC $([ -e "$FLEETS/cw" ] && echo yes || echo no)"
t fleet-rm-is-logged 1 "$(grep -c 'fleet cw deleted by cli:' "$CREW_HOST_STATE_DIR/host-maintenance.log")"
for c in planner sentinel; do
  mkdir -p "$FLEETS/$c"; cp "$ROOT"/examples/fleet.conf "$FLEETS/$c/"; printf '# chair\n' >"$FLEETS/$c/fleet.roster"
done
capture fleet rm planner --yes
t fleet-rm-a-chair-needs-chair 1 "$RC"
capture fleet rm planner --chair --yes
t fleet-rm-chairs-come-down-last-built-first 1 "$(grep -c 'the sentinel still stands' <<<"$OUT")"
capture fleet rm sentinel --chair --yes
t fleet-rm-the-last-built-chair "0 no" "$RC $([ -e "$FLEETS/sentinel" ] && echo yes || echo no)"
capture fleet rm planner --chair --yes
t fleet-rm-then-the-planner 0 "$RC"

# --- crew queue ------------------------------------------------------------------------
capture queue --json
t queue-json-parses 1 "$(jq -e '.items | type == "array"' <<<"$OUT" >/dev/null 2>&1 && echo 1 || echo 0)"
capture queue reject
t queue-reject-needs-a-source-and-ref 2 "$RC"
capture queue reject nobody 3
t queue-reject-an-unknown-source-is-2 2 "$RC"
capture queue reject planner 12
t queue-reject-with-no-planner-is-1 "1 1" "$RC $(grep -c 'no planner on this host' <<<"$OUT")"
capture queue reject sentinel silent:nobody --reason 'not now'
t queue-reject-a-finding-that-is-not-open-is-1 1 "$RC"
capture queue bogus
t queue-unknown-subcommand-is-2 2 "$RC"

suite_finish
