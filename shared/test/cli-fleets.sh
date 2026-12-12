#!/usr/bin/env bash
# shared/test/cli-fleets.sh — several fleets on one host (#814) and the
# one-member `crew up <box>` the floor's Create runs (#815), offline.
#
# The host is a shim: `box` answers a fixed inventory and logs every call, `gh`
# answers one board. Two fleet definitions sit where the CLI looks for them —
# two fleets in the service's index (`dev` and `lf`, under a fixture data dir)
# (~/.config/crew/fleets/lf) — and every row reads what the CLI printed and
# which box calls it made.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
CLI="$ROOT/cli/crew"
# shellcheck source=shared/lib/platform.sh
source "$ROOT/shared/lib/platform.sh"
export CREW_PLATFORM_BOX_MIN
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
unset CREW_FLEET CREW_FLEETS_DIR CREW_ROSTER CREW_FLOOR_STORE CREW_FLEET_WALK
# Empty at the start, as every suite's is; the fleets below are made in it.
export XDG_CONFIG_HOME="$TMP/xdg-empty"
export CREW_HOST_STATE_DIR="$TMP/hoststate"
SHIM="$TMP/shim"; STATE="$TMP/state"
mkdir -p "$XDG_CONFIG_HOME" "$SHIM" "$STATE"
export CF_STATE="$STATE"

# The host: alpha and beta (the dev fleet's) and floor1 exist; floor2 does
# not. A box's state is <box>.state (running when absent).
cat >"$SHIM/box" <<'EOF'
#!/usr/bin/env bash
set -u
cmd="${1:-}"; shift || true
printf '%s %s\n' "$cmd" "${1:-}" >>"$CF_STATE/calls"
boxes="alpha beta floor1 ${CF_EXTRA_BOXES:-}"
state_of() { cat "$CF_STATE/$1.state" 2>/dev/null || echo running; }
case "$cmd" in
  --version|-V) printf 'box %s (/opt/box/versions/%s)\n' "$CREW_PLATFORM_BOX_MIN" "$CREW_PLATFORM_BOX_MIN" ;;
  list)
    if [ "${1:-}" = --json ]; then
      printf '['; sep=""
      for n in $boxes; do printf '%s{"name":"%s","state":"%s"}' "$sep" "$n" "$(state_of "$n")"; sep=,; done
      printf ']\n'
    else printf 'NAME\n'; printf '%s\n' $boxes; fi ;;
  info)
    case " $boxes " in *" $1 "*) printf '[{"name":"%s","status":"%s"}]\n' "$1" "$(state_of "$1")" ;; *) exit 1 ;; esac ;;
  start) echo running >"$CF_STATE/$1.state" ;;
  exec) exit 1 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$SHIM/box"
cat >"$SHIM/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "auth status") exit 0 ;;
  "issue list") printf 'I 14 2026-10-23T08:00:00Z needs-triage -\n' ;;
  "pr list") : ;;
  "api graphql") : ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$SHIM/gh"
export PATH="$SHIM:$PATH"
crew() { bash "$CLI" "$@"; }
capture() { OUT="$(crew "$@" 2>&1)"; RC=$?; }
calls() { grep -c "^$1" "$STATE/calls" 2>/dev/null || true; }
FLEETS="$TMP/data/fleets"
export CREW_DATA_DIR="$TMP/data" CREW_ETC_DIR="$TMP/etc"

# --- init --fleet: a new, EMPTY fleet in the index ----------------------------
capture init --fleet lf
t init-fleet-exits-0 0 "$RC"
t init-fleet-names-the-directory 1 "$(grep -c "initialized fleet 'lf': $FLEETS/lf (no members yet)" <<<"$OUT")"
t init-fleet-roster-has-no-member 0 "$(grep -cvE '^[[:space:]]*(#|$)' "$FLEETS/lf/fleet.roster")"
t init-fleet-roster-keeps-the-header 1 "$([ -s "$FLEETS/lf/fleet.roster" ] && echo 1 || echo 0)"
t init-fleet-repo-is-the-shipped-empty-one 'FLEET_REPO=""' "$(grep '^FLEET_REPO=' "$FLEETS/lf/fleet.conf")"
t init-fleet-writes-no-repos-txt no "$([ -e "$FLEETS/lf/repos.txt" ] && echo yes || echo no)"
cf_have=0; for cf_f in fleet.conf notify-repos.txt doctrine.conf; do [ ! -f "$FLEETS/lf/$cf_f" ] || cf_have=$((cf_have + 1)); done
t init-fleet-carries-the-whole-definition 3 "$cf_have"
capture init --fleet lf
t init-fleet-refuses-an-existing-fleet 1 "$RC"
t init-fleet-refusal-names-it 1 "$(grep -c "refusing to overwrite existing fleet 'lf'" <<<"$OUT")"
capture init --fleet Bad_Id
t init-fleet-bad-id-is-2 2 "$RC"
capture init --fleet ok "$TMP/somewhere"
t init-fleet-takes-no-directory 2 "$RC"
capture --fleet
t fleet-flag-needs-a-value 2 "$RC"

# --- one fleet on the host is selected; the caller's home is never read (#822) ----
printf 'floor1 claude triage\nfloor2 claude triage\n' >>"$FLEETS/lf/fleet.roster"
mkdir -p "$XDG_CONFIG_HOME/crew"; cp "$ROOT"/examples/fleet.conf "$XDG_CONFIG_HOME/crew/"
printf 'homeonly claude builder\n' >"$XDG_CONFIG_HOME/crew/fleet.roster"
capture up --dry-run
t one-fleet-host-resolves-it 1 "$(grep -c '^floor1: WOULD' <<<"$OUT")"
t one-fleet-host-is-not-the-examples 0 "$(grep -c 'NO operator fleet definition' <<<"$OUT")"
t the-callers-home-config-is-never-read 0 "$(grep -c '^homeonly' <<<"$OUT")"
capture init
t plain-init-needs-a-directory 2 "$RC"
t plain-init-names-the-fleet-form 1 "$(grep -c 'crew init --fleet <id>' <<<"$OUT")"

# --- a second fleet: dev, with alpha and beta --------------------------------------
capture init --fleet dev
printf 'alpha claude builder\nbeta codex reviewer\n' >>"$FLEETS/dev/fleet.roster"

# --- selection: --fleet anywhere, --fleet=, CREW_FLEET ----------------------------
capture up --dry-run
t several-fleets-and-none-named-is-2 2 "$RC"
t several-fleets-are-named 1 "$(grep -c '2 fleets on this host (dev lf): name one with --fleet <id>' <<<"$OUT")"
# The floor's logins are the host's, not a fleet's (#923): with several
# fleets, `crew operator` needs no --fleet (the rc29 drill's service leg).
capture operator list
t operator-is-host-wide-with-several-fleets "0 0" "$RC $(grep -c 'name one with --fleet' <<<"$OUT")"
capture --fleet dev up --dry-run
t fleet-dev-is-dev 1 "$(grep -c '^alpha: ' <<<"$OUT")"
t fleet-dev-reads-no-lf-member 0 "$(grep -c '^floor' <<<"$OUT")"
capture --fleet lf up --dry-run
t fleet-before-the-verb-selects-it "2 0" "$(grep -oE '^floor[12]: ' <<<"$OUT" | sort -u | grep -c .) $(grep -c '^alpha' <<<"$OUT")"
capture up --dry-run --fleet lf
t fleet-after-the-verb-selects-it 2 "$(grep -oE '^floor[12]: ' <<<"$OUT" | sort -u | grep -c .)"
capture up --dry-run --fleet=lf
t fleet-equals-form-selects-it 2 "$(grep -oE '^floor[12]: ' <<<"$OUT" | sort -u | grep -c .)"
OUT="$(CREW_FLEET=lf bash "$CLI" up --dry-run 2>&1)"
t crew-fleet-env-selects-it 2 "$(grep -oE '^floor[12]: ' <<<"$OUT" | sort -u | grep -c .)"
OUT="$(CREW_FLEET=lf bash "$CLI" --fleet dev up --dry-run 2>&1)"
t fleet-flag-beats-the-env 1 "$(grep -c '^alpha: ' <<<"$OUT")"
capture --fleet nope up --dry-run
t unknown-fleet-is-1 1 "$RC"
t unknown-fleet-says-how-to-make-it 1 "$(grep -c "no fleet 'nope' in $FLEETS .*crew init --fleet nope" <<<"$OUT")"
capture --fleet NOPE up --dry-run
t invalid-fleet-id-is-2 2 "$RC"

# --- crew up <box>: one member, and only it ---------------------------------------
capture --fleet lf up floor2 --dry-run
t up-box-plans-that-member "1 1" "$(grep -c '^floor2: WOULD create' <<<"$OUT") $(grep -c '^floor2: WOULD hire' <<<"$OUT")"
t up-box-plans-no-other-member 0 "$(grep -c '^floor1' <<<"$OUT")"
t up-box-summary-counts-one 1 "$(grep -c '^up --dry-run: 1 would be created, 0 started, 1 hired$' <<<"$OUT")"
capture --fleet lf up --dry-run floor2
t up-box-in-either-order 1 "$(grep -c '^floor2: WOULD create' <<<"$OUT")"
capture --fleet lf up alpha --dry-run
t up-box-refuses-a-non-member 1 "$RC"
t up-box-refusal-names-the-roster 1 "$(grep -c "'alpha' is not a member of this fleet's roster" <<<"$OUT")"
capture --fleet lf up floor1 floor2
t up-box-takes-one-member 2 "$RC"
echo stopped >"$STATE/floor1.state"; : >"$STATE/calls"
capture --fleet lf up floor1
t up-box-starts-only-that-member "1 0 0" "$(calls 'start floor1') $(calls 'start alpha') $(calls 'new ')"
t up-box-off-roster-list-names-the-owning-fleet 1 "$(grep -cx '  alpha  (fleet dev)' <<<"$OUT")"
rm -f "$STATE/floor1.state"

# --- a box belongs to exactly one fleet --------------------------------------------
printf 'alpha claude builder\n' >>"$FLEETS/lf/fleet.roster"
capture --fleet lf up --dry-run
t foreign-box-dry-run-would-refuse 1 "$(grep -c "^alpha: WOULD REFUSE — fleet 'dev' on this host already lists it" <<<"$OUT")"
t foreign-box-dry-run-plans-nothing-for-it 0 "$(grep -c '^alpha: WOULD hire' <<<"$OUT")"
: >"$STATE/calls"
capture --fleet lf up alpha
t foreign-box-up-is-1 1 "$RC"
t foreign-box-up-says-refused 1 "$(grep -c "^alpha: REFUSED — fleet 'dev' on this host already lists it" <<<"$OUT")"
t foreign-box-up-touches-nothing "0 0" "$(calls 'start alpha') $(calls 'new alpha')"
capture --fleet lf hire alpha
t foreign-box-hire-is-1 1 "$RC"
t foreign-box-hire-names-the-fleet 1 "$(grep -c "crew hire refuses alpha: fleet 'dev' on this host already lists it" <<<"$OUT")"
capture --fleet lf hire-all
t foreign-box-hire-all-refuses-it 1 "$(grep -c "^alpha: REFUSED — fleet 'dev'" <<<"$OUT")"
# Symmetric: once a hand edit puts a box in two rosters, NEITHER fleet may hire
# it — the dev fleet is refused naming lf, as lf was refused naming it.
capture --fleet dev hire alpha
t two-rosters-refuse-from-both-sides 1 "$(grep -c "crew hire refuses alpha: fleet 'lf' on this host already lists it" <<<"$OUT")"
sed -i '/^alpha /d' "$FLEETS/lf/fleet.roster"

# --- the host schedule walks every fleet --------------------------------------------
capture tick --dry-run
t walk-tick-visits-the-dev-fleet 1 "$(grep -c "^== fleet dev ($FLEETS/dev)$" <<<"$OUT")"
t walk-tick-visits-the-index-fleet 1 "$(grep -c "^== fleet lf ($FLEETS/lf)$" <<<"$OUT")"
t walk-tick-runs-one-tick-per-fleet 2 "$(grep -c '^tick: started' <<<"$OUT")"
capture --fleet lf tick --dry-run
t an-explicit-fleet-is-not-walked 0 "$(grep -c '^== fleet' <<<"$OUT")"
OUT="$(CREW_CONFIG_DIR="$FLEETS/lf" bash "$CLI" tick --dry-run 2>&1)"
t an-explicit-config-dir-is-not-walked 0 "$(grep -c '^== fleet' <<<"$OUT")"
capture restart nosuchbox
t restart-without-all-is-not-walked 0 "$(grep -c '^== fleet' <<<"$OUT")"
echo 'HOST_SCHEDULE=off' >>"$FLEETS/dev/fleet.conf"
capture tick --dry-run
t walk-skips-a-fleet-off-the-schedule 1 "$(grep -c '^== fleet dev: off the host schedule (HOST_SCHEDULE=off in ' <<<"$OUT")"
t walk-off-the-schedule-runs-no-tick-there 1 "$(grep -c '^tick: started' <<<"$OUT")"
capture --fleet dev tick --dry-run
t an-explicit-fleet-runs-even-off-the-schedule 1 "$(grep -c '^tick: started' <<<"$OUT")"
sed -i '/^HOST_SCHEDULE=off$/d' "$FLEETS/dev/fleet.conf"

# --- the host's budget across fleets (#935) -----------------------------------------
# alpha and beta (dev; builder and reviewer, m: 4 cpu, 8 GiB each) run; lf's
# triage member floor1 (s: 2 cpu, 4 GiB) is stopped and the board gives triage
# a reason to wake. One host pass weighs every fleet's awake boxes.
echo 'FLEET_REPO=o/r' >>"$FLEETS/lf/fleet.conf"
echo stopped >"$STATE/floor1.state"
sed -i '/^floor2 /d' "$FLEETS/lf/fleet.roster"
export CREW_HOST_CPUS=16 CREW_HOST_MEM_AVAILABLE_BYTES=$((64 * 1024 ** 3))
# 24 GiB less the 2 GiB reserve and its 10%: 19.6 GiB for boxes. 16 are awake
# and floor1 asks 4: held, by memory, not by a count.
export CREW_HOST_MEM_BYTES=$((24 * 1024 ** 3))
capture --fleet lf tick --dry-run
t host-pass-weighs-every-fleets-awake-memory 1 "$(grep -c '^host: memory 16GiB of 19GiB awake (2 boxes) · cpu 8 of 32$' <<<"$OUT")"
t host-memory-holds-the-member 1 "$(grep -c '^  floor1: held — memory: 16GiB of 19GiB awake, it needs 4GiB; why=triage#o/r#14,board#o/r$' <<<"$OUT")"
export CREW_HOST_MEM_BYTES=$((32 * 1024 ** 3))
capture --fleet lf tick --dry-run
t host-memory-with-room-starts-it 1 "$(grep -c '^  floor1: starting why=' <<<"$OUT")"
t host-a-count-is-no-longer-the-default 0 "$(grep -c 'host cap' <<<"$OUT")"
# The host's own ceiling, from host.conf.
capture policy set HOST_MAX_RUNNING=2
t policy-set-exits-0 0 "$RC"
t policy-set-writes-host-conf 1 "$(grep -c '^HOST_MAX_RUNNING="2"$' "$CREW_HOST_STATE_DIR/host.conf")"
capture --fleet lf tick --dry-run
t host-cap-holds-the-member 1 "$(grep -c '^  floor1: held — host cap: 2 of 2 boxes running across the host.s fleets; why=' <<<"$OUT")"
t host-line-names-the-ceiling 1 "$(grep -c '· at most 2 boxes$' <<<"$OUT")"
capture policy set HOST_MAX_RUNNING=
capture --fleet lf tick --dry-run
t policy-cleared-starts-it 1 "$(grep -c '^  floor1: starting why=' <<<"$OUT")"
# A fleet's own HOST_MAX_RUNNING (before host.conf) stands in, and is said.
echo 'HOST_MAX_RUNNING=2' >>"$FLEETS/lf/fleet.conf"
capture --fleet lf tick --dry-run
t legacy-fleet-cap-still-holds 1 "$(grep -c '^  floor1: held — host cap: 2 of 2' <<<"$OUT")"
t legacy-fleet-cap-is-said 1 "$(grep -c "HOST_MAX_RUNNING=2 is fleet lf's own setting standing in for the host's" <<<"$OUT")"
# A box another fleet's operator holds counts while it still holds its memory
# — running, as this fleet's own count reads it (#898) — and not once stopped.
mkdir -p "$FLEETS/dev/store/paused"; : >"$FLEETS/dev/store/paused/alpha"
capture --fleet lf tick --dry-run
t host-cap-a-held-box-elsewhere-still-running-counts 1 "$(grep -c '^  floor1: held — host cap: 2 of 2' <<<"$OUT")"
echo stopped >"$STATE/alpha.state"
capture --fleet lf tick --dry-run
t host-cap-a-held-box-elsewhere-once-stopped-does-not-count 1 "$(grep -c '^  floor1: starting why=' <<<"$OUT")"
rm -f "$STATE/alpha.state" "$FLEETS/dev/store/paused/alpha"
sed -i '/^HOST_MAX_RUNNING=2$/d' "$FLEETS/lf/fleet.conf"
# The walk: one host pass after every fleet's, its candidates from both.
capture tick --dry-run
t walk-ends-in-one-host-pass 1 "$(grep -c '^== host$' <<<"$OUT")"
t walk-fleet-passes-hand-candidates-to-the-host 1 "$(grep -c 'candidates 1 for the host' <<<"$OUT")"
t walk-host-pass-starts-it 1 "$(grep -c '^  floor1: starting why=' <<<"$OUT")"
# crew policy reads back, and refuses what a key does not take.
capture policy
t policy-shows-the-budget 1 "$(grep -c '^budget: memory ' <<<"$OUT")"
capture policy set HOST_CPU_RATIO_PCT=abc
t policy-refuses-a-bad-value 2 "$RC"
capture policy set NOPE=1
t policy-refuses-an-unknown-key 2 "$RC"
capture policy --json
t policy-json-parses 1 "$(jq -e '.budget.memory_bytes > 0' <<<"$OUT" >/dev/null && echo 1 || echo 0)"

# --- one repository per fleet (#1014) -------------------------------------------
# FLEET_REPO in fleet.conf names it; a second is refused at init; a fleet still
# naming its work in repos.txt does not run until migrated, and one listing
# several is refused, naming them, until it is split.
capture init --fleet one --repo o/one --repo o/two
t init-a-second-repo-is-refused 2 "$RC"
t init-second-repo-refusal-says-one-fleet-one-repo 1 "$(grep -c 'one fleet, one repository (#1014): --repo is given once' <<<"$OUT")"
t init-a-second-repo-makes-no-fleet no "$([ -e "$FLEETS/one" ] && echo yes || echo no)"
capture init --fleet one --repo o/one
t init-repo-is-the-fleet-repo-key 1 "$(grep -c '^FLEET_REPO=o/one$' "$FLEETS/one/fleet.conf")"
t init-repo-key-is-set-once 1 "$(grep -c '^FLEET_REPO=' "$FLEETS/one/fleet.conf")"
t init-repo-writes-no-repos-txt no "$([ -e "$FLEETS/one/repos.txt" ] && echo yes || echo no)"
# A legacy fleet listing several repositories refuses the verbs that start work.
capture init --fleet mr
printf 'mr-tri claude triage\n' >>"$FLEETS/mr/fleet.roster"
printf '# legacy\no/a\n o/b \no/c\n' >"$FLEETS/mr/repos.txt"
capture --fleet mr up
t legacy-several-repos-up-refused 1 "$RC"
t legacy-several-repos-refusal-names-them 1 "$(grep -c 'works 3 repositories (o/a o/b o/c) in repos.txt — one fleet, one repository (#1014): it does not run until it is split' <<<"$OUT")"
t legacy-several-repos-refusal-says-how 1 "$(grep -c 'crew --fleet mr fleet migrate-repo --keep <owner/name>' <<<"$OUT")"
capture --fleet mr tick
t legacy-several-repos-tick-refused 1 "$RC"
capture --fleet mr status
t legacy-several-repos-status-still-reads 1 "$(grep -c '^warning: .*works 3 repositories' <<<"$OUT")"
capture --fleet mr fleet migrate-repo
t migrate-several-refused-without-keep 1 "$RC"
t migrate-several-names-the-repos 1 "$(grep -c 'this fleet works 3 repositories in repos.txt: o/a o/b o/c' <<<"$OUT")"
t migrate-several-refused-writes-nothing 0 "$(grep -c '^FLEET_REPO=o/' "$FLEETS/mr/fleet.conf")"
capture --fleet mr fleet migrate-repo --keep o/z
t migrate-keep-must-be-listed 1 "$RC"
capture --fleet mr fleet migrate-repo --keep o/b
t migrate-keep-exits-0 0 "$RC"
t migrate-keep-sets-the-key 1 "$(grep -c '^FLEET_REPO=o/b$' "$FLEETS/mr/fleet.conf")"
t migrate-keep-names-the-others 1 "$(grep -c 'each to a fleet of its own .*: o/a o/c$' <<<"$OUT")"
t migrate-keeps-repos-txt-aside "no yes" "$([ -e "$FLEETS/mr/repos.txt" ] && echo yes || echo no) $([ -f "$FLEETS/mr/repos.txt.pre-1014" ] && echo yes || echo no)"
t migrate-is-journalled 1 "$(grep -c 'registry migrate-repo file=fleet.conf .* entries=o/b added=o/b removed=o/a,o/c$' "$FLEETS/mr/.registry-journal.log")"
capture --fleet mr up --dry-run
t migrated-fleet-runs 0 "$RC"
t migrated-fleet-warns-nothing 0 "$(grep -c 'repos.txt\|names no repository' <<<"$OUT")"
# One legacy entry: refused until migrated, and the walk migrates it.
capture init --fleet ml
printf 'ml-tri claude triage\n' >>"$FLEETS/ml/fleet.roster"
printf 'o/m\n' >"$FLEETS/ml/repos.txt"
mkdir -p "$FLEETS/ml/repos.d"; printf 'o/m\n' >"$FLEETS/ml/repos.d/ml-tri.txt"
capture --fleet ml hire ml-tri
t legacy-one-repo-hire-refused 1 "$RC"
t legacy-one-repo-says-migrate 1 "$(grep -c 'still names its repository in repos.txt, which is no longer read.*crew --fleet ml fleet migrate-repo$' <<<"$OUT")"
capture --fleet ml status
t legacy-scope-dir-is-reported 1 "$(grep -c "^warning: $FLEETS/ml/repos.d — per-member scope is gone (#1014)" <<<"$OUT")"
printf '# legacy\no/x\no/y\n' >"$FLEETS/one/repos.txt"
capture fleet migrate-repo
t migrate-walk-visits-every-fleet 1 "$(grep -c "^== fleet ml ($FLEETS/ml)$" <<<"$OUT")"
t migrate-walk-moves-the-one-entry 1 "$(grep -c '^FLEET_REPO=o/m$' "$FLEETS/ml/fleet.conf")"
t migrate-walk-puts-scope-aside 1 "$(grep -c "kept $FLEETS/ml/repos.d as repos.d.pre-1014" <<<"$OUT")"
t migrate-walk-leaves-a-set-key 1 "$(grep -c '^FLEET_REPO=o/one$' "$FLEETS/one/fleet.conf")"
t migrate-walk-set-key-puts-repos-txt-aside 1 "$([ -f "$FLEETS/one/repos.txt.pre-1014" ] && echo 1 || echo 0)"
capture fleet migrate-repo --keep o/b
t migrate-keep-needs-a-fleet 2 "$RC"
capture --fleet ml status
t migrated-one-repo-warns-nothing 0 "$(grep -c 'repos.txt\|repos.d\|names no repository' <<<"$OUT")"
# A FLEET_REPO that is not one owner/name is refused and never read.
sed -i 's|^FLEET_REPO=o/m$|FLEET_REPO="o/m o/n"|' "$FLEETS/ml/fleet.conf"
capture --fleet ml up
t invalid-fleet-repo-refused 1 "$RC"
t invalid-fleet-repo-says-so 1 "$(grep -c 'FLEET_REPO=o/m o/n in .* is not one owner/name repository' <<<"$OUT")"
rm -rf "$FLEETS/one" "$FLEETS/mr" "$FLEETS/ml"

suite_finish
