#!/usr/bin/env bash
# bootstrap.sh - harden a fresh Ubuntu/Debian VPS and install Docker.
#
# Run as root:   sudo ./bootstrap.sh [--dry-run] [--config FILE]
# Reads config.env (see config.env.example). Safe to re-run: every step checks
# the current state first. --dry-run prints what would change and changes nothing.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

CONFIG_FILE="$SCRIPT_DIR/config.env"
SSH_HARDENED=no

usage() {
  cat <<'USAGE'
Usage: bootstrap.sh [--dry-run] [--config FILE]

  --dry-run       show what would be done, change nothing
  --config FILE   config file (default: config.env next to this script)
  -h, --help      this help
USAGE
}

while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) DRY_RUN=1 ;;
    --config) [ $# -ge 2 ] || die "--config needs a file"; CONFIG_FILE=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
  shift
done

# ---- configuration -------------------------------------------------------------
ADMIN_USER="admin"; TIMEZONE="UTC"; SWAP_SIZE="2G"; SSH_PORT="22"
MODE="public"; SSH_KEY_FILE=""; SUDO_NOPASSWD="yes"

load_config() {
  [ -f "$CONFIG_FILE" ] || die "config file not found: $CONFIG_FILE (copy config.env.example to config.env)"
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ $line =~ ^[[:space:]]*([A-Z_]+)=(.*)$ ]] || die "bad line in $CONFIG_FILE: $line"
    key=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
    val=${val%"${val##*[![:space:]]}"}                      # trim trailing space
    if [[ $val =~ ^\"(.*)\"$ || $val =~ ^\'(.*)\'$ ]]; then val=${BASH_REMATCH[1]}; fi
    case $key in
      ADMIN_USER|TIMEZONE|SWAP_SIZE|SSH_PORT|MODE|SSH_KEY_FILE|SUDO_NOPASSWD) printf -v "$key" '%s' "$val" ;;
      *) die "unknown key in $CONFIG_FILE: $key" ;;
    esac
  done <"$CONFIG_FILE"

  valid_username "$ADMIN_USER" || die "ADMIN_USER '$ADMIN_USER' is not a valid user name"
  [ "$ADMIN_USER" != root ] || die "ADMIN_USER must not be root"
  [[ $TIMEZONE =~ ^[A-Za-z0-9_+/-]+$ && $TIMEZONE != *..* ]] || die "invalid TIMEZONE: $TIMEZONE"
  [[ $SWAP_SIZE =~ ^(0|[1-9][0-9]*[MG])$ ]] || die "invalid SWAP_SIZE '$SWAP_SIZE' (use e.g. 2G, 512M or 0)"
  { [[ $SSH_PORT =~ ^[0-9]+$ ]] && [ "$SSH_PORT" -ge 1 ] && [ "$SSH_PORT" -le 65535 ]; } || die "invalid SSH_PORT: $SSH_PORT"
  case $MODE in public|tunnel|local) ;; *) die "invalid MODE '$MODE' (public|tunnel|local)" ;; esac
  case $SUDO_NOPASSWD in yes|no) ;; *) die "SUDO_NOPASSWD must be yes or no" ;; esac
}

# ---- steps -----------------------------------------------------------------------
# apt may be busy right after first boot (unattended-upgrades, cloud-init): wait for the lock
APT_OPTS=(-o DPkg::Lock::Timeout=600)
APT_UPDATED=0
apt_update_once() {
  [ "$APT_UPDATED" = 1 ] && return 0
  if [ "$DRY_RUN" = 1 ]; then run apt-get update; else apt-get "${APT_OPTS[@]}" update -qq >/dev/null; fi
  APT_UPDATED=1
}
apt_install() {
  local missing=() p
  for p in "$@"; do pkg_installed "$p" || missing+=("$p"); done
  [ ${#missing[@]} -eq 0 ] && return 0
  log "installing: ${missing[*]}"
  apt_update_once
  if [ "$DRY_RUN" = 1 ]; then run apt-get install -y "${missing[@]}"; else DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" install -y -qq "${missing[@]}" >/dev/null; fi
}

step_packages() {
  log "base packages"
  apt_install ca-certificates curl gnupg sudo openssh-server ufw fail2ban unattended-upgrades jq tzdata
}

step_sshd_service() {
  # Make sure sshd is actually reachable (socket-activated on Ubuntu 22.10+/24.04).
  if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
    run systemctl start ssh.socket
  else
    run systemctl enable --now ssh
  fi
}

current_tz() {
  local tz
  tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  [ -n "$tz" ] || tz=$(cat /etc/timezone 2>/dev/null || true)
  printf '%s' "$tz"
}

step_timezone() {
  if [ "$(current_tz)" = "$TIMEZONE" ]; then log "time zone already $TIMEZONE"; return 0; fi
  log "time zone -> $TIMEZONE"
  if [ "$DRY_RUN" = 1 ]; then run timedatectl set-timezone "$TIMEZONE"; return 0; fi
  [ -e "/usr/share/zoneinfo/$TIMEZONE" ] || die "unknown time zone: $TIMEZONE"
  timedatectl set-timezone "$TIMEZONE" 2>/dev/null || ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
  printf '%s\n' "$TIMEZONE" >/etc/timezone
}

ADMIN_KEY_COUNT=0
step_admin_user() {
  log "admin user '$ADMIN_USER'"
  if id "$ADMIN_USER" >/dev/null 2>&1; then
    log "user exists"
  else
    run adduser --disabled-password --gecos "" "$ADMIN_USER"
  fi
  run usermod -aG sudo "$ADMIN_USER"

  if [ "$SUDO_NOPASSWD" = yes ]; then
    write_file "/etc/sudoers.d/90-vsk-$ADMIN_USER" 0440 root:root visudo -cf \
      <<<"$ADMIN_USER ALL=(ALL) NOPASSWD:ALL"
  fi

  local home ak existing candidates merged
  home=$(getent passwd "$ADMIN_USER" | cut -d: -f6 || true)
  home=${home:-/home/$ADMIN_USER}
  ak="$home/.ssh/authorized_keys"
  existing=$(normalise_keys "$ak")
  candidates=$(valid_keys /root/.ssh/authorized_keys)
  if [ -n "$SSH_KEY_FILE" ]; then
    [ -r "$SSH_KEY_FILE" ] || die "SSH_KEY_FILE not readable: $SSH_KEY_FILE"
    candidates=$(printf '%s\n%s\n' "$candidates" "$(valid_keys "$SSH_KEY_FILE")")
  fi
  merged=$(printf '%s\n%s\n' "$existing" "$candidates" | awk 'NF && !seen[$1 " " $2]++')
  ADMIN_KEY_COUNT=$(printf '%s\n' "$merged" | awk 'NF' | wc -l)

  if [ "$ADMIN_KEY_COUNT" -eq 0 ]; then
    warn "no SSH public key found for $ADMIN_USER (root has none and SSH_KEY_FILE is unset)"
    return 0
  fi
  run install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$home/.ssh"
  write_file "$ak" 0600 "$ADMIN_USER:$ADMIN_USER" <<<"$merged"
  log "$ADMIN_KEY_COUNT SSH key(s) authorised for $ADMIN_USER"
}

in_container() {
  local v
  v=$(systemd-detect-virt --container 2>/dev/null || true)
  [ -n "$v" ] && [ "$v" != none ]
}

step_swap() {
  if [ "$SWAP_SIZE" = 0 ]; then log "swap: none requested"; return 0; fi
  if in_container; then warn "swap: skipped inside a container"; return 0; fi
  local active
  active=$(swapon --show=NAME --noheadings 2>/dev/null || true)
  if [ -n "$active" ] || grep -q '^/swapfile' /etc/fstab 2>/dev/null; then
    log "swap already configured"; return 0
  fi
  local n=${SWAP_SIZE%[MG]} unit=${SWAP_SIZE: -1} mb
  if [ "$unit" = G ]; then mb=$((n * 1024)); else mb=$n; fi
  log "creating $SWAP_SIZE swap file"
  if [ "$DRY_RUN" = 1 ]; then run fallocate -l "${mb}M" /swapfile; return 0; fi
  [ ! -e /swapfile ] || die "/swapfile exists but is not active; remove it or configure swap yourself"
  fallocate -l "${mb}M" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count="$mb" status=none
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  printf '/swapfile none swap sw 0 0\n' >>/etc/fstab
}

step_firewall() {
  log "firewall (ufw), mode=$MODE"
  run ufw default deny incoming
  run ufw default allow outgoing
  if [ "$SSH_PORT" = 22 ]; then run ufw allow OpenSSH; else run ufw allow "${SSH_PORT}/tcp"; fi
  if [ "$MODE" = tunnel ]; then
    local r rules=""
    [ "$DRY_RUN" = 1 ] || rules=$(ufw status 2>/dev/null || true)
    for r in 80/tcp 443/tcp 443/udp; do
      if grep -q "^$r " <<<"$rules"; then run ufw delete allow "$r"; fi
    done
  else
    run ufw allow 80/tcp
    run ufw allow 443/tcp
    run ufw allow 443/udp
  fi
  run ufw --force enable
}

step_fail2ban() {
  log "fail2ban"
  write_file /etc/fail2ban/jail.d/10-vsk.local 0644 root:root <<EOF
# Managed by vps-starter-kit bootstrap.sh
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
port    = $SSH_PORT
backend = systemd
EOF
  local changed=$FILE_CHANGED
  run systemctl enable fail2ban
  if [ "$changed" = 1 ]; then run systemctl restart fail2ban; else run systemctl start fail2ban; fi
}

step_upgrades() {
  log "unattended-upgrades"
  write_file /etc/apt/apt.conf.d/20auto-upgrades 0644 root:root <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  run systemctl enable --now unattended-upgrades
}

DOCKER_DESIRED='{"log-driver":"json-file","log-opts":{"max-size":"10m","max-file":"3"}}'
DAEMON_CHANGED=0
step_docker_config() {
  log "docker daemon.json (log cap 10m x3)"
  local f=/etc/docker/daemon.json merged=""
  run install -d -m 755 /etc/docker
  if ! command -v jq >/dev/null 2>&1; then
    [ "$DRY_RUN" = 1 ] || die "jq is required but missing"
    merged=$DOCKER_DESIRED   # dry run on a fresh machine: jq not installed yet
  elif [ -s "$f" ]; then
    jq -e . "$f" >/dev/null 2>&1 || die "$f is not valid JSON; fix it and re-run"
    merged=$(jq -S --argjson d "$DOCKER_DESIRED" '. * $d' "$f")
    if [ "$DRY_RUN" != 1 ] && [ "$(jq -S . "$f")" != "$merged" ]; then
      cp -n "$f" "$f.bak" 2>/dev/null || true
    fi
  else
    merged=$(jq -S . <<<"$DOCKER_DESIRED")
  fi
  write_file "$f" 0644 root:root <<<"$merged"
  DAEMON_CHANGED=$FILE_CHANGED
}

step_docker_install() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    log "docker + compose plugin already installed"
    return 0
  fi
  log "installing Docker from the official repository"
  run install -m 0755 -d /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/docker.asc ]; then
    run curl -fsSL "https://download.docker.com/linux/$OS_ID/gpg" -o /etc/apt/keyrings/docker.asc
    run chmod a+r /etc/apt/keyrings/docker.asc
  fi
  write_file /etc/apt/sources.list.d/docker.list 0644 root:root <<EOF
deb [arch=$ARCH signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$OS_ID $OS_CODENAME stable
EOF
  [ "$FILE_CHANGED" = 1 ] && APT_UPDATED=0
  if command -v docker >/dev/null 2>&1; then
    apt_install docker-compose-plugin docker-buildx-plugin
  else
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
}

step_docker_run() {
  run systemctl enable --now docker
  if [ "$DAEMON_CHANGED" = 1 ] && [ "$DRY_RUN" != 1 ] && systemctl is-active --quiet docker; then
    warn "daemon.json changed: restarting Docker (running containers restart briefly)"
    systemctl restart docker
  fi
  run usermod -aG docker "$ADMIN_USER"
  if [ "$DRY_RUN" = 1 ]; then run docker network create web; return 0; fi

  for _ in $(seq 1 30); do docker info >/dev/null 2>&1 && break; sleep 1; done
  docker info >/dev/null 2>&1 || die "Docker daemon did not start (see: journalctl -u docker)"
  if docker network inspect web >/dev/null 2>&1; then
    log "docker network 'web' exists"
  else
    docker network create web >/dev/null
    log "created docker network 'web'"
  fi
}

# SSH hardening is deliberately the LAST step so an earlier failure never changes SSH.
step_ssh() {
  local conf=/etc/ssh/sshd_config.d/00-hardening.conf
  if [ "$ADMIN_KEY_COUNT" -eq 0 ]; then
    warn "SSH NOT hardened: $ADMIN_USER has no SSH key, so root login and passwords stay enabled."
    warn "Add a key (put one in /root/.ssh/authorized_keys or set SSH_KEY_FILE) and re-run this script."
    return 0
  fi
  log "SSH hardening ($conf)"
  if [ "$DRY_RUN" != 1 ]; then
    grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config ||
      die "/etc/ssh/sshd_config does not Include sshd_config.d; refusing to continue"
    [ -d /etc/ssh/sshd_config.d ] || install -d -m 755 /etc/ssh/sshd_config.d
  fi
  local content port_line=""
  [ "$SSH_PORT" = 22 ] || port_line="Port $SSH_PORT"
  content="# Managed by vps-starter-kit bootstrap.sh - edits here are overwritten on re-run.
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitEmptyPasswords no
MaxAuthTries 3
X11Forwarding no"
  [ -z "$port_line" ] || content="$content
$port_line"

  local prev=""
  if [ -f "$conf" ]; then prev=$(mktemp); cp "$conf" "$prev"; fi
  write_file "$conf" 0644 root:root <<<"$content"
  local changed=$FILE_CHANGED
  if [ "$DRY_RUN" = 1 ]; then
    run systemctl reload ssh
    SSH_HARDENED=yes; [ -z "$prev" ] || rm -f "$prev"; return 0
  fi
  install -d -m 755 /run/sshd   # sshd -t needs it; absent while ssh.socket activation is idle
  if ! sshd -t; then
    err "sshd -t failed; restoring previous SSH configuration"
    if [ -n "$prev" ]; then cp "$prev" "$conf"; else rm -f "$conf"; fi
    die "SSH configuration invalid (nothing was reloaded)"
  fi
  [ -z "$prev" ] || rm -f "$prev"
  local eff
  eff=$(sshd -T)
  { grep -qi '^permitrootlogin no' <<<"$eff" && grep -qi '^passwordauthentication no' <<<"$eff"; } ||
    die "effective sshd config does not show root/password login disabled; another file overrides ours"
  if [ "$changed" = 1 ]; then
    if [ "$SSH_PORT" != 22 ] && systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
      # Ubuntu 22.10+/24.04: socket activation ignores Port; use the plain service instead.
      systemctl disable --now ssh.socket
      systemctl enable ssh.service 2>/dev/null || systemctl enable ssh
      systemctl restart ssh
    elif [ "$SSH_PORT" != 22 ]; then
      systemctl restart ssh
    elif systemctl is-active --quiet ssh 2>/dev/null; then
      systemctl reload ssh
    elif systemctl is-active --quiet sshd 2>/dev/null; then
      systemctl reload sshd
    fi   # else: socket-activated and idle - the next connection reads the new config
  fi
  SSH_HARDENED=yes
}

summary() {
  echo >&2
  if [ "$DRY_RUN" = 1 ]; then log "dry run finished - nothing was changed"; else log "bootstrap finished"; fi
  cat >&2 <<EOF
  admin user  : $ADMIN_USER   (sudo, docker; key login only)
  SSH port    : $SSH_PORT
  SSH hardened: $SSH_HARDENED
  mode        : $MODE

  IMPORTANT: before closing this session, open a SECOND terminal and check:
      ssh -p $SSH_PORT $ADMIN_USER@<server-address>
  If that fails, fix it from this session (see README "Lockout recovery").
EOF
  if [ "$SSH_PORT" != 22 ]; then
    warn "SSH moved to port $SSH_PORT. Port 22 stays open in ufw until you run: ufw delete allow OpenSSH"
  fi
  warn "Docker-published ports bypass ufw. Publish only what you mean to (Caddy: 80/443)."
}

main() {
  load_config
  if [ "$DRY_RUN" = 1 ]; then warn "DRY RUN: no changes will be made"; else require_root; fi
  detect_os
  log "$OS_ID $OS_VERSION ($ARCH)"
  step_packages
  step_sshd_service
  step_timezone
  step_admin_user
  step_swap
  step_firewall
  step_fail2ban
  step_upgrades
  step_docker_config
  step_docker_install
  step_docker_run
  step_ssh
  summary
}

main
