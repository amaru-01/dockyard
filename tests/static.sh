#!/usr/bin/env bash
# Static checks: `docker compose config` for every compose file (with the example
# env files, in every mode) and `caddy validate` for the Caddyfile in every mode.
# Needs docker. Usage: tests/static.sh
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
tar -C "$REPO_DIR" --exclude=.git --exclude=docs --exclude=.env --exclude=config.env -cf - . | tar -C "$WORK" -xf -

section "compose config (example envs)"
for d in caddy dozzle apps/example-app cloudflared; do
  [ -f "$WORK/$d/.env.example" ] && cp "$WORK/$d/.env.example" "$WORK/$d/.env"
done
# the cloudflared example token is empty on purpose; give it a dummy value for validation only
sed -i 's/^TUNNEL_TOKEN=$/TUNNEL_TOKEN=dummy-token-for-validation-only/' "$WORK/cloudflared/.env"
for d in caddy dozzle apps/example-app cloudflared; do
  check "$d: docker compose config" bash -c "cd '$WORK/$d' && docker compose config -q"
done
check "caddy: tunnel override leaves no published ports" bash -c "cd '$WORK/caddy' && docker compose -f docker-compose.yml -f docker-compose.tunnel.yml config | grep -c 'ports:' | grep -qx 0"
check "caddy: http-ip override publishes 8081" bash -c "cd '$WORK/caddy' && docker compose -f docker-compose.yml -f docker-compose.http-ip.yml config | grep -q 'published: \"8081\"'"
check "caddy: missing .env fails with a clear error" bash -c "cd '$WORK/caddy' && rm .env && ! docker compose config -q"
check "caddy: public compose publishes 80, 443/tcp and 443/udp" bash -c "cd '$WORK/caddy' && cp .env.example .env && docker compose config | grep -c 'published:' | grep -qx 3"

section "caddy validate"
HASH=$(printf 'correct horse battery\n' | docker run --rm -i caddy:2-alpine caddy hash-password)
caddy_validate() { # caddy_validate DESC KEY=VAL...
  local d=$1; shift
  local args=(-e "ACME_EMAIL=you@example.com" -e "DOZZLE_USER=admin" -e "DOZZLE_HASH=$HASH")
  local kv
  for kv in "$@"; do args+=(-e "$kv"); done
  check "$d" docker run --rm "${args[@]}" -v "$(winpath "$WORK/caddy"):/etc/caddy:ro" caddy:2-alpine caddy validate --config /etc/caddy/Caddyfile
}
caddy_validate "public" LOGS_DOMAIN=logs.example.com APP_DOMAIN=example.com TLS_DIRECTIVE=
caddy_validate "tunnel (http:// hosts)" LOGS_DOMAIN=http://logs.example.com APP_DOMAIN=http://example.com TLS_DIRECTIVE=
caddy_validate "local tls internal" LOGS_DOMAIN=logs.app.home.arpa APP_DOMAIN=app.home.arpa "TLS_DIRECTIVE=tls internal"
caddy_validate "local by IP" LOGS_DOMAIN=http://203.0.113.10:8081 APP_DOMAIN=http://203.0.113.10 TLS_DIRECTIVE=
check_not "caddy: invalid Caddyfile is rejected (sanity)" docker run --rm -e LOGS_DOMAIN= -e APP_DOMAIN= -e ACME_EMAIL=x -e DOZZLE_USER=a -e DOZZLE_HASH=b -v "$(winpath "$WORK/caddy"):/etc/caddy:ro" caddy:2-alpine caddy validate --config /etc/caddy/Caddyfile

summary
