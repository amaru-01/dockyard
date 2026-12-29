#!/usr/bin/env bash
# Shared helpers for bootstrap.sh and scripts/*.sh. Source it; do not execute.
# shellcheck shell=bash disable=SC2034,SC1091

DRY_RUN="${DRY_RUN:-0}"
FILE_CHANGED=0

if [ -t 2 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_OFF=$'\033[0m'
else
  C_RED=''; C_GRN=''; C_YEL=''; C_OFF=''
fi

log()  { printf '%s[+]%s %s\n' "$C_GRN" "$C_OFF" "$*" >&2; }
warn() { printf '%s[!]%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
err()  { printf '%s[x]%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; }
die()  { err "$*"; exit 1; }

require_root() {
  [ "$(id -u)" -eq 0 ] || die "this script must run as root (try: sudo $0 ...)"
}

# run CMD...  - execute, or only print the command in --dry-run mode.
run() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '    [dry-run] %s\n' "$*" >&2
    return 0
  fi
  "$@"
}

# write_file PATH MODE OWNER:GROUP [VALIDATOR...] < content
# Writes stdin to PATH only when it differs. Sets FILE_CHANGED=1 when it did
# (or would, in dry-run). VALIDATOR is run with the temp file as last argument
# and must succeed before the file is installed.
write_file() {
  local path=$1 mode=$2 owner=$3 tmp
  shift 3
  tmp=$(mktemp)
  cat >"$tmp"
  if [ -f "$path" ] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    FILE_CHANGED=0
    return 0
  fi
  FILE_CHANGED=1
  if [ "$DRY_RUN" = 1 ]; then
    printf '    [dry-run] write %s (mode %s, %s)\n' "$path" "$mode" "$owner" >&2
    rm -f "$tmp"
    return 0
  fi
  if [ $# -gt 0 ] && ! "$@" "$tmp"; then
    rm -f "$tmp"
    die "validation failed for $path"
  fi
  install -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$path"
  rm -f "$tmp"
}

# detect_os: sets OS_ID OS_VERSION OS_CODENAME ARCH; dies "not supported" otherwise.
detect_os() {
  [ -r /etc/os-release ] || die "not supported: /etc/os-release not found"
  # shellcheck disable=SC1091
  OS_ID=$(. /etc/os-release && printf '%s' "${ID:-unknown}")
  OS_VERSION=$(. /etc/os-release && printf '%s' "${VERSION_ID:-unknown}")
  OS_CODENAME=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")
  case "$OS_ID:$OS_VERSION" in
    ubuntu:22.04|ubuntu:24.04|debian:12) ;;
    *) die "not supported: $OS_ID $OS_VERSION (need Ubuntu 22.04/24.04 or Debian 12)" ;;
  esac
  command -v dpkg >/dev/null 2>&1 || die "not supported: dpkg not found"
  ARCH=$(dpkg --print-architecture)
  case "$ARCH" in
    amd64|arm64) ;;
    *) die "not supported: architecture $ARCH (need amd64 or arm64; 32-bit is not supported)" ;;
  esac
}

# pkg_installed NAME
pkg_installed() {
  [ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" = "install ok installed" ]
}

# normalise_keys FILE...  - print "type base64 [comment]" per key line, with any
# leading authorized_keys options (e.g. the forced command cloud images put in
# root's file) removed. Comments and blank lines are skipped.
normalise_keys() {
  local f
  for f in "$@"; do
    [ -r "$f" ] || continue
    tr -d '\r' <"$f" | awk '
      /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
      {
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)$/) {
            out = $i
            for (j = i + 1; j <= NF; j++) out = out " " $j
            print out
            break
          }
        }
      }'
  done
}

# valid_key_line "type base64 comment" - true if ssh-keygen accepts it
# (or if ssh-keygen is not installed yet, if it at least has two fields).
valid_key_line() {
  local t rc
  if ! command -v ssh-keygen >/dev/null 2>&1; then
    [ "$(printf '%s' "$1" | wc -w)" -ge 2 ]
    return
  fi
  t=$(mktemp)
  printf '%s\n' "$1" >"$t"
  rc=0
  ssh-keygen -l -f "$t" >/dev/null 2>&1 || rc=$?
  rm -f "$t"
  return "$rc"
}

# valid_keys FILE...  - normalise_keys, keeping only keys ssh-keygen accepts
valid_keys() {
  local line
  normalise_keys "$@" | while IFS= read -r line; do
    if valid_key_line "$line"; then printf '%s\n' "$line"; else warn "ignoring invalid key: ${line:0:40}..." >&2; fi
  done
}

# valid_username NAME
valid_username() {
  [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}
