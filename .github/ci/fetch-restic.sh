#!/usr/bin/env bash
# .github/ci/fetch-restic.sh [DEST] — a pinned restic into DEST (default
# ~/.local/bin) for the cli-backup suite's restore drill (#991), so CI drills a
# real local repository and not the suite's stub. The release's static binary,
# its checksum verified before it is unpacked, as fetch-shellcheck.sh does:
# never `apt-get` on the hot path, never a binary CI did not ask for.
#
# The pin was read from the release's SHA256SUMS, whose signature
# (SHA256SUMS.asc) verified against restic's release key
# CF8F 18F2 8445 7597 3F79 D4E1 91A6 868B D3F7 A907. A bump moves both lines.
set -euo pipefail
RESTIC_VERSION="${RESTIC_VERSION:-0.18.1}"
RESTIC_SHA256="${RESTIC_SHA256:-680838f19d67151adba227e1570cdd8af12c19cf1735783ed1ba928bc41f363d}"
dest="${1:-$HOME/.local/bin}"
asset="restic_${RESTIC_VERSION}_linux_amd64.bz2"
url="https://github.com/restic/restic/releases/download/v$RESTIC_VERSION/$asset"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
curl -fsSL -o "$tmp/$asset" "$url"
echo "$RESTIC_SHA256  $tmp/$asset" | sha256sum -c - >/dev/null
bunzip2 -c "$tmp/$asset" >"$tmp/restic"
mkdir -p "$dest"
install -m 0755 "$tmp/restic" "$dest/restic"
"$dest/restic" version
