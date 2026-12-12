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
# The one redaction crew config and crew policy show and log.
alert_redact_urls() {
  printf '%s\n' "$1" | LC_ALL=C sed -E 's#([A-Za-z][A-Za-z0-9+.-]*://)([^/?#@[:space:]]*@)?([^/?#:@[:space:]]+)[^[:space:]]*#\1\3/…#g'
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
