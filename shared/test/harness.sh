#!/usr/bin/env bash
# shared/test/harness.sh — standalone suite for the suite harness itself.
#
# A suite must leave no process of its own behind. Before shared/test/reap.sh,
# review.sh alone left three `sleep 3600` per run (the detached-run watchdog),
# and on a shared box such leftovers pile up and once held a test lock. Here a
# tiny fixture suite starts every kind of leftover the real suites have shown —
# a plain background job, a child that escaped into its own session with
# setsid, and a hanging stub's grandchild — exits, and the guard checks that
# nothing carrying its token is still alive.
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
# records its token, leaks, and then exits with a status the caller names.
# shellcheck disable=SC2016  # the fixture's own variables expand when it runs
printf '%s\n' '#!/usr/bin/env bash' 'set -uo pipefail' \
  "source '$HERE/lib.sh'" \
  'out="$1" rc="$2"' \
  'trap '"'"'echo trapped >"$out/trap"'"'"' EXIT' \
  'printf "%s\n" "${CREW_TEST_REAP_TOKEN:-}" >"$out/token"' \
  'IFS= read -r line || line=""; printf "%s\n" "$line" >"$out/stdin"' \
  'sleep 300 &' \
  'setsid sleep 300 </dev/null >/dev/null 2>&1 &' \
  'bash -c "sleep 300 & echo \$! >\"\$0\"; wait" "$out/grand" &' \
  'for _ in $(seq 100); do [ -s "$out/grand" ] && break; sleep 0.05; done' \
  ': >"$out/ready"' \
  '[ "$rc" = hang ] && { sleep 300 & wait; }' \
  'exit "$rc"' >"$TMP/fixture.sh"
chmod +x "$TMP/fixture.sh"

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
t harness-fixture-names-what-it-reaped 3 "$(grep -c 'outlived its suite: sleep 300' "$TMP/a/err")"

# 2. A suite killed from outside — suite-run.sh's timeout, a ^C — still has
#    its leftovers reaped, and reports the signal rather than success.
mkdir -p "$TMP/b"
"$TMP/fixture.sh" "$TMP/b" hang </dev/null 2>"$TMP/b/err" &
sup=$!
for _ in $(seq 100); do [ -e "$TMP/b/ready" ] && break; sleep 0.1; done
kill -s TERM "$sup"
rc=0
wait "$sup" || rc=$?
tok_b="$(cat "$TMP/b/token" 2>/dev/null)"
t harness-killed-fixture-reports-the-signal 143 "$rc"
t harness-killed-fixture-leaves-nothing-behind 0 "$(alive "$tok_b")"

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
