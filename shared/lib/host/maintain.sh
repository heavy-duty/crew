# shared/lib/host/maintain.sh — `crew maintain`: the engine runs each
# driver=crew repository's pinned ceremony, on its own timer (#985).
#
# A repository whose .github/labels.conf says driver=crew hands its labels,
# reruns, merges and release guard to crew's engine: every five minutes its
# pinned ceremony's `ceremony-maintain --repo` runs, from the cursor the last
# pass printed. fleet-floor/server/floor/maintain.py is the runner (the floor
# runs the same module for an outbox ask); this is the CLI's door to it.
#
# NEVER INSIDE THE TICK. crew-maintain.timer fires `crew maintain` two
# minutes off crew-tick's grid, as its own oneshot: waking never waits on
# GitHub, systemd never starts a second one while one runs, and the host
# maintenance lock is never taken here. The runner keeps a deadline under the
# five minutes, takes only the per-repository locks, and skips a step while
# the last still runs (a hand-run beside the timer's).
#
# shellcheck shell=bash

maintain_py() {
  CREW_HOST_STATE_DIR="$HOST_STATE_DIR" python3 "${CREW_MAINTAIN_PY:-$CREW_ROOT/fleet-floor/server/floor/maintain.py}" "$@"
}

# tick_maintain DRY_RUN — repositories on stdin, one per line, each fleet's
# after an `@fleet ID` line: a ceremony-maintain pass for each that is
# driver=crew. The fleets go to the runner too (`--fleet ID`), so each
# fleet's step is noted as its own for the engine-down alert. Its failures
# are said and never fail the tick. A host with no App says so once, and
# runs nothing.
tick_maintain() {
  local dry="$1" repos a n=0 skip=0
  mapfile -t repos < <(awk 'NF && $1 !~ /^#/ {
      if ($1 == "@fleet") { f = $0; sub(/^[[:space:]]*@fleet[[:space:]]+/, "", f); print "--fleet"; print f; next }
      if (!seen[f SUBSEP $1]++) print $1 }')
  for a in "${repos[@]}"; do
    if [ "$skip" -eq 1 ]; then skip=0; elif [ "$a" = --fleet ]; then skip=1; else n=$((n + 1)); fi
  done
  [ "$n" -gt 0 ] || return 0
  if ! engine_configured; then
    echo "  maintain: the engine has no GitHub App — no driver=crew repository is maintained (crew engine set)"
    return 0
  fi
  if [ "$dry" -eq 1 ]; then
    maintain_py tick --dry-run "${repos[@]}" || true
  else
    maintain_py tick "${repos[@]}" || true
  fi
}

# tick_maintain_logged DRY_RUN — tick_maintain, its lines also appended to the
# host job log (outside the lock: appends, never a rotation).
tick_maintain_logged() {
  local dry="$1"
  { echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') maintain run start"
    tick_maintain "$dry"
    echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') maintain run end"
  } 2>&1 | tee -a "$HOST_JOB_LOG"
  return 0
}

# fleet_walk_registries — every scheduled fleet's work registry (a fleet off
# the host schedule is not maintained by the timer; `crew maintain --fleet`
# still reaches it).
fleet_walk_registries() {
  local id dir
  while IFS=$'\t' read -r id dir; do
    [ -n "$id" ] || continue
    ! grep -qE '^[[:space:]]*HOST_SCHEDULE=["'"'"']?off' "$dir/fleet.conf" 2>/dev/null || continue
    echo "@fleet $id"
    # A fleet whose repository is not settled (#1014) is skipped and SAID —
    # on stderr, beside the run's own lines — never dropped in silence.
    if [ -n "$(fleet_repo_problem "$dir" "$dir/fleet.conf")" ] || [ -z "$(fleet_repo_of "$dir")" ]; then
      echo "maintain: fleet $id skipped — $(fleet_repo_missing "$dir")" >&2
      continue
    fi
    fleet_repo_of "$dir"
  done < <(fleet_dirs)
}

# maintain_yq_ok [PATH] — 0 when PATH's yq is mikefarah's v4, which ceremony's
# labels-scope needs on the engine host. Prints what it found otherwise.
maintain_yq_ok() {
  local said
  said="$(PATH="${1:-$PATH}" yq --version 2>&1)" || { echo "no yq on the PATH"; return 1; }
  if grep -q mikefarah <<<"$said" && grep -qE '\bversion v?4\.[0-9]+' <<<"$said"; then return 0; fi
  echo "found '$(head -n1 <<<"$said" | cut -c1-80)'"
  return 1
}
