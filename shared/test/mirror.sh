#!/usr/bin/env bash
# shared/test/mirror.sh — the host copy of the repo and its read channel
# (#1024 PR 1), with no host, no box and no network.
#
# "GitHub" is a directory of local bare repos (CREW_MIRROR_GITHUB). `box` is a
# stub that runs the command it is handed locally, with HOME and DUTY_DIR set
# to that box's own scratch directory, so the REAL box half
# (shared/bin/crew-mirror-recv.sh) answers the REAL host half
# (shared/lib/host/mirror.sh) through the REAL door (box_in, stamp mode).
#
# Subjects: the switch (off: nothing is made); the copy's place, per fleet,
# and its refusal of a repository the fleet does not name; the fetch (heads,
# tags, pull heads, the default branch) and its credential (the host's, from
# the environment, never stored); the first feed (the seed); a feed with
# nothing new (one exec, no bundle); a feed after a push, a delete and a force
# push (only the delta, refs exactly the copy's); a replica the agent changed
# (set back); the receiver's refusals (a malformed feed, a ref outside the
# three namespaces, objects missing — nothing moves); the box's checkout
# (cloned from the replica, fetching it, pushing to GitHub, a pull head as
# origin/pr/N, put back when the switch goes off, and no GitHub read while it
# waits for the first feed); and the tick's pass (running members only).
#
# The cli/crew source lines below are matched as text, `$` and all.
# shellcheck disable=SC2016
# shellcheck source=shared/test/lib.sh
source "$(dirname "$0")/lib.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG GH_TOKEN GITHUB_TOKEN
export XDG_CONFIG_HOME="$TMP/xdg-empty"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$TMP/gitconfig"
: >"$GIT_CONFIG_GLOBAL"
export CREW_BOX_ENTRY_MODE=stamp

# --- "GitHub": acme/app with main, a feature branch, a tag and a PR head ----
GH="$TMP/github"
mkdir -p "$GH/acme" "$GH/other"
git init -q --bare -b main "$GH/acme/app.git"
git init -q --bare -b main "$GH/other/secret.git"
W="$TMP/upstream-work"
git init -q -b main "$W"
commit() { printf '%s\n' "$2" >"$W/$1" && git -C "$W" add "$1" && git -C "$W" commit -qm "$2"; }
commit a.txt one
commit b.txt two
git -C "$W" tag -a v1 -m v1
git -C "$W" push -q "$GH/acme/app.git" main v1
git -C "$W" checkout -qb feat
commit c.txt feat
git -C "$W" push -q "$GH/acme/app.git" feat feat:refs/pull/7/head
git -C "$W" checkout -q main
git -C "$W" push -q "$GH/other/secret.git" main
export CREW_MIRROR_GITHUB="$GH"

# --- the host side -----------------------------------------------------------
export CREW_ROOT="$ROOT"
CONFIG_DIR="$TMP/fleet-a"
mkdir -p "$CONFIG_DIR"
printf '# work\nacme/app\n' >"$CONFIG_DIR/repos.txt"
: >"$CONFIG_DIR/fleet.conf"
printf 'b1 claude builder\nb2 claude builder\n' >"$CONFIG_DIR/fleet.roster"
HOST_STATE_DIR="$TMP/state"
STUB_BOXES="$TMP/boxes"
export STUB_BOXES
mkdir -p "$TMP/bin" "$STUB_BOXES"
cat >"$TMP/bin/box" <<'BOX'
#!/usr/bin/env bash
# The stub door: `box exec BOX -- CMD...` runs CMD here, as that box.
[ "${1:-}" = exec ] || { echo "stub box: only exec" >&2; exit 9; }
shift; b="$1"; shift; [ "${1:-}" = -- ] && shift
[ ! -e "$STUB_BOXES/$b.down" ] || { echo "Error: Instance is not running" >&2; exit 1; }
mkdir -p "$STUB_BOXES/$b/duty/bin"
recv="$CREW_ROOT/shared/bin/crew-mirror-recv.sh"
[ ! -e "$STUB_BOXES/$b.recv" ] || recv="$STUB_BOXES/$b.recv"
ln -sf "$recv" "$STUB_BOXES/$b/duty/bin/crew-mirror-recv.sh"
printf '%s %s\n' "$b" "$*" >>"$STUB_BOXES/exec.log"
export HOME="$STUB_BOXES/$b" DUTY_DIR="$STUB_BOXES/$b/duty"
exec "$@"
BOX
chmod +x "$TMP/bin/box"
export PATH="$TMP/bin:$PATH"
FLEET_ID="fleet-a"
# shellcheck source=shared/lib/box-entry.sh
source "$SHARED/lib/box-entry.sh"
# shellcheck source=shared/lib/host/mirror.sh
source "$SHARED/lib/host/mirror.sh"
read_roster() { grep -vE '^[[:space:]]*(#|$)' "$CONFIG_DIR/fleet.roster"; }
box_state() { if [ -e "$STUB_BOXES/$1.down" ]; then echo stopped; else echo running; fi; }
execs() { if [ -f "$STUB_BOXES/exec.log" ]; then grep -c "^$1 " "$STUB_BOXES/exec.log"; else echo 0; fi; }
# within SECS CMD… — CMD in its own process group, killed past SECS: a hang
# is a failing test (its output says TIMEOUT), never a suite that hangs.
within() {
  local secs="$1" p rc=0
  shift
  set -m
  ( "$@" ) &
  p=$!
  set +m
  if ! timeout "$secs" tail --pid="$p" -f /dev/null; then
    kill -9 -- "-$p" 2>/dev/null
    wait "$p" 2>/dev/null
    echo "TIMEOUT after ${secs}s: $*"
    return 124
  fi
  wait "$p" || rc=$?
  return "$rc"
}
replica() { printf '%s/%s/duty/mirror/%s.git' "$STUB_BOXES" "$1" "$2"; }
refs_of() { git -C "$1" for-each-ref --format='%(objectname) %(refname)' refs/heads refs/tags refs/pull; }
COPY="$HOST_STATE_DIR/mirrors/fleet-a/acme/app.git"

# 1. The switch: off by default, and off makes nothing.
t switch-off-by-default off "$(mirror_enabled && echo on || echo off)"
mirror_pass 0 >/dev/null 2>&1
t switch-off-makes-nothing absent "$([ -e "$HOST_STATE_DIR/mirrors" ] && echo present || echo absent)"
t switch-off-feeds-nothing 0 "$(execs b1)"
echo 'HOST_MIRROR=1' >>"$CONFIG_DIR/fleet.conf"
t switch-on on "$(mirror_enabled && echo on || echo off)"

# 2. The copy's place: per fleet, and only for the fleet's own repository.
t path-per-fleet "$COPY" "$(mirror_path acme/app)"
t path-refuses-other-repo 2 "$(mirror_path other/secret >/dev/null 2>&1; echo $?)"
t path-refuses-traversal 2 "$(mirror_path ../x >/dev/null 2>&1; echo $?)"
t feed-refuses-other-repo 2 "$(within 120 mirror_feed b1 other/secret >/dev/null 2>&1; echo $?)"
t feed-other-repo-no-exec 0 "$(execs b1)"
t path-fleet-repo-wins "other/secret" "$(printf 'FLEET_REPO=other/secret\n' >>"$CONFIG_DIR/fleet.conf"; mirror_repos | paste -sd' ' -)"
sed -i '/^FLEET_REPO=/d' "$CONFIG_DIR/fleet.conf"

# 3. The fetch, as the host: branches, tags, pull heads, the default branch.
within 120 mirror_sync acme/app 2>"$TMP/sync.err"
t sync-ok 0 "$?"
t sync-heads "refs/heads/feat refs/heads/main refs/pull/7/head refs/tags/v1" \
  "$(git -C "$COPY" for-each-ref --format='%(refname)' | sort | paste -sd' ' -)"
t sync-head-symref refs/heads/main "$(git -C "$COPY" symbolic-ref HEAD)"
t sync-stamped yes "$([ -s "$COPY.synced" ] && echo yes || echo no)"

# The host's credential: handed to git through the environment by a helper,
# never written to the copy's config, and gh's own login when there is no App.
engine_token() { ENGINE_TOKEN="ghs_HOSTTOKEN"; ENGINE_LAST_ERROR=""; }
mirror_git_auth acme/app
fill="$(printf 'protocol=https\nhost=github.com\npath=acme/app.git\n\n' \
  | CREW_MIRROR_TOKEN="$MIRROR_TOKEN" git "${MIRROR_AUTH[@]}" credential fill 2>/dev/null)"
t auth-helper-gives-host-token "password=ghs_HOSTTOKEN" "$(grep '^password=' <<<"$fill")"
t auth-token-not-in-argv absent "$(case "${MIRROR_AUTH[*]}" in *ghs_HOSTTOKEN*) echo present ;; *) echo absent ;; esac)"
within 120 mirror_sync acme/app 2>/dev/null
t auth-token-not-stored absent "$(grep -rqs ghs_HOSTTOKEN "$COPY" "$HOST_STATE_DIR" && echo present || echo absent)"
engine_token() { ENGINE_TOKEN="-"; ENGINE_LAST_ERROR=""; }
mirror_git_auth acme/app
t auth-no-app-uses-gh-login '!gh auth git-credential' "$(printf '%s\n' "${MIRROR_AUTH[@]}" | sed -n 's/^credential.helper=//p' | tail -1)"
# shellcheck disable=SC2317  # called by mirror_git_auth, through the sync
engine_token() { ENGINE_LAST_ERROR="the App cannot read acme"; return 1; }
t auth-app-refusal-fails-sync 1 "$(rm -f "$COPY.synced"; within 120 mirror_sync acme/app >/dev/null 2>&1; echo $?)"
unset -f engine_token

# 4. The first feed: the seed, then current.
out="$(within 120 mirror_feed b1 acme/app 2>&1)"
t first-feed-seeded "mirror: b1: acme/app current (seeded," "${out%% [0-9]* bytes)}"
t first-feed-refs-equal "$(refs_of "$COPY")" "$(refs_of "$(replica b1 acme/app)")"
t first-feed-head refs/heads/main "$(git -C "$(replica b1 acme/app)" symbolic-ref HEAD)"
t seed-one-dir yes "$([ -L "$COPY.seed" ] && [ "$(dirname "$(readlink -f "$COPY.seed")")" = "$COPY.seeds.d" ] && echo yes || echo no)"
t seed-cached yes "$([ -s "$COPY.seed/bundle" ] && [ -s "$COPY.seed/refs" ] && echo yes || echo no)"

# 5. Nothing new: one exec (the tips), no bundle.
before="$(execs b1)"
out="$(within 120 mirror_feed b1 acme/app 2>&1)"
t current-feed-says "mirror: b1: acme/app current" "$out"
t current-feed-one-exec 1 "$(( $(execs b1) - before ))"

# 6. A push, a delete and a force push upstream: only the delta goes.
commit d.txt three
git -C "$W" push -q "$GH/acme/app.git" main
git -C "$W" push -q "$GH/acme/app.git" :feat
git -C "$W" checkout -qb force main~1
commit e.txt rewritten
git -C "$W" push -q -f "$GH/acme/app.git" force:refs/pull/7/head
git -C "$W" checkout -q main
within 120 mirror_sync acme/app 2>/dev/null
out="$(within 120 mirror_feed b1 acme/app 2>&1)"
bytes="$(sed -n 's/.*fed (\([0-9]*\) bytes).*/\1/p' <<<"$out")"
seed_bytes="$(stat -c %s "$COPY.seed/bundle")"
t delta-fed yes "$([ -n "$bytes" ] && echo yes || echo "no: $out")"
t delta-smaller-than-seed yes "$([ "${bytes:-999999}" -lt "$seed_bytes" ] && echo yes || echo "no: $bytes >= $seed_bytes")"
t delta-refs-equal "$(refs_of "$COPY")" "$(refs_of "$(replica b1 acme/app)")"
t delta-deleted-branch-gone absent "$(git -C "$(replica b1 acme/app)" rev-parse -q --verify refs/heads/feat >/dev/null && echo present || echo absent)"
t delta-force-pushed "$(git -C "$W" rev-parse force)" "$(git -C "$(replica b1 acme/app)" rev-parse refs/pull/7/head)"

# 7. A replica the agent changed is set back by the next feed.
git -C "$(replica b1 acme/app)" update-ref refs/heads/main "$(git -C "$W" rev-parse main~2)"
git -C "$(replica b1 acme/app)" update-ref refs/heads/planted "$(git -C "$W" rev-parse main)"
within 120 mirror_feed b1 acme/app >/dev/null 2>&1
t tampered-replica-set-back "$(refs_of "$COPY")" "$(refs_of "$(replica b1 acme/app)")"

# 8. The receiver's refusals: nothing moves.
recv() { HOME="$STUB_BOXES/b1" DUTY_DIR="$STUB_BOXES/b1/duty" "$SHARED/bin/crew-mirror-recv.sh" "$@"; }
snap="$(refs_of "$(replica b1 acme/app)")"
main_sha="$(git -C "$COPY" rev-parse main)"
t recv-bad-header 2 "$(printf 'HELLO\n' | recv acme/app >/dev/null 2>&1; echo $?)"
t recv-bad-repo 2 "$(printf 'CREW-MIRROR 1 0 0 -\n' | recv ../../etc >/dev/null 2>&1; echo $?)"
t recv-ref-outside-namespaces 2 "$(printf 'CREW-MIRROR 1 1 0 refs/heads/main\n%s refs/remotes/x\n' "$main_sha" | recv acme/app >/dev/null 2>&1; echo $?)"
t recv-short-manifest 2 "$(printf 'CREW-MIRROR 1 2 0 refs/heads/main\n%s refs/heads/main\n' "$main_sha" | recv acme/app >/dev/null 2>&1; echo $?)"
t recv-missing-object 3 "$(printf 'CREW-MIRROR 1 1 0 refs/heads/main\n%s refs/heads/main\n' "$(printf '%040d' 1 | tr 0 a)" | recv acme/app >/dev/null 2>&1; echo $?)"
t recv-refusals-moved-nothing "$snap" "$(refs_of "$(replica b1 acme/app)")"
t recv-tips-none-without-replica "" "$(HOME="$TMP/nobody" DUTY_DIR="$TMP/nobody/duty" "$SHARED/bin/crew-mirror-recv.sh" --tips acme/app)"

# 9. The box's checkout: from the replica, fetching it, pushing to GitHub.
BOXHOME="$STUB_BOXES/b1"
(
  export HOME="$BOXHOME" DUTY_DIR="$BOXHOME/duty"
  # shellcheck source=shared/lib/common.sh
  source "$SHARED/lib/common.sh"
  gh() { echo "gh $*" >>"$TMP/gh.calls"; return 1; }
  warn() { echo "WARN $*" >>"$TMP/checkout.log"; }
  log() { echo "LOG $*" >>"$TMP/checkout.log"; }
  ME=bot
  HOST_MIRROR=1
  dir="$DUTY_DIR/work/app"
  ensure_checkout acme/app "$dir"; echo "rc=$?"
  echo "url=$(git -C "$dir" config --get remote.origin.url)"
  echo "push=$(git -C "$dir" remote get-url --push origin)"
  echo "fetch=$(git -C "$dir" remote get-url origin)"
  echo "head=$(git -C "$dir" rev-parse HEAD)"
  echo "pr=$(git -C "$dir" rev-parse -q --verify refs/remotes/origin/pr/7 || echo none)"
  # shellcheck source=shared/lib/duty-review.sh
  source "$SHARED/lib/duty-review.sh"
  echo "review-repo=$(_review_remote_repo "$dir" || echo none)"
  # A fork remote is never read by fetch --all while the copy is the source.
  git -C "$dir" remote add fork "https://github.com/bot/app.git"
  ensure_checkout acme/app "$dir"
  echo "forkskip=$(git -C "$dir" config --get remote.fork.skipFetchAll)"
  # Main moves upstream; after a feed, a plain fetch of origin sees it.
  printf 'FEED\n' >"$TMP/checkout.sync"
  while [ -e "$TMP/checkout.sync" ]; do sleep 0.1; done
  git -C "$dir" fetch -q origin
  echo "fetched=$(git -C "$dir" rev-parse origin/main)"
  # The switch off: put back on GitHub.
  HOST_MIRROR=""
  ensure_checkout acme/app "$dir" >/dev/null 2>&1
  echo "off-url=$(git -C "$dir" remote get-url origin)"
  echo "off-push=$(git -C "$dir" config --get remote.origin.pushurl || echo unset)"
  echo "off-refspecs=$(git -C "$dir" config --get-all remote.origin.fetch | paste -sd' ' -)"
  echo "off-pr=$(git -C "$dir" rev-parse -q --verify refs/remotes/origin/pr/7 || echo none)"
  echo "off-forkskip=$(git -C "$dir" config --get remote.fork.skipFetchAll || echo unset)"
  # A box with no replica yet, switch on: no clone, no GitHub read.
  HOST_MIRROR=1
  rm -f "$TMP/gh.calls"
  ensure_checkout other/secret "$DUTY_DIR/work/secret"; echo "unfed-rc=$?"
  echo "unfed-dir=$([ -e "$DUTY_DIR/work/secret" ] && echo made || echo none)"
  echo "unfed-gh=$(if [ -f "$TMP/gh.calls" ]; then wc -l <"$TMP/gh.calls"; else echo 0; fi)"
) >"$TMP/checkout.out" 2>&1 &
co_pid=$!
while [ ! -e "$TMP/checkout.sync" ] && kill -0 "$co_pid" 2>/dev/null; do sleep 0.1; done
commit f.txt four
git -C "$W" push -q "$GH/acme/app.git" main
within 120 mirror_sync acme/app 2>/dev/null
within 120 mirror_feed b1 acme/app >/dev/null 2>&1
rm -f "$TMP/checkout.sync"
wait "$co_pid"
co() { sed -n "s/^$1=//p" "$TMP/checkout.out"; }
t checkout-cloned 0 "$(co rc)"
t checkout-origin-config-is-github "https://github.com/acme/app.git" "$(co url)"
t checkout-fetches-replica "$(replica b1 acme/app)" "$(co fetch)"
t checkout-pushes-github "https://github.com/acme/app" "$(co push)"
t checkout-at-copy-main "$(git -C "$COPY" rev-parse refs/heads/main~1)" "$(co head)"
t checkout-review-reads-repo acme/app "$(co review-repo)"
t checkout-pr-head-readable "$(git -C "$W" rev-parse force)" "$(co pr)"
t checkout-fork-skipped-by-fetch-all true "$(co forkskip)"
t checkout-fetch-sees-fed-main "$(git -C "$W" rev-parse main)" "$(co fetched)"
t checkout-off-origin-github "https://github.com/acme/app.git" "$(co off-url)"
t checkout-off-no-pushurl unset "$(co off-push)"
t checkout-off-no-pr-refspec "+refs/heads/*:refs/remotes/origin/*" "$(co off-refspecs)"
t checkout-off-pr-refs-gone none "$(co off-pr)"
t checkout-off-fork-fetched-again unset "$(co off-forkskip)"
t checkout-unfed-refuses 1 "$(co unfed-rc)"
t checkout-unfed-no-clone none "$(co unfed-dir)"
t checkout-unfed-no-github 0 "$(co unfed-gh)"
t checkout-unfed-said yes "$(grep -q 'waiting for the host' "$TMP/checkout.log" && echo yes || echo no)"

# 9b. Upkeep: the copy repacked by its sync, the replica by its feed.
MIRROR_GC_S=0
within 120 mirror_sync acme/app 2>/dev/null
t gc-copy-packed "count: 0 packs: 1" "$(git -C "$COPY" count-objects -v | awk '$1 == "count:" || $1 == "packs:"' | paste -sd' ' -)"
MIRROR_GC_S=86400
t gc-replica-packs-before yes "$(n="$(find "$(replica b1 acme/app)/objects/pack" -name '*.pack' | wc -l)"; [ "$n" -gt 1 ] && echo yes || echo "no: $n")"
commit g.txt five
git -C "$W" push -q "$GH/acme/app.git" main
within 120 mirror_sync acme/app 2>/dev/null
CREW_MIRROR_PACKS_MAX=1 within 120 mirror_feed b1 acme/app >/dev/null 2>&1
t gc-replica-repacked 1 "$(find "$(replica b1 acme/app)/objects/pack" -name '*.pack' | wc -l)"
t gc-replica-still-equal "$(refs_of "$COPY")" "$(refs_of "$(replica b1 acme/app)")"

# A feed holds the copy's lock SHARED from its refs through its last send:
# a fetch (exclusive) holds it off; another reader does not; and a fetch
# waits for a feed whose send is slow.
flock -x "$COPY.lock" sleep 2 &
holder=$!
sleep 0.3
start="$(date +%s%N)"
within 60 mirror_feed b1 acme/app >/dev/null 2>&1
t lock-feed-waits-for-fetch yes "$([ $(( ($(date +%s%N) - start) / 1000000 )) -ge 1200 ] && echo yes || echo no)"
wait "$holder"
flock -s "$COPY.lock" sleep 2 &
holder=$!
sleep 0.3
start="$(date +%s%N)"
within 60 mirror_feed b1 acme/app >/dev/null 2>&1
t lock-feeds-share yes "$([ $(( ($(date +%s%N) - start) / 1000000 )) -lt 1200 ] && echo yes || echo no)"
wait "$holder"
cat >"$STUB_BOXES/s1.recv" <<S1
#!/usr/bin/env bash
[ "\${1:-}" != --tips ] || exit 0
cat >/dev/null; sleep 2; exec "$SHARED/bin/crew-mirror-recv.sh" --tips acme/app >/dev/null
S1
chmod +x "$STUB_BOXES/s1.recv"
within 60 mirror_feed s1 acme/app >/dev/null 2>&1 &
feeder=$!
sleep 0.5
start="$(date +%s%N)"
( flock -x -w 30 9 && : ) 9>"$COPY.lock"
t r2-lock-held-through-send yes "$([ $(( ($(date +%s%N) - start) / 1000000 )) -ge 1000 ] && echo yes || echo no)"
wait "$feeder"
rm -f "$STUB_BOXES/s1.recv"; rm -rf "$COPY.seeds-sent/s1"

# Round 2: only plain tips lines reach the copy's git, and only so many.
sha="$(git -C "$COPY" rev-parse main)"
t r2-tips-keeps-plain "$sha refs/heads/main
HEAD refs/heads/main" "$(printf '%s refs/heads/main\nHEAD refs/heads/main\n' "$sha" | mirror_tips_clean)"
t r2-tips-drops-revisions "" "$(printf ':/one refs/heads/x\nmain~3 refs/heads/y\n%s@{1} refs/heads/z\n%s refs/remotes/x\n%s refs/heads/a b\nHEAD main\n' "$sha" "$sha" "$sha" | mirror_tips_clean)"
t r2-tips-sha256 "$(printf '%064d' 0) refs/tags/v" "$(printf '%064d refs/tags/v\n' 0 | mirror_tips_clean)"
t r2-tips-line-cap 1 "$(MIRROR_TIPS_LINES=5; seq 1 6 | sed "s/.*/$sha refs\/heads\/b&/" | mirror_tips_clean >/dev/null 2>&1; echo $?)"
cat >"$STUB_BOXES/r1.recv" <<R1
#!/usr/bin/env bash
if [ "\${1:-}" = --tips ]; then
  echo "$(git -C "$COPY" rev-parse main~1) refs/heads/main"
  for i in \$(seq 1 20); do echo ":/zz\$i refs/heads/x\$i"; done
  exit 0
fi
cat >/dev/null
R1
chmod +x "$STUB_BOXES/r1.recv"
mkdir -p "$TMP/gitlog"
cat >"$TMP/gitlog/git" <<GW
#!/usr/bin/env bash
[ "\${3:-}" != cat-file ] || tee -a "$TMP/gitlog/cat-file.in" | exec "$(command -v git)" "\$@"
[ "\${3:-}" = cat-file ] || exec "$(command -v git)" "\$@"
GW
chmod +x "$TMP/gitlog/git"
: >"$TMP/gitlog/cat-file.in"
# shellcheck disable=SC2031 # this PATH is meant for the one feed
PATH="$TMP/gitlog:$PATH" within 60 mirror_feed r1 acme/app >/dev/null 2>&1
t r2-regex-feed-read-the-tips yes "$([ -s "$TMP/gitlog/cat-file.in" ] && echo yes || echo no)"
t r2-regex-tips-never-reach-git 0 "$(awk '/:\// {n++} END {print n + 0}' "$TMP/gitlog/cat-file.in")"
MIRROR_TIPS_LINES=10
out="$(within 60 mirror_feed r1 acme/app 2>&1)"; rc=$?
t r2-too-many-tips-refused 1 "$rc"
t r2-too-many-tips-said yes "$(grep -q 'more than 10; not read' <<<"$out" && echo yes || echo "no: $out")"
MIRROR_TIPS_LINES=10000
rm -f "$STUB_BOXES/r1.recv"; rm -rf "$COPY.backoff/r1" "$COPY.seeds-sent/r1"

# Round 2: a box that always says it has nothing gets at most two seeds in
# six hours, then a warning and a wait — never the whole repository a tick.
cat >"$STUB_BOXES/e1.recv" <<E1
#!/usr/bin/env bash
[ "\${1:-}" = --tips ] && exit 0
n=\$(cat | wc -c); echo "\$n" >>"$STUB_BOXES/e1.got"; exit 0
E1
chmod +x "$STUB_BOXES/e1.recv"
for i in 1 2 3; do within 60 mirror_feed e1 acme/app >"$TMP/e1.$i" 2>&1; done
t r2-empty-box-seeds-at-most-two 2 "$(wc -l <"$COPY.seeds-sent/e1")"
t r2-empty-box-warned yes "$(grep -q 'WARNING e1: asked for a whole seed of acme/app 2 times' "$TMP/e1.3" && echo yes || echo "no: $(cat "$TMP/e1.3")")"
t r2-empty-box-backs-off yes "$([ "$(mirror_backoff_left "$COPY" e1)" -gt 0 ] && echo yes || echo no)"
rm -f "$STUB_BOXES/e1.recv"

# Round 2: a new seed replaces bundle and refs together.
old="$(readlink -f "$COPY.seed")"
MIRROR_SEED_MAX_S=0 mirror_seed acme/app "$COPY"
new="$(readlink -f "$COPY.seed")"
t r2-seed-swapped-whole yes "$([ "$old" != "$new" ] && [ -s "$new/bundle" ] && [ -s "$new/refs" ] && echo yes || echo no)"
t r2-seed-old-dir-gone absent "$([ -e "$old" ] && echo present || echo absent)"
t r2-seed-refs-match-bundle yes "$(git bundle list-heads "$new/bundle" | awk '$2 ~ /^refs\//' | sort | cmp -s - <(awk '$1 != "HEAD"' "$new/refs" | sort) && echo yes || echo no)"

# 9c. A hostile box (#1027 review, finding 6): one that hangs, one that
# prints without end, one that always says objects are missing. Each costs
# the host a deadline at most, and the last no fresh bundle and no retry
# until its wait is over.
printf '#!/usr/bin/env bash\nexec sleep 317\n' >"$STUB_BOXES/h1.recv"
printf '#!/usr/bin/env bash\nexec yes tips\n' >"$STUB_BOXES/h2.recv"
cat >"$STUB_BOXES/h3.recv" <<H3
#!/usr/bin/env bash
cat >"\$HOME/got.\$(date +%s%N)"
[ "\${1:-}" != --tips ] || { echo "$(git -C "$COPY" rev-parse main~2) refs/heads/main"; exit 0; }
exit 3
H3
chmod +x "$STUB_BOXES"/h?.recv
MIRROR_EXEC_S=2
start="$(date +%s)"
out="$(within 120 mirror_feed h1 acme/app 2>&1)"; rc=$?
t hostile-hang-fails 1 "$rc"
t hostile-hang-bounded yes "$([ $(( $(date +%s) - start )) -lt 15 ] && echo yes || echo no)"
t hostile-hang-said yes "$(grep -q 'did not answer within 2s' <<<"$out" && echo yes || echo "no: $out")"
# shellcheck disable=SC2009 # one exact command line, never a pattern that matches itself
t hostile-hang-left-nothing 0 "$(ps -eo args | grep -cx 'sleep 317')"
start="$(date +%s)"
out="$(within 120 mirror_feed h2 acme/app 2>&1)"; rc=$?
t hostile-endless-fails 1 "$rc"
t hostile-endless-bounded yes "$([ $(( $(date +%s) - start )) -lt 15 ] && echo yes || echo no)"
t hostile-endless-said yes "$(grep -q 'printed more than' <<<"$out" && echo yes || echo "no: $out")"
seed_at="$(stat -c %Y "$COPY.seed/bundle")"
: >"$STUB_BOXES/exec.log"
out="$(within 120 mirror_feed h3 acme/app 2>&1)"; rc=$?
t hostile-exit3-fails 1 "$rc"
t hostile-exit3-tips-delta-seed 3 "$(execs h3)"
t hostile-exit3-seed-not-rebuilt "$seed_at" "$(stat -c %Y "$COPY.seed/bundle")"
last="$(find "$STUB_BOXES/h3" -maxdepth 1 -name 'got.*' | sort | tail -n1)"
t hostile-exit3-sent-the-cached-seed same "$(tail -c "$(stat -c %s "$COPY.seed/bundle")" "$last" | cmp -s - "$COPY.seed/bundle" && echo same || echo differs)"
out="$(within 120 mirror_feed h3 acme/app 2>&1)"; rc=$?
t hostile-backoff-skips 3 "$(execs h3)"
t hostile-backoff-said yes "$(grep -q 'waits [0-9]*s more' <<<"$out" && echo yes || echo "no: $out")"
read -r _ wait <"$COPY.backoff/h3"
t hostile-backoff-first "$MIRROR_BACKOFF_S" "$wait"
printf '1 %s\n' "$wait" >"$COPY.backoff/h3"
within 120 mirror_feed h3 acme/app >/dev/null 2>&1
read -r _ wait <"$COPY.backoff/h3"
t hostile-backoff-doubles "$((MIRROR_BACKOFF_S * 2))" "$wait"
MIRROR_EXEC_S=300
rm -f "$STUB_BOXES"/h?.recv

# The fleet is named, never guessed: no `default` copy.
t fleet-default-refused 2 "$(FLEET_ID=default; mirror_path acme/app >/dev/null 2>&1; echo $?)"
t fleet-unset-refused 2 "$(unset FLEET_ID; mirror_path acme/app >/dev/null 2>&1; echo $?)"
# shellcheck disable=SC2317 # fleet_dirs is called by mirror_fleet
t r2-fleet-default-dir-refused 2 "$(fleet_dirs() { printf 'default\t%s\n' "$CONFIG_DIR"; }; mirror_path acme/app >/dev/null 2>&1; echo $?)"
# shellcheck disable=SC2317 # fleet_dirs is called by mirror_fleet
t r2-fleet-named-dir-used "$HOST_STATE_DIR/mirrors/named/acme/app.git" "$(fleet_dirs() { printf 'other\t/x\nnamed\t%s\n' "$CONFIG_DIR"; }; mirror_path acme/app)"
t fleet-default-no-dir absent "$([ -e "$HOST_STATE_DIR/mirrors/default" ] && echo present || echo absent)"

# 10. The tick's pass: every running member, once; a stopped one untouched.
touch "$STUB_BOXES/b2.down"
MIRROR_FED=()
: >"$STUB_BOXES/exec.log"
mirror_pass 0 >"$TMP/pass.out" 2>&1
t pass-feeds-running 1 "$(execs b1)"
t pass-skips-stopped 0 "$(execs b2)"
rm -f "$STUB_BOXES/b2.down"
mirror_feed_member b2 >/dev/null 2>&1
t wake-feeds-member "$(refs_of "$COPY")" "$(refs_of "$(replica b2 acme/app)")"
before="$(execs b2)"
mirror_feed_member b2 >/dev/null 2>&1
t wake-feeds-once 0 "$(( $(execs b2) - before ))"
sed -i '/^HOST_MIRROR=/d' "$CONFIG_DIR/fleet.conf"
MIRROR_FED=()
: >"$STUB_BOXES/exec.log"
mirror_pass 0 >/dev/null 2>&1
mirror_feed_member b1 >/dev/null 2>&1
t switch-off-again-feeds-nothing 0 "$(execs b1)"
t switch-off-removes-copies absent "$([ -e "$HOST_STATE_DIR/mirrors/fleet-a" ] && echo present || echo absent)"

# 11. The CLI's doors to it: sourced, every wake feeds, every tick passes, a verb.
CLI="$ROOT/cli/crew"
body_of() { awk -v f="$1() {" 'index($0, f) == 1 {on=1} on {print} on && /^}/ {exit}' "$CLI"; }
t cli-sources-mirror 1 "$(grep -c '^source "$CREW_ROOT/shared/lib/host/mirror.sh"$' "$CLI")"
t cli-wake-feeds 1 "$(body_of tick_restage | grep -c 'mirror_feed_member "$name" >/dev/null 2>"$feed_err"')"
t cli-tick-passes 1 "$(body_of tick_run | grep -c '^  mirror_pass "$dry"$')"
t cli-fleet-rm-forgets 1 "$(body_of fleet_rm_run | grep -c '^  mirror_forget "$1"$')"
t cli-verb-row 1 "$(grep -c '^  "mirror^.*^cmd_mirror"$' "$CLI")"
out="$(CREW_CONFIG_DIR="$CONFIG_DIR" bash "$CLI" help mirror 2>&1)"
t cli-help-mirror yes "$(grep -q 'crew mirror \[status\] | sync | feed <box>' <<<"$out" && echo yes || echo "no: $out")"

suite_finish
