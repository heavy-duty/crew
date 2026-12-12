# common/checkout.sh — ensure_checkout, ensure_main_clone, validate_sha — git working copies
# the engine keeps, and the object ids it accepts.
#
# A module of shared/lib/common.sh, which is the entry point: nothing sources
# this file directly.
#
# shellcheck shell=bash

# ensure_checkout REPO DIR — clone if missing, fetch if present, and
# fast-forward a CLEAN parked default branch so sessions read current
# doctrine (a frozen clone serves last month's AGENTS.md forever). Never
# force-updates: a dirty or diverged tree gets a warning, not a reset — a
# session owns its own git state.
_checkout_state_file() { # $1=dir — stable per checkout, without path bytes in the filename
  local key
  key="$(printf '%s' "$1" | cksum | awk '{print $1 "-" $2}')"
  printf '%s/.checkout-warning.%s' "$DUTY_DIR" "$key"
}

_checkout_head_age() { # $1=dir — age of the doctrine commit the clone serves
  local committed now age
  committed="$(git -C "$1" log -1 --format=%ct HEAD 2>/dev/null)" || {
    printf 'unknown'
    return 0
  }
  now="$(date +%s)"
  case "$committed:$now" in
    :*) printf 'unknown'; return 0 ;;
    *[!0-9:]*) printf 'unknown'; return 0 ;;
  esac
  age=$((now - committed))
  [ "$age" -ge 0 ] || age=0
  printf '%ss' "$age"
}

_checkout_engine_id() {
  cat /proc/sys/kernel/random/boot_id 2>/dev/null || printf 'unknown'
}

_checkout_report() { # $1=state-file $2=condition-id $3=message
  local state="$1" condition="$2" message="$3" engine
  engine="$(_checkout_engine_id)"
  condition="$engine:$condition"
  [ "$condition" = "$(cat "$state" 2>/dev/null)" ] && return 0
  warn "$message"
  printf '%s\n' "$condition" >"$state"
}

_checkout_recovered() { # $1=state-file $2=dir [$3=message]
  local state="$1" dir="$2" message="${3:-}"
  [ -f "$state" ] || return 0
  rm -f "$state"
  if [ -n "$message" ]; then
    log "$message"
  else
    log "checkout: $dir can fast-forward again; doctrine checkout recovered"
  fi
}

# THE HOST COPY (#1024). When the fleet reads through the host
# (HOST_MIRROR=1 in the fleet.conf the host stages), the host feeds this box a
# REPLICA of each repository (shared/bin/crew-mirror-recv.sh, at
# $DUTY_DIR/mirror/<owner>/<name>.git), and a checkout reads that and never
# GitHub: it is cloned from the replica (a local clone, so instant at any
# size), and `url.<replica>.insteadOf https://github.com/<repo>.git` sends
# every fetch of origin there — `git fetch`, `origin/main`, worktrees and
# readers of origin's configured URL work as before. Pushes keep GitHub until
# #1024's second PR: origin's pushurl is the same repository spelled without
# `.git`, which no insteadOf rewrites, and the fork is not fetched by
# `fetch --all`. With the switch off, a checkout wired so is put back.
checkout_mirror_on() { [ "${HOST_MIRROR:-}" = 1 ]; }
checkout_replica() { printf '%s/mirror/%s.git\n' "$DUTY_DIR" "$1"; }
CHECKOUT_PR_REFSPEC='+refs/pull/*/head:refs/remotes/origin/pr/*'

_checkout_mirror_wire() { # DIR REPO REPLICA
  local dir="$1" repo="$2" replica="$3" gh_url="https://github.com/$2.git"
  git -C "$dir" remote set-url origin "$gh_url" || return 1
  git -C "$dir" config --local "url.$replica.insteadOf" "$gh_url" || return 1
  git -C "$dir" config --local remote.origin.pushurl "https://github.com/$repo" || return 1
  grep -qxF -- "$CHECKOUT_PR_REFSPEC" <<<"$(git -C "$dir" config --local --get-all remote.origin.fetch)" \
    || git -C "$dir" config --local --add remote.origin.fetch "$CHECKOUT_PR_REFSPEC" || return 1
  git -C "$dir" config --local crew.mirror-repo "$repo" || return 1
  _checkout_mirror_fork "$dir"
}

# _checkout_mirror_fork DIR — `fetch --all` reads the replica only: the fork
# is GitHub. Set once the fork remote exists (ensure_main_clone adds it).
_checkout_mirror_fork() {
  checkout_mirror_on || return 0
  git -C "$1" remote get-url fork >/dev/null 2>&1 || return 0
  git -C "$1" config --local remote.fork.skipFetchAll true
}

_checkout_mirror_unwire() { # DIR
  local dir="$1" repo
  repo="$(git -C "$dir" config --local --get crew.mirror-repo 2>/dev/null)" || return 0
  git -C "$dir" config --local --remove-section "url.$(checkout_replica "$repo")" 2>/dev/null || true
  git -C "$dir" config --local --unset remote.origin.pushurl 2>/dev/null || true
  git -C "$dir" config --local --unset-all remote.origin.fetch '^\+refs/pull/' 2>/dev/null || true
  git -C "$dir" config --local --unset remote.fork.skipFetchAll 2>/dev/null || true
  git -C "$dir" for-each-ref --format='delete %(refname)' refs/remotes/origin/pr | git -C "$dir" update-ref --stdin 2>/dev/null || true
  git -C "$dir" remote set-url origin "https://github.com/$repo.git" || return 1
  git -C "$dir" config --local --unset crew.mirror-repo
  log "checkout: $dir reads GitHub again (HOST_MIRROR is off)"
}

ensure_checkout() {
  local repo="$1" dir="$2" state br dirt age condition replica=""
  state="$(_checkout_state_file "$dir")"
  if checkout_mirror_on; then
    replica="$(checkout_replica "$repo")"
    if ! git -C "$replica" rev-parse -q --verify HEAD >/dev/null 2>&1; then
      _checkout_report "$state" "mirror-unfed:$repo" \
        "checkout: $repo is read through the host's copy (HOST_MIRROR=1) and this box has no replica of it yet — waiting for the host's first feed"
      return 1
    fi
  fi
  if [ ! -d "$dir/.git" ]; then
    if [ -n "$replica" ]; then
      { git clone --quiet "$replica" "$dir" && _checkout_mirror_wire "$dir" "$repo" "$replica" \
          && git -C "$dir" fetch --quiet origin; } \
        || { warn "clone of $repo from the host's copy failed"; return 1; }
    else
      gh repo clone "$repo" "$dir" -- --quiet || { warn "clone of $repo failed"; return 1; }
    fi
    _checkout_recovered "$state" "$dir"
  else
    if [ -n "$replica" ]; then
      _checkout_mirror_wire "$dir" "$repo" "$replica" || warn "checkout: $dir could not be pointed at the host's copy"
    else
      _checkout_mirror_unwire "$dir" || warn "checkout: $dir could not be pointed back at GitHub"
    fi
    git -C "$dir" fetch --quiet --all --prune || warn "fetch failed in $dir"
    br="$(git -C "$dir" symbolic-ref --short -q HEAD || true)"
    dirt="$(git -C "$dir" status --porcelain 2>/dev/null || true)"
    age="$(_checkout_head_age "$dir")"
    if [ -z "$br" ]; then
      _checkout_report "$state" "detached:$(git -C "$dir" rev-parse HEAD 2>/dev/null || printf unknown)" \
        "checkout: $dir is detached at HEAD (age=$age); sessions may read stale doctrine"
    elif [ -n "$dirt" ]; then
      condition="dirty:$br:$(printf '%s' "$dirt" | cksum | awk '{print $1 "-" $2}')"
      _checkout_report "$state" "$condition" \
        "checkout: $dir is dirty on $br ($(printf '%s\n' "$dirt" | awk 'NF{n++} END{print n+0}') path(s), HEAD age=$age); refusing to fast-forward because a session owns this git state — sessions may read stale doctrine"
    elif git -C "$dir" merge --ff-only --quiet "origin/$br" 2>/dev/null; then
      _checkout_recovered "$state" "$dir"
    elif ! git -C "$dir" show-ref --verify --quiet "refs/remotes/origin/$br"; then
      _checkout_report "$state" "missing-origin:$br" \
        "checkout: $dir is parked on $br, which has no origin/$br (HEAD age=$age); sessions may read stale doctrine"
    else
      _checkout_report "$state" "diverged:$br" \
        "checkout: $dir cannot fast-forward from origin/$br (HEAD age=$age, histories diverged); sessions may read stale doctrine"
    fi
  fi
  return 0
}

# ensure_main_clone REPO DIR — parked main clone with a `fork` remote at the
# bot's fork. Builds happen in worktrees, never here (a crashed build
# corrupted claude-bot's build clone on 2026-07-22).
_checkout_remote_repo() { # $1=remote URL — print GitHub owner/repository
  local remote="$1"
  remote="${remote%.git}"
  case "$remote" in
    https://github.com/*) printf '%s\n' "${remote#https://github.com/}" ;;
    git@github.com:*) printf '%s\n' "${remote#git@github.com:}" ;;
    ssh://git@github.com/*) printf '%s\n' "${remote#ssh://git@github.com/}" ;;
    *) return 1 ;;
  esac
}

_checkout_fork_list() { # $1=upstream — print this identity's matching forks
  local repo="$1" payload
  payload="$(gh api --paginate "repos/$repo/forks?per_page=100" 2>/dev/null)" || return 1
  # This endpoint already scopes the payload to direct forks of repo, and its
  # minimal repository objects do not carry parent/source fields.
  jq -r --arg owner "$ME" '
    .[]
    | select(.owner.login == $owner)
    | .full_name
  ' <<<"$payload"
}

ensure_main_clone() {
  local repo="$1" dir="$2" name state
  local current_url="" current_repo="" cached_upstream="" cached_repo=""
  local push_url="" push_repo="" candidate parent="" matches="" count=0
  local resolved="" old_target=""
  name="${repo##*/}"
  ensure_checkout "$repo" "$dir" || return 1
  state="$(_checkout_state_file "$dir:fork")"
  current_url="$(git -C "$dir" remote get-url fork 2>/dev/null || true)"
  current_repo="$(_checkout_remote_repo "$current_url" 2>/dev/null || true)"
  push_url="$(git -C "$dir" config --local --get remote.fork.pushurl 2>/dev/null || true)"
  if [ -n "$push_url" ]; then
    push_repo="$(_checkout_remote_repo "$push_url" 2>/dev/null || true)"
  else
    push_repo="$current_repo"
  fi
  cached_upstream="$(git -C "$dir" config --local --get crew.fork-upstream 2>/dev/null || true)"
  cached_repo="$(git -C "$dir" config --local --get crew.fork-repository 2>/dev/null || true)"

  # The cache is the API validation record. As long as both the upstream and
  # remote still match it, a transient GitHub failure must not stop a tick.
  if [ "$cached_upstream" = "$repo" ] && [ -n "$cached_repo" ] \
    && [ "$current_repo" = "$cached_repo" ] \
    && [ "$push_repo" = "$cached_repo" ] \
    && [ "${cached_repo%%/*}" = "$ME" ]; then
    _checkout_recovered "$state" "$dir" \
      "checkout: $dir has a valid fork remote again; head repository recovered"
    _checkout_mirror_fork "$dir"
    return 0
  fi

  candidate="$ME/$name"
  parent="$(gh api "repos/$candidate" --jq '.parent.full_name // .source.full_name // empty' 2>/dev/null || true)"
  if [ "$parent" = "$repo" ]; then
    resolved="$candidate"
  else
    if ! matches="$(_checkout_fork_list "$repo")"; then
      _checkout_report "$state" "fork-api:$repo" \
        "checkout: cannot resolve a head repository for $repo because the GitHub fork-list API failed; refusing this builder tick"
      return 1
    fi
    count="$(awk 'NF { n++ } END { print n+0 }' <<<"$matches")"
    case "$count" in
      0)
        _checkout_report "$state" "fork-none:$ME:$repo" \
          "checkout: no fork of $repo owned by $ME exists; refusing this builder tick"
        return 1
        ;;
      1) resolved="$(awk 'NF { print; exit }' <<<"$matches")" ;;
      *)
        _checkout_report "$state" "fork-ambiguous:$ME:$repo:$count" \
          "checkout: $count forks of $repo are owned by $ME; refusing to guess a head repository"
        return 1
        ;;
    esac
  fi

  old_target="${current_repo:-$current_url}"
  if [ -z "$current_url" ]; then
    git -C "$dir" remote add fork "https://github.com/$resolved.git" || return 1
  elif [ "$current_repo" != "$resolved" ]; then
    git -C "$dir" remote set-url fork "https://github.com/$resolved.git" || return 1
  fi
  if [ -n "$push_url" ] && [ "$push_repo" != "$resolved" ]; then
    old_target="$old_target (push: ${push_repo:-$push_url})"
    git -C "$dir" remote set-url --push fork "https://github.com/$resolved.git" || return 1
  fi
  git -C "$dir" config --local crew.fork-upstream "$repo" || return 1
  git -C "$dir" config --local crew.fork-repository "$resolved" || return 1

  if [ -n "$old_target" ] && { [ "$current_repo" != "$resolved" ] || [ "$push_repo" != "$resolved" ]; }; then
    _checkout_report "$state" "fork-repaired:$old_target:$resolved" \
      "checkout: repaired fork remote in $dir from $old_target to validated head repository $resolved"
    # The repair completed this condition in the same tick. Keeping its state
    # file would manufacture a recovery notice on the next cached tick.
    rm -f "$state"
  else
    _checkout_recovered "$state" "$dir" \
      "checkout: $dir has a valid fork remote again; head repository recovered"
  fi
  _checkout_mirror_fork "$dir"
}

# validate_sha SHA — full 40-hex object id. Short SHAs broke submit gates
# (grok's crew report: an unvalidated short SHA burns the retry and never
# matches commit_id).
validate_sha() {
  case "$1" in
    *[!0-9a-f]*) return 1 ;;
    *) [ "${#1}" -eq 40 ] ;;
  esac
}

# trim_owed_note BYTES — a cleanup on this box freed BYTES (#993 A). The space
# reaches the host's pool only once the guest discards the freed blocks, and
# that takes root (`fstrim -av`), which the host has and the engine does not.
# So the engine says so: `$DUTY_DIR/.trim-owed` holds "epoch bytes": when the
# last cleanup freed space, and every byte freed so far. It rides to the host's store
# with every pull. The host's disk guard trims a box whose `.trim-owed` is
# newer than its last trim first, ahead of the schedule. Zero or unreadable
# bytes write nothing: there is nothing to give back.
trim_owed_note() {
  local bytes="${1:-0}" f _prev_at prev_bytes tmp
  [[ "$bytes" =~ ^[0-9]+$ ]] && [ "$bytes" -gt 0 ] || return 0
  f="$DUTY_DIR/.trim-owed"
  [ ! -r "$f" ] || read -r _prev_at prev_bytes <"$f" 2>/dev/null || true
  [[ "${prev_bytes:-}" =~ ^[0-9]+$ ]] || prev_bytes=0
  tmp="$f.tmp.$$"
  if printf '%s %s\n' "$(date +%s)" "$((prev_bytes + bytes))" >"$tmp" 2>/dev/null; then
    mv -f "$tmp" "$f" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else
    rm -f "$tmp" 2>/dev/null
  fi
  return 0
}

# tree_bytes PATH — apparent size of PATH in bytes, or 0: what a cleanup is
# about to free, read before it goes.
tree_bytes() {
  local b
  b="$(LC_ALL=C du -sb -- "$1" 2>/dev/null | cut -f1)"
  [[ "$b" =~ ^[0-9]+$ ]] && echo "$b" || echo 0
}
