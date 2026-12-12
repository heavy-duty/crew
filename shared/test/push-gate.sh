#!/usr/bin/env bash
# shared/test/push-gate.sh — the push gate (#1006): every git push a session
# runs reads what it would publish with the builder's secrets gate first.
#
# Real git against bare remotes on disk, real hooks, the session environment
# run_session itself builds. "GitHub" is a directory: the suite's own global
# git config rewrites https://github.com/ to $TMP/gh/ (url.insteadOf), so the
# upstream fetch runs for real and offline. Tokens are assembled at run time
# so this file holds no token shape itself.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# A session's gate environment, as if this suite ran inside one: the harness
# must take it away (asserted below).
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/nonexistent/session-hooks
# shellcheck source=shared/test/lib.sh
source "$HERE/lib.sh"
TMP="$(mktemp -d)"
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
export XDG_CONFIG_HOME="$TMP/xdg-empty"
mkdir -p "$XDG_CONFIG_HOME"
export DUTY_DIR="$TMP/duty"
mkdir -p "$DUTY_DIR/logs"
export HOME="$TMP/home"
mkdir -p "$HOME" "$TMP/gh"
export GIT_CONFIG_NOSYSTEM=1
git config --global user.email gate@example.invalid
git config --global user.name gate
git config --global init.defaultBranch main
git config --global "url.$TMP/gh/.insteadOf" https://github.com/
# shellcheck source=shared/lib/common.sh
source "$SHARED/lib/common.sh"
# shellcheck source=shared/lib/duty-builder.sh
source "$SHARED/lib/duty-builder.sh"
LOG_DIR="$DUTY_DIR/logs"

t harness-drops-the-session-git-env "unset:" "${GIT_CONFIG_COUNT-unset}:${GIT_CONFIG_VALUE_0-}"

pg_rand() { head -c 400 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c "$1"; }
PG_TOKEN="gh""p_$(pg_rand 36)"
PG_ZERO="gh""p_000000000000000000000000000000000000"
PG_HOOKS="$DUTY_DIR/.push-gate/hooks"
PG_GATE="$(readlink -f "$SHARED/bin/push-gate.sh")"
cp "$PG_GATE" "$TMP/gate.orig"
# pg_hook_ok NAME — DIR's file for NAME is the gate's own: a plain read-only
# file that calls the gate for that hook.
pg_hook_ok() {
  [ -f "$PG_HOOKS/$1" ] && [ ! -L "$PG_HOOKS/$1" ] && [ "$(stat -c %a "$PG_HOOKS/$1")" = 555 ] \
    && grep -qF -- "--hook $1 " "$PG_HOOKS/$1" && echo ok || echo BAD
}

# --- the session environment ---------------------------------------------------
_session_push_gate_env; rc=$?
t env-laid-down 0 "$rc"
t env-count GIT_CONFIG_COUNT=1 "${_SESSION_GATE_ENV[0]:-}"
t env-key GIT_CONFIG_KEY_0=core.hooksPath "${_SESSION_GATE_ENV[1]:-}"
t env-value "GIT_CONFIG_VALUE_0=$PG_HOOKS" "${_SESSION_GATE_ENV[2]:-}"
t env-pre-push-hook-is-the-gates ok "$(pg_hook_ok pre-push)"
t env-pre-push-hook-calls-the-gate 1 "$(grep -cF "$PG_GATE" "$PG_HOOKS/pre-push")"
t env-hooks-are-no-links 0 "$(find "$PG_HOOKS" -mindepth 1 -type l | wc -l)"
t env-hooks-dir-read-only 555 "$(stat -c %a "$PG_HOOKS")"
t env-no-post-index-change-link no "$([ -e "$PG_HOOKS/post-index-change" ] && echo yes || echo no)"
t env-no-reference-transaction-link no "$([ -e "$PG_HOOKS/reference-transaction" ] && echo yes || echo no)"
# The engine's own GIT_CONFIG_* entries are kept, and ours goes after them.
GIT_CONFIG_COUNT=2 _session_push_gate_env
t env-appends-after-the-engines-own "GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_2=core.hooksPath" \
  "${_SESSION_GATE_ENV[0]} ${_SESSION_GATE_ENV[1]}"
_session_push_gate_env
PG_ENV=("${_SESSION_GATE_ENV[@]}")

# A session runs with it: run_session's own dispatch, its git asked.
PG_SW="$TMP/session-work"; mkdir -p "$PG_SW"
BOT_CLI_CMD=(bash -c 'git config --get core.hooksPath; git config --show-scope --get core.hooksPath')
PG_ALERTS="$TMP/alerts"; : >"$PG_ALERTS"
alert() { printf '%s\n' "$1" >>"$PG_ALERTS"; }
pg_out="$(run_session build fixture/gate "$PG_SW" 10 prompt)"
pg_log="$(sed -n 's/.*SESSION START .* log=\([^ ]*\) .*/\1/p' <<<"$pg_out" | head -1)"
t session-git-sees-the-gate "$PG_HOOKS" "$(head -1 "$pg_log" 2>/dev/null)"
t session-gate-outranks-config-files 1 "$(grep -c "^command	$PG_HOOKS$" "$pg_log" 2>/dev/null)"

# A hook installer inside a session writes through `git rev-parse --git-path
# hooks`, which is the gate's directory: it is refused there.
git init -q "$TMP/installer"
PG_INST_PATH="$(cd "$TMP/installer" && env "${PG_ENV[@]}" git rev-parse --git-path hooks)"
t installer-hooks-path-is-the-gate "$PG_HOOKS" "$PG_INST_PATH"
# shellcheck disable=SC2016  # expanded by the inner sh, as an installer would
(cd "$TMP/installer" && env "${PG_ENV[@]}" sh -c 'printf "#!/bin/sh\nexit 0\n" >"$(git rev-parse --git-path hooks)/pre-push"') 2>/dev/null
t installer-cannot-replace-pre-push ok "$(pg_hook_ok pre-push)"
t installer-cannot-write-through-to-the-gate same "$(cmp -s "$PG_GATE" "$TMP/gate.orig" && echo same || echo CHANGED)"

# One that got through anyway (a hand that chmods): the next session is
# refused, said and alerted, what was there is moved aside and kept, and the
# gate is whole again for the session after.
chmod u+w "$PG_HOOKS"
rm -f "$PG_HOOKS/pre-push"; printf '#!/bin/sh\nexit 0\n' >"$PG_HOOKS/pre-push"; chmod +x "$PG_HOOKS/pre-push"
printf '#!/bin/sh\n' >"$PG_HOOKS/post-receive"
RUN_SESSION_RC=0
run_session build fixture/tampered "$PG_SW" 10 prompt >"$TMP/tampered.out"
t tampered-session-skipped 1 "$(grep -c 'SESSION SKIP kind=build key=fixture/tampered reason=push-gate' "$TMP/tampered.out")"
t tampered-session-never-starts 0 "$(grep -c 'SESSION START' "$TMP/tampered.out")"
t tampered-session-rc-75 75 "$RUN_SESSION_RC"
t tampered-session-alerted 1 "$(grep -c 'push gate hooks were not sound.*moved aside' "$PG_ALERTS")"
PG_ASIDE="$(find "$DUTY_DIR/.push-gate/displaced" -mindepth 1 -maxdepth 1 -type d | head -1)"
t tampered-hooks-kept-aside "1 present" "$(grep -c 'exit 0' "$PG_ASIDE/pre-push" 2>/dev/null) $([ -e "$PG_ASIDE/post-receive" ] && echo present)"
t tampered-gate-restored "ok 555" "$(pg_hook_ok pre-push) $(stat -c %a "$PG_HOOKS")"
t tampered-gate-no-stranger 16 "$(find "$PG_HOOKS" -mindepth 1 | wc -l)"
pg_out="$(run_session build fixture/after "$PG_SW" 10 prompt)"
t after-repair-session-runs 1 "$(grep -c 'SESSION START kind=build key=fixture/after' <<<"$pg_out")"
# Odd names are moved aside whole, and nothing else with them.
chmod u+w "$PG_HOOKS"; : >"$PG_HOOKS/my hook"; : >"$PG_HOOKS/*"; chmod 0555 "$PG_HOOKS"
PG_REP="$(bash "$PG_GATE" --install "$PG_HOOKS")"; rc=$?
t odd-names-repaired 2 "$rc"
PG_ASIDE2="$(dirname "$(find "$DUTY_DIR/.push-gate/displaced" -name 'my hook' | head -1)")"
t odd-names-moved-whole "2 yes yes" "$(find "$PG_ASIDE2" -mindepth 1 | wc -l) $([ -e "$PG_ASIDE2/my hook" ] && echo yes) $([ -e "$PG_ASIDE2/*" ] && echo yes)"
t odd-names-gate-whole "16 555" "$(find "$PG_HOOKS" -mindepth 1 | wc -l) $(stat -c %a "$PG_HOOKS")"
t odd-names-said 1 "$(grep -cF 'my\ hook' <<<"$PG_REP")"
# A repair that fails part-way still leaves the directory read-only.
chmod u+w "$PG_HOOKS"; : >"$PG_HOOKS/stray"; chmod 0555 "$PG_HOOKS"
mv "$DUTY_DIR/.push-gate/displaced" "$TMP/displaced.keep"; : >"$DUTY_DIR/.push-gate/displaced"
bash "$PG_GATE" --install "$PG_HOOKS" >/dev/null; rc=$?
t failed-repair-says-so 1 "$rc"
t failed-repair-stays-read-only 555 "$(stat -c %a "$PG_HOOKS")"
rm -f "$DUTY_DIR/.push-gate/displaced"; mv "$TMP/displaced.keep" "$DUTY_DIR/.push-gate/displaced"
bash "$PG_GATE" --install "$PG_HOOKS" >/dev/null
# Empty set-asides go at the next install; full ones stay.
mkdir -p "$DUTY_DIR/.push-gate/displaced/empty-one"
bash "$PG_GATE" --install "$PG_HOOKS" >/dev/null
t empty-displaced-removed no "$([ -e "$DUTY_DIR/.push-gate/displaced/empty-one" ] && echo yes || echo no)"
t full-displaced-kept yes "$([ -e "$PG_ASIDE2/my hook" ] && echo yes || echo no)"
# The install sweeps the gate's stale refs in the box's main clones.
git init -q "$DUTY_DIR/work/r"; git -C "$DUTY_DIR/work/r" commit -q --allow-empty -m x
git -C "$DUTY_DIR/work/r" update-ref refs/crew-push-gate/99-1/t/heads/x HEAD
git -C "$DUTY_DIR/work/r" update-ref refs/crew-push-gate/cache/up/heads/main HEAD
bash "$PG_GATE" --install "$PG_HOOKS" >/dev/null
t install-sweeps-stale-gate-refs "refs/crew-push-gate/cache/up/heads/main" "$(git -C "$DUTY_DIR/work/r" for-each-ref --format='%(refname)' refs/crew-push-gate/)"
# A person at a terminal keeps Ctrl-C on the fetch (--foreground); anything
# else gets a group of its own, killed whole on timeout (tested below).
t fetch-foreground-only-at-a-terminal 1 "$(grep -c '^  if \[ -t 2 \]; then$' "$SHARED/lib/duty-builder.sh")"
t release-names-the-push-gate 1 "$(grep -c 'refused by its lane (budget, breaker or push gate)' "$SHARED/lib/duty-release.sh")"
# The duty tick verifies too, and says so.
chmod u+w "$PG_HOOKS"; rm -f "$PG_HOOKS/commit-msg"; chmod 0555 "$PG_HOOKS"
: >"$PG_ALERTS"
pg_out="$(push_gate_tick_check)"; rc=$?
t tick-check-finds-the-change 2 "$rc"
t tick-check-warns 1 "$(grep -c 'WARN: push gate: .* had been changed' <<<"$pg_out")"
t tick-check-alerts 1 "$(grep -c "push gate hooks had been changed" "$PG_ALERTS")"
t tick-check-repairs ok "$(pg_hook_ok commit-msg)"
t duty-tick-calls-the-check 1 "$(grep -c '^push_gate_tick_check' "$SHARED/bin/duty.sh")"
# Fail closed: hooks that cannot be laid down launch no session.
PG_DD="$DUTY_DIR"
DUTY_DIR="$TMP/blocked"; mkdir -p "$DUTY_DIR/logs"; : >"$DUTY_DIR/.push-gate"
RUN_SESSION_RC=0 RUN_SESSION_LOG=stale
pg_out="$(run_session build fixture/blocked "$PG_SW" 10 prompt; printf 'rc=%s log=%s\n' "$RUN_SESSION_RC" "$RUN_SESSION_LOG")"
t session-without-the-gate-skipped 1 "$(grep -c 'SESSION SKIP kind=build key=fixture/blocked reason=push-gate' <<<"$pg_out")"
t session-without-the-gate-never-starts 0 "$(grep -c 'SESSION START' <<<"$pg_out")"
t session-without-the-gate-rc-75 "rc=75 log=" "$(tail -1 <<<"$pg_out")"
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
pg_lines() { [ -f "$DUTY_DIR/duty.log" ] || { echo 0; return; }; grep -c " $1 " "$DUTY_DIR/duty.log"; }
pg_commit() { # DIR FILE CONTENT [MESSAGE]
  printf '%s\n' "$3" >"$1/$2"; git -C "$1" add -f -- "$2"; git -C "$1" commit -qm "${4:-$2}"
}

# --- a clean push goes -------------------------------------------------------------
R="$(pg_repo clean)"
git -C "$R" checkout -qb build/1-clean
pg_commit "$R" app.sh code
# A placeholder is not a secret (#993's low-entropy rule).
pg_commit "$R" doc.md "token=$PG_ZERO"
pg_push "$R" -u fork build/1-clean
t clean-push-goes 0 "$PG_RC"
t clean-push-lands yes "$(pg_has "$R.git" build/1-clean)"
t clean-push-records-nothing 0 "$(pg_lines 'PUSH REFUSED')"
t clean-push-keeps-only-its-cache 0 "$(git -C "$R" for-each-ref --format='%(refname)' refs/crew-push-gate/ | grep -cv '^refs/crew-push-gate/cache/')"
t clean-push-caches-the-target yes "$([ "$(git -C "$R" for-each-ref refs/crew-push-gate/cache/ | wc -l)" -gt 0 ] && echo yes || echo no)"
# Stale refs outside the cache (a hook killed mid-run) are swept at the next push.
git -C "$R" update-ref refs/crew-push-gate/123-4/t/heads/x HEAD
pg_commit "$R" more.sh more
pg_push "$R" fork build/1-clean
t stale-gate-refs-swept-at-push 0 "$(git -C "$R" for-each-ref refs/crew-push-gate/123-4/ | wc -l)"
# The cache mirrors the remote: a branch deleted there leaves it.
git -C "$R.git" update-ref -d refs/heads/build/1-clean
pg_push "$R" fork HEAD:refs/heads/third
t cache-prunes-what-the-remote-dropped 0 "$(git -C "$R" for-each-ref --format='%(refname)' refs/crew-push-gate/cache/ | grep -c '/heads/build/1-clean$')"
# The gate's own namespace is never published: a --mirror is blocked.
git init -q --bare "$TMP/mirror.git"
pg_push "$R" --mirror "$TMP/mirror.git"
t mirror-blocked 1 "$PG_RC"
t mirror-says-its-own-refs 1 "$(grep -c 'push BLOCKED by check_own_refs — this push would publish the push gate' <<<"$PG_ERR")"
t mirror-nothing-pushed 0 "$(git -C "$TMP/mirror.git" for-each-ref | wc -l)"
# ... nor by name as the SOURCE of a push (#1006 r3).
pg_cref="$(git -C "$R" for-each-ref --count=1 --format='%(refname)' refs/crew-push-gate/cache/)"
pg_push "$R" fork "$pg_cref:refs/heads/leak"
t own-ref-as-source-blocked 1 "$(grep -c 'push BLOCKED by check_own_refs' <<<"$PG_ERR")"
t own-ref-as-source-not-pushed no "$(pg_has "$R.git" leak)"
# Paths and names that only look like secrets: content decides.
pg_commit "$R" .npmrc 'engine-strict=true'
mkdir -p "$R/scripts"; pg_commit "$R" scripts/credentials-check.sh 'echo checking' 'add check'
mkdir -p "$R/fixtures"; pg_commit "$R" fixtures/cert.pem 'a certificate, no key' 'add fixture'
pg_push "$R" fork HEAD:refs/heads/fix/sk-learn-compatibility-pin
t secret-shaped-paths-with-clean-content-go 0 "$PG_RC"
t sk-like-branch-name-goes yes "$(pg_has "$R.git" fix/sk-learn-compatibility-pin)"

# --- a token anywhere in the unpushed history is refused ------------------------
R="$(pg_repo history)"
git -C "$R" checkout -qb build/2-hist
pg_commit "$R" conf.txt "key=$PG_TOKEN"
git -C "$R" rm -q conf.txt; git -C "$R" commit -qm 'remove it again'
PG_HEAD="$(git -C "$R" rev-parse HEAD)"
pg_push "$R" -u fork build/2-hist
t history-token-refused 1 "$PG_RC"
t history-token-nothing-pushed no "$(pg_has "$R.git" build/2-hist)"
t history-token-names-the-file 1 "$(grep -c 'token-shaped content in: conf.txt' <<<"$PG_ERR")"
t history-token-advice-rewrite 1 "$(grep -c 'rewrite the unpushed history' <<<"$PG_ERR")"
t history-token-never-printed 0 "$(grep -cF "$PG_TOKEN" <<<"$PG_ERR")"
t history-token-tree-kept "$PG_HEAD" "$(git -C "$R" rev-parse HEAD)"
t history-token-recorded 1 "$(pg_lines 'PUSH REFUSED')"
t history-token-record-never-holds-it 0 "$(grep -cF "$PG_TOKEN" "$DUTY_DIR/duty.log")"
t history-token-record-names-ref 1 "$(grep -c 'PUSH REFUSED check=check_secrets remote=fork .*refs=refs/heads/build/2-hist: token-shaped content in: conf.txt' "$DUTY_DIR/duty.log")"

# Every way to name the push runs the same hook: another remote, a bare URL,
# an alias, the git binary by its full path, a ref outside heads and tags.
git -C "$R" remote add elsewhere "$R.git"
pg_push "$R" elsewhere build/2-hist
t other-remote-refused 1 "$PG_RC"
pg_push "$R" "$R.git" build/2-hist:refs/heads/by-url
t bare-url-refused 1 "$PG_RC"
t bare-url-nothing-pushed no "$(pg_has "$R.git" by-url)"
pg_push "$R" fork build/2-hist:refs/custom/x
t custom-ref-namespace-refused 1 "$PG_RC"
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
# remote itself holds is subtracted.
git -C "$R" update-ref refs/remotes/fork/build/2-hist "$PG_HEAD"
pg_push "$R" fork build/2-hist
t spoofed-tracking-ref-refused 1 "$PG_RC"
t spoofed-tracking-ref-nothing-pushed no "$(pg_has "$R.git" build/2-hist)"
# The commit held only under a ref outside heads and tags is not "published"
# for this gate: refused still.
git -C "$R" push -q fork "$PG_HEAD:refs/hidden/x" 2>/dev/null
pg_push "$R" fork build/2-hist
t non-branch-ref-exempts-nothing 1 "$PG_RC"
# An upstream that is not owner/name exempts nothing: `../evil` would reach a
# local repository that holds the commit.
git init -q --bare "$TMP/evil.git"; git -C "$R" push -q "$TMP/evil.git" build/2-hist 2>/dev/null
git -C "$R" config crew.fork-upstream ../evil
pg_push "$R" fork build/2-hist
t dotted-upstream-exempts-nothing 1 "$PG_RC"
t dotted-upstream-refused-as-a-secret 1 "$(grep -c 'token-shaped content in: conf.txt' <<<"$PG_ERR")"
git -C "$R" config --unset crew.fork-upstream

# --- what is published beside the diff ---------------------------------------------
R="$(pg_repo names)"
git -C "$R" checkout -qb build/3-names
pg_commit "$R" ok.txt fine
pg_push "$R" fork "build/3-names:refs/heads/x-$PG_TOKEN"
t ref-name-refused 1 "$PG_RC"
t ref-name-never-printed 0 "$(grep -cF "$PG_TOKEN" <<<"$PG_ERR")"
t ref-name-redacted-in-the-record 0 "$(grep -cF "$PG_TOKEN" "$DUTY_DIR/duty.log")"
t ref-name-record-says-redacted 1 "$(grep -c 'refs=(redacted): ' "$DUTY_DIR/duty.log")"
t ref-name-advice-renames 1 "$(grep -c 'push under another name' <<<"$PG_ERR")"
t ref-name-advice-no-rewrite 0 "$(grep -c 'rewrite' <<<"$PG_ERR")"
# A real key of the sk- shape in a branch name is still one.
PG_SK="sk""-proj-$(pg_rand 20)Ab1$(pg_rand 20)"
pg_push "$R" fork "build/3-names:refs/heads/fix/$PG_SK"
t sk-key-branch-name-refused 1 "$PG_RC"
t sk-key-branch-name-is-a-secret 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped ref name' <<<"$PG_ERR")"
R="$(pg_repo fname)"
git -C "$R" checkout -qb build/3-fname
pg_commit "$R" "k-$PG_TOKEN.txt" fine 'add a file'
git -C "$R" rm -q "k-$PG_TOKEN.txt"; git -C "$R" commit -qm gone
pg_push "$R" fork build/3-fname
t file-name-refused 1 "$PG_RC"
t file-name-never-printed 0 "$(grep -cF "$PG_TOKEN" <<<"$PG_ERR")"
t file-name-never-recorded 0 "$(grep -cF "$PG_TOKEN" "$DUTY_DIR/duty.log")"
# A secret-shaped path under a token-shaped directory: the hit names the
# path, so it is said redacted.
R="$(pg_repo dname)"
git -C "$R" checkout -qb build/3-dname
mkdir -p "$R/d-$PG_TOKEN"; pg_commit "$R" "d-$PG_TOKEN/.env.local" A=1 'add env'
pg_push "$R" fork build/3-dname
t path-hit-refused 1 "$PG_RC"
t path-hit-redacted 1 "$(grep -c 'blocked: (redacted: a token-shaped name)' <<<"$PG_ERR")"
t path-hit-never-printed 0 "$(grep -cF "$PG_TOKEN" <<<"$PG_ERR")"
R="$(pg_repo author)"
git -C "$R" checkout -qb build/3-author
printf 'a\n' >"$R/a"; git -C "$R" add a
git -C "$R" -c user.email="$PG_TOKEN@example.invalid" commit -qm a
pg_push "$R" fork build/3-author
t author-email-refused 1 "$PG_RC"
t author-email-named 1 "$(grep -c 'token-shaped content in: author or committer' <<<"$PG_ERR")"
R="$(pg_repo message)"
git -C "$R" checkout -qb build/3-msg
pg_commit "$R" x x "use $PG_TOKEN"
pg_push "$R" fork build/3-msg
t commit-message-refused 1 "$PG_RC"
t commit-message-named 1 "$(grep -c 'token-shaped content in: commit message' <<<"$PG_ERR")"
R="$(pg_repo tag)"
git -C "$R" tag -a v1 -m "release $PG_TOKEN"
pg_push "$R" fork v1
t tag-message-refused 1 "$PG_RC"
t tag-message-nothing-pushed "" "$(git -C "$R.git" tag)"
t tag-message-named 1 "$(grep -c 'token-shaped content in: tag ' <<<"$PG_ERR")"
# A tag of a tag: the inner one's message is published too.
git -C "$R" tag -a inner -m "inner $PG_TOKEN" main
git -C "$R" tag -a outer -m "outer, clean" inner
git -C "$R" tag -d inner >/dev/null
pg_push "$R" fork outer
t nested-tag-refused 1 "$PG_RC"
t nested-tag-nothing-pushed "" "$(git -C "$R.git" tag)"

# --- Git LFS content is outside the gate: refused, and not as a secret -------------
R="$(pg_repo lfs)"
git -C "$R" checkout -qb build/4-lfs
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%064d\nsize 12\n' 0 >"$R/big.bin"
git -C "$R" add big.bin; git -C "$R" commit -qm lfs
PG_BEFORE="$(pg_lines 'PUSH REFUSED')"
pg_push "$R" fork build/4-lfs
t lfs-pointer-refused 1 "$PG_RC"
t lfs-pointer-named 1 "$(grep -c 'lfs: a Git LFS pointer in big.bin' <<<"$PG_ERR")"
t lfs-pointer-advice 1 "$(grep -c 'uploaded by git-lfs, outside this gate' <<<"$PG_ERR")"
t lfs-pointer-not-a-secret "$PG_BEFORE" "$(pg_lines 'PUSH REFUSED')"
t lfs-pointer-blocked-line 1 "$(grep -c 'PUSH BLOCKED check=check_secrets .*lfs: a Git LFS pointer in big.bin' "$DUTY_DIR/duty.log")"

# --- a secret-shaped path, added and removed again ------------------------------
R="$(pg_repo envfile)"
git -C "$R" checkout -qb build/5-env
pg_commit "$R" .env.local A=1
git -C "$R" rm -q .env.local; git -C "$R" commit -qm 'drop env'
PG_BEFORE="$(pg_lines 'PUSH REFUSED')"
pg_push "$R" fork build/5-env
t env-file-no-token-blocked 1 "$PG_RC"
t env-file-no-token-says-so 1 "$(grep -c 'push BLOCKED by check_secrets — blocked: a file that is a secret by its name, with no token in it: .env.local' <<<"$PG_ERR")"
t env-file-no-token-advice 1 "$(grep -c 'confirm it holds none' <<<"$PG_ERR")"
t env-file-no-token-not-a-secret "$PG_BEFORE" "$(pg_lines 'PUSH REFUSED')"
R="$(pg_repo dotenv)"
git -C "$R" checkout -qb build/5-dotenv
pg_commit "$R" .env 'A=1'
pg_push "$R" fork build/5-dotenv
t dotenv-no-token-blocked 1 "$(grep -c 'push BLOCKED by check_secrets — blocked: .*: .env$' <<<"$PG_ERR")"
pg_commit "$R" .env "GH=$PG_TOKEN"
pg_push "$R" fork build/5-dotenv
t dotenv-token-refused 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped content in: .env' <<<"$PG_ERR")"
t dotenv-token-recorded-as-secret 1 "$(grep -c 'PUSH REFUSED check=check_secrets .*refs=refs/heads/build/5-dotenv: token-shaped content in: .env' "$DUTY_DIR/duty.log")"
R="$(pg_repo envexample)"
git -C "$R" checkout -qb build/5-example
pg_commit "$R" .env.example A=
pg_push "$R" fork build/5-example
t env-example-goes 0 "$PG_RC"

# --- every name that is a secret by convention is asked about (#1006 r3) --------
# Each with content no token shape matches: a database password, a DER key.
R="$(pg_repo highrisk)"
for pg_n in .env.staging .env.test .envrc .env.d/app.conf .env/prod .netrc .pgpass .pypirc .git-credentials credentials.json \
  id_dsa id_ecdsa store.jks app.keystore vault.kdbx .kube/config server.key AuthKey.p8 putty.ppk cert.p12; do
  git -C "$R" checkout -q -B hr main
  mkdir -p "$R/$(dirname "$pg_n")"
  pg_commit "$R" "$pg_n" 'machine db.internal login app password hunter2' "add $pg_n"
  pg_push "$R" fork hr
  t "high-risk-blocked:$pg_n" "1 no" "$(grep -c "push BLOCKED by check_secrets — blocked: a file that is a secret by its name, with no token in it: ${pg_n//./\\.}\$" <<<"$PG_ERR") $(pg_has "$R.git" hr)"
done
for pg_n in .env.sample .env.template; do
  git -C "$R" checkout -q -B ok-$pg_n main
  pg_commit "$R" "$pg_n" 'A=' "add $pg_n"
  pg_push "$R" fork "ok-$pg_n"
  t "high-risk-template-goes:$pg_n" 0 "$PG_RC"
done
# A name git would quote for a terminal is read as stored: `"`, a newline.
git -C "$R" checkout -q -B quoted main
mkdir -p "$R/q\"d"; pg_commit "$R" "q\"d/.env" 'A=1' 'quoted dir'
pg_push "$R" fork quoted
t high-risk-quoted-dir-blocked 1 "$(grep -c 'blocked: .*: q"d/\.env$' <<<"$PG_ERR")"
git -C "$R" checkout -q -B newline main
pg_commit "$R" $'nl\nserver.key' 'k' 'newline name'
pg_push "$R" fork newline
t high-risk-newline-name-blocked 1 "$(grep -c 'blocked: .*: nl\\nserver\.key$' <<<"$PG_ERR")"
t high-risk-newline-name-not-pushed no "$(pg_has "$R.git" newline)"
# The record names a harmless ref as itself: the gate's own name rule.
git -C "$R" checkout -q -B fix/sk-learn-compatibility-pin main
pg_commit "$R" .env.staging 'A=1'
pg_push "$R" fork fix/sk-learn-compatibility-pin
t sk-like-ref-shown-in-the-record 1 "$(grep -c 'PUSH BLOCKED check=check_secrets .*refs=refs/heads/fix/sk-learn-compatibility-pin: blocked' "$DUTY_DIR/duty.log")"
t high-risk-blocked-names-the-allow-key 1 "$(grep -c "fleet.conf's PUSH_GATE_ALLOW_NAMES" <<<"$PG_ERR")"

# --- the operator's allow list lifts a NAME block, never a content one (#1006 r4) ---
mkdir -p "$DUTY_DIR/conf"
printf '%s\n' "PUSH_GATE_ALLOW_NAMES='locales/*.key, .env.development'" >"$DUTY_DIR/conf/fleet.conf"
git -C "$R" checkout -q -B allow main
mkdir -p "$R/locales"; pg_commit "$R" locales/en.key 'greeting=hello'
pg_commit "$R" .env.development 'API_URL=http://localhost'
pg_push "$R" fork allow
t allow-list-lifts-the-name-block 0 "$PG_RC"
git -C "$R" checkout -q -B allow-not-listed main
pg_commit "$R" deck.key 'slides'
pg_push "$R" fork allow-not-listed
t allow-list-only-what-it-names 1 "$(grep -c 'blocked: .*: deck\.key$' <<<"$PG_ERR")"
git -C "$R" checkout -q -B allow-content main
pg_commit "$R" .env.development "GH=$PG_TOKEN"
pg_push "$R" fork allow-content
t allow-list-content-still-read 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped content in: .env.development' <<<"$PG_ERR")"
# Case is ignored, as the name check ignores it (#1006 r5).
git -C "$R" checkout -q -B allow-case main
mkdir -p "$R/Locales"; pg_commit "$R" Locales/FR.KEY 'greeting=bonjour'
pg_push "$R" fork allow-case
t allow-list-ignores-case 0 "$PG_RC"
# A glob that matches every path makes the whole list ignored, and said.
printf '%s\n' "PUSH_GATE_ALLOW_NAMES='.env.development, **'" >"$DUTY_DIR/conf/fleet.conf"
git -C "$R" checkout -q -B allow-all main
pg_commit "$R" .env.development 'API_URL=http://localhost'
pg_push "$R" fork allow-all
t allow-list-match-all-ignored 1 "$(grep -c 'blocked: .*: \.env\.development$' <<<"$PG_ERR")"
t allow-list-match-all-said 1 "$(grep -c 'PUSH_GATE_ALLOW_NAMES in fleet.conf has a glob that matches every path' <<<"$PG_ERR")"
rm -f "$DUTY_DIR/conf/fleet.conf"
git -C "$R" checkout -q -B allow-env main
pg_commit "$R" .env.development 'API_URL=http://localhost'
PG_RC=0
PG_ERR="$(cd "$R" && PUSH_GATE_ALLOW_NAMES='*' env "${PG_ENV[@]}" git push fork allow-env 2>&1 >/dev/null)" || PG_RC=$?
t allow-list-never-from-the-session-env 1 "$(grep -c 'blocked: .*: \.env\.development$' <<<"$PG_ERR")"

# --- a keyed secret in a ref name is refused, and redacted (#1006 r4) ---------------
git -C "$R" checkout -q -B keyed main
pg_commit "$R" k.txt 'plain'
pg_push "$R" fork 'HEAD:refs/heads/x/_password=Hunter2xyzQ'
t keyed-ref-name-refused 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped ref name' <<<"$PG_ERR")"
t keyed-ref-name-redacted 0 "$(grep -c 'Hunter2xyzQ' "$DUTY_DIR/duty.log")"
# A keyed shape in a name needs a value that looks like a secret (#1006 r5).
for pg_n in 'fix/user_password=reset-flow' 'data/user_password=redacted'; do
  pg_push "$R" fork "HEAD:refs/heads/$pg_n"
  t "keyed-ref-name-words-go:$pg_n" "0 yes" "$PG_RC $(pg_has "$R.git" "$pg_n")"
done
# A ref name cannot hold `:`; a file name can.
git -C "$R" checkout -q -B keyed-file main
mkdir -p "$R/docs"; pg_commit "$R" 'docs/_auth:loginFlowWorks.md' 'how login works' 'add a doc'
pg_push "$R" fork keyed-file
t keyed-file-name-words-go 0 "$PG_RC"
git -C "$R" checkout -q -B keyed-file-real main
mkdir -p "$R/docs"; pg_commit "$R" 'docs/_auth:Hunter2xyzQ.md' 'x' 'add a doc'
pg_push "$R" fork keyed-file-real
t keyed-file-name-secret-refused 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped file name' <<<"$PG_ERR")"

# --- a session's own log and diff config changes nothing the gate reads (#1006 r4) --
R="$(pg_repo pinned)"
git -C "$R" config log.showRoot false
git -C "$R" checkout -q --orphan rooted
git -C "$R" rm -rq --cached . ; rm -f "$R/README.md"
pg_commit "$R" root.txt "k=$PG_TOKEN" 'a root commit'
pg_push "$R" fork rooted
t show-root-off-still-read 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped content in: root.txt' <<<"$PG_ERR")"
# A replace ref shows git log a clean commit; a push sends the real one.
git -C "$R" checkout -q -B replaced main
pg_commit "$R" leak.txt "k=$PG_TOKEN" 'the real commit'
pg_real="$(git -C "$R" rev-parse HEAD)"
git -C "$R" checkout -q -B decoy main; pg_commit "$R" leak.txt 'clean' 'the decoy'
git -C "$R" replace "$pg_real" "$(git -C "$R" rev-parse HEAD)"
git -C "$R" checkout -q replaced
pg_push "$R" fork replaced
t replace-ref-not-seen-through 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped content in: leak.txt' <<<"$PG_ERR")"
t replace-ref-not-pushed no "$(pg_has "$R.git" replaced)"
git -C "$R" replace -d "$pg_real"

# --- a grafts file is blocked as unknown (#1006 r5) ----------------------------------
# The graft makes g's parent the secret commit; a scan that ignored grafts
# would read none of it, and the push walks it.
R="$(pg_repo grafted)"
git -C "$R" checkout -q -B sec main; pg_commit "$R" s.txt "k=$PG_TOKEN"; pg_sec="$(git -C "$R" rev-parse HEAD)"
git -C "$R" checkout -q -B g main; pg_commit "$R" g g; git -C "$R" branch -qD sec
printf '%s %s %s\n' "$(git -C "$R" rev-parse HEAD)" "$(git -C "$R" rev-parse main)" "$pg_sec" >"$R/.git/info/grafts"
pg_push "$R" fork g
t grafts-blocked 1 "$(grep -c 'push BLOCKED by check_secrets — unknown: this repository has a grafts file' <<<"$PG_ERR")"
t grafts-not-pushed no "$(pg_has "$R.git" g)"
rm -f "$R/.git/info/grafts"

# --- commits are read as git stores them (#1006 r5) --------------------------------
R="$(pg_repo rawcommit)"
pg_tree="$(git -C "$R" rev-parse 'main^{tree}')"; pg_par="$(git -C "$R" rev-parse main)"
pg_raw() { # HEADERS MESSAGE — a commit on main, as given
  printf 'tree %s\nparent %s\nauthor a <a@example.invalid> 1700000000 +0000\ncommitter a <a@example.invalid> 1700000000 +0000\n%s\n%s\n' \
    "$pg_tree" "$pg_par" "$1" "$2" | git -C "$R" hash-object -t commit -w --stdin
}
git -C "$R" update-ref refs/heads/enc "$(pg_raw 'encoding IBM037
' 'plain message')"
pg_push "$R" fork enc
t encoding-not-utf8-blocked 1 "$(grep -c 'push BLOCKED by check_secrets — encoding: commit .* declares its message in IBM037, not UTF-8' <<<"$PG_ERR")"
t encoding-not-utf8-advice 1 "$(grep -c 'recommit it in UTF-8' <<<"$PG_ERR")"
t encoding-not-utf8-not-pushed no "$(pg_has "$R.git" enc)"
git -C "$R" update-ref refs/heads/enc8 "$(pg_raw 'encoding UTF-8
' 'plain message')"
pg_push "$R" fork enc8
t encoding-utf8-goes 0 "$PG_RC"
git -C "$R" update-ref refs/heads/xhdr "$(pg_raw "x-note $PG_TOKEN
" 'plain message')"
pg_push "$R" fork xhdr
t extra-header-token-refused 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped content in: commit header' <<<"$PG_ERR")"
# The encoding a session's own config writes is caught the same way.
git -C "$R" checkout -q -B cfgenc main
git -C "$R" -c i18n.commitEncoding=ISO-8859-1 commit -q --allow-empty -m 'plain'
pg_push "$R" fork cfgenc
t encoding-from-config-blocked 1 "$(grep -c 'encoding: commit .* declares its message in ISO-8859-1' <<<"$PG_ERR")"

# --- merging main in re-flags nothing main already has (#1006 r5) -------------------
R="$(pg_repo mergemain)"
git -C "$R" checkout -q -b feat main; pg_commit "$R" f f
git -C "$R" push -q fork feat 2>/dev/null
git -C "$R" checkout -q main
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%064d\nsize 12\n' 0 >"$R/big.bin"
printf 'A=1\n' >"$R/.env"
git -C "$R" add -f big.bin .env; git -C "$R" commit -qm 'lfs and env, on main'
git -C "$R" push -q fork main 2>/dev/null
git -C "$R" checkout -q feat; git -C "$R" merge -q --no-edit main
pg_push "$R" fork feat
t merge-from-main-goes 0 "$PG_RC"
# A pointer the merge itself adds, in no parent, is still read.
git -C "$R" checkout -q -B evil-lfs feat~1; pg_commit "$R" e e
git -C "$R" merge -q --no-commit main 2>/dev/null
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%064d\nsize 13\n' 1 >"$R/new.bin"
git -C "$R" add new.bin; git -C "$R" commit -qm 'merge main'
pg_push "$R" fork evil-lfs
t evil-merge-lfs-blocked 1 "$(grep -c 'lfs: a Git LFS pointer in new.bin' <<<"$PG_ERR")"
t evil-merge-lfs-only-its-own 0 "$(grep -c 'lfs: a Git LFS pointer in big.bin' <<<"$PG_ERR")"

# --- an evil merge's own file names are read (#1006 r4) ---------------------------
R="$(pg_repo evilmerge)"
git -C "$R" checkout -q -B side main; pg_commit "$R" s.txt s
git -C "$R" checkout -q -B evil main; pg_commit "$R" m.txt m
git -C "$R" merge -q --no-commit side 2>/dev/null
printf 'clean\n' >"$R/$PG_TOKEN.txt"; git -C "$R" add -- "$PG_TOKEN.txt"
git -C "$R" commit -qm 'merge side'
t evil-merge-is-a-merge 2 "$(git -C "$R" rev-list --parents -1 HEAD | wc -w | awk '{print $1 - 1}')"
pg_push "$R" fork evil
t evil-merge-file-name-refused 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped file name' <<<"$PG_ERR")"
t evil-merge-not-pushed no "$(pg_has "$R.git" evil)"

# --- a token in a binary is read under a UTF-8 locale (#1006 r3) ------------------
# Random bytes around the token: bash's `read` under UTF-8 used to drop a
# line ending in an incomplete multibyte sequence, about every other one.
pg_miss=0
for pg_i in $(seq 1 20); do
  { printf 'bin%d\t' "$pg_i"; head -c 300 /dev/urandom | tr -d '\n\t\0'; printf ' %s ' "$PG_TOKEN"
    head -c 300 /dev/urandom | tr -d '\n\t\0'; printf '\n'; } >"$TMP/tagged-bin"
  [ "$(unset LC_ALL; export LANG=C.UTF-8; _wt_scan_tagged "$TMP/tagged-bin")" = "bin$pg_i" ] || pg_miss=$((pg_miss + 1))
done
t binary-token-utf8-no-misses 0 "$pg_miss"
printf 'last\tk=%s' "$PG_TOKEN" >"$TMP/tagged-last"
t scan-reads-a-last-line-without-newline last "$(_wt_scan_tagged "$TMP/tagged-last")"
R="$(pg_repo binary)"
git -C "$R" checkout -qb build/6-bin
{ head -c 2000 /dev/urandom; printf '\n%s' "$PG_TOKEN"; head -c 2000 /dev/urandom; } >"$R/blob.bin"
git -C "$R" add blob.bin; git -C "$R" commit -qm blob
PG_RC=0
PG_ERR="$(cd "$R" && unset LC_ALL && LANG=C.UTF-8 env "${PG_ENV[@]}" git push fork build/6-bin 2>&1 >/dev/null)" || PG_RC=$?
t binary-token-push-refused 1 "$(grep -c 'push REFUSED by check_secrets — token-shaped content in: blob.bin' <<<"$PG_ERR")"

# --- a fetch that times out takes its remote helper with it (#1006 r3) -------------
mkdir -p "$TMP/bin"
cat >"$TMP/bin/git-remote-hang" <<'HANG'
#!/bin/sh
sleep 1000 &
echo $! >"$PG_HANG_PID"
wait
HANG
chmod +x "$TMP/bin/git-remote-hang"
export PG_HANG_PID="$TMP/hang.pid"
pg_t0="$(date +%s)"
PATH="$TMP/bin:$PATH" WT_GATE_FETCH_TIMEOUT=2 _wt_gate_fetch "$R" "hang::x" refs/crew-push-gate/cache/hang 2>/dev/null; rc=$?
t fetch-timeout-fails "yes" "$([ "$rc" -ne 0 ] && echo yes || echo no)"
t fetch-timeout-in-time yes "$([ $(($(date +%s) - pg_t0)) -lt 30 ] && echo yes || echo no)"
pg_hp="$(cat "$PG_HANG_PID" 2>/dev/null)"
t fetch-timeout-helper-read yes "$([ -n "$pg_hp" ] && echo yes || echo no)"
t fetch-timeout-kills-the-helpers-group no "$([ -n "$pg_hp" ] && kill -0 "$pg_hp" 2>/dev/null && echo yes || echo no)"
[ -z "$pg_hp" ] || kill "$pg_hp" 2>/dev/null
# A helper that ignores TERM (so does its child: an ignored signal is
# inherited) outlives timeout; the gate kills the group itself (#1006 r4).
cat >"$TMP/bin/git-remote-stubborn" <<'HANG'
#!/bin/sh
trap '' TERM
sleep 1000 &
echo $! >"$PG_HANG_PID"
wait
HANG
chmod +x "$TMP/bin/git-remote-stubborn"
rm -f "$PG_HANG_PID"
PATH="$TMP/bin:$PATH" WT_GATE_FETCH_TIMEOUT=2 _wt_gate_fetch "$R" "stubborn::x" refs/crew-push-gate/cache/hang 2>/dev/null
pg_hp="$(cat "$PG_HANG_PID" 2>/dev/null)"
t fetch-timeout-stubborn-helper-read yes "$([ -n "$pg_hp" ] && echo yes || echo no)"
t fetch-timeout-kills-a-helper-ignoring-term no "$([ -n "$pg_hp" ] && kill -0 "$pg_hp" 2>/dev/null && echo yes || echo no)"
[ -z "$pg_hp" ] || kill -KILL "$pg_hp" 2>/dev/null

# --- one bad ref refuses the whole push ------------------------------------------
R="$(pg_repo multi)"
git -C "$R" checkout -qb good; pg_commit "$R" g g
git -C "$R" checkout -qb bad main; pg_commit "$R" b "k=$PG_TOKEN"
pg_push "$R" fork good bad
t multi-ref-refused 1 "$PG_RC"
t multi-ref-good-not-pushed-either no "$(pg_has "$R.git" good)"
pg_push "$R" --all fork
t push-all-refused 1 "$PG_RC"

# --- what a remote already holds is not read again ---------------------------------
R="$(pg_repo published)"
git -C "$R" checkout -qb build/6-pub
pg_commit "$R" old "k=$PG_TOKEN"
git -C "$R" push -q fork build/6-pub 2>/dev/null
pg_commit "$R" new n
pg_push "$R" fork build/6-pub
t published-history-not-reread 0 "$PG_RC"
t published-history-push-lands "$(git -C "$R" rev-parse HEAD)" "$(git -C "$R.git" rev-parse refs/heads/build/6-pub)"
pg_push "$R" fork build/6-pub:refs/heads/build/6-copy
t published-commit-new-name-goes 0 "$PG_RC"
pg_push "$R" fork :build/6-copy
t delete-goes 0 "$PG_RC"
t delete-lands no "$(pg_has "$R.git" build/6-copy)"

# The remote's tip is a commit this clone never had: its history is still
# subtracted (it is fetched into a private namespace for the run). The
# upstream carries a token-shaped fixture the builder's branch is built on.
git init -q --bare "$TMP/gh/o/up.git"
git clone -q "$TMP/gh/o/up.git" "$TMP/upwork" 2>/dev/null
pg_commit "$TMP/upwork" fixture.sh "FIXTURE=$PG_TOKEN"
git -C "$TMP/upwork" push -q origin HEAD:main 2>/dev/null
git init -q --bare "$TMP/tipfork.git"
git clone -q "$TMP/gh/o/up.git" "$TMP/tip" 2>/dev/null
git -C "$TMP/tip" remote add fork "$TMP/tipfork.git"
pg_commit "$TMP/upwork" later.txt later
git -C "$TMP/upwork" push -q origin HEAD:main 2>/dev/null
git -C "$TMP/upwork" push -q "$TMP/tipfork.git" HEAD:main 2>/dev/null
t tip-not-local-fixture "no" "$(git -C "$TMP/tip" cat-file -e "$(git -C "$TMP/upwork" rev-parse HEAD)" 2>/dev/null && echo yes || echo no)"
git -C "$TMP/tip" checkout -qb build/7-tip
pg_commit "$TMP/tip" mine.txt mine
pg_push "$TMP/tip" fork build/7-tip
t target-tip-not-local-subtracted 0 "$PG_RC"
t target-tip-not-local-lands yes "$(pg_has "$TMP/tipfork.git" build/7-tip)"
t target-tip-only-cache-refs 0 "$(git -C "$TMP/tip" for-each-ref --format='%(refname)' refs/crew-push-gate/ | grep -cv '^refs/crew-push-gate/cache/')"
# To a fork that has none of it, the upstream's tips are what subtract it.
git init -q --bare "$TMP/tipfork2.git"
git -C "$TMP/tip" remote add fork2 "$TMP/tipfork2.git"
pg_push "$TMP/tip" fork2 build/7-tip
t upstream-unset-reads-upstream-history 1 "$PG_RC"
git -C "$TMP/tip" config crew.fork-upstream o/up
pg_push "$TMP/tip" fork2 build/7-tip
t upstream-tip-not-local-subtracted 0 "$PG_RC"
# An upstream that cannot be read: refused as unknown, never "rewrite".
git -C "$TMP/tip" config crew.fork-upstream o/missing
pg_commit "$TMP/tip" more.txt more
pg_push "$TMP/tip" fork build/7-tip
t upstream-unreadable-refused 1 "$PG_RC"
t upstream-unreadable-says-so 1 "$(grep -c 'could not establish what upstream o/missing already has' <<<"$PG_ERR")"
t upstream-unreadable-no-rewrite 0 "$(grep -c 'rewrite' <<<"$PG_ERR")"
t upstream-unreadable-not-a-secret 1 "$(grep -c 'PUSH BLOCKED check=check_secrets remote=fork .*upstream o/missing' "$DUTY_DIR/duty.log")"

# --- a shallow clone: what lies below its boundary is unknown -----------------------
git clone -q --depth 1 "file://$TMP/gh/o/up.git" "$TMP/shallow" 2>/dev/null
git init -q --bare "$TMP/shallowfork.git"
git -C "$TMP/shallow" checkout -qb build/8-shallow
pg_commit "$TMP/shallow" s.txt s
pg_push "$TMP/shallow" "$TMP/shallowfork.git" build/8-shallow
t shallow-refused 1 "$PG_RC"
t shallow-says-so 1 "$(grep -c 'shallow clone' <<<"$PG_ERR")"
t shallow-no-rewrite 0 "$(grep -c 'rewrite' <<<"$PG_ERR")"
# Pushed where the boundary's history is already held, it goes.
pg_push "$TMP/shallow" origin build/8-shallow
t shallow-onto-its-origin-goes 0 "$PG_RC"

# --- fail closed: a target that cannot be read, never a credential shown ------------
PG_HITS="$(printf 'refs/heads/x %s refs/heads/x %s\n' "$(git -C "$R" rev-parse HEAD)" 0000000000000000000000000000000000000000 \
  | _wt_push_gate_hits "$R" "file://user:SeCrEtPw@$TMP/no-such-remote.git")"; rc=$?
t unreadable-target-is-a-hit 0 "$rc"
t unreadable-target-says-so 1 "$(grep -c '^unknown: could not establish what' <<<"$PG_HITS")"
t unreadable-target-no-credential 0 "$(grep -c 'SeCrEtPw' <<<"$PG_HITS")"

# --- the repository's own hooks still run ------------------------------------------
R="$(pg_repo chain)"
mkdir -p "$R/.git/hooks"
# shellcheck disable=SC2016 # the hook expands it, not this suite
printf '#!/bin/sh\ncat >"%s/pre-push.in"\necho ran >"%s/pre-push.ran"\necho "${LC_ALL-unset}" >"%s/pre-push.lc"\n' "$TMP" "$TMP" "$TMP" >"$R/.git/hooks/pre-push"
chmod +x "$R/.git/hooks/pre-push"
git -C "$R" checkout -qb build/9-chain; pg_commit "$R" c c
pg_push "$R" fork build/9-chain
t chain-push-goes 0 "$PG_RC"
t chain-own-pre-push-ran ran "$(cat "$TMP/pre-push.ran" 2>/dev/null)"
t chain-own-pre-push-got-the-refs 1 "$(grep -c "^refs/heads/build/9-chain $(git -C "$R" rev-parse HEAD) refs/heads/build/9-chain 0\\{40\\}$" "$TMP/pre-push.in" 2>/dev/null)"
# The checks read bytes (LC_ALL=C); the repository's own hook gets the
# caller's locale back (#1006 r4).
pg_commit "$R" lc1 lc1
(cd "$R" && env -u LC_ALL "${PG_ENV[@]}" git push -q fork build/9-chain 2>/dev/null)
t chain-own-hook-locale-unset unset "$(cat "$TMP/pre-push.lc" 2>/dev/null)"
pg_commit "$R" lc2 lc2
(cd "$R" && LC_ALL=POSIX env "${PG_ENV[@]}" git push -q fork build/9-chain 2>/dev/null)
t chain-own-hook-locale-kept POSIX "$(cat "$TMP/pre-push.lc" 2>/dev/null)"
printf '#!/bin/sh\nexit 7\n' >"$R/.git/hooks/pre-push"
pg_commit "$R" d d
pg_push "$R" fork build/9-chain
t chain-own-refusal-stands 1 "$PG_RC"
mkdir -p "$R/.husky"
printf '#!/bin/sh\necho ran >"%s/pre-commit.ran"\n' "$TMP" >"$R/.husky/pre-commit"; chmod +x "$R/.husky/pre-commit"
git -C "$R" config core.hooksPath .husky
printf 'e\n' >"$R/e"; git -C "$R" add e
(cd "$R" && env "${PG_ENV[@]}" git commit -qm e)
t chain-local-hookspath-pre-commit-ran ran "$(cat "$TMP/pre-commit.ran" 2>/dev/null)"

# --- the checks contract: a second check, as ready-push-check.sh will be -----------
# An engine copy whose list carries two more checks: one that `exit`s 0 (it
# must end only itself) and one that refuses for a reason that is not a secret.
mkdir -p "$TMP/eng/bin"; ln -s "$SHARED/lib" "$TMP/eng/lib"
awk '/^PRE_PUSH_CHECKS=/{
       print "check_exits() { exit 0; }"
       print "check_ready() { echo \"PR #7 is ready for review: no push onto it\"; echo \"Convert it to draft first.\"; return 3; }"
       print "PRE_PUSH_CHECKS=(check_secrets check_exits check_ready)"; next }
     { print }' "$SHARED/bin/push-gate.sh" >"$TMP/eng/bin/push-gate.sh"
chmod +x "$TMP/eng/bin/push-gate.sh"
bash "$TMP/eng/bin/push-gate.sh" --install "$TMP/eng-hooks"
R="$(pg_repo checks)"
git -C "$R" checkout -qb build/10-ready; pg_commit "$R" r r
PG_BEFORE="$(pg_lines 'PUSH REFUSED')"
PG_RC=0; PG_ERR="$(cd "$R" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$TMP/eng-hooks" git push fork build/10-ready 2>&1 >/dev/null)" || PG_RC=$?
t second-check-refuses 1 "$PG_RC"
t second-check-nothing-pushed no "$(pg_has "$R.git" build/10-ready)"
t second-check-says-why 1 "$(grep -c 'push BLOCKED by check_ready — PR #7 is ready for review' <<<"$PG_ERR")"
t second-check-advice 1 "$(grep -c '^  Convert it to draft first.$' <<<"$PG_ERR")"
t second-check-blocked-line 1 "$(grep -c 'PUSH BLOCKED check=check_ready ' "$DUTY_DIR/duty.log")"
t second-check-rc3-is-no-secret "$PG_BEFORE" "$(pg_lines 'PUSH REFUSED')"

# --- the sentinel raises it, from the real line, through the real ingestion -------
PG_FLEET="$TMP/fleet"; mkdir -p "$PG_FLEET/store" "$TMP/state/sentinel"
printf 'a-build claude builder\n' >"$PG_FLEET/fleet.roster"
# A line that only quotes the words is not the gate's.
printf '%s WARN: a PR title said PUSH REFUSED check=x\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >>"$DUTY_DIR/duty.log"
pg_sentinel() { # STEP — probe the box, ingest, run the sentinel; prints its push-refused finding
  ( cd "$HOME" && PROBE_FULL=1 PROBE_LOG_FROM=1 bash "$ROOT/fleet-floor/server/probe.sh" </dev/null 2>/dev/null ) >"$TMP/pull.rec"
  python3 - "$ROOT/fleet-floor/server" "$PG_FLEET" "$TMP/state" "$TMP/pull.rec" "$1" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[1])
from floor import store, sentinel
fleet, state, rec, step = sys.argv[2:6]
store.ingest_record("a-build", open(rec, encoding="utf-8", errors="replace").read(),
                    path=os.path.join(fleet, "store", "fleet.sqlite"))
if step == "dismiss":
    found = json.load(open(os.path.join(state, "sentinel", "findings.json")))
    acks = {"push-refused:a-build": found["push-refused:a-build"]["since"]}
    json.dump(acks, open(os.path.join(state, "sentinel", "acks.json"), "w"))
out, opened, cleared = sentinel.run({"f": fleet}, state, {})
f = out.get("push-refused:a-build")
print("none" if not f else "%s %s %s %s" % (f["severity"], f["needs_human"],
      all(" PUSH REFUSED check=" in l and "WARN:" not in l for l in f["evidence"]["lines"]),
      "opened" if any(o["id"] == f["id"] for o in opened) else "standing"))
PY
}
t sentinel-opens-push-refused "warn True True opened" "$(pg_sentinel open)"
t sentinel-keeps-it-open "warn True True standing" "$(pg_sentinel again)"
t sentinel-dismissed-clears "none" "$(pg_sentinel dismiss)"
t sentinel-dismissed-stays-closed "none" "$(pg_sentinel again)"
sleep 1
R="$(pg_repo later)"; git -C "$R" checkout -qb build/11-later; pg_commit "$R" k "k=$PG_TOKEN"
pg_push "$R" fork build/11-later
t sentinel-a-new-refusal-reopens "warn True True opened" "$(pg_sentinel again)"
t sentinel-ignores-quoted-lines 0 "$(python3 -c 'import json,sys; f=json.load(open(sys.argv[1])); print(sum("WARN:" in l for l in f["push-refused:a-build"]["evidence"]["lines"]))' "$TMP/state/sentinel/findings.json")"

# --- the builder is told -----------------------------------------------------------
t gate-script-never-written-through same "$(cmp -s "$PG_GATE" "$TMP/gate.orig" && echo same || echo CHANGED)"
t prompt-names-the-gate 1 "$(grep -c "Every push runs crew's secrets gate first" "$SHARED/prompts/fragment-wt-rules.txt")"

suite_finish
