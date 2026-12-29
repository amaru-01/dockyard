#!/usr/bin/env bash
# Integration tests for install.sh in throw-away systemd containers.
# Usage: tests/install-tests.sh <scenario> [--keep]
#   unsupported   Fedora / old Ubuntu / no-bash shells stop cleanly
#   ubuntu24      piped flags + --yes, dry-run, missing values, local TLS stack,
#                 re-run, tunnel mode, local-by-IP mode
#   ubuntu22-pty  interactive run through a pseudo-terminal (expect)
#   debian-public Debian 12: prerequisites, public mode config, address warning
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCENARIO=${1:-}; KEEP=0; [ "${2:-}" = --keep ] && KEEP=1
[ -n "$SCENARIO" ] || { sed -n '2,9p' "${BASH_SOURCE[0]}"; exit 2; }
[ "$KEEP" = 1 ] || trap ctr_cleanup EXIT

PW='correct-horse-battery'
SRC=file:///srv/vsk-repo

new_key() { KEYDIR=$(mktemp -d); ssh-keygen -q -t ed25519 -N '' -C vsk-test -f "$KEYDIR/id"; PUB=$(cat "$KEYDIR/id.pub"); }
prep() { # prep NAME IMAGE [with-root-key]
  ctr_start "$1" "$2" || { echo "cannot start $2"; exit 1; }
  ctr_copy_git_repo
  cxi tee /root/install.sh >/dev/null <"$REPO_DIR/install.sh"
  printf '%s\n' "$PW" | cxi tee /root/pw >/dev/null; cx chmod 600 /root/pw
  printf 'dummy-tunnel-token-0123456789abcdef-ABCDEF\n' | cxi tee /root/token >/dev/null; cx chmod 600 /root/token
  new_key
  cxi tee /root/test_key >/dev/null <"$KEYDIR/id"; cx chmod 600 /root/test_key
  if [ "${3:-}" = with-root-key ]; then
    cx mkdir -p /root/.ssh; printf '%s\n' "$PUB" | cxi tee /root/.ssh/authorized_keys >/dev/null
  fi
}
# inst ARGS... : the one-liner shape, piped into bash inside the container
inst() { cxs "VSK_REPO_URL=$SRC VSK_SKIP_IP_CHECK=${IPCHK:-1} bash -s -- $* < /root/install.sh 2>&1"; }
instp() { cxs "cat /root/install.sh | VSK_REPO_URL=$SRC VSK_SKIP_IP_CHECK=${IPCHK:-1} bash -s -- $* 2>&1"; }
snapshot() { cxs 'getent passwd | md5sum; ls /opt | md5sum; ls /etc/ssh/sshd_config.d | md5sum; dpkg -l | wc -l; ls /etc/sudoers.d | md5sum'; }

# ----------------------------------------------------------------------------------
scenario_unsupported() {
  section "unsupported systems stop cleanly"
  local out rc img
  for img in fedora:latest ubuntu:20.04; do
    out=$(docker run --rm -i "$img" bash -s -- --yes --domain example.com <"$REPO_DIR/install.sh" 2>&1); rc=$?
    check_eq "$img: non-zero exit" 1 "$rc"
    check_has "$img: says not supported" "Not supported" "$out"
    check_has "$img: says nothing was changed" "Nothing was changed" "$out"
  done
  out=$(docker run --rm -i alpine:latest sh -s <"$REPO_DIR/install.sh" 2>&1); rc=$?
  check_eq "alpine sh: non-zero exit" 1 "$rc"
  check_has "alpine sh: tells you to use bash" "must be run with bash" "$out"
  # 32-bit userland (e.g. Raspberry Pi OS 32-bit): a dpkg shim reports armhf, so this runs without QEMU
  out=$(docker run --rm -i debian:12 bash -c 'printf "#!/bin/sh\necho armhf\n" >/usr/local/bin/dpkg; chmod +x /usr/local/bin/dpkg; bash -s -- --yes --domain example.com' <"$REPO_DIR/install.sh" 2>&1); rc=$?
  check_eq "32-bit userland (armhf): non-zero exit" 1 "$rc"
  check_has "32-bit userland: not supported" "Not supported" "$out"
  check_has "32-bit userland: names the architecture" "armhf" "$out"
}

# ----------------------------------------------------------------------------------
scenario_ubuntu24() {
  prep vsk-inst-u24 ubuntu:24.04 with-root-key
  local out rc snap1

  section "--help and bad flags"
  out=$(inst --help); check_has "--help lists --dozzle-password-file" "--dozzle-password-file" "$out"
  out=$(inst --bogus); rc=$?; check_has "unknown flag rejected" "unknown option" "$out"

  section "--yes with missing values fails clearly and changes nothing"
  snap1=$(snapshot)
  out=$(inst --yes); rc=$?
  check_eq "exit code non-zero" 1 "$rc"
  check_has "names --domain" "--domain" "$out"
  check_has "names --email" "--email" "$out"
  check_has "names the password file" "--dozzle-password-file" "$out"
  check_eq "system unchanged" "$snap1" "$(snapshot)"

  section "--dry-run changes nothing"
  out=$(inst --yes --dry-run --mode local --domain app.home.arpa --dozzle-password-file /root/pw --timezone Europe/Berlin --swap 0); rc=$?
  check_eq "dry-run exit 0" 0 "$rc"
  check_has "dry-run prints plan" "DRY RUN" "$out"
  check_lacks "dry-run never prints the password" "$PW" "$out"
  check_eq "system unchanged after dry-run" "$snap1" "$(snapshot)"
  check_not "no clone made" cx test -e /opt/dockyard

  section "piped one-liner: flags + --yes, local mode (tls internal)"
  out=$(instp --yes --mode local --domain app.home.arpa --dozzle-password-file /root/pw --timezone Europe/Berlin --swap 0 --user deploy); rc=$?
  printf '%s\n' "$out" | tail -25
  check_eq "install exit 0" 0 "$rc"
  check_lacks "installer output never contains the password" "$PW" "$out"
  check "user deploy exists" cx id deploy
  check "deploy in docker group" cxs 'id -nG deploy | tr " " "\n" | grep -qx docker'
  check "repo cloned" cx test -d /opt/dockyard/.git
  check "config.env written" cx test -f /opt/dockyard/config.env
  check_eq "caddy/.env mode 600" 600 "$(cx stat -c %a /opt/dockyard/caddy/.env)"
  check_eq "caddy/.env owned by deploy" deploy "$(cx stat -c %U /opt/dockyard/caddy/.env)"
  check "caddy/.env holds a bcrypt hash" cxs "grep -Eq \"^DOZZLE_HASH='[\$]2[aby][\$]\" /opt/dockyard/caddy/.env"
  check "caddy/.env: tls internal" cxs "grep -q '^TLS_DIRECTIVE=tls internal' /opt/dockyard/caddy/.env"
  LEAKS=$(docker exec "$CTR" grep -rIl -F -- "$PW" /opt /root /etc /home /var/tmp /tmp 2>/dev/null | grep -v -e '^/root/pw$' -e '^/root/install.sh$' -e '^/root/.bash_history$' -e '^/opt/dockyard/tests/' || true)
  check_eq "plain-text password is nowhere on disk (leaks: ${LEAKS:-none})" "" "$LEAKS"
  check "caddy container running" cxs "[ \"\$(docker inspect -f '{{.State.Running}}' caddy)\" = true ]"
  check "dozzle container running" cxs "[ \"\$(docker inspect -f '{{.State.Running}}' dozzle-dozzle-1)\" = true ]"
  check "example-app container running" cxs "[ \"\$(docker inspect -f '{{.State.Running}}' example-app-example-app-1)\" = true ]"
  check "dozzle publishes no host ports" cxs "[ -z \"\$(docker port dozzle-dozzle-1)\" ]"
  check "example-app publishes no host ports" cxs "[ -z \"\$(docker port example-app-example-app-1)\" ]"
  check_eq "example-app memory limit 128M" 134217728 "$(cx docker inspect -f '{{.HostConfig.Memory}}' example-app-example-app-1)"
  check_eq "example-app restart policy" unless-stopped "$(cx docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' example-app-example-app-1)"
  check_eq "example-app log cap 10m" 10m "$(cx docker inspect -f '{{index .HostConfig.LogConfig.Config "max-size"}}' example-app-example-app-1)"
  check "caddy, dozzle, app share network web" cxs "[ \"\$(docker network inspect web -f '{{len .Containers}}')\" -ge 3 ]"
  sleep 5
  APP=$(cxs 'curl -sk --resolve app.home.arpa:443:127.0.0.1 https://app.home.arpa/')
  check_has "app answers over HTTPS (whoami output)" "Hostname:" "$APP"
  CERT=$(cxs 'curl -vsk --resolve app.home.arpa:443:127.0.0.1 https://app.home.arpa/ 2>&1 >/dev/null | grep -i issuer')
  check_has "certificate issued by Caddy's internal CA" "Caddy Local Authority" "$CERT"
  check_eq "Dozzle without credentials -> 401" 401 "$(cxs "curl -sk -o /dev/null -w '%{http_code}' --resolve logs.app.home.arpa:443:127.0.0.1 https://logs.app.home.arpa/")"
  check_eq "Dozzle with wrong password -> 401" 401 "$(cxs "curl -sk -o /dev/null -w '%{http_code}' -u admin:wrong-password-1 --resolve logs.app.home.arpa:443:127.0.0.1 https://logs.app.home.arpa/")"
  check_eq "Dozzle with the password -> 200" 200 "$(cxs "curl -sk -o /dev/null -w '%{http_code}' -u admin:$PW --resolve logs.app.home.arpa:443:127.0.0.1 https://logs.app.home.arpa/")"
  check "ufw allows 443/tcp (local mode)" cxs 'ufw status | grep -q "443/tcp"'
  check "SSH hardened by the installer" cx test -f /etc/ssh/sshd_config.d/00-hardening.conf
  check "real ssh login as deploy" cxs 'ssh -i /root/test_key -o StrictHostKeyChecking=no -o BatchMode=yes deploy@127.0.0.1 true'
  check_not "root ssh login refused" cxs 'ssh -i /root/test_key -o StrictHostKeyChecking=no -o BatchMode=yes root@127.0.0.1 true'

  section "re-run of the same one-liner (idempotent)"
  out=$(instp --yes --mode local --domain app.home.arpa --dozzle-password-file /root/pw --timezone Europe/Berlin --swap 0 --user deploy); rc=$?
  check_eq "re-run exit 0" 0 "$rc"
  check_eq "still exactly one caddy" 1 "$(cxs 'docker ps --filter name=^caddy$ -q | wc -l')"
  check_eq "Dozzle with the password still -> 200" 200 "$(cxs "curl -sk -o /dev/null -w '%{http_code}' -u admin:$PW --resolve logs.app.home.arpa:443:127.0.0.1 https://logs.app.home.arpa/")"

  section "tunnel mode: ufw SSH only, Caddy plain HTTP, no published ports, token never echoed"
  out=$(instp --yes --mode tunnel --domain example.com --dozzle-password-file /root/pw --tunnel-token-file /root/token --user deploy --timezone Europe/Berlin --swap 0); rc=$?
  printf '%s\n' "$out" | tail -12
  check_eq "tunnel install exit 0" 0 "$rc"
  check_lacks "token not echoed" "dummy-tunnel-token" "$out"
  UFW=$(cx ufw status)
  check_has "ufw still allows SSH" "OpenSSH" "$UFW"
  check_lacks "ufw: 80 closed" "80/tcp" "$UFW"
  check_lacks "ufw: 443 closed" "443/tcp" "$UFW"
  check "caddy publishes no host ports" cxs "[ -z \"\$(docker port caddy)\" ]"
  check_eq "cloudflared/.env mode 600" 600 "$(cx stat -c %a /opt/dockyard/cloudflared/.env)"
  check "cloudflared/.env has the token" cxs 'grep -q "^TUNNEL_TOKEN=dummy-tunnel-token" /opt/dockyard/cloudflared/.env'
  check "cloudflared container exists and is attached to web" cxs "docker inspect cloudflared-cloudflared-1 -f '{{range \$k,\$v := .NetworkSettings.Networks}}{{\$k}} {{end}}' | grep -qw web"
  check "caddy/.env uses http:// hosts" cxs "grep -q '^APP_DOMAIN=http://example.com' /opt/dockyard/caddy/.env"
  check "caddy/.env pulls the tunnel override" cxs "grep -q '^COMPOSE_FILE=docker-compose.yml:docker-compose.tunnel.yml' /opt/dockyard/caddy/.env"
  sleep 5
  APP=$(cxs "docker exec caddy wget -qO- --header='Host: example.com' http://localhost:80/")
  check_has "Caddy serves the app over plain HTTP inside web" "Hostname:" "$APP"
  check_eq "Dozzle over tunnel path without credentials -> 401" 401 "$(cxs "docker exec caddy wget -S -qO /dev/null --header='Host: logs.example.com' http://localhost:80/ 2>&1 | awk '/HTTP\\//{print \$2}' | head -1")"
  check "bash history/env: token absent from process list" bash -c "! docker exec $CTR ps aux | grep -q dummy-tunnel-token"

  section "local mode by IP (plain HTTP, logs on :8081)"
  out=$(instp --yes --mode local --domain 127.0.0.1 --dozzle-password-file /root/pw --user deploy --timezone Europe/Berlin --swap 0); rc=$?
  check_eq "ip-mode install exit 0" 0 "$rc"
  sleep 5
  check_has "app answers on http://IP" "Hostname:" "$(cxs 'curl -s http://127.0.0.1/')"
  check_eq "logs on :8081 -> 401" 401 "$(cxs "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8081/")"
  check_eq "logs on :8081 with password -> 200" 200 "$(cxs "curl -s -o /dev/null -w '%{http_code}' -u admin:$PW http://127.0.0.1:8081/")"
  check "ufw allows 8081" cxs 'ufw status | grep -q 8081/tcp'
}

# ----------------------------------------------------------------------------------
scenario_pty() {
  prep vsk-inst-u22 ubuntu:22.04
  cx apt-get update -qq >/dev/null 2>&1; cx env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq expect >/dev/null 2>&1
  check "expect installed in test container" cx which expect
  section "interactive run through a pseudo-terminal (stdin is a pipe, prompts use /dev/tty)"
  local snap1; snap1=$(snapshot)

  # run 1: answer everything, then say N at the confirmation -> nothing changes
  cxi tee /root/run1.exp >/dev/null <<EOF
set timeout 120
spawn bash -c "cat /root/install.sh | VSK_REPO_URL=$SRC VSK_SKIP_IP_CHECK=1 bash"
expect "Mode:"; send "bogus\r"
expect "not a valid value"; expect "Mode:"; send "local\r"
expect "Domain or IP"; send "not a domain!\r"
expect "not a valid value"; expect "Domain or IP"; send "app.home.arpa\r"
expect "Logs hostname"; send "\r"
expect "password, 8+ characters"; send "short\r"
expect "not a valid value"; expect "password, 8+ characters"; send "$PW\r"
expect "Repeat:"; send "$PW\r"
expect "Admin user name"; send "\r"
expect "Time zone"; send "\r"
expect "Swap size"; send "0\r"
expect "Paste your SSH PUBLIC key"; send "$PUB\r"
expect "Proceed?"; send "n\r"
expect "Aborted"
expect eof
catch wait result
exit [lindex \$result 3]
EOF
  OUT1=$(cx expect -f /root/run1.exp 2>&1); RC1=$?
  check_eq "answering N exits 1" 1 "$RC1"
  check_has "re-prompted on invalid mode" "not a valid value" "$OUT1"
  check_lacks "typed password was not echoed" "$PW" "$OUT1"
  check_has "summary shown before asking" "Plan" "$OUT1"
  check_eq "nothing changed after N" "$snap1" "$(snapshot)"

  # run 2: same answers, custom user and time zone, then y
  cxi tee /root/run2.exp >/dev/null <<EOF
set timeout 1500
spawn bash -c "cat /root/install.sh | VSK_REPO_URL=$SRC VSK_SKIP_IP_CHECK=1 bash"
expect "Mode:"; send "local\r"
expect "Domain or IP"; send "app.home.arpa\r"
expect "Logs hostname"; send "\r"
expect "password, 8+ characters"; send "$PW\r"
expect "Repeat:"; send "$PW\r"
expect "Admin user name"; send "deploy\r"
expect "Time zone"; send "Europe/Berlin\r"
expect "Swap size"; send "0\r"
expect "Paste your SSH PUBLIC key"; send "$PUB\r"
expect "Proceed?"; send "y\r"
expect "Next steps"
expect eof
catch wait result
exit [lindex \$result 3]
EOF
  OUT2=$(cx expect -f /root/run2.exp 2>&1); RC2=$?
  printf '%s\n' "$OUT2" | tail -15
  check_eq "interactive install exit 0" 0 "$RC2"
  check_lacks "password never shown on the terminal" "$PW" "$OUT2"
  check "custom admin user created" cx id deploy
  check_eq "time zone applied" Europe/Berlin "$(cxs 'timedatectl show -p Timezone --value')"
  check "pasted key authorised for deploy" cxs "grep -q '$(printf '%s' "$PUB" | cut -d' ' -f2)' /home/deploy/.ssh/authorized_keys"
  check "real ssh login as deploy" cxs 'ssh -i /root/test_key -o StrictHostKeyChecking=no -o BatchMode=yes deploy@127.0.0.1 true'
  sleep 5
  check_eq "Dozzle with password -> 200" 200 "$(cxs "curl -sk -o /dev/null -w '%{http_code}' -u admin:$PW --resolve logs.app.home.arpa:443:127.0.0.1 https://logs.app.home.arpa/")"
  check_has "app answers" "Hostname:" "$(cxs 'curl -sk --resolve app.home.arpa:443:127.0.0.1 https://app.home.arpa/')"
}

# ----------------------------------------------------------------------------------
scenario_debian_public() {
  prep vsk-inst-d12 debian:12 with-root-key
  section "Debian 12 minimal: prerequisites + public mode (no real DNS, so only config is checked)"
  check_not "sudo absent before" cx which sudo
  check_not "ufw absent before" cx which ufw
  check_not "curl absent before" cx which curl
  # Debian has no curl: pipe the script from the host
  local out rc
  out=$(cxs "VSK_REPO_URL=$SRC VSK_SKIP_IP_CHECK=0 bash -s -- --yes --mode public --domain vsk-test.invalid --email you@example.com --dozzle-password-file /root/pw --no-apps --timezone UTC --swap 0 < /root/install.sh 2>&1"); rc=$?
  printf '%s\n' "$out" | tail -25
  check_eq "install exit 0" 0 "$rc"
  check "sudo installed" cx which sudo
  check "ufw installed" cx which ufw
  check "git installed" cx which git
  check_has "next steps mention DNS A records" "A records" "$out"
  check_has "next steps mention provider firewall + curl -I" "curl -I https://logs.vsk-test.invalid" "$out"
  check_has "warns server address differs from public address" "differs from its public address" "$out"
  check_has "suggests tunnel, never switches by itself" "--mode tunnel" "$out"
  check "caddy/.env public hosts" cxs "grep -q '^LOGS_DOMAIN=logs.vsk-test.invalid' /opt/dockyard/caddy/.env && grep -q '^ACME_EMAIL=you@example.com' /opt/dockyard/caddy/.env"
  check "no tls override in public mode" cxs "grep -q '^TLS_DIRECTIVE=$' /opt/dockyard/caddy/.env"
  UFW=$(cx ufw status)
  check_has "ufw 80/tcp" "80/tcp" "$UFW"
  check_has "ufw 443/udp" "443/udp" "$UFW"
  check_eq "caddy publishes 80, 443/tcp, 443/udp" 3 "$(cxs "docker port caddy | awk '{print \$1}' | sort -u | wc -l")"
  check "no example app started (--no-apps)" bash -c "! docker exec $CTR docker ps --format '{{.Names}}' | grep -q example-app"
  check "admin user 'admin' (default) exists" cx id admin
  check_eq "mode recorded in config.env" "MODE=public" "$(cx grep '^MODE=' /opt/dockyard/config.env)"
}

case $SCENARIO in
  unsupported) scenario_unsupported ;;
  ubuntu24) scenario_ubuntu24 ;;
  ubuntu22-pty) scenario_pty ;;
  debian-public) scenario_debian_public ;;
  *) echo "unknown scenario $SCENARIO" >&2; exit 2 ;;
esac
summary
