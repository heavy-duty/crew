# shellcheck shell=bash
# shared/lib/host/mirror.sh — the host copy of each fleet's repository, and
# the read channel that feeds it to the members (#1024 PR 1).
#
# Sourced by cli/crew. Host-side only.
#
# THE SWITCH, per fleet and off by default: the fleet's fleet.conf
#
#     HOST_MIRROR=1
#
# Unset, nothing here runs and members read GitHub as they always have. Set:
#
#   - the HOST keeps one copy of each of the fleet's repositories, fetched
#     with the host's own credential (the engine's App, #864, or gh's own
#     login on a host with no App) — never a member's;
#   - every member box of the fleet holds a REPLICA of it, fed by the host
#     over the one door into a box (box_in), and its checkouts fetch from that
#     replica (shared/lib/common/checkout.sh) — a box reads no GitHub for git;
#   - the box's `gh` reads go to the engine instead (shared/bin/crew-gh.sh,
#     fleet-floor/server/floor/ghread.py). The box's own token stays until
#     #1024's third PR, but no read the shim maps to an operation uses it.
#
# WHERE: $HOST_STATE_DIR/mirrors/<fleet>/<owner>/<name>.git, a bare repo
# holding the upstream's branches, tags and pull request heads (MIRROR_REFSPECS).
# One directory per fleet, keyed by the fleet id, even when two fleets name
# one repository: the feeder for a fleet opens only its own directory, and
# only for a repository the fleet's own definition names (FLEET_REPO, #1014,
# else repos.txt). Nothing a box says chooses either.
#
# THE CHANNEL (a git daemon on the host bridge cannot be reached: box's host
# stack drops instance → host traffic). Two execs per feed, both host-run:
#   1. `crew-mirror-recv.sh --tips <repo>` — the replica's refs;
#   2. when they differ from the copy's: a manifest of every ref and a bundle
#      of only the objects the replica lacks, into `crew-mirror-recv.sh
#      <repo>`, which verifies, unbundles and sets the refs to the manifest.
# A box that has nothing yet is sent the copy's SEED first (a whole bundle,
# cached beside the copy and rebuilt daily), then the delta since the seed.
# Nothing flows back: the box's stdout is the only thing the host reads, and
# it only ever reads ref names and ids from it.
#
# WHEN: every wake (tick_restage, beside the fleet definition) and every host
# tick for every running member (mirror_pass); a copy older than
# MIRROR_FRESH_S is fetched before it feeds.
#
# A BOX IS NOT TRUSTED to answer well: every exec into it runs under a
# deadline (MIRROR_EXEC_S) and the host reads at most MIRROR_TIPS_MAX bytes
# of what it prints (mirror_box_in), and of that only plain `<sha> <ref>`
# lines, at most MIRROR_TIPS_LINES, ever reach git (mirror_tips_clean); each
# git a feed runs has a deadline too. A box that refuses a delta for missing
# objects (3) is sent the cached seed, never a fresh whole bundle, and no box
# is sent more than MIRROR_SEEDS_MAX seeds in 6 h; a feed that fails waits
# (MIRROR_BACKOFF_S, doubling to an hour) before the next try, so no box
# makes the host bundle or send without end.
# The copy is repacked daily (mirror_sync); a feed holds its lock shared from
# reading the copy's refs through its last send, and a fetch waits for it. The copies of a fleet go with `fleet rm`, and
# when its switch goes off (mirror_pass).

MIRROR_REFSPECS=('+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' '+refs/pull/*/head:refs/pull/*/head')
MIRROR_FRESH_S="${CREW_MIRROR_FRESH_S:-60}"
MIRROR_SEED_MAX_S="${CREW_MIRROR_SEED_MAX_S:-86400}"
# The fetch's upstream. A suite points it at a local directory of bare repos.
MIRROR_GITHUB="${CREW_MIRROR_GITHUB:-https://github.com}"
MIRROR_EXEC_S="${CREW_MIRROR_EXEC_S:-300}"
MIRROR_TIPS_MAX="${CREW_MIRROR_TIPS_MAX:-4194304}"
MIRROR_BACKOFF_S="${CREW_MIRROR_BACKOFF_S:-60}"
MIRROR_BACKOFF_MAX_S=3600
MIRROR_TIPS_LINES="${CREW_MIRROR_TIPS_LINES:-10000}"
MIRROR_SEEDS_MAX=2
MIRROR_SEEDS_WINDOW_S=21600
MIRROR_GC_S=86400
declare -gA MIRROR_FED=()

mirror_conf() { # KEY — the last assignment wins, fleet.conf after the defaults
  { sed -n "s/^$1=//p" "$CREW_ROOT/shared/conf/fleet.defaults.conf" 2>/dev/null
    [ ! -f "$CONFIG_DIR/fleet.conf" ] || sed -n "s/^$1=//p" "$CONFIG_DIR/fleet.conf"
  } | tail -1 | tr -d "\"'\r"
}

mirror_enabled() { [ "$(mirror_conf HOST_MIRROR)" = 1 ]; }

mirror_repo_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$ ]] && [[ "$1" != *..* ]]; }

# mirror_repos — the fleet's repositories: FLEET_REPO once #1014 sets it, the
# fleet's repos.txt until then. Only names of the OWNER/NAME shape.
mirror_repos() {
  local one r
  one="$(mirror_conf FLEET_REPO)"
  if [ -n "$one" ]; then
    mirror_repo_ok "$one" && printf '%s\n' "$one"
    return 0
  fi
  awk '{ sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") } $0 != "" && $0 !~ /^#/ { print $1 }' \
    "$CONFIG_DIR/repos.txt" 2>/dev/null | while IFS= read -r r; do
      mirror_repo_ok "$r" && printf '%s\n' "$r"
    done | awk '!seen[$0]++'
}

mirror_fleet() { # the fleet this definition is: one of the host's fleets, or FLEET_ID — never a guess
  local id dir
  if declare -F fleet_dirs >/dev/null; then
    while IFS=$'\t' read -r id dir; do
      [ "$dir" != "$CONFIG_DIR" ] || break
      id=""
    done < <(fleet_dirs 2>/dev/null)
  fi
  [ -n "${id:-}" ] || id="${FLEET_ID:-}"
  if [ "$id" = default ]; then
    echo "mirror: no host copy is kept for a fleet named 'default'; name the fleet" >&2
    return 1
  fi
  if [ -z "$id" ]; then
    echo "mirror: this configuration is none of the host's fleets; the host copy is kept per fleet (crew --fleet <id>)" >&2
    return 1
  fi
  printf '%s\n' "$id"
}

# mirror_path REPO — this fleet's copy of REPO; refused for a repository the
# fleet does not name, so no caller can open another fleet's.
mirror_path() {
  local repo="$1" fleet
  mirror_repo_ok "$repo" || { echo "mirror: '$repo' is not OWNER/NAME" >&2; return 2; }
  grep -qixF -- "$repo" <<<"$(mirror_repos)" \
    || { echo "mirror: $repo is not a repository of this fleet" >&2; return 2; }
  fleet="$(mirror_fleet)" || return 2
  [[ "$fleet" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]] || { echo "mirror: '$fleet' is not a fleet id" >&2; return 2; }
  printf '%s/mirrors/%s/%s.git\n' "$HOST_STATE_DIR" "$fleet" "$repo"
}

# mirror_git_auth REPO — sets MIRROR_AUTH (git -c words) and MIRROR_TOKEN
# (for the child's environment only) for fetching REPO as the host. The token
# reaches git through a credential helper that reads it from the environment:
# never argv, never the copy's config, never a file.
MIRROR_AUTH=() MIRROR_TOKEN=""
mirror_git_auth() {
  local owner="${1%%/*}"
  MIRROR_AUTH=(-c credential.helper=) MIRROR_TOKEN=""
  if declare -F engine_token >/dev/null; then
    engine_token "$owner" || { echo "mirror: ${ENGINE_LAST_ERROR:-the engine cannot read $owner}" >&2; return 1; }
    MIRROR_TOKEN="$ENGINE_TOKEN"
  fi
  if [ -z "$MIRROR_TOKEN" ] || [ "$MIRROR_TOKEN" = - ]; then
    # No App: the host's own gh login, as the engine's board reads use it.
    MIRROR_TOKEN=""
    MIRROR_AUTH+=(-c 'credential.helper=!gh auth git-credential')
  else
    # shellcheck disable=SC2016  # the helper expands it, in git's child
    MIRROR_AUTH+=(-c 'credential.helper=!f() { test "$1" = get || exit 0; echo username=x-access-token; echo "password=$CREW_MIRROR_TOKEN"; }; f')
  fi
}

# mirror_sync REPO — fetch this fleet's copy of REPO from upstream, as the
# host; made on first use. One fetch at a time per copy.
mirror_sync() {
  local repo="$1" m url head rc=0 at
  m="$(mirror_path "$repo")" || return 2
  url="$MIRROR_GITHUB/$repo.git"
  mkdir -p "$(dirname "$m")" || return 1
  (
    flock -w 300 9 || { echo "mirror: $repo: another fetch holds the copy" >&2; exit 1; }
    if [ ! -f "$m/HEAD" ]; then
      git init -q --bare "$m" || exit 1
      git -C "$m" config core.logAllRefUpdates false
    fi
    mirror_git_auth "$repo" || exit 1
    CREW_MIRROR_TOKEN="$MIRROR_TOKEN" GIT_TERMINAL_PROMPT=0 \
      git -C "$m" "${MIRROR_AUTH[@]}" fetch --quiet --prune --no-auto-gc "$url" "${MIRROR_REFSPECS[@]}" \
      || { echo "mirror: $repo: the fetch from upstream failed" >&2; exit 1; }
    # The default branch, from upstream, when the copy's HEAD names nothing.
    if ! git -C "$m" rev-parse -q --verify HEAD >/dev/null; then
      head="$(CREW_MIRROR_TOKEN="$MIRROR_TOKEN" GIT_TERMINAL_PROMPT=0 \
        git -C "$m" "${MIRROR_AUTH[@]}" ls-remote --symref "$url" HEAD 2>/dev/null | awk '$1 == "ref:" {print $2; exit}')"
      [ -z "$head" ] || git -C "$m" symbolic-ref HEAD "$head"
    fi
    date +%s >"$m.synced"
    # Each fetch leaves a pack; a day's worth go into one.
    at="$(stat -c %Y "$m.gc" 2>/dev/null)"
    if ! [[ "$at" =~ ^[0-9]+$ ]] || [ $(( $(date +%s) - at )) -ge "$MIRROR_GC_S" ]; then
      git -C "$m" gc --quiet --prune=now 2>/dev/null && touch "$m.gc"
    fi
  ) 9>"$m.lock" || rc=$?
  return "$rc"
}

# mirror_fresh REPO — fetch unless the copy was fetched in the last MIRROR_FRESH_S.
mirror_fresh() {
  local m at
  m="$(mirror_path "$1")" || return 2
  at="$(cat "$m.synced" 2>/dev/null)"
  if [[ "$at" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - at )) -lt "$MIRROR_FRESH_S" ] && [ -f "$m/HEAD" ]; then return 0; fi
  mirror_sync "$1"
}

mirror_manifest() { # COPY — every ref the copy holds, `<sha> <ref>`, then `HEAD <ref>`
  git -C "$1" for-each-ref --format='%(objectname) %(refname)' refs/heads refs/tags refs/pull
  printf 'HEAD %s\n' "$(git -C "$1" symbolic-ref -q HEAD || echo -)"
}

# mirror_send BOX REPO MANIFEST BUNDLE — one feed into BOX's replica. BUNDLE
# may be empty (refs moved onto objects the replica holds, or only deleted).
# rc 3 is the receiver's "objects missing".
# mirror_box_in BOX ARGS… — box_in under MIRROR_EXEC_S, its stdout cut at
# MIRROR_TIPS_MAX (past it: 1) and its stderr at 4 KiB.
mirror_box_in() {
  local out rc=0 LC_ALL=C
  # The `.` keeps a last newline that $( ) would strip, so the size is the bytes read.
  # shellcheck disable=SC2317 # box() is called by box_in
  out="$( (box() { timeout -k 5 "$MIRROR_EXEC_S" box "$@"; }; box_in "$@") 2> >(head -c 4096 >&2) \
          | head -c "$((MIRROR_TIPS_MAX + 1))"; r="${PIPESTATUS[0]}"; printf .; exit "$r")" || rc=$?
  out="${out%.}"
  if [ "${#out}" -gt "$MIRROR_TIPS_MAX" ]; then
    echo "mirror: $1 printed more than $MIRROR_TIPS_MAX bytes; not read" >&2
    return 1
  fi
  [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ] || echo "mirror: $1 did not answer within ${MIRROR_EXEC_S}s" >&2
  [ -z "$out" ] || printf '%s' "$out"
  return "$rc"
}

mirror_send() {
  local box="$1" repo="$2" manifest="$3" bundle="$4" refs head bytes=0
  refs="$(awk 'NF == 2 && $1 != "HEAD"' <<<"$manifest")"
  head="$(awk '$1 == "HEAD" {print $2}' <<<"$manifest")"
  [ -z "$bundle" ] || bytes="$(stat -c %s "$bundle")"
  {
    printf 'CREW-MIRROR 1 %s %s %s\n' "$(grep -c . <<<"$refs" || true)" "$bytes" "${head:--}"
    [ -z "$refs" ] || printf '%s\n' "$refs"
    [ -z "$bundle" ] || cat -- "$bundle"
  } | mirror_box_in "$box" -- bash -lc "exec \"\${DUTY_DIR:-\$HOME/duty}/bin/crew-mirror-recv.sh\" $(printf '%q' "$repo")"
}

# THE SEED: $m.seed is a link to a directory of seeds.d holding `bundle` and
# `refs` together; a new seed is written whole into a new directory and the
# link renamed onto it, so no reader ever pairs one seed's refs with another's
# bundle. A reader resolves the link once and holds $m.seed.lock shared while
# it reads; the builder holds it exclusive while it swaps and drops the old.
mirror_seed_dir() { readlink -f -- "$1.seed" 2>/dev/null; }
mirror_seed() {
  local repo="$1" m="$2" d at
  d="$(mirror_seed_dir "$m")"
  at="$(stat -c %Y "$d/refs" 2>/dev/null)"
  if [ -n "$d" ] && [[ "$at" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - at )) -lt "$MIRROR_SEED_MAX_S" ] && [ -s "$d/refs" ]; then
    return 0
  fi
  (
    flock -w 300 8 || exit 1
    flock -s -w 300 9 || exit 1
    mkdir -p "$m.seeds.d" || exit 1
    new="$(mktemp -d "$m.seeds.d/seed.XXXXXX")" || exit 1
    mirror_manifest "$m" >"$new/refs" || { rm -rf "$new"; exit 1; }
    if grep -q '^[0-9a-f]' "$new/refs"; then
      timeout -k 5 "$MIRROR_EXEC_S" git -C "$m" bundle create -q "$new/bundle" --all 2>/dev/null || { rm -rf "$new"; exit 1; }
    else
      : >"$new/bundle"
    fi
    if ! { ln -sfn "$new" "$m.seed.new" && mv -T "$m.seed.new" "$m.seed"; }; then
      rm -rf "$new" "$m.seed.new"; exit 1
    fi
    find "$m.seeds.d" -mindepth 1 -maxdepth 1 ! -path "$new" -exec rm -rf {} + 2>/dev/null
    exit 0
  ) 8>"$m.seed.lock" 9>"$m.lock"
}

# mirror_tips_clean — stdin: what a box said its replica holds; stdout: only
# `<sha> refs/(heads|tags|pull)/…` and `HEAD refs/heads/…` lines. Anything
# else (`:/regex`, `HEAD~9999`, `@{…}`) would make the copy's git walk or
# resolve it, so it never reaches git. More than MIRROR_TIPS_LINES lines: 1.
mirror_tips_clean() {
  local raw n
  raw="$(cat)"
  n="$(grep -c . <<<"$raw" || true)"
  if [ "$n" -gt "$MIRROR_TIPS_LINES" ]; then
    echo "mirror: the replica named $n refs, more than $MIRROR_TIPS_LINES; not read" >&2
    return 1
  fi
  grep -E '^([0-9a-f]{40}([0-9a-f]{24})? refs/(heads|tags|pull)/[!-~]+|HEAD refs/heads/[!-~]+)$' <<<"$raw" || true
}

# _mirror_delta M TIPS WANT DIR — DIR/delta.bundle of what WANT's moved refs
# need beyond what TIPS' ids the copy holds (none when nothing new is
# needed). The caller holds the copy's lock shared; each git under a deadline.
_mirror_delta() {
  local m="$1" tips="$2" want="$3" dir="$4" changed have
  rm -f "$dir/delta.bundle"
  printf '%s\n' "$tips" >"$dir/tips"
  changed="$(awk 'NR == FNR { if ($1 != "HEAD") had[$2] = $1; next }
                  $1 != "HEAD" && had[$2] != $1 { print $2 }' "$dir/tips" - <<<"$want")"
  have="$(awk 'NF == 2 && $1 != "HEAD" {print $1}' <<<"$tips" | sort -u \
    | timeout -k 5 "$MIRROR_EXEC_S" git -C "$m" cat-file --batch-check='%(objectname)' 2>/dev/null \
    | awk 'NF == 1 {print "^" $1}')"
  [ -n "$changed" ] || return 0
  { printf '%s\n' "$changed"; [ -z "$have" ] || printf '%s\n' "$have"; } \
    | timeout -k 5 "$MIRROR_EXEC_S" git -C "$m" bundle create -q "$dir/delta.bundle" --stdin 2>/dev/null \
    || rm -f "$dir/delta.bundle"
  return 0
}

# The wait before BOX is fed REPO again, after a feed that failed.
_mirror_backoff_file() { printf '%s.backoff/%s\n' "$1" "$2"; }
mirror_backoff_left() { # M BOX — seconds still to wait (0: feed)
  local f until
  f="$(_mirror_backoff_file "$1" "$2")"
  read -r until _ 2>/dev/null <"$f" || { echo 0; return; }
  [[ "$until" =~ ^[0-9]+$ ]] || { echo 0; return; }
  echo $(( until > $(date +%s) ? until - $(date +%s) : 0 ))
}
_mirror_backoff_set() { # M BOX
  local f wait
  f="$(_mirror_backoff_file "$1" "$2")"
  read -r _ wait 2>/dev/null <"$f" || wait=0
  [[ "$wait" =~ ^[0-9]+$ ]] && [ "$wait" -gt 0 ] && wait=$((wait * 2)) || wait="$MIRROR_BACKOFF_S"
  [ "$wait" -le "$MIRROR_BACKOFF_MAX_S" ] || wait="$MIRROR_BACKOFF_MAX_S"
  mkdir -p "$(dirname "$f")" && printf '%s %s\n' "$(( $(date +%s) + wait ))" "$wait" >"$f"
}

mirror_feed() {
  local box="$1" repo="$2" m tips left
  m="$(mirror_path "$repo")" || return 2
  [[ "$box" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$ ]] || { echo "mirror: '$box' is not a box name" >&2; return 2; }
  left="$(mirror_backoff_left "$m" "$box")"
  if [ "$left" -gt 0 ]; then
    echo "mirror: $box: $repo waits ${left}s more after a failed feed" >&2
    return 1
  fi
  mirror_fresh "$repo" || return 1
  if ! tips="$(mirror_box_in "$box" -- bash -lc "exec \"\${DUTY_DIR:-\$HOME/duty}/bin/crew-mirror-recv.sh\" --tips $(printf '%q' "$repo")" </dev/null)" \
     || ! tips="$(mirror_tips_clean <<<"$tips")"; then
    echo "mirror: $box: its replica of $repo could not be read" >&2
    _mirror_backoff_set "$m" "$box"
    return 1
  fi
  # From the copy's refs through the last send, one shared lock: a fetch
  # waits, and what is sent is what was compared.
  (
    flock -s -w 300 7 || { echo "mirror: $repo: the copy is held by a fetch" >&2; exit 1; }
    _mirror_feed_locked "$box" "$repo" "$m" "$tips"
  ) 7>"$m.lock"
}

_mirror_feed_locked() {
  local box="$1" repo="$2" m="$3" tips="$4" want tmp rc=0 bytes=0 seeded="" sb
  tmp="$(mktemp -d)" || return 1
  if ! grep -q '^[0-9a-f]' <<<"$tips"; then
    # Nothing there yet: the seed first, then the delta since it.
    _mirror_seed_send "$box" "$repo" "$m" "$tmp" || rc=$?
    [ "$rc" -eq 0 ] || { rm -rf "$tmp"; _mirror_backoff_set "$m" "$box"; return 1; }
    if [ -s "$tmp/seed.sent" ]; then
      read -r sb <"$tmp/seed.sent"; bytes="$sb"
      seeded=" (seeded, $bytes bytes)"
      tips="$(cat "$tmp/seed.refs")"
    fi
  fi
  want="$(mirror_manifest "$m")" || { rm -rf "$tmp"; return 1; }
  if [ "$(sort <<<"$want")" = "$(sort <<<"$tips")" ]; then
    rm -rf "$tmp"; rm -f "$(_mirror_backoff_file "$m" "$box")"
    echo "mirror: $box: $repo current$seeded"
    return 0
  fi
  _mirror_delta "$m" "$tips" "$want" "$tmp" || { rm -rf "$tmp"; return 1; }
  # No bundle: nothing new to send (deletions, or refs onto objects the box
  # holds). If it does lack one, the receiver says so (3): it is sent the
  # cached seed and the delta since that — never a whole bundle made for it.
  mirror_send "$box" "$repo" "$want" "$( [ -s "$tmp/delta.bundle" ] && echo "$tmp/delta.bundle")" >/dev/null || rc=$?
  [ ! -s "$tmp/delta.bundle" ] || bytes=$((bytes + $(stat -c %s "$tmp/delta.bundle")))
  if [ "$rc" -eq 3 ]; then
    rc=0
    _mirror_seed_send "$box" "$repo" "$m" "$tmp" || rc=$?
    if [ "$rc" -eq 0 ] && [ -s "$tmp/seed.sent" ]; then
      read -r sb <"$tmp/seed.sent"; bytes=$((bytes + sb))
      _mirror_delta "$m" "$(cat "$tmp/seed.refs")" "$want" "$tmp" || rc=1
      [ "$rc" -ne 0 ] || mirror_send "$box" "$repo" "$want" "$( [ -s "$tmp/delta.bundle" ] && echo "$tmp/delta.bundle")" >/dev/null || rc=$?
    fi
  fi
  rm -rf "$tmp"
  if [ "$rc" -ne 0 ]; then
    echo "mirror: $box: the feed of $repo was refused (rc $rc)" >&2
    _mirror_backoff_set "$m" "$box"
    return 1
  fi
  rm -f "$(_mirror_backoff_file "$m" "$box")"
  echo "mirror: $box: $repo fed ($bytes bytes)"
}

# _mirror_seed_send BOX REPO M DIR — the cached seed, as it stands, to BOX:
# DIR/seed.refs gets its refs and DIR/seed.sent its size. At most
# MIRROR_SEEDS_MAX seeds a box in MIRROR_SEEDS_WINDOW_S: a box that keeps
# saying it has nothing is not sent the whole repository every tick.
_mirror_seed_send() {
  local box="$1" repo="$2" m="$3" dir="$4" f now kept n
  f="$m.seeds-sent/$box"
  now="$(date +%s)"
  kept="$(awk -v now="$now" -v w="$MIRROR_SEEDS_WINDOW_S" '$1 ~ /^[0-9]+$/ && now - $1 < w' "$f" 2>/dev/null)"
  n="$(grep -c . <<<"$kept" || true)"
  if [ "$n" -ge "$MIRROR_SEEDS_MAX" ]; then
    echo "mirror: WARNING $box: asked for a whole seed of $repo $n times in $((MIRROR_SEEDS_WINDOW_S / 3600))h; not sent again until that passes" >&2
    return 1
  fi
  mirror_seed "$repo" "$m" || { echo "mirror: $repo: the seed could not be built" >&2; return 1; }
  mkdir -p "$m.seeds-sent" && { [ -z "$kept" ] || printf '%s\n' "$kept"; echo "$now"; } >"$f"
  (
    flock -s -w 300 6 || exit 1
    d="$(mirror_seed_dir "$m")"
    [ -n "$d" ] && [ -f "$d/refs" ] || exit 1
    cp -- "$d/refs" "$dir/seed.refs" || exit 1
    [ -s "$d/bundle" ] || exit 0
    mirror_send "$box" "$repo" "$(cat "$d/refs")" "$d/bundle" >/dev/null \
      || { echo "mirror: $box: the seed of $repo was refused" >&2; exit 1; }
    stat -c %s "$d/bundle" >"$dir/seed.sent"
  ) 6>"$m.seed.lock"
}

# mirror_forget [FLEET] — the fleet's host copies, gone (fleet rm; the switch off).
mirror_forget() {
  local fleet="${1:-}" d
  [ -n "$fleet" ] || fleet="$(mirror_fleet 2>/dev/null)" || return 0
  [[ "$fleet" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]] || return 0
  d="$HOST_STATE_DIR/mirrors/$fleet"
  [ -d "$d" ] || return 0
  rm -rf -- "$d" && echo "mirror: the host copies of fleet $fleet removed ($d)"
}

# mirror_feed_member NAME — every repository of the fleet into NAME's box,
# once per process (a wake and the pass that follows it feed once).
mirror_feed_member() {
  local name="$1" repo rc=0
  mirror_enabled || return 0
  [ -z "${MIRROR_FED[$name]:-}" ] || return 0
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    mirror_feed "$name" "$repo" || rc=1
  done < <(mirror_repos)
  [ "$rc" -ne 0 ] || MIRROR_FED[$name]=1
  return "$rc"
}

# mirror_pass DRY — the host tick's step: fetch each copy, then feed every
# running member that this tick did not feed already.
mirror_pass() {
  local dry="${1:-0}" repo name
  if ! mirror_enabled; then
    [ "$dry" -eq 1 ] || mirror_forget "" | sed 's/^/  /'
    return 0
  fi
  if [ "$dry" -eq 1 ]; then echo "  mirror: would fetch $(mirror_repos | paste -sd' ' -) and feed every running member"; return 0; fi
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    mirror_sync "$repo" 2>&1 | sed 's/^/  /'
  done < <(mirror_repos)
  while read -r name _; do
    [ -n "$name" ] || continue
    [ "$(box_state "$name")" = running ] || continue
    mirror_feed_member "$name" 2>&1 | sed 's/^/  /'
  done < <(read_roster)
  return 0
}

# mirror_status — one line per repository: where the copy is and how old.
mirror_status() {
  local repo m at
  if mirror_enabled; then echo "host mirror: on (HOST_MIRROR=1)"; else echo "host mirror: off (set HOST_MIRROR=1 in fleet.conf to turn it on)"; fi
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    m="$(mirror_path "$repo")" || continue
    at="$(cat "$m.synced" 2>/dev/null)"
    if [[ "$at" =~ ^[0-9]+$ ]]; then
      echo "  $repo: $m, fetched $(( $(date +%s) - at ))s ago, $(git -C "$m" for-each-ref refs/heads refs/tags refs/pull | wc -l) refs"
    else
      echo "  $repo: $m, never fetched"
    fi
  done < <(mirror_repos)
}
