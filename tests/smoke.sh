#!/usr/bin/env bash
# Smoke test for bootstrap.sh inside a systemd-enabled container.
# Usage: tests/smoke.sh [--image ubuntu:24.04] [--platform linux/arm64] [--keep]
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

IMAGE=ubuntu:24.04; PLATFORM=""; KEEP=0
while [ $# -gt 0 ]; do
  case $1 in
    --image) IMAGE=$2; shift ;;
    --platform) PLATFORM=$2; shift ;;
    --keep) KEEP=1 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac; shift
done
[ "$KEEP" = 1 ] || trap ctr_cleanup EXIT

NAME="vsk-smoke-$(printf '%s' "$IMAGE${PLATFORM:+-$PLATFORM}" | tr -c 'a-z0-9' '-')"
section "start $IMAGE ${PLATFORM:-native}"
ctr_start "$NAME" "$IMAGE" "$PLATFORM" || { echo "cannot start container"; exit 1; }
ctr_copy_repo

# throwaway key pair (private half is only used inside the container for login tests)
KEYDIR=$(mktemp -d); ssh-keygen -q -t ed25519 -N '' -C vsk-test -f "$KEYDIR/id" 
PUB=$(cat "$KEYDIR/id.pub")
cxi tee /root/test_key >/dev/null <"$KEYDIR/id"; cx chmod 600 /root/test_key

cfg() { # cfg KEY=VAL ... -> config.env
  printf '%s\n' "$@" | cxi tee /opt/vps-starter-kit/config.env >/dev/null
}
BOOT="/opt/vps-starter-kit/bootstrap.sh"
BASECFG=(ADMIN_USER=admin TIMEZONE=Europe/Berlin SWAP_SIZE=0 SSH_PORT=22 MODE=public)

# ---- 1. dry-run changes nothing ------------------------------------------
section "dry-run"
cx mkdir -p /root/.ssh
printf '%s\n' "$PUB" | cxi tee /root/.ssh/authorized_keys >/dev/null
cfg "${BASECFG[@]}"
cxs 'touch /tmp/marker; sleep 1'
OUT=$(cx "$BOOT" --dry-run 2>&1); RC=$?
check_eq "dry-run exits 0" 0 "$RC"
check_has "dry-run prints planned actions" "[dry-run]" "$OUT"
CHANGED=$(cxs "find /etc /home /root /var/lib/dpkg /var/lib/docker /usr/local /opt -xdev -type f -newer /tmp/marker -not -path '/opt/vps-starter-kit/*' 2>/dev/null | grep -v -e '^/root/.bash_history' | head")
check_eq "dry-run modified no files" "" "$CHANGED"
check_not "dry-run created no admin user" cx id admin
check_not "dry-run installed no ufw" cx dpkg -s ufw
check_not "dry-run installed no docker" cx dpkg -s docker-ce

# ---- 2. refuses bad input ---------------------------------------------------
section "input validation"
cfg ADMIN_USER=root
check_not "rejects ADMIN_USER=root" cx "$BOOT" --dry-run
cfg ADMIN_USER=admin SSH_PORT=99999
check_not "rejects invalid SSH_PORT" cx "$BOOT" --dry-run
cfg ADMIN_USER=admin SWAP_SIZE=lots
check_not "rejects invalid SWAP_SIZE" cx "$BOOT" --dry-run
check_not "fails without config.env" cx "$BOOT" --dry-run --config /nonexistent
cx rm -f /opt/vps-starter-kit/config.env

# ---- 3. first real run: root has NO key -> must not lock SSH -----------------
section "real run without any key (must not harden SSH)"
cx rm -f /root/.ssh/authorized_keys
cfg "${BASECFG[@]}"
OUT=$(cx "$BOOT" 2>&1); RC=$?
check_eq "bootstrap exits 0 (no key)" 0 "$RC"
check_has "warns that SSH was left unlocked" "NOT hardened" "$OUT"
check_not "no hardening file without a key" cx test -e /etc/ssh/sshd_config.d/00-hardening.conf

# ---- 4. second run: root has a key with a forced-command prefix -------------
section "real run with key"
printf 'no-port-forwarding,command="echo Please login as admin" %s\n' "$PUB" | cxi tee /root/.ssh/authorized_keys >/dev/null
OUT=$(cx "$BOOT" 2>&1); RC=$?
check_eq "bootstrap exits 0" 0 "$RC"
check "admin user exists" cx id admin
check "admin in sudo group" cxs 'id -nG admin | tr " " "\n" | grep -qx sudo'
check "admin in docker group" cxs 'id -nG admin | tr " " "\n" | grep -qx docker'
check "admin has no usable password" cxs "[ \"\$(passwd -S admin | cut -d\" \" -f2)\" != P ]"
AK=$(cx cat /home/admin/.ssh/authorized_keys)
check_has "admin authorized_keys has the key" "$(printf '%s' "$PUB" | cut -d' ' -f2)" "$AK"
check_lacks "forced-command options stripped" "command=" "$AK"
check_eq "authorized_keys perms 600" 600 "$(cx stat -c %a /home/admin/.ssh/authorized_keys)"
check_eq "home .ssh perms 700" 700 "$(cx stat -c %a /home/admin/.ssh)"
HARD=$(cx cat /etc/ssh/sshd_config.d/00-hardening.conf)
check_has "hardening: PermitRootLogin no" "PermitRootLogin no" "$HARD"
check_has "hardening: PasswordAuthentication no" "PasswordAuthentication no" "$HARD"
check "sshd -t passes" cx sshd -t
EFF=$(cx sshd -T)
check_has "effective permitrootlogin no" "permitrootlogin no" "$EFF"
check_has "effective passwordauthentication no" "passwordauthentication no" "$EFF"
check_eq "timezone set" Europe/Berlin "$(cxs 'timedatectl show -p Timezone --value')"
UFW=$(cx ufw status verbose)
check_has "ufw active" "Status: active" "$UFW"
check_has "ufw default deny incoming" "deny (incoming)" "$UFW"
check_has "ufw allows OpenSSH" "22/tcp" "$UFW"
check_has "ufw allows 80/tcp" "80/tcp" "$UFW"
check_has "ufw allows 443/tcp" "443/tcp" "$UFW"
check_has "ufw allows 443/udp" "443/udp" "$UFW"
check "fail2ban sshd jail running" cx fail2ban-client status sshd
check "unattended-upgrades enabled" cxs 'apt-config dump | grep -q "APT::Periodic::Unattended-Upgrade \"1\""'
check "unattended-upgrades service enabled" cxs 'systemctl is-enabled unattended-upgrades'
check "docker installed" cx docker --version
check "docker compose plugin installed" cx docker compose version
DJ=$(cx cat /etc/docker/daemon.json)
check_has "daemon.json max-size 10m" '"max-size": "10m"' "$DJ"
check_has "daemon.json max-file 3" '"max-file": "3"' "$DJ"
check "docker network web exists" cx docker network inspect web
check "docker daemon active" cx systemctl is-active docker
check "real ssh login as admin works" cxs 'ssh -i /root/test_key -o StrictHostKeyChecking=no -o BatchMode=yes admin@127.0.0.1 true'
check_not "root ssh login refused" cxs 'ssh -i /root/test_key -o StrictHostKeyChecking=no -o BatchMode=yes root@127.0.0.1 true'
check "sudo works for admin (no password)" cxs 'su admin -c "sudo -n true"'

# ---- 5. idempotency -----------------------------------------------------------
section "idempotency (re-run)"
SNAP1=$(cxs 'ufw status numbered; getent passwd admin; id admin; md5sum /etc/ssh/sshd_config.d/00-hardening.conf /etc/docker/daemon.json /home/admin/.ssh/authorized_keys /etc/fail2ban/jail.d/*.local /etc/apt/apt.conf.d/20auto-upgrades; docker network ls --format "{{.Name}}" | sort')
OUT=$(cx "$BOOT" 2>&1); RC=$?
check_eq "second run exits 0" 0 "$RC"
SNAP2=$(cxs 'ufw status numbered; getent passwd admin; id admin; md5sum /etc/ssh/sshd_config.d/00-hardening.conf /etc/docker/daemon.json /home/admin/.ssh/authorized_keys /etc/fail2ban/jail.d/*.local /etc/apt/apt.conf.d/20auto-upgrades; docker network ls --format "{{.Name}}" | sort')
check_eq "state identical after re-run" "$SNAP1" "$SNAP2"
check_eq "exactly one admin_ keys line" 1 "$(cx grep -c . /home/admin/.ssh/authorized_keys)"
check_eq "single 'web' network" 1 "$(cxs 'docker network ls --format "{{.Name}}" | grep -cx web')"

# ---- 6. custom SSH port + tunnel mode ------------------------------------------
section "custom ssh port 2222 + tunnel mode"
cfg ADMIN_USER=admin TIMEZONE=Europe/Berlin SWAP_SIZE=0 SSH_PORT=2222 MODE=tunnel
OUT=$(cx "$BOOT" 2>&1); RC=$?
check_eq "port-change run exits 0" 0 "$RC"
check "sshd listens on 2222" cxs 'exec 3<>/dev/tcp/127.0.0.1/2222'
check "login on 2222 works" cxs 'ssh -p 2222 -i /root/test_key -o StrictHostKeyChecking=no -o BatchMode=yes admin@127.0.0.1 true'
UFW=$(cx ufw status)
check_has "ufw allows 2222/tcp" "2222/tcp" "$UFW"
check_lacks "tunnel mode: ufw closed 80/tcp" "80/tcp" "$UFW"
check_lacks "tunnel mode: ufw closed 443/tcp" "443/tcp" "$UFW"

summary
