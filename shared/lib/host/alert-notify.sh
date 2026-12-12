#!/usr/bin/env bash
# shared/lib/host/alert-notify.sh — the alert wrappers crew ships (#1015).
#
#   bash alert-notify.sh ntfy <topic>     < message   → POST https://ntfy.sh/<topic>
#   bash alert-notify.sh webhook <https-url> < message → POST <https-url>
#
# A fleet's FLEET_ALERT_NOTIFIER / FLEET_ALERT_DEST (and the host's
# HOST_ALERT_NOTIFIER / HOST_ALERT_DEST) name one of these and its one
# argument: the console picks a wrapper, never a program. The message is the
# body, on stdin; the destination is one argument, checked again here however
# it got into the file; curl is held to https with no redirects. A webhook's
# host is checked against the host's ALERT_WEBHOOK_HOSTS (the host admin's
# list) when it is written (crew config set, crew policy set) and again at
# every alert, by whoever resolves this command (fleetconf_alert_argv; the
# floor asks `crew config alert`): a host taken off the list gets nothing.
#
# Sourced (by shared/lib/host/fleetconf.sh) it only defines alert_dest_valid,
# the one rule both halves use.

ALERT_NTFY_BASE="https://ntfy.sh"

# alert_dest_valid KIND DEST — 0 when DEST is one KIND takes.
alert_dest_valid() {
  local LC_ALL=C
  case "$1" in
    ntfy) [[ "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]{0,63}$ ]] ;;
    webhook)
      [ "${#2}" -le 400 ] &&
        [[ "$2" =~ ^https://([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}(:[0-9]{1,5})?(/[A-Za-z0-9._~%-]+)*/?$ ]] ;;
    *) return 1 ;;
  esac
}

# alert_redact_urls TEXT — TEXT with every URL cut to its scheme and host:
# its user, port, path, query and fragment (where a token lives) dropped.
# Conservative: unless what follows the scheme is a plain host name
# ([A-Za-z0-9.-], optionally :port) up to the first / ? or #, the whole URL
# is `<scheme>://<redacted>` (a user, a second @, a backslash, a `;`, a %-escape,
# an IPv6 literal…). The one redaction crew config and crew policy show and log.
alert_redact_urls() {
  printf '%s\n' "$1" | LC_ALL=C awk '{
    out = ""; s = $0
    while (match(s, /[A-Za-z][A-Za-z0-9+.-]*:\/\/[^ \t]*/)) {
      pre = substr(s, 1, RSTART - 1); u = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
      i = index(u, "://"); sch = substr(u, 1, i + 2); a = substr(u, i + 3)
      sub(/[\/?#].*/, "", a)
      if (a ~ /^[A-Za-z0-9.-]+(:[0-9]+)?$/ && length(a) <= 260) { h = a; sub(/:.*/, "", h); r = sch h "/…" }
      else r = sch "<redacted>"
      out = out pre r
    }
    print out s
  }'
}

# alert_dest_host URL — the host part of a webhook URL.
alert_dest_host() { local h="${1#https://}"; h="${h%%/*}"; printf '%s\n' "${h%%:*}"; }

alert_notify_main() {
  local kind="${1:-}" dest="${2:-}" url
  [ "$#" -eq 2 ] || { echo "alert-notify: usage: alert-notify.sh ntfy|webhook DEST < message" >&2; return 2; }
  alert_dest_valid "$kind" "$dest" || { echo "alert-notify: not a $kind destination — nothing sent" >&2; return 2; }
  case "$kind" in
    ntfy) url="$ALERT_NTFY_BASE/$dest" ;;
    webhook) url="$dest" ;;
  esac
  curl -sS -f -m 10 --proto =https --proto-redir =https --max-redirs 0 \
    -H 'Content-Type: text/plain; charset=utf-8' --data-binary @- -o /dev/null -- "$url"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  export LC_ALL=C
  alert_notify_main "$@"
  exit $?
fi
