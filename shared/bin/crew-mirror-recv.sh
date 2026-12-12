#!/usr/bin/env bash
# crew-mirror-recv.sh — the box's half of the host copy of the repo (#1024).
#
# The host keeps one copy of each fleet's repository (shared/lib/host/
# mirror.sh) and feeds every member box a REPLICA of it over the one door
# into a box (`box exec`, run by the host, through box_in). The box opens
# nothing and reaches no GitHub for it: this script only answers what the host
# asks on that exec.
#
#   crew-mirror-recv.sh --tips OWNER/NAME
#       Prints the replica's refs, `<sha> <ref>` one a line, then
#       `HEAD <ref>`: what the host compares with its copy, and the objects
#       it may leave out of the bundle. Nothing when there is no replica yet.
#
#   crew-mirror-recv.sh OWNER/NAME          (stdin: one feed)
#       CREW-MIRROR 1 <manifest lines> <bundle bytes> <head ref>
#       <sha> <ref>                          × manifest lines
#       <bundle bytes of a git bundle>       (none when 0)
#     The bundle carries only the objects the replica lacks. It is verified
#     (its prerequisites are here) and unbundled; then the replica's refs are
#     set to EXACTLY the manifest in one transaction — a ref the host no
#     longer has is deleted, a force-pushed one moves — and only once every
#     object a ref names is here. A feed that would leave a ref dangling
#     changes nothing and exits 3, so the host sends the whole history next.
#
# The replica lives at $DUTY_DIR/mirror/<owner>/<name>.git. The agent can
# write it, like anything in its home; what it does there harms only its own
# copy, and the next feed sets the refs back. Checkouts read it through
# ensure_checkout (shared/lib/common/checkout.sh).
#
# Exit: 0 fed (or --tips answered), 2 a malformed request, 3 objects missing,
# 1 anything else.
set -uo pipefail
export LC_ALL=C
DUTY_DIR="${DUTY_DIR:-$HOME/duty}"
MIRROR_DIR="$DUTY_DIR/mirror"

die() { echo "crew-mirror-recv: $2" >&2; exit "$1"; }

repo_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$ ]] && [[ "$1" != *..* ]]; }
sha_ok() { [[ "$1" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; }
# The refs a host copy carries (mirror.sh MIRROR_REFSPECS): branches, tags and
# pull request heads. Nothing else is ever written into a replica.
ref_ok() {
  [[ "$1" =~ ^refs/(heads|tags|pull)/[^[:space:][:cntrl:]]+$ ]] || return 1
  git check-ref-format "$1" 2>/dev/null
}

replica_of() { printf '%s/%s.git\n' "$MIRROR_DIR" "$1"; }

if [ "${1:-}" = --tips ]; then
  repo="${2:-}"
  repo_ok "$repo" || die 2 "'$repo' is not OWNER/NAME"
  r="$(replica_of "$repo")"
  [ -f "$r/HEAD" ] || exit 0
  git -C "$r" for-each-ref --format='%(objectname) %(refname)' refs/heads refs/tags refs/pull || exit 1
  printf 'HEAD %s\n' "$(git -C "$r" symbolic-ref -q HEAD || echo -)"
  exit 0
fi

repo="${1:-}"
repo_ok "$repo" || die 2 "'$repo' is not OWNER/NAME"
r="$(replica_of "$repo")"

IFS=' ' read -r magic version nlines nbytes head _ || die 2 "no header"
[ "$magic $version" = "CREW-MIRROR 1" ] || die 2 "not a feed this version reads ('$magic $version')"
[[ "$nlines" =~ ^[0-9]{1,7}$ ]] || die 2 "bad manifest count '$nlines'"
[[ "$nbytes" =~ ^[0-9]{1,15}$ ]] || die 2 "bad bundle size '$nbytes'"
ref_ok "$head" || [ "$head" = - ] || die 2 "bad head ref '$head'"

declare -A want=()
manifest=""
for ((i = 0; i < nlines; i++)); do
  IFS=' ' read -r sha ref || die 2 "the manifest ended after $i of $nlines lines"
  sha_ok "$sha" || die 2 "bad object id '$sha'"
  ref_ok "$ref" || die 2 "bad ref '$ref'"
  [ -z "${want[$ref]:-}" ] || die 2 "ref '$ref' twice"
  want[$ref]="$sha"
  manifest+="$sha $ref"$'\n'
done

mkdir -p "$(dirname "$r")" || exit 1
exec 9>"$r.lock" || exit 1
flock -w 300 9 || die 1 "another feed holds $r"
if [ ! -f "$r/HEAD" ]; then
  git init -q --bare "$r" || exit 1
  # A replica is a read copy: no reflogs, and nothing auto-packs it in the
  # middle of a session's fetch.
  git -C "$r" config core.logAllRefUpdates false
  git -C "$r" config gc.auto 0
fi

tmp="$(mktemp -d "$MIRROR_DIR/.incoming.XXXXXX")" || exit 1
trap 'rm -rf "$tmp"' EXIT
if [ "$nbytes" -gt 0 ]; then
  head -c "$nbytes" >"$tmp/feed.bundle" || exit 1
  got="$(stat -c %s "$tmp/feed.bundle")"
  [ "$got" = "$nbytes" ] || die 2 "the bundle ended at $got of $nbytes bytes"
  git -C "$r" bundle verify -q "$tmp/feed.bundle" >/dev/null 2>"$tmp/verify.err" \
    || die 3 "the bundle needs objects this replica lacks: $(tail -n1 "$tmp/verify.err")"
  git -C "$r" bundle unbundle "$tmp/feed.bundle" >/dev/null 2>"$tmp/unbundle.err" \
    || die 1 "the bundle would not unbundle: $(tail -n1 "$tmp/unbundle.err")"
fi

# Every object a ref will name is here, or no ref moves.
if [ -n "$manifest" ]; then
  missing="$(awk '{print $1}' <<<"$manifest" | git -C "$r" cat-file --batch-check='%(objectname) %(objecttype)' \
    | awk '$2 == "missing" {print $1; exit}')"
  [ -z "$missing" ] || die 3 "object $missing is not in the replica"
fi

{
  printf '%s' "$manifest" | awk 'NF == 2 {print "update " $2 " " $1}'
  git -C "$r" for-each-ref --format='%(refname)' refs/heads refs/tags refs/pull | while IFS= read -r have; do
    [ -n "${want[$have]:-}" ] || printf 'delete %s\n' "$have"
  done
} >"$tmp/updates"
git -C "$r" update-ref --stdin <"$tmp/updates" 2>"$tmp/update.err" \
  || die 1 "the refs could not be set: $(tail -n1 "$tmp/update.err")"
[ "$head" = - ] || git -C "$r" symbolic-ref HEAD "$head" || exit 1
date -u '+%Y-%m-%dT%H:%M:%SZ' >"$r.fed"
# Each feed lands as a pack; past CREW_MIRROR_PACKS_MAX (20) they go into one.
packs="$(find "$r/objects/pack" -maxdepth 1 -name '*.pack' 2>/dev/null | wc -l)"
[ "$packs" -le "${CREW_MIRROR_PACKS_MAX:-20}" ] || git -C "$r" repack -adq --no-write-bitmap-index 2>/dev/null || true
echo "crew-mirror-recv: $repo fed: $nlines refs, $nbytes bundle bytes"
