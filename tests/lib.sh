#!/usr/bin/env bash
# Test helpers: assertions and systemd-enabled container management.
# shellcheck shell=bash

export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'   # Git Bash on Windows: don't mangle /paths
winpath() { cygpath -m "$1" 2>/dev/null || printf "%s" "$1"; }
TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd "$TESTS_DIR/.." && pwd)
PASS=0; FAIL=0; FAILED=()

ok()  { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); FAILED+=("$1"); printf '  FAIL  %s\n' "$1"; }
section() { printf '\n== %s\n' "$*"; }

# check DESC CMD...   passes when CMD exits 0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
# check_not DESC CMD...   passes when CMD exits non-zero
check_not() { local d=$1; shift; if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi; }
# check_eq DESC EXPECTED ACTUAL
check_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }
# check_has DESC NEEDLE HAYSTACK  (fixed-string)
check_has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else bad "$1 (missing '$2')"; fi; }
check_lacks() { if printf '%s' "$3" | grep -qF -- "$2"; then bad "$1 (found '$2')"; else ok "$1"; fi; }

summary() {
  printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
  if [ "$FAIL" -gt 0 ]; then printf 'Failed:\n'; printf '  - %s\n' "${FAILED[@]}"; return 1; fi
}

# ---- containers -----------------------------------------------------------
CTR=""
CTRS_STARTED=()

# ctr_start NAME BASE_IMAGE [PLATFORM]  -> sets CTR; image is built from tests/Dockerfile.systemd
ctr_start() {
  local name=$1 base=$2 plat=${3:-} img
  img="vsk-test-$(printf '%s' "$base${plat:+-$plat}" | tr -c 'a-z0-9\n' '-')"
  local pargs=()
  [ -n "$plat" ] && pargs=(--platform "$plat")
  if ! docker image inspect "$img" >/dev/null 2>&1; then
    docker build -q "${pargs[@]}" --build-arg "BASE=$base" -t "$img" -f "$(winpath "$TESTS_DIR/Dockerfile.systemd")" "$(winpath "$TESTS_DIR")" >/dev/null || return 1
  fi
  docker rm -fv "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" "${pargs[@]}" --privileged --cgroupns=host \
    --tmpfs /run --tmpfs /run/lock -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
    -v /var/lib/docker -v /var/lib/containerd "$img" >/dev/null || return 1
  CTR=$name; CTRS_STARTED+=("$name")

  for _ in $(seq 1 60); do
    case "$(docker exec "$name" systemctl is-system-running 2>/dev/null || true)" in
      running|degraded) return 0 ;;
    esac
    sleep 2
  done
  echo "container $name: systemd did not come up" >&2; return 1
}
cx()  { docker exec "$CTR" "$@"; }                 # run in current container
cxs() { docker exec "$CTR" bash -c "$1"; }         # run a shell string
cxi() { docker exec -i "$CTR" "$@"; }

# ctr_copy_repo [DEST]   copies the working tree (no .git, no secrets) into the container
ctr_copy_repo() {
  local dest=${1:-/opt/vps-starter-kit}
  cx rm -rf "$dest"; cx mkdir -p "$dest"
  tar --owner=0 --group=0 -C "$REPO_DIR" --exclude=.git --exclude=docs --exclude='.env' --exclude=config.env -cf - . | cxi tar -xf - -C "$dest"
}

ctr_cleanup() {
  local c
  for c in "${CTRS_STARTED[@]:-}"; do [ -n "$c" ] && docker rm -fv "$c" >/dev/null 2>&1 || true; done
}

# ctr_copy_git_repo [DEST]  - a committed git copy of the working tree, as a clone source for install.sh
ctr_copy_git_repo() {
  local dest=${1:-/srv/vsk-repo} tmp
  tmp=$(mktemp -d)
  tar -C "$REPO_DIR" --exclude=.git --exclude=docs --exclude=.env --exclude=config.env -cf - . | tar -C "$tmp" -xf -
  ( cd "$tmp" && git init -q -b main && git add -A && git update-index --chmod=+x install.sh bootstrap.sh scripts/*.sh tests/*.sh && git -c user.name=test -c user.email=test@example.com commit -qm "test snapshot" )
  cx rm -rf "$dest"; cx mkdir -p "$dest"
  tar --owner=0 --group=0 -C "$tmp" -cf - . | cxi tar -xf - -C "$dest"
  rm -rf "$tmp"
}
