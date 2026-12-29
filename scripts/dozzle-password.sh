#!/usr/bin/env bash
# dozzle-password.sh - turn a password into the DOZZLE_HASH line for caddy/.env.
#
# Usage: scripts/dozzle-password.sh [--password-file FILE | --stdin]
#
# Default: asks for the password twice (hidden). Prints ONE line on stdout:
#   DOZZLE_HASH='$2a$14$...'
# Paste it into caddy/.env (keep the single quotes). The plain-text password is
# kept only in memory and is passed to `caddy hash-password` on stdin (never on
# a command line, never written to disk).
set -euo pipefail

CADDY_IMAGE=${VSK_CADDY_IMAGE:-caddy:2-alpine}

usage() { sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die() { printf '[x] %s\n' "$*" >&2; exit 1; }

MODE="prompt"; PWFILE=""
while [ $# -gt 0 ]; do
  case $1 in
    --password-file) [ $# -ge 2 ] || die "--password-file needs a file"; MODE="file"; PWFILE=$2; shift ;;
    --stdin) MODE="stdin" ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
  shift
done

pw=""
trap 'pw=""; unset pw' EXIT

case $MODE in
  file)
    [ -r "$PWFILE" ] || die "cannot read password file: $PWFILE"
    IFS= read -r pw <"$PWFILE" || true
    ;;
  stdin)
    IFS= read -r pw || true
    ;;
  prompt)
    if [ -r /dev/tty ] && ( : </dev/tty ) 2>/dev/null; then tty=/dev/tty; else die "no terminal for the prompt; use --password-file or --stdin"; fi
    IFS= read -r -s -p "Dozzle password: " pw <"$tty"; echo >&2
    IFS= read -r -s -p "Repeat password: " pw2 <"$tty"; echo >&2
    [ "$pw" = "$pw2" ] || die "passwords do not match"
    pw2=""
    ;;
esac

pw=${pw%$'\r'}
[ -n "$pw" ] || die "empty password"
[ "${#pw}" -ge 8 ] || die "password must be at least 8 characters"

if command -v caddy >/dev/null 2>&1; then
  hash=$(printf '%s\n' "$pw" | caddy hash-password)
elif command -v docker >/dev/null 2>&1; then
  hash=$(printf '%s\n' "$pw" | docker run --rm -i "$CADDY_IMAGE" caddy hash-password)
else
  die "need either caddy or docker installed to hash the password"
fi
hash=${hash//$'\r'/}
[[ $hash == \$2[aby]\$* ]] || die "unexpected output from caddy hash-password"
printf "DOZZLE_HASH='%s'\n" "$hash"
