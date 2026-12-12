# shared/test/reap.sh — every process a suite starts dies with the suite.
#
# Sourced, not run. A suite calls `test_reap_supervise "$@"` once, near its
# top and before any side effect; shared/test/lib.sh does it for every suite
# that sources it, so most suites never name this file.
#
# Suites leave processes behind in ways no single test can see: a stub `box`
# that hangs on purpose, a `timeout` that kills its child but not the child's
# children, a detached run that starts its own session with setsid. A process
# group cannot hold the last kind (setsid leaves the group by design) and a
# per-suite cgroup needs a delegated hierarchy a CI runner or a box may not
# have. The environment survives both: an exported variable rides through
# fork, exec and setsid alike. So the suite runs as a child of a small
# supervisor with a token in its environment, and when the child exits, for
# any reason, the supervisor signals every process still carrying the token.
# What only `env -i` could shed is out of reach, and nothing here uses it.
#
# The supervisor owns no trap a suite might replace: suites set their own
# EXIT traps after sourcing lib.sh, and those run in the child as before.
#
# shellcheck shell=bash

# test_reap_pids <token> — the pids whose environment carries <token>.
test_reap_pids() {
  grep -lzxF "CREW_TEST_REAP_TOKEN=$1" /proc/[0-9]*/environ 2>/dev/null \
    | sed -n 's#^/proc/\([0-9][0-9]*\)/environ$#\1#p'
}

# test_reap <token> — TERM every process carrying <token>, then KILL what is
# left. Prints one line per process it had to signal, to stderr: a suite that
# leaks says so, and the line names the leaker.
test_reap() {
  local token="$1" round pid sig
  local -a _reap_pids=()
  local -A _reap_seen=()
  for round in 1 2 3 4 5 6; do
    mapfile -t _reap_pids < <(test_reap_pids "$token")
    [ "${#_reap_pids[@]}" -gt 0 ] || return 0
    for pid in "${_reap_pids[@]}"; do
      [ -z "${_reap_seen[$pid]+x}" ] || continue
      _reap_seen[$pid]=1
      printf 'reap: pid %s outlived its suite: %s\n' "$pid" \
        "$(tr '\0\n' '  ' <"/proc/$pid/cmdline" 2>/dev/null | cut -c1-160)" >&2
    done
    sig=TERM
    [ "$round" -le 2 ] || sig=KILL
    kill -s "$sig" "${_reap_pids[@]}" 2>/dev/null || true
    sleep 0.2
  done
  return 0
}

# test_reap_supervise "$@" — become the supervisor of this script, or return
# at once in the supervised child (and when there is nothing to supervise).
test_reap_supervise() {
  # Once per shell: lib.sh may be sourced again by a fixture the suite sources.
  [ -z "${_CREW_TEST_REAP_ACTIVE:-}" ] || return 0
  _CREW_TEST_REAP_ACTIVE=1
  # The supervised child: keep the token (its own children must carry it) but
  # drop the marker, so a suite this one starts supervises itself in turn.
  if [ "${CREW_TEST_REAP_CHILD:-}" = "$PPID" ]; then
    unset CREW_TEST_REAP_CHILD
    return 0
  fi
  unset CREW_TEST_REAP_CHILD
  # Only a script run as a program is re-run: sourcing lib.sh from a shell or
  # from `bash -c` (plan.test.sh reads SUITES that way) changes nothing.
  [ "${BASH_SOURCE[${#BASH_SOURCE[@]}-1]}" = "$0" ] && [ -f "$0" ] || return 0
  [ -r /proc/self/environ ] || return 0

  local token child rc opts
  local -a _reap_launch=()
  token="crew-test-$$-$RANDOM$RANDOM"
  # bash starts a background job with INT and QUIT ignored, and a signal
  # ignored at entry can be neither trapped nor delivered: the suite and all
  # it starts would shrug off ^C. env puts them back (coreutils 8.31+).
  if env --default-signal=INT,QUIT true 2>/dev/null; then
    _reap_launch=(env "--default-signal=INT,QUIT")
  fi
  # The shell flags the suite was started with (`bash -x suite.sh`) carry
  # into the re-run; pipefail and the like the suite sets again itself.
  opts="${-//[^aefuvx]/}"
  # `<&0`: a background job's stdin is otherwise /dev/null.
  CREW_TEST_REAP_TOKEN="$token" CREW_TEST_REAP_CHILD="$$" \
    "${_reap_launch[@]}" "$BASH" ${opts:+"-$opts"} "$0" "$@" <&0 &
  child=$!
  # A signal to the supervisor (timeout, ^C) goes on to the suite, the reap
  # still follows, and then the supervisor dies of that same signal, so a
  # caller (a loop of suites, run.sh) sees death by signal and stops.
  _crew_test_reap_signal=
  trap '_crew_test_reap_signal=TERM; kill -s TERM "$child" 2>/dev/null' TERM
  trap '_crew_test_reap_signal=INT; kill -s INT "$child" 2>/dev/null' INT
  trap '_crew_test_reap_signal=HUP; kill -s HUP "$child" 2>/dev/null' HUP
  trap '_crew_test_reap_signal=QUIT; kill -s QUIT "$child" 2>/dev/null' QUIT
  # `|| rc=$?`: under the suite's own `set -e` a bare failing wait would end
  # the supervisor before the reap. `wait` returns early when a trap fires.
  while :; do
    rc=0
    wait "$child" || rc=$?
    kill -0 "$child" 2>/dev/null || break
  done
  test_reap "$token"
  if [ -n "$_crew_test_reap_signal" ]; then
    trap - "$_crew_test_reap_signal"
    kill -s "$_crew_test_reap_signal" "$$"
  fi
  trap - TERM INT HUP QUIT
  exit "$rc"
}
