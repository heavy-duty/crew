#!/usr/bin/env bash
# shared/test/harness.sh — standalone suite for the suite harness itself.
#
# A suite must leave no process of its own behind. Before shared/test/reap.sh,
# review.sh alone left three `sleep 3600` per run (the detached-run watchdog),
# and on a shared box such leftovers pile up and once held a test lock. Here a
# tiny fixture suite starts every kind of leftover the real suites have shown —
# a plain background job, a child that escaped into its own session with
# setsid, a hanging stub's grandchild, and one that ignores TERM — exits, or is
# killed by TERM or ^C, and the guard checks that nothing carrying its token is
# still alive.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"

# The fixture: a suite in miniature. It sources lib.sh, as every suite does,
# records its token and shell flags, leaks, and then exits with a status the
# caller names, or hangs until a signal ends it. The leftovers are every kind
# the real suites have shown, plus one that ignores TERM, so a reaper that
# only ever sends TERM fails here.
fixture() {  # fixture <file> <set-line>
  sed "s|@SET@|$2|; s|@LIB@|$HERE/lib.sh|" >"$1" <<'FIXTURE'
#!/usr/bin/env bash
@SET@
source "@LIB@"
out="$1" rc="$2"
trap 'echo trapped >"$out/trap"' EXIT
trap 'echo int >"$out/int"; exit 9' INT
printf '%s\n' "${CREW_TEST_REAP_TOKEN:-}" >"$out/token"
printf '%s\n' "$-" >"$out/opts"
printf '%s\n' "$PPID" >"$out/sup"
IFS= read -r line || line=""
printf '%s\n' "$line" >"$out/stdin"
sleep 300 &
setsid sleep 300 </dev/null >/dev/null 2>&1 &
bash -c 'sleep 300 & echo $! >"$0"; wait' "$out/grand" &
bash -c 'trap "" TERM; sleep 300 & echo $! >"$0"; wait' "$out/deaf" &
for _ in $(seq 100); do
  [ -s "$out/grand" ] && [ -s "$out/deaf" ] && break
  sleep 0.05
done
: >"$out/ready"
if [ "$rc" = hang ]; then sleep 300 & wait; fi
if [ "$rc" = fail ]; then false; fi
exit "$rc"
FIXTURE
  chmod +x "$1"
}
fixture "$TMP/fixture.sh" 'set -uo pipefail'
# The same suite under `set -e`: no failing builtin in the supervisor may end
# it before the reap.
fixture "$TMP/strict.sh" 'set -euo pipefail'

ready() { for _ in $(seq 100); do [ -e "$1/ready" ] && return 0; sleep 0.1; done; }

alive() {  # alive <token> — how many processes still carry it
  if [ -z "$1" ]; then echo NO-TOKEN; return; fi
  test_reap_pids "$1" | n
}

# 1. A suite that exits on its own: status, stdin and its EXIT trap pass
#    through the supervisor, and every leftover is gone when it returns.
mkdir -p "$TMP/a"
rc=0
printf 'hello\n' | "$TMP/fixture.sh" "$TMP/a" 7 2>"$TMP/a/err" || rc=$?
tok_a="$(cat "$TMP/a/token" 2>/dev/null)"
t harness-fixture-runs-supervised 1 "$(grep -c '^crew-test-' <<<"$tok_a")"
t harness-fixture-exit-status-passes-through 7 "$rc"
t harness-fixture-stdin-passes-through hello "$(cat "$TMP/a/stdin" 2>/dev/null)"
t harness-fixture-own-exit-trap-runs trapped "$(cat "$TMP/a/trap" 2>/dev/null)"
t harness-fixture-leaves-nothing-behind 0 "$(alive "$tok_a")"
t harness-fixture-names-what-it-reaped 4 "$(grep -c 'outlived its suite: sleep 300' "$TMP/a/err")"

# 2. A suite killed from outside — suite-run.sh's timeout, a ^C — still has
#    its leftovers reaped, and reports the signal rather than success.
mkdir -p "$TMP/b"
"$TMP/fixture.sh" "$TMP/b" hang </dev/null 2>"$TMP/b/err" &
sup=$!
ready "$TMP/b"
kill -s TERM "$sup"
rc=0
wait "$sup" || rc=$?
tok_b="$(cat "$TMP/b/token" 2>/dev/null)"
t harness-killed-fixture-reports-the-signal 143 "$rc"
t harness-killed-fixture-leaves-nothing-behind 0 "$(alive "$tok_b")"

# 2b. ^C: bash starts a background job with INT ignored, and a signal ignored
#     at entry cannot even be trapped. The terminal's INT goes to the whole
#     foreground group (here a loop of suites in its own group); the suite's
#     own INT trap must run, the leftovers die, and the supervisor must die of
#     INT itself, or the loop calling it takes the trap's `exit 9` for an
#     ordinary failure and carries on to the next suite.
mkdir -p "$TMP/i"
# shellcheck disable=SC2016  # expanded by the loop's shell
setsid env --default-signal=INT,QUIT bash -c \
  '"$0" "$1" hang </dev/null 2>/dev/null; echo next >"$1/next"' \
  "$TMP/fixture.sh" "$TMP/i" &
loop=$!
ready "$TMP/i"
kill -s INT -- "-$loop"
# Bounded: a suite deaf to INT would otherwise hang here for the fixture's
# 300 s. Past the bound, TERM its supervisor (which still reaps) and fail.
for _ in $(seq 100); do kill -0 "$loop" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$loop" 2>/dev/null; then
  kill -s TERM "$(cat "$TMP/i/sup" 2>/dev/null)" 2>/dev/null
fi
rc=0
wait "$loop" || rc=$?
t harness-interrupt-reaches-the-suite-trap int "$(cat "$TMP/i/int" 2>/dev/null)"
t harness-interrupt-stops-a-loop-of-suites absent \
  "$([ -e "$TMP/i/next" ] && echo RAN-ON || echo absent)"
t harness-interrupt-kills-by-signal 130 "$rc"
t harness-interrupted-fixture-leaves-nothing-behind 0 "$(alive "$(cat "$TMP/i/token" 2>/dev/null)")"

# 2c. A suite under `set -euo pipefail` that fails: its status passes through
#     and the reap still runs.
mkdir -p "$TMP/e"
rc=0
"$TMP/strict.sh" "$TMP/e" fail </dev/null 2>/dev/null || rc=$?
t harness-strict-fixture-status-passes-through 1 "$rc"
t harness-strict-fixture-leaves-nothing-behind 0 "$(alive "$(cat "$TMP/e/token" 2>/dev/null)")"

# 2d. `bash -x suite.sh` still traces the suite: the flags carry into the
#     re-run rather than staying with the supervisor.
mkdir -p "$TMP/x"
bash -x "$TMP/fixture.sh" "$TMP/x" 0 </dev/null >/dev/null 2>&1
t harness-trace-flag-carries-into-the-suite x "$(grep -o x "$TMP/x/opts" 2>/dev/null)"

# 3. Each suite supervises itself, including one a suite starts: a fresh
#    token, so the inner suite's leftovers die with the inner suite.
mkdir -p "$TMP/c"
"$TMP/fixture.sh" "$TMP/c" 0 </dev/null 2>/dev/null
tok_c="$(cat "$TMP/c/token" 2>/dev/null)"
t harness-nested-suite-gets-its-own-token 1 \
  "$([ -n "$tok_c" ] && [ "$tok_c" != "${CREW_TEST_REAP_TOKEN:-}" ] && echo 1)"
t harness-nested-suite-leaves-nothing-behind 0 "$(alive "$tok_c")"

# 4. Sourcing lib.sh outside a script run (plan.test.sh reads SUITES with
#    `bash -c '. lib.sh'`) runs nothing twice and supervises nothing.
src_out="$(bash -c '. "$1" >/dev/null 2>&1; printf "%s:%s\n" "${#SUITES[@]}" "${CREW_TEST_REAP_TOKEN:-none}"' \
  _ "$HERE/lib.sh" | sed 's/^[1-9][0-9]*:/N:/')"
t harness-sourced-lib-is-not-supervised "N:${CREW_TEST_REAP_TOKEN:-none}" "$src_out"

suite_finish
