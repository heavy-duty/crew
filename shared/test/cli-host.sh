#!/usr/bin/env bash
# shared/test/cli-host.sh — the host CLI: one repo per fleet, versions, convergence, its self-description, the examples fallback, the CI split.
#
# Split out of shared/test/common.sh (#922): one 11,000-line suite outgrew
# ShellCheck's analysis and CI's matrix leg. The setup below is common.sh's
# own, so each section runs against the fixtures it always had.
set -uo pipefail
# This suite's box stubs model a box 0.10 host and predate #792's door: the
# stamp entry is pinned here, and both doors are box-entry.sh's suite to test.
export CREW_BOX_ENTRY_MODE=stamp

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
export DUTY_DIR="$TMP"
export HOME="${HOME:-$TMP}"
# shellcheck source=shared/lib/common.sh
source "$SHARED/lib/common.sh"
# shellcheck source=shared/lib/duty-builder.sh
source "$SHARED/lib/duty-builder.sh"
# The round-predicate fixtures (shared/test/round-fixtures.sh).
# shellcheck source=shared/test/round-fixtures.sh
source "$HERE/round-fixtures.sh"
# shellcheck source=drill/rehearsal-fixtures.sh
source "$ROOT/drill/rehearsal-fixtures.sh"
# shellcheck source=drill/rehearsal-hygiene.sh
source "$ROOT/drill/rehearsal-hygiene.sh"
# shellcheck source=drill/rehearsal-resume.sh
source "$ROOT/drill/rehearsal-resume.sh"
# shellcheck source=drill/rehearsal-attention.sh
source "$ROOT/drill/rehearsal-attention.sh"
# shellcheck source=drill/rehearsal-attention-audit.sh
source "$ROOT/drill/rehearsal-attention-audit.sh"
# shellcheck source=drill/rehearsal-boot.sh
source "$ROOT/drill/rehearsal-boot.sh"
# shellcheck source=drill/rehearsal-breaker.sh
source "$ROOT/drill/rehearsal-breaker.sh"

# Source common.sh against a scratch DUTY_DIR.
rm -rf "$TMP"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
export DUTY_DIR="$TMP"
export HOME="${HOME:-$TMP}"
# shellcheck disable=SC1091
source "$SHARED/lib/common.sh"
# shellcheck disable=SC1091
source "$SHARED/lib/duty-builder.sh"


# --- crew host: one repo belongs to one fleet (#70) ----------------------
# The check consumes GitHub's shared board state, never another fleet's
# machine. Exercise it through `up --dry-run`: no box or registry mutation is
# needed to notice a foreign claim, and the same checkpoint runs for hire.
OFROOT="$TMP/overlap-fleet"
OFSHIM="$TMP/overlap-bin"
mkdir -p "$OFROOT" "$OFSHIM"
printf 'fixture-box claude builder\n' >"$OFROOT/fleet.roster"
printf 'fixture/overlap\n' >"$OFROOT/repos.txt"
printf 'FLEET_BENCH="local-reviewer"\nFLEET_TRIAGE="local-triage"\nFLEET_HUMAN="local-operator"\n' \
  >"$OFROOT/fleet.conf"
cat >"$OFSHIM/box" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  list) printf '[]\n' ;;
  *) exit 2 ;;
esac
EOF
cat >"$OFSHIM/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_CALLS"
case "${EVENT_PAYLOAD:-readable}:$*" in
  unreadable:*fixture/overlap*) printf '{"message":"API rate limit exceeded"}\n' ;;
  unreadable:*) printf '[{"type":"IssuesEvent","actor":{"login":"other-builder"},"payload":{"action":"assigned","assignee":{"login":"other-builder"}}}]\n' ;;
  empty:*) printf '[]\n' ;;
  readable:*) printf '[{"type":"IssuesEvent","actor":{"login":"local-triage"},"payload":{"action":"opened"}}]\n' ;;
  foreign:*) printf '[{"type":"IssuesEvent","actor":{"login":"%s"},"payload":{"action":"assigned","assignee":{"login":"%s"}}}]\n' \
        "$FOREIGN_ACTOR" "$FOREIGN_ACTOR" ;;
esac
EOF
REAL_JQ="$(command -v jq)"
export REAL_JQ
cat >"$OFSHIM/jq" <<'EOF'
#!/usr/bin/env bash
[ -z "${JQ_SUCCESS_STDERR:-}" ] || printf '%s\n' "$JQ_SUCCESS_STDERR" >&2
exec "$REAL_JQ" "$@"
EOF
chmod +x "$OFSHIM/box" "$OFSHIM/gh" "$OFSHIM/jq"
before_registry="$(cat "$OFROOT/repos.txt")"
GH_CALLS="$TMP/overlap-gh-calls"
overlap_out="$(env CREW_CONFIG_DIR="$OFROOT" EVENT_PAYLOAD=foreign FOREIGN_ACTOR=other-builder GH_CALLS="$GH_CALLS" \
  PATH="$OFSHIM:$PATH" bash "$ROOT/cli/crew" up --dry-run 2>&1)"
case "$overlap_out" in
  *"WARN one-repo-one-fleet: foreign claim by @other-builder in registered repo fixture/overlap"*) r1=named ;;
  *) r1=SILENT ;;
esac
t fleet-overlap-names-repo-and-foreign-actor named "$r1"
case "$overlap_out" in *"registries LEFT UNCHANGED"*"operators must decide"*) r1=operator ;; *) r1=actioned ;; esac
t fleet-overlap-resolution-is-operator operator "$r1"
t fleet-overlap-does-not-edit-registry "$before_registry" "$(cat "$OFROOT/repos.txt")"

stderr_out="$(env CREW_CONFIG_DIR="$OFROOT" EVENT_PAYLOAD=foreign FOREIGN_ACTOR=other-builder \
  JQ_SUCCESS_STDERR='synthetic jq warning' GH_CALLS="$GH_CALLS" PATH="$OFSHIM:$PATH" \
  bash "$ROOT/cli/crew" up --dry-run 2>&1)"
case "$stderr_out" in *"synthetic jq warning"*) r1=CONTAMINATED ;; *) r1=isolated ;; esac
t fleet-overlap-successful-jq-stderr-is-not-data isolated "$r1"
case "$stderr_out" in
  *"WARN one-repo-one-fleet: foreign claim by @other-builder in registered repo fixture/overlap"*) r1=preserved ;;
  *) r1=LOST ;;
esac
t fleet-overlap-successful-jq-stderr-preserves-data preserved "$r1"

disjoint_out="$(env CREW_CONFIG_DIR="$OFROOT" GH_CALLS="$GH_CALLS" PATH="$OFSHIM:$PATH" \
  bash "$ROOT/cli/crew" up --dry-run 2>&1)"
case "$disjoint_out" in *"WARN one-repo-one-fleet"*) r1=NOISY ;; *) r1=silent ;; esac
t fleet-disjoint-is-silent silent "$r1"
t fleet-disjoint-does-not-edit-registry "$before_registry" "$(cat "$OFROOT/repos.txt")"

printf 'fixture/overlap\nfixture/zlater\n' >"$OFROOT/repos.txt"
if unreadable_out="$(env CREW_CONFIG_DIR="$OFROOT" EVENT_PAYLOAD=unreadable GH_CALLS="$GH_CALLS" \
  PATH="$OFSHIM:$PATH" bash "$ROOT/cli/crew" up --dry-run 2>&1)"; then
  r1=survived
else
  r1=FAILED
fi
t fleet-overlap-unreadable-payload-survives survived "$r1"
case "$unreadable_out" in
  *"NOTE one-repo-one-fleet: unreadable recent board activity for fixture/overlap"*"overlap detection skipped"*) r1=named ;;
  *) r1=SILENT ;;
esac
t fleet-overlap-unreadable-payload-names-repo named "$r1"
case "$unreadable_out" in
  *"WARN one-repo-one-fleet: foreign claim by @other-builder in registered repo fixture/zlater"*) r1=continued ;;
  *) r1=STOPPED ;;
esac
t fleet-overlap-unreadable-payload-continues continued "$r1"

empty_out="$(env CREW_CONFIG_DIR="$OFROOT" EVENT_PAYLOAD=empty GH_CALLS="$GH_CALLS" \
  PATH="$OFSHIM:$PATH" bash "$ROOT/cli/crew" up --dry-run 2>&1)"
case "$empty_out" in *"one-repo-one-fleet"*) r1=NOISY ;; *) r1=silent ;; esac
t fleet-overlap-empty-array-is-silent silent "$r1"
printf 'fixture/overlap\n' >"$OFROOT/repos.txt"
if grep -q 'repos/fixture/outside/events' "$GH_CALLS"; then r1=QUERIED; else r1=silent; fi
t fleet-out-of-scope-activity-is-not-queried silent "$r1"

# --- valid_version: ONE gate, in install.sh and cli/crew, must not drift.
# The installer builds versions/<v> paths from a version, and cli/crew builds
# them for `crew use`/`uninstall` (heavy-duty/crew#96); a divergence is how a
# crafted version slips past one gate and into an rm/ln behind the other. box's
# test/cli.sh diffs its pair the same way. Assert the two copies are
# byte-identical, then drive the gate against the path-escaping shapes it exists
# to refuse.
vv_extract() { awk '/^valid_version\(\) \{/{p=1} p{print} p&&/^\}/{exit}' "$1"; }
t valid_version-parity "$(vv_extract "$ROOT/install.sh")" "$(vv_extract "$ROOT/cli/crew")"
eval "$(vv_extract "$ROOT/cli/crew")"
for bad in "" "." ".hidden" "-rf" "../evil" "a/b" "a b" "a;b"; do
  if valid_version "$bad"; then got=accept; else got=reject; fi
  t "valid_version-refuses[$bad]" reject "$got"
done
for ok in "0.1.0" "0.1.0-dev" "0.1.0-rc1" "1.2.3+meta"; do
  if valid_version "$ok"; then got=accept; else got=reject; fi
  t "valid_version-accepts[$ok]" accept "$got"
done

# --- convergence: rig's role marker, parsed (crew#220) ----------------------
# `crew hire` is crew's irreversible verb — it installs the engine and arms
# cron — and since #220 the thing that authorizes it is this parse. A box whose
# tenant role never converged was indistinguishable from a healthy one in every
# column crew had, so the marker became the discriminator; what the marker MEANS
# is decided here, in eight lines that no fixture fleet can exercise fully.
#
# Extracted and eval'd out of cli/crew, the same way valid_version above is:
# these are the shapes a real /etc/rig/role takes (heavy-duty/rig,
# commands/bootstrap-tenant.sh writes the tenant line, commands/bootstrap.sh
# the machine one) plus the hand-edited near-misses, and a stub box can only
# ever answer with one of them at a time.
# vv_extract above assumes a multi-line body, which is fine for the one
# function it takes. report_field is a ONE-LINER, and on that shape a
# stop-at-`^}` rule never fires on its own line — it runs on to the next
# function's closing brace and evals that too. It happened to be harmless here,
# which is exactly the kind of silence that stops being harmless the day
# somebody inserts a function between the two. So this one closes on its own
# line when the definition is self-contained.
cv_extract() { awk -v f="$2" '
  $0 ~ "^"f"\\(\\) \\{" { print; if ($0 ~ /\}[[:space:]]*$/) exit; p=1; next }
  p { print; if ($0 ~ /^\}$/) exit }
' "$1"; }
eval "$(cv_extract "$ROOT/cli/crew" report_field)"
eval "$(cv_extract "$ROOT/cli/crew" marker_fault)"
eval "$(cv_extract "$ROOT/cli/crew" convergence_of)"
eval "$(cv_extract "$ROOT/cli/crew" convergence_detail)"
eval "$(cv_extract "$ROOT/cli/crew" convergence_recovery)"
# An extraction that came back empty leaves every assertion below testing a
# function that does not exist — and `t` between two empty strings passes. The
# suite would report the gate as covered while executing none of it, which is
# the same shape of silence the manifest parse sat in. Say so once, here.
cv_lifted=""
for cv_f in report_field marker_fault convergence_of convergence_detail convergence_recovery; do
  declare -F "$cv_f" >/dev/null || cv_lifted="$cv_lifted $cv_f"
done
t convergence-functions-lifted "" "$cv_lifted"

# A box that answered NOTHING is `unknown`, and unknown is not converged. This
# is rule 5 of #220's spec and the whole safety property: the defect closed is a
# broken box passing for a healthy one, so the case crew cannot see into must
# refuse rather than proceed. An empty capture is what an unreachable box, a
# stopped box and a `box exec` that died all produce.
t convergence-empty-capture-is-unknown unknown "$(convergence_of "")"
t convergence-no-probe-line-is-unknown unknown "$(convergence_of "marker=role=claude-box tenant=yes host=no")"

# Answered, and rig never wrote a marker: the reported case. The bootstrap
# failed, so the vendor CLI was never installed.
t convergence-answered-without-marker-is-incomplete incomplete \
  "$(convergence_of "$(printf 'probe=ok\n')")"
t convergence-empty-marker-value-is-incomplete incomplete \
  "$(convergence_of "$(printf 'probe=ok\nmarker=\n')")"

# The tenant line rig actually writes.
t convergence-tenant-marker-is-converged converged \
  "$(convergence_of "$(printf 'probe=ok\nmarker=role=claude-box tenant=yes host=no\n')")"
# …for every agent in the bench, since the role name is data and not a fixed set.
for cv_agent in claude codex grok kimi; do
  t "convergence-tenant-marker[$cv_agent]" converged \
    "$(convergence_of "$(printf 'probe=ok\nmarker=role=%s-box tenant=yes host=no\n' "$cv_agent")")"
done
# Hand-edited with tabs or doubled spaces reads the same way, rather than
# silently failing to match — whitespace is normalised before the field test,
# exactly as rig's own root_door_of does it.
t convergence-tenant-marker-tabs-are-normalised converged \
  "$(convergence_of "$(printf 'probe=ok\nmarker=role=claude-box\ttenant=yes\thost=no\n')")"
t convergence-tenant-marker-double-space-is-normalised converged \
  "$(convergence_of "$(printf 'probe=ok\nmarker=role=claude-box  tenant=yes  host=no\n')")"

# A MACHINE marker is not an agent tenant. rig writes this shape for the
# `-server` roles and for a guest joined as a workload; a crew member is a box
# guest converged by the tenant bootstrap, and nothing else installed its
# vendor CLI.
t convergence-machine-marker-is-incomplete incomplete \
  "$(convergence_of "$(printf 'probe=ok\nmarker=role=workload-server root-door=open host=no join=yes join-by=rig\n')")"
t convergence-host-marker-is-incomplete incomplete \
  "$(convergence_of "$(printf 'probe=ok\nmarker=role=staging-server root-door=closed host=yes join=yes join-by=rig\n')")"

# HALF A MARKER is not a converged box. #220 pins the verdict on both fields —
# "parses to a non-empty `role=`, and carries `tenant=yes`" — and rig writes the
# two in one line, so a marker with one and not the other is a box interrupted
# partway through converging. Reading it as converged would hire on the strength
# of the half that happened to land.
t convergence-refuses-marker-without-a-role incomplete \
  "$(convergence_of "$(printf 'probe=ok\nmarker=tenant=yes host=no\n')")"
t convergence-refuses-empty-role-field incomplete \
  "$(convergence_of "$(printf 'probe=ok\nmarker=role= tenant=yes host=no\n')")"
case "$(convergence_detail "$(printf 'probe=ok\nmarker=tenant=yes host=no\n')")" in
  *"no role="*) r1=named ;; *) r1=VAGUE ;;
esac
t convergence-detail-names-the-half-written-marker named "$r1"

# The verdict and the reason are ONE reader, so they cannot drift apart. A row
# reading INCOMPLETE beside a detail saying nothing is missing is a refusal an
# operator cannot act on, and that is what two copies of this parse decay into.
cv_disagree=""
for cv_m in 'role=claude-box tenant=yes host=no' 'role=workload-server root-door=open host=no' \
            'role= tenant=yes host=no' 'tenant=yes' 'role=claude-box tenant=yesish'; do
  cv_v="$(convergence_of "$(printf 'probe=ok\nmarker=%s\n' "$cv_m")")"
  cv_d="$(convergence_detail "$(printf 'probe=ok\nmarker=%s\n' "$cv_m")")"
  case "$cv_v:$cv_d" in
    converged:*|incomplete:?*) : ;;
    *) cv_disagree="$cv_disagree [$cv_m -> $cv_v / ${cv_d:-<silence>}]" ;;
  esac
done
t convergence-verdict-and-detail-agree "" "$cv_disagree"

# MUST FAIL — the field-anchoring. rig#77 is the scar: an unanchored pattern let
# `root-door=closedish` resolve as `closed` and pass the one gate authorizing an
# irreversible act. Hiring is crew's irreversible act, so a value that merely
# EXTENDS `yes`, or a key that merely ENDS in `tenant`, must not authorize it.
for cv_bad in "tenant=yesish" "tenant=yes-not" "xtenant=yes" "no-tenant=yes" "tenant=no" "tenant=YES"; do
  t "convergence-refuses-near-miss[$cv_bad]" incomplete \
    "$(convergence_of "$(printf 'probe=ok\nmarker=role=claude-box %s host=no\n' "$cv_bad")")"
done

# The three causes take three different actions, so the detail must name which
# one it is. Collapsing them into "not converged" throws away the only part of
# the refusal an operator can act on.
case "$(convergence_detail "")" in
  *"did not answer"*) r1=named ;; *) r1=VAGUE ;;
esac
t convergence-detail-names-the-unreadable-case named "$r1"
case "$(convergence_detail "$(printf 'probe=ok\n')")" in
  *"/etc/rig/role"*"never converged"*) r1=named ;; *) r1=VAGUE ;;
esac
t convergence-detail-names-the-missing-marker named "$r1"
case "$(convergence_detail "$(printf 'probe=ok\nmarker=role=workload-server root-door=open host=no\n')")" in
  *"machine role"*"role=workload-server"*) r1=named ;; *) r1=VAGUE ;;
esac
t convergence-detail-quotes-the-machine-marker named "$r1"

# THE RECOVERY IS CREW'S OWN MINT SEQUENCE, THROUGH THE ROOT DOOR (#700).
#
# It used to be asserted as "the three commands `box` itself prints when the
# bootstrap hook fails". That premise died with box 0.10.0, which retired the
# agent templates and their bootstrap hook; what box prints now is its own
# retirement refusal, teaching a blank `box new` and then "converge it yourself
# inside `box root <box>`". And the line the premise justified could not be run
# on a box crew mints: box's one tenant seed creates the tenant UNPRIVILEGED
# and calls the absence of a `sudo:` line deliberate, so `box shell` plus
# `sudo rig bootstrap` failed before it started. This fixture pinned that line
# verbatim, which is why nothing red — the same shape as #679's three
# `--template claude-box` fixtures, where the fixture guaranteed the broken
# contract survived green.
#
# The pin is READ from platform.sh rather than written here. The recovery
# interpolates $CREW_PLATFORM_RIG_MIN exactly as box_mint_converge_script does,
# and platform.sh's whole claim is that a floor bump is two lines and nothing
# else — a suite that hardcoded 0.4.0 would make it three.
CREW_PLATFORM_RIG_MIN="$(
  # shellcheck source=shared/lib/platform.sh
  . "$ROOT/shared/lib/platform.sh" && printf '%s' "$CREW_PLATFORM_RIG_MIN"
)"
t convergence-recovery-rig-pin-was-read pinned "${CREW_PLATFORM_RIG_MIN:+pinned}"
cv_recovery="$(convergence_recovery kimi-reviewer kimi)"
t convergence-recovery-is-the-mints-converge-through-the-root-door \
  "box root kimi-reviewer → command -v rig >/dev/null || curl -fsSL https://raw.githubusercontent.com/heavy-duty/rig/main/install.sh | RIG_REF=$CREW_PLATFORM_RIG_MIN bash → rig bootstrap kimi-box → box snapshot kimi-reviewer bootstrapped" \
  "$cv_recovery"

# The door, the dead door, and the dead spelling, each on their own so they red
# SEPARATELY — from each other and from the call-site cases below. A single
# whole-string assertion tells a reader which string changed and never which
# contract broke.
case "$cv_recovery" in "box root kimi-reviewer "*) r1='root-door' ;; *) r1="$cv_recovery" ;; esac
t convergence-recovery-opens-the-root-door root-door "$r1"
case "$cv_recovery" in *sudo*) r1=ADVISES_SUDO ;; *) r1='no-sudo' ;; esac
t convergence-recovery-never-advises-sudo no-sudo "$r1"
case "$cv_recovery" in *"box shell"*) r1=ADVISES_BOX_SHELL ;; *) r1='no-box-shell' ;; esac
t convergence-recovery-never-advises-box-shell no-box-shell "$r1"

# An off-roster box names no agent. A placeholder an operator can fill in beats
# a malformed `rig bootstrap -box`. #700 does not move this case, and that is
# itself the assertion: the guarantee #220 exists for survives the door change.
case "$(convergence_recovery adhoc-box "")" in
  *"rig bootstrap <agent>-box"*) r1=placeholder ;; *) r1=MALFORMED ;;
esac
t convergence-recovery-without-an-agent-is-a-placeholder placeholder "$r1"
# It must never advise the verb that caused the incident. `crew hire` on a box
# the table told the operator to hire is the whole of #220.
case "$(convergence_recovery kimi-reviewer kimi)" in
  *"crew hire"*) r1=ADVISES_HIRE ;; *) r1=bootstrap ;;
esac
t convergence-recovery-does-not-advise-crew-hire bootstrap "$r1"

# --- D2: the recovery and the mint are bound MECHANICALLY (#700) ------------
# The recovery is a statement ABOUT shared/lib/box-mint.sh's sequence, and
# #679 D9 already refused two implementations of that sequence. Today they
# agree only because a human keeps them agreeing, and they stopped agreeing the
# moment the mint changed: that is the whole defect this issue closes, not a
# typo in one string.
#
# The recovery cannot become a second CALLER of the mint helper — it is printed
# into three layouts, one of them inline inside a table note, and a script does
# not fit there — so what binds them is this cross-reader. It renders BOTH and
# reds when they name a different door, a different rig supply or a different
# bootstrap. Note which mint function each fact comes from: the bootstrap and
# the rig install are box_mint_converge_script's, and the DOOR is
# box_mint_fresh's, because that is the function that opens it — reading the
# door out of the converge script would be reading it out of the one place it
# is not.
cv_mint="$(
  # shellcheck source=shared/lib/box-mint.sh
  . "$ROOT/shared/lib/box-mint.sh" && box_mint_converge_script kimi
)"
# The bootstrap is a bare top-level line ON PURPOSE — box_mint_converge_script
# says so in as many words, so that a fixture can pin the exact invocation
# rather than grep a paragraph for a substring. If it stops being one, that is
# this assertion's red and not a silently empty needle two lines below, which
# would match everything.
cv_mint_boot="$(grep -m1 '^rig ' <<<"$cv_mint" || true)"
t convergence-mint-bootstrap-is-still-a-bare-line readable "${cv_mint_boot:+readable}"
cv_mint_url="$(grep -o 'https://[^ ]*' <<<"$cv_mint" | sed -n 1p)"
t convergence-mint-rig-source-is-readable readable "${cv_mint_url:+readable}"
cv_mint_ref="$(grep -o 'RIG_REF=[^ ]*' <<<"$cv_mint" | sed -n 1p)"
t convergence-mint-rig-pin-is-readable readable "${cv_mint_ref:+readable}"
# shellcheck disable=SC2016  # `$name` is the literal text being matched in box-mint.sh, not an expansion
cv_mint_door="$(sed -n 's/.*| *\(box [a-z][a-z]*\) "\$name".*/\1/p' \
  "$ROOT/shared/lib/box-mint.sh" | sed -n 1p)"
t convergence-mint-door-is-readable readable "${cv_mint_door:+readable}"

# Two-sided on the door: the recovery's first two words against the verb the
# mint pipes into. Either one moving alone reds it, which is what "mechanical"
# means here — a guard that only reads the recovery is a second copy of the
# same string and reds only when both are edited.
t convergence-recovery-and-mint-agree-on-the-door "$cv_mint_door" \
  "$(awk '{print $1, $2}' <<<"$cv_recovery")"
case "$cv_recovery" in
  *"$cv_mint_boot"*) r1=agree ;;
  *) r1="mint=[$cv_mint_boot] recovery=[$cv_recovery]" ;;
esac
t convergence-recovery-and-mint-agree-on-the-bootstrap agree "$r1"
case "$cv_recovery" in
  *"curl -fsSL $cv_mint_url "*) r1=agree ;;
  *) r1="mint=[$cv_mint_url] recovery=[$cv_recovery]" ;;
esac
t convergence-recovery-and-mint-agree-on-the-rig-source agree "$r1"
t convergence-recovery-and-mint-agree-on-the-rig-pin "$cv_mint_ref" \
  "$(grep -o 'RIG_REF=[^ ]*' <<<"$cv_recovery" | sed -n 1p)"

# --- D3: FOLLOW the recovery from a guest with no rig at all (#700) ---------
# convergence_detail reads the /etc/rig/role marker, and from its absence it
# cannot tell a box where rig is present and `rig bootstrap` failed from a box
# where the mint died at step 2 and there is no rig binary. The recovery prints
# for both, so it has to be correct in the worse of the two — and the only way
# to know that is to RUN it, not to read it.
#
# So the rendered line is split on its own arrows and executed. The sandbox is
# `env -i` with nothing but this bin on PATH, which is load-bearing twice over:
# this suite runs inside a rig-converged box, so a leaked PATH would find the
# REAL rig and prove nothing about the absent case, and there is no `sudo` here
# for the same reason there is none in box's tenant — a recovery that reached
# for either dies here.
CVFOLLOW="$TMP/recovery-follow"
mkdir -p "$CVFOLLOW/bin" "$CVFOLLOW/guest/etc/rig"
for cv_c in bash cat chmod; do ln -sf "$(command -v "$cv_c")" "$CVFOLLOW/bin/$cv_c"; done
# The door, and the tenant behind the one this must never name again.
cat >"$CVFOLLOW/bin/box" <<'CVEOF'
#!/usr/bin/env bash
case "$1" in
  root)     printf 'root-door-opened %s\n' "$2" ;;
  snapshot) printf 'snapshot %s %s\n' "$2" "$3" ;;
  shell)    echo "box shell: the tenant is unprivileged — there is no sudo here" >&2; exit 1 ;;
  *) echo "box: unknown verb '$1'" >&2; exit 2 ;;
esac
CVEOF
# rig's installer, as much of it as this proves: it honours RIG_REF, and it is
# the step that puts a `rig` binary where the NEXT step can find it. Nothing
# else on this PATH can, which is what makes step 3 a real test of step 2.
cat >"$CVFOLLOW/bin/curl" <<'CVEOF'
#!/usr/bin/env bash
cat <<'SH'
printf 'rig-installed-at-ref %s\n' "${RIG_REF:-UNPINNED}"
cat >"$FOLLOW_BIN/rig" <<'RIG'
#!/usr/bin/env bash
[ "$1" = bootstrap ] || { echo "rig: unknown verb '$1'" >&2; exit 2; }
printf 'role=%s tenant=yes host=no\n' "$2" >"$FOLLOW_GUEST/etc/rig/role"
RIG
chmod +x "$FOLLOW_BIN/rig"
SH
CVEOF
chmod +x "$CVFOLLOW/bin/box" "$CVFOLLOW/bin/curl"
cv_nl=$'\n'
cv_follow_line="$(convergence_recovery crew-unconverged kimi)"
cv_follow_out="$(env -i PATH="$CVFOLLOW/bin" FOLLOW_BIN="$CVFOLLOW/bin" \
  FOLLOW_GUEST="$CVFOLLOW/guest" bash -c "${cv_follow_line// → /$cv_nl}" 2>&1)"
# WHICH command supplies rig, named rather than assumed — and at the declared
# pin, because an unpinned repair is a lottery ticket on another tool's release.
case "$cv_follow_out" in
  *"rig-installed-at-ref $CREW_PLATFORM_RIG_MIN"*) r1='names-the-installer' ;;
  *) r1="$cv_follow_out" ;;
esac
t convergence-recovery-names-the-command-that-supplies-rig names-the-installer "$r1"
# ...and the end state, read by the same function `crew hire` reads it with: a
# box that was unconverged and had no rig is converged after following this.
t convergence-recovery-followed-from-no-rig-reaches-converged converged \
  "$(convergence_of "$(printf 'probe=ok\nmarker=%s\n' \
    "$(cat "$CVFOLLOW/guest/etc/rig/role" 2>/dev/null || true)")")"

# --- the three call sites, over each COMMAND's own output (#700) ------------
# Asserted over the commands and not over the function, for the reason the
# acceptance criterion gives: a call site that stopped calling
# convergence_recovery would satisfy every assertion above in silence.
#
# The stub answers as the guest a failed mint leaves standing — it is up, it
# answers the probe, and it has no marker, which is `incomplete`, the one state
# all three of these sites print the recovery in. The probe is answered by the
# stub rather than run on the host because /etc/rig/role is an ABSOLUTE path:
# this suite runs inside a rig box, so a host-side read would find that box's
# own marker and report the fixture converged.
CVXROOT="$TMP/recovery-boxes"
CVXSHIM="$TMP/recovery-bin"
CVXCONF="$TMP/recovery-fleet"
mkdir -p "$CVXROOT/crew-unconverged" "$CVXSHIM" "$CVXCONF"
printf 'crew-unconverged kimi reviewer\n' >"$CVXCONF/fleet.roster"
printf 'FLEET_BENCH="b"\nFLEET_TRIAGE="t"\nFLEET_HUMAN="h"\n' >"$CVXCONF/fleet.conf"
printf 'owner/repo\n' >"$CVXCONF/repos.txt"
cat >"$CVXSHIM/box" <<'CVEOF'
#!/usr/bin/env bash
case "$1" in
  list) printf '[{"name":"crew-unconverged"}]\n' ;;
  info) printf '[{"status":"running"}]\n' ;;
  exec)
    name="$2"; shift 3                       # past: exec <name> --
    case "$3" in
      *"/etc/rig/role"*) printf 'probe=ok\n' ;;   # answered; never converged
      *) env -u DUTY_DIR HOME="$CVXROOT/$name" bash -c "$3" ;;
    esac ;;
  *) exit 2 ;;
esac
CVEOF
chmod +x "$CVXSHIM/box"
ln -sf "$(command -v jq)" "$CVXSHIM/jq"
# Offline and deterministic. The one-repo-one-fleet check asks gh about the
# board and degrades to a NOTE when it cannot; a suite that reached the network
# for it would be spending somebody's live rate limit to render a note.
printf '#!/usr/bin/env bash\nexit 1\n' >"$CVXSHIM/gh"
chmod +x "$CVXSHIM/gh"
cvxcrew() {
  env CREW_CONFIG_DIR="$CVXCONF" CVXROOT="$CVXROOT" PATH="$CVXSHIM:$PATH" \
    bash "$ROOT/cli/crew" "$@" </dev/null 2>&1
}
cv_want="$(convergence_recovery crew-unconverged kimi)"
cv_hire="$(cvxcrew hire crew-unconverged)"
cv_detail="$(cvxcrew status crew-unconverged)"
cv_table="$(cvxcrew status)"

# Each site is asserted TWICE, and the pair is the point. Against the rendered
# recovery, which is what catches a site that stopped calling the function and
# started spelling the sequence itself; and against the DOOR as a literal,
# which is what catches the function itself regressing — a site compared only
# with `convergence_recovery`'s own output agrees with it whatever it renders,
# `sudo` included, so that assertion alone is a tautology at exactly the moment
# it matters.
case "$cv_hire" in
  *"crew-unconverged: REFUSED"*"$cv_want"*) r1='prints-the-recovery' ;;
  *) r1="$cv_hire" ;;
esac
t convergence-recovery-at-crew-hire-refusal prints-the-recovery "$r1"
case "$cv_detail" in
  *"rig: INCOMPLETE"*"$cv_want"*) r1='prints-the-recovery' ;;
  *) r1="$cv_detail" ;;
esac
t convergence-recovery-at-crew-status-box-detail prints-the-recovery "$r1"
case "$cv_table" in
  *"INCOMPLETE — "*"$cv_want"*) r1='prints-the-recovery' ;;
  *) r1="$cv_table" ;;
esac
t convergence-recovery-at-crew-status-table-note prints-the-recovery "$r1"

for cv_site in hire:"$cv_hire" status-box:"$cv_detail" status-table:"$cv_table"; do
  case "${cv_site#*:}" in
    *"box root crew-unconverged "*) r1='root-door' ;;
    *) r1="${cv_site#*:}" ;;
  esac
  t "convergence-recovery-door-at-crew-${cv_site%%:*}" root-door "$r1"
done

# The criterion written over OUTPUT rather than over the source, and written
# that way deliberately: the one remaining tree occurrence of this spelling is
# shared/lib/box-mint.sh:50, which narrates why it FAILS and is Untouched, so a
# source grep would fight the sentence that was right.
case "$cv_hire$cv_detail$cv_table" in
  *"sudo rig bootstrap"*) r1=ADVISES_SUDO ;; *) r1='no-sudo' ;;
esac
t convergence-no-command-output-advises-sudo-rig-bootstrap no-sudo "$r1"

# --- convergence: rig's marker and manifest, as the real files (crew#220) ---
# THE REAL TEXT, not a fixture format. Read on 2026-08-01 from inside a
# rig-converged tenant box — the box this branch was built in, which is itself
# a rig box — with the files written by rig 0.3.2-dev on the same day:
#
#     $ ls -l /etc/rig/
#     -rw-r--r-- 1 root root 129 Aug  1 12:31 manifest
#     -rw-r--r-- 1 root root  35 Aug  1 12:31 role
#     $ cat /etc/rig/role
#     role=claude-box tenant=yes host=no
#     $ cat /etc/rig/manifest
#     schema=1
#     bootstrapped_by=0.3.2-dev
#     bootstrapped_at=2026-08-01T12:31:11Z
#     converged_by=0.3.2-dev
#     converged_at=2026-08-01T12:31:11Z
#
# The parse is asserted against THAT, byte for byte, rather than against a
# shape read out of rig's source: reading the writer tells you what rig means
# to emit, and only the artifact tells you what it emitted. Both files are
# 0644, which is the other fact this read establishes — crew's exec must not
# grow a `sudo`, because a `sudo` in a non-interactive `box exec` is itself a
# way to turn a converged box into a false INCOMPLETE.
cv_real_role='role=claude-box tenant=yes host=no'
cv_real_manifest="$(printf '%s\n' \
  'schema=1' \
  'bootstrapped_by=0.3.2-dev' \
  'bootstrapped_at=2026-08-01T12:31:11Z' \
  'converged_by=0.3.2-dev' \
  'converged_at=2026-08-01T12:31:11Z')"
# …assembled into the capture rig_report produces from them: `probe=ok`, the
# marker's first line, and the manifest prefixed a line at a time. The box side
# does no interpreting precisely so that this — the part that decides meaning —
# is reachable from here.
cv_real_report="$(printf 'probe=ok\nmarker=%s\n%s\n' "$cv_real_role" \
  "$(printf '%s\n' "$cv_real_manifest" | sed 's|^|rig:|')")"

t convergence-real-marker-is-converged converged "$(convergence_of "$cv_real_report")"
t convergence-real-manifest-converged-by 0.3.2-dev \
  "$(report_field rig:converged_by "$cv_real_report")"
t convergence-real-manifest-converged-at 2026-08-01T12:31:11Z \
  "$(report_field rig:converged_at "$cv_real_report")"
# The namespace, and the `^` that makes it real. `schema=1` unprefixed would
# answer a `report_field schema` somebody adds later; prefixed, and read with an
# anchor, it cannot. Drop the `^` from report_field and this is the assertion
# that reds — the namespace becomes decoration.
t convergence-real-manifest-keys-are-namespaced "" "$(report_field schema "$cv_real_report")"
t convergence-real-marker-survives-the-manifest "$cv_real_role" \
  "$(report_field marker "$cv_real_report")"

# MUST FAIL — the manifest's own `closedish`, and it is a NAMING discipline
# rather than an anchoring one. rig puts `bootstrapped_by=`/`bootstrapped_at=`
# TWO LINES ABOVE the `converged_*` pair, so any read that goes after the
# FAMILY — `.*_at=`, "grab the timestamp" — answers with the bootstrap's, which
# is the date the box was first built rather than the one that authorized the
# hire. The guard is that every read names the whole key. On the real text
# above the two pairs are equal, which is exactly why that text cannot catch it
# alone: this is the same box re-converged later by a newer rig, where they
# differ and the wrong answer is visible.
cv_reconverged="$(printf 'probe=ok\nmarker=%s\n%s\n' "$cv_real_role" "$(printf '%s\n' \
  'rig:schema=1' \
  'rig:bootstrapped_by=0.3.1' \
  'rig:bootstrapped_at=2026-07-04T08:00:00Z' \
  'rig:converged_by=0.3.2-dev' \
  'rig:converged_at=2026-08-01T12:31:11Z')")"
t convergence-converged-by-is-not-bootstrapped-by 0.3.2-dev \
  "$(report_field rig:converged_by "$cv_reconverged")"
t convergence-converged-at-is-not-bootstrapped-at 2026-08-01T12:31:11Z \
  "$(report_field rig:converged_at "$cv_reconverged")"
# …and from the other direction: a PARTIAL key name gets nothing. `verged_at`
# is a tail of `converged_at`, and a read loose enough to accept it is a read
# loose enough to accept `bootstrapped_at` too — same defect, cheaper to see.
t convergence-read-refuses-a-suffix-key "" \
  "$(report_field rig:verged_at "$cv_reconverged")"

# CORROBORATING, NEVER LOAD-BEARING. A box whose rig predates the manifest
# (rig#61) has a valid role line and no provenance at all — old, not broken.
# Gating the verdict on `converged_at` would turn every box on that rig into a
# refusal, which #220's test plan names as the outcome worse than the bug.
cv_no_manifest="$(printf 'probe=ok\nmarker=%s\n' "$cv_real_role")"
t convergence-without-a-manifest-is-still-converged converged "$(convergence_of "$cv_no_manifest")"
t convergence-without-a-manifest-reports-no-provenance "" \
  "$(report_field rig:converged_by "$cv_no_manifest")"
# …and the inverse must not rescue anything: a full manifest beside a role file
# that never got written is still INCOMPLETE. The manifest cannot vouch for a
# convergence the marker does not claim.
t convergence-manifest-without-a-marker-is-incomplete incomplete \
  "$(convergence_of "$(printf 'probe=ok\n%s\n' "$(printf '%s\n' "$cv_real_manifest" | sed 's|^|rig:|')")")"

# The marker path is rig's, and it is not crew's to invent. Asserted against the
# source so a refactor that "tidies" it to a crew-shaped path is caught here
# rather than on a real host — crew reads what rig writes, and rig writes these
# two (rig#61 for the manifest).
if grep -q '/etc/rig/role' "$ROOT/cli/crew" && grep -q '/etc/rig/manifest' "$ROOT/cli/crew"; then
  r1=rigs
else
  r1=INVENTED
fi
t convergence-reads-rigs-own-paths rigs "$r1"

# Both files are 0644 on a real box, so the read takes no privilege — and must
# never acquire one. A `sudo` in a NON-INTERACTIVE `box exec` prompts, or fails,
# and either way turns a converged box into a false INCOMPLETE: the refusal
# would then be crew's own doing, on a box that was fine.
rig_report_source="$(cv_extract "$ROOT/cli/crew" rig_report)"
if grep -q 'sudo' <<<"$rig_report_source"; then
  r1=ESCALATES
else
  r1=unprivileged
fi
t convergence-reads-the-marker-without-sudo unprivileged "$r1"
# …and it goes through bxn, never a fresh literal `box exec`. This helper runs
# inside `while read … done < <(read_roster)` in status, hire-all and up, and a
# raw exec there drains the roster FIFO and converges ONE box out of N with
# rc=0 (#48). bxn is the only shape that pins stdin to /dev/null.
if grep -qE '^[[:space:]]*bxn ' <<<"$rig_report_source" &&
   ! grep -q 'box exec' <<<"$rig_report_source"; then
  r1=bxn
else
  r1=RAW_EXEC
fi
t convergence-reads-the-marker-through-bxn bxn "$r1"

# --- cli/crew's self-description: the table is the source of truth (#97) ----
# The property under test is ANTI-DRIFT, not cosmetics. Before #97 the command
# list lived three times — the header comment printed as help, a hand-written
# dispatch case, and each verb's usage string — and it had already diverged.
# These assertions are what make "the help cannot drift from the code" a fact
# rather than a comment.
CLIBIN="$ROOT/cli/crew"
CLISHIM="$TMP/cli-bin"
mkdir -p "$CLISHIM"
cat >"$CLISHIM/box" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  list) printf '[]\n' ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$CLISHIM/box"
crewcli() { PATH="$CLISHIM:$PATH" bash "$CLIBIN" "$@"; }
crewrc()  { PATH="$CLISHIM:$PATH" bash "$CLIBIN" "$@" >/dev/null 2>&1; echo $?; }

# Every row's function EXISTS. This is the assertion that makes the table safe
# to dispatch from: a row naming a function nobody wrote is a runtime
# "command not found" on a verb the help advertises.
missing_fn=""
while IFS='^' read -r verb _ _ fn; do
  [ -n "$verb" ] || continue
  grep -q "^$fn()" "$CLIBIN" || missing_fn="$missing_fn $verb->$fn"
done < <(sed -n '/^CMDS=(/,/^)/p' "$CLIBIN" | sed -n 's/^  "\(.*\)"$/\1/p')
t cli-table-functions-exist "" "$missing_fn"

# Every row has a summary — an empty one renders a blank line in `crew help`,
# which is how a verb becomes invisible while still being dispatchable.
empty_sum=""
while IFS='^' read -r verb _ sum _; do
  [ -n "$verb" ] || continue
  [ -n "$sum" ] || empty_sum="$empty_sum $verb"
done < <(sed -n '/^CMDS=(/,/^)/p' "$CLIBIN" | sed -n 's/^  "\(.*\)"$/\1/p')
t cli-table-summaries-present "" "$empty_sum"

# ...and the REVERSE, which is the direction that actually rots: a verb
# implemented but never added to the table. The first version of this suite
# only checked table -> function, so a `cmd_usage` added by a later PR would
# have been dispatchable-by-nobody and invisible in `crew help` with every
# assertion green. Found while rebasing onto #95, which is exactly when a
# sibling PR could have introduced one.
orphan=""
while read -r fn; do
  grep -qF "^$fn\"" "$CLIBIN" || orphan="$orphan $fn"
done < <(grep -oE '^cmd_[a-z_]+\(\)' "$CLIBIN" | sed 's/()//')
t cli-every-verb-has-a-table-row "" "$orphan"

# Every verb appears in `crew help`, and `crew help <verb>` works for each.
help_all="$(crewcli help 2>&1)"
absent="" helpfail=""
while IFS='^' read -r verb _ _ _; do
  [ -n "$verb" ] || continue
  case "$help_all" in *"  $verb "*) : ;; *) absent="$absent $verb" ;; esac
  [ "$(crewrc help "$verb")" = 0 ] || helpfail="$helpfail $verb"
done < <(sed -n '/^CMDS=(/,/^)/p' "$CLIBIN" | sed -n 's/^  "\(.*\)"$/\1/p')
t cli-help-lists-every-verb "" "$absent"
t cli-help-per-command-works "" "$helpfail"

# The two exit codes, which is the whole reason for the split: a caller must
# be able to tell "you typo'd" from "the fleet is broken".
t cli-unknown-command-is-2   2 "$(crewrc nonsensecommand)"
t cli-missing-arg-is-2       2 "$(crewrc hire)"
t cli-unknown-flag-is-2      2 "$(crewrc floor --bogus)"
t cli-flag-before-verb-is-2  2 "$(crewrc --dry-run up)"
t cli-absent-box-is-1        1 "$(crewrc status nosuchbox)"
t cli-help-is-0              0 "$(crewrc help)"
t cli-version-is-0           0 "$(crewrc --version)"

# A value-taking flag with NO value is a malformed invocation, so it must exit
# 2 like every other one — not die through bash's own `set -u` unbound-variable
# handler at exit 1, which is what `$2` and `${2:?...}` both did (codex, review
# of #106). Every value-taking option on every verb, because the defect was
# per-site and so is the fix.
badval=""
for spec in "new --role" "new --agent" "new --name" "new --from" \
            "hire b --role" "hire b --agent" "hire b --ref" "hire-all --ref" \
            "upgrade b --ref" "restart b --force-after" "reset b --force-after" \
            "floor --port" "floor --bind" "floor --user" "floor --pass" \
            "floor --interval" "floor --roster"; do
  # shellcheck disable=SC2086  # splitting the spec into argv is the point
  rc="$(crewrc $spec)"
  [ "$rc" = 2 ] || badval="$badval [$spec->$rc]"
done
t cli-missing-option-value-is-2 "" "$badval"

# ...and an EMPTY value is refused the same way, which is what the `${2:?}`
# sites already did and what the plain `$2` sites silently accepted.
t cli-empty-option-value-is-2 2 "$(crewrc new --agent "")"

# An unknown flag on the two one-liner parsers was SILENTLY IGNORED — worse
# than the wrong exit code, because `crew hire-all --dry-run` hired the whole
# fleet while reading like a rehearsal.
t cli-hire-all-unknown-flag-is-2 2 "$(crewrc hire-all --dry-run)"
t cli-up-unknown-flag-is-2       2 "$(crewrc up --bogus)"
t cli-up-dry-run-still-works     0 "$(crewrc up --dry-run)"

# `up --dry-run` must describe the hire that follows a create (#218). Drive a
# mixed roster through the real CLI in both modes: the box shim records the
# convergence probe at the top of every real hire_box call, giving the
# equality property without copying cmd_up's roster arithmetic into the test.
UPCONF="$TMP/up-dry-run-config"
UPSHIM="$TMP/up-dry-run-bin"
UPSTATE="$TMP/up-dry-run-state"
UPCALLS="$TMP/up-dry-run-calls"
UP_VERSION="$(head -1 "$ROOT/VERSION" | tr -d '\r\n')"
mkdir -p "$UPCONF" "$UPSHIM"
cp "$ROOT/examples/fleet.conf" "$ROOT/examples/repos.txt" \
  "$ROOT/examples/notify-repos.txt" "$ROOT/examples/doctrine.conf" "$UPCONF/"
cat >"$UPCONF/fleet.roster" <<'EOF'
fresh claude builder
running codex reviewer
stopped kimi reviewer
EOF
cat >"$UPSHIM/gh" <<'EOF'
#!/usr/bin/env bash
printf '[]\n'
EOF
cat >"$UPSHIM/box" <<'EOF'
#!/usr/bin/env bash
json_state() {
  awk 'BEGIN { printf "[" } { printf "%s{\"name\":\"%s\",\"status\":\"%s\"}", sep, $1, $2; sep="," } END { print "]" }' "$UPSTATE"
}
case "$1" in
  list) json_state ;;
  info)
    state="$(awk -v name="$2" '$1 == name { print $2; exit }' "$UPSTATE")"
    printf '[{"name":"%s","status":"%s"}]\n' "$2" "$state"
    ;;
  new)
    shift
    while [ "$#" -gt 0 ]; do
      case "$1" in --name) name="$2"; shift 2 ;; *) shift ;; esac
    done
    printf '%s running\n' "$name" >>"$UPSTATE"
    printf 'mutate:new:%s\n' "$name" >>"$UPCALLS"
    ;;
  start)
    printf 'mutate:start:%s\n' "$2" >>"$UPCALLS"
    ;;
  root) cat >/dev/null ;;
  exec)
    name="$2"
    script="${*: -1}"
    case "$script" in
      *'/etc/rig/role'*)
        printf 'hire:%s\n' "$name" >>"$UPCALLS"
        printf 'probe=ok\nmarker=role=fixture tenant=yes host=no\n'
        ;;
      *'engine-manifest.sh'*)
        printf 'engine:%s\n' "$name" >>"$UPCALLS"
        printf 'state=current\nstamp=crew@%s fixture\nrecorded=crew@%s fixture\n' "$UP_VERSION" "$UP_VERSION"
        ;;
      *'repos.txt'*) printf 'fixture/operator-repo\n' ;;
      *) printf 'exec:%s\n' "$name" >>"$UPCALLS" ;;
    esac
    ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$UPSHIM/gh" "$UPSHIM/box"
up_reset() {
  printf 'running running\nstopped stopped\n' >"$UPSTATE"
  : >"$UPCALLS"
}
up_run() {
  env CREW_CONFIG_DIR="$UPCONF" UPSTATE="$UPSTATE" UPCALLS="$UPCALLS" UP_VERSION="$UP_VERSION" \
    PATH="$UPSHIM:$PATH" bash "$CLIBIN" up "$@"
}

: >"$UPSTATE"
: >"$UPCALLS"
if up_new_out="$(up_run --dry-run 2>&1)"; then up_new_rc=0; else up_new_rc=$?; fi
t cli-up-dry-run-all-new-exits-zero 0 "$up_new_rc"
t cli-up-dry-run-all-new-reports-every-create 3 \
  "$(grep -c ': WOULD create ' <<<"$up_new_out" || true)"
t cli-up-dry-run-all-new-reports-every-hire 3 \
  "$(grep -c ": WOULD hire (new box — engine crew@$UP_VERSION, cron armed)$" <<<"$up_new_out" || true)"
case "$up_new_out" in
  *'up --dry-run: 3 would be created, 0 started, 3 hired'*) r1=complete ;;
  *) r1="$up_new_out" ;;
esac
t cli-up-dry-run-all-new-summary complete "$r1"
t cli-up-dry-run-all-new-touches-nothing "" "$(cat "$UPCALLS")"

up_reset
if up_dry_out="$(up_run --dry-run 2>&1)"; then up_dry_rc=0; else up_dry_rc=$?; fi
t cli-up-dry-run-mixed-exits-zero 0 "$up_dry_rc"
t cli-up-dry-run-new-box-hires 1 \
  "$(grep -c "^fresh: WOULD hire (new box — engine crew@$UP_VERSION, cron armed)$" <<<"$up_dry_out" || true)"
t cli-up-dry-run-existing-wording 2 \
  "$(grep -c ": WOULD hire (currently: crew@$UP_VERSION fixture)$" <<<"$up_dry_out" || true)"
case "$up_dry_out" in
  *'up --dry-run: 1 would be created, 1 started, 3 hired'*) r1=complete ;;
  *) r1="$up_dry_out" ;;
esac
t cli-up-dry-run-summary complete "$r1"
t cli-up-dry-run-does-not-mutate "" "$(grep '^mutate:' "$UPCALLS" || true)"
t cli-up-dry-run-does-not-probe-new-box "" "$(grep ':fresh$' "$UPCALLS" || true)"
dry_hires="$(grep -c ': WOULD hire ' <<<"$up_dry_out" || true)"

up_reset
if up_run >/dev/null 2>&1; then up_real_rc=0; else up_real_rc=$?; fi
t cli-up-real-run-mixed-exits-zero 0 "$up_real_rc"
t cli-up-dry-run-hire-count-matches-real "$dry_hires" \
  "$(grep -c '^hire:' "$UPCALLS" || true)"
t cli-up-real-run-still-creates-and-starts 'mutate:new:fresh
mutate:start:stopped' "$(grep '^mutate:' "$UPCALLS" || true)"

# create-all is a fleet convergence verb: one failed box must not prevent the
# remaining roster rows from being attempted, and the final report is the
# operator's record of the partial run (#219).
CACONF="$TMP/create-all-config"
CASHIM="$TMP/create-all-bin"
CA_CALLS="$TMP/create-all-calls"
mkdir -p "$CACONF" "$CASHIM"
cp "$ROOT/examples/fleet.conf" "$ROOT/examples/repos.txt" \
  "$ROOT/examples/notify-repos.txt" "$CACONF/"
cat >"$CACONF/fleet.roster" <<'EOF'
one claude triage
two codex builder
three grok reviewer
four kimi reviewer
five claude reviewer
six codex reviewer
seven grok reviewer
EOF
cat >"$CASHIM/box" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  list) printf '%s\n' "${BOX_LIST:-[]}" ;;
  new)
    name=""
    while [ "$#" -gt 0 ]; do
      case "$1" in --name) name="$2"; shift 2 ;; *) shift ;; esac
    done
    printf '%s\n' "$name" >>"$CA_CALLS"
    [ "$name" != "${FAIL_NAME:-}" ]
    ;;
  root) cat >/dev/null ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$CASHIM/box"
ca_run() {
  env CREW_CONFIG_DIR="$CACONF" CA_CALLS="$CA_CALLS" \
    BOX_LIST="${BOX_LIST:-[]}" FAIL_NAME="${FAIL_NAME:-}" \
    PATH="$CASHIM:$PATH" bash "$CLIBIN" create-all
}
BOX_LIST='[{"name":"three"}]' FAIL_NAME=four
: >"$CA_CALLS"
if ca_out="$(ca_run 2>&1)"; then ca_rc=0; else ca_rc=$?; fi
t cli-create-all-partial-is-nonzero 1 "$ca_rc"
t cli-create-all-continues-after-failure "one
two
four
five
six
seven" "$(cat "$CA_CALLS")"
case "$ca_out" in
  *"create-all: 5 created, 1 existing, 1 failed (four)."*) r1=complete ;;
  *) r1="$ca_out" ;;
esac
t cli-create-all-partial-summary complete "$r1"

# The all-pass path retains the established closing text byte-for-byte.
BOX_LIST='[]' FAIL_NAME=''
: >"$CA_CALLS"
if ca_all_out="$(ca_run 2>&1)"; then ca_all_rc=0; else ca_all_rc=$?; fi
t cli-create-all-all-pass-is-zero 0 "$ca_all_rc"
case "$ca_all_out" in
  *"7 created. Next: log each new box into GitHub (crew login <box> gh"*) r1=unchanged ;;
  *) r1="$ca_all_out" ;;
esac
t cli-create-all-all-pass-summary-unchanged unchanged "$r1"

# ...and `crew upgrade --bogus` took the flag as a BOX NAME, printing
# "upgrade FAILED on --bogus" and exiting 0 — a report, not a verdict (kimi).
t cli-upgrade-unknown-flag-is-2  2 "$(crewrc upgrade --bogus)"

# The mirror of the missing-value case: an argument BEYOND the synopsis was
# silently ignored. `crew help hire unexpected` printed hire's help and exited
# 0 (codex, round 2). The verbs with while-loop parsers already refused these;
# the ones reading "${1:-}" positionally never looked.
overrun=""
for spec in "help hire junk" "status a b" "profiles junk" "down junk" \
            "create-all junk" "gold a b c"; do
  # shellcheck disable=SC2086  # splitting the spec into argv is the point
  rc="$(crewrc $spec)"
  [ "$rc" = 2 ] || overrun="$overrun [$spec->$rc]"
done
t cli-excess-arguments-are-2 "" "$overrun"
# ...and the accepted forms still work, so the guard cannot over-reach.
t cli-help-one-arg-still-ok  0 "$(crewrc help hire)"
t cli-help-no-arg-still-ok   0 "$(crewrc help)"

# resolve_engine's ref failures split the same way (codex, round 3). Three are
# invocation faults — a shape that can never be valid, a ref resolving to
# nothing, a ref in the wrong form for the mode — and exit 2. Shared by
# `hire --ref`, `hire-all --ref` and `upgrade --ref`, so assert it on each.
badref=""
for spec in "upgrade --all --ref -bad" "hire somebox --ref -bad" "hire-all --ref -bad" \
            "upgrade --all --ref nosuchref-xyz"; do
  # shellcheck disable=SC2086  # splitting the spec into argv is the point
  rc="$(crewrc $spec)"
  [ "$rc" = 2 ] || badref="$badref [$spec->$rc]"
done
t cli-malformed-ref-is-2 "" "$badref"

# A typo points somewhere rather than only failing.
case "$(crewcli hier 2>&1)" in *"did you mean 'hire'"*) r1=suggested ;; *) r1=SILENT ;; esac
t cli-typo-suggests suggested "$r1"

# --version names the version AND the root: with two installs on PATH, the
# root is how you settle which crew you just ran.
ver_out="$(crewcli --version 2>&1)"
case "$ver_out" in "crew $(head -1 "$ROOT/VERSION" | tr -d '\r\n') ("*")") r1=named ;; *) r1="$ver_out" ;; esac
t cli-version-names-version-and-root named "$r1"

# `adopt` is retired but must not break a caller — and must not be advertised.
case "$(crewcli adopt 2>&1)" in *"'adopt' is now 'hire'"*) r1=warned ;; *) r1=SILENT ;; esac
t cli-adopt-alias-warns warned "$r1"
case "$help_all" in *adopt*) r1=ADVERTISED ;; *) r1=hidden ;; esac
t cli-adopt-not-in-help hidden "$r1"

# The header comment is no longer a second command list. It used to BE the
# help output, and it drifted; a reader who re-adds a verb table there
# re-creates the defect #97 closed.
# The shape being forbidden is a LISTING — an indented comment line that
# begins with `crew <verb>`, which is exactly how the old table was written
# and how it drifted. Prose that quotes a command mid-sentence is fine and is
# not what re-creates the defect; matching on that would forbid explaining it.
relisted="$(sed -n '2,/^set -euo pipefail/p' "$CLIBIN" | grep -cE '^#[[:space:]]+crew [a-z-]+' || true)"
t cli-header-is-not-a-command-list 0 "$relisted"

# --- the examples fallback creates and arms NOTHING (#216) ------------------
# A host with no operator config at all resolves to $CREW_ROOT/examples and,
# before this, presented as a fully configured seven-box fleet: `crew up`
# there created seven boxes and armed cron against the three live
# repositories the shipped registry then named. The fallback itself stays —
# it is deliberate and the config rehearsal covers it. What it loses is the
# ability to create or arm.
#
# The fixture must reproduce the REPORTED environment exactly, because every
# other test in this file arrives here through a configured path: HOME with no
# .config/crew, XDG unset, CREW_CONFIG_DIR unset, and a $PWD carrying no
# fleet.roster. Get any one of those wrong and resolution lands on an operator
# directory, CONFIG_IS_OPERATOR is 1, and the whole block asserts nothing.
FBHOME="$TMP/fallback-home"
FBPWD="$TMP/fallback-pwd"
mkdir -p "$FBHOME" "$FBPWD"
fbcrew() {  # stdout+stderr, from the unconfigured host
  (cd "$FBPWD" && env -u CREW_CONFIG_DIR -u XDG_CONFIG_HOME -u CREW_ROSTER \
    HOME="$FBHOME" PATH="$CLISHIM:$PATH" bash "$CLIBIN" "$@" 2>&1)
}
fbrc() {
  (cd "$FBPWD" && env -u CREW_CONFIG_DIR -u XDG_CONFIG_HOME -u CREW_ROSTER \
    HOME="$FBHOME" PATH="$CLISHIM:$PATH" bash "$CLIBIN" "$@" >/dev/null 2>&1)
  echo $?
}

# The fixture proves itself first: if this says operator, every assertion
# below is vacuous.
case "$(fbcrew status)" in
  *"NO operator fleet definition"*) r1=fallback ;;
  *) r1=OPERATOR ;;
esac
t cli-fallback-fixture-is-really-the-fallback fallback "$r1"

# Every mutating verb refuses, and every one of them names `crew init` — the
# refusal is only useful if it says what to do instead. Asserted per verb
# rather than on a sample: the defect was per-call-site and so is the fix.
#
# `floor` refuses too (#244) and is deliberately NOT in this list: fbrc runs
# each spec in the FOREGROUND with no timeout, so a regressed floor refusal
# would serve until the CI job's own limit rather than fail here. Its cases
# live in fleet-floor/test/cli.sh, which owns the verb, caps every process it
# starts and watches the port. Add it here and this suite hangs on the day the
# assertion matters.
refused="" unnamed=""
while IFS= read -r spec; do
  [ -n "$spec" ] || continue
  # shellcheck disable=SC2086  # splitting the spec into argv is the point
  [ "$(fbrc $spec)" != 0 ] || refused="$refused [$spec]"
  # shellcheck disable=SC2086
  case "$(fbcrew $spec)" in *"crew init"*) : ;; *) unnamed="$unnamed [$spec]" ;; esac
done <<'SPECS'
new claude-triage
create-all
hire claude-triage
hire-all
up
down
upgrade --all
gold somebox
SPECS
t cli-fallback-mutating-verbs-refuse "" "$refused"
t cli-fallback-refusal-names-crew-init "" "$unnamed"

# ...and the read-only verbs still WORK, because inspecting a host in this
# state is exactly what they are for. A fix that made `crew status` refuse
# would take away the one instrument that explains the refusals.
t cli-fallback-status-still-works   0 "$(fbrc status)"
t cli-fallback-profiles-still-works 0 "$(fbrc profiles)"
t cli-fallback-dry-run-still-works  0 "$(fbrc up --dry-run)"

# Each of them says what it is reading. The reported symptom was a table
# nobody could tell apart from a configured fleet's, so the banner is the
# fix's user-visible half and is asserted by content, not by presence.
bannerless=""
for verb in status profiles; do
  case "$(fbcrew "$verb")" in
    *"NO operator fleet definition"*"$ROOT/examples"*) : ;;
    *) bannerless="$bannerless [$verb]" ;;
  esac
done
case "$(fbcrew up --dry-run)" in
  *"NO operator fleet definition"*"$ROOT/examples"*) : ;;
  *) bannerless="$bannerless [up --dry-run]" ;;
esac
t cli-fallback-read-only-verbs-banner "" "$bannerless"

# The banner is on stderr, so the tables stay machine-readable: a row-parsing
# caller must not have to filter it back out. This is the assertion that keeps
# a later "make it more visible" edit from breaking every such caller silently.
fb_stdout="$( (cd "$FBPWD" && env -u CREW_CONFIG_DIR -u XDG_CONFIG_HOME -u CREW_ROSTER \
  HOME="$FBHOME" PATH="$CLISHIM:$PATH" bash "$CLIBIN" status 2>/dev/null) )"
case "$fb_stdout" in
  *"NO operator fleet definition"*) r1=ON_STDOUT ;;
  *MEMBER*) r1="rows-only" ;;
  *) r1="$fb_stdout" ;;
esac
t cli-fallback-banner-is-on-stderr rows-only "$r1"

# THE REGRESSION THAT MATTERS MORE THAN THE BUG: a real fleet must behave
# exactly as before. A fix that makes configured hosts refuse is a fleet
# outage; the bug it replaces is one confusing table.
OPCONF="$TMP/op-config"
mkdir -p "$OPCONF"
cp "$ROOT/examples/fleet.roster" "$ROOT/examples/fleet.conf" "$OPCONF/"
printf '# an operator registry\nfixture/operator-repo\n' >"$OPCONF/repos.txt"
printf '# an operator notify registry\nfixture/operator-repo\n' >"$OPCONF/notify-repos.txt"
opcrew() {
  (cd "$FBPWD" && env -u XDG_CONFIG_HOME -u CREW_ROSTER CREW_CONFIG_DIR="$OPCONF" \
    HOME="$FBHOME" PATH="$CLISHIM:$PATH" bash "$CLIBIN" "$@" 2>&1)
}
overreach=""
while IFS= read -r spec; do
  [ -n "$spec" ] || continue
  # shellcheck disable=SC2086  # splitting the spec into argv is the point
  case "$(opcrew $spec)" in
    *"refuses under the shipped example"*|*"NO operator fleet definition"*)
      overreach="$overreach [$spec]" ;;
  esac
done <<'SPECS'
status
profiles
up --dry-run
new claude-triage
create-all
hire claude-triage
hire-all
up
down
upgrade --all
gold somebox
SPECS
t cli-operator-config-never-refused-or-bannered "" "$overreach"

# #822: $PWD is no longer a resolution hop. crew is one service per machine,
# and the fleets it runs are the service's index; a config directory you
# happen to stand in is not one of them, so it reads as the examples (with the
# banner) and nothing in it is acted on.
pwdcrew_out="$(cd "$OPCONF" && env -u CREW_CONFIG_DIR -u XDG_CONFIG_HOME -u CREW_ROSTER \
  HOME="$FBHOME" PATH="$CLISHIM:$PATH" bash "$CLIBIN" status 2>&1)"
case "$pwdcrew_out" in
  *"NO operator fleet definition"*) r1=BANNERED ;;
  *) r1=clean ;;
esac
t cli-pwd-is-not-a-fleet-definition BANNERED "$r1"

# The shipped registry ships EMPTY. Asserted by parsing rather than by diffing
# a literal, so a future edit that re-adds a live repository reds this instead
# of shipping a scaffold aimed at somebody else's board.
t cli-examples-registry-is-empty 0 \
  "$(grep -cvE '^[[:space:]]*(#|$)' "$ROOT/examples/repos.txt" || true)"

# ...and the same must be true one hop later, of what an operator actually
# gets: `crew init` seeds from examples/, so a fresh fleet definition starts
# aimed at nothing and stays that way until the operator names a repo.
INIT_TARGET="$TMP/init-seeded"
init_rc="$(fbrc init "$INIT_TARGET")"
t cli-init-still-works-under-fallback 0 "$init_rc"
t cli-init-seeds-an-empty-registry 0 \
  "$(grep -cvE '^[[:space:]]*(#|$)' "$INIT_TARGET/repos.txt" 2>/dev/null || true)"

# Validation parity: the completeness check ran only for operator definitions,
# so the LEAST trusted directory got the LEAST verification. Both directions
# are asserted, because the property is that the check does not care who wrote
# the directory.
FBROOT="$TMP/fallback-root"
mkdir -p "$FBROOT/cli"
cp "$CLIBIN" "$FBROOT/cli/crew"
cp "$ROOT/VERSION" "$FBROOT/VERSION"
ln -s "$SHARED" "$FBROOT/shared"
cp -R "$ROOT/examples" "$FBROOT/examples"
rm -f "$FBROOT/examples/repos.txt"
fb_incomplete="$( (cd "$FBPWD" && env -u CREW_CONFIG_DIR -u XDG_CONFIG_HOME -u CREW_ROSTER \
  HOME="$FBHOME" PATH="$CLISHIM:$PATH" bash "$FBROOT/cli/crew" status 2>&1) )"
case "$fb_incomplete" in
  *"is incomplete; missing: repos.txt"*) r1=refused ;;
  *) r1="$fb_incomplete" ;;
esac
t cli-fallback-incompleteness-is-fatal refused "$r1"

# fleet.conf is named by the same criterion, so it is asserted by the same
# route rather than assumed to follow from repos.txt.
FBROOT2="$TMP/fallback-root-noconf"
mkdir -p "$FBROOT2/cli"
cp "$CLIBIN" "$FBROOT2/cli/crew"
cp "$ROOT/VERSION" "$FBROOT2/VERSION"
ln -s "$SHARED" "$FBROOT2/shared"
cp -R "$ROOT/examples" "$FBROOT2/examples"
rm -f "$FBROOT2/examples/fleet.conf"
fb_noconf="$( (cd "$FBPWD" && env -u CREW_CONFIG_DIR -u XDG_CONFIG_HOME -u CREW_ROSTER \
  HOME="$FBHOME" PATH="$CLISHIM:$PATH" bash "$FBROOT2/cli/crew" status 2>&1) )"
case "$fb_noconf" in
  *"is incomplete; missing: fleet.conf"*) r1=refused ;;
  *) r1="$fb_noconf" ;;
esac
t cli-fallback-missing-fleet-conf-is-fatal refused "$r1"

OPINCOMPLETE="$TMP/op-incomplete"
mkdir -p "$OPINCOMPLETE"
cp "$ROOT/examples/fleet.roster" "$ROOT/examples/fleet.conf" "$OPINCOMPLETE/"
op_incomplete="$( (cd "$FBPWD" && env -u XDG_CONFIG_HOME -u CREW_ROSTER \
  CREW_CONFIG_DIR="$OPINCOMPLETE" HOME="$FBHOME" PATH="$CLISHIM:$PATH" \
  bash "$CLIBIN" status 2>&1) )"
case "$op_incomplete" in
  *"is incomplete; missing: repos.txt"*) r1=refused ;;
  *) r1="$op_incomplete" ;;
esac
t cli-operator-incompleteness-is-fatal refused "$r1"

# --- CI split: route the browser walk without dropping coverage (#138) -----
# Repo furniture, in the same family as valid_version-parity above: assertions
# about a file the engine never executes, kept here because the property is
# anti-drift and every way of losing it is silent.
# Since #979 the two loops are one workflow, ci.yml: ci-shell's native
# filter is its trigger, and the walk's own filter is floor-wake.sh, read by
# the shell loop's plan job. The verdicts keep their names.
CI_YML="$ROOT/.github/workflows/ci.yml"
CI_WAKE="$ROOT/.github/ci/floor-wake.sh"

ci_paths() {
  trigger="$1"
  workflow="$2"
  awk -v trigger="$trigger" '
    $0 == "  " trigger ":" { in_trigger = 1; next }
    in_trigger && /^  [[:alnum:]_-]+:/ { exit }
    in_trigger && /^    paths: \[/ {
      sub(/^    paths: \[/, "")
      sub(/\]$/, "")
      print
    }
  ' "$workflow" \
    | tr ',' '\n' | tr -d " '\"" | sed '/^$/d' | sort -u
}

ci_paths_line() {
  trigger="$1"
  workflow="$2"
  awk -v trigger="$trigger" '
    $0 == "  " trigger ":" { in_trigger = 1; next }
    in_trigger && /^  [[:alnum:]_-]+:/ { exit }
    in_trigger && /^    paths: \[/ { print; exit }
  ' "$workflow"
}

# The old filter's product paths survive. Naming .ceremony/** prevents the
# filter from dropping the path that caught #363; since #756 it also routes
# the loops' own planner and map (.github/ci/**). The workflow's own file is
# its self-edit.
CI_EXPECTED="$(printf '%s\n' \
  '.ceremony/**' '.github/ci/**' '.github/workflows/ci.yml' \
  'cli/**' 'dist/**' 'drill/**' 'examples/**' 'fleet-floor/**' 'install.sh' 'shared/**' | sort)"
CI_PR_PATHS="$(ci_paths pull_request "$CI_YML")"
t ci-pull-push-paths-are-identical "$(ci_paths_line push "$CI_YML")" "$(ci_paths_line pull_request "$CI_YML")"
t ci-path-filter-preserves-coverage "$CI_EXPECTED" "$CI_PR_PATHS"
case "$CI_PR_PATHS" in *'.ceremony/**'*) r1=present ;; *) r1=MISSING ;; esac
t ci-keeps-ceremony-fixtures present "$r1"

# The walk wakes on ci-floor.yml's old filters, path for path: on a pull
# request for the floor, the workflow, cli/crew and shared/lib/host/** (#902);
# on a push to main for the floor and the workflow only. Each of those paths
# also passes ci.yml's own filter, or the walk could never wake for it.
ci_wake() { printf '%s\n' "$2" | "$CI_WAKE" --classify "$1" 2>/dev/null; }
for ci_p in fleet-floor/src/app.js .github/workflows/ci.yml cli/crew shared/lib/host/run.sh; do
  t "ci-floor-wakes-on-a-pr-for[$ci_p]" floor=true "$(ci_wake pr "$ci_p")"
done
for ci_p in fleet-floor/src/app.js .github/workflows/ci.yml; do
  t "ci-floor-wakes-on-a-push-for[$ci_p]" floor=true "$(ci_wake push "$ci_p")"
done
for ci_p in cli/crew shared/lib/host/run.sh; do
  t "ci-floor-sleeps-on-a-push-for[$ci_p]" floor=false "$(ci_wake push "$ci_p")"
done
t ci-floor-sleeps-for-the-engine floor=false "$(ci_wake pr shared/lib/common/ledger.sh)"
t ci-floor-sleeps-for-a-docs-change floor=false "$(ci_wake pr README.md)"
ci_unfiltered=""
for ci_p in fleet-floor/src/app.js .github/workflows/ci.yml cli/crew shared/lib/host/run.sh; do
  ci_hit=0
  while IFS= read -r ci_glob; do
    # shellcheck disable=SC2053  # the filter's glob, matched as a pattern
    [[ "$ci_p" == ${ci_glob//\*\*/*} ]] && ci_hit=1
  done <<<"$CI_PR_PATHS"
  [ "$ci_hit" -eq 1 ] || ci_unfiltered="$ci_unfiltered $ci_p"
done
t ci-every-floor-path-reaches-the-workflow "" "$ci_unfiltered"

# The routing cases, plus the load-bearing CLI coverage on the cheap side.
case "$CI_PR_PATHS" in *'shared/**'*) r1=present ;; *) r1=MISSING ;; esac
t ci-shared-routes-to-shell present "$r1"
case "$CI_PR_PATHS" in *'cli/**'*) r1=present ;; *) r1=MISSING ;; esac
t ci-cli-routes-to-shell present "$r1"
case "$CI_PR_PATHS" in *'fleet-floor/**'*) r1=whole-tree ;; *) r1=MISSING ;; esac
t ci-fleet-floor-whole-tree-routes-to-shell whole-tree "$r1"
# The headless floor suite is a matrix leg since #756: the planner names it
# and the runner executes it.
if grep -q 'fleet-floor/test/run.sh" --no-browser' "$ROOT/.github/ci/run-suite.sh" \
   && grep -q 'floor-no-browser' <<<"$("$ROOT/.github/ci/plan.sh" --all)"; then r1=covered; else r1=DROPPED; fi
t ci-shell-runs-floor-cli-fixtures covered "$r1"
# Native paths do the workflow's routing; a billed filter job is forbidden
# (#138). The walk's wake rides the plan job the shell loop runs anyway.
if grep -Eq 'paths-filter|filter-changes|^  changes:' "$CI_YML"; then r1=BILLED; else r1=native; fi
t ci-routing-uses-native-paths native "$r1"
# The wake is a step of plan, and plan exports it.
ci_plan_job="$(awk '$0 == "  plan:" {p=1; next} p && /^  [a-z-]+:$/ {exit} p' "$CI_YML")"
t ci-floor-wake-rides-the-plan-job 1 "$(grep -c '\.github/ci/floor-wake\.sh --pr' <<<"$ci_plan_job")"
# shellcheck disable=SC2016  # Match the literal GitHub expression in YAML.
t ci-plan-exports-the-wake 1 "$(grep -Fc 'floor: ${{ steps.floor.outputs.floor }}' <<<"$ci_plan_job")"
# shellcheck disable=SC2016  # Match the literal GitHub expression in YAML.
t ci-a-forced-push-wakes-the-walk 1 "$(grep -Fc 'FORCED: ${{ github.event.forced }}' <<<"$ci_plan_job")"
# ...and reaches floor-wake.sh, whose own tests wake on it (push-forced-wakes).
# shellcheck disable=SC2016  # Match the literal shell text in YAML.
t ci-the-push-wake-reads-forced 1 "$(grep -Fc 'floor-wake.sh --push "$GITHUB_REPOSITORY" "$BEFORE" "$AFTER" "$FORCED"' <<<"$ci_plan_job")"
# Every workflow opens with its `# category:` line, from the guide's
# vocabulary (#979).
for wf in "$ROOT"/.github/workflows/*.yml; do
  case "$(head -1 "$wf")" in
    "# category: "build | "# category: "test | "# category: "release | "# category: "deploy | "# category: "housekeeping | "# category: "guard) r1=ok ;;
    *) r1="NO-CATEGORY: $(head -1 "$wf")" ;;
  esac
  t "workflow-$(basename "$wf" .yml)-has-a-category" ok "$r1"
done
# checks.yml: one `guards` job on every PR — no paths filter, no draft gate —
# and the scope half runs after a red release gate, the shellcheck it needs too.
CHECKS_YML="$ROOT/.github/workflows/checks.yml"
t checks-has-one-job-named-guards "guards" "$(awk '/^jobs:/{j=1;next} j && /^  [a-z-]+:$/{sub(/^  /,"");sub(/:$/,"");print}' "$CHECKS_YML" | paste -sd, -)"
# The check's NAME, the one a reader of the PR sees, is the job's `name:`.
t checks-check-name-is-guards guards "$(sed -n 's/^    name: //p' "$CHECKS_YML")"
t checks-has-no-paths-filter 0 "$(grep -v '^ *#' "$CHECKS_YML" | grep -c 'paths')"
t checks-has-no-draft-gate 0 "$(grep -v '^ *#' "$CHECKS_YML" | grep -c 'draft')"
# Each scope-coverage step, and each of the three shellcheck steps (cache,
# fetch, PATH), carries `!cancelled()` on its next line.
t checks-scope-steps-survive-a-red-gate "5 0" "$(awk '/^      - name: (.*scope-coverage|every tracked path)/{n++; getline l; if (l !~ /if: .*!cancelled\(\)/) bad++} END{print n+0, bad+0}' "$CHECKS_YML")"
# shellcheck disable=SC2016  # Match the literal GitHub expressions in YAML.
t checks-shellcheck-survives-a-red-gate 3 "$(grep -Ec '^ +(- )?if: \$\{\{ !cancelled\(\)( && steps\.shellcheck-cache\.outputs\.cache-hit != .true.)? \}\}$' <<<"$(sed -n '/actions\/cache@/,/name: shellcheck (stamps-only suite)/p' "$CHECKS_YML")")"
for ci_job in floor-plan static; do
  ci_if="$(awk -v j="  $ci_job:" '$0 == j {p=1; next} p && /^  [a-z-]+:$/ {exit} p && /^    if:/ {print; exit}' "$CI_YML")"
  case "$ci_if" in *"needs.plan.outputs.floor == 'true'"*) r1=woken ;; *) r1=UNGATED ;; esac
  t "ci-floor-$ci_job-waits-for-the-wake" woken "$r1"
done
# A walk nobody evaluated must not read as one with nothing to do: ci-floor
# skips on a sleeping wake only when plan succeeded.
ci_if="$(awk '$0 == "  ci-floor:" {p=1; next} p && /^  [a-z-]+:$/ {exit} p && /^    if:/ {print; exit}' "$CI_YML")"
case "$ci_if" in *"needs.plan.result != 'success' || needs.plan.outputs.floor == 'true'"*) r1=fail-closed ;; *) r1=OPEN ;; esac
t ci-floor-verdict-runs-when-plan-failed fail-closed "$r1"

# The suite job's namespace checks (services, bus, mechanic-service, #1012)
# run, never silently skip: the runner's AppArmor restriction is lifted, and
# namespaces still unavailable after it fail the job.
ci_suite="$(awk '$0 == "  suite:" {p=1; next} p && /^  [a-z-]+:$/ {exit} p' "$CI_YML")"
t ci-suite-lifts-the-userns-restriction 1 "$(grep -c 'sudo sysctl -qw kernel.apparmor_restrict_unprivileged_userns=0' <<<"$ci_suite")"
t ci-suite-fails-without-namespaces 1 "$(grep -cE '^ *else echo "::error title=user namespaces::.*"; exit 1; fi$' <<<"$ci_suite")"
t ci-suite-namespaces-before-the-suite 1 "$(awk '/apparmor_restrict_unprivileged_userns=0/ {a=NR} /run-suite.sh/ {r=NR} END {print (a && r && a < r) ? 1 : 0}' <<<"$ci_suite")"

# The workflow keeps the draft wake/gate, per-ref cancellation and the
# push-to-main post-merge run. A missing half is a checkless current head.
ci_yml="$CI_YML"
ci_name=ci
ci_types=",$(sed -n 's/^ *types: *\[\(.*\)\].*$/\1/p' "$ci_yml" | tr -d ' '),"
for ev in opened synchronize reopened ready_for_review; do
  case "$ci_types" in *",$ev,"*) r1=present ;; *) r1=MISSING ;; esac
  t "$ci_name-trigger-fires-on[$ev]" present "$r1"
done
# The draft gate sits on the first job — `plan`, which every other job
# reaches through, directly or by its wake.
ci_if="$(awk '/^  [a-z-]+:$/{p=1} p && /^    if:/{print; exit}' "$ci_yml")"
case "$ci_if" in *github.event.pull_request.draft*) r1=payload ;; *) r1=MISSING ;; esac
t "$ci_name-gates-on-draft-payload" payload "$r1"
case "$ci_if" in *state:*|*label*) r1=LABEL ;; *) r1="payload-only" ;; esac
t "$ci_name-gate-is-not-label" payload-only "$r1"
case "$ci_if" in *github.event_name*) r1=explicit ;; *) r1=COERCION ;; esac
t "$ci_name-push-exemption-is-explicit" explicit "$r1"
ci_if="$(awk '$0 == "  lint:" {p=1; next} p && /^  [a-z-]+:$/ {exit} p && /^    if:/ {print; exit}' "$ci_yml")"
case "$ci_if" in *github.event.pull_request.draft*) r1=payload ;; *) r1=MISSING ;; esac
t "$ci_name-lint-gates-on-draft-payload" payload "$r1"
t "$ci_name-pushes-run-on-main" 1 "$(grep -c '^    branches: \[main\]$' "$ci_yml")"
t "$ci_name-push-preserves-the-filter" "$CI_EXPECTED" "$(ci_paths push "$ci_yml")"
ci_group="$(sed -n 's/^  group: *//p' "$ci_yml")"
# A newer push to a PR cancels its older run, per ref; a push to main, the
# schedule and a dispatch never cancel one another (#979): an engine push to
# main must not cancel a floor walk its own range does not owe again.
# shellcheck disable=SC2016  # Match the literal GitHub expression in YAML.
case "$ci_group" in *"github.event_name == 'pull_request' && github.ref || github.run_id"*) r1=per-pr-ref ;; *) r1=WRONG ;; esac
t "$ci_name-concurrency-cancels-only-within-a-pr" per-pr-ref "$r1"
t "$ci_name-cancels-superseded-runs" 1 "$(grep -c '^  cancel-in-progress: true$' "$ci_yml")"

# Every old step is routed. The expensive browser invocation exists only on
# the floor side; the cheap side runs every suite as a matrix leg (#756): the
# planner's full plan names each one, and the runner maps the id to its file.
t ci-verdict-names-are-kept "ci-floor ci-shell" \
  "$(sed -n 's/^    name: \(ci-.*\)$/\1/p' "$CI_YML" | sort -u | paste -sd' ' -)"
# Every job's check name is distinct within the workflow: the engine groups
# a head's checks by name and workflow, so two jobs sharing one would let
# either stand in for the other.
# The matrix names expand at run time — every suite id, and `floor <part>`
# for every floor part — so the check sees them expanded beside the literals.
ci_check_names="$(
  # shellcheck disable=SC2016  # The literal GitHub expression markers.
  ci_suites="$("$ROOT/.github/ci/plan.sh" --all | sed -n 's/^suites=//p' | jq -r '.[]')"
  ci_parts="$("$ROOT/fleet-floor/test/run.sh" --print-parts)"
  # shellcheck disable=SC2016  # The literal GitHub expression markers.
  while IFS= read -r n; do
    case "$n" in
      *'${{ matrix.suite }}'*) while IFS= read -r v; do printf '%s\n' "${n//'${{ matrix.suite }}'/$v}"; done <<<"$ci_suites" ;;
      *'${{ matrix.part }}'*) while IFS= read -r v; do printf '%s\n' "${n//'${{ matrix.part }}'/$v}"; done <<<"$ci_parts" ;;
      *'${{'*) printf 'UNEXPANDED %s\n%s\n' "$n" "UNEXPANDED $n" ;;
      *) printf '%s\n' "$n" ;;
    esac
  done < <(sed -n 's/^    name: //p' "$CI_YML")
)"
t ci-job-names-are-distinct "" "$(sort <<<"$ci_check_names" | uniq -d)"
t ci-job-names-see-the-matrices 1 "$(grep -cx 'floor cli' <<<"$ci_check_names")"
CI_PLAN_ALL="$("$ROOT/.github/ci/plan.sh" --all | sed -n 's/^suites=//p' | jq -r '.[]')"
for suite_id in install-lifecycle artifact install-drill drill-teardown floor-no-browser; do
  t "ci-shell-keeps[$suite_id]" 1 "$(grep -cx "$suite_id" <<<"$CI_PLAN_ALL")"
done
# ...and every engine suite run.sh loops is a leg too, so the split loses none.
ci_suites_missing=""
while IFS= read -r suite_id; do
  grep -qx "$suite_id" <<<"$CI_PLAN_ALL" || ci_suites_missing="$ci_suites_missing $suite_id"
done < <(sed -n '/^SUITES=(/,/)/p' "$ROOT/shared/test/lib.sh" | tr -d '()' | sed 's/^SUITES=//' | tr -s ' \n' '\n' | sed '/^$/d')
t ci-shell-matrix-covers-every-run-sh-suite "" "$ci_suites_missing"
t ci-shell-runs-the-matrix-through-the-runner 1 "$(grep -Fc 'run: .github/ci/run-suite.sh' "$CI_YML")"
t ci-floor-keeps-python-syntax 1 "$(grep -Fc 'python3 -m py_compile fleet-floor/server/floor.py' "$CI_YML")"
t ci-floor-keeps-browser-gate 1 "$(grep -Fc 'FLOOR_TEST_REQUIRE_BROWSER=1 fleet-floor/test/run.sh' "$CI_YML")"
t ci-floor-keeps-built-page-check 1 "$(grep -Fc 'git diff --exit-code -- fleet-floor/index.html' "$CI_YML")"
# shellcheck disable=SC2016  # Match the literal loop variable in workflow YAML.
t ci-floor-keeps-bash-syntax 2 "$(grep -Fc 'bash -n "$f"' "$CI_YML")"
t ci-floor-keeps-shellcheck 1 "$(grep -c '^      - name: shellcheck (floor)$' "$CI_YML")"

# The cheap cross-layer contracts that make a browser skip safe (#138 edges 1
# and 6). cmd_floor must keep the server/build/env bridge, and every operator
# command the console names must remain in the CLI's dispatch table.
CI_CREW="$ROOT/cli/crew"
CI_FLOOR_FN="$(sed -n '/^cmd_floor()/,/^}/p' "$CI_CREW")"
case "$CI_FLOOR_FN" in *'fleet-floor/index.html'*'CREW_FLOOR_PORT='*'CREW_FLOOR_BIND='*'CREW_FLOOR_USER='*'CREW_FLOOR_PASS='*'CREW_FLOOR_INTERVAL='*'CREW_FLOOR_ROSTER='*'fleet-floor/server/floor.py'*) r1=bridged ;; *) r1=BROKEN ;; esac
t cli-floor-server-contract bridged "$r1"
CI_CONSOLE_VERBS='backup box config creds disk down drain engine fleet floor flow hire host init logout mechanic new operator pause planner policy pressure profiles queue resize sentinel start status stop unhire up upgrade usage'
CI_CONSOLE_PROSE_VERBS='and cut hangs makes on reads sources stopped would'
CI_CONSOLE_CANDIDATES="$(grep -ohE 'crew [a-z][a-z-]*' \
  "$ROOT/fleet-floor/server/floor.py" "$ROOT"/fleet-floor/server/floor/*.py \
  "$ROOT/fleet-floor/src/app.js" \
  | sed 's/^crew //' | sort -u \
  | grep -Ev "^($(printf '%s' "$CI_CONSOLE_PROSE_VERBS" | tr ' ' '|'))$")"
t floor-named-crew-verb-roster-is-complete "$CI_CONSOLE_VERBS" \
  "$(printf '%s\n' "$CI_CONSOLE_CANDIDATES" | paste -sd ' ' -)"
CI_COMMAND_ROWS="$(sed -n '/^CMDS=(/,/^)/p' "$CI_CREW")"
for verb in $CI_CONSOLE_VERBS; do
  if grep -q "crew $verb" "$ROOT/fleet-floor/server/floor.py" \
       "$ROOT"/fleet-floor/server/floor/*.py "$ROOT/fleet-floor/src/app.js" &&
     grep -q "^  \"$verb\\^" <<<"$CI_COMMAND_ROWS"; then
    r1=dispatchable
  else
    r1=MISSING
  fi
  t "floor-named-crew-verb-dispatches[$verb]" dispatchable "$r1"
done


suite_finish
