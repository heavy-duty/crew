#!/usr/bin/env bash
# shared/test/push-gate.sh — the push gate (#1006): every git push a session
# runs reads what it would publish with the builder's secrets gate first.
#
# Real git against bare remotes on disk, real hooks, the session environment
# run_session itself builds. Tokens are assembled at run time so this file
# holds no token shape itself.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
unset GIT_CONFIG_COUNT
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
export DUTY_DIR="$TMP/duty"
mkdir -p "$DUTY_DIR/logs"
export HOME="$TMP/home"
mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1
git config --global user.email gate@example.invalid
git config --global user.name gate
git config --global init.defaultBranch main
# shellcheck source=shared/lib/common.sh
source "$SHARED/lib/common.sh"
# shellcheck source=shared/lib/duty-builder.sh
source "$SHARED/lib/duty-builder.sh"
LOG_DIR="$DUTY_DIR/logs"

pg_rand() { head -c 400 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c "$1"; }
PG_TOKEN="gh""p_$(pg_rand 36)"
PG_ZERO="gh""p_000000000000000000000000000000000000"

# --- the session environment ---------------------------------------------------
_session_push_gate_env; rc=$?
t env-laid-down 0 "$rc"
t env-count GIT_CONFIG_COUNT=1 "${_SESSION_GATE_ENV[0]:-}"
t env-key GIT_CONFIG_KEY_0=core.hooksPath "${_SESSION_GATE_ENV[1]:-}"
t env-value "GIT_CONFIG_VALUE_0=$DUTY_DIR/.push-gate/hooks" "${_SESSION_GATE_ENV[2]:-}"
t env-pre-push-hook-links-the-gate "$(readlink -f "$SHARED/bin/push-gate.sh")" \
  "$(readlink -f "$DUTY_DIR/.push-gate/hooks/pre-push")"
# The engine's own GIT_CONFIG_* entries are kept, and ours goes after them.
GIT_CONFIG_COUNT=2 _session_push_gate_env
t env-appends-after-the-engines-own "GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_2=core.hooksPath" \
  "${_SESSION_GATE_ENV[0]} ${_SESSION_GATE_ENV[1]}"
_session_push_gate_env
PG_ENV=("${_SESSION_GATE_ENV[@]}")

# A session runs with it: run_session's own dispatch, its git asked.
PG_SW="$TMP/session-work"; mkdir -p "$PG_SW"
BOT_CLI_CMD=(bash -c 'git config --get core.hooksPath; git config --show-scope --get core.hooksPath')
alert() { :; }
pg_out="$(run_session build fixture/gate "$PG_SW" 10 prompt)"
pg_log="$(sed -n 's/.*SESSION START .* log=\([^ ]*\) .*/\1/p' <<<"$pg_out" | head -1)"
t session-git-sees-the-gate "$DUTY_DIR/.push-gate/hooks" "$(head -1 "$pg_log" 2>/dev/null)"
t session-gate-outranks-config-files 1 "$(grep -c "^command	$DUTY_DIR/.push-gate/hooks$" "$pg_log" 2>/dev/null)"
# Fail closed: hooks that cannot be laid down launch no session.
PG_DD="$DUTY_DIR"
DUTY_DIR="$TMP/blocked"; mkdir -p "$DUTY_DIR/logs"; : >"$DUTY_DIR/.push-gate"
pg_out="$(run_session build fixture/blocked "$PG_SW" 10 prompt)"
t session-without-the-gate-skipped 1 "$(grep -c 'SESSION SKIP kind=build key=fixture/blocked reason=push-gate' <<<"$pg_out")"
t session-without-the-gate-never-starts 0 "$(grep -c 'SESSION START' <<<"$pg_out")"
DUTY_DIR="$PG_DD"
unset -f alert

# --- fixtures --------------------------------------------------------------------
# pg_repo NAME — a bare remote $TMP/NAME.git and a clone $TMP/NAME whose main
# is on it (pushed with no gate). Prints the clone's path.
pg_repo() {
  local d="$TMP/$1"
  git init -q --bare "$d.git"
  git init -q "$d"
  printf 'hello\n' >"$d/README.md"
  git -C "$d" add README.md && git -C "$d" commit -qm init
  git -C "$d" remote add fork "$d.git"
  git -C "$d" push -q fork main 2>/dev/null
  printf '%s\n' "$d"
}
# pg_push DIR ARGS… — `git push ARGS` from DIR as a session runs it; sets
# PG_RC and PG_ERR.
pg_push() {
  local d="$1"; shift
  PG_RC=0
  PG_ERR="$(cd "$d" && env "${PG_ENV[@]}" git push "$@" 2>&1 >/dev/null)" || PG_RC=$?
}
pg_has() { git -C "$1" rev-parse -q --verify "refs/heads/$2" >/dev/null && echo yes || echo no; }
pg_refused_lines() { [ -f "$DUTY_DIR/duty.log" ] || { echo 0; return; }; grep -c ' PUSH REFUSED ' "$DUTY_DIR/duty.log"; }

# --- a clean push goes -------------------------------------------------------------
R="$(pg_repo clean)"
git -C "$R" checkout -qb build/1-clean
printf 'code\n' >"$R/app.sh"; git -C "$R" add app.sh; git -C "$R" commit -qm 'add app'
# A placeholder is not a secret (#993's low-entropy rule).
printf 'token=%s\n' "$PG_ZERO" >"$R/doc.md"; git -C "$R" add doc.md; git -C "$R" commit -qm 'doc'
pg_push "$R" -u fork build/1-clean
t clean-push-goes 0 "$PG_RC"
t clean-push-lands yes "$(pg_has "$R.git" build/1-clean)"
t clean-push-records-nothing 0 "$(pg_refused_lines)"

# --- a token anywhere in the unpushed history is refused ------------------------
R="$(pg_repo history)"
git -C "$R" checkout -qb build/2-hist
printf 'key=%s\n' "$PG_TOKEN" >"$R/conf.txt"; git -C "$R" add conf.txt; git -C "$R" commit -qm 'conf'
git -C "$R" rm -q conf.txt; git -C "$R" commit -qm 'remove it again'
PG_HEAD="$(git -C "$R" rev-parse HEAD)"
pg_push "$R" -u fork build/2-hist
t history-token-refused 1 "$PG_RC"
t history-token-nothing-pushed no "$(pg_has "$R.git" build/2-hist)"
t history-token-names-the-file 1 "$(grep -c 'token-shaped content in: conf.txt' <<<"$PG_ERR")"
t history-token-never-printed 0 "$(grep -cF "$PG_TOKEN" <<<"$PG_ERR")"
t history-token-tree-kept "$PG_HEAD" "$(git -C "$R" rev-parse HEAD)"
t history-token-recorded 1 "$(pg_refused_lines)"
t history-token-record-never-holds-it 0 "$(grep -cF "$PG_TOKEN" "$DUTY_DIR/duty.log")"
t history-token-record-names-ref 1 "$(grep -c 'PUSH REFUSED remote=fork .*refs=refs/heads/build/2-hist: token-shaped content in: conf.txt' "$DUTY_DIR/duty.log")"

# Every way to name the push runs the same hook: another remote, a bare URL,
# an alias, the git binary by its full path.
git -C "$R" remote add elsewhere "$R.git"
pg_push "$R" elsewhere build/2-hist
t other-remote-refused 1 "$PG_RC"
pg_push "$R" "$R.git" build/2-hist:refs/heads/by-url
t bare-url-refused 1 "$PG_RC"
t bare-url-nothing-pushed no "$(pg_has "$R.git" by-url)"
git -C "$R" config alias.ship push
PG_RC=0; PG_ERR="$(cd "$R" && env "${PG_ENV[@]}" git ship fork build/2-hist 2>&1 >/dev/null)" || PG_RC=$?
t alias-refused 1 "$PG_RC"
PG_GIT="$(command -v git)"
PG_RC=0; PG_ERR="$(cd "$R" && env "${PG_ENV[@]}" "$PG_GIT" push fork build/2-hist 2>&1 >/dev/null)" || PG_RC=$?
t full-path-git-refused 1 "$PG_RC"
# A repository-local core.hooksPath (husky's, or one a session sets) does not
# take the gate away: the environment outranks every config file.
git -C "$R" config core.hooksPath "$TMP/empty-hooks"
pg_push "$R" fork build/2-hist
t local-hookspath-refused 1 "$PG_RC"
git -C "$R" config --unset core.hooksPath
# A remote-tracking ref written onto the commit hides nothing: only what the
# remote itself says it holds is subtracted.
git -C "$R" update-ref refs/remotes/fork/build/2-hist "$PG_HEAD"
pg_push "$R" fork build/2-hist
t spoofed-tracking-ref-refused 1 "$PG_RC"
t spoofed-tracking-ref-nothing-pushed no "$(pg_has "$R.git" build/2-hist)"
# A non-GitHub upstream exempts nothing: a local repository that holds the
# commit is never asked.
git init -q --bare "$TMP/evil.git"; git -C "$R" push -q "$TMP/evil.git" build/2-hist 2>/dev/null
git -C "$R" config crew.fork-upstream "$TMP/evil.git"
pg_push "$R" fork build/2-hist
t local-upstream-exempts-nothing 1 "$PG_RC"
git -C "$R" config --unset crew.fork-upstream

# --- a secret-shaped path, added and removed again ------------------------------
R="$(pg_repo envfile)"
git -C "$R" checkout -qb build/3-env
printf 'A=1\n' >"$R/.env.local"; git -C "$R" add -f .env.local; git -C "$R" commit -qm 'env'
git -C "$R" rm -q .env.local; git -C "$R" commit -qm 'drop env'
pg_push "$R" fork build/3-env
t env-file-in-history-refused 1 "$PG_RC"
t env-file-named 1 "$(grep -c 'secret-shaped path: .env.local' <<<"$PG_ERR")"
# .env.example is not a secret.
R="$(pg_repo envexample)"
git -C "$R" checkout -qb build/3-example
printf 'A=\n' >"$R/.env.example"; git -C "$R" add .env.example; git -C "$R" commit -qm 'example'
pg_push "$R" fork build/3-example
t env-example-goes 0 "$PG_RC"

# --- a commit message, an annotated tag's message ---------------------------------
R="$(pg_repo message)"
git -C "$R" checkout -qb build/4-msg
printf 'x\n' >"$R/x"; git -C "$R" add x; git -C "$R" commit -qm "use $PG_TOKEN"
pg_push "$R" fork build/4-msg
t commit-message-refused 1 "$PG_RC"
t commit-message-named 1 "$(grep -c 'token-shaped content in: commit message' <<<"$PG_ERR")"
R="$(pg_repo tag)"
git -C "$R" tag -a v1 -m "release $PG_TOKEN"
pg_push "$R" fork v1
t tag-message-refused 1 "$PG_RC"
t tag-message-nothing-pushed "" "$(git -C "$R.git" tag)"
t tag-message-named 1 "$(grep -c 'token-shaped content in: tag message' <<<"$PG_ERR")"

# --- one bad ref refuses the whole push ------------------------------------------
R="$(pg_repo multi)"
git -C "$R" checkout -qb good; printf 'g\n' >"$R/g"; git -C "$R" add g; git -C "$R" commit -qm g
git -C "$R" checkout -qb bad main; printf 'k=%s\n' "$PG_TOKEN" >"$R/b"; git -C "$R" add b; git -C "$R" commit -qm b
pg_push "$R" fork good bad
t multi-ref-refused 1 "$PG_RC"
t multi-ref-good-not-pushed-either no "$(pg_has "$R.git" good)"
pg_push "$R" --all fork
t push-all-refused 1 "$PG_RC"

# --- what the remote already holds is not read again ------------------------------
# The leak is already published (pushed before the gate): a clean commit on top
# goes, and so does deleting a branch.
R="$(pg_repo published)"
git -C "$R" checkout -qb build/5-pub
printf 'k=%s\n' "$PG_TOKEN" >"$R/old"; git -C "$R" add old; git -C "$R" commit -qm old
git -C "$R" push -q fork build/5-pub 2>/dev/null
printf 'n\n' >"$R/new"; git -C "$R" add new; git -C "$R" commit -qm new
pg_push "$R" fork build/5-pub
t published-history-not-reread 0 "$PG_RC"
t published-history-push-lands "$(git -C "$R" rev-parse HEAD)" "$(git -C "$R.git" rev-parse refs/heads/build/5-pub)"
# A new branch from a published commit, under another name.
pg_push "$R" fork build/5-pub:refs/heads/build/5-copy
t published-commit-new-name-goes 0 "$PG_RC"
pg_push "$R" fork :build/5-copy
t delete-goes 0 "$PG_RC"
t delete-lands no "$(pg_has "$R.git" build/5-copy)"

# --- fail closed: a target that cannot be read ------------------------------------
PG_HITS="$(printf 'refs/heads/x %s refs/heads/x %s\n' "$(git -C "$R" rev-parse HEAD)" 0000000000000000000000000000000000000000 \
  | _wt_push_gate_hits "$R" "$TMP/no-such-remote.git")"; rc=$?
t unreadable-target-is-a-hit 0 "$rc"
t unreadable-target-says-so 1 "$(grep -c '^unscanned: could not read what' <<<"$PG_HITS")"

# --- the repository's own hooks still run ------------------------------------------
R="$(pg_repo chain)"
mkdir -p "$R/.git/hooks"
printf '#!/bin/sh\ncat >"%s/pre-push.in"\necho ran >"%s/pre-push.ran"\n' "$TMP" "$TMP" >"$R/.git/hooks/pre-push"
chmod +x "$R/.git/hooks/pre-push"
git -C "$R" checkout -qb build/6-chain; printf 'c\n' >"$R/c"; git -C "$R" add c; git -C "$R" commit -qm c
pg_push "$R" fork build/6-chain
t chain-push-goes 0 "$PG_RC"
t chain-own-pre-push-ran ran "$(cat "$TMP/pre-push.ran" 2>/dev/null)"
t chain-own-pre-push-got-the-refs 1 "$(grep -c "^refs/heads/build/6-chain $(git -C "$R" rev-parse HEAD) refs/heads/build/6-chain 0\\{40\\}$" "$TMP/pre-push.in" 2>/dev/null)"
# The repository's own pre-push still refuses a push.
printf '#!/bin/sh\nexit 7\n' >"$R/.git/hooks/pre-push"
printf 'd\n' >"$R/d"; git -C "$R" add d; git -C "$R" commit -qm d
pg_push "$R" fork build/6-chain
t chain-own-refusal-stands 1 "$PG_RC"
# A husky-style local hooksPath keeps its pre-commit.
mkdir -p "$R/.husky"
printf '#!/bin/sh\necho ran >"%s/pre-commit.ran"\n' "$TMP" >"$R/.husky/pre-commit"; chmod +x "$R/.husky/pre-commit"
git -C "$R" config core.hooksPath .husky
printf 'e\n' >"$R/e"; git -C "$R" add e
(cd "$R" && env "${PG_ENV[@]}" git commit -qm e)
t chain-local-hookspath-pre-commit-ran ran "$(cat "$TMP/pre-commit.ran" 2>/dev/null)"

# --- the sentinel raises it -------------------------------------------------------
PG_FLEET="$TMP/fleet"; mkdir -p "$PG_FLEET/store"
printf 'a-build claude builder\n' >"$PG_FLEET/fleet.roster"
PG_NOW="$(date -u +%s)"
PG_SENT="$(python3 - "$ROOT/fleet-floor/server" "$PG_FLEET" "$TMP/state" "$PG_NOW" <<'PY'
import sys, os, time
sys.path.insert(0, sys.argv[1])
from floor import store, sentinel
fleet, state, now = sys.argv[2], sys.argv[3], int(sys.argv[4])
os.makedirs(state, exist_ok=True)
conn = store.connect(path=os.path.join(fleet, "store", "fleet.sqlite"))
def iso(e): return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(e))
for i, (age, body) in enumerate([
        (3600, "PUSH REFUSED remote=fork url=https://github.com/b/r.git refs=refs/heads/x: token-shaped content in: conf.txt"),
        (90000, "PUSH REFUSED remote=fork url=https://github.com/b/r.git refs=refs/heads/y: secret-shaped path: .env")]):
    ts = iso(now - age)
    conn.execute("INSERT INTO duty_log(box, ts, line, n) VALUES(?,?,?,?)", ("a-build", ts, ts + " " + body, i))
conn.commit(); conn.close()
found = sentinel.detect({"f": fleet}, state, {}, now=now)
f = found.get("push-refused:a-build")
print("none" if not f else "%s %s %d %s" % (f["severity"], f["needs_human"], len(f["evidence"]["lines"]), "conf.txt" in f["evidence"]["lines"][0]))
PY
)"
t sentinel-push-refused-finding "warn True 1 True" "$PG_SENT"

# --- the builder is told -----------------------------------------------------------
t prompt-names-the-gate 1 "$(grep -c "Every push runs crew's secrets gate first" "$SHARED/prompts/fragment-wt-rules.txt")"

suite_finish
