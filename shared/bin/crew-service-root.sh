#!/bin/bash -p
# crew-service-root.sh — what the host does AS ROOT in a role service's box
# (#994 part 2, PR B): provision the role's user and folder, and stage a file
# into that folder. Nothing else.
#
#   crew-service-root.sh provision <role> <fleet>
#   crew-service-root.sh stage <role> <fleet> <agent|credential|diagnoses.json|findings.json>   (the file on stdin;
#                                                 the input only the role's own: services.sh service_input)
#
# The host runs it directly, from a clean environment, through the box's root
# door — never through a shell, never with the host's environment:
#
#   box exec BOX -- /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin \
#     /opt/crew/shared/bin/crew-service-root.sh stage mechanic host diagnoses.json <file
#
# It is installed with the rest of crew's files at /opt/crew, root's and not
# group- or other-writable (crew mechanic init --service), and it reads only
# shared/lib/services.sh beside it, which the same install made. The
# provisioning and the staging are services.sh's own: no symlink followed, a
# folder of root's the role may read and never change, a staged file written
# whole (a temp file in that folder, renamed over the old one), 0640.
#
# Exit: 0 done; 2 usage; 1 any refusal (services.sh says why on stderr).
set -uo pipefail
PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

die() { echo "crew-service-root: $1" >&2; exit "${2:-1}"; }
usage() { die "usage: crew-service-root.sh provision <role> <fleet> | stage <role> <fleet> <agent|credential|diagnoses.json|findings.json>" 2; }

[ "$(id -u)" -eq 0 ] || die "runs as root only (the host's root door into the box)"
SELF="$(readlink -f -- "${BASH_SOURCE[0]}")"
SHARED="$(dirname "$(dirname "$SELF")")"
# shellcheck source=shared/lib/services.sh
. "$SHARED/lib/services.sh"

case "${1:-}" in
  provision)
    [ "$#" -eq 3 ] || usage
    service_provision "$2" "$3" ;;
  stage)
    [ "$#" -eq 4 ] || usage
    service_stage_file "$2" "$3" "$4" ;;
  *) usage ;;
esac
