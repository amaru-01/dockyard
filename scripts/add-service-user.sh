#!/usr/bin/env bash
# add-service-user.sh - create a service account that owns /opt/<name>.
#
# Usage: sudo scripts/add-service-user.sh <name> [--dry-run]
#
# No password, no login shell, no SSH. Use it to own an app's files:
#   sudo -u <name> -H bash        (as an admin)
# It is NOT added to the docker group.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

usage() { sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

POS=()
while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *) POS+=("$1") ;;
  esac
  shift
done
[ ${#POS[@]} -eq 1 ] || { usage >&2; die "need exactly one <name>"; }
NAME=${POS[0]}

[ "$DRY_RUN" = 1 ] || require_root
valid_username "$NAME" || die "invalid name '$NAME' (lowercase letters, digits, - and _)"
case $NAME in
  root|vps-starter-kit) die "'$NAME' is reserved" ;;
esac

if id "$NAME" >/dev/null 2>&1; then
  shell=$(getent passwd "$NAME" | cut -d: -f7)
  case $shell in
    */nologin|*/false) log "service user $NAME exists" ;;
    *) die "'$NAME' is an existing login account; refusing to turn it into a service user" ;;
  esac
else
  run adduser --system --group --no-create-home --home "/opt/$NAME" --shell /usr/sbin/nologin "$NAME"
fi
run passwd -l "$NAME"
run install -d -m 750 -o "$NAME" -g "$NAME" "/opt/$NAME"
log "service user '$NAME' ready; owns /opt/$NAME (no password, no shell, no SSH)"
