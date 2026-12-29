#!/usr/bin/env bash
# Tests for scripts/add-user.sh, add-service-user.sh, remove-user.sh, dozzle-password.sh
# in a plain Debian 12 container (no systemd needed). Usage: tests/scripts.sh [--keep]
# shellcheck disable=SC2016  # single quotes are deliberate: expansion happens inside the container
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[ "${1:-}" = --keep ] || trap ctr_cleanup EXIT

CTR=vsk-scripts
docker rm -fv "$CTR" >/dev/null 2>&1
docker run -d --name "$CTR" debian:12 sleep 3600 >/dev/null; CTRS_STARTED+=("$CTR")
cx bash -c 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sudo openssh-client adduser expect apache2-utils procps >/dev/null 2>&1 && groupadd docker'
cx mkdir -p /opt/kit; tar --owner=0 --group=0 -C "$REPO_DIR" --exclude=.git --exclude=docs -cf - lib scripts | cxi tar -xf - -C /opt/kit

K=$(mktemp -d); ssh-keygen -q -t ed25519 -N '' -C one -f "$K/one"; ssh-keygen -q -t ed25519 -N '' -C two -f "$K/two"
cxi tee /tmp/one.pub >/dev/null <"$K/one.pub"; cxi tee /tmp/two.pub >/dev/null <"$K/two.pub"
printf 'not a key\n' | cxi tee /tmp/bad.pub >/dev/null
S=/opt/kit/scripts
match() { grep -Eq "$1" <<<"$2"; }

section "add-user.sh"
check_not "no args fails" cx $S/add-user.sh
check_not "invalid name rejected" cx $S/add-user.sh 'Bad Name' /tmp/one.pub
check_not "root refused" cx $S/add-user.sh root /tmp/one.pub
check_not "system account refused" cx $S/add-user.sh daemon /tmp/one.pub
check_not "missing key file refused" cx $S/add-user.sh alice /tmp/nope.pub
check_not "garbage key file refused" cx $S/add-user.sh alice /tmp/bad.pub
check_not "user not created by failed runs" cx id alice
OUT=$(cx $S/add-user.sh alice /tmp/one.pub 2>&1); RC=$?
check_eq "alice created (exit 0)" 0 "$RC"
check_has "warns docker group is root-equivalent" "root-equivalent" "$OUT"
check "alice exists" cx id alice
check "alice in docker group (default)" cxs 'id -nG alice | tr " " "\n" | grep -qx docker'
check_not "alice NOT in sudo group" cxs 'id -nG alice | tr " " "\n" | grep -qx sudo'
check "alice has key one" cxs "grep -q '$(cut -d' ' -f2 "$K/one.pub")' /home/alice/.ssh/authorized_keys"
check_eq "authorized_keys 600" 600 "$(cx stat -c %a /home/alice/.ssh/authorized_keys)"
check_eq "authorized_keys owned by alice" alice "$(cx stat -c %U /home/alice/.ssh/authorized_keys)"
check "alice has no password" cxs '[ "$(passwd -S alice | cut -d" " -f2)" != P ]'
cx $S/add-user.sh alice /tmp/one.pub >/dev/null 2>&1; RC=$?
check_eq "re-run exit 0" 0 "$RC"
check_eq "re-run keeps one key (idempotent)" 1 "$(cx grep -c . /home/alice/.ssh/authorized_keys)"
cx $S/add-user.sh alice /tmp/two.pub >/dev/null 2>&1
check_eq "second key appended" 2 "$(cx grep -c . /home/alice/.ssh/authorized_keys)"
OUT=$(cx $S/add-user.sh bob /tmp/one.pub --no-docker 2>&1)
check_not "--no-docker: bob not in docker" cxs 'id -nG bob | tr " " "\n" | grep -qx docker'
cx $S/add-user.sh carol /tmp/one.pub --sudo >/dev/null 2>&1
check "--sudo: carol in sudo group" cxs 'id -nG carol | tr " " "\n" | grep -qx sudo'
check "--sudo: sudoers drop-in valid" cx visudo -c
check "--sudo: carol can sudo" cxs 'su carol -c "sudo -n true"'
OUT=$(cx $S/add-user.sh dave /tmp/one.pub --dry-run 2>&1)
check_has "--dry-run prints plan" "[dry-run]" "$OUT"
check_not "--dry-run creates nothing" cx id dave

section "add-service-user.sh"
check_not "no args fails" cx $S/add-service-user.sh
check_not "root refused" cx $S/add-service-user.sh root
check_not "existing login account refused" cx $S/add-service-user.sh alice
check_not "reserved name refused" cx $S/add-service-user.sh vps-starter-kit
cx $S/add-service-user.sh myapp >/dev/null 2>&1; RC=$?
check_eq "myapp created (exit 0)" 0 "$RC"
check_eq "owns /opt/myapp" myapp "$(cx stat -c %U /opt/myapp)"
check_eq "/opt/myapp mode 750" 750 "$(cx stat -c %a /opt/myapp)"
check_has "login shell is nologin" nologin "$(cx getent passwd myapp)"
check_eq "password locked" L "$(cxs 'passwd -S myapp | cut -d" " -f2')"
check_not "no .ssh directory" cx test -e /opt/myapp/.ssh
check_not "not in docker group" cxs 'id -nG myapp | tr " " "\n" | grep -qx docker'
check_not "cannot get a login shell" cxs 'su - myapp -c true'
cx $S/add-service-user.sh myapp >/dev/null 2>&1; RC=$?
check_eq "re-run exit 0 (idempotent)" 0 "$RC"

section "remove-user.sh"
check_not "no args fails" cx $S/remove-user.sh
check_not "root refused" cx $S/remove-user.sh root --yes
check_not "unknown user refused" cx $S/remove-user.sh ghost --yes
check_not "system account refused" cx $S/remove-user.sh daemon --yes
OUT=$(cx $S/remove-user.sh bob 2>&1 </dev/null); RC=$?
check_eq "no terminal and no --yes: refuses" 1 "$RC"
check "bob still exists" cx id bob
cxi tee /root/rm-wrong.exp >/dev/null <<'EOF'
set timeout 30
spawn /opt/kit/scripts/remove-user.sh bob
expect "Type the user name"; send "nope\r"
expect "Aborted"
expect eof
EOF
cx expect -f /root/rm-wrong.exp >/dev/null 2>&1
check "wrong confirmation keeps bob" cx id bob
cxi tee /root/rm-ok.exp >/dev/null <<'EOF'
set timeout 30
spawn /opt/kit/scripts/remove-user.sh bob
expect "Type the user name"; send "bob\r"
expect eof
EOF
cx expect -f /root/rm-ok.exp >/dev/null 2>&1
check_not "typing the name removes bob" cx id bob
check "bob's home kept by default" cx test -d /home/bob
cx $S/remove-user.sh alice --yes --purge >/dev/null 2>&1
check_not "--purge removes alice" cx id alice
check_not "--purge removes the home" cx test -d /home/alice
cx $S/remove-user.sh myapp --yes >/dev/null 2>&1
check_not "service user myapp removed" cx id myapp
# last sudo user protection
check_not "refuses to remove the last sudo user" cx $S/remove-user.sh carol --yes
check "carol still exists" cx id carol
cx $S/add-user.sh erin /tmp/one.pub --sudo >/dev/null 2>&1
cx $S/remove-user.sh carol --yes >/dev/null 2>&1
check_not "with another sudo user present, carol can go" cx id carol
check_not "carol's sudoers drop-in removed" cx test -e /etc/sudoers.d/90-vsk-carol

section "dozzle-password.sh"
printf 'correct-horse-battery\n' >"$K/pw"; printf 'short\n' >"$K/short"
HASHLINE=$(bash "$REPO_DIR/scripts/dozzle-password.sh" --password-file "$K/pw" 2>/dev/null); RC=$?
check_eq "--password-file exit 0" 0 "$RC"
check "prints one DOZZLE_HASH='...' line" match "^DOZZLE_HASH='[$]2[aby][$][0-9]+[$][./A-Za-z0-9]{53}'\$" "$HASHLINE"
check_eq "exactly one line" 1 "$(printf '%s\n' "$HASHLINE" | wc -l)"
check_lacks "output does not contain the password" "correct-horse-battery" "$HASHLINE"
H=${HASHLINE#DOZZLE_HASH=\'}; H=${H%\'}
check "hash verifies against the password (htpasswd -v)" cxs "printf 'u:%s\n' '$H' > /tmp/ht && htpasswd -vb /tmp/ht u 'correct-horse-battery'"
check_not "hash rejects a wrong password" cxs "htpasswd -vb /tmp/ht u 'wrong-password-123'"
check_not "short password rejected" bash "$REPO_DIR/scripts/dozzle-password.sh" --password-file "$K/short"
HL2=$(printf 'correct-horse-battery\n' | bash "$REPO_DIR/scripts/dozzle-password.sh" --stdin 2>/dev/null); RC=$?
check_eq "--stdin exit 0" 0 "$RC"
check "--stdin produces a hash" match "^DOZZLE_HASH='[$]2" "$HL2"
check "hashes differ per run (random salt)" test "$HASHLINE" != "$HL2"
# passwords with awkward characters survive
printf 'p@ss $word "q" '"'"'x'"'"' \\ end\n' >"$K/odd"
HL3=$(bash "$REPO_DIR/scripts/dozzle-password.sh" --password-file "$K/odd" 2>/dev/null); H3=${HL3#DOZZLE_HASH=\'}; H3=${H3%\'}
cxi tee /tmp/odd.pw >/dev/null <"$K/odd"
check "awkward characters hash and verify" cxs "printf 'u:%s\n' '$H3' > /tmp/ht2 && htpasswd -vb /tmp/ht2 u \"\$(head -c -1 /tmp/odd.pw)\""
# hidden prompt: shim caddy inside the container, drive with a pty
cxi tee /usr/local/bin/caddy >/dev/null <<'EOF'
#!/bin/sh
read -r pw; echo '$2a$14$abcdefghijklmnopqrstuuABCDEFGHIJKLMNOPQRSTUVWXYZ01234'
EOF
cx chmod +x /usr/local/bin/caddy
cxi tee /root/pw.exp >/dev/null <<'EOF'
set timeout 30
spawn /opt/kit/scripts/dozzle-password.sh
expect "Dozzle password:"; send "prompt-secret-9\r"
expect "Repeat password:"; send "prompt-secret-9\r"
expect eof
EOF
POUT=$(cx expect -f /root/pw.exp 2>&1)
check_has "prompt mode prints the hash line" "DOZZLE_HASH='\$2a\$14\$" "$POUT"
check_lacks "typed password is not echoed" "prompt-secret-9" "$POUT"
cxi tee /root/pw2.exp >/dev/null <<'EOF'
set timeout 30
spawn /opt/kit/scripts/dozzle-password.sh
expect "Dozzle password:"; send "prompt-secret-9\r"
expect "Repeat password:"; send "different-9999\r"
expect eof
catch wait r
exit [lindex $r 3]
EOF
cx expect -f /root/pw2.exp >/dev/null 2>&1; RC=$?
check_eq "mismatched repeat fails" 1 "$RC"
check "password text is on no disk path" bash -c "! docker exec $CTR grep -rIl -F -e 'prompt-secret-9' -e 'correct-horse-battery' /tmp /root /opt /var/tmp /etc /home 2>/dev/null | grep -v -e '/root/pw.exp' -e '/root/pw2.exp' -e '/tmp/odd.pw' | grep -q ."

summary
