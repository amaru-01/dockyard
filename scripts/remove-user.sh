#!/usr/bin/env bash
# remove-user.sh - delete a user created by add-user.sh / add-service-user.sh.
#
# Usage: sudo scripts/remove-user.sh <name> [--purge] [--yes] [--dry-run]
#
#   --purge  also delete the home directory (default: keep it)
#   --yes    skip the confirmation prompt (for automation)
#
# Refuses to remove root, system accounts, yourself, or the last sudo user.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

usage() { sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

PURGE=0; YES=0; POS=()
while [ $# -gt 0 ]; do
  case $1 in
    --purge) PURGE=1 ;;
    --yes) YES=1 ;;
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
valid_username "$NAME" || die "invalid user name '$NAME'"
[ "$NAME" != root ] || die "refusing to remove root"
id "$NAME" >/dev/null 2>&1 || die "no such user: $NAME"

uid=$(id -u "$NAME")
home=$(getent passwd "$NAME" | cut -d: -f6)
case $home in
  /opt/"$NAME") ;;                                       # service user from add-service-user.sh
  *) [ "$uid" -ge 1000 ] || die "'$NAME' is a system account (uid $uid); refusing" ;;
esac
{ [ "${SUDO_USER:-}" != "$NAME" ] && [ "$(id -un)" != "$NAME" ]; } || die "you are logged in as $NAME; refusing to remove yourself"

# keep at least one sudo user so the server stays administrable
groups_of=$(id -nG "$NAME")
if grep -qwx sudo <<<"${groups_of// /$'\n'}"; then
  others=$(getent group sudo | cut -d: -f4 | tr ',' '\n' | grep -cvx -e "$NAME" -e '' || true)
  [ "${others:-0}" -ge 1 ] || die "$NAME is the last member of the sudo group; add another admin first"
fi

echo "About to remove user '$NAME' (uid $uid)."
echo "  - running processes of $NAME are killed and the account is deleted"
if [ "$PURGE" = 1 ]; then echo "  - home directory $home is DELETED"; else echo "  - home directory $home is kept"; fi

if [ "$YES" != 1 ] && [ "$DRY_RUN" != 1 ]; then
  if [ -t 0 ]; then
    IFS= read -r -p "Type the user name to confirm: " answer
  elif [ -r /dev/tty ] && ( : </dev/tty ) 2>/dev/null; then
    IFS= read -r -p "Type the user name to confirm: " answer </dev/tty
  else
    die "no terminal to confirm on; re-run with --yes"
  fi
  [ "$answer" = "$NAME" ] || { echo "Aborted."; exit 1; }
fi

run loginctl terminate-user "$NAME" 2>/dev/null || true
run pkill -KILL -u "$NAME" 2>/dev/null || true
# userdel (shadow-utils) is always present; deluser --remove-home needs the full perl package
if [ "$PURGE" = 1 ]; then run userdel --remove "$NAME"; else run userdel "$NAME"; fi
run rm -f "/etc/sudoers.d/90-vsk-$NAME"
log "removed $NAME"
