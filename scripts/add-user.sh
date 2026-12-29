#!/usr/bin/env bash
# add-user.sh - add a human user who logs in with an SSH key.
#
# Usage: sudo scripts/add-user.sh <name> <pubkey-file> [--sudo] [--no-docker] [--dry-run]
#
#   --sudo       also add to the sudo group (passwordless sudo, like the admin user)
#   --no-docker  do not add to the docker group
#
# WARNING: membership of the docker group is equivalent to root on this machine.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

usage() { sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

NAME=""; KEYFILE=""; WANT_SUDO=0; WANT_DOCKER=1
POS=()
while [ $# -gt 0 ]; do
  case $1 in
    --sudo) WANT_SUDO=1 ;;
    --no-docker) WANT_DOCKER=0 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *) POS+=("$1") ;;
  esac
  shift
done
[ ${#POS[@]} -eq 2 ] || { usage >&2; die "need exactly <name> and <pubkey-file>"; }
NAME=${POS[0]}; KEYFILE=${POS[1]}

[ "$DRY_RUN" = 1 ] || require_root
valid_username "$NAME" || die "invalid user name '$NAME' (lowercase letters, digits, - and _)"
[ "$NAME" != root ] || die "refusing to touch root"
[ -r "$KEYFILE" ] || die "cannot read public key file: $KEYFILE"

KEYS=$(valid_keys "$KEYFILE")
[ -n "$KEYS" ] || die "no valid public key found in $KEYFILE (use the .pub file, one key per line)"


if id "$NAME" >/dev/null 2>&1; then
  uid=$(id -u "$NAME")
  [ "$uid" -ge 1000 ] || die "'$NAME' is a system account (uid $uid); refusing to modify it"
  log "user $NAME exists; updating keys/groups"
else
  run adduser --disabled-password --gecos "" "$NAME"
fi

home=$(getent passwd "$NAME" | cut -d: -f6 || true)
home=${home:-/home/$NAME}
existing=$(normalise_keys "$home/.ssh/authorized_keys")
merged=$(printf '%s\n%s\n' "$existing" "$KEYS" | awk 'NF && !seen[$1 " " $2]++')
run install -d -m 700 -o "$NAME" -g "$NAME" "$home/.ssh"
write_file "$home/.ssh/authorized_keys" 0600 "$NAME:$NAME" <<<"$merged"

if [ "$WANT_DOCKER" = 1 ]; then
  warn "adding $NAME to the docker group: that is root-equivalent on this machine."
  run usermod -aG docker "$NAME"
fi
if [ "$WANT_SUDO" = 1 ]; then
  warn "granting $NAME passwordless sudo (the account has no password)."
  run usermod -aG sudo "$NAME"
  write_file "/etc/sudoers.d/90-vsk-$NAME" 0440 root:root visudo -cf <<<"$NAME ALL=(ALL) NOPASSWD:ALL"
fi
log "done. Test from another terminal:  ssh $NAME@<server>"
